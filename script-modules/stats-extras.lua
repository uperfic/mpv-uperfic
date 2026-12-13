-- stats-extras.lua
-- stats.lua 的扩展统计信息：当前着色器、显存占用、渲染后端与播放质量摘要。
-- 通过 init(env) 注入 stats.lua 的 append/格式化函数，避免主脚本的
-- local 变量数超过 LuaJIT 的 200 个上限。

local M = {}

function M.init(env)
    local mp = env.mp
    local utils = env.utils
    local append = env.append
    local append_property = env.append_property
    local i18n = env.i18n
    local o = env.o
    local format = string.format
    local max = math.max

    local function stats_basename(path)
        local name = tostring(path or ''):gsub('\\', '/'):match('([^/]+)$') or tostring(path or '')
        return (name:gsub('%.glsl$', ''):gsub('%.hook$', ''))
    end

    local function active_shader_names()
        local list = mp.get_property_native('glsl-shaders', {})
        local names = {}
        if type(list) == 'table' then
            for _, path in ipairs(list) do
                if type(path) == 'string' and path ~= '' then
                    names[#names + 1] = stats_basename(path)
                end
            end
        end
        return names
    end

    local auto_shader_state_labels = {
        active = i18n.t('已开启'),
        idle = i18n.t('待机'),
        performance = i18n.t('性能回退'),
        manual = i18n.t('手动接管'),
        ['no-data'] = i18n.t('无数据'),
        disabled = i18n.t('已禁用'),
        ['too-large'] = i18n.t('分辨率受限'),
    }

    local auto_shader_source_labels = {
        nvidia = i18n.t('NVIDIA 显存'),
        amdgpu = i18n.t('AMD 显存'),
        ['system-memory'] = i18n.t('系统内存'),
        none = i18n.t('无数据'),
    }

    -- 当前 GLSL 链与显存自动管理状态（数据来自 auto_shader_vram.lua）。
    local function append_shader_info(s)
        local names = active_shader_names()
        local auto = mp.get_property_native('user-data/auto-shader-vram')
        if type(auto) ~= 'table' then auto = nil end

        if #names > 0 then
            append(s, table.concat(names, ' + '), {prefix='Shaders:'})
        end
        if auto then
            local usage = tonumber(auto.usage)
            local usage_text = usage and usage >= 0 and format('%.1f%%', usage) or '--'
            local backend = tostring(auto.backend or 'none')
            local source = auto_shader_source_labels[backend] or backend
            append(s, format('%s · %s', usage_text, source), {prefix='Shader VRAM:'})
            local state = tostring(auto.state or '')
            append(s, auto_shader_state_labels[state] or state or '--',
                   {prefix='Auto Shader:'})
        end
    end

    -- 读取 /proc/self/maps 中的 GL 驱动版本（Mesa/NVIDIA），结果缓存一次。
    local gl_driver_cached
    local function detect_gl_driver()
        if gl_driver_cached then return gl_driver_cached end
        local file = io.open('/proc/self/maps', 'r')
        if not file then return false end
        local data = file:read('*a') or ''
        file:close()

        local mesa = data:match('libgallium%-(%d+%.%d+%.%d+)')
            or data:match('libgallium%.so%.(%d+%.%d+%.%d+)')
            or data:match('libGLX_mesa%.so%.(%d+%.%d+%.%d+)')
            or data:match('libEGL_mesa%.so%.(%d+%.%d+%.%d+)')
        if mesa then
            gl_driver_cached = 'Mesa ' .. mesa
            return gl_driver_cached
        end

        local nvidia = data:match('libnvidia%-glcore%.so%.([%d%.]+)')
            or data:match('libnvidia%-eglcore%.so%.([%d%.]+)')
        if nvidia then
            gl_driver_cached = 'NVIDIA ' .. nvidia
            return gl_driver_cached
        end
        return false
    end

    local function append_render_backend(s)
        append_property(s, 'gpu-api', {prefix='GPU API:'})
        local driver = detect_gl_driver()
        if driver then
            append(s, driver, {prefix='GL Driver:'})
        end

        local tone_mapping = mp.get_property('tone-mapping')
        if tone_mapping and tone_mapping ~= '' and tone_mapping ~= 'auto' then
            local mode = mp.get_property('tone-mapping-mode')
            if mode and mode ~= '' and mode ~= 'auto' then
                tone_mapping = tone_mapping .. ' / ' .. mode
            end
            append(s, tone_mapping, {prefix='Tone Mapping:'})
        end

        local target = mp.get_property_native('video-target-params')
        if target and target.primaries then
            local color = target.primaries
            if target.gamma then color = color .. ' / ' .. target.gamma end
            append(s, color, {prefix='Target Color:'})
        end
    end

    -- 单帧渲染耗时占帧预算的比例（fresh passes 合计 / 帧周期）。
    local function render_budget_ratio()
        local fps = mp.get_property_number('estimated-vf-fps', 0) or 0
        if fps <= 0 then fps = mp.get_property_number('container-fps', 0) or 0 end
        local speed = mp.get_property_number('speed', 1) or 1
        fps = fps * max(speed, 0.01)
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

    -- 播放质量摘要：平均码率、丢帧率、渲染预算占比、A-V 同步。
    local function append_quality_summary(s)
        if not mp.get_property_native('vid') then return end
        local parts = {}

        local size = mp.get_property_number('file-size', 0) or 0
        local duration = mp.get_property_number('duration', 0) or 0
        local bps = 0
        if size > 0 and duration > 0 then bps = size * 8 / duration end
        if bps <= 0 then bps = mp.get_property_number('video-bitrate', 0) or 0 end
        if bps > 0 then parts[#parts + 1] = format('%.1f Mbps', bps / 1e6) end

        local drops = (mp.get_property_number('frame-drop-count', 0) or 0)
            + (mp.get_property_number('decoder-frame-drop-count', 0) or 0)
        local frames = mp.get_property_number('estimated-frame-count', 0) or 0
        if frames <= 0 then frames = mp.get_property_number('estimated-frame-number', 0) or 0 end
        if frames > 0 then
            parts[#parts + 1] = format(i18n.t('丢帧 %.2f%%'), drops / frames * 100)
        end

        local ratio = render_budget_ratio()
        if ratio then
            parts[#parts + 1] = format(i18n.t('渲染占用 %.0f%%'), math.min(ratio, 9.99) * 100)
        end

        local avsync = mp.get_property_number('avsync')
        if avsync then parts[#parts + 1] = format('A-V %+.3fs', avsync) end

        if #parts > 0 then
            append(s, table.concat(parts, ' · '), {prefix='Quality:'})
        end
    end

    -- ===== Linux GPU 硬件与占用 =====

    -- 判断实际渲染后端（与 auto_shader_vram.lua 一致：Mesa 驱动优先）。
    local function detect_linux_renderer()
        local file = io.open('/proc/self/maps', 'r')
        if not file then return nil end
        local data = file:read('*a') or ''
        file:close()
        if data:find('libgallium', 1, true) or data:find('libdril_dri', 1, true)
            or data:find('iris_dri', 1, true) or data:find('radeonsi_dri', 1, true)
            or data:find('swrast_dri', 1, true) then
            if data:find('radeonsi', 1, true) then return 'amd' end
            return 'intel'
        end
        if data:find('libnvidia-glcore', 1, true)
            or data:find('libnvidia-eglcore', 1, true)
            or data:find('libnvidia-egl-wayland', 1, true) then
            return 'nvidia'
        end
        return nil
    end

    local function classify_gpu_vendor(text)
        local value = tostring(text or ''):lower()
        if value:find('nvidia', 1, true) then return 'nvidia' end
        if value:find('amd', 1, true) or value:find('ati', 1, true)
            or value:find('radeon', 1, true) then return 'amd' end
        if value:find('intel', 1, true) then return 'intel' end
        return nil
    end

    local linux_gpu_cache
    local function detect_linux_gpu_list()
        if linux_gpu_cache and #linux_gpu_cache > 0 then return linux_gpu_cache end
        local list = {}
        local result = mp.command_native({
            name = 'subprocess',
            playback_only = false,
            capture_stdout = true,
            args = {'lspci', '-mm', '-nn'},
        })
        if type(result) == 'table' and result.status == 0 then
            for line in tostring(result.stdout or ''):gmatch('[^\r\n]+') do
                local klass, vendor, device =
                    line:match('^%S+%s+"([^"]+)"%s+"([^"]+)"%s+"([^"]+)"')
                if klass and (klass:find('VGA', 1, true) or klass:find('3D', 1, true)
                    or klass:find('Display', 1, true)) then
                    vendor = vendor:gsub('%s*%[[^%]]+%]$', '')
                    device = device:gsub('%s*%[[^%]]+%]$', '')
                    if device ~= '' then
                        list[#list + 1] = {
                            name = vendor .. ' ' .. device,
                            vendor = classify_gpu_vendor(vendor),
                        }
                    end
                end
            end
        end
        if #list == 0 then
            for index = 0, 9 do
                local file = io.open('/sys/class/drm/card' .. index .. '/device/uevent', 'r')
                if file then
                    local driver, pci_id
                    for line in file:lines() do
                        driver = line:match('^DRIVER=(.+)$') or driver
                        pci_id = line:match('^PCI_ID=(.+)$') or pci_id
                    end
                    file:close()
                    if pci_id then
                        list[#list + 1] = {
                            name = (driver or 'GPU') .. ' ' .. pci_id,
                            vendor = classify_gpu_vendor(driver),
                        }
                    end
                end
            end
        end
        linux_gpu_cache = list
        return list
    end

    -- 返回名称列表，渲染 GPU 排在最前。
    local function linux_gpu_names()
        local list = detect_linux_gpu_list()
        local renderer = detect_linux_renderer()
        local names = {}
        for _, item in ipairs(list) do
            if renderer and item.vendor == renderer then
                names[#names + 1] = item.name
            end
        end
        for _, item in ipairs(list) do
            if not (renderer and item.vendor == renderer) then
                names[#names + 1] = item.name
            end
        end
        return names
    end

    local function read_amd_gpu_busy()
        for index = 0, 9 do
            local file = io.open('/sys/class/drm/card' .. index .. '/device/gpu_busy_percent', 'r')
            if file then
                local value = tonumber(file:read('*l'))
                file:close()
                if value then return value end
            end
        end
        return nil
    end

    -- Intel 核显没有 sysfs 总占用；用 mpv 自身 fdinfo 的 render 引擎累计时间
    -- 计算进程级 GPU 占用（两次采样求差）。
    local intel_engine_prev_ns, intel_engine_prev_time
    local function read_intel_engine_ns()
        local dir = '/proc/self/fdinfo'
        local entries = utils.readdir(dir)
        if type(entries) ~= 'table' then return nil end
        local total = 0
        for _, entry in ipairs(entries) do
            local name = type(entry) == 'table' and entry.name or entry
            if name then
                local file = io.open(dir .. '/' .. name, 'r')
                if file then
                    for line in file:lines() do
                        local ns = line:match('^drm%-engine%-render:%s*(%d+)')
                        if ns then total = total + tonumber(ns) end
                    end
                    file:close()
                end
            end
        end
        return total > 0 and total or nil
    end

    local function sample_intel_engine_load()
        local now = mp.get_time()
        local ns = read_intel_engine_ns()
        if not ns then return nil end
        local load
        if intel_engine_prev_ns and intel_engine_prev_time then
            local delta = now - intel_engine_prev_time
            if delta > 0 then
                load = (ns - intel_engine_prev_ns) / (delta * 1000000000) * 100
                if load < 0 then load = 0 end
                if load > 100 then load = 100 end
            end
        end
        intel_engine_prev_ns, intel_engine_prev_time = ns, now
        return load
    end

    -- 解码 GPU 与渲染 GPU 可能不同（如 Intel 渲染 + NVDEC 解码）。
    local function append_decode_info(s)
        if mp.get_property('platform', '') ~= 'linux' then return end
        local hwdec = mp.get_property('hwdec-current', '')
        if hwdec == '' or hwdec == 'no' then return end

        local vendor
        if hwdec:find('nvdec', 1, true) or hwdec:find('cuda', 1, true) then
            vendor = 'nvidia'
        elseif hwdec:find('vaapi', 1, true) or hwdec:find('vdpau', 1, true)
            or hwdec:find('vulkan', 1, true) or hwdec:find('drm', 1, true) then
            vendor = 'render'
        end

        local name
        if vendor == 'nvidia' then
            for _, item in ipairs(detect_linux_gpu_list()) do
                if item.vendor == 'nvidia' then
                    name = item.name
                    break
                end
            end
        elseif vendor == 'render' then
            name = linux_gpu_names()[1]
        end

        append(s, hwdec .. (name and ('  ' .. name) or ''), {prefix='Decode:'})
    end

    return {
        append_shader_info = append_shader_info,
        append_render_backend = append_render_backend,
        append_quality_summary = append_quality_summary,
        append_decode_info = append_decode_info,
        render_budget_ratio = render_budget_ratio,
        detect_gl_driver = detect_gl_driver,
        detect_linux_renderer = detect_linux_renderer,
        linux_gpu_names = linux_gpu_names,
        read_amd_gpu_busy = read_amd_gpu_busy,
        sample_intel_engine_load = sample_intel_engine_load,
    }
end

return M
