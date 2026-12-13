-- auto_shader_vram.lua
-- 根据 GPU 显存（或核显共享内存）使用率自动开启轻量着色器，
-- 并始终把“播放流畅”放在第一位。
--
-- 策略：
--   * 显存占用低于 enable_below 时启用 shaders 列表；
--   * 高于 disable_above 时立即关闭；
--   * 播放中出现持续掉帧、帧率不足或渲染耗时过高时立即关闭，
--     并在当前文件播放期间保持关闭（下一个文件重新评估）；
--   * 用户手动修改 glsl-shaders 后不再自动接管，避免抢控制权。

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

local o = {
    enabled = true,
    -- auto | nvidia | amdgpu | system
    gpu_source = 'auto',
    -- -1 表示 nvidia-smi 查询全部 GPU（取占用率最高的一块）
    gpu_index = -1,
    interval = 2.0,
    start_delay = 4.0,
    enable_below = 50,
    disable_above = 75,
    cooldown = 8.0,
    shaders = '~~/shaders/igv/KrigBilateral.glsl;~~/shaders/igv/SSimSuperRes.glsl',
    -- 超过该像素量（约 5K）不自动开启，避免与 8K 安全配置冲突
    max_pixels = 20000000,
    -- 没有任何独立显存数据时（如 Intel 核显），回退到系统内存使用率
    fallback_system_memory = true,
    performance_guard = true,
    guard_start_delay = 3.0,
    guard_fps_ratio = 0.90,
    guard_drop_frames = 2,
    guard_render_ratio = 0.85,
    guard_bad_samples = 2,
    show_osd = false,
}
options.read_options(o, 'auto_shader_vram')

o.interval = math.max(tonumber(o.interval) or 2.0, 0.5)
o.start_delay = math.max(tonumber(o.start_delay) or 4.0, 0)
o.enable_below = tonumber(o.enable_below) or 50
o.disable_above = tonumber(o.disable_above) or 75
if o.disable_above < o.enable_below then
    o.disable_above = o.enable_below
end
o.cooldown = math.max(tonumber(o.cooldown) or 8.0, 0)
o.max_pixels = math.max(tonumber(o.max_pixels) or 20000000, 0)
o.guard_start_delay = math.max(tonumber(o.guard_start_delay) or 3.0, 0)
o.guard_fps_ratio = tonumber(o.guard_fps_ratio) or 0.90
o.guard_render_ratio = tonumber(o.guard_render_ratio) or 0.85
o.guard_bad_samples = math.max(math.floor(tonumber(o.guard_bad_samples) or 2), 1)
o.guard_drop_frames = math.max(math.floor(tonumber(o.guard_drop_frames) or 2), 1)

