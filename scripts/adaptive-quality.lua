local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- Windows/D3D11 adaptive quality selector for a portable mpv package.
-- Keeps the existing HQ baseline on known medium/high and unknown GPUs,
-- reduces optional work on low-power GPUs, and only enables general-purpose
-- shaders when the detected GPU and source frame rate have enough headroom.

local mp = require 'mp'
local msg = require 'mp.msg'
local persistence = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-persistence.lua'}))
local options = require 'mp.options'
local is_windows = (mp.get_property('platform') or '') == 'windows'

local o = {
    enabled = true,
    tier = 'auto',                 -- auto|low|balanced|medium|high
    unknown_tier = 'balanced',
    superres_mode = 'off',         -- off|auto|performance|quality
    smooth_mode = 'off',           -- off|auto|performance|quality
    protect_4k_smooth = true,
    unprotected_4k_extra_frames = 16,
    auto_select_adapter = true,
    auto_shaders = true,
    auto_chroma = true,
    performance_guard = true,
    rife_clock_guard = true,
    rife_clock_guard_interval = 0.20,
    rife_clock_guard_start_delay = 3.0,
    rife_clock_guard_hard_hz = 1000,
    rife_clock_guard_hard_ratio = 8.0,
    rife_clock_guard_audio_change = 0.04,
    rife_clock_guard_avsync = 0.30,
    rife_clock_guard_bad_samples = 3,
    native_clock_guard_start_delay = 3.0,
    native_clock_guard_bad_samples = 2,
    guard_auto_recover = false,
    smart_deband = true,
    show_osd = false,
    medium_fsrcnnx_max_fps = 30.5,
    medium_downscale_max_fps = 30.5,
    high_fsrcnnx_max_fps = 60.5,
    high_downscale_max_fps = 60.5,
    shader_max_fps = 60.5,
    medium_chroma_max_pixel_rate = 130000000,
    high_chroma_max_pixel_rate = 260000000,
    medium_rife_fsrcnnx_max_pixel_rate = 130000000,
    high_rife_fsrcnnx_max_pixel_rate = 150000000,
    upper_high_rife_fsrcnnx_max_pixel_rate = 300000000,
    medium_rife_display_max_pixel_rate = 260000000,
    high_rife_display_max_pixel_rate = 520000000,
    upper_high_rife_1440p_display_max_pixel_rate = 900000000,
    deband_max_bpppf = 0.060,
    guard_interval = 2.0,
    guard_start_delay = 8.0,
    guard_change_cooldown = 8.0,
    guard_high_ratio = 0.78,
    guard_low_ratio = 0.50,
    guard_bad_samples = 2,
    guard_good_samples = 15,
    guard_drop_delta = 2,
}
options.read_options(o, 'adaptive_quality')

local valid_enhancement_modes = {off = true, auto = true, performance = true, quality = true}
local function normalize_enhancement_mode(value)
    value = tostring(value or ''):lower()
    return valid_enhancement_modes[value] and value or 'off'
end
o.superres_mode = normalize_enhancement_mode(o.superres_mode)
o.smooth_mode = normalize_enhancement_mode(o.smooth_mode)
o.unprotected_4k_extra_frames = math.max(0,
    math.min(64, math.floor(tonumber(o.unprotected_4k_extra_frames) or 16)))

local config_path = mp.command_native({'expand-path', '~~/script-opts/adaptive_quality.conf'})
mp.set_property_native('user-data/adaptive-quality/adapter-ready', 'no')
mp.set_property_native('user-data/video-enhancement/rife-spatial-compatible', 'waiting')
mp.set_property_native('user-data/video-enhancement/rife-spatial-detail',
    '等待原生空间画质基线')

local shader_spec_order = {
    'chroma', 'fsrcnnx_restore', 'fsrcnnx_upscale', 'superres', 'downscale',
}
local shader_specs = {
    chroma = {
        path = mp.command_native({'expand-path', '~~/shaders/igv/KrigBilateral.glsl'}),
        role = 'chroma', role_label = '色度重建', expected_hook = 'CHROMA',
    },
    superres = {
        path = mp.command_native({'expand-path', '~~/shaders/igv/SSimSuperRes.glsl'}),
        role = 'spatial-upscale', role_label = '轻量超分', expected_hook = 'POSTKERNEL',
    },
    downscale = {
        path = mp.command_native({'expand-path', '~~/shaders/igv/SSimDownscaler.glsl'}),
        role = 'spatial-downscale', role_label = '高质量缩小', expected_hook = 'POSTKERNEL',
    },
    fsrcnnx_restore = {
        path = mp.command_native({'expand-path', '~~/shaders/igv/FSRCNNX_x1_16-0-4-1_distort.glsl'}),
        role = 'spatial-restore', role_label = '细节修复', expected_hook = 'LUMA',
    },
    fsrcnnx_upscale = {
        path = mp.command_native({'expand-path', '~~/shaders/igv/FSRCNNX_x2_8-0-4-1.glsl'}),
        role = 'spatial-upscale', role_label = '高质量超分', expected_hook = 'LUMA',
    },
}
local shader_paths = {}
for name, spec in pairs(shader_specs) do shader_paths[name] = spec.path end
local shader_metadata = {}

local selected_gpu = nil
local selected_tier = 'balanced'
local adapter_managed_by_script = false
local managed_adapter_name = ''
local last_auto_shader_key = nil
local apply_serial = 0
local runtime_variants = {{}}
local active_variant = 1
-- Stable stages survive rebuilt/deduplicated plans within the current file.
local shader_guard_stage = 0
local smooth_guard_stage = 0
local guard_managed = false
local guard_ready_at = 0
local guard_bad_samples = 0
local guard_good_samples = 0
local guard_last_drops = 0
local guard_timer = nil
local shader_guard_managed = false
local smooth_guard_managed = false
local smooth_baseline = {
    video_sync = mp.get_property('video-sync', 'audio'),
    interpolation = mp.get_property_bool('interpolation', false),
    interpolation_threshold = mp.get_property_number('interpolation-threshold', 0.01) or 0.01,
    tscale = mp.get_property('tscale', 'oversample'),
    tscale_blur = mp.get_property_number('tscale-blur', 0) or 0,
}
local smooth_owned_values = nil
local smooth_runtime_variants = {{enabled = false, algorithm = 'off'}}
local smooth_active_variant = 1
local smooth_effective = false
local smooth_result_kind = 'source'
local last_metrics = nil
local schedule_apply
local rife_clock_timer = nil
local rife_clock_active = false
local rife_clock_fallback = false
local rife_clock_ready_at = 0
local rife_clock_bad_samples = 0
local rife_clock_reference_fps = 0
local rife_display_alignment_active = false
local hwdec_extra_frames_baseline = mp.get_property('hwdec-extra-frames', 'auto')
local hwdec_extra_frames_adjusted = false
local clock_diagnostic = {next_at = 0, events = 0, anomalies = 0, bad_samples = 0}
local native_clock = {latched = false, external = false, ready_at = 0, bad_samples = 0}
local native_compat = {}

local function configure_4k_hwdec_pool(required)
    if required then
        local desired = o.unprotected_4k_extra_frames
        if desired <= 0 then return false end
        local current = tonumber(mp.get_property('hwdec-extra-frames', 'auto'))
        if current and current >= desired then return false end
        mp.set_property('hwdec-extra-frames', tostring(desired))
        hwdec_extra_frames_adjusted = true
        mp.set_property_native('user-data/video-enhancement/hwdec-extra-frames', desired)
        msg.info(string.format('4K smooth playback reserved %d extra hardware decode frames', desired))
        return true
    end
    if not hwdec_extra_frames_adjusted then return false end
    mp.set_property('hwdec-extra-frames', hwdec_extra_frames_baseline)
    hwdec_extra_frames_adjusted = false
    mp.set_property_native('user-data/video-enhancement/hwdec-extra-frames',
        hwdec_extra_frames_baseline)
    return true
end

local function trim(s)
    return tostring(s or ''):gsub('^%s+', ''):gsub('%s+$', '')
end

local function set_native_if_changed(name, value)
    if mp.get_property_native(name) == value then return false end
    mp.set_property_native(name, value)
    return true
end

local function publish_rife_spatial_compatibility(compatible, detail)
    local value = compatible == true and 'yes'
        or compatible == false and 'no'
        or 'waiting'
    set_native_if_changed('user-data/video-enhancement/rife-spatial-compatible', value)
    set_native_if_changed('user-data/video-enhancement/rife-spatial-detail',
        detail or (value == 'yes' and 'RIFE 不降低当前空间画质基线'
            or value == 'no' and 'RIFE 会降低当前空间画质基线'
            or '等待原生空间画质基线'))
end

local function set_string_if_changed(name, value)
    value = tostring(value)
    if mp.get_property(name, '') == value then return false end
    mp.set_property(name, value)
    return true
end

local function set_bool_if_changed(name, value)
    value = value == true
    if mp.get_property_bool(name, false) == value then return false end
    mp.set_property_bool(name, value)
    return true
end

local function set_number_if_changed(name, value)
    value = tonumber(value) or 0
    local current = mp.get_property_number(name, value)
    if current and math.abs(current - value) < 0.000001 then return false end
    mp.set_property_number(name, value)
    return true
end

local enhancement_mode_labels = {
    off = '关闭',
    auto = '自动',
    performance = '性能优先',
    quality = '质量优先',
}

local function format_fps(value)
    value = tonumber(value) or 0
    if value <= 0 then return '未知' end
    local rounded = math.floor(value + 0.5)
    if math.abs(value - rounded) < 0.01 then return tostring(rounded) end
    return string.format('%.3f', value):gsub('0+$', ''):gsub('%.$', '')
end

local function persist_options(changes)
    local ok, err = persistence.update_options(config_path, changes)
    if not ok then
        msg.error('自适应画质设置未保存，原配置已保留：' .. tostring(err))
        mp.osd_message(i18n.t('自适应画质设置未保存，已保持原设置'), 4)
    elseif err then msg.warn(tostring(err)) end
    return ok == true
end

local function persist_mode_option(name, value)
    return persist_options({[name] = tostring(value)})
end

local function publish_requested_modes()
    mp.set_property_native('user-data/video-enhancement/superres-mode', o.superres_mode)
    mp.set_property_native('user-data/video-enhancement/superres-mode-label',
        enhancement_mode_labels[o.superres_mode])
    mp.set_property_native('user-data/video-enhancement/smooth-mode', o.smooth_mode)
    mp.set_property_native('user-data/video-enhancement/smooth-mode-label',
        enhancement_mode_labels[o.smooth_mode])
    mp.set_property_native('user-data/video-enhancement/protect-4k',
        o.protect_4k_smooth and 'yes' or 'no')
end

