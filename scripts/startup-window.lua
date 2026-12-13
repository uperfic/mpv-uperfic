-- Delay the no-file startup window until GPU selection and idle UI scripts
-- are ready. This prevents force-window=immediate from creating a window on
-- the system-default adapter before adaptive-quality switches to the selected
-- adapter and rebuilds the video output.
--
-- 就绪握手只有一个通道：user-data/startup/ready/{gpu,uosc,branding} 三个属性
-- （除 GPU 之外的两项由 uosc 与 idle_branding_image 各自发布）。旧的
-- script-message 入口仍然接受，但只用于把对应属性置为 yes。

local mp = require 'mp'
local msg = require 'mp.msg'

local fallback_seconds = 3
local READY = {
    gpu = 'user-data/startup/ready/gpu',
    uosc = 'user-data/startup/ready/uosc',
    branding = 'user-data/startup/ready/branding',
}
local ready = {gpu = false, uosc = false, branding = false}
local window_requested = false
local fallback_timer = nil

local function publish_state(value)
    mp.set_property_native('user-data/startup-window/state', value)
end

local function all_ready()
    return ready.gpu and ready.uosc and ready.branding
end

local function request_window(reason)
    if window_requested then return end
    window_requested = true

    if fallback_timer then
        fallback_timer:kill()
        fallback_timer = nil
    end

    local ok, err = pcall(mp.set_property, 'force-window', 'immediate')
    if not ok then
        publish_state('failed')
        msg.error('Unable to create startup window: ' .. tostring(err))
        return
    end

    publish_state(reason or 'ready')
end

local function maybe_request_window()
    if all_ready() then request_window('ready') end
end

local function mark_ready(key)
    if ready[key] then return end
    ready[key] = true
    maybe_request_window()
end

for key, name in pairs(READY) do
    if mp.get_property_native(name) == 'yes' then ready[key] = true end
    -- 注意：observe 的 format 必须用 'native'。'string' 会把 user-data 里的
    -- 原生字符串再 JSON 编码一次（拿到的是 ""yes"" 五个字符），比较永远失败。
    mp.observe_property(name, 'native', function(_, value)
        if value == 'yes' then mark_ready(key) end
    end)
end

-- 兼容旧调用点（adapter-ready / uosc-ready / image-ready）：只转成属性，
-- 不再维护第二份布尔状态。
local LEGACY_MESSAGES = {
    ['adapter-ready'] = 'gpu',
    ['uosc-ready'] = 'uosc',
    ['image-ready'] = 'branding',
}
for message, key in pairs(LEGACY_MESSAGES) do
    mp.register_script_message(message, function()
        local name = READY[key]
        if mp.get_property_native(name) ~= 'yes' then
            mp.set_property_native(name, 'yes')
        end
        mark_ready(key)
    end)
end

maybe_request_window()

fallback_timer = mp.add_timeout(fallback_seconds, function()
    fallback_timer = nil
    if not window_requested then
        msg.warn('Startup readiness timed out; creating window with available settings')
        request_window('fallback')
    end
end)

publish_state('waiting')

mp.register_event('shutdown', function()
    if fallback_timer then
        fallback_timer:kill()
        fallback_timer = nil
    end
end)
