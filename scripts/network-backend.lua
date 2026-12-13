local mp = require 'mp'
local msg = require 'mp.msg'

-- This build contains a Schannel-backed libcurl, but mpv leaves its curl
-- stream backend disabled with the bundled libavformat version.  Falling back
-- to FFmpeg's HTTPS implementation re-enters the OpenSSL TLS failure that
-- breaks cloud-drive signed URLs.  Enable curl only when this particular core
-- exposes the option, so shared/sidecar configurations stay compatible.
if mp.get_property_native('option-info/curl-enabled') ~= nil then
    local ok, err = pcall(mp.set_property, 'curl-enabled', 'yes')
    if ok then
        msg.info('Enabled the libcurl/Schannel network backend')
    else
        msg.warn('Could not enable the libcurl network backend: ' .. tostring(err))
    end
end
