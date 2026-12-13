local mp = require 'mp'
local msg = require 'mp.msg'

local SDL_BUFFER_SECONDS = 0.5

local function set_option_if_available(name, value)
    if mp.get_property_native('option-info/' .. name) == nil then
        return false
    end
    local ok = pcall(mp.set_property, name, tostring(value))
    return ok
end

local function configure_sdl_buffer()
    if set_option_if_available('sdl-buflen', SDL_BUFFER_SECONDS) then
        msg.info(string.format(
            'SDL fallback buffer hint configured: %.1fs',
            SDL_BUFFER_SECONDS
        ))
    end
end

-- Channel count and semantic routing are intentionally left untouched here.
-- The bundled SDL2 WASAPI backend supplies exact 5.1.4/7.1.4 speaker masks;
-- changing audio-channels in Lua would downmix or reorder the 12-channel PCM
-- stream before it reaches that fixed backend.
configure_sdl_buffer()
