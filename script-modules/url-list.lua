local M = {}

local function trim(value)
    return tostring(value or ''):gsub('^%s+', ''):gsub('%s+$', '')
end

-- Validate direct RTMP media URLs without decoding or rewriting stream keys.
function M.parse_rtmp(url)
    if type(url) ~= 'string' or #url > 16384 or url:find('[%z\1-\32\127]') then return end
    local scheme, authority, tail = url:match('^([%a]+)://([^/?#]+)(.*)$')
    if not scheme or not scheme:lower():match('^rtmps?$') or authority:find('@', 1, true) then return end
    local host, suffix = authority:match('^(%[[%x:%.]+%])(.*)$')
    if not host then host, suffix = authority:match('^([%w%.%-]+)(.*)$') end
    if not host then return end
    local port
    if suffix ~= '' then
        port = tonumber(suffix:match('^:(%d+)$'))
        if not port or port < 1 or port > 65535 then return end
    end
    if tail ~= '' and tail:sub(1, 1) ~= '/' then return end
    return {scheme = scheme:lower(), host = host, port = port}
end

---Parse one URL or a newline-delimited M3U URL list.
---@param text string
---@param opts? {parse_srt?: function, allow_rtmp?: boolean, t?: function} Keep legacy HTTP-only callers unchanged.
---@return string[]|nil urls
---@return string|nil error
function M.parse(text, opts)
    opts = opts or {}
    local t = opts.t or string.format
    local parse_srt = type(opts.parse_srt) == 'function' and opts.parse_srt or nil
    local allow_rtmp = opts.allow_rtmp == true
    text = tostring(text or ''):gsub('^\239\187\191', '')
    local urls, seen = {}, {}
    local invalid = nil
    local is_hls_manifest = false

    for raw_line in (text .. '\n'):gmatch('(.-)\r?\n') do
        local line = trim(raw_line)
        if line:match('^#EXT%-X%-') then
            is_hls_manifest = true
        elseif line ~= '' and not line:match('^#') then
            local lower = line:lower()
            if not lower:match('^https?://')
                and not (parse_srt and lower:match('^srt://') and parse_srt(line))
                and not (allow_rtmp and M.parse_rtmp(line)) then
                invalid = line
                break
            end
            if not seen[line] then
                seen[line] = true
                urls[#urls + 1] = line
            end
        end
    end

    if is_hls_manifest then
        return nil, t('检测到 HLS 清单正文，请粘贴该 m3u8 文件的网址，而不是分片列表')
    end
    if invalid then
        return nil, t(allow_rtmp and (parse_srt and '不支持的链接（仅限 HTTP/HTTPS、SRT 或 RTMP(S)）：%s'
            or '不支持的链接（仅限 HTTP/HTTPS 或 RTMP(S)）：%s')
            or parse_srt and '不支持的链接（仅限 HTTP/HTTPS 或 SRT）：%s'
            or '存在非 HTTP(S) 链接：%s', invalid)
    end
    if #urls == 0 then
        return nil, t(allow_rtmp and (parse_srt and '没有找到可用的 HTTP/HTTPS、SRT 或 RTMP(S) 链接'
            or '没有找到可用的 HTTP/HTTPS 或 RTMP(S) 链接')
            or parse_srt and '没有找到可用的 HTTP/HTTPS 或 SRT 链接'
            or '没有找到可用的 HTTP(S) 视频链接')
    end
    return urls, nil
end

return M