local function split_list(value)
    local result = {}
    for item in tostring(value or ''):gmatch('[^;,\r\n]+') do
        item = item:match('^%s*(.-)%s*$')
        if item ~= '' then result[#result + 1] = item end
    end
    return result
end

local function expand_path(path)
    local ok, result = pcall(mp.command_native, {'expand-path', path})
    return ok and result or path
end

local shader_files = {}
do
    for _, raw in ipairs(split_list(o.shaders)) do
        local path = expand_path(raw)
        local file = io.open(path, 'r')
        if file then
            file:close()
            shader_files[#shader_files + 1] = path
        else
            msg.warn('着色器文件不存在，已忽略：' .. path)
        end
    end
end

local function list_key(list)
    return table.concat(list or {}, '\31')
end

local function current_list()
    local value = mp.get_property_native('glsl-shaders', {})
    if type(value) == 'table' then
        local result = {}
        for _, item in ipairs(value) do result[#result + 1] = tostring(item) end
        return result
    elseif type(value) == 'string' then
        return split_list(value)
    end
    return {}
end

local function read_number_file(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local line = file:read('*l')
    file:close()
    return tonumber(line)
end

-- 返回 0-100 的 NVIDIA 显存占用率；无驱动或无数据时返回 nil。
local function sample_nvidia()
    local args = {'nvidia-smi'}
    local index = tonumber(o.gpu_index)
    if index and index >= 0 then
        args[#args + 1] = '-i'
        args[#args + 1] = tostring(math.floor(index))
    end
    args[#args + 1] = '--query-gpu=memory.used,memory.total'
    args[#args + 1] = '--format=csv,noheader,nounits'

    local result = mp.command_native({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    })
    if type(result) ~= 'table' or result.error or result.status ~= 0 then return nil end

    local best = nil
    for line in tostring(result.stdout or ''):gmatch('[^\r\n]+') do
        local used, total = line:match('^%s*(%d+)%s*,%s*(%d+)%s*$')
        used, total = tonumber(used), tonumber(total)
        if used and total and total > 0 then
            local percent = used / total * 100
            if not best or percent > best then best = percent end
        end
    end
    return best
end

-- AMD / 部分 Intel 独显通过 sysfs 暴露显存统计。
local function sample_vram_sysfs()
    local best = nil
    for index = 0, 9 do
        local base = '/sys/class/drm/card' .. index .. '/device/'
        local used = read_number_file(base .. 'mem_info_vram_used')
        local total = read_number_file(base .. 'mem_info_vram_total')
        if used and total and total > 0 then
            local percent = used / total * 100
            if not best or percent > best then best = percent end
        end
    end
    return best
end

-- 核显共享系统内存，用 MemAvailable 作为近似占用率。
local function sample_system_memory()
    local file = io.open('/proc/meminfo', 'r')
    if not file then return nil end
    local total, available
    for line in file:lines() do
        local key, kb = line:match('^(%w+):%s*(%d+)')
        if key == 'MemTotal' then
            total = tonumber(kb)
        elseif key == 'MemAvailable' then
            available = tonumber(kb)
        end
    end
    file:close()
    if total and available and total > 0 then
        return (total - available) / total * 100
    end
    return nil
end

-- 判断 mpv 实际使用的渲染后端，避免在双显卡机器上读错 GPU。
local renderer_hint = nil
local nvidia_available = true
local sysfs_available = true
local function detect_renderer()
    local file = io.open('/proc/self/maps', 'r')
    if not file then return nil end
    local data = file:read('*a') or ''
    file:close()

    -- 先判断 Mesa/GL 驱动。NVIDIA 的 CUDA/NVDEC 库也会出现在 maps 中，
    -- 仅凭 libnvidia 不能说明 mpv 正在用 NVIDIA 渲染（例如 Intel 核显渲染
    -- + NVDEC 硬解时也会加载 libnvidia 系列库）。
    if data:find('libgallium', 1, true)
        or data:find('libdril_dri', 1, true)
        or data:find('iris_dri', 1, true)
        or data:find('radeonsi_dri', 1, true)
        or data:find('swrast_dri', 1, true) then
        if data:find('radeonsi', 1, true) then return 'amd' end
        return 'mesa'
    end

    -- 只有 GL/EGL 核心库才代表 NVIDIA 正在渲染。
    if data:find('libnvidia-glcore', 1, true)
        or data:find('libnvidia-eglcore', 1, true)
        or data:find('libnvidia-egl-wayland', 1, true)
        or data:find('libnvidia-gpucomp', 1, true) then
        return 'nvidia'
    end
    return nil
end

local function sample_usage()
    if renderer_hint == nil then renderer_hint = detect_renderer() end
    local renderer = renderer_hint

    if o.gpu_source == 'nvidia' then
        local usage = sample_nvidia()
        return usage, usage and 'nvidia' or nil
    elseif o.gpu_source == 'amdgpu' then
        local usage = sample_vram_sysfs()
        return usage, usage and 'amdgpu' or nil
    elseif o.gpu_source == 'system' then
        local usage = sample_system_memory()
        return usage, usage and 'system-memory' or nil
    elseif renderer == 'nvidia' then
        if nvidia_available then
            local usage = sample_nvidia()
            if usage then return usage, 'nvidia' end
            nvidia_available = false
        end
    elseif renderer == 'amd' then
        if sysfs_available then
            local usage = sample_vram_sysfs()
            if usage then return usage, 'amdgpu' end
            sysfs_available = false
        end
    elseif renderer == 'mesa' or renderer == 'intel' then
        -- Mesa 核显没有独立显存统计；AMD 会先命中 sysfs，否则回退共享内存。
        local usage = sample_vram_sysfs()
        if usage then return usage, 'amdgpu' end
        if o.fallback_system_memory then
            usage = sample_system_memory()
            return usage, usage and 'system-memory' or nil
        end
        return nil
    end

    -- 独显渲染但读不到显存数据时不做近似，避免用系统内存误判。
    if renderer == 'nvidia' or renderer == 'amd' then
        return nil
    end

    -- 无法确认渲染器时只用 sysfs / 系统内存；不使用 nvidia-smi，
    -- 否则 NVDEC/CUDA 加载的 libnvidia 会被误当成 NVIDIA 渲染。
    local vram = sample_vram_sysfs()
    if vram then return vram, 'amdgpu' end
    if o.fallback_system_memory then
        local usage = sample_system_memory()
        if usage then return usage, 'system-memory' end
    end
    return nil
end

local state = {
    file_ready_at = 0,
    active = false,
    manual = false,
    locked = false,
    last_applied_key = nil,
    last_change_at = -1e9,
    usage = nil,
    backend = nil,
    guard_bad = 0,
    guard_last_drops = 0,
    guard_ready_at = 0,
}

local last_backend = nil

local function total_drops()
    return (mp.get_property_number('frame-drop-count', 0) or 0)
        + (mp.get_property_number('decoder-frame-drop-count', 0) or 0)
end

local function expected_fps()
    local fps = mp.get_property_number('container-fps', 0) or 0
    if fps <= 0 then fps = mp.get_property_number('estimated-vf-fps', 0) or 0 end
    local speed = mp.get_property_number('speed', 1) or 1
    return fps * math.max(speed, 0.01)
end

local function render_ratio()
    local fps = mp.get_property_number('estimated-vf-fps', 0) or 0
    if fps <= 0 then fps = mp.get_property_number('container-fps', 0) or 0 end
    local speed = mp.get_property_number('speed', 1) or 1
    fps = fps * math.max(speed, 0.01)
    if fps <= 0 then return nil end

    local passes = mp.get_property_native('vo-passes')
    local fresh = type(passes) == 'table' and passes.fresh or nil
    if type(fresh) ~= 'table' or #fresh == 0 then return nil end
    local total = 0
    for _, pass in ipairs(fresh) do
        total = total + (tonumber(pass.avg) or tonumber(pass.last) or 0)
    end
    if total <= 0 then return nil end
    return total / (1000000000 / fps)
end

local function is_too_large()
    local width = mp.get_property_number('video-params/w', 0) or 0
    local height = mp.get_property_number('video-params/h', 0) or 0
    return width > 0 and height > 0 and width * height >= o.max_pixels
end

local function state_name()
    if not o.enabled then return 'disabled' end
    if state.manual then return 'manual' end
    if state.locked then return 'performance' end
    if state.usage == nil then return 'no-data' end
    if is_too_large() then return 'too-large' end
    if state.active then return 'active' end
    return 'idle'
end

local last_published = nil
local function publish()
    local usage = state.usage
    local info = {
        state = state_name(),
        usage = usage and math.floor(usage * 10 + 0.5) / 10 or -1,
        backend = state.backend or 'none',
        shaders = state.active and table.concat(shader_files, ';') or '',
    }
    local encoded = utils.format_json(info)
    if encoded ~= last_published then
        last_published = encoded
        mp.set_property_native('user-data/auto-shader-vram', info)
    end
end

local function apply_shaders(list, reason)
    local copy = {}
    for _, path in ipairs(list) do copy[#copy + 1] = path end
    mp.set_property_native('glsl-shaders', copy)

    state.last_applied_key = list_key(copy)
    state.active = #copy > 0
    state.last_change_at = mp.get_time()
    state.guard_bad = 0
    state.guard_last_drops = total_drops()
    state.guard_ready_at = mp.get_time() + o.guard_start_delay
    if reason == 'performance' then state.locked = true end

    publish()
    if o.show_osd then
        local usage = state.usage and string.format('%.0f%%', state.usage) or '--'
        local text = state.active and '自动着色器：开' or '自动着色器：关'
        mp.osd_message(text .. '（显存 ' .. usage .. '）', 2)
    end
    msg.info(string.format('自动着色器 %s（原因：%s，显存占用：%s）',
        state.active and '已开启' or '已关闭', reason,
        state.usage and string.format('%.1f%%', state.usage) or '未知'))
end

-- 用户手动改过 glsl-shaders 后停止自动管理。
local function sync_manual()
    local current = current_list()
    local key = list_key(current)
    if state.last_applied_key == nil then
        if #current > 0 then state.manual = true end
    elseif key ~= state.last_applied_key then
        state.manual = true
        state.active = false
        publish()
        msg.info('检测到手动着色器设置，自动显存管理已暂停（重新加载文件后恢复）')
    end
    return state.manual
end

local function guard_check()
    if not o.performance_guard or not state.active then return end

    if mp.get_property_native('pause') or mp.get_property_native('seeking')
        or mp.get_property_native('core-idle') then
        state.guard_bad = 0
        state.guard_last_drops = total_drops()
        return
    end

    if mp.get_time() < state.guard_ready_at then
        state.guard_last_drops = total_drops()
        return
    end

    local bad = false
    local expected = expected_fps()
    local actual = mp.get_property_number('estimated-vf-fps', 0) or 0
    if expected > 0 and actual > 0 and actual < expected * o.guard_fps_ratio then
        bad = true
    end

    local drops = total_drops()
    if drops - state.guard_last_drops >= o.guard_drop_frames then bad = true end
    state.guard_last_drops = drops

    local ratio = render_ratio()
    if ratio and ratio > o.guard_render_ratio then bad = true end

    if bad then
        state.guard_bad = state.guard_bad + 1
        if state.guard_bad >= o.guard_bad_samples then
            msg.warn('检测到持续掉帧/渲染超时，为保证流畅立即关闭自动着色器')
            apply_shaders({}, 'performance')
        end
    else
        state.guard_bad = 0
    end
end

local function decide()
    if not o.enabled or state.manual or state.locked then return end
    if not mp.get_property_native('vid') then return end
    if is_too_large() then return end
    if mp.get_property_native('pause') or mp.get_property_native('seeking') then return end
    if mp.get_time() < state.file_ready_at + o.start_delay then return end
    if mp.get_time() - state.last_change_at < o.cooldown then return end
    if state.usage == nil then return end

    if not state.active and state.usage < o.enable_below then
        apply_shaders(shader_files, 'vram')
    elseif state.active and state.usage > o.disable_above then
        apply_shaders({}, 'vram')
    end
end

local function tick()
    if not mp.get_property_native('vid') then return end
    if sync_manual() then publish(); return end
    if not o.enabled then publish(); return end

    guard_check()
    if state.manual or state.locked then publish(); return end
    if mp.get_property_native('pause') or mp.get_property_native('seeking') then return end

    state.usage, state.backend = sample_usage()
    if state.backend and state.backend ~= last_backend then
        last_backend = state.backend
        msg.verbose(string.format('显存数据源：%s（渲染后端：%s）',
            state.backend, renderer_hint or 'unknown'))
    end
    decide()
    publish()
end

local function reset_for_file()
    state.file_ready_at = mp.get_time()
    state.locked = false
    state.guard_bad = 0
    state.guard_last_drops = total_drops()
    state.guard_ready_at = mp.get_time() + o.guard_start_delay

    local current = current_list()
    if state.last_applied_key ~= nil and list_key(current) == state.last_applied_key then
        state.active = state.last_applied_key ~= ''
        state.manual = false
    else
        state.active = false
        state.manual = #current > 0
    end
    renderer_hint = detect_renderer()
    nvidia_available = true
    sysfs_available = true
    publish()
end

mp.register_event('file-loaded', reset_for_file)
if mp.get_property_native('vid') then reset_for_file() end

mp.register_script_message('auto-shader-vram/toggle', function()
    o.enabled = not o.enabled
    if not o.enabled then
        if state.active then apply_shaders({}, 'disabled') end
    else
        state.locked = false
        state.manual = false
        state.last_change_at = -1e9
        state.file_ready_at = mp.get_time() - o.start_delay
    end
    publish()
end)

mp.register_script_message('auto-shader-vram/refresh', function()
    state.last_change_at = -1e9
    tick()
end)

mp.add_periodic_timer(o.interval, tick)

if o.enabled then
    msg.verbose(string.format('已启用显存自动着色器管理（开启 < %.0f%%，关闭 > %.0f%%，数据源：%s）',
        o.enable_below, o.disable_above, o.gpu_source))
end