local function publish_superres_state(shaders, manual, reason)
    shaders = shaders or {}
    local active_roles, active_stages = {}, {}
    local seen_roles, seen_stages = {}, {}
    for _, path in ipairs(shaders) do
        local metadata = shader_metadata[path]
        local role = metadata and metadata.role_label or '外部 Shader'
        local stages = metadata and metadata.hooks or '未知阶段'
        if not seen_roles[role] then
            seen_roles[role] = true
            active_roles[#active_roles + 1] = role
        end
        if not seen_stages[stages] then
            seen_stages[stages] = true
            active_stages[#active_stages + 1] = stages
        end
    end
    set_native_if_changed('user-data/video-enhancement/shader-ownership',
        manual and 'user' or #shaders > 0 and 'system' or 'none')
    set_native_if_changed('user-data/video-enhancement/shader-active-roles',
        #active_roles > 0 and table.concat(active_roles, ' / ') or '无')
    set_native_if_changed('user-data/video-enhancement/shader-active-stages',
        #active_stages > 0 and table.concat(active_stages, ' / ') or '无')
    if mp.get_property_native(
        'user-data/video-enhancement/hq-superres-active') == 'yes' then
        local effective = 'AnimeJaNai TensorRT AI x2'
        local detail = mp.get_property_native(
            'user-data/video-enhancement/hq-superres-detail') or effective
        mp.set_property_native('user-data/video-enhancement/superres-effective', effective)
        mp.set_property_native('user-data/video-enhancement/superres-detail', detail)
        mp.set_property_native('user-data/video-enhancement/superres-active', 'yes')
        set_native_if_changed('user-data/video-enhancement/spatial-requested', o.superres_mode)
        set_native_if_changed('user-data/video-enhancement/spatial-effective-backend',
            'animejanai-tensorrt')
        set_native_if_changed('user-data/video-enhancement/spatial-reason-code', 'active-ai-superres')
        set_native_if_changed('user-data/video-enhancement/spatial-reason-detail', detail)
        return
    end
    local effective = '关闭'
    local active = false
    for _, path in ipairs(shaders) do
        if path == shader_paths.fsrcnnx_upscale then
            effective = 'FSRCNNX 高质量'
            active = true
            break
        elseif path == shader_paths.fsrcnnx_restore then
            effective = 'FSRCNNX 修复'
            active = true
        elseif path == shader_paths.superres and not active then
            effective = 'SSim 轻量'
            active = true
        end
    end

    if manual then
        effective = '手动着色器'
    elseif not active and o.superres_mode ~= 'off' then
        effective = reason or '当前无需放大'
    end

    local detail = effective
    if last_metrics and last_metrics.w > 0 and last_metrics.h > 0 then
        if active and last_metrics.display_w > 0 and last_metrics.display_h > 0 then
            detail = string.format('%d×%d → %d×%d · %s',
                last_metrics.w, last_metrics.h,
                last_metrics.display_w, last_metrics.display_h, effective)
        else
            detail = string.format('%d×%d · %s',
                last_metrics.w, last_metrics.h, effective)
        end
    end
    if active and reason then detail = detail .. ' · ' .. reason end
    mp.set_property_native('user-data/video-enhancement/superres-effective', effective)
    mp.set_property_native('user-data/video-enhancement/superres-detail', detail)
    mp.set_property_native('user-data/video-enhancement/superres-active', active and 'yes' or 'no')
    local backend = manual and 'user-shader'
        or effective:find('FSRCNNX', 1, true) and 'fsrcnnx'
        or effective:find('SSim', 1, true) and 'ssim'
        or 'none'
    local reason_code = manual and 'manual-owner'
        or active and reason and reason:find('补帧协同', 1, true)
            and 'active-coordinated-light'
        or active and 'active-managed-shader'
        or o.superres_mode == 'off' and 'user-disabled'
        or effective == '当前无需放大' and 'not-needed'
        or 'policy-fallback'
    set_native_if_changed('user-data/video-enhancement/spatial-requested', o.superres_mode)
    set_native_if_changed('user-data/video-enhancement/spatial-effective-backend', backend)
    set_native_if_changed('user-data/video-enhancement/spatial-reason-code', reason_code)
    set_native_if_changed('user-data/video-enhancement/spatial-reason-detail', detail)
end

local function publish_smooth_state(effective, detail, active, result_kind)
    smooth_effective = active == true
    smooth_result_kind = result_kind or (smooth_effective and 'native-display' or 'source')
    set_native_if_changed('user-data/video-enhancement/smooth-effective', effective or '关闭')
    set_native_if_changed('user-data/video-enhancement/smooth-detail', detail or effective or '关闭')
    set_native_if_changed('user-data/video-enhancement/smooth-active', smooth_effective and 'yes' or 'no')
    set_native_if_changed('user-data/video-enhancement/smooth-result-kind', smooth_result_kind)
    set_native_if_changed('user-data/video-enhancement/smooth-guard-level', smooth_active_variant - 1)
    local detail_text = tostring(detail or effective or '')
    local temporal_backend = smooth_result_kind == 'ai-fps' and 'rife'
        or smooth_effective and 'mpv-interpolation'
        or 'none'
    local reason_code = smooth_result_kind == 'ai-fps' and 'active-rife'
        or smooth_effective and 'active-display-resample'
        or o.smooth_mode == 'off' and 'user-disabled'
        or detail_text:find('音频直通保护', 1, true) and 'passthrough-guard'
        or detail_text:find('4K', 1, true) and 'uhd-guard'
        or detail_text:find('倍速', 1, true) and 'speed-guard'
        or detail_text:find('等待', 1, true) and 'detecting'
        or detail_text:find('帧率', 1, true) and 'cadence-not-needed'
        or detail_text:find('性能', 1, true) and 'runtime-budget'
        or 'policy-fallback'
    set_native_if_changed('user-data/video-enhancement/temporal-requested', o.smooth_mode)
    set_native_if_changed('user-data/video-enhancement/temporal-effective-backend',
        temporal_backend)
    set_native_if_changed('user-data/video-enhancement/temporal-reason-code', reason_code)
    set_native_if_changed('user-data/video-enhancement/temporal-reason-detail', detail_text)
end

local function file_exists(path)
    if type(path) ~= 'string' or path == '' then return false end
    local file = io.open(path, 'rb')
    if not file then return false end
    file:close()
    return true
end

local function parse_shader_metadata(spec)
    local file = io.open(spec.path, 'rb')
    if not file then
        return {state = 'missing', role = spec.role, role_label = spec.role_label,
            hooks = '', directives = 0}
    end
    local values = {HOOK = {}, BIND = {}, WHEN = {}, WIDTH = {}, HEIGHT = {}, SAVE = {}}
    local seen = {HOOK = {}, BIND = {}, WHEN = {}, WIDTH = {}, HEIGHT = {}, SAVE = {}}
    local directives = 0
    for line in file:lines() do
        local key, value = line:match('^//!([A-Z]+)%s+(.+)%s*$')
        if key and values[key] then
            directives = directives + 1
            value = trim(value)
            if value ~= '' and not seen[key][value] then
                seen[key][value] = true
                values[key][#values[key] + 1] = value
            end
        end
    end
    file:close()
    local hooks = table.concat(values.HOOK, '+')
    local expected = spec.expected_hook
    local valid_hook = expected == nil or seen.HOOK[expected] == true
    return {
        state = #values.HOOK > 0 and valid_hook and 'ready' or 'invalid-stage',
        role = spec.role,
        role_label = spec.role_label,
        hooks = hooks,
        directives = directives,
        bind_count = #values.BIND,
        when_count = #values.WHEN,
        size_rule_count = #values.WIDTH + #values.HEIGHT,
        save_count = #values.SAVE,
    }
end

local function publish_shader_capabilities()
    local registry, missing, invalid = {}, 0, 0
    shader_metadata = {}
    for _, name in ipairs(shader_spec_order) do
        local spec = shader_specs[name]
        local metadata = parse_shader_metadata(spec)
        shader_metadata[spec.path] = metadata
        if metadata.state == 'missing' then missing = missing + 1 end
        if metadata.state == 'invalid-stage' then invalid = invalid + 1 end
        registry[#registry + 1] = string.format(
            '%s=%s|role:%s|hook:%s|directives:%d',
            name, metadata.state, metadata.role,
            metadata.hooks ~= '' and metadata.hooks or 'none', metadata.directives)
    end
    local state = missing > 0 and 'missing'
        or invalid > 0 and 'invalid-stage'
        or 'ready'
    local detail = state == 'ready'
        and string.format('%d 个受管 Shader 已按 HOOK/BIND/WHEN/尺寸规则建档', #shader_spec_order)
        or string.format('Shader 能力异常：缺失 %d，阶段不匹配 %d', missing, invalid)
    set_native_if_changed('user-data/video-enhancement/shader-capability-state', state)
    set_native_if_changed('user-data/video-enhancement/shader-capability-detail', detail)
    set_native_if_changed('user-data/video-enhancement/shader-registry',
        table.concat(registry, ';'))
end

local function classify_gpu(name)
    local n = tostring(name or ''):lower()
    if n == '' or n:find('microsoft basic', 1, true) or n:find('remote display', 1, true) then
        return 'low', 0
    end

    if n:find('nvidia', 1, true) then
        local rtx = tonumber(n:match('rtx%s*(%d%d%d%d)'))
        if rtx then
            local class = rtx % 100
            if class >= 60 then return 'high', 4000 + rtx end
            return 'medium', 3000 + rtx
        end

        local gtx = tonumber(n:match('gtx%s*(%d%d%d%d?)'))
        if gtx then
            if gtx >= 1600 then return 'medium', 2600 + gtx end
            if gtx >= 1080 then return 'high', 2800 + gtx end
            if gtx >= 1060 then return 'medium', 2500 + gtx end
            if gtx >= 970 then return 'medium', 2300 + gtx end
            return 'low', 1200 + gtx
        end

        if n:match('%f[%a]mx%s*%d') or n:match('%f[%a]gt%s*%d') then
            return 'low', 1300
        end
        return 'medium', 2400
    end

    if n:find('amd', 1, true) or n:find('radeon', 1, true) then
        local rx = tonumber(n:match('rx%s*(%d%d%d%d?)'))
        if rx then
            if rx >= 5000 then
                if (rx % 1000) >= 600 then return 'high', 3800 + rx end
                return 'medium', 2800 + rx
            end
            if rx >= 570 then return 'medium', 2400 + rx end
            return 'low', 1400 + rx
        end

        local vega = tonumber(n:match('vega%s*(%d+)'))
        if vega and vega >= 56 then return 'high', 3500 + vega end
        if n:find('vega', 1, true) or n:find('radeon%(tm%) graphics') or
            n:match('radeon%s+%d+m') then
            return 'low', 1500
        end
        return 'balanced', 2000
    end

    if n:find('intel', 1, true) then
        local arc = n:find('arc', 1, true) and
            (tonumber(n:match('%f[%a]a%s*(%d+)')) or tonumber(n:match('arc.-(%d+)')))
        if arc then
            if arc >= 500 then return 'high', 3600 + arc end
            return 'medium', 2600 + arc
        end
        if n:find('arc', 1, true) then return 'medium', 2600 end
        return 'low', 1000
    end

    return o.unknown_tier, 1800
end

local function cache_path()
    local temp = trim(os.getenv('TEMP') or os.getenv('TMP'))
    if temp == '' then return nil end
    return temp .. '\\mpv_adaptive_quality_gpu_v2.txt'
end

local function read_gpu_cache()
    local path = cache_path()
    local file = path and io.open(path, 'rb') or nil
    if not file then return nil end

    local machine = trim(file:read('*l'))
    if machine == '' or machine:lower() ~= trim(os.getenv('COMPUTERNAME')):lower() then
        file:close()
        return nil
    end

    local result = {}
    for line in file:lines() do
        local name, ram = line:match('^(.-)\t(%d+)$')
        if name and name ~= '' then
            result[#result + 1] = {
                name = name,
                ram = tonumber(ram) or 0,
                index = #result,
            }
        end
    end
    file:close()
    return #result > 0 and result or nil
end

local function write_gpu_cache(gpus)
    local path = cache_path()
    local file = path and io.open(path, 'wb') or nil
    if not file then return end
    file:write(trim(os.getenv('COMPUTERNAME')), '\n')
    for _, gpu in ipairs(gpus) do
        file:write(tostring(gpu.name), '\t', tostring(gpu.ram or 0), '\n')
    end
    file:close()
end

local function query_windows_gpus()
    if not is_windows then return nil end
    local cached = read_gpu_cache()
    if cached then return cached end

    local ps = [[$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $all = @(Get-CimInstance Win32_VideoController); $pci = @($all | Where-Object { $_.PNPDeviceID -like "PCI\*" }); $items = if ($pci.Count -gt 0) { $pci } else { $all }; $items | ForEach-Object { $n = ($_.Name -replace "[`r`n`t|]", " "); Write-Output ($n + "`t" + [string]([uint64]$_.AdapterRAM)) }]]
    local result = mp.command_native({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {'powershell', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', ps},
    })

    if type(result) ~= 'table' or result.status ~= 0 then
        msg.warn('GPU detection failed: ' .. tostring(result and result.stderr or 'unknown error'))
        return nil
    end

    local gpus = {}
    for line in tostring(result.stdout or ''):gmatch('[^\r\n]+') do
        local name, ram = line:match('^(.-)\t(%d+)$')
        if name and trim(name) ~= '' then
            gpus[#gpus + 1] = {
                name = trim(name),
                ram = tonumber(ram) or 0,
                index = #gpus,
            }
        end
    end
    if #gpus > 0 then write_gpu_cache(gpus) end
    return #gpus > 0 and gpus or nil
end

local function choose_gpu(gpus)
    local best = nil
    for _, gpu in ipairs(gpus or {}) do
        local tier, score = classify_gpu(gpu.name)
        gpu.tier = tier
        gpu.score = score + math.min((gpu.ram or 0) / (1024 * 1024 * 1024), 4)
        if not best or gpu.score > best.score then best = gpu end
    end
    return best
end

local function find_configured_gpu(gpus, configured_name)
    local wanted = trim(configured_name):lower()
    if wanted == '' then return nil end

    local function classify_configured(gpu)
        local tier, score = classify_gpu(gpu.name)
        gpu.tier = tier
        gpu.score = score + math.min((gpu.ram or 0) / (1024 * 1024 * 1024), 4)
        return gpu
    end

    -- mpv accepts an adapter name substring. Prefer an exact match, then use
    -- the same case-insensitive containment rule for capability classification.
    for _, gpu in ipairs(gpus or {}) do
        if trim(gpu.name):lower() == wanted then return classify_configured(gpu) end
    end
    for _, gpu in ipairs(gpus or {}) do
        local candidate = trim(gpu.name):lower()
        if candidate:find(wanted, 1, true) or wanted:find(candidate, 1, true) then
            return classify_configured(gpu)
        end
    end
    local tier, score = classify_gpu(configured_name)
    return {
        name = trim(configured_name),
        ram = 0,
        index = -1,
        tier = tier,
        score = score,
    }
end

local function publish_state(profile, shaders)
    mp.set_property_native('user-data/adaptive-quality/gpu', selected_gpu and selected_gpu.name or 'unknown')
    mp.set_property_native('user-data/adaptive-quality/gpu-index',
        selected_gpu and selected_gpu.index or -1)
    mp.set_property_native('user-data/adaptive-quality/gpu-memory',
        selected_gpu and selected_gpu.ram or 0)
    mp.set_property_native('user-data/adaptive-quality/tier', selected_tier)
    mp.set_property_native('user-data/adaptive-quality/profile', profile or '')
    mp.set_property_native('user-data/adaptive-quality/shaders', shaders or '')
end

local function initialize_gpu()
    local override = trim(o.tier):lower()
    local gpus = query_windows_gpus()
    local configured_adapter = trim(mp.get_property('d3d11-adapter', ''))
    local has_manual_adapter = configured_adapter ~= '' and not (
        adapter_managed_by_script and configured_adapter == managed_adapter_name)

    if has_manual_adapter then
        selected_gpu = find_configured_gpu(gpus, configured_adapter)
        adapter_managed_by_script = false
        managed_adapter_name = ''
    else
        selected_gpu = choose_gpu(gpus)
    end
    selected_tier = override ~= '' and override ~= 'auto'
        and override
        or (selected_gpu and selected_gpu.tier or o.unknown_tier)

    if selected_tier ~= 'low' and selected_tier ~= 'balanced' and
        selected_tier ~= 'medium' and selected_tier ~= 'high' then
        selected_tier = 'balanced'
    end

    if not has_manual_adapter and o.auto_select_adapter and selected_gpu and
        mp.get_property('gpu-api', 'auto') == 'd3d11' then
        mp.set_property('d3d11-adapter', selected_gpu.name)
        adapter_managed_by_script = true
        managed_adapter_name = selected_gpu.name
    end

    publish_shader_capabilities()
    publish_state('waiting', '')
    publish_requested_modes()
    publish_superres_state({}, false, '等待视频')
    publish_smooth_state('等待视频', '等待视频与显示器信息', false)
    mp.set_property_native('user-data/adaptive-quality/adapter-ready', 'yes')
    mp.set_property_native('user-data/startup/ready/gpu', 'yes')
    msg.info(string.format('GPU=%s, adaptive tier=%s, adapter policy=%s',
        selected_gpu and selected_gpu.name or 'unknown', selected_tier,
        has_manual_adapter and 'manual' or (adapter_managed_by_script and 'automatic' or 'system')))
    if mp.get_property('gpu-api', '') == 'd3d11'
        and mp.get_property('hwdec', '') == 'nvdec' then
        set_native_if_changed('user-data/video-enhancement/decode-compatibility',
            'd3d11-native-nvdec-incompatible')
        msg.warn('Native nvdec cannot interoperate with D3D11; mpv will use its decoder fallback. Configuration unchanged.')
    end
end

local function shader_key(list)
    return table.concat(list or {}, '\31')
end

local function current_shader_key()
    local shaders = mp.get_property_native('glsl-shaders', {})
    if type(shaders) ~= 'table' then return tostring(shaders or '') end
    return shader_key(shaders)
end

local function shader_label(path)
    if path == shader_paths.chroma then return 'KrigBilateral' end
    if path == shader_paths.superres then return 'SSimSuperRes' end
    if path == shader_paths.downscale then return 'SSimDownscaler' end
    if path == shader_paths.fsrcnnx_restore then return 'FSRCNNX-Restore' end
    if path == shader_paths.fsrcnnx_upscale then return 'FSRCNNX-x2' end
    return path:match('([^/\\]+)$') or path
end

local function shader_names(shaders)
    local names = {}
    for _, path in ipairs(shaders or {}) do
        names[#names + 1] = path:match('([^/\\]+)$') or path
    end
    return table.concat(names, ';')
end

local function profile_for(shaders, variant)
    local profile = selected_tier
    for _, path in ipairs(shaders or {}) do
        profile = profile .. '+' .. shader_label(path)
    end
    if variant and variant > 1 then
        profile = profile .. '+guard' .. tostring(variant - 1)
    end
    return profile
end

local function append_unique(list, value)
    for _, item in ipairs(list) do
        if item == value then return end
    end
    list[#list + 1] = value
end

local function build_variants(full, is_upscale)
    local variants = {}
    local seen = {}
    local function add_variant(source, stage)
        local copy = {}
        for _, path in ipairs(source) do copy[#copy + 1] = path end
        local key = shader_key(copy)
        if not seen[key] then
            copy.guard_stage = stage
            copy.guard_max_stage = stage
            seen[key] = copy
            variants[#variants + 1] = copy
        else
            seen[key].guard_max_stage = stage
        end
    end

    add_variant(full, 0)

    -- First sacrifice the subtle chroma refinement while retaining the main
    -- luma scaler/restoration shader.
    local without_chroma = {}
    for _, path in ipairs(full) do
        if path ~= shader_paths.chroma then without_chroma[#without_chroma + 1] = path end
    end
    add_variant(without_chroma, 1)

    -- If FSRCNNX is too expensive during a real workload, retain the lighter
    -- SSim correction when the image is actually being enlarged.
    local light = {}
    for _, path in ipairs(without_chroma) do
        if path == shader_paths.superres then
            append_unique(light, path)
        elseif (path == shader_paths.fsrcnnx_restore or path == shader_paths.fsrcnnx_upscale)
            and is_upscale then
            append_unique(light, shader_paths.superres)
        end
    end
    add_variant(light, 2)
    add_variant({}, 3)
    return variants
end

local function guarded_variant(variants, stage)
    for index, variant in ipairs(variants) do
        if (variant.guard_max_stage or variant.guard_stage or 0) >= stage then return index end
    end
    return #variants
end

local function reset_quality_protection()
    shader_guard_stage = 0
    smooth_guard_stage = 0
end

local function automatic_fsrcnnx_is_baseline(w, h, fps, meaningful_upscale)
    if not o.auto_shaders or not meaningful_upscale or o.superres_mode == 'off'
        or o.superres_mode == 'performance' or selected_tier == 'low'
        or selected_tier == 'balanced' then
        return false, 0
    end
    local tier_limit = selected_tier == 'high' and o.high_fsrcnnx_max_fps
        or o.medium_fsrcnnx_max_fps
    if fps <= 0 or fps > tier_limit or fps > o.shader_max_fps then
        return false, tier_limit
    end
    local is_sd = w > 0 and h > 0 and w <= 1280 and h <= 720
    if o.superres_mode == 'quality' then
        return is_sd or (w <= 1920 and h <= 1080), tier_limit
    end
    return o.superres_mode == 'auto' and is_sd, tier_limit
end

local function set_auto_shaders(shaders)
    local current = current_shader_key()
    local user_overrode = last_auto_shader_key ~= nil
        and current ~= last_auto_shader_key
        or last_auto_shader_key == nil and current ~= ''
    if user_overrode then
        publish_state('manual', current)
        return false
    end

    local valid = {}
    for _, path in ipairs(shaders) do
        if file_exists(path) then valid[#valid + 1] = path end
    end
    mp.set_property_native('glsl-shaders', valid)
    last_auto_shader_key = current_shader_key()
    return true
end

local function drop_count()
    return mp.get_property_number('frame-drop-count', 0) or 0
end

local function publish_guard(ratio, state)
    mp.set_property_native('user-data/adaptive-quality/guard-level',
        (active_variant - 1) + (smooth_active_variant - 1))
    mp.set_property_native('user-data/adaptive-quality/guard-state', state or 'stable')
    mp.set_property_native('user-data/adaptive-quality/render-ratio', ratio or 0)
    mp.set_property_native('user-data/video-enhancement/smooth-guard-level', smooth_active_variant - 1)
end

local function reset_guard_window(delay)
    guard_bad_samples = 0
    guard_good_samples = 0
    guard_last_drops = drop_count()
    guard_ready_at = mp.get_time() + math.max(delay or 0, 0)
end

local function apply_variant(index, reason)
    index = math.max(1, math.min(index, #runtime_variants))
    local shaders = runtime_variants[index] or {}
    local managed = set_auto_shaders(shaders)
    shader_guard_managed = managed
    guard_managed = shader_guard_managed or smooth_guard_managed
    if not managed then
        publish_superres_state({}, true)
        if not smooth_guard_managed then publish_guard(0, 'manual') end
        return false
    end

    active_variant = index
    if reason == 'overload' or reason == 'recovered' then
        shader_guard_stage = shaders.guard_stage or 0
    end
    publish_state(profile_for(shaders, index), shader_names(shaders))
    local spatial_detail = tostring(mp.get_property_native(
        'user-data/video-enhancement/rife-spatial-detail') or '')
    local ai_state = mp.get_property_native(
        'user-data/video-enhancement/ai-state') or 'idle'
    local shader_list = shader_key(shaders)
    local light_only = shader_list:find(shader_paths.superres, 1, true)
        and not shader_list:find(shader_paths.fsrcnnx_restore, 1, true)
        and not shader_list:find(shader_paths.fsrcnnx_upscale, 1, true)
    local coordinated_reason = (ai_state == 'starting' or ai_state == 'active')
        and light_only and spatial_detail:find('补帧协同', 1, true)
        and '补帧协同：重型超分已切换轻量增强' or nil
    publish_superres_state(shaders, false,
        index > 1 and '性能保护已降级' or coordinated_reason)
    publish_guard(0, index == 1 and 'full' or 'reduced')
    reset_guard_window(o.guard_change_cooldown)

    if reason and reason ~= 'initial' then
        msg.info(string.format('performance guard %s: level=%d, profile=%s',
            reason, index - 1, profile_for(shaders, index)))
    end

    if o.show_osd and reason and reason ~= 'initial' then
        local action = reason == 'recovered' and '恢复一级' or '降低一级'
        mp.osd_message(string.format(i18n.t('自适应画质：%s\n%s'), i18n.t(action), profile_for(shaders, index)), 2)
    end
    return true
end

local deband_properties = {
    'deband', 'deband-iterations', 'deband-threshold', 'deband-range', 'deband-grain',
}
local configured_deband_manual = mp.get_property_bool('deband', false)
local deband_manual_override = configured_deband_manual
local deband_owned_values = {}
local function reset_deband_ownership()
    deband_manual_override = configured_deband_manual
    for _, name in ipairs(deband_properties) do
        deband_owned_values[name] = mp.get_property_native(name)
    end
end
reset_deband_ownership()

local function apply_smart_deband(w, h, fps, is_8k)
    local bitrate = mp.get_property_number('video-bitrate', 0) or 0
    local average_bpp = mp.get_property_number('video-params/average-bpp', 999) or 999
    local format = (mp.get_property('video-params/pixelformat', '') .. ' ' ..
        mp.get_property('video-params/hw-pixelformat', '')):lower()
    local gamma = mp.get_property('video-params/gamma', ''):lower()
    local high_depth = format:find('p010', 1, true) or format:find('p012', 1, true) or
        format:find('10', 1, true) or format:find('12', 1, true) or format:find('16', 1, true)
    local bpppf = 0
    if bitrate > 0 and w > 0 and h > 0 and fps > 0 then
        bpppf = bitrate / (w * h * fps)
    end

    if not o.smart_deband or deband_manual_override then
        set_native_if_changed('user-data/adaptive-quality/deband',
            deband_manual_override and 'manual' or 'disabled')
        set_native_if_changed('user-data/adaptive-quality/deband-bpppf', bpppf)
        return
    end

    local enabled = selected_tier ~= 'low' and not is_8k and
        gamma ~= 'pq' and gamma ~= 'hlg' and not high_depth and average_bpp < 24 and
        bpppf > 0 and bpppf <= o.deband_max_bpppf

    deband_owned_values.deband = enabled
    if enabled then
        deband_owned_values['deband-iterations'] = 1
        deband_owned_values['deband-threshold'] = 48
        deband_owned_values['deband-range'] = 16
        deband_owned_values['deband-grain'] = 16
    end
    mp.set_property_bool('deband', enabled)
    if enabled then
        mp.set_property_number('deband-iterations', 1)
        mp.set_property_number('deband-threshold', 48)
        mp.set_property_number('deband-range', 16)
        mp.set_property_number('deband-grain', 16)
    end
    mp.set_property_native('user-data/adaptive-quality/deband', enabled and 'low-bitrate' or 'off')
    mp.set_property_native('user-data/adaptive-quality/deband-bpppf', bpppf)
end

-- The enhancer only restores properties it still owns. Repeated "off"
-- evaluation must not reset timing selected later by danmaku or the user.
local smooth_properties = {
    {'video-sync', 'video_sync', 'string'},
    {'interpolation', 'interpolation', 'bool'},
    {'interpolation-threshold', 'interpolation_threshold', 'number'},
    {'tscale', 'tscale', 'string'},
    {'tscale-blur', 'tscale_blur', 'number'},
}
local function smooth_property_value(spec)
    if spec[3] == 'bool' then return mp.get_property_bool(spec[1], false) end
    if spec[3] == 'number' then return mp.get_property_number(spec[1], 0) end
    return mp.get_property(spec[1], '')
end
local function acquire_smooth_properties()
    if not smooth_owned_values then
        -- Missing mpv properties return nil plus an error string. Keep only
        -- the value so tonumber does not treat that string as a numeric base.
        local generation = tonumber((mp.get_property_native(
            'user-data/video-enhancement/sync-generation'))) or 0
        set_native_if_changed('user-data/video-enhancement/sync-generation', generation + 1)
    end
    smooth_owned_values = smooth_owned_values or {}
    -- Publish before modifying timing so the overlay can yield cooperatively,
    -- without classifying this automatic change as a manual user override.
    set_native_if_changed('user-data/video-enhancement/sync-managed', 'yes')
end
local function record_smooth_properties()
    for _, spec in ipairs(smooth_properties) do
        smooth_owned_values[spec[1]] = smooth_property_value(spec)
    end
end
local function restore_smooth_properties()
    if not smooth_owned_values then return end
    local external_sync = mp.get_property('video-sync', '')
        ~= smooth_owned_values['video-sync']
    for _, spec in ipairs(smooth_properties) do
        local name, key, kind = spec[1], spec[2], spec[3]
        if smooth_property_value(spec) == smooth_owned_values[name] then
            if kind == 'bool' then set_bool_if_changed(name, smooth_baseline[key])
            elseif kind == 'number' then set_number_if_changed(name, smooth_baseline[key])
            else set_string_if_changed(name, smooth_baseline[key]) end
        end
    end
    smooth_owned_values = nil
    set_native_if_changed('user-data/video-enhancement/sync-managed',
        external_sync and 'external' or 'no')
end

local function audio_is_passthrough()
    -- The menu records a preference; AAC/PCM remains ordinary audio even
    -- while that preference is enabled. Protect only the actual bitstream.
    local format = mp.get_property('audio-out-params/format', ''):lower()
    if format == '' then format = mp.get_property('audio-params/format', ''):lower() end
    return format:find('spdif-', 1, true) == 1 or format:find('iec61937', 1, true) ~= nil
end

local function reset_rife_clock_guard()
    rife_clock_active = false
    rife_clock_fallback = false
    rife_clock_ready_at = 0
    rife_clock_bad_samples = 0
    rife_clock_reference_fps = 0
    rife_display_alignment_active = false
    mp.set_property_native('user-data/video-enhancement/rife-clock-guard', 'idle')
    mp.set_property_native('user-data/video-enhancement/rife-clock-detail', '')
end

local function arm_rife_clock_guard()
    if rife_clock_active then return end
    rife_clock_active = true
    rife_clock_ready_at = mp.get_time() + math.max(0, o.rife_clock_guard_start_delay)
    rife_clock_bad_samples = 0
    rife_clock_reference_fps = mp.get_property_number('display-fps', 0) or 0
    mp.set_property_native('user-data/video-enhancement/rife-clock-guard',
        rife_clock_fallback and 'protected' or 'stable')
end

local function trip_rife_clock_guard(reason)
    if rife_clock_fallback then return end
    rife_clock_fallback = true
    rife_clock_bad_samples = 0
    -- A native failure already holds audio/off for this file. Restoring an
    -- old display-sync baseline here would undo that independent protection.
    if not native_clock.latched and not native_clock.preprotected then restore_smooth_properties() end
    mp.set_property_native('user-data/video-enhancement/rife-clock-guard', 'protected')
    mp.set_property_native('user-data/video-enhancement/rife-clock-detail', reason)
    msg.warn('RIFE display clock protection: ' .. reason)
    if schedule_apply then schedule_apply() end
end

local function clock_number(name)
    local value = mp.get_property_number(name, nil)
    if value and value == value and math.abs(value) < math.huge then return value end
    return nil
end

local function clock_token(name)
    local value = mp.get_property_native(name)
    if type(value) ~= 'string' then value = mp.get_property(name, '') end
    -- Diagnostics must never copy a media path, URL or filter option string.
    if type(value) == 'string' and #value <= 48 and value:match('^[%w_-]+$') then return value end
    return 'unknown'
end

local function native_compat_context()
    local api = mp.get_property('gpu-api', '')
    local adapter = trim(mp.get_property('d3d11-adapter', ''))
    local version = trim(mp.get_property('mpv-version', ''))
    local vo = trim(mp.get_property('current-vo', ''))
    local key = table.concat({api, adapter, version, vo}, '\31')
    if native_compat.checked_key == key then return key end
    native_compat.checked_key = key
    native_compat.signature = nil
    -- The policy GPU is not necessarily the renderer, particularly on hybrid
    -- or Vulkan systems. Persist only an explicitly selected, unique adapter.
    if api ~= 'd3d11' or adapter == '' or version == '' or vo == '' then return key end
    local local_data = trim(os.getenv('LOCALAPPDATA'))
    if local_data == '' then return key end
    local ps = [[# mpv-native-clock-device-v1
$ErrorActionPreference='Stop'; $OutputEncoding=[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); Get-CimInstance Win32_VideoController -OperationTimeoutSec 3 | ForEach-Object { $n=$_.Name -replace "[`r`n`t]", " "; Write-Output ($n + "`t" + $_.PNPDeviceID + "`t" + $_.DriverVersion) }]]
    local ok, result = pcall(mp.command_native, {name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = {'powershell', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', ps}})
    if not ok or type(result) ~= 'table' or result.status ~= 0 then return key end
    local matches = {}
    for line in tostring(result.stdout or ''):gmatch('[^\r\n]+') do
        local name, identity, driver = line:match('^([^\t]+)\t([^\t]+)\t([^\t]+)$')
        if name and trim(name):lower():find(adapter:lower(), 1, true) then
            matches[#matches + 1] = {identity = trim(identity), driver = trim(driver),
                gpu_api = api, core = version .. '|' .. vo, policy = 1}
        end
    end
    if #matches ~= 1 then return key end
    if not native_compat.store then
        local loaded_ok, module = pcall(dofile, mp.command_native(
            {'expand-path', '~~/script-modules/native-clock-compat.lua'}))
        if not loaded_ok or type(module) ~= 'table' then return key end
        native_compat.store = module.new({path = local_data .. '/mpv-Uperfic-native-clock-compat-v1.json',
            machine = os.getenv('COMPUTERNAME'), log = function(reason)
                msg.warn('Native clock compatibility cache: ' .. tostring(reason))
            end})
        native_compat.store:load()
    end
    native_compat.signature = matches[1]
    return key
end

local function native_compat_matches()
    local key = native_compat_context()
    if native_compat.skipped_key == key then return false end
    return native_compat.session_key == key or (native_compat.store
        and native_compat.signature and native_compat.store:matches(native_compat.signature))
end

local function remember_native_compat()
    local key = native_compat_context()
    native_compat.session_key = key
    native_compat.skipped_key = nil
    local saved = false
    if native_compat.store and native_compat.signature then
        local _, persisted = native_compat.store:remember(native_compat.signature)
        saved = persisted == true
    end
    set_native_if_changed('user-data/video-enhancement/native-clock-compat',
        saved and 'remembered' or 'session')
    return saved
end

local function native_clock_held()
    return native_clock.latched or native_clock.preprotected
end

local function cool_native_clock()
    native_clock.previous = nil
    native_clock.bad_samples = 0
    native_clock.ready_at = mp.get_time() + math.max(0, o.native_clock_guard_start_delay)
end

local function reset_native_clock()
    native_clock = {latched = false, external = false, ready_at = 0, bad_samples = 0}
    cool_native_clock()
    set_native_if_changed('user-data/video-enhancement/native-clock-guard', 'idle')
    set_native_if_changed('user-data/video-enhancement/native-clock-detail', '')
end

local function hold_native_audio_clock()
    if not native_clock_held() or native_clock.external then return false end
    local sync = mp.get_property('video-sync', '')
    local interpolation = mp.get_property_bool('interpolation', false)
    local owned = smooth_owned_values
    if (owned and (sync ~= owned['video-sync'] or interpolation ~= owned.interpolation))
        or (not owned and (sync ~= 'audio' or interpolation)) then
        -- A later explicit timing change belongs to its caller. Do not absorb
        -- it into the enhancer's owned table on a queued quality refresh.
        native_clock.external = true
        set_native_if_changed('user-data/video-enhancement/native-clock-guard', 'external')
        set_native_if_changed('user-data/video-enhancement/sync-managed', 'external')
        return false
    end
    acquire_smooth_properties()
    set_string_if_changed('video-sync', 'audio')
    set_bool_if_changed('interpolation', false)
    -- Retain ownership of only what this protection changed. In particular,
    -- never capture a user's later tscale/threshold override while holding it.
    smooth_owned_values['video-sync'] = 'audio'
    smooth_owned_values.interpolation = false
    return true
end

local function publish_native_clock_state()
    publish_smooth_state(native_clock.external and '外部同步'
            or native_clock.preprotected and '本机同步兼容' or '同步保护',
        native_clock.external and (native_clock.preprotected
            and '本机同步兼容记录有效 · 当前同步设置由外部接管'
            or '本片已检测到原生同步异常 · 当前同步设置由外部接管')
            or native_clock.detail, false, 'source')
end

local function apply_native_compat()
    if native_clock_held() or not o.rife_clock_guard or o.smooth_mode == 'off'
        or not native_compat_matches() then return end
    -- Acquire at the normal enhancement entry, before any native display
    -- interpolation request. This is a remembered policy, not a new fault.
    native_clock.preprotected = true
    native_clock.detail = '本机同步兼容已启用 · AI 准备期间保持普通播放，真实 AI 可自动接入'
    if smooth_owned_values and (mp.get_property('video-sync', '') ~= smooth_owned_values['video-sync']
        or mp.get_property_bool('interpolation', false) ~= smooth_owned_values.interpolation) then
        native_clock.external = true
        set_native_if_changed('user-data/video-enhancement/native-clock-guard', 'external')
        set_native_if_changed('user-data/video-enhancement/sync-managed', 'external')
        return
    end
    acquire_smooth_properties()
    set_string_if_changed('video-sync', 'audio')
    set_bool_if_changed('interpolation', false)
    smooth_owned_values['video-sync'] = 'audio'
    smooth_owned_values.interpolation = false
    set_native_if_changed('user-data/video-enhancement/native-clock-guard', 'preprotected')
    set_native_if_changed('user-data/video-enhancement/native-clock-detail', native_clock.detail)
    set_native_if_changed('user-data/video-enhancement/native-clock-compat', 'active')
end

local function monitor_native_clock(sample)
    if native_clock.latched then return end
    local owned = smooth_owned_values
    local eligible = sample.ai_state == 'native' and sample.backend == 'mpv-native'
        and mp.get_property_native('user-data/video-enhancement/ai-active') == 'no'
        and not sample.ai_filter and sample.display_sync_active
        and sample.sync == 'display-resample' and sample.interpolation
        and owned and owned['video-sync'] == sample.sync
        and owned.interpolation == sample.interpolation and owned.tscale == sample.tscale
        and (smooth_result_kind == 'native-display')
        and sample.speed and math.abs(sample.speed - 1) <= 0.001
        and sample.time_pos and sample.audio_pts and sample.avsync
    if not eligible or sample.wall < native_clock.ready_at then
        native_clock.previous = nil
        native_clock.bad_samples = 0
        return
    end
    local previous = native_clock.previous
    native_clock.previous = sample
    if not previous then return end
    local elapsed = sample.wall - previous.wall
    local video = sample.time_pos - previous.time_pos
    local audio = sample.audio_pts - previous.audio_pts
    local valid = elapsed >= 0.75 and elapsed <= 2.5 and video >= 0 and audio >= 0
        and previous.speed and math.abs(previous.speed - sample.speed) <= 0.001
    local fast = valid and audio >= elapsed * 0.8 and audio <= elapsed * 1.2
        and video > elapsed * 1.35 and video > audio * 1.35
        and sample.avsync < -0.5 and sample.avsync - previous.avsync < -0.15 * elapsed
    native_clock.bad_samples = fast and native_clock.bad_samples + 1 or 0
    if native_clock.bad_samples < math.max(2, o.native_clock_guard_bad_samples) then return end
    native_clock.latched = true
    native_clock.previous = nil
    native_clock.detail = string.format(
        '原生显示同步持续快进（视频 %.2f× / 音频 %.2f× / A-V %.3fs），本片改用音频同步',
        video / elapsed, audio / elapsed, sample.avsync)
    local held = hold_native_audio_clock()
    smooth_guard_managed = false
    guard_managed = shader_guard_managed
    smooth_runtime_variants = {{enabled = false, algorithm = 'off'}}
    smooth_active_variant = 1
    if held then
        set_native_if_changed('user-data/video-enhancement/native-clock-guard', 'protected')
        remember_native_compat()
    end
    set_native_if_changed('user-data/video-enhancement/native-clock-detail', native_clock.detail)
    publish_native_clock_state()
    msg.warn('Native display clock protection: ' .. native_clock.detail)
    if held then
        mp.osd_message(i18n.t('检测到原生平滑持续快进，已关闭本片基础平滑；仍可手动试跑 AI'), 4)
    end
    if schedule_apply then schedule_apply() end
end

local function publish_clock_diagnostic(event, sample)
    local abnormal = event == 'sustained-clock-values'
    if abnormal then
        if clock_diagnostic.anomalies >= 2 then return end
        clock_diagnostic.anomalies = clock_diagnostic.anomalies + 1
    else
        if clock_diagnostic.events >= 6 then return end
        clock_diagnostic.events = clock_diagnostic.events + 1
    end
    sample.event = event
    sample.observed_only = true
    set_native_if_changed('user-data/video-enhancement/display-clock-diagnostic', sample)
    local function number(value) return value and string.format('%.4f', value) or 'unavailable' end
    msg.info(string.format(
        'Display clock diagnostic (%s, observation only): AI=%s, prepare=%s, backend=%s, sync=%s, display-sync-active=%s, interpolation=%s, tscale=%s, vf=%d, AI-filter=%s, source=%s, filtered=%s, display=%s, estimated-display=%s, speed=%s, audio-correction=%s, video-correction=%s, A-V=%s, time-pos=%s, audio-pts=%s, hwdec=%s/%s, gpu-api=%s',
        event, sample.ai_state, sample.prepare_state, sample.backend, sample.sync,
        sample.display_sync_active and 'yes' or 'no', sample.interpolation and 'yes' or 'no',
        sample.tscale, sample.vf_count, sample.ai_filter and 'yes' or 'no',
        number(sample.source_fps), number(sample.filtered_fps), number(sample.display_fps),
        number(sample.estimated_display_fps), number(sample.speed),
        number(sample.audio_correction), number(sample.video_correction), number(sample.avsync),
        number(sample.time_pos), number(sample.audio_pts), sample.hwdec_requested, sample.hwdec_current, sample.gpu_api))
end

local function reset_clock_diagnostic()
    clock_diagnostic = {next_at = 0, events = 0, anomalies = 0, bad_samples = 0}
    set_native_if_changed('user-data/video-enhancement/display-clock-diagnostic', nil)
end

local function diagnose_display_clock()
    local now = mp.get_time()
    if now < clock_diagnostic.next_at then return end
    clock_diagnostic.next_at = now + 1
    local owned = smooth_owned_values
        and mp.get_property('video-sync', '') == smooth_owned_values['video-sync']
        and smooth_owned_values['video-sync'] == 'display-resample'
    if not owned or not mp.get_property_native('vid') then
        clock_diagnostic.key = nil
        clock_diagnostic.bad_samples = 0
        clock_diagnostic.abnormal = false
        native_clock.previous = nil
        native_clock.bad_samples = 0
        return
    end
    local suspended = mp.get_property_bool('pause', false)
        or mp.get_property_bool('paused-for-cache', false)
        or mp.get_property_bool('seeking', false)
        or mp.get_property_bool('core-idle', false)
    if suspended then
        clock_diagnostic.bad_samples = 0
        cool_native_clock()
        return
    end
    local vf_count, ai_filter = 0, false
    local filters = mp.get_property_native('vf', {})
    if type(filters) == 'table' then
        vf_count = #filters
        for _, filter in ipairs(filters) do
            if type(filter) == 'table' and filter.label == 'uperfic_ai' then ai_filter = true end
        end
    end
    local sample = {
        wall = now,
        ai_state = clock_token('user-data/video-enhancement/ai-state'),
        prepare_state = clock_token('user-data/video-enhancement/ai-prepare-state'),
        backend = clock_token('user-data/video-enhancement/ai-effective-backend'),
        sync = clock_token('video-sync'), tscale = clock_token('tscale'),
        display_sync_active = mp.get_property_bool('display-sync-active', false),
        interpolation = mp.get_property_bool('interpolation', false),
        vf_count = vf_count, ai_filter = ai_filter,
        source_fps = clock_number('container-fps'), filtered_fps = clock_number('estimated-vf-fps'),
        display_fps = clock_number('display-fps'),
        estimated_display_fps = clock_number('estimated-display-fps'),
        speed = clock_number('speed'), audio_correction = clock_number('audio-speed-correction'),
        video_correction = clock_number('video-speed-correction'), avsync = clock_number('avsync'),
        time_pos = clock_number('time-pos'), audio_pts = clock_number('audio-pts'),
        hwdec_requested = clock_token('hwdec'), hwdec_current = clock_token('hwdec-current'),
        gpu_api = clock_token('gpu-api'),
    }
    local key = table.concat({sample.ai_state, sample.prepare_state, sample.backend,
        sample.sync, tostring(sample.display_sync_active), tostring(sample.interpolation),
        sample.tscale, tostring(ai_filter), sample.hwdec_current}, '|')
    if key ~= clock_diagnostic.key then
        publish_clock_diagnostic(clock_diagnostic.key and 'transition' or 'managed-start', sample)
        clock_diagnostic.key = key
    end
    local correction = sample.audio_correction
    local bad = (correction and correction > 0
            and math.abs(correction - 1) >= math.max(0.001, o.rife_clock_guard_audio_change))
        or (sample.avsync and math.abs(sample.avsync) >= math.max(0.05, o.rife_clock_guard_avsync))
    clock_diagnostic.bad_samples = bad and clock_diagnostic.bad_samples + 1 or 0
    local abnormal = clock_diagnostic.bad_samples >= math.max(1, o.rife_clock_guard_bad_samples)
    if abnormal and not clock_diagnostic.abnormal then
        publish_clock_diagnostic('sustained-clock-values', sample)
    end
    clock_diagnostic.abnormal = abnormal
    monitor_native_clock(sample)
end

local function monitor_rife_clock()
    -- Reuse the existing timer, gate reads to 1 Hz, and bound event logs per file.
    -- Diagnostics remain observation-only; a separate conservative native
    -- guard requires sustained, independently advancing video/audio evidence.
    diagnose_display_clock()
    if not o.rife_clock_guard or not rife_clock_active or rife_clock_fallback
        or audio_is_passthrough() then
        return
    end
    if mp.get_property_bool('pause', false)
        or mp.get_property_bool('paused-for-cache', false)
        or mp.get_property_bool('seeking', false) then
        rife_clock_bad_samples = 0
        rife_clock_ready_at = mp.get_time() + 1
        return
    end
    if mp.get_time() < rife_clock_ready_at then return end

    local display_fps = mp.get_property_number('display-fps', 0) or 0
    local estimated_fps = mp.get_property_number('estimated-display-fps', 0) or 0
    local hard_hz = tonumber(o.rife_clock_guard_hard_hz) or 1000
    local hard_ratio = tonumber(o.rife_clock_guard_hard_ratio) or 8
    local reference_fps = rife_clock_reference_fps > 0 and rife_clock_reference_fps or display_fps
    local extreme_ratio = reference_fps > 0 and estimated_fps / reference_fps >= hard_ratio
    if display_fps >= hard_hz or estimated_fps >= hard_hz or extreme_ratio then
        trip_rife_clock_guard(string.format(
            '显示刷新率估算异常（%.3fHz，参考 %.3fHz），当前文件保持原始音频时钟',
            estimated_fps, reference_fps))
        return
    end

    if display_fps > 0 and reference_fps > 0
        and math.abs(display_fps - reference_fps) / reference_fps >= 0.05 then
        rife_clock_reference_fps = display_fps
        rife_clock_bad_samples = 0
        rife_clock_ready_at = mp.get_time() + math.max(0, o.rife_clock_guard_start_delay)
        return
    elseif rife_clock_reference_fps <= 0 and display_fps > 0 then
        rife_clock_reference_fps = display_fps
    end

    local correction = mp.get_property_number('audio-speed-correction', 1) or 1
    local avsync = math.abs(mp.get_property_number('avsync', 0) or 0)
    local correction_bad = correction > 0 and
        math.abs(correction - 1) >= math.max(0.001, o.rife_clock_guard_audio_change)
    local avsync_bad = avsync >= math.max(0.05, o.rife_clock_guard_avsync)
    if correction_bad or avsync_bad then
        rife_clock_bad_samples = rife_clock_bad_samples + 1
    else
        rife_clock_bad_samples = math.max(0, rife_clock_bad_samples - 1)
    end
    if rife_clock_bad_samples >= math.max(1, math.floor(o.rife_clock_guard_bad_samples)) then
        trip_rife_clock_guard(string.format(
            '音频时钟校正异常（校正 %.4f，A-V %.3fs），当前文件保持原始音频时钟',
            correction, avsync))
    end
end

local function build_smooth_variants(algorithm, video_sync)
    video_sync = video_sync or 'display-resample'
    local clock_safe = video_sync == 'display-vdrop'
    local variants = {{
        enabled = true,
        algorithm = algorithm,
        video_sync = video_sync,
        clock_safe = clock_safe,
        guard_stage = 0,
        guard_max_stage = algorithm == 'oversample' and 1 or 0,
    }}
    if algorithm ~= 'oversample' then
        variants[#variants + 1] = {
            enabled = true,
            algorithm = 'oversample',
            video_sync = video_sync,
            clock_safe = clock_safe,
            guard_stage = 1,
            guard_max_stage = 1,
        }
    end
    variants[#variants + 1] = {
        enabled = false, algorithm = 'off', guard_stage = 2, guard_max_stage = 2,
    }
    return variants
end

local function smooth_detail(variant)
    local fps = last_metrics and last_metrics.fps or 0
    local display_fps = last_metrics and last_metrics.display_fps or 0
    local algorithm = variant.algorithm
    local algorithm_label = algorithm == 'sphinx'
        and 'Sphinx 时间重采样'
        or 'Oversample 时间重采样'
    local suffix = algorithm_label
    if variant.clock_safe then
        suffix = suffix .. ((last_metrics and last_metrics.is_hdr)
            and ' · HDR 安全 · 原始音频时钟'
            or ' · 原始音频时钟')
    end
    return string.format('未生成 AI 中间帧 · %sfps 源帧率 · %sHz 显示 · %s',
        format_fps(fps), format_fps(display_fps), suffix)
end

local function apply_smooth_variant(index, reason)
    index = math.max(1, math.min(index, #smooth_runtime_variants))
    local variant = smooth_runtime_variants[index] or {enabled = false, algorithm = 'off'}
    smooth_active_variant = index
    if reason == 'overload' or reason == 'recovered' then
        smooth_guard_stage = variant.guard_stage or 0
    end

    if variant.enabled then
        acquire_smooth_properties()
        set_string_if_changed('video-sync', variant.video_sync or 'display-resample')
        set_bool_if_changed('interpolation', true)
        -- A managed smooth mode is an explicit request. Disable mpv's dynamic
        -- interpolation threshold so transient display-fps estimates cannot
        -- silently toggle temporal interpolation while the menu still says on.
        set_number_if_changed('interpolation-threshold', -1)
        set_string_if_changed('tscale', variant.algorithm)
        set_number_if_changed('tscale-blur', variant.algorithm == 'sphinx' and 0.65 or 0)
        record_smooth_properties()
        smooth_guard_managed = true
        local effective = variant.clock_safe and last_metrics and last_metrics.is_hdr
                and 'HDR 时间重采样（非 AI 补帧）'
            or variant.algorithm == 'sphinx' and '时间重采样（非 AI 补帧）'
            or '轻量时间重采样（非 AI 补帧）'
        publish_smooth_state(effective, smooth_detail(variant), true,
            variant.clock_safe and 'native-clock-safe' or 'native-display')
    else
        restore_smooth_properties()
        smooth_guard_managed = #smooth_runtime_variants > 1
        publish_smooth_state(reason == 'overload' and '性能保护已关闭' or '关闭',
            reason == 'overload' and '实时负载超出帧预算，已恢复普通播放' or '关闭', false)
    end

    guard_managed = shader_guard_managed or smooth_guard_managed
    publish_guard(0, index == 1 and 'full' or 'reduced')
    reset_guard_window(o.guard_change_cooldown)

    if reason and reason ~= 'initial' then
        msg.info(string.format('smooth playback guard %s: level=%d, algorithm=%s',
            reason, index - 1, variant.algorithm))
        if o.show_osd then
            mp.osd_message(reason == 'recovered'
                and i18n.t('平滑播放：恢复一级')
                or variant.enabled and i18n.t('平滑播放：降低为轻量模式')
                or i18n.t('平滑播放：性能不足，已安全关闭'), 2)
        end
    end
end

local function suppress_smooth(reason, detail)
    smooth_runtime_variants = {{enabled = false, algorithm = 'off'}}
    smooth_active_variant = 1
    smooth_guard_managed = false
    restore_smooth_properties()
    guard_managed = shader_guard_managed
    detail = detail or reason
    local source_fps = last_metrics and last_metrics.fps or 0
    if source_fps > 0 and not tostring(detail):find('→', 1, true) then
        detail = string.format('%sfps → 原帧率 · %s', format_fps(source_fps), detail)
    end
    publish_smooth_state(reason, detail, false, 'source')
end

local function configure_smooth_playback(fps, display_fps, speed)
    local ai_state = mp.get_property_native('user-data/video-enhancement/ai-state') or 'idle'
    apply_native_compat()
    if native_clock_held() and ai_state ~= 'active' then
        hold_native_audio_clock()
        smooth_runtime_variants = {{enabled = false, algorithm = 'off'}}
        smooth_active_variant = 1
        smooth_guard_managed = false
        guard_managed = shader_guard_managed
        publish_native_clock_state()
        return
    end
    if ai_state ~= 'active' then
        rife_clock_active = false
        rife_clock_bad_samples = 0
        rife_display_alignment_active = false
    end
    if ai_state == 'detecting' or ai_state == 'starting' then
        suppress_smooth('AI 检测中', mp.get_property_native(
            'user-data/video-enhancement/ai-detail') or '正在确认 RIFE 安全边界')
        return
    end
    if ai_state == 'active' then
        local passthrough = audio_is_passthrough()
        local display_pixel_rate = 0
        if last_metrics then
            display_pixel_rate = math.max(0, last_metrics.display_w or 0)
                * math.max(0, last_metrics.display_h or 0)
                * math.max(0, display_fps or 0)
        end
        local display_limit = selected_tier == 'high'
                and math.max(0, tonumber(o.high_rife_display_max_pixel_rate) or 0)
            or selected_tier == 'medium'
                and math.max(0, tonumber(o.medium_rife_display_max_pixel_rate) or 0)
            or 0
        local gpu_name = tostring(mp.get_property_native(
            'user-data/adaptive-quality/gpu')
            or (selected_gpu and selected_gpu.name) or ''):lower()
        local rtx = tonumber(gpu_name:match('rtx%s*(%d%d%d%d)'))
        local upper_high_rtx = rtx and math.floor(rtx / 1000) >= 4
            and (rtx % 100) >= 80
        local output_at_most_1440p = last_metrics
            and math.max(last_metrics.display_w or 0, last_metrics.display_h or 0) <= 2560
            and math.min(last_metrics.display_w or 0, last_metrics.display_h or 0) <= 1440
        if selected_tier == 'high' and upper_high_rtx and output_at_most_1440p then
            -- 50 fps on a 240 Hz panel repeats with a 4.8-frame cadence and is
            -- visibly uneven even though RIFE itself is healthy. RTX 4080/5080
            -- class GPUs have a separate 1440p high-refresh budget; the runtime
            -- guards still shed this optional alignment first if real drops rise.
            display_limit = math.max(display_limit,
                tonumber(o.upper_high_rife_1440p_display_max_pixel_rate) or 0)
        end
        local display_budget_exceeded = display_pixel_rate > 0
            and (display_limit <= 0 or display_pixel_rate > display_limit)
        local keep_audio_clock = passthrough or rife_clock_fallback or display_budget_exceeded
            or native_clock_held()
        rife_display_alignment_active = not keep_audio_clock
        if keep_audio_clock then
            rife_clock_active = false
            rife_clock_bad_samples = 0
            if display_budget_exceeded then
                mp.set_property_native('user-data/video-enhancement/rife-clock-guard', 'protected')
                mp.set_property_native('user-data/video-enhancement/rife-clock-detail',
                    '高分辨率高刷预算已预先关闭二次显示插值')
            end
        else
            arm_rife_clock_guard()
        end
        smooth_runtime_variants = {{enabled = not keep_audio_clock, algorithm = 'oversample'}}
        smooth_active_variant = 1
        if keep_audio_clock then
            -- RIFE already produces real 2x video frames. Keep the original
            -- audio clock untouched for bitstream or a detected clock anomaly.
            if native_clock_held() then hold_native_audio_clock()
            else restore_smooth_properties() end
        else
            acquire_smooth_properties()
            set_string_if_changed('video-sync', 'display-resample')
            set_bool_if_changed('interpolation', true)
            set_number_if_changed('interpolation-threshold', -1)
            set_string_if_changed('tscale', 'oversample')
            set_number_if_changed('tscale-blur', 0)
            record_smooth_properties()
        end
        smooth_guard_managed = false
        guard_managed = shader_guard_managed
        local detail = mp.get_property_native('user-data/video-enhancement/ai-detail')
            or 'RIFE AI 中间帧'
        if passthrough then
            detail = detail .. ' · 音频直通保持原始时钟'
        elseif native_clock_held() then
            detail = detail .. (native_clock.external
                and ' · 本片原生同步异常已记录：当前同步设置由外部接管'
                or ' · 本片原生同步保护：保留真实 AI 帧与音频基准')
        elseif rife_clock_fallback then
            detail = detail .. ' · 性能/时钟保护保持原始音频基准'
        elseif display_budget_exceeded then
            local rife_result_fps = mp.get_property_number(
                'user-data/video-enhancement/ai-result-fps', fps) or fps
            detail = detail .. string.format(
                ' · 高分辨率高刷保护：保留真实 %sfps，关闭 %s→%sHz 二次显示插值',
                format_fps(rife_result_fps), format_fps(rife_result_fps),
                format_fps(display_fps))
        else
            detail = detail .. ' · 显示器节奏对齐'
        end
        publish_smooth_state('RIFE AI 2×', detail, true, 'ai-fps')
        return
    end
    if o.smooth_mode == 'off' then
        suppress_smooth('关闭', '用户已关闭轻量补帧')
        return
    end
    local passthrough = audio_is_passthrough()
    if passthrough then
        -- RIFE active above is safe because it creates real 2x video frames
        -- while retaining the bitstream audio clock.  If RIFE was rejected,
        -- failed or is unavailable, however, display-vdrop + Sphinx is not a
        -- safe substitute: it can accumulate mistimed/delayed frames, and OSD
        -- redraws caused by mouse movement make that unstable clock path more
        -- visible.  Restore ordinary playback until real AI frames are ready.
        suppress_smooth('音频直通保护',
            '未生成 AI 中间帧 · 位流直通保持原始音视频时钟，已恢复普通播放')
        return
    end
    local is_4k = last_metrics and
        (last_metrics.w >= 3000 or last_metrics.h >= 1600)
    if o.protect_4k_smooth and is_4k then
        suppress_smooth('4K 保护', '4K 片源保护：不启用补帧')
        return
    end
    if is_4k and configure_4k_hwdec_pool(true) then
        suppress_smooth('4K 初始化保护', '正在扩展硬解帧池，稍后按显卡性能尝试')
        mp.add_timeout(0.45, function()
            if schedule_apply then schedule_apply() end
        end)
        return
    elseif not is_4k then
        configure_4k_hwdec_pool(false)
    end
    if fps <= 0 or display_fps <= 0 then
        suppress_smooth('等待检测', '等待片源帧率与显示器刷新率')
        return
    end
    if o.smooth_mode == 'auto' and (speed < 0.96 or speed > 1.04) then
        suppress_smooth('倍速保护', '自动模式在非 1× 播放时保持原始时钟，恢复 1× 后自动启用')
        return
    end

    local effective_fps = fps * math.max(speed or 1, 0.01)
    if effective_fps >= display_fps * 0.98 then
        suppress_smooth('当前无需补帧', '片源有效帧率已接近显示器刷新率')
        return
    end
    if o.smooth_mode == 'auto' and effective_fps >= 49 then
        suppress_smooth('当前无需补帧', '自动模式不处理 50/60fps 高帧率片源')
        return
    end
    if effective_fps > 60.5 then
        suppress_smooth('当前无需补帧', '有效帧率超过轻量补帧范围')
        return
    end

    local ratio = display_fps / effective_fps
    local nearest = math.floor(ratio + 0.5)
    if o.smooth_mode ~= 'quality'
        and nearest >= 1 and math.abs(ratio - nearest) <= 0.012 then
        suppress_smooth('刷新率已整除', string.format('%sfps 与 %sHz 已是整数倍节奏',
            format_fps(effective_fps), format_fps(display_fps)))
        return
    end

    local algorithm = 'oversample'
    if o.smooth_mode == 'quality' or
        (o.smooth_mode == 'auto' and (selected_tier == 'medium' or selected_tier == 'high')) then
        algorithm = 'sphinx'
    end
    smooth_runtime_variants = build_smooth_variants(algorithm, 'display-resample')
    apply_smooth_variant(guarded_variant(smooth_runtime_variants, smooth_guard_stage), 'initial')
end

local function apply_quality()
    if not o.enabled or not mp.get_property_native('vid') then return end

    local source_w = mp.get_property_number('video-params/w', 0) or 0
    local source_h = mp.get_property_number('video-params/h', 0) or 0
    local output = mp.get_property_native('video-out-params') or {}
    -- Shaders run after VapourSynth, so use the real filter output geometry.
    -- Portable/native policies keep it at source size; the explicit full-pack
    -- UHD policy may intentionally return a 2K canvas and TensorRT super-res may
    -- return a larger one. This post-filter measurement keeps gpu-next budgets,
    -- menu status and diagnostics tied to the canvas that is actually rendered.
    local w = tonumber(output.w) or source_w
    local h = tonumber(output.h) or source_h
    local fps = mp.get_property_number('estimated-vf-fps', 0) or 0
    if fps <= 0 then fps = mp.get_property_number('container-fps', 0) or 0 end
    local display_w = mp.get_property_number('display-width', 0) or 0
    local display_h = mp.get_property_number('display-height', 0) or 0
    local display_fps = mp.get_property_number('display-fps', 0) or 0
    if display_fps <= 0 then
        display_fps = mp.get_property_number('estimated-display-fps', 0) or 0
    end
    local speed = mp.get_property_number('speed', 1) or 1
    local effective_fps = fps * math.max(speed, 0.01)
    local ai_state = mp.get_property_native('user-data/video-enhancement/ai-state') or 'idle'
    -- During RIFE startup estimated-vf-fps still reports the source cadence.
    -- Budget the pending 2x output now; otherwise 1080p -> 4K FSRCNNX remains
    -- active until RIFE succeeds, while that same combined load can prevent the
    -- first interpolated frame from reaching the startup gate at all.
    local rife_budget_fps = ai_state == 'starting' and effective_fps * 2
        or effective_fps
    local gamma = tostring(output.gamma
        or mp.get_property('video-params/gamma', '')):lower()
    local is_8k = source_w > 7000 or source_h > 3000
    local is_sd = w > 0 and h > 0 and w <= 1280 and h <= 720
    local fit_scale = 1
    if w > 0 and h > 0 and display_w > 0 and display_h > 0 then
        fit_scale = math.min(display_w / w, display_h / h)
    end
    local target_w = w > 0 and math.floor(w * fit_scale + 0.5) or display_w
    local target_h = h > 0 and math.floor(h * fit_scale + 0.5) or display_h
    local is_downscale = fit_scale < 0.999
    local is_upscale = fit_scale > 1.001
    local upscale_ratio = is_upscale and fit_scale or 1
    local meaningful_upscale = is_upscale and upscale_ratio >= 1.12
    local render_w = math.max(w, target_w)
    local render_h = math.max(h, target_h)
    local pixel_rate = render_w * render_h * rife_budget_fps
    local rife_fsrcnnx_limit = selected_tier == 'high'
            and math.max(0, tonumber(o.high_rife_fsrcnnx_max_pixel_rate) or 0)
        or selected_tier == 'medium'
            and math.max(0, tonumber(o.medium_rife_fsrcnnx_max_pixel_rate) or 0)
        or 0
    local budget_gpu_name = tostring(mp.get_property_native(
        'user-data/adaptive-quality/gpu') or ''):lower()
    local budget_rtx = tonumber(budget_gpu_name:match('rtx%s*(%d%d%d%d)'))
    local budget_desktop = not budget_gpu_name:find('laptop', 1, true)
        and not budget_gpu_name:find('max%-q')
    local upper_high_desktop = budget_rtx and budget_desktop
        and math.floor(budget_rtx / 1000) >= 4 and (budget_rtx % 100) >= 80
    local target_at_most_1440p = math.max(target_w, target_h) <= 2560
        and math.min(target_w, target_h) <= 1440
    if selected_tier == 'high' and upper_high_desktop and target_at_most_1440p then
        rife_fsrcnnx_limit = math.max(rife_fsrcnnx_limit,
            tonumber(o.upper_high_rife_fsrcnnx_max_pixel_rate) or 0)
    end
    -- RIFE inference itself must never be smaller than the decoded source.
    -- Display-upscale shaders are a separate, coordinated budget: if managed
    -- FSRCNNX and true RIFE 2x cannot coexist, keep source-native RIFE and swap
    -- only that secondary upscale stage to SSim. User-owned shaders are never
    -- changed automatically.
    local spatial_source_fps = effective_fps
    if ai_state == 'active' then
        local published_source_fps = mp.get_property_number(
            'user-data/video-enhancement/ai-source-fps', 0) or 0
        if published_source_fps > 0 then
            spatial_source_fps = published_source_fps * math.max(speed, 0.01)
        end
    end
    local current_shader = current_shader_key()
    local manual_shader = last_auto_shader_key ~= nil
            and current_shader ~= last_auto_shader_key
        or last_auto_shader_key == nil and current_shader ~= ''
    local baseline_fsrcnnx, spatial_fsrcnnx_limit = automatic_fsrcnnx_is_baseline(
        w, h, spatial_source_fps, meaningful_upscale)
    if manual_shader then baseline_fsrcnnx = false end
    local predicted_rife_fps = spatial_source_fps * 2
    local predicted_rife_pixel_rate = render_w * render_h * predicted_rife_fps
    local rife_keeps_fsrcnnx = predicted_rife_fps > 0
        and predicted_rife_fps <= spatial_fsrcnnx_limit
        and predicted_rife_fps <= o.shader_max_fps
        and predicted_rife_pixel_rate > 0
        and rife_fsrcnnx_limit > 0
        and predicted_rife_pixel_rate <= rife_fsrcnnx_limit
    local explicit_hq_tradeoff = mp.get_property_native(
        'user-data/video-enhancement/hq-spatial-tradeoff') == 'explicit'
    local coordinated_light_fallback = baseline_fsrcnnx and not rife_keeps_fsrcnnx
        and not manual_shader
        and (o.smooth_mode == 'auto' or o.smooth_mode == 'quality')
    if explicit_hq_tradeoff then
        publish_rife_spatial_compatibility(true,
            '完整依赖显式性能档：用户允许 4K 等比降至 2K 后补帧；状态栏持续披露尺寸变化')
    elseif coordinated_light_fallback then
        publish_rife_spatial_compatibility(true, string.format(
            '补帧协同：RIFE %sfps 启动时将重型 FSRCNNX 切为 SSim 轻量增强，源分辨率不变',
            format_fps(predicted_rife_fps)))
    elseif baseline_fsrcnnx and not rife_keeps_fsrcnnx then
        publish_rife_spatial_compatibility(false,
            '自定义空间链无法安全降负载，已保持现有画质处理')
    else
        publish_rife_spatial_compatibility(true,
            manual_shader and '手动着色器保持不变，不由 RIFE 自动降级'
                or baseline_fsrcnnx and 'RIFE 可保留 FSRCNNX 空间画质基线'
                or '当前空间链不会因 RIFE 降级')
    end
    -- RIFE and FSRCNNX share the same GPU. Select the lighter SSim path before
    -- playback starts missing deadlines instead of waiting for the reactive
    -- guard to accumulate several seconds of drops first. This keeps true RIFE
    -- 2x active; only the secondary display-upscale shader is reduced.
    local rife_pipeline_pending = ai_state == 'starting' or ai_state == 'active'
    local rife_fsrcnnx_fps_limit = selected_tier == 'high'
            and math.max(0, tonumber(o.high_fsrcnnx_max_fps) or 0)
        or selected_tier == 'medium'
            and math.max(0, tonumber(o.medium_fsrcnnx_max_fps) or 0)
        or 0
    local rife_fsrcnnx_over_budget = rife_pipeline_pending and meaningful_upscale
        and (rife_fsrcnnx_fps_limit <= 0 or rife_budget_fps > rife_fsrcnnx_fps_limit
            or pixel_rate <= 0 or rife_fsrcnnx_limit <= 0
            or pixel_rate > rife_fsrcnnx_limit)
    last_metrics = {
        w = w,
        h = h,
        display_w = target_w,
        display_h = target_h,
        fps = fps,
        display_fps = display_fps,
        speed = speed,
        is_hdr = gamma == 'pq' or gamma == 'hlg',
    }

    if selected_tier == 'low' then
        mp.set_property('scale', 'lanczos')
        mp.set_property('dscale', 'mitchell')
        mp.set_property_number('hdr-contrast-recovery', 0)
    else
        -- Preserve the package's original HQ baseline on the owner's GTX 1060,
        -- known faster GPUs, and unknown hardware where quality must not regress.
        mp.set_property('scale', 'ewa_lanczossharp')
        mp.set_property('dscale', 'lanczos')
        mp.set_property_number('hdr-contrast-recovery', 0.30)
    end

    apply_smart_deband(w, h, effective_fps, is_8k)

    local shaders = {}
    if o.auto_shaders and not is_8k and effective_fps > 0 and effective_fps <= o.shader_max_fps then
        local chroma_limit = selected_tier == 'medium' and o.medium_chroma_max_pixel_rate
            or selected_tier == 'high' and o.high_chroma_max_pixel_rate
            or 0
        if o.auto_chroma and not is_downscale and pixel_rate <= chroma_limit then
            -- Spend modest GPU headroom on 4:2:0 chroma reconstruction. Unlike
            -- sharpening, KrigBilateral only runs when a lower-resolution CHROMA
            -- plane exists, so RGB/4:4:4 sources are left untouched.
            shaders[#shaders + 1] = shader_paths.chroma
        end

        if meaningful_upscale and o.superres_mode ~= 'off' then
            local tier_limit = selected_tier == 'high' and o.high_fsrcnnx_max_fps
                or o.medium_fsrcnnx_max_fps
            if o.superres_mode == 'performance' or selected_tier == 'low'
                or selected_tier == 'balanced' then
                shaders[#shaders + 1] = shader_paths.superres
            elseif o.superres_mode == 'quality' then
                if rife_fsrcnnx_over_budget then
                    shaders[#shaders + 1] = shader_paths.superres
                elseif is_sd and effective_fps <= tier_limit then
                    shaders[#shaders + 1] = shader_paths.fsrcnnx_restore
                elseif w <= 1920 and h <= 1080 and effective_fps <= tier_limit then
                    shaders[#shaders + 1] = shader_paths.fsrcnnx_upscale
                else
                    shaders[#shaders + 1] = shader_paths.superres
                end
            elseif is_sd and effective_fps <= tier_limit and not rife_fsrcnnx_over_budget then
                -- Auto mode keeps the proven restoration model for SD sources;
                -- heavier x2 inference remains an explicit quality choice.
                shaders[#shaders + 1] = shader_paths.fsrcnnx_restore
            else
                shaders[#shaders + 1] = shader_paths.superres
            end
        end

        if selected_tier == 'medium' then
            if is_downscale and effective_fps <= o.medium_downscale_max_fps then
                shaders[#shaders + 1] = shader_paths.downscale
            end
        elseif selected_tier == 'high' then
            if is_downscale and effective_fps <= o.high_downscale_max_fps then
                shaders[#shaders + 1] = shader_paths.downscale
            end
        end
    end

    runtime_variants = build_variants(shaders, is_upscale)
    local managed = apply_variant(guarded_variant(runtime_variants, shader_guard_stage), 'initial')
    configure_smooth_playback(fps, display_fps, speed)
    guard_ready_at = mp.get_time() + math.max(o.guard_start_delay, 0)

    if o.show_osd then
        mp.osd_message(string.format(i18n.t('自适应画质：%s\n%s'), selected_tier,
            managed and profile_for(runtime_variants[1], 1) or i18n.t('手动着色器')), 2)
    end
end

local function render_ratio()
    local fps = mp.get_property_number('estimated-vf-fps', 0) or 0
    if fps <= 0 then fps = mp.get_property_number('container-fps', 0) or 0 end
    local speed = mp.get_property_number('speed', 1) or 1
    fps = fps * math.max(speed, 0.01)
    -- RIFE can stay active during bitstream passthrough, but in that mode it
    -- deliberately keeps the source audio clock and does not render at the
    -- display cadence.  Budget the guard against the real AI output fps.
    local use_display_budget = smooth_effective
        and (smooth_result_kind ~= 'ai-fps' or rife_display_alignment_active)
    if use_display_budget then
        local display_fps = mp.get_property_number('display-fps', 0) or 0
        if display_fps <= 0 then
            display_fps = mp.get_property_number('estimated-display-fps', 0) or 0
        end
        if display_fps > 0 then fps = display_fps end
    end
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

local function monitor_guard()
    if not o.performance_guard or not guard_managed or not mp.get_property_native('vid') then return end

    if shader_guard_managed and current_shader_key() ~= last_auto_shader_key then
        shader_guard_managed = false
        guard_managed = smooth_guard_managed
        publish_state('manual', mp.get_property('glsl-shaders', ''))
        publish_superres_state({}, true)
        if not guard_managed then
            publish_guard(0, 'manual')
            return
        end
    end

    local drops = drop_count()
    if mp.get_property_native('pause') or mp.get_property_native('seeking') or
        mp.get_property_native('core-idle') then
        guard_bad_samples = 0
        guard_good_samples = 0
        guard_last_drops = drops
        return
    end

    local now = mp.get_time()
    if now < guard_ready_at then
        guard_last_drops = drops
        return
    end

    local ratio = render_ratio()
    if not ratio then return end
    local drop_delta = math.max(0, drops - guard_last_drops)
    guard_last_drops = drops
    local bad = ratio >= o.guard_high_ratio or drop_delta >= o.guard_drop_delta
    local good = o.guard_auto_recover and ratio <= o.guard_low_ratio and drop_delta == 0
    publish_guard(ratio, bad and 'pressure' or (good and 'headroom' or 'stable'))

    if bad then
        guard_bad_samples = guard_bad_samples + 1
        guard_good_samples = 0
    elseif good then
        guard_good_samples = guard_good_samples + 1
        guard_bad_samples = 0
    else
        guard_bad_samples = 0
        guard_good_samples = 0
    end

    if guard_bad_samples >= math.max(1, o.guard_bad_samples) then
        if shader_guard_managed and active_variant < #runtime_variants then
            apply_variant(active_variant + 1, 'overload')
        elseif smooth_guard_managed and smooth_active_variant < #smooth_runtime_variants then
            apply_smooth_variant(smooth_active_variant + 1, 'overload')
        end
    elseif o.guard_auto_recover and guard_good_samples >= math.max(1, o.guard_good_samples) then
        if smooth_guard_managed and smooth_active_variant > 1 then
            apply_smooth_variant(smooth_active_variant - 1, 'recovered')
        elseif shader_guard_managed and active_variant > 1 then
            apply_variant(active_variant - 1, 'recovered')
        end
    end
end

schedule_apply = function()
    apply_serial = apply_serial + 1
    local serial = apply_serial
    mp.add_timeout(0.25, function()
        if serial == apply_serial then apply_quality() end
    end)
end

local function set_enhancement_mode(kind, value)
    value = normalize_enhancement_mode(value)
    if kind == 'superres' then
        if not persist_mode_option('superres_mode', value) then return end
        o.superres_mode = value
    elseif kind == 'smooth' then
        if not persist_mode_option('smooth_mode', value) then return end
        o.smooth_mode = value
    else
        return
    end
    reset_quality_protection()
    publish_requested_modes()
    schedule_apply()
    mp.osd_message(string.format('%s：%s',
        kind == 'superres' and i18n.t('超分') or i18n.t('补帧'), i18n.t(enhancement_mode_labels[value])), 2)
end

local function set_enhancement_profile(superres, smooth, silent)
    superres = normalize_enhancement_mode(superres)
    smooth = normalize_enhancement_mode(smooth)
    if not persist_options({superres_mode=superres, smooth_mode=smooth}) then return end
    o.superres_mode = superres
    o.smooth_mode = smooth
    reset_quality_protection()
    publish_requested_modes()
    schedule_apply()
    if tostring(silent or ''):lower() ~= 'silent' then
        mp.osd_message(string.format(i18n.t('视频增强：超分 %s · 补帧 %s'),
            i18n.t(enhancement_mode_labels[superres]), i18n.t(enhancement_mode_labels[smooth])), 3)
    end
end

local function set_4k_protection(value)
    value = tostring(value or ''):lower()
    local enabled
    if value == 'toggle' then
        enabled = not o.protect_4k_smooth
    elseif value == 'yes' or value == 'on' or value == 'true' or value == '1' then
        enabled = true
    elseif value == 'no' or value == 'off' or value == 'false' or value == '0' then
        enabled = false
    else
        return
    end
    if not persist_mode_option('protect_4k_smooth', enabled and 'yes' or 'no') then return end
    -- Raise the D3D11 surface pool before a live 4K pipeline starts retaining
    -- interpolation frames.  This property change safely rebuilds the decoder.
    local is_4k = last_metrics and
        (last_metrics.w >= 3000 or last_metrics.h >= 1600)
    if not enabled and is_4k then configure_4k_hwdec_pool(true) end
    o.protect_4k_smooth = enabled
    reset_quality_protection()
    publish_requested_modes()
    schedule_apply()
    if enabled then
        -- First let apply_quality disable 4K interpolation, then shrink back to
        -- the user's original decode-pool setting.
        mp.add_timeout(0.55, function()
            if o.protect_4k_smooth then configure_4k_hwdec_pool(false) end
        end)
    end
    mp.commandv('script-message-to', 'ai_interpolation', 'refresh')
    mp.osd_message(o.protect_4k_smooth
        and i18n.t('4K 补帧保护：开（推荐）')
        or i18n.t('4K 补帧保护：关（将按显卡性能尝试）'), 3)
end

-- These messages also retain the original shortcuts when automatic quality is disabled.
mp.register_script_message('manual-deband', function(value)
    deband_manual_override = true
    if value == 'toggle' then
        mp.commandv('cycle', 'deband')
    elseif value == 'yes' or value == 'no' then
        mp.set_property_bool('deband', value == 'yes')
    else
        return
    end
    local deband = mp.get_property('deband', 'no')
    mp.osd_message(i18n.t('去色带：') .. (deband == 'yes' and i18n.t('开') or i18n.t('关')),
        (mp.get_property_number('osd-duration', 2000) or 2000) / 1000)
end)
mp.register_script_message('manual-deband-strength', function(value)
    local amount = tonumber(value)
    if not amount or (amount ~= 1 and amount ~= -1) then return end
    deband_manual_override = true
    mp.commandv('add', 'deband-iterations', tostring(amount))
    mp.osd_message((amount > 0 and i18n.t('增加去色带强度:') or i18n.t('降低去色带强度:'))
        .. mp.get_property('deband-iterations', '1'),
        (mp.get_property_number('osd-duration', 2000) or 2000) / 1000)
end)

if o.enabled then
    for _, property in ipairs(deband_properties) do
        mp.observe_property(property, 'native', function()
            if deband_manual_override or not o.smart_deband then return end
            local gamma = mp.get_property('video-params/gamma', ''):lower()
            local current = mp.get_property_native(property)
            -- HDR's automatic profile only writes deband=no. Explicit enables
            -- and strength changes still yield ownership for this file.
            if (gamma == 'pq' or gamma == 'hlg') and property == 'deband' and current == false then return end
            if current ~= deband_owned_values[property] then deband_manual_override = true end
        end)
    end
    mp.register_event('file-loaded', function()
        reset_deband_ownership()
        reset_rife_clock_guard()
        reset_native_clock()
        reset_clock_diagnostic()
        schedule_apply()
    end)
    mp.register_script_message('refresh', function()
        publish_shader_capabilities()
        schedule_apply()
    end)
    mp.register_script_message('prepare-rife-ready', function(token)
        if tostring(token or '') ~= tostring(mp.get_property_native(
            'user-data/video-enhancement/ai-graph-token') or '') then return end
        -- The RIFE filter is already producing true 2x, but its startup gate is
        -- still holding playback. Apply the final shader/sync budget now so the
        -- first visible frame cannot inherit an over-budget FSRCNNX + high-Hz
        -- display-resample chain.
        apply_serial = apply_serial + 1
        apply_quality()
        if mp.get_property_native(
            'user-data/video-enhancement/rife-spatial-compatible') == 'no' then
            mp.commandv('script-message-to', 'ai_interpolation',
                'rife-spatial-blocked', mp.get_property_native(
                    'user-data/video-enhancement/rife-spatial-detail')
                    or '空间画质不得倒退', tostring(token or ''))
        else
            mp.commandv('script-message-to', 'ai_interpolation',
                'rife-quality-ready', tostring(token or ''))
        end
    end)
    mp.register_script_message('set-superres', function(value)
        set_enhancement_mode('superres', value)
    end)
    mp.register_script_message('set-smooth', function(value)
        set_enhancement_mode('smooth', value)
    end)
    mp.register_script_message('set-profile', set_enhancement_profile)
    mp.register_script_message('set-protect-4k', set_4k_protection)
    mp.register_script_message('native-clock-compat', function(action)
        if action == 'enable' then
            if not o.rife_clock_guard then
                mp.osd_message(i18n.t('请先启用时钟保护，再使用本机同步兼容'), 3)
                return
            end
            local saved = remember_native_compat()
            mp.osd_message(saved and i18n.t('本机同步兼容已记住；AI 合格后将自动尝试接入')
                or i18n.t('本次运行已启用同步兼容；当前设备身份或缓存不可用，未跨重启保存'), 4)
        elseif action == 'clear' or action == 'retry' then
            local key = native_compat_context()
            native_compat.session_key = nil
            native_compat.skipped_key = key
            local persisted = true
            if native_compat.store and native_compat.signature then
                local _, cleared = native_compat.store:clear(native_compat.signature)
                persisted = cleared == true
            end
            set_native_if_changed('user-data/video-enhancement/native-clock-compat', 'cleared')
            if action == 'retry' then
                -- Explicitly retest this presentation path. Do not grant AI
                -- retry permission or clear the AI script's cancellation.
                restore_smooth_properties()
                reset_native_clock()
            end
            mp.osd_message(not persisted and i18n.t('本次运行已清除；缓存写入失败，下次启动可能仍保留旧记录')
                or action == 'retry' and i18n.t('已清除本机兼容记录，正在重新检测原生平滑')
                or i18n.t('已清除本机兼容记录；本片继续保持安全同步'), 4)
        else return end
        if mp.get_property_native('vid') then schedule_apply() end
    end)
    mp.register_script_message('rife-clock-safe', function(reason)
        trip_rife_clock_guard(trim(reason) ~= '' and reason
            or '高刷显示对齐超出实时帧预算，当前文件保留 RIFE 真实 2×')
    end)
    mp.register_event('seek', function()
        reset_guard_window(o.guard_change_cooldown)
        cool_native_clock()
    end)
    mp.register_event('end-file', function()
        reset_quality_protection()
        guard_managed = false
        shader_guard_managed = false
        smooth_guard_managed = false
        runtime_variants = {{}}
        smooth_runtime_variants = {{enabled = false, algorithm = 'off'}}
        active_variant = 1
        smooth_active_variant = 1
        reset_rife_clock_guard()
        reset_clock_diagnostic()
        restore_smooth_properties()
        reset_native_clock()
        configure_4k_hwdec_pool(false)
        publish_superres_state({}, false, '等待视频')
        publish_smooth_state('等待视频', '等待下一段视频', false)
        publish_rife_spatial_compatibility(nil, '等待下一段视频的空间画质基线')
        publish_guard(0, 'idle')
    end)
    initialize_gpu()
    for _, property in ipairs({'pause', 'paused-for-cache', 'seeking', 'core-idle',
        'speed', 'audio-delay', 'user-data/video-enhancement/ai-state',
        'user-data/video-enhancement/ai-effective-backend'}) do
        mp.observe_property(property, 'native', cool_native_clock)
    end
    for _, property in ipairs({
        'display-width',
        'display-height',
        'display-fps',
        'video-out-params/w',
        'video-out-params/h',
        'speed',
        'audio-params',
        'audio-out-params',
        'user-data/audio-passthrough/enabled',
        'user-data/video-enhancement/ai-state',
        'user-data/video-enhancement/hq-superres-active',
        'user-data/video-enhancement/hq-spatial-tradeoff',
    }) do
        mp.observe_property(property, 'native', function()
            if mp.get_property_native('vid') then schedule_apply() end
        end)
    end
    local presentation_values = {}
    local function presentation_signature(property, value)
        if property == 'osd-dimensions' and type(value) == 'table' then
            return table.concat({
                tostring(value.w or ''), tostring(value.h or ''),
                tostring(value.ml or ''), tostring(value.mr or ''),
                tostring(value.mt or ''), tostring(value.mb or ''),
            }, 'x')
        end
        return tostring(value)
    end
    for _, property in ipairs({'fullscreen', 'window-maximized', 'osd-dimensions'}) do
        mp.observe_property(property, 'native', function(_, value)
            local signature = presentation_signature(property, value)
            local previous = presentation_values[property]
            presentation_values[property] = signature
            if previous ~= nil and previous ~= signature then
                -- Swapchain recreation and size-dependent shader compilation
                -- are presentation transients, not sustainable render load.
                reset_guard_window(o.guard_change_cooldown)
                reset_rife_clock_guard()
                cool_native_clock()
            end
        end)
    end
    if o.performance_guard then
        guard_timer = mp.add_periodic_timer(math.max(0.5, o.guard_interval), monitor_guard)
    end
    if o.rife_clock_guard then
        rife_clock_timer = mp.add_periodic_timer(
            math.max(0.10, o.rife_clock_guard_interval), monitor_rife_clock)
    end
    -- A file passed on the command line can finish loading while the first
    -- PowerShell hardware probe is running. Cover that first-launch race.
    if mp.get_property_native('vid') then schedule_apply() end
else
    publish_shader_capabilities()
    publish_state('disabled', '')
    publish_requested_modes()
    publish_superres_state({}, false, '功能已禁用')
    publish_smooth_state('功能已禁用', '自适应增强脚本已禁用', false)
    publish_rife_spatial_compatibility(true, '自适应着色器未接管，不存在自动空间降级')
    mp.set_property_native('user-data/adaptive-quality/adapter-ready', 'yes')
    mp.set_property_native('user-data/startup/ready/gpu', 'yes')
end
