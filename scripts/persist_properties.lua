local i18n = dofile(require("mp").command_native({"expand-path", "~~/script-modules/uperfic-i18n.lua"}))
-- Script home: https://github.com/d87/mpv-persist-properties
local msg = require "mp.msg"

local opts = {
    properties = "volume,sub-scale",
}
(require 'mp.options').read_options(opts, "persist_properties")

local state = dofile(mp.command_native({'expand-path', '~~/script-modules/uperfic-state.lua'}))

local function split(input)
    local ret = {}
    for str in string.gmatch(input, "([^,]+)") do
        table.insert(ret, str)
    end
    return ret
end
local persisted_properties = split(opts.properties)

local print = function(...)
    -- return msg.log("info", ...)
end

-- print("Config Root is "..CONFIG_ROOT)

local isInitialized = false

local properties = {}
local dirty = {}
local save_timer = nil
local got_unsaved_changed = false

local function load_config()
    local value = state.read('properties', {})
    if type(value) == 'table' then return value end
    msg.error('持久化配置格式无效，已保留原数据')
    return {}
end

local function save_config()
    if not next(dirty) then return true end
    local ok, err = state.update('properties', function(latest)
        if type(latest) ~= 'table' then latest = {} end
        -- Only observed changes belong to this instance. Never write its stale
        -- snapshot over settings changed by a different player process.
        for name in pairs(dirty) do latest[name] = properties[name] end
        return latest
    end)
    if ok then
        dirty = {}
        got_unsaved_changed = false
        if err then msg.warn(tostring(err)) end
    else
        got_unsaved_changed = true
        msg.error('持久化设置保存失败，原数据已保留：' .. tostring(err))
        mp.osd_message(i18n.t('播放设置本次未保存，原配置已保留'), 4)
    end
    return ok == true
end

local function equal(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= 'table' then return a == b end
    for key, value in pairs(a) do if not equal(value, b[key]) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local function onInitialLoad()
    properties = load_config()

    for i, property in ipairs(persisted_properties) do
        local name = property
        local value = properties[name]
        if value ~= nil then
            mp.set_property_native(name, value)
        end
    end

    for i, property in ipairs(persisted_properties) do
        properties[property] = mp.get_property_native(property)
        local property_type = nil
        mp.observe_property(property, property_type, function(name)
            if isInitialized then
                local value = mp.get_property_native(name)
                -- print(string.format("%s changed to %s at %s", name, value,  os.time()))

                if equal(properties[name], value) then return end
                properties[name] = value
                dirty[name] = true
                got_unsaved_changed = true

                if save_timer then
                    save_timer:kill()
                    save_timer:resume()
                    got_unsaved_changed = true
                else
                    save_timer = mp.add_timeout(5, function()
                        save_config()
                    end)
                end
            end
        end)
    end

    isInitialized = true
end

onInitialLoad()
mp.register_event("shutdown", function()
    if got_unsaved_changed then
        save_config()
    end
end)
