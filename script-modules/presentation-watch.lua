-- 判断视频输出（VO）是否真的在提交新帧。
--
-- 为什么需要它：mpv 的 window-minimized 只在 X11 / Windows 上双向同步；
-- Wayland 的 apply_toplevel_config() 仅在窗口被激活时写 false，最小化之后
-- 不会变 true（上游 master 仍然如此）。窗口被合成器隐藏后不再回调 frame，
-- VO 跳过绘制，vo-passes 的新帧统计随之冻结 —— 指纹连续若干次采样不变，
-- 就是“没有新帧提交”的直接证据。
--
-- 已知限制：没有 vo-passes 时（vid=no、vo=null、纯音频）无法判断，此时
-- get() 返回 nil（unknown），调用方应保持原状态，不要据此挂起。

local mp = require('mp')

local M = {}

-- Windows（以及 X11）的 window-minimized 是双向同步的，直接读它就是权威答案，
-- 不必依赖 vo-passes 指纹；Wayland 上它只会单向变 true，才需要指纹兜底。
local platform = dofile(mp.command_native({ 'expand-path', '~~/script-modules/uperfic-platform.lua' }))
local MINIMIZED_AUTHORITATIVE = platform.is_windows

local DEFAULT_INTERVAL = 1.0
local DEFAULT_STALE_SAMPLES = 2

local timer, interval, stale_samples = nil, DEFAULT_INTERVAL, DEFAULT_STALE_SAMPLES
local callback, last_fp, unchanged, presenting = nil, nil, 0, nil

local function fingerprint()
    local passes = mp.get_property_native('vo-passes')
    if type(passes) ~= 'table' then return nil end
    local fresh = passes.fresh
    if type(fresh) ~= 'table' or #fresh == 0 then return nil end
    local parts = {}
    for i = 1, #fresh do
        local pass = fresh[i]
        if type(pass) ~= 'table' then return nil end
        parts[i] = string.format('%s/%s', tostring(pass.last), tostring(pass.avg))
    end
    return table.concat(parts, '|')
end

local function emit(value)
    if value == presenting then return end
    presenting = value
    if callback then callback(value) end
end

-- 播放器本来就不提交新帧的状态：暂停、缓冲、空闲（EOF/初始化），以及没有视频轨
-- （vid=no，例如“最小化仅音频”已经生效）。此时 vo-passes 冻结与窗口是否可见
-- 无关，必须返回 nil（unknown），否则“点暂停”会被误判成窗口被最小化。
local function frames_expected()
    if mp.get_property_native('pause')
        or mp.get_property_native('paused-for-cache')
        or mp.get_property_native('core-idle')
        or mp.get_property_native('idle-active') then
        return false
    end
    local vid = mp.get_property_native('vid')
    return vid ~= nil and vid ~= 'no'
end

-- 窗口仍然处于激活状态时，vo-passes 冻结更可能是着色器编译/GPU 卡顿/大 seek
-- 后的解码停顿，而不是被合成器隐藏。此时不要判 false（false 会让调用方暂停或
-- 摘掉视频轨，且 pause 之后 frames_expected() 变成 unknown，再也等不到恢复）。
-- Wayland 上最小化必定失活，focused=false 覆盖真实最小化场景。
local function hidden_plausible()
    return mp.get_property_native('focused') == false or M.window_minimized()
end

local function poll()
    -- 权威平台：最小化/失焦就是「不出帧」，恢复即「在出帧」，不做指纹推断。
    if MINIMIZED_AUTHORITATIVE then
        local minimized = mp.get_property_native('window-minimized') == true
        if minimized then
            last_fp, unchanged = fingerprint(), 0
            emit(false)
            return
        end
        if not frames_expected() then
            -- 暂停/缓冲/无视频轨：与窗口状态无关，交给调用方保持原状
            last_fp, unchanged = nil, 0
            emit(nil)
            return
        end
        local focused = mp.get_property_native('focused')
        if focused == true then
            last_fp, unchanged = fingerprint(), 0
            emit(true)
            return
        elseif focused == false then
            last_fp, unchanged = fingerprint(), 0
            emit(false)
            return
        end
        -- focused 未知（nil）：回落到下面的指纹逻辑
    end
    if not frames_expected() then
        last_fp, unchanged = nil, 0
        emit(nil)
        return
    end
    local fp = fingerprint()
    if fp == nil then
        last_fp, unchanged = nil, 0
        emit(nil)
        return
    end
    if fp == last_fp then
        unchanged = unchanged + 1
        if unchanged >= stale_samples then
            if hidden_plausible() then emit(false) else emit(nil) end
        end
    else
        unchanged = 0
        emit(true)
    end
    last_fp = fp
end

-- 开始监听。callback(presenting)：true=在出帧，false=不出帧，nil=无法判断。
-- opts.interval 采样间隔（默认 1s）；opts.stale_samples 连续不变多少次后判定
-- 为不出帧（默认 2）。
function M.start(cb, opts)
    opts = opts or {}
    callback = cb
    interval = tonumber(opts.interval) or DEFAULT_INTERVAL
    stale_samples = math.max(1, tonumber(opts.stale_samples) or DEFAULT_STALE_SAMPLES)
    last_fp, unchanged, presenting = nil, 0, nil
    if timer then timer:kill() end
    timer = mp.add_periodic_timer(interval, poll)
    poll()
end

function M.stop()
    if timer then timer:kill() end
    timer, callback, last_fp, unchanged, presenting = nil, nil, nil, 0, nil
end

function M.get() return presenting end

-- window-minimized 在 X11 / Windows 可用；Wayland 上最小化后不会是 true，
-- 只能当真值信号使用，不能用 false 反推“窗口可见”。
function M.window_minimized()
    return mp.get_property_native('window-minimized') == true
end

return M
