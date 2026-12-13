-- 启动页（idle branding）渲染契约：资产清单、几何策略、可见性判定、状态键名。
--
-- 三份真相的收敛点：
--   * 资产事实 → script-assets/idle-branding/manifest.json（由 tools/icons/render-icons.sh 生成）
--   * 排版策略 → 本文件的 LAYOUT（改这里同时作用于绘制与文案）
--   * 状态发布 → 本文件的 KEYS / publish()（uosc 菜单、startup-window 都只认这些键）
--
-- 消费方：
--   scripts/idle-branding-image.lua      绘制 overlay（写状态）
--   scripts/uosc/lib/utils.lua           启动页品牌文案排版（读状态）
--   scripts/uosc/main.lua                开关持久化（写 enabled 键）
--   scripts/uosc/lib/menus.lua           菜单提示（读状态）
--   scripts/startup-window.lua           就绪握手（读 ready/branding）

if _G.__uperfic_branding then return _G.__uperfic_branding end

local mp = require 'mp'
local msg = require 'mp.msg'
local mp_utils = require 'mp.utils'

local M = {}

local function expand(path)
    local ok, result = pcall(mp.command_native, {'expand-path', path})
    if ok and type(result) == 'string' and result ~= '' then return result end
    return path
end

M.ROOT = expand('~~/script-assets/idle-branding')

-- 状态键（唯一的属性名清单，别再在别处写字符串）
M.KEYS = {
    enabled = 'user-data/uosc/idle-branding',
    mode = 'user-data/idle-branding-image/mode',
    active = 'user-data/idle-branding-image/active',
    display_height = 'user-data/idle-branding-image/display-height',
    center_y = 'user-data/idle-branding-image/center-y',
}

-- 排版策略：比例与上限，绘制与文案共用。
M.LAYOUT = {
    -- 启动页图在窗口短边上的占比，以及绝对上下限（display_size 仍可再压小）
    size_fraction = 0.18,
    min_size = 56,
    max_size = 168,
    -- 相对窗口中心的垂直偏移（× 图高，负数向上）
    center_offset = -0.16,
    -- 内置图案的透明留白：可见下沿 / 画布半高，仅用于文案字号
    mark_half_ratio = 0.758,
    -- 内置图案文案基线：(60 + 13.961) / 168，相对画布高度
    caption_ratio = 0.440244,
    caption_gap = 9,
    caption_gap_fallback = 8,
    -- 没有图时雷达圆环的半径策略
    radius_min = 46,
    radius_fraction = 0.09,
    radius_max = 74,
    radius_offset = 0.28,
}

local FALLBACK_MANIFEST = {
    base = {file = 'default-icon.bgra', size = 512},
    tiers = {dir = 'tiers', sizes = {}},
}

local manifest_cache

--- 生成的资产清单（缺文件时退化为「只有 512 基图」）
function M.manifest()
    if manifest_cache then return manifest_cache end
    local path = M.ROOT .. '/manifest.json'
    local file = io.open(path, 'r')
    local data
    if file then
        local raw = file:read('*a')
        file:close()
        local ok, parsed = pcall(mp_utils.parse_json, raw)
        if ok and type(parsed) == 'table' then
            data = parsed
        else
            msg.warn('启动页资产清单解析失败: ' .. path)
        end
    else
        msg.warn('缺少启动页资产清单（运行 tools/icons/render-icons.sh --install）: ' .. path)
    end
    manifest_cache = data or FALLBACK_MANIFEST
    return manifest_cache
end

function M.base_path()
    local base = M.manifest().base or FALLBACK_MANIFEST.base
    return M.ROOT .. '/' .. (base.file or 'default-icon.bgra'), tonumber(base.size) or 512
end

--- 分级资产边长列表（升序）
function M.tier_sizes()
    local tiers = M.manifest().tiers or {}
    local list = {}
    for _, size in ipairs(tiers.sizes or {}) do
        local value = tonumber(size)
        if value and value > 0 then list[#list + 1] = value end
    end
    table.sort(list)
    return list
end

function M.tier_path(size)
    local dir = (M.manifest().tiers or {}).dir or 'tiers'
    return string.format('%s/%s/icon-%d.bgra', M.ROOT, dir, size)
end

--- 目标尺寸最接近的分级资产边长；无分级资产时返回 nil
function M.closest_tier(target)
    local list = M.tier_sizes()
    local best, best_delta
    for _, size in ipairs(list) do
        local delta = math.abs(size - target)
        if not best_delta or delta < best_delta then best, best_delta = size, delta end
    end
    return best
end

--- 启动页图目标边长（逻辑像素，未取整）：min_size ≤ 短边 × 占比 ≤ min(绝对上限, display_size)
function M.target_size(display_width, display_height, configured_size)
    local L = M.LAYOUT
    local smaller_side = math.min(display_width or 0, display_height or 0)
    local cap = math.max(L.min_size, tonumber(configured_size) or L.max_size)
    local size = smaller_side * L.size_fraction
    if size < L.min_size then size = L.min_size end
    if size > cap then size = cap end
    return size
end

function M.enabled()
    return mp.get_property_native(M.KEYS.enabled, 'yes') ~= 'no'
end

--- 前景浮层（统计面板 / uosc 菜单 / IPTV 连接提示）占用时，启动页图需要让位。
--- @param menu_open boolean|nil 调用方已在进程内知道菜单状态时传入，省一次属性读取
function M.foreground_overlay_open(menu_open)
    local phase = mp.get_property_native('user-data/iptv/connection-status/phase')
    if phase and phase ~= 'idle' and phase ~= 'playing' then return true end
    if mp.get_property_native('user-data/stats/visible') == 'yes' then
        -- 品牌图居中绘制，会落进统计面板左上角的文字区域
        return true
    end
    if menu_open == nil then
        menu_open = mp.get_property_native('user-data/uosc/menu/type') ~= nil
    end
    return menu_open and true or false
end

function M.publish(key, value)
    local name = M.KEYS[key] or key
    if name then mp.set_property_native(name, value) end
end

--- 当前发布出去的绘制状态
function M.state()
    local height = tonumber(mp.get_property_native(M.KEYS.display_height, '0')) or 0
    local center_y = tonumber(mp.get_property_native(M.KEYS.center_y, '0')) or 0
    local mode = mp.get_property_native(M.KEYS.mode, 'default')
    return {
        active = mp.get_property_native(M.KEYS.active, 'no') == 'yes',
        mode = mode or 'default',
        display_height = height > 0 and height or 0,
        center_y = center_y,
    }
end

_G.__uperfic_branding = M
return M
