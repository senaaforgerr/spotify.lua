--[[
  spotify.lua - Spotify-style music player for GTA SA-MP Mobile (MonetLoader + mimgui)
  Copyright (C) 2026 sena

  This program is free software: you can redistribute it and/or modify it under
  the terms of the GNU General Public License as published by the Free Software
  Foundation, either version 3 of the License, or (at your option) any later
  version.

  This program is distributed in the hope that it will be useful, but WITHOUT
  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
  FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

  You should have received a copy of the GNU General Public License along with
  this program. If not, see <https://www.gnu.org/licenses/>.
]]

script_name('Spotify')
script_author('sena')
script_version('1.0.2')
script_description('Spotify-style music player with full-length audio')

local ffi = require 'ffi'
local bit = require 'bit'
local imgui = require 'mimgui'
local cjson = require 'cjson'
local jsoncfg = require 'jsoncfg'
local sha1 = require 'sha1'
local basexx = require 'basexx'

local ROOT = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
local V = imgui.ImVec2

local function col(r, g, b, a)
  return (a or 255) * 16777216 + b * 65536 + g * 256 + r
end

local function col_r(c) return c % 256 end
local function col_g(c) return math.floor(c / 256) % 256 end
local function col_b(c) return math.floor(c / 65536) % 256 end

local C = {
  shell     = col(0, 0, 0, 176),
  panel     = col(17, 17, 17, 252),
  panel_hi  = col(24, 24, 24, 255),
  card      = col(30, 30, 30, 255),
  card_hi   = col(40, 40, 40, 255),
  line      = col(255, 255, 255, 20),
  text      = col(255, 255, 255, 255),
  dim       = col(179, 179, 179, 255),
  faint     = col(120, 120, 120, 255),
  green     = col(30, 215, 96, 255),
  green_hi  = col(64, 231, 122, 255),
  green_soft= col(30, 215, 96, 44),
  black     = col(0, 0, 0, 255),
  danger    = col(243, 114, 114, 255),
  white     = col(255, 255, 255, 255),
  overlay   = col(0, 0, 0, 150),
}

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function tick()
  if type(getTickCount) == 'function' then return getTickCount() end
  return os.time() * 1000
end

local function fmt_time(ms)
  if not ms or ms < 0 then return '0:00' end
  local total = math.floor(ms / 1000)
  local h = math.floor(total / 3600)
  local m = math.floor((total % 3600) / 60)
  local s = total % 60
  if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
  return string.format('%d:%02d', m, s)
end

local function urlencode(text)
  return (tostring(text):gsub('([^%w%-%._~])', function(ch)
    return string.format('%%%02X', ch:byte())
  end))
end

local function utf8_char(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096),
      0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xF0 + math.floor(cp / 262144),
    0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local function normalize(text)
  local lowered = tostring(text or ''):lower()
  lowered = lowered:gsub('&amp;', '&')
  lowered = lowered:gsub('\194\160', ' '):gsub('\226\128\175', ' ')
  lowered = lowered:gsub('\226\128\152', "'"):gsub('\226\128\153', "'")
  lowered = lowered:gsub('[%p%c]', ' ')
  lowered = lowered:gsub('%s+', ' ')
  return lowered:match('^%s*(.-)%s*$') or ''
end

local function word_hits(text, words)
  local hits = 0
  for i = 1, #words do
    local word = words[i]
    if #word >= 3 and text:find(word, 1, true) then hits = hits + 1 end
  end
  return hits
end

local function words_of(text)
  local out = {}
  for word in normalize(text):gmatch('%S+') do out[#out + 1] = word end
  return out
end

local function notify(message)
  print('[spotify] ' .. message)
  if type(sampAddChatMessage) == 'function' then
    pcall(sampAddChatMessage, '{1DB954}[spotify] {F0F0F0}' .. message, -1)
  end
end

local function seconds()
  return os.time()
end

local CFG_DEFAULT = {
  volume = 0.8,
  tab = 'home',
  device_id = '',
  search_hash = 'b02683192a98dde7966b5e6655a79eeb62713eab703eda9902c932818dd52751',
  client_version = '1.3.13.2949.g8a8fba1375fb',
}

local cfg = CFG_DEFAULT
do
  local ok, loaded = pcall(jsoncfg.load, CFG_DEFAULT, 'spotify')
  if ok and type(loaded) == 'table' then cfg = loaded end
  cfg.volume = clamp(tonumber(cfg.volume) or 0.8, 0.0, 1.0)
  local valid_tabs = { home = true, search = true, now = true, queue = true, info = true }
  if not valid_tabs[cfg.tab] then cfg.tab = 'home' end
  cfg.search_hash = type(cfg.search_hash) == 'string' and cfg.search_hash or CFG_DEFAULT.search_hash
  cfg.client_version = type(cfg.client_version) == 'string' and cfg.client_version or CFG_DEFAULT.client_version
end

math.randomseed(os.time() + (tonumber(tostring({}):sub(-6), 16) or 0))
local device_id_new = false
if type(cfg.device_id) ~= 'string' or #cfg.device_id ~= 32 then
  local parts = {}
  for i = 1, 32 do parts[i] = string.format('%x', math.random(0, 15)) end
  cfg.device_id = table.concat(parts)
  device_id_new = true
end

local cfg_dirty = device_id_new
local ui
local function save_cfg()
  cfg.volume = ui and ui.volume[0] and (ui.volume[0] / 100) or cfg.volume
  pcall(jsoncfg.save, cfg, 'spotify')
  cfg_dirty = false
end

local function package_name()
  local paths = { ROOT }
  if type(getGameDirectory) == 'function' then
    local ok, game = pcall(getGameDirectory)
    if ok and type(game) == 'string' then paths[#paths + 1] = game end
  end
  local info = debug and debug.getinfo and debug.getinfo(1, 'S')
  local source = info and info.source or ''
  if source:sub(1, 1) == '@' then source = source:sub(2) end
  if source ~= '' then paths[#paths + 1] = source end

  for i = 1, #paths do
    local path = paths[i]:gsub('\\', '/')
    local package = path:match('/Android/data/([^/]+)/')
      or path:match('/Android/media/([^/]+)/')
      or path:match('^/data/data/([^/]+)/')
    if package then return package end
  end

  -- Layout MonetLoader: <...>/<package>/monetloader
  local path = ROOT:gsub('\\', '/')
  local parts = {}
  for part in path:gmatch('([^/]+)') do parts[#parts + 1] = part end
  if parts[#parts] == 'monetloader' then return parts[#parts - 1] end
  return nil
end

local function internal_path(name)
  local package = package_name()
  if not package then return nil end
  return '/data/data/' .. package .. '/' .. name
end

local function copy_file(src, dst)
  local input, open_err = io.open(src, 'rb')
  if not input then return nil, 'open source: ' .. tostring(open_err) end
  local data = input:read('*a')
  input:close()
  if not data then return nil, 'read source' end

  local temp = dst .. '.tmp'
  local output, temp_err = io.open(temp, 'wb')
  if not output then return nil, 'open temp: ' .. tostring(temp_err) end
  local written = output:write(data)
  output:close()
  if not written then os.remove(temp); return nil, 'write temp' end

  local check = io.open(temp, 'rb')
  local size = check and check:seek('end')
  if check then check:close() end
  if size ~= #data then os.remove(temp); return nil, 'short write' end

  os.remove(dst)
  local renamed, rename_err = os.rename(temp, dst)
  if not renamed then os.remove(temp); return nil, 'rename: ' .. tostring(rename_err) end
  return true
end

local lib

local function native_source(abi)
  local candidates = {
    ROOT .. '/native/' .. abi .. '/libspaudio.so',
    ROOT .. '/lib/' .. abi .. '/libspaudio.so',
  }
  for i = 1, #candidates do
    local probe = io.open(candidates[i], 'rb')
    if probe then probe:close(); return candidates[i] end
  end
  return nil
end

local function ensure_lib()
  if lib then return lib end
  local abi = ffi.abi('64bit') and 'arm64-v8a' or 'armeabi-v7a'
  local source = native_source(abi)
  if not source then return nil, 'native/' .. abi .. '/libspaudio.so missing' end

  local dst = internal_path('libspaudio.so')
  if not dst then return nil, 'package not found' end
  local copied, err = copy_file(source, dst)
  if not copied then return nil, err end

  ffi.cdef([[
    int sp_audio_play(const char* url);
    void sp_audio_pause(void);
    void sp_audio_resume(void);
    void sp_audio_stop(void);
    void sp_audio_seek(int ms);
    void sp_audio_set_volume(float left, float right);
    int sp_audio_state(void);
    int sp_audio_get_position_ms(void);
    int sp_audio_get_duration_ms(void);
    int sp_audio_error(char* out, int capacity);

    int sp_http_request(const char* method, const char* url, const char* headers,
                        const char* body, int length);
    int sp_http_get(const char* url, const char* headers);
    int sp_http_state(int id);
    int sp_http_status(int id);
    int sp_http_size(int id);
    int sp_http_read(int id, void* out, int capacity);
    int sp_http_error(int id, char* out, int capacity);
    int sp_http_release(int id);
    void sp_http_shutdown(void);
    int sp_open_url(const char* url);
  ]])
  local ok, loaded = pcall(ffi.load, dst)
  if not ok then return nil, 'load: ' .. tostring(loaded) end
  lib = loaded
  print('[spotify] backend: native')
  return lib
end

local HTTP_TIMEOUT = 60000
local http_jobs = {}
local http_zombies = {}
local deferred = {}

local function defer(fn)
  deferred[#deferred + 1] = fn
end

local function safe_callback(fn, ...)
  if not fn then return end
  local ok, err = pcall(fn, ...)
  if not ok then print('[spotify] callback error: ' .. tostring(err)) end
end

local function flush_deferred()
  if #deferred == 0 then return end
  local list = deferred
  deferred = {}
  for i = 1, #list do safe_callback(list[i]) end
end

local HTTP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' ..
  '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'

local function headers_text(pairs_list)
  local out = {}
  local has_ua = false
  for i = 1, #pairs_list do
    local name = tostring(pairs_list[i][1])
    if name:lower() == 'user-agent' then has_ua = true end
    out[i] = name .. ': ' .. tostring(pairs_list[i][2])
  end
  if not has_ua then out[#out + 1] = 'User-Agent: ' .. HTTP_UA end
  return table.concat(out, '\n') .. '\n'
end

local function body_message(text, status)
  if type(text) == 'string' and #text > 0 then
    local ok, data = pcall(cjson.decode, text)
    if ok and type(data) == 'table' then
      local err = data.error
      if type(err) == 'table' then
        if type(err.message) == 'string' then return err.message end
        if type(err.status) == 'string' then return err.status end
      elseif type(err) == 'string' then
        return err
      end
      if type(data.errors) == 'table' and type(data.errors[1]) == 'table' then
        local first = data.errors[1]
        if type(first.message) == 'string' then return first.message end
      end
    end
  end
  return status and status > 0 and ('HTTP ' .. status) or 'network error'
end

local function http_do(kind, method, url, headers, body, extra)
  extra = extra or {}
  local id = lib.sp_http_request(method, url, headers, body, body and #body or 0)
  if id <= 0 then
    print('[spotify] http request rejected: ' .. tostring(id))
    defer(function()
      safe_callback(extra.on_error, 'HTTP queue full / native not ready')
    end)
    return nil
  end
  http_jobs[id] = {
    kind = kind,
    raw = extra.raw == true,
    on_done = extra.on_done,
    on_error = extra.on_error,
    started = tick(),
    timeout = extra.timeout or HTTP_TIMEOUT,
  }
  return id
end

local function poll_http()
  local now = tick()
  for id, job in pairs(http_jobs) do
    local st = lib.sp_http_state(id)
    if st == 2 then
      http_jobs[id] = nil
      local status = lib.sp_http_status(id)
      local size = lib.sp_http_size(id)
      if size < 0 then size = 0 end
      local buf = ffi.new('uint8_t[?]', math.max(1, size))
      local got = size > 0 and lib.sp_http_read(id, buf, size) or 0
      lib.sp_http_release(id)
      if got < 0 then got = 0 end
      if status < 200 or status >= 300 then
        local text = got > 0 and ffi.string(buf, got) or ''
        safe_callback(job.on_error, body_message(text, status), status)
      elseif job.raw then
        safe_callback(job.on_done, buf, got, status)
      else
        local text = got > 0 and ffi.string(buf, got) or ''
        safe_callback(job.on_done, text, status)
      end
    elseif st == 3 then
      http_jobs[id] = nil
      local buf = ffi.new('char[192]')
      local message = 'network error'
      if lib.sp_http_error(id, buf, 192) ~= 0 then message = ffi.string(buf) end
      local status = lib.sp_http_status(id)
      lib.sp_http_release(id)
      safe_callback(job.on_error, message, status)
    elseif st < 0 then
      http_jobs[id] = nil
      safe_callback(job.on_error, 'request lost')
    elseif now - job.started > job.timeout then
      http_jobs[id] = nil
      http_zombies[#http_zombies + 1] = id
      safe_callback(job.on_error, 'timeout')
    end
  end

  for i = #http_zombies, 1, -1 do
    local id = http_zombies[i]
    local st = lib.sp_http_state(id)
    if st == 2 or st == 3 or st < 0 then
      if lib.sp_http_release(id) == 0 or st < 0 then table.remove(http_zombies, i) end
    end
  end

  flush_deferred()
end

local TOTP_SECRETS = {
  [61] = { 44, 55, 47, 42, 70, 40, 34, 114, 76, 74, 50, 111, 120, 97, 75, 76,
           94, 102, 43, 69, 49, 120, 118, 80, 64, 78 },
  [60] = { 79, 109, 69, 123, 90, 65, 46, 74, 94, 34, 58, 48, 70, 71, 92, 85,
           122, 63, 91, 64, 87, 87 },
  [59] = { 123, 105, 79, 70, 110, 59, 52, 125, 60, 49, 80, 70, 89, 75, 80, 86,
           63, 53, 123, 37, 117, 49, 52, 93, 77, 62, 47, 86, 48, 104, 68, 72 },
}
local TOTP_ORDER = { 61, 60, 59 }

local function totp_code(version, timestamp)
  local secret = TOTP_SECRETS[version]
  if not secret then return nil end
  local key_parts = {}
  for i = 1, #secret do
    key_parts[i] = tostring(bit.bxor(secret[i], (i - 1) % 33 + 9))
  end
  local key = table.concat(key_parts)

  local counter = math.floor(timestamp / 30)
  local b1 = counter % 256; counter = math.floor(counter / 256)
  local b2 = counter % 256; counter = math.floor(counter / 256)
  local b3 = counter % 256; counter = math.floor(counter / 256)
  local b4 = counter % 256
  local message = string.char(0, 0, 0, 0, b4, b3, b2, b1)
  local digest = sha1.hmac_binary(key, message)
  local offset = digest:byte(20) % 16 + 1
  local x1, x2, x3, x4 = digest:byte(offset, offset + 3)
  local value = ((x1 % 128) * 16777216 + x2 * 65536 + x3 * 256 + x4) % 1000000
  return string.format('%06d', value)
end

local SPOTIFY_HOME = 'https://open.spotify.com/'
local SPOTIFY_CLIENT_ID = 'd8a5ed958d274c2e8ee717e6a4b0971d'

local spotify = {
  token = nil,
  token_expires = 0,
  client_id = SPOTIFY_CLIENT_ID,
  client_token = nil,
  client_token_expires = 0,
  version = cfg.client_version,
  hash = cfg.search_hash,
  token_pending = false,
  token_waiters = {},
  client_pending = false,
  client_waiters = {},
}

local function take_waiters(waiters, ok, message)
  local list = waiters
  for i = 1, #list do list[i](ok, message) end
end

local function request_token(version_index)
  local version = TOTP_ORDER[version_index]
  if not version then
    local waiters = spotify.token_waiters
    spotify.token_waiters = {}
    spotify.token_pending = false
    take_waiters(waiters, false, 'all Spotify token versions rejected')
    return
  end

  local code = totp_code(version, seconds())
  local url = SPOTIFY_HOME .. 'api/token?reason=init&productType=web-player' ..
    '&totp=' .. urlencode(code) .. '&totpVer=' .. version .. '&totpServer=' .. urlencode(code)
  http_do('token', 'GET', url, headers_text({
    { 'Accept', 'application/json' },
    { 'Referer', SPOTIFY_HOME },
    { 'Origin', 'https://open.spotify.com' },
  }), nil, {
    timeout = 30000,
    on_done = function(text)
      local ok, data = pcall(cjson.decode, text)
      if ok and type(data) == 'table' and type(data.accessToken) == 'string' then
        spotify.token = data.accessToken
        spotify.client_id = type(data.clientId) == 'string' and data.clientId or SPOTIFY_CLIENT_ID
        spotify.token_expires = tonumber(data.accessTokenExpirationTimestampMs) or (seconds() * 1000 + 300000)
        spotify.token_pending = false
        local waiters = spotify.token_waiters
        spotify.token_waiters = {}
        take_waiters(waiters, true)
        return
      end
      request_token(version_index + 1)
    end,
    on_error = function()
      request_token(version_index + 1)
    end,
  })
end

local function ensure_token(callback)
  if spotify.token and seconds() * 1000 < spotify.token_expires - 60000 then
    callback(true)
    return
  end
  spotify.token_waiters[#spotify.token_waiters + 1] = callback
  if spotify.token_pending then return end
  spotify.token_pending = true
  request_token(1)
end

local function fetch_client_version(callback)
  http_do('version', 'GET', SPOTIFY_HOME, headers_text({
    { 'Accept', 'text/html,application/xhtml+xml' },
  }), nil, {
    timeout = 45000,
    on_done = function(text)
      local encoded = text:match('<script id="appServerConfig" type="text/plain">(.-)</script>')
      if not encoded then callback(nil); return end
      local decoded = basexx.from_base64(encoded)
      local ok, data = pcall(cjson.decode, decoded)
      if not ok or type(data) ~= 'table' or type(data.clientVersion) ~= 'string' then
        callback(nil)
        return
      end
      spotify.version = data.clientVersion
      cfg.client_version = data.clientVersion
      cfg_dirty = true
      callback(data.clientVersion)
    end,
    on_error = function() callback(nil) end,
  })
end

local function request_client_token(retried)
  local payload = {
    client_data = {
      client_version = spotify.version,
      client_id = spotify.client_id,
      js_sdk_data = {
        device_brand = 'unknown',
        device_model = 'unknown',
        os = 'windows',
        os_version = 'NT 10.0',
        device_id = cfg.device_id,
        device_type = 'computer',
      },
    },
  }
  local body = cjson.encode(payload)
  http_do('client_token', 'POST', 'https://clienttoken.spotify.com/v1/clienttoken',
    headers_text({
      { 'Accept', 'application/json' },
      { 'Content-Type', 'application/json' },
      { 'Origin', 'https://open.spotify.com' },
    }), body, {
      timeout = 30000,
      on_done = function(text)
        local ok, data = pcall(cjson.decode, text)
        local granted = ok and type(data) == 'table' and data.granted_token
        if type(granted) == 'table' and type(granted.token) == 'string' then
          spotify.client_token = granted.token
          local life = tonumber(granted.expires_after_seconds) or tonumber(granted.expires_in) or 3600
          spotify.client_token_expires = seconds() * 1000 + life * 1000
          spotify.client_pending = false
          local waiters = spotify.client_waiters
          spotify.client_waiters = {}
          take_waiters(waiters, true)
          return
        end
        if not retried then
          fetch_client_version(function(version)
            if version then
              request_client_token(true)
            else
              local waiters = spotify.client_waiters
              spotify.client_waiters = {}
              spotify.client_pending = false
              take_waiters(waiters, false, 'Spotify web player version not found')
            end
          end)
        else
          local waiters = spotify.client_waiters
          spotify.client_waiters = {}
          spotify.client_pending = false
          take_waiters(waiters, false, 'Spotify client token rejected')
        end
      end,
      on_error = function()
        local waiters = spotify.client_waiters
        spotify.client_waiters = {}
        spotify.client_pending = false
        take_waiters(waiters, false, 'Spotify client token failed')
      end,
    })
end

local function ensure_client_token(callback)
  if spotify.client_token and seconds() * 1000 < spotify.client_token_expires - 60000 then
    callback(true)
    return
  end
  spotify.client_waiters[#spotify.client_waiters + 1] = callback
  if spotify.client_pending then return end
  spotify.client_pending = true
  request_client_token(false)
end

local search_seq = 0

local function best_source(sources)
  if type(sources) ~= 'table' then return nil end
  local best, best_px = nil, -1
  for i = 1, #sources do
    local source = sources[i]
    if type(source) == 'table' and type(source.url) == 'string' then
      local w = tonumber(source.width) or tonumber(source.maxWidth) or 0
      local h = tonumber(source.height) or tonumber(source.maxHeight) or 0
      local px = w * h
      if px >= best_px then
        best_px = px
        best = source.url
      end
    end
  end
  return best
end

local function parse_hex_color(hex)
  local r, g, b = tostring(hex or ''):match('^#(%x%x)(%x%x)(%x%x)$')
  if not r then return nil end
  return col(tonumber(r, 16), tonumber(g, 16), tonumber(b, 16), 255)
end

local function parse_search_tracks(text)
  local ok, data = pcall(cjson.decode, text)
  if not ok or type(data) ~= 'table' then return nil, 'Corrupt Spotify JSON' end
  local items = data.data and data.data.searchV2 and data.data.searchV2.tracksV2
    and data.data.searchV2.tracksV2.items
  if type(items) ~= 'table' then return nil, 'Spotify search schema changed' end

  local out = {}
  for i = 1, #items do
    local wrapper = items[i]
    local d = wrapper and wrapper.item and wrapper.item.data
    if type(d) == 'table' and type(d.id) == 'string' then
      local names = {}
      local artist_items = d.artists and d.artists.items
      if type(artist_items) == 'table' then
        for j = 1, #artist_items do
          local profile = artist_items[j] and artist_items[j].profile
          if profile and type(profile.name) == 'string' then names[#names + 1] = profile.name end
        end
      end
      local album = d.albumOfTrack or {}
      local cover_art = album.coverArt or {}
      local cover = best_source(cover_art.sources)
      local tint = cover_art.extractedColors and cover_art.extractedColors.colorDark
      out[#out + 1] = {
        id = d.id,
        title = d.name or 'Untitled',
        artists = #names > 0 and table.concat(names, ', ') or 'Unknown artist',
        album = album.name or '',
        duration = d.duration and tonumber(d.duration.totalMilliseconds) or 0,
        cover = cover,
        cover_is_album = true,
        tint = tint and parse_hex_color(tint.hex) or nil,
        uri = d.uri,
      }
    end
  end
  return out
end

local discover_hash

local function pathfinder_search(query, retried, callback)
  local variables = cjson.encode({ searchTerm = query, offset = 0, limit = 20 })
  local extensions = cjson.encode({
    persistedQuery = { version = 1, sha256Hash = spotify.hash },
  })
  local url = 'https://api-partner.spotify.com/pathfinder/v1/query?' ..
    'operationName=searchTracks&variables=' .. urlencode(variables) ..
    '&extensions=' .. urlencode(extensions)

  http_do('search', 'GET', url, headers_text({
    { 'Accept', 'application/json' },
    { 'Authorization', 'Bearer ' .. (spotify.token or '') },
    { 'Client-Token', spotify.client_token or '' },
    { 'Spotify-App-Version', spotify.version },
    { 'App-Platform', 'WebPlayer' },
    { 'Referer', SPOTIFY_HOME },
    { 'Origin', 'https://open.spotify.com' },
  }), nil, {
    timeout = 45000,
    on_done = function(text, status)
      if status == 200 then
        local items, err = parse_search_tracks(text)
        callback(items, err)
        return
      end
      if (status == 401 or status == 403) and not retried then
        spotify.token = nil
        spotify.client_token = nil
        ensure_token(function(ok)
          if not ok then callback(nil, 'Spotify token rejected'); return end
          ensure_client_token(function(ok2)
            if not ok2 then callback(nil, 'Spotify client token rejected'); return end
            pathfinder_search(query, true, callback)
          end)
        end)
        return
      end
      if status == 400 and (text:find('PersistedQuery', 1, true) or
          text:find('persistedQuery', 1, true) or text:find('sha256', 1, true)) and not retried then
        discover_hash(function(ok)
          if ok then pathfinder_search(query, true, callback)
          else callback(nil, 'Spotify search hash not found') end
        end)
        return
      end
      if status == 429 then callback(nil, 'Spotify rate limit. Try again later.'); return end
      callback(nil, body_message(text, status))
    end,
    on_error = function(message)
      callback(nil, message)
    end,
  })
end

local function spotify_search(query, callback)
  search_seq = search_seq + 1
  local seq = search_seq
  ensure_token(function(ok)
    if seq ~= search_seq then return end
    if not ok then callback(nil, 'Spotify anonymous token failed'); return end
    ensure_client_token(function(ok2)
      if seq ~= search_seq then return end
      if not ok2 then callback(nil, 'Spotify client token failed'); return end
      pathfinder_search(query, false, callback)
    end)
  end)
end

local discovering = false
local discover_waiters = {}

local function discover_finish(ok, message)
  discovering = false
  local list = discover_waiters
  discover_waiters = {}
  for i = 1, #list do list[i](ok, message) end
end

local function find_search_hash_in(text)
  local needle = '"searchTracks","query","'
  local start = 1
  while true do
    local pos = text:find(needle, start, true)
    if not pos then break end
    local hash = text:sub(pos + #needle, pos + #needle + 63)
    if #hash == 64 and hash:match('^%x+$') then return hash end
    start = pos + 1
  end
  needle = '"searchTracks","mutation","'
  start = 1
  while true do
    local pos = text:find(needle, start, true)
    if not pos then break end
    local hash = text:sub(pos + #needle, pos + #needle + 63)
    if #hash == 64 and hash:match('^%x+$') then return hash end
    start = pos + 1
  end
  return nil
end

local function try_search_chunks(chunks, index, callback)
  if index > #chunks then callback(nil); return end
  http_do('chunk', 'GET', chunks[index], headers_text({
    { 'Accept', 'application/javascript' },
  }), nil, {
    timeout = 90000,
    on_done = function(text)
      local hash = find_search_hash_in(text)
      if hash then callback(hash) else try_search_chunks(chunks, index + 1, callback) end
    end,
    on_error = function() try_search_chunks(chunks, index + 1, callback) end,
  })
end

discover_hash = function(callback)
  discover_waiters[#discover_waiters + 1] = callback
  if discovering then return end
  discovering = true

  http_do('home', 'GET', SPOTIFY_HOME, headers_text({
    { 'Accept', 'text/html,application/xhtml+xml' },
  }), nil, {
    timeout = 45000,
    on_done = function(html)
      local encoded = html:match('<script id="appServerConfig" type="text/plain">(.-)</script>')
      if encoded then
        local decoded = basexx.from_base64(encoded)
        local ok, data = pcall(cjson.decode, decoded)
        if ok and type(data) == 'table' and type(data.clientVersion) == 'string' then
          spotify.version = data.clientVersion
          cfg.client_version = data.clientVersion
          cfg_dirty = true
        end
      end

      local pack = html:match('src="([^"]*web%-player/web%-player[^"]*%.js)"')
      if not pack then discover_finish(false, 'web player bundle not found'); return end
      if pack:sub(1, 1) == '/' then pack = 'https://open.spotify.com' .. pack end

      http_do('pack', 'GET', pack, headers_text({
        { 'Accept', 'application/javascript' },
      }), nil, {
        timeout = 120000,
        on_done = function(js)
          local direct = find_search_hash_in(js)
          if direct then
            spotify.hash = direct
            cfg.search_hash = direct
            cfg_dirty = true
            discover_finish(true)
            return
          end

          local keys = {}
          local seen_keys = {}
          local start = 1
          while true do
            local pos = js:find('xpui-routes-search', start, true)
            if not pos then break end
            local before = js:sub(math.max(1, pos - 96), pos - 1)
            local key = before:match('(%d+):"$')
            if key and not seen_keys[key] then
              seen_keys[key] = true
              keys[#keys + 1] = key
            end
            start = pos + 1
          end

          local hashes = {}
          local seen_hashes = {}
          for i = 1, #keys do
            local prefix = keys[i] .. ':"'
            local at = 1
            while true do
              local pos = js:find(prefix, at, true)
              if not pos then break end
              local hash = js:sub(pos + #prefix, pos + #prefix + 7)
              if #hash == 8 and hash:match('^%x+$') and not seen_hashes[hash] then
                seen_hashes[hash] = true
                hashes[#hashes + 1] = hash
              end
              at = pos + 1
            end
          end

          if #hashes == 0 then discover_finish(false, 'search chunk not found'); return end
          local base = pack:match('^(.*)/[^/]+$')
          if not base then discover_finish(false, 'invalid bundle URL'); return end
          local chunks = {}
          for i = 1, math.min(#hashes, 8) do
            chunks[i] = base .. '/xpui-routes-search.' .. hashes[i] .. '.js'
          end
          try_search_chunks(chunks, 1, function(hash)
            if not hash then discover_finish(false, 'searchTracks hash not found'); return end
            spotify.hash = hash
            cfg.search_hash = hash
            cfg_dirty = true
            discover_finish(true)
          end)
        end,
        on_error = function(message) discover_finish(false, message) end,
      })
    end,
    on_error = function(message) discover_finish(false, message) end,
  })
end

local HOME_PLAYLISTS = {
  { id = '37i9dQZF1DXcBWIGoYBM5M', name = "Today's Top Hits", desc = 'The hottest songs right now' },
  { id = '37i9dQZEVXbMDoHDwVN2tF', name = 'Top 50 - Global', desc = 'Daily global chart' },
  { id = '37i9dQZF1DX0XUsuxWHRQd', name = 'RapCaviar', desc = 'Essential rap and hip-hop' },
  { id = '37i9dQZF1DWUa8ZRTfalHk', name = 'Pop Rising', desc = 'New pop on the rise' },
}

local state
state = {
  tab = cfg.tab,
  scale = 1.0,
  home = {},
  home_loaded = false,
  detail = nil,
  scroll = {},
  search_query = '',
  search_items = {},
  search_error = nil,
  searching = false,
  search_seq = 0,
  search_typing_at = 0,
  now = nil,
  queue = {},
  queue_index = 0,
  status = 'idle',
  error = nil,
  source = nil,
  audio_state = 0,
  position = 0,
  duration = 0,
  started = false,
  resolve_seq = 0,
  toast_text = nil,
  toast_until = 0,
  repeat_one = false,
  shuffle = false,
  shuffle_bag = {},
  shuffle_history = {},
}

for i = 1, #HOME_PLAYLISTS do
  local meta = HOME_PLAYLISTS[i]
  state.home[i] = {
    id = meta.id,
    name = meta.name,
    desc = meta.desc,
  }
end

ui = {
  open = imgui.new.bool(false),
  volume = imgui.new.int(math.floor(cfg.volume * 100 + 0.5)),
  query = imgui.new.char[128](),
  seeking = false,
  seek_frac = 0,
  seek_id = nil,
  vol_drag = false,
  focus_search = false,
  tap_block_frame = -1,
  list_drag = nil,
  inertia = nil,
  sb_drag = nil,
}

local request_cover
local function release_texture(tex)
  if not tex then return end
  pcall(ffi.gc, tex, nil)
  pcall(imgui.ReleaseTexture, tex)
end

local function dig(root, ...)
  local node = root
  for i = 1, select('#', ...) do
    if type(node) ~= 'table' then return nil end
    node = node[select(i, ...)]
  end
  return node
end

local function parse_embed(text)
  local raw = text:match('<script id="__NEXT_DATA__" type="application/json">(.-)</script>')
  if not raw then return nil, 'Embed data not found' end
  local ok, data = pcall(cjson.decode, raw)
  if not ok then return nil, 'Corrupt embed JSON' end
  local entity = dig(data, 'props', 'pageProps', 'state', 'data', 'entity')
  if type(entity) ~= 'table' then return nil, 'Embed entity not found' end

  local cover = best_source(dig(entity, 'coverArt', 'sources'))

  local name = entity.name or entity.title or 'Playlist'
  local out = {
    name = name,
    desc = entity.subtitle or 'Spotify',
    cover = cover,
    tracks = {},
  }
  local list = entity.trackList
  if type(list) == 'table' then
    for i = 1, #list do
      local track = list[i]
      if type(track) == 'table' and track.isPlayable ~= false and type(track.title) == 'string' then
        local id = type(track.uri) == 'string' and track.uri:match('spotify:track:([%w]+)') or nil
        out.tracks[#out.tracks + 1] = {
          id = id or ('playlist-' .. i),
          title = track.title,
          artists = track.subtitle or 'Unknown artist',
          album = name,
          duration = tonumber(track.duration) or 0,
          cover = cover,
          cover_is_album = false,
          uri = track.uri,
        }
      end
    end
  end
  return out
end

local function playlist_done(meta, ok, message)
  meta.loading = false
  if not ok then meta.error = message end
  local waiters = meta.waiters or {}
  meta.waiters = {}
  for i = 1, #waiters do waiters[i](ok, message) end
end

local function load_playlist(meta, callback)
  if meta.tracks then callback(true); return end
  meta.waiters = meta.waiters or {}
  meta.waiters[#meta.waiters + 1] = callback
  if meta.loading then return end
  meta.loading = true
  meta.error = nil

  http_do('playlist', 'GET',
    'https://open.spotify.com/embed/playlist/' .. meta.id,
    headers_text({ { 'Accept', 'text/html' } }), nil, {
      timeout = 45000,
      on_done = function(text)
        local parsed, err = parse_embed(text)
        if not parsed then playlist_done(meta, false, err); return end
        meta.name = parsed.name
        meta.desc = parsed.desc
        meta.cover = parsed.cover or meta.cover
        meta.tracks = parsed.tracks
        local total = 0
        for i = 1, #parsed.tracks do total = total + (parsed.tracks[i].duration or 0) end
        meta.total_ms = total
        if meta.cover then request_cover(meta.cover) end
        playlist_done(meta, true)
      end,
      on_error = function(message)
        playlist_done(meta, false, message)
      end,
    })
end

local function load_home_playlists()
  if state.home_loaded then return end
  state.home_loaded = true
  for i = 1, #state.home do
    load_playlist(state.home[i], function() end)
  end
end

local function fetch_track_meta(item)
  if not item or item.cover_is_album or item.meta_loading or not item.id then return end
  if not tostring(item.id):match('^%w+$') then return end
  item.meta_loading = true
  http_do('track', 'GET', 'https://open.spotify.com/embed/track/' .. item.id,
    headers_text({ { 'Accept', 'text/html' } }), nil, {
      timeout = 30000,
      on_done = function(text)
        item.meta_loading = false
        local raw = text:match('<script id="__NEXT_DATA__" type="application/json">(.-)</script>')
        if not raw then return end
        local ok, data = pcall(cjson.decode, raw)
        if not ok or type(data) ~= 'table' then return end
        local entity = dig(data, 'props', 'pageProps', 'state', 'data', 'entity')
        if type(entity) ~= 'table' then return end
        local cover = best_source(dig(entity, 'visualIdentity', 'image'))
        if cover then
          item.cover = cover
          item.cover_is_album = true
          request_cover(item.cover)
        end
        local base = dig(entity, 'visualIdentity', 'backgroundTintedBase') or
          dig(entity, 'visualIdentity', 'backgroundBase')
        if type(base) == 'table' then
          item.tint = col(math.floor(tonumber(base.red) or 0),
            math.floor(tonumber(base.green) or 0),
            math.floor(tonumber(base.blue) or 0), 255)
        end
      end,
      on_error = function() item.meta_loading = false end,
    })
end

local YT_SEARCH_CLIENT = {
  clientName = 'WEB',
  clientVersion = '2.20250312.04.00',
  hl = 'en',
  gl = 'US',
}
local YT_PLAYER_CLIENTS = {
  {
    clientName = 'ANDROID',
    clientVersion = '20.10.38',
    androidSdkVersion = 34,
    osName = 'Android',
    osVersion = '14',
    hl = 'en',
    gl = 'US',
  },
  {
    clientName = 'ANDROID_VR',
    clientVersion = '1.60.19',
    deviceMake = 'Oculus',
    deviceModel = 'Quest 3',
    androidSdkVersion = 32,
    osName = 'Android',
    osVersion = '12L',
    hl = 'en',
    gl = 'US',
  },
}
local function runs_text(node)
  if type(node) ~= 'table' then return nil end
  if type(node.simpleText) == 'string' then return node.simpleText end
  if type(node.runs) == 'table' then
    local parts = {}
    for i = 1, #node.runs do
      if type(node.runs[i].text) == 'string' then parts[#parts + 1] = node.runs[i].text end
    end
    if #parts > 0 then return table.concat(parts) end
  end
  return nil
end

local function parse_clock(text)
  if type(text) ~= 'string' then return nil end
  local parts = {}
  for value in text:gmatch('%d+') do parts[#parts + 1] = tonumber(value) end
  if #parts == 2 then return parts[1] * 60 + parts[2] end
  if #parts == 3 then return parts[1] * 3600 + parts[2] * 60 + parts[3] end
  return nil
end

local function official_badge(video)
  local groups = { video.ownerBadges, video.badges }
  for g = 1, #groups do
    local badges = groups[g]
    if type(badges) == 'table' then
      for i = 1, #badges do
        local renderer = badges[i] and badges[i].metadataBadgeRenderer
        if type(renderer) == 'table' then
          local label = tostring(renderer.label or '')
          local style = tostring(renderer.style or '')
          if label:find('Official', 1, true) or style:find('VERIFIED', 1, true) then
            return true
          end
        end
      end
    end
  end
  return false
end

local function collect_videos(root)
  local out = {}
  local stack = { root }
  local visited = 0
  while #stack > 0 do
    local node = table.remove(stack)
    if type(node) == 'table' then
      visited = visited + 1
      if visited <= 20000 then
        local video = node.videoRenderer or node.compactVideoRenderer
        if type(video) == 'table' and type(video.videoId) == 'string' then
          local title = runs_text(video.title)
          local channel = runs_text(video.ownerText) or runs_text(video.longBylineText) or
            runs_text(video.shortBylineText)
          if title and channel then
            out[#out + 1] = {
              id = video.videoId,
              title = title,
              channel = channel,
              seconds = parse_clock(runs_text(video.lengthText)),
              official = official_badge(video),
            }
          end
        end
        for _, value in pairs(node) do
          if type(value) == 'table' then stack[#stack + 1] = value end
        end
      end
    end
  end
  return out
end

local NEGATIVE_WORDS = {
  'live', 'cover', 'remix', 'karaoke', 'instrumental', 'nightcore',
  'sped up', 'slowed', 'reverb', 'reaction', 'parody', 'tutorial',
}

local function score_candidate(candidate, item)
  local target = item.duration > 0 and item.duration / 1000 or nil
  local delta = target and candidate.seconds and math.abs(candidate.seconds - target) or nil
  if delta and delta > 5 then return nil end

  local title_norm = normalize(item.title)
  local artist_norm = normalize(item.artists)
  local candidate_text = normalize(candidate.title)
  local channel_norm = normalize(candidate.channel)

  local title_hits = word_hits(candidate_text, words_of(item.title))
  local artist_hits = word_hits(candidate_text .. ' ' .. channel_norm, words_of(item.artists))

  local score = title_hits * 14 + artist_hits * 10
  if delta then
    if delta <= 1 then
      score = score + 36
    elseif delta <= 3 then
      score = score + 22
    else
      score = score + 8
    end
  end
  if artist_norm ~= '' and channel_norm:find(artist_norm, 1, true) then score = score + 36 end
  if channel_norm:find('topic', 1, true) then score = score + 16 end
  if candidate.official then score = score + 10 end
  if title_hits == 0 and artist_hits == 0 then score = score - 60 end

  for i = 1, #NEGATIVE_WORDS do
    local word = NEGATIVE_WORDS[i]
    if candidate_text:find(word, 1, true) and not title_norm:find(word, 1, true) then
      score = score - 120
    end
  end
  return score, delta
end

local function yt_search(item, attempt, callback)
  local query = item.title .. ' ' .. item.artists
  if attempt > 1 then query = query .. ' audio' end
  local body = cjson.encode({
    context = { client = YT_SEARCH_CLIENT },
    query = query,
    params = 'EgIQAQ%3D%3D',
  })
  http_do('yt_search', 'POST', 'https://www.youtube.com/youtubei/v1/search?prettyPrint=false',
    headers_text({
      { 'Accept', 'application/json' },
      { 'Content-Type', 'application/json' },
    }), body, {
      timeout = 45000,
      on_done = function(text)
        local ok, data = pcall(cjson.decode, text)
        if not ok or type(data) ~= 'table' then callback(nil, 'Corrupt YouTube JSON'); return end
        local videos = collect_videos(data)
        local ranked = {}
        for i = 1, #videos do
          local score, delta = score_candidate(videos[i], item)
          if score and score > 0 then
            videos[i].score = score
            videos[i].delta = delta
            ranked[#ranked + 1] = videos[i]
          end
        end
        table.sort(ranked, function(a, b) return a.score > b.score end)
        callback(ranked)
      end,
      on_error = function(message) callback(nil, message) end,
    })
end

local function pick_audio(data)
  local formats = data.formats or {}
  local adaptive = data.adaptiveFormats or {}
  local function usable(format)
    return type(format.url) == 'string' and format.url ~= ''
  end

  for i = 1, #formats do
    if tonumber(formats[i].itag) == 18 and usable(formats[i]) then return formats[i] end
  end
  for i = 1, #formats do
    if tonumber(formats[i].itag) == 140 and usable(formats[i]) then return formats[i] end
  end
  for i = 1, #adaptive do
    if tonumber(adaptive[i].itag) == 140 and usable(adaptive[i]) then return adaptive[i] end
  end
  for i = 1, #adaptive do
    local mime = tostring(adaptive[i].mimeType or '')
    if mime:find('audio/mp4', 1, true) and usable(adaptive[i]) then return adaptive[i] end
  end
  for i = 1, #adaptive do
    local mime = tostring(adaptive[i].mimeType or '')
    if mime:find('audio/', 1, true) and usable(adaptive[i]) then return adaptive[i] end
  end
  return nil
end

local function yt_player(candidate, item, callback, client_index)
  client_index = client_index or 1
  local client = YT_PLAYER_CLIENTS[client_index]
  local function retry_or_fail(message)
    if client_index < #YT_PLAYER_CLIENTS then
      yt_player(candidate, item, callback, client_index + 1)
    else
      callback(nil, message)
    end
  end

  local body = cjson.encode({
    context = { client = client },
    videoId = candidate.id,
    contentCheckOk = true,
    racyCheckOk = true,
  })
  http_do('yt_player', 'POST', 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
    headers_text({
      { 'Accept', 'application/json' },
      { 'Content-Type', 'application/json' },
    }), body, {
      timeout = 45000,
      on_done = function(text)
        local ok, data = pcall(cjson.decode, text)
        if not ok or type(data) ~= 'table' then callback(nil, 'Corrupt player JSON'); return end
        local playability = data.playabilityStatus or {}
        if playability.status ~= 'OK' then
          retry_or_fail(tostring(playability.reason or playability.status or 'unavailable'))
          return
        end
        local details = data.videoDetails or {}
        local length = tonumber(details.lengthSeconds)
        local target = item.duration > 0 and item.duration / 1000 or nil
        if target and length and math.abs(length - target) > 5 then
          callback(nil, 'audio duration mismatch')
          return
        end
        local format = pick_audio(data.streamingData or {})
        if not format then retry_or_fail('audio URL unavailable'); return end
        callback(format.url, {
          title = details.title or candidate.title,
          author = details.author or candidate.channel,
          itag = tonumber(format.itag),
          length = length,
        })
      end,
      on_error = function(message) retry_or_fail(message) end,
    })
end

local function try_players(candidates, index, item, callback)
  if index > #candidates or index > 4 then
    callback(nil, 'no matching full audio source')
    return
  end
  yt_player(candidates[index], item, function(url, meta)
    if url then callback(url, meta)
    else try_players(candidates, index + 1, item, callback) end
  end)
end

local function yt_resolve(item, attempt, callback)
  yt_search(item, attempt, function(candidates, err)
    if not candidates then
      if attempt < 2 then yt_resolve(item, attempt + 1, callback)
      else callback(nil, err or 'YouTube search failed') end
      return
    end
    if #candidates == 0 then
      if attempt < 2 then yt_resolve(item, attempt + 1, callback)
      else callback(nil, 'song not found on YouTube') end
      return
    end
    try_players(candidates, 1, item, function(url, meta)
      if url then
        callback(url, meta)
      elseif attempt < 2 then
        yt_resolve(item, attempt + 1, callback)
      else
        callback(nil, 'full audio not found (30-second preview not used)')
      end
    end)
  end)
end

local function set_toast(text)
  state.toast_text = text
  state.toast_until = tick() + 4000
end

local function refill_shuffle_bag(except_index, keep_history)
  local bag = {}
  for i = 1, #state.queue do
    if i ~= except_index then bag[#bag + 1] = i end
  end
  for i = #bag, 2, -1 do
    local j = math.random(i)
    bag[i], bag[j] = bag[j], bag[i]
  end
  state.shuffle_bag = bag
  if not keep_history then state.shuffle_history = {} end
end

local function toggle_shuffle()
  state.shuffle = not state.shuffle
  if state.shuffle then
    refill_shuffle_bag(state.queue_index)
  else
    state.shuffle_bag = {}
    state.shuffle_history = {}
  end
end

local function play_item(item, list, index)
  if not item or not lib then return end
  local queue = list or { item }
  local previous_queue = state.queue
  state.queue = queue
  state.queue_index = index or 1
  if previous_queue ~= queue then
    state.shuffle_bag = {}
    state.shuffle_history = {}
    if state.shuffle then refill_shuffle_bag(state.queue_index) end
  end
  state.now = item
  state.status = 'resolving'
  state.error = nil
  state.source = nil
  state.position = 0
  state.duration = item.duration or 0
  state.started = false
  state.resolve_seq = state.resolve_seq + 1
  local seq = state.resolve_seq

  lib.sp_audio_stop()
  request_cover(item.cover)
  fetch_track_meta(item)

  yt_resolve(item, 1, function(url, meta)
    if seq ~= state.resolve_seq then return end
    if not url then
      state.status = 'error'
      state.error = meta
      set_toast('Failed: ' .. tostring(meta))
      notify('failed to play "' .. item.title .. '": ' .. tostring(meta))
      return
    end
    local result = lib.sp_audio_play(url)
    if result ~= 0 then
      state.status = 'error'
      state.error = 'Audio playback failed (code ' .. result .. ')'
      set_toast(state.error)
      return
    end
    state.status = 'playing'
    state.source = meta
  end)
end

local function play_random(list)
  if not list or #list == 0 then return end
  state.shuffle = true
  local index = math.random(1, #list)
  local same_queue = state.queue == list
  play_item(list[index], list, index)
  if same_queue then refill_shuffle_bag(index) end
end

local function toggle_play()
  if not state.now then return end
  local audio = state.audio_state
  if state.status == 'resolving' or audio == 1 then return end
  if audio == 2 then
    lib.sp_audio_pause()
  elseif audio == 3 then
    lib.sp_audio_resume()
  else
    play_item(state.now, state.queue, state.queue_index)
  end
end

local function play_next(manual)
  if #state.queue == 0 then return end
  if state.shuffle and #state.queue > 1 then
    if not state.shuffle_bag or #state.shuffle_bag == 0 then
      refill_shuffle_bag(state.queue_index, true)
    end
    local index = table.remove(state.shuffle_bag)
    if index then
      state.shuffle_history[#state.shuffle_history + 1] = state.queue_index
      play_item(state.queue[index], state.queue, index)
      return
    end
  end
  local index = state.queue_index + 1
  if index > #state.queue then
    if manual or not state.repeat_one then index = 1 else index = state.queue_index end
  end
  play_item(state.queue[index], state.queue, index)
end

local function play_prev()
  if #state.queue == 0 then return end
  if state.position > 5000 then
    lib.sp_audio_seek(0)
    return
  end
  if state.shuffle and #state.shuffle_history > 0 then
    local index = table.remove(state.shuffle_history)
    state.shuffle_bag[#state.shuffle_bag + 1] = state.queue_index
    play_item(state.queue[index], state.queue, index)
    return
  end
  local index = state.queue_index - 1
  if index < 1 then index = #state.queue end
  play_item(state.queue[index], state.queue, index)
end

local function poll_audio()
  if not lib then return end
  local previous = state.audio_state
  local audio = lib.sp_audio_state()
  state.audio_state = audio
  state.position = lib.sp_audio_get_position_ms()
  local duration = lib.sp_audio_get_duration_ms()
  if duration and duration > 0 then state.duration = duration end

  if audio >= 2 and audio <= 3 then state.started = true end
  if audio == 2 then
    state.status = 'playing'
  elseif audio == 3 then
    state.status = 'paused'
  elseif audio == 5 and previous ~= 5 then
    local buf = ffi.new('char[256]')
    local message = 'MediaPlayer failed'
    if lib.sp_audio_error(buf, 256) ~= 0 then message = ffi.string(buf) end
    state.status = 'error'
    state.error = message
    notify('audio failed: ' .. message)
  elseif audio == 0 and previous ~= 0 and state.started and state.status ~= 'resolving' then
    state.started = false
    if state.repeat_one and state.now then
      play_item(state.now, state.queue, state.queue_index)
    elseif state.shuffle then
      play_next(false)
    elseif state.queue_index < #state.queue then
      play_next(false)
    elseif #state.queue > 0 then
      play_item(state.queue[1], state.queue, 1)
    else
      state.status = 'idle'
    end
  end
end

local covers = {}
local cover_order = {}
local cover_pending = {}
local cover_failed = {}
local cover_queue = {}
local cover_queued = {}
local pending_textures = {}
local COVER_MAX = 24
local COVER_PENDING_MAX = 6

local function touch_cover(url)
  for i = 1, #cover_order do
    if cover_order[i] == url then table.remove(cover_order, i); break end
  end
  cover_order[#cover_order + 1] = url
end

local function get_cover(url)
  local tex = url and covers[url] or nil
  if tex then touch_cover(url) end
  return tex
end

local pump_cover_queue

local function start_cover(url)
  cover_pending[url] = true
  http_do('cover', 'GET', url, headers_text({ { 'Accept', 'image/*' } }), nil, {
    raw = true,
    timeout = 30000,
    on_done = function(buf, size)
      cover_pending[url] = nil
      if size <= 0 then
        cover_failed[url] = tick()
      else
        pending_textures[url] = { buf = buf, size = size }
      end
      pump_cover_queue()
    end,
    on_error = function()
      cover_pending[url] = nil
      cover_failed[url] = tick()
      pump_cover_queue()
    end,
  })
end

pump_cover_queue = function()
  while #cover_queue > 0 do
    local count = 0
    for _ in pairs(cover_pending) do count = count + 1 end
    if count >= COVER_PENDING_MAX then return end
    local url = table.remove(cover_queue, 1)
    cover_queued[url] = nil
    if not covers[url] and not cover_pending[url] then start_cover(url) end
  end
end

request_cover = function(url)
  if not url or url == '' or covers[url] or cover_pending[url] or cover_queued[url] or
      pending_textures[url] then return end
  local failed_at = cover_failed[url]
  if failed_at and tick() - failed_at < 60000 then return end
  cover_failed[url] = nil
  cover_queue[#cover_queue + 1] = url
  cover_queued[url] = true
  pump_cover_queue()
end

local function process_textures()
  local processed = 0
  for url, item in pairs(pending_textures) do
    pending_textures[url] = nil
    local tex = imgui.CreateTextureFromFileInMemory(item.buf, item.size)
    if tex then
      if covers[url] then release_texture(covers[url]) end
      covers[url] = tex
      touch_cover(url)
      while #cover_order > COVER_MAX do
        local old = table.remove(cover_order, 1)
        if old and covers[old] then
          release_texture(covers[old])
          covers[old] = nil
        end
      end
    else
      cover_failed[url] = tick()
    end
    processed = processed + 1
    if processed >= 2 then break end
  end
end

local FONT = { regular = nil, medium = nil, solid = nil, brands = nil }
local FONT_ATLAS = 72
local GLYPH = {
  play = 0xF04B,
  pause = 0xF04C,
  prev = 0xF048,
  next = 0xF051,
  volume = 0xF028,
  search = 0xF002,
  home = 0xF015,
  list = 0xF0CA,
  disc = 0xF51F,
  close = 0xF00D,
  back = 0xF053,
  gear = 0xF013,
  music = 0xF001,
  spotify = 0xF1BC,
  discord = 0xF392,
  youtube = 0xF167,
  shuffle = 0xF074,
  loop = 0xF01E,
  info = 0xF05A,
  refresh = 0xF021,
  heart = 0xF004,
  ellipsis = 0xF141,
  bars = 0xF0C9,
  clock = 0xF017,
  check = 0xF00C,
  plus = 0xF067,
  arrow = 0xF061,
}

local SOLID_RANGES, BRAND_RANGES, TEXT_RANGES

local function text_ranges()
  if not TEXT_RANGES then
    TEXT_RANGES = ffi.new('ImWchar[10]', {
      0x0020, 0x00FF,
      0x2013, 0x2014,
      0x2018, 0x201D,
      0x2022, 0x2022,
      0x2026, 0,
    })
  end
  return TEXT_RANGES
end

local function build_ranges(codes)
  local seen = {}
  local unique = {}
  for i = 1, #codes do
    local cp = codes[i]
    if cp and not seen[cp] then
      seen[cp] = true
      unique[#unique + 1] = cp
    end
  end
  local ranges = ffi.new('ImWchar[?]', #unique * 2 + 1)
  for i = 1, #unique do
    ranges[(i - 1) * 2] = unique[i]
    ranges[(i - 1) * 2 + 1] = unique[i]
  end
  ranges[#unique * 2] = 0
  return ranges
end

local function icon_ranges()
  local codes = {}
  for _, cp in pairs(GLYPH) do codes[#codes + 1] = cp end
  SOLID_RANGES = build_ranges(codes)
  BRAND_RANGES = build_ranges({ GLYPH.spotify, GLYPH.discord, GLYPH.youtube })
  return SOLID_RANGES
end

local function file_exists(path)
  local file = io.open(path, 'rb')
  if not file then return false end
  file:close()
  return true
end

imgui.OnInitialize(function()
  local io = imgui.GetIO()
  io.IniFilename = nil
  local fonts = io.Fonts
  fonts:Clear()
  local ranges = text_ranges()
  local solid_ranges = icon_ranges()
  local base = ROOT .. '/asset/fonts/'
  if file_exists(base .. 'Roboto-Regular.ttf') then
    FONT.regular = fonts:AddFontFromFileTTF(base .. 'Roboto-Regular.ttf', FONT_ATLAS, nil, ranges)
  end
  if file_exists(base .. 'Roboto-Medium.ttf') then
    FONT.medium = fonts:AddFontFromFileTTF(base .. 'Roboto-Medium.ttf', FONT_ATLAS, nil, ranges)
  end
  if file_exists(base .. 'fa-solid-900.ttf') then
    FONT.solid = fonts:AddFontFromFileTTF(base .. 'fa-solid-900.ttf', FONT_ATLAS, nil, solid_ranges)
  end
  if file_exists(base .. 'fa-brands-400.ttf') then
    FONT.brands = fonts:AddFontFromFileTTF(base .. 'fa-brands-400.ttf', FONT_ATLAS, nil, BRAND_RANGES)
  end
  if FONT.regular then
    io.FontDefault = FONT.regular
  else
    local fallback = fonts:AddFontDefault()
    if fallback then io.FontDefault = fallback end
  end
end)

local RES = { w = 1280, h = 720 }
local S = 1.0
local DESIGN_H = 680

local function screen_size()
  local io = imgui.GetIO()
  if io and io.DisplaySize.x > 0 and io.DisplaySize.y > 0 then
    return io.DisplaySize.x, io.DisplaySize.y
  end
  if type(getScreenResolution) == 'function' then
    local ok, w, h = pcall(getScreenResolution)
    if ok and tonumber(w) and tonumber(h) then return tonumber(w), tonumber(h) end
  end
  return RES.w, RES.h
end

local function refresh_layout()
  local w, h = screen_size()
  if w and h and w > 0 and h > 0 then RES.w, RES.h = w, h end
  S = clamp((RES.h * 0.90) / DESIGN_H, 0.80, 2.00)
  state.scale = S
end

local function font_regular()
  return FONT.regular or imgui.GetIO().FontDefault
end

local function font_medium()
  return FONT.medium or FONT.regular or imgui.GetIO().FontDefault
end

local function draw_icon(dl, cp, cx, cy, size, color)
  local font = FONT.solid
  if not font then return end
  local ch = utf8_char(cp)
  local tw = font:CalcTextSizeA(size, 4096, 0, ch).x
  dl:AddTextFontPtr(font, size, V(cx - tw / 2, cy - size * 0.52), color, ch)
end

local function draw_brand(dl, cp, cx, cy, size, color)
  local font = FONT.brands or FONT.solid
  if not font then return end
  local ch = utf8_char(cp)
  local tw = font:CalcTextSizeA(size, 4096, 0, ch).x
  dl:AddTextFontPtr(font, size, V(cx - tw / 2, cy - size * 0.52), color, ch)
end

local function draw_brand_icon(dl, cx, cy, size, color)
  draw_brand(dl, GLYPH.spotify, cx, cy, size, color)
end

local function text_w(font, size, text)
  if not font or not text or text == '' then return 0 end
  return font:CalcTextSizeA(size, 4096, 0, text).x
end

local function text_height(font, size, width, text)
  if not font or not text or text == '' or width <= 0 then return 0 end
  return font:CalcTextSizeA(size, width, width, text).y
end

local function utf8_safe_sub(text, limit)
  if limit >= #text then return text end
  local i = limit
  while i > 0 do
    local byte = text:byte(i)
    if byte < 0x80 then return text:sub(1, i) end
    if byte >= 0xC0 then
      local need = 2
      if byte >= 0xF0 then need = 4 elseif byte >= 0xE0 then need = 3 end
      if i + need - 1 <= limit then return text:sub(1, limit) end
      return text:sub(1, i - 1)
    end
    i = i - 1
  end
  return ''
end

local function ellipsize(font, size, text, maxw)
  text = tostring(text or '')
  if maxw <= 0 then return '' end
  if text_w(font, size, text) <= maxw then return text end
  local lo, hi = 1, #text
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if text_w(font, size, text:sub(1, mid) .. '...') <= maxw then
      lo = mid
    else
      hi = mid - 1
    end
  end
  local cut = utf8_safe_sub(text, lo)
  local space = cut:match('^(.*)%s%S*$')
  if space and #space > 0 then cut = space end
  return cut .. '...'
end

local function draw_text(dl, font, size, x, y, maxw, color, value)
  if not font or value == nil then return end
  local text = tostring(value)
  if text == '' then return end
  if maxw and maxw > 0 then
    local shown = ellipsize(font, size, text, maxw)
    -- Pengaman: kalau hasil ellipsis memakai jauh lebih sedikit ruang daripada
    -- yang tersedia, gambar teks penuh dan biarkan clip yang memotong. Ini
    -- mencegah judul jadi "cr..." di device yang metrik fontnya meleset.
    if shown ~= text and maxw > 60 * S and
        text_w(font, size, shown) < maxw * 0.25 and
        text_w(font, size, utf8_safe_sub(text, 8)) <= maxw then
      shown = text
    end
    text = shown
    if text == '' then return end
    dl:PushClipRect(V(x, y - 2 * S), V(x + maxw, y + size + 4 * S), true)
    dl:AddTextFontPtr(font, size, V(x, y), color, text)
    dl:PopClipRect()
  else
    dl:AddTextFontPtr(font, size, V(x, y), color, text)
  end
end

local function draw_text_center(dl, font, size, cx, y, maxw, color, value)
  if not font or value == nil then return end
  local text = tostring(value)
  if text == '' then return end
  if maxw and maxw > 0 then text = ellipsize(font, size, text, maxw) end
  local tw = text_w(font, size, text)
  draw_text(dl, font, size, cx - tw / 2, y, nil, color, text)
end

local function draw_wrapped(dl, font, size, x, y, w, max_lines, color, value)
  if not font or not value or value == '' or w <= 0 then return 0 end
  local height = font:CalcTextSizeA(size, w, w, value).y
  local max_h = max_lines and (max_lines * size * 1.18) or height
  local draw_h = math.min(height, max_h)
  dl:PushClipRect(V(x, y - 2 * S), V(x + w, y + draw_h + 4 * S), true)
  dl:AddTextFontPtr(font, size, V(x, y), color, value, nil, w, nil)
  dl:PopClipRect()
  return draw_h
end

local function hit(id, x, y, w, h)
  imgui.SetCursorScreenPos(V(x, y))
  local pressed = imgui.InvisibleButton(id, V(w, h))
  local hovered = imgui.IsItemHovered()
  local active = imgui.IsItemActive()
  if pressed and (ui.tap_block_frame == imgui.GetFrameCount() or
      (ui.list_drag and ui.list_drag.moved)) then
    pressed = false
  end
  return pressed, hovered, active
end

local function scrollbar_geom(x, y, w, h, max_scroll, st)
  local bar_w = 8 * S
  local tx = x + w - bar_w - 2 * S
  local content_h = h + max_scroll
  local thumb_h = math.min(h, math.max(48 * S, h * h / content_h))
  local travel = math.max(1, h - thumb_h)
  local ty = y + travel * clamp(st / math.max(1, max_scroll), 0, 1)
  return tx, ty, thumb_h, travel, bar_w
end

local function list_scroll(key, x, y, w, h, content_h)
  local max_scroll = math.max(0, content_h - h)
  local st = clamp(tonumber(state.scroll[key]) or 0, 0, max_scroll)
  state.scroll[key] = st

  local io = imgui.GetIO()
  local dt = math.max(tonumber(io.DeltaTime) or 0.016, 0.001)
  local mx, my = io.MousePos.x, io.MousePos.y
  local inside = mx >= x and mx <= x + w and my >= y and my <= y + h
  local drag = ui.list_drag

  -- Drag thumb scrollbar. Area sentuhnya dibuat lebar (30*S) supaya nyaman
  -- dipakai di layar sentuh, walau bar yang terlihat tetap tipis.
  local sb = ui.sb_drag
  if sb and sb.key == key then
    if max_scroll > 0 and imgui.IsMouseDown(0) then
      local _, _, _, travel = scrollbar_geom(x, y, w, h, max_scroll, st)
      st = clamp((my - sb.grab - y) / travel, 0, 1) * max_scroll
      state.scroll[key] = st
      ui.inertia = nil
      return st, max_scroll
    end
    ui.sb_drag = nil
    -- Jangan sampai baris di bawah jari ikut terpicu saat scrollbar dilepas.
    ui.tap_block_frame = imgui.GetFrameCount()
  end

  if max_scroll > 0 and inside and mx >= x + w - 30 * S and
      imgui.IsMouseClicked(0) and not imgui.IsAnyItemActive() then
    local _, ty, thumb_h, travel = scrollbar_geom(x, y, w, h, max_scroll, st)
    local grab
    if my >= ty and my <= ty + thumb_h then
      grab = my - ty
    else
      grab = thumb_h / 2
      st = clamp((my - y - grab) / travel, 0, 1) * max_scroll
      state.scroll[key] = st
    end
    ui.sb_drag = { key = key, grab = grab }
    ui.list_drag = nil
    ui.inertia = nil
    return st, max_scroll
  end

  if drag and drag.key == key then
    if imgui.IsMouseDown(0) then
      local dy = my - drag.last
      if not drag.moved and math.abs(my - drag.start) > 7 * S then drag.moved = true end
      if drag.moved then
        st = clamp(st - dy, 0, max_scroll)
        drag.vel = clamp(-dy / dt, -2800 * S, 2800 * S)
        state.scroll[key] = st
      end
      drag.last = my
    else
      if drag.moved then
        ui.tap_block_frame = imgui.GetFrameCount()
        ui.inertia = { key = key, vel = clamp(drag.vel or 0, -2600 * S, 2600 * S) }
      end
      ui.list_drag = nil
    end
  elseif not drag and inside and imgui.IsMouseClicked(0) and not imgui.IsAnyItemActive() then
    ui.list_drag = { key = key, start = my, last = my, vel = 0, moved = false }
    ui.inertia = nil
  end

  if not ui.list_drag and ui.inertia and ui.inertia.key == key and max_scroll > 0 then
    local v = ui.inertia.vel
    st = clamp(st + v * dt, 0, max_scroll)
    v = v * math.pow(0.86, dt * 60)
    ui.inertia.vel = v
    if math.abs(v) < 20 * S then ui.inertia = nil end
    state.scroll[key] = st
  end

  if max_scroll > 0 and inside and not ui.list_drag and math.abs(io.MouseWheel or 0) > 0.01 then
    ui.inertia = nil
    st = clamp(st - io.MouseWheel * 90 * S, 0, max_scroll)
    state.scroll[key] = st
  end

  return st, max_scroll
end

local function draw_scrollbar(dl, key, x, y, w, h, st, max_scroll)
  if max_scroll <= 0 then return end
  local tx, ty, thumb_h, _, bar_w = scrollbar_geom(x, y, w, h, max_scroll, st)
  local io = imgui.GetIO()
  local mx, my = io.MousePos.x, io.MousePos.y
  local hover = mx >= x + w - 30 * S and mx <= x + w and my >= y and my <= y + h
  local active = ui.sb_drag and ui.sb_drag.key == key
  local track_a = (hover or active) and 34 or 20
  local thumb_a = active and 170 or (hover and 120 or 88)
  dl:AddRectFilled(V(tx, y), V(tx + bar_w, y + h), col(255, 255, 255, track_a), bar_w / 2)
  dl:AddRectFilled(V(tx, ty), V(tx + bar_w, ty + thumb_h),
    col(255, 255, 255, thumb_a), bar_w / 2)
end

local function draw_button(id, x, y, w, h, label, primary, cp)
  local pressed, hovered, active = hit(id, x, y, w, h)
  local fill
  if primary then
    fill = (hovered or active) and C.green_hi or C.green
    imgui.GetWindowDrawList():AddRectFilled(V(x, y), V(x + w, y + h), fill, h / 2)
    local font = font_medium()
    local size = math.min(13.5 * S, h * 0.44)
    local tw = text_w(font, size, label)
    local icon_w = cp and (size + 7 * S) or 0
    local start = x + (w - (tw + icon_w)) / 2
    if cp then draw_icon(imgui.GetWindowDrawList(), cp, start + size * 0.5, y + h / 2, size, C.black) end
    draw_text(imgui.GetWindowDrawList(), font, size, start + icon_w, y + (h - size) / 2 - 1 * S,
      nil, C.black, label)
  else
    fill = (hovered or active) and C.card_hi or C.card
    local dl = imgui.GetWindowDrawList()
    dl:AddRectFilled(V(x, y), V(x + w, y + h), fill, h / 2)
    dl:AddRect(V(x, y), V(x + w, y + h), C.line, h / 2, nil, 1)
    local font = font_medium()
    local size = math.min(13.5 * S, h * 0.44)
    local tw = text_w(font, size, label)
    local icon_w = cp and (size + 7 * S) or 0
    local start = x + (w - (tw + icon_w)) / 2
    if cp then draw_icon(dl, cp, start + size * 0.5, y + h / 2, size, C.text) end
    draw_text(dl, font, size, start + icon_w, y + (h - size) / 2 - 1 * S, nil, C.text, label)
  end
  return pressed
end

local function draw_icon_button(id, cp, x, y, box, glyph_size, tint, bg)
  local pressed, hovered, active = hit(id, x, y, box, box)
  local dl = imgui.GetWindowDrawList()
  if bg and (hovered or active) then
    dl:AddRectFilled(V(x, y), V(x + box, y + box), C.card_hi, box * 0.28)
  end
  local color = tint or ((hovered or active) and C.white or C.dim)
  draw_icon(dl, cp, x + box / 2, y + box / 2, glyph_size, color)
  return pressed
end

local function draw_cover(dl, url, x, y, w, h, radius)
  local tex = url and get_cover(url) or nil
  if not tex and url and url ~= '' then request_cover(url) end
  if tex then
    dl:AddImageRounded(tex, V(x, y), V(x + w, y + h), V(0, 0), V(1, 1), C.white, radius)
  else
    dl:AddRectFilled(V(x, y), V(x + w, y + h), C.card_hi, radius)
    draw_icon(dl, GLYPH.music, x + w / 2, y + h / 2,
      math.min(math.min(w, h) * 0.34, 40 * S), C.faint)
  end
  dl:AddRect(V(x, y), V(x + w, y + h), col(255, 255, 255, 16), radius, nil, 1)
end

local function draw_spinner(dl, cx, cy, radius, color, thickness)
  local t = (tick() % 1100) / 1100
  local a0 = t * math.pi * 2
  dl:PathClear()
  for i = 0, 20 do
    local a = a0 + (i / 20) * math.pi * 1.45
    dl:PathLineTo(V(cx + math.cos(a) * radius, cy + math.sin(a) * radius))
  end
  dl:PathStroke(color, false, thickness)
end

local function status_info()
  local st = state.status
  if st == 'resolving' then return 'Finding audio', C.green end
  if st == 'playing' then return 'Playing', C.green end
  if st == 'paused' then return 'Paused', C.dim end
  if st == 'error' then return 'Failed', C.danger end
  return 'Ready', C.dim
end

local TABS = {
  { id = 'home', label = 'Home', icon = GLYPH.home },
  { id = 'search', label = 'Search', icon = GLYPH.search },
  { id = 'now', label = 'Now Playing', icon = GLYPH.disc },
  { id = 'queue', label = 'Queue', icon = GLYPH.list },
  { id = 'info', label = 'Info', icon = GLYPH.info },
}

local function go_tab(tab)
  state.tab = tab
  state.detail = nil
  cfg.tab = tab
  cfg_dirty = true
  if tab == 'home' or tab == 'search' then load_home_playlists() end
end

local function play_playlist(meta)
  if not meta then return end
  if meta.tracks and #meta.tracks > 0 then
    if state.shuffle then
      play_random(meta.tracks)
    else
      play_item(meta.tracks[1], meta.tracks, 1)
    end
    return
  end
  load_playlist(meta, function(ok, err)
    if ok and meta.tracks and #meta.tracks > 0 then
      if state.shuffle then
        play_random(meta.tracks)
      else
        play_item(meta.tracks[1], meta.tracks, 1)
      end
    else
      set_toast(err or 'Playlist not ready')
    end
  end)
end

local function open_playlist(meta)
  if not meta then return end
  state.detail = meta
  state.scroll.detail = 0
  request_cover(meta.cover)
  load_playlist(meta, function(ok, err)
    if not ok then set_toast(err or 'Failed to load playlist') end
  end)
end

local function do_search()
  local query = tostring(ffi.string(ui.query)):gsub('^%s+', ''):gsub('%s+$', '')
  if query == '' then
    state.search_error = 'Type a song title or artist name.'
    return
  end
  state.search_query = query
  state.search_error = nil
  state.searching = true
  state.search_items = {}
  state.search_seq = state.search_seq + 1
  state.scroll.search = 0
  local seq = state.search_seq

  spotify_search(query, function(items, err)
    if seq ~= state.search_seq then return end
    state.searching = false
    if not items then
      state.search_error = err or 'Search failed'
      return
    end
    state.search_items = items
    for i = 1, #items do request_cover(items[i].cover) end
  end)
end

local function compute_layout()
  refresh_layout()
  local sw = RES.w * 0.92
  local sh = RES.h * 0.90
  local sx = (RES.w - sw) / 2
  local sy = (RES.h - sh) / 2
  local pad = 10 * S
  local top_h = 54 * S
  local dock_h = 74 * S
  local compact_nav = sw < 700 * S
  local nav_w = compact_nav and 54 * S or 192 * S
  local body_top = sy + top_h + pad * 0.4
  local dock_y = sy + sh - dock_h
  local body_h = dock_y - pad * 0.4 - body_top

  local main_base = sw - pad * 2 - nav_w - pad
  local queue_w = 0
  if not compact_nav and sw >= 900 * S and main_base >= 660 * S then
    queue_w = 264 * S
  end
  local main_w = sw - pad * 2 - nav_w - pad - (queue_w > 0 and (queue_w + pad) or 0)
  local queue_x = sx + sw - pad - queue_w

  return {
    W = RES.w, H = RES.h,
    sw = sw, sh = sh, sx = sx, sy = sy, pad = pad,
    top_h = top_h, dock_h = dock_h, dock_y = dock_y,
    nav_x = sx + pad, nav_y = body_top, nav_w = nav_w, nav_h = body_h,
    compact_nav = compact_nav,
    main = { x = sx + pad + nav_w + pad, y = body_top, w = main_w, h = body_h },
    queue = { x = queue_x, y = body_top, w = queue_w, h = body_h },
    top = { x = sx + pad, y = sy, w = sw - pad * 2, h = top_h },
    dock = { x = sx + pad, y = dock_y, w = sw - pad * 2, h = dock_h },
  }
end

local function draw_topbar(L, dl)
  local cy = L.sy + L.top_h * 0.5
  local x = L.nav_x
  local brand_x = x + 4 * S

  if state.detail then
    if draw_icon_button('##back', GLYPH.back, x, cy - 16 * S, 32 * S, 15 * S, C.text) then
      state.detail = nil
      state.scroll.detail = 0
    end
    brand_x = x + 40 * S
  end

  local font_brand = font_medium()
  local brand_size = 20 * S
  local word = 'Spotify'
  local show_word = L.sw > 600 * S
  local brand_w = 30 * S + (show_word and (text_w(font_brand, brand_size, word) + 8 * S) or 0)
  local brand_pressed = hit('##brand', brand_x - 4 * S, cy - 20 * S, brand_w, 40 * S)
  draw_brand_icon(dl, brand_x + 13 * S, cy, 26 * S, C.green)
  if show_word then
    draw_text(dl, font_brand, brand_size, brand_x + 30 * S, cy - 10 * S, nil, C.text, word)
  end
  if brand_pressed then go_tab('home') end

  if L.sw > 640 * S then
    local pill_w = clamp(L.main.w * 0.38, 220 * S, 400 * S)
    local pill_h = 36 * S
    local pill_x = L.main.x + (L.main.w - pill_w) / 2
    local pill_y = cy - pill_h / 2
    local pressed, hovered = hit('##topsearch', pill_x, pill_y, pill_w, pill_h)
    dl:AddRectFilled(V(pill_x, pill_y), V(pill_x + pill_w, pill_y + pill_h),
      hovered and C.card_hi or C.card, pill_h / 2)
    dl:AddRect(V(pill_x, pill_y), V(pill_x + pill_w, pill_y + pill_h), C.line,
      pill_h / 2, nil, 1)
    draw_icon(dl, GLYPH.search, pill_x + 18 * S, cy, 14 * S, C.dim)
    local q = tostring(ffi.string(ui.query))
    local label = q ~= '' and q or 'Search songs, artists, or albums'
    draw_text(dl, font_regular(), 12.5 * S, pill_x + 34 * S, cy - 6.5 * S,
      pill_w - 46 * S, q ~= '' and C.text or C.faint, label)
    if pressed then
      go_tab('search')
      ui.focus_search = true
    end
  end

  local close_size = 30 * S
  local close_x = L.sx + L.sw - L.pad - close_size
  local status_text, status_color = status_info()
  local chip_font = font_regular()
  local chip_size = 11 * S
  local chip_w = text_w(chip_font, chip_size, status_text) + 24 * S
  if L.sw > 700 * S then
    local chip_x = close_x - 10 * S - chip_w
    local chip_y = cy - 13 * S
    dl:AddRectFilled(V(chip_x, chip_y), V(chip_x + chip_w, chip_y + 26 * S), C.card, 13 * S)
    dl:AddCircleFilled(V(chip_x + 11 * S, cy), 3 * S, status_color, 12)
    draw_text(dl, chip_font, chip_size, chip_x + 18 * S, cy - 5.5 * S, nil, C.dim, status_text)
  else
    dl:AddCircleFilled(V(close_x - 14 * S, cy), 3.5 * S, status_color, 12)
  end

  if draw_icon_button('##close', GLYPH.close, close_x, cy - close_size / 2, close_size,
      14 * S, C.dim, true) then
    ui.open[0] = false
  end
end

local function draw_nav(L, dl)
  local x, y, w, h = L.nav_x, L.nav_y, L.nav_w, L.nav_h
  local compact = L.compact_nav
  local font = font_medium()
  local small = font_regular()
  local item_h = 42 * S
  local iy = y + (compact and 6 * S or 22 * S)

  if not compact then
    draw_text(dl, font, 9.5 * S, x + 12 * S, y + 6 * S, nil, C.faint, 'MENU')
  end

  for i = 1, #TABS do
    local tab = TABS[i]
    local active = (state.tab == tab.id) or (tab.id == 'home' and state.detail ~= nil)
    local pressed, hovered = hit('##nav_' .. tab.id, x, iy, w, item_h)
    if active then
      dl:AddRectFilled(V(x, iy), V(x + w, iy + item_h), C.card, 9 * S)
      if not compact then
        dl:AddRectFilled(V(x, iy + 12 * S), V(x + 3 * S, iy + item_h - 12 * S),
          C.green, 1.5 * S)
      end
    elseif hovered then
      dl:AddRectFilled(V(x, iy), V(x + w, iy + item_h), C.panel_hi, 9 * S)
    end
    local icon_x = compact and (x + w / 2) or (x + 20 * S)
    draw_icon(dl, tab.icon, icon_x, iy + item_h / 2, 15 * S, active and C.white or C.dim)
    if not compact then
      draw_text(dl, font, 13.5 * S, x + 41 * S, iy + (item_h - 13.5 * S) / 2 - 1 * S,
        w - 48 * S, active and C.white or C.dim, tab.label)
    end
    if pressed then
      go_tab(tab.id)
      if tab.id == 'search' then ui.focus_search = true end
    end
    iy = iy + item_h + 2 * S
  end

  if compact then return end

  iy = iy + 12 * S
  dl:AddLine(V(x + 10 * S, iy), V(x + w - 10 * S, iy), C.line, 1)
  iy = iy + 12 * S
  draw_text(dl, font, 9.5 * S, x + 12 * S, iy, nil, C.faint, 'PLAYLIST')
  iy = iy + 18 * S

  local row_h = 38 * S
  for i = 1, #state.home do
    local meta = state.home[i]
    local active = state.detail == meta
    local pressed, hovered = hit('##pl_' .. i, x, iy, w, row_h)
    if active then
      dl:AddRectFilled(V(x, iy), V(x + w, iy + row_h), C.card, 7 * S)
    elseif hovered then
      dl:AddRectFilled(V(x, iy), V(x + w, iy + row_h), C.panel_hi, 7 * S)
    end
    local cover_size = row_h - 12 * S
    draw_cover(dl, meta.cover, x + 7 * S, iy + 6 * S, cover_size, cover_size, 4 * S)
    draw_text(dl, font, 12 * S, x + 40 * S, iy + 6 * S, w - 48 * S,
      active and C.green or C.text, meta.name)
    local sub = meta.loading and 'Loading...' or (meta.error or meta.desc or '')
    draw_text(dl, small, 10 * S, x + 40 * S, iy + 21 * S, w - 48 * S,
      meta.error and C.danger or C.faint, sub)
    if pressed then open_playlist(meta) end
    iy = iy + row_h + 2 * S
  end

  draw_text(dl, small, 9.5 * S, x + 12 * S, y + h - 17 * S, w - 20 * S, C.faint,
    'Full audio from YouTube')
end

local function draw_track_row(id, x, y, w, h, item, index, show_cover)
  local pressed, hovered = hit(id, x, y, w, h)
  local dl = imgui.GetWindowDrawList()
  local current = state.now == item
  local active_play = current and (state.audio_state == 2 or state.audio_state == 4)

  if current then
    dl:AddRectFilled(V(x, y), V(x + w, y + h), C.green_soft, 6 * S)
  elseif hovered then
    dl:AddRectFilled(V(x, y), V(x + w, y + h), C.card, 6 * S)
  end

  local mid = y + h / 2
  local px = x + 7 * S
  local title_x
  if show_cover then
    local cover_size = h - 13 * S
    draw_cover(dl, item.cover, px, mid - cover_size / 2, cover_size, cover_size, 4 * S)
    title_x = px + cover_size + 10 * S
  else
    if active_play then
      local phase = (tick() % 700) / 700 * math.pi * 2
      local bw = 2.5 * S
      for b = 1, 3 do
        local bh = (5 * S) + (7 * S) * (0.5 + 0.5 * math.sin(phase + b * 1.7))
        dl:AddRectFilled(V(px + 7 * S + (b - 1) * 5 * S, mid - bh / 2),
          V(px + 7 * S + (b - 1) * 5 * S + bw, mid + bh / 2), C.green, bw / 2)
      end
    else
      draw_text(dl, font_regular(), 11 * S, px + 8 * S, mid - 5.5 * S, nil, C.faint,
        tostring(index))
    end
    title_x = px + 28 * S
  end

  local dur_w = 46 * S
  local dur_x = x + w - 6 * S - dur_w
  local title_w = dur_x - title_x - 10 * S
  if title_w < 20 * S then
    -- Jangan sampai kolom judul kolaps karena lebar baris yang aneh.
    title_w = math.max(20 * S, w - (title_x - x) - 10 * S)
  end
  draw_text(dl, font_medium(), 13.5 * S, title_x, mid - 14 * S, title_w,
    current and C.green or C.text, item.title)
  draw_text(dl, font_regular(), 11 * S, title_x, mid + 3 * S, title_w, C.dim, item.artists)
  draw_text(dl, font_regular(), 10.5 * S, dur_x, mid - 5 * S, dur_w,
    C.faint, fmt_time(item.duration))
  return pressed
end

local function play_from_list(item, list, index)
  if not item then return end
  if state.now == item and state.queue == list and state.queue_index == index then
    toggle_play()
    return
  end
  play_item(item, list, index)
end

local function draw_home(L, dl)
  local m = L.main
  local pad = 16 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end

  local hero_h = clamp(h * 0.29, 92 * S, 150 * S)
  local gap = 14 * S
  local card_gap = 12 * S
  local cols = clamp(math.floor((w + card_gap) / (150 * S + card_gap)), 1, 4)
  local card_w = (w - card_gap * (cols - 1)) / cols
  local card_h = card_w + 44 * S
  local content_h = hero_h + gap + 26 * S + 8 * S + card_h + 12 * S
  local st = list_scroll('home', x, y, w, h, content_h)
  dl:PushClipRect(V(x, y), V(x + w, y + h), true)

  local cy = y - st
  local featured = state.home[1]

  if featured then
    local pressed, hovered = hit('##hero', x, cy, w, hero_h)
    dl:AddRectFilled(V(x, cy), V(x + w, cy + hero_h), C.panel_hi, 14 * S)
    dl:AddRectFilledMultiColor(V(x + 8 * S, cy + 8 * S), V(x + w - 8 * S, cy + hero_h - 8 * S),
      C.green_soft, C.panel_hi, C.panel_hi, C.green_soft)
    dl:AddRect(V(x, cy), V(x + w, cy + hero_h), C.line, 14 * S, nil, 1)

    local art = hero_h - 24 * S
    local ax = x + 12 * S
    local ay = cy + 12 * S
    draw_cover(dl, featured.cover, ax, ay, art, art, 9 * S)

    local tx = ax + art + 16 * S
    local pill_w = 94 * S
    local show_pill = w > 480 * S
    local maxw = x + w - 12 * S - tx - (show_pill and (pill_w + 14 * S) or 0)
    draw_text(dl, font_medium(), 9.5 * S, tx, cy + 15 * S, maxw, C.green, 'FEATURED PLAYLIST')
    draw_text(dl, font_medium(), 22 * S, tx, cy + 29 * S, maxw, C.text, featured.name)
    draw_text(dl, font_regular(), 12 * S, tx, cy + 55 * S, maxw, C.dim, featured.desc or '')
    local info
    if featured.tracks then
      local mins = math.floor((featured.total_ms or 0) / 60000)
      info = string.format('%d songs  •  %d min', #featured.tracks, mins)
    elseif featured.loading then
      info = 'Loading playlist...'
    else
      info = 'Tap to play'
    end
    draw_text(dl, font_regular(), 10.5 * S, tx, cy + 73 * S, maxw,
      featured.error and C.danger or C.faint, featured.error or info)

    if show_pill then
      local bx = x + w - 12 * S - pill_w
      local by = cy + hero_h - 12 * S - 30 * S
      dl:AddRectFilled(V(bx, by), V(bx + pill_w, by + 30 * S), C.green, 15 * S)
      draw_icon(dl, GLYPH.play, bx + 16 * S, by + 15 * S, 11 * S, C.black)
      draw_text(dl, font_medium(), 11.5 * S, bx + 29 * S, by + 9.5 * S, nil, C.black, 'Play')
    end

    if hovered then
      -- sorotan tipis saat disentuh
      dl:AddRect(V(x, cy), V(x + w, cy + hero_h), col(255, 255, 255, 24), 14 * S, nil, 1)
    end
    if pressed then play_playlist(featured) end
  end

  cy = cy + hero_h + gap
  draw_text(dl, font_medium(), 17 * S, x, cy, w - 120 * S, C.text, 'Featured playlists')
  draw_text(dl, font_regular(), 10.5 * S, x + w - 120 * S, cy + 5 * S, 120 * S,
    C.faint, 'Public • Spotify')

  cy = cy + 26 * S + 8 * S
  for i = 1, #state.home do
    local meta = state.home[i]
    local col_i = (i - 1) % cols
    local row_i = math.floor((i - 1) / cols)
    local cx = x + col_i * (card_w + card_gap)
    local cyy = cy + row_i * (card_h + card_gap)
    if cyy + card_h > y and cyy < y + h then
      local pressed, hovered = hit('##card_' .. i, cx, cyy, card_w, card_h)
      dl:AddRectFilled(V(cx, cyy), V(cx + card_w, cyy + card_h),
        hovered and C.card or C.panel_hi, 11 * S)
      local inner = card_w - 18 * S
      draw_cover(dl, meta.cover, cx + 9 * S, cyy + 9 * S, inner, inner, 7 * S)
      draw_text(dl, font_medium(), 13.5 * S, cx + 9 * S, cyy + inner + 17 * S,
        inner, C.text, meta.name)
      local sub = meta.error or (meta.loading and 'Loading...' or meta.desc or '')
      draw_text(dl, font_regular(), 10.5 * S, cx + 9 * S, cyy + inner + 35 * S,
        inner - 14 * S, meta.error and C.danger or C.faint, sub)
      draw_icon(dl, GLYPH.arrow, cx + card_w - 17 * S, cyy + card_h - 15 * S, 10 * S,
        hovered and C.text or C.faint)
      if pressed then open_playlist(meta) end
    end
  end

  local note_y = cy + math.ceil(#state.home / cols) * (card_h + card_gap) + 2 * S
  if note_y + 14 * S <= y + h + st then
    draw_text(dl, font_regular(), 9.5 * S, x, note_y, w, C.faint,
      'Metadata from Spotify  •  Full audio from YouTube')
  end

  dl:PopClipRect()
  draw_scrollbar(dl, 'home', x, y, w, h, st, content_h - h)
end

local function draw_detail(L, dl)
  local meta = state.detail
  if not meta then return end
  local m = L.main
  local pad = 16 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end

  local head_h = clamp(h * 0.33, 122 * S, 172 * S)
  local art = head_h - 24 * S

  dl:AddRectFilled(V(x, y), V(x + w, y + head_h), C.panel_hi, 13 * S)
  dl:AddRect(V(x, y), V(x + w, y + head_h), C.line, 13 * S, nil, 1)
  draw_cover(dl, meta.cover, x + 12 * S, y + 12 * S, art, art, 9 * S)

  local tx = x + 12 * S + art + 15 * S
  local maxw = x + w - 12 * S - tx
  draw_text(dl, font_medium(), 9.5 * S, tx, y + 13 * S, maxw, C.green, 'PLAYLIST')
  draw_text(dl, font_medium(), 22 * S, tx, y + 27 * S, maxw, C.text, meta.name)
  draw_text(dl, font_regular(), 11.5 * S, tx, y + 54 * S, maxw, C.dim, meta.desc or '')
  local count = meta.tracks and #meta.tracks or 0
  local mins = math.floor((meta.total_ms or 0) / 60000)
  local info = meta.loading and 'Loading playlist...' or
    string.format('%d songs  •  %d min', count, mins)
  draw_text(dl, font_regular(), 10.5 * S, tx, y + 70 * S, maxw,
    meta.error and C.danger or C.faint, meta.error or info)

  local btn_y = y + head_h - 12 * S - 32 * S
  if draw_button('##play_pl', tx, btn_y, 102 * S, 32 * S, 'Play', true, GLYPH.play) then
    play_playlist(meta)
  end
  if draw_button('##shuffle_pl', tx + 110 * S, btn_y, 96 * S, 32 * S, 'Shuffle', false,
      GLYPH.shuffle) then
    if meta.tracks and #meta.tracks > 0 then
      play_random(meta.tracks)
    else
      set_toast('Playlist not ready')
    end
  end

  local list_y = y + head_h + 32 * S
  local list_h = y + h - list_y
  if list_h < 30 * S then return end

  dl:PushClipRect(V(x, list_y), V(x + w, list_y + list_h), true)
  draw_text(dl, font_regular(), 9 * S, x + 8 * S, list_y - 16 * S, 30 * S, C.faint, '#')
  draw_text(dl, font_regular(), 9 * S, x + 36 * S, list_y - 16 * S, w - 90 * S, C.faint, 'TITLE')
  draw_text(dl, font_regular(), 9 * S, x + w - 50 * S, list_y - 16 * S, 46 * S, C.faint, 'DURATION')

  if meta.loading and not meta.tracks then
    draw_spinner(dl, x + w / 2, list_y + list_h / 2 - 8 * S, 12 * S, C.green, 2.5 * S)
    draw_text_center(dl, font_regular(), 11 * S, x + w / 2, list_y + list_h / 2 + 12 * S,
      nil, C.dim, 'Loading playlist...')
  elseif meta.error and not meta.tracks then
    draw_text_center(dl, font_regular(), 11.5 * S, x + w / 2, list_y + list_h / 2 - 18 * S,
      w - 40 * S, C.danger, meta.error)
    if draw_button('##retry_pl', x + w / 2 - 55 * S, list_y + list_h / 2 + 6 * S,
        110 * S, 32 * S, 'Try again', false, GLYPH.refresh) then
      meta.error = nil
      load_playlist(meta, function() end)
    end
  elseif meta.tracks and #meta.tracks > 0 then
    local row_h = 46 * S
    local content_h = #meta.tracks * row_h + 6 * S
    local st = list_scroll('detail', x, list_y, w, list_h, content_h)
    local first = math.max(1, math.floor(st / row_h) + 1)
    local last = math.min(#meta.tracks, math.ceil((st + list_h) / row_h))
    for i = first, last do
      local item = meta.tracks[i]
      local ry = list_y + (i - 1) * row_h - st
      if draw_track_row('##tr_pl_' .. i, x, ry, w, row_h, item, i, false) then
        play_from_list(item, meta.tracks, i)
      end
    end
    draw_scrollbar(dl, 'detail', x, list_y, w, list_h, st, content_h - list_h)
  else
    draw_text_center(dl, font_regular(), 11.5 * S, x + w / 2, list_y + list_h / 2,
      w - 40 * S, C.dim, 'This playlist has no playable songs.')
  end
  dl:PopClipRect()
end

local function draw_search_page(L, dl)
  local m = L.main
  local pad = 16 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end

  local bar_h = 44 * S
  local btn_w = 76 * S
  local input_w = w - btn_w - 20 * S
  dl:AddRectFilled(V(x, y), V(x + w, y + bar_h), C.card, 11 * S)
  dl:AddRect(V(x, y), V(x + w, y + bar_h), C.line, 11 * S, nil, 1)
  draw_icon(dl, GLYPH.search, x + 18 * S, y + bar_h / 2, 15 * S, C.dim)

  if ui.focus_search then
    imgui.SetKeyboardFocusHere(0)
    ui.focus_search = false
  end

  local frame_h = 15 * S + 12 * S
  imgui.SetCursorScreenPos(V(x + 34 * S, y + (bar_h - frame_h) / 2))
  imgui.PushItemWidth(input_w - 40 * S)
  imgui.PushStyleColorU32(imgui.Col.FrameBg, 0)
  imgui.PushStyleColorU32(imgui.Col.FrameBgHovered, 0)
  imgui.PushStyleColorU32(imgui.Col.FrameBgActive, 0)
  imgui.PushStyleColorU32(imgui.Col.Text, C.text)
  imgui.PushStyleColorU32(imgui.Col.TextDisabled, C.faint)
  imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding, V(0, 6 * S))
  local entered = imgui.InputTextWithHint('##sp_search', 'Search songs, artists, or albums',
    ui.query, 128, imgui.InputTextFlags.EnterReturnsTrue)
  local edited = imgui.IsItemEdited()
  imgui.PopStyleVar()
  imgui.PopStyleColor(5)
  imgui.PopItemWidth()
  if edited and state.search_error then state.search_error = nil end
  if entered then do_search() end

  if draw_button('##sp_go', x + w - btn_w - 6 * S, y + 6 * S, btn_w, bar_h - 12 * S,
      'Search', true) then
    do_search()
  end

  local list_y = y + bar_h + 16 * S
  local list_h = y + h - list_y
  if list_h <= 0 then return end
  local query = tostring(ffi.string(ui.query)):gsub('^%s+', ''):gsub('%s+$', '')
  local shown = state.search_query ~= '' and state.search_query or query

  if state.searching then
    draw_spinner(dl, x + w / 2, list_y + list_h / 2 - 10 * S, 12 * S, C.green, 2.5 * S)
    draw_text_center(dl, font_regular(), 11 * S, x + w / 2, list_y + list_h / 2 + 12 * S,
      nil, C.dim, 'Searching Spotify...')
    return
  end

  if state.search_error then
    draw_text_center(dl, font_regular(), 11.5 * S, x + w / 2, list_y + list_h / 2 - 20 * S,
      w - 30 * S, C.danger, state.search_error)
    if state.search_query ~= '' and draw_button('##sp_retry', x + w / 2 - 55 * S,
        list_y + list_h / 2 + 4 * S, 110 * S, 32 * S, 'Try again', false,
        GLYPH.refresh) then
      do_search()
    end
    return
  end

  if #state.search_items == 0 then
    if shown == '' then
      draw_icon(dl, GLYPH.search, x + w / 2, list_y + list_h / 2 - 24 * S, 30 * S, C.faint)
      draw_text_center(dl, font_medium(), 15 * S, x + w / 2, list_y + list_h / 2 + 14 * S,
        nil, C.text, 'Search music')
      draw_text_center(dl, font_regular(), 10.5 * S, x + w / 2, list_y + list_h / 2 + 34 * S,
        w - 40 * S, C.dim, 'Type a song title or artist name, then press Search.')
    else
      draw_text_center(dl, font_regular(), 11.5 * S, x + w / 2, list_y + list_h / 2,
        w - 30 * S, C.dim, 'No results for "' .. shown .. '".')
    end
    return
  end

  draw_text(dl, font_medium(), 15 * S, x, list_y - 2 * S, w - 120 * S, C.text,
    'Results for "' .. shown .. '"')
  draw_text(dl, font_regular(), 10 * S, x + w - 110 * S, list_y + 2 * S, 110 * S, C.faint,
    string.format('%d songs', #state.search_items))

  local row_h = 52 * S
  local content_h = #state.search_items * row_h + 6 * S
  local scroll_y = list_y + 22 * S
  local scroll_h = list_h - 22 * S
  if scroll_h <= 0 then return end
  local st = list_scroll('search', x, scroll_y, w, scroll_h, content_h)
  dl:PushClipRect(V(x, scroll_y), V(x + w, scroll_y + scroll_h), true)
  local first = math.max(1, math.floor(st / row_h) + 1)
  local last = math.min(#state.search_items, math.ceil((st + scroll_h) / row_h))
  for i = first, last do
    local item = state.search_items[i]
    local ry = scroll_y + (i - 1) * row_h - st
    if draw_track_row('##tr_search_' .. i, x, ry, w, row_h, item, i, true) then
      play_from_list(item, state.search_items, i)
    end
  end
  dl:PopClipRect()
  draw_scrollbar(dl, 'search', x, scroll_y, w, scroll_h, st, content_h - scroll_h)
end

local function draw_progress(id, x, y, w, duration, position)
  local bar_h = 4 * S
  local dur = duration > 0 and duration or 0
  local frac = dur > 0 and clamp(position / dur, 0, 1) or 0
  if ui.seeking and ui.seek_id == id then frac = ui.seek_frac end

  local dl = imgui.GetWindowDrawList()
  dl:AddRectFilled(V(x, y), V(x + w, y + bar_h), C.card_hi, bar_h / 2)
  if frac > 0 then
    dl:AddRectFilled(V(x, y), V(x + w * frac, y + bar_h), C.green, bar_h / 2)
  end
  local knob = (ui.seeking and ui.seek_id == id) and 6 * S or 4.5 * S
  dl:AddCircleFilled(V(x + w * frac, y + bar_h / 2), knob, C.white, 14)

  local pressed, hovered, active = hit(id, x - 8 * S, y - 10 * S, w + 16 * S, 22 * S)
  if active and dur > 0 then
    local io = imgui.GetIO()
    ui.seek_id = id
    ui.seeking = true
    ui.seek_frac = clamp((io.MousePos.x - x) / w, 0, 1)
    frac = ui.seek_frac
  end
  if ui.seeking and ui.seek_id == id and imgui.IsMouseReleased(0) then
    if dur > 0 then lib.sp_audio_seek(math.floor(ui.seek_frac * dur)) end
    ui.seeking = false
    ui.seek_id = nil
  end
  return frac, pressed, hovered
end

local function volume_changed(v)
  v = clamp(v, 0, 1)
  ui.volume[0] = math.floor(v * 100 + 0.5)
  cfg.volume = v
  cfg_dirty = true
  if lib then lib.sp_audio_set_volume(v, v) end
end

local function draw_volume_slider(id, x, y, w)
  local frac = ui.volume[0] / 100
  local dl = imgui.GetWindowDrawList()
  draw_icon(dl, GLYPH.volume, x - 14 * S, y + 1 * S, 12 * S, C.dim)
  dl:AddRectFilled(V(x, y), V(x + w, y + 3 * S), C.card_hi, 1.5 * S)
  dl:AddRectFilled(V(x, y), V(x + w * frac, y + 3 * S), C.green, 1.5 * S)
  dl:AddCircleFilled(V(x + w * frac, y + 1.5 * S), 4 * S, C.white, 12)
  local pressed, _, active = hit(id, x - 8 * S, y - 8 * S, w + 16 * S, 18 * S)
  if active then
    local io = imgui.GetIO()
    volume_changed(clamp((io.MousePos.x - x) / w, 0, 1))
  end
  return pressed
end

local function now_position()
  local dur = state.duration > 0 and state.duration or (state.now and state.now.duration) or 0
  local pos = ui.seeking and (ui.seek_frac * dur) or state.position
  return dur, clamp(pos, 0, dur)
end

local function draw_now_page(L, dl)
  local m = L.main
  local pad = 18 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end
  local item = state.now

  if not item then
    draw_icon(dl, GLYPH.disc, x + w / 2, y + h / 2 - 30 * S, 40 * S, C.faint)
    draw_text_center(dl, font_medium(), 16 * S, x + w / 2, y + h / 2 + 16 * S,
      nil, C.text, 'Nothing playing')
    draw_text_center(dl, font_regular(), 11 * S, x + w / 2, y + h / 2 + 38 * S,
      w - 40 * S, C.dim, 'Pick a playlist on Home or search for a song to start.')
    return
  end

  local tint = item.tint or C.green
  local glow_r = math.min(w, h) * 0.42
  dl:AddCircleFilled(V(x + w * 0.18, y + h * 0.22), glow_r,
    col(col_r(tint), col_g(tint), col_b(tint), 10), 48)
  dl:AddCircleFilled(V(x + w * 0.18, y + h * 0.22), glow_r * 0.72,
    col(col_r(tint), col_g(tint), col_b(tint), 12), 48)

  local stacked = w < 460 * S
  local art, right_x, right_w, top_y
  if stacked then
    art = math.min(w * 0.56, h * 0.38)
    right_x = x
    right_w = w
    top_y = y + art + 16 * S
    draw_cover(dl, item.cover, x + (w - art) / 2, y, art, art, 12 * S)
  else
    art = clamp(math.min(w * 0.42, h * 0.82), 90 * S, 380 * S)
    art = math.min(art, w - 250 * S)
    right_x = x + art + 24 * S
    right_w = x + w - right_x
    local art_y = y + (h - art) / 2
    top_y = y + math.max(0, (h - 330 * S) / 2)
    draw_cover(dl, item.cover, x, art_y, art, art, 14 * S)
  end

  local label_size = 9.5 * S
  draw_text(dl, font_medium(), label_size, right_x, top_y, right_w, C.green, 'NOW PLAYING')
  local title_size = stacked and 21 * S or 26 * S
  local title_h = draw_wrapped(dl, font_medium(), title_size, right_x, top_y + 14 * S,
    right_w, 2, C.text, item.title)
  local ty = top_y + 14 * S + title_h + 7 * S
  draw_text(dl, font_medium(), 14 * S, right_x, ty, right_w, C.dim, item.artists)
  ty = ty + 21 * S
  if item.album and item.album ~= '' then
    draw_text(dl, font_regular(), 10.5 * S, right_x, ty, right_w, C.faint, item.album)
    ty = ty + 18 * S
  end

  ty = ty + 8 * S
  local dur, pos = now_position()
  draw_progress('##seek_now', right_x, ty + 8 * S, right_w, dur, pos)
  draw_text(dl, font_regular(), 9.5 * S, right_x, ty + 17 * S, 70 * S, C.faint, fmt_time(pos))
  draw_text(dl, font_regular(), 9.5 * S, right_x + right_w - 70 * S, ty + 17 * S,
    70 * S, C.faint, fmt_time(dur))
  ty = ty + 38 * S

  local ctrl_cy = ty + 22 * S
  local center = right_x + right_w / 2
  local play_size = 48 * S
  local side = 25 * S
  local step = 36 * S
  local modes = right_w > 280 * S
  if modes then
    local shuffle_x = center - play_size / 2 - step - 10 * S - side
    local repeat_x = center + play_size / 2 + step + 10 * S
    if draw_icon_button('##shuffle', GLYPH.shuffle, shuffle_x, ctrl_cy - side / 2, side,
        13 * S, state.shuffle and C.green or C.dim, false) then
      toggle_shuffle()
    end
    if draw_icon_button('##repeat', GLYPH.loop, repeat_x, ctrl_cy - side / 2, side,
        13 * S, state.repeat_one and C.green or C.dim, false) then
      state.repeat_one = not state.repeat_one
    end
  end

  if draw_icon_button('##prev', GLYPH.prev, center - play_size / 2 - step, ctrl_cy - 16 * S,
      32 * S, 17 * S, C.text, false) then
    play_prev()
  end

  local px = center - play_size / 2
  local py = ctrl_cy - play_size / 2
  local pressed, hovered = hit('##play_now', px, py, play_size, play_size)
  local playing = state.audio_state == 2 or state.audio_state == 4
  dl:AddCircleFilled(V(px + play_size / 2, py + play_size / 2), play_size / 2,
    (hovered or pressed) and C.green_hi or C.green, 32)
  if state.status == 'resolving' then
    draw_spinner(dl, px + play_size / 2, py + play_size / 2, play_size * 0.22, C.black, 2.5 * S)
  else
    draw_icon(dl, playing and GLYPH.pause or GLYPH.play, px + play_size / 2,
      py + play_size / 2, play_size * 0.4, C.black)
  end
  if pressed then toggle_play() end

  if draw_icon_button('##next', GLYPH.next, center + play_size / 2 + step,
      ctrl_cy - 16 * S, 32 * S, 17 * S, C.text, false) then
    play_next(true)
  end
  ty = ty + 52 * S

  local vol_w = math.min(150 * S, right_w * 0.52)
  if not stacked and right_w > 300 * S then
    draw_volume_slider('##vol_now', right_x + 16 * S, ty + 6 * S, vol_w)
    draw_text(dl, font_regular(), 9.5 * S, right_x + 16 * S + vol_w + 10 * S, ty + 2 * S,
      nil, C.faint, string.format('%d%%', ui.volume[0]))
    ty = ty + 22 * S
  end

  if state.status == 'resolving' then
    draw_spinner(dl, right_x + 8 * S, ty + 6 * S, 5 * S, C.green, 2 * S)
    draw_text(dl, font_regular(), 10 * S, right_x + 18 * S, ty + 0 * S, right_w - 20 * S,
      C.dim, 'Finding full audio...')
  elseif state.status == 'error' then
    draw_text(dl, font_regular(), 10 * S, right_x, ty, right_w - 100 * S,
      C.danger, state.error or 'Playback failed')
    if draw_button('##retry_now', right_x + right_w - 94 * S, ty - 7 * S, 94 * S, 28 * S,
        'Try again', false, GLYPH.refresh) then
      play_item(item, state.queue, state.queue_index)
    end
  else
    local src = 'Full audio from YouTube'
    if state.source and state.source.itag then
      src = src .. '  •  itag ' .. tostring(state.source.itag)
    end
    draw_icon(dl, GLYPH.check, right_x + 5 * S, ty + 4 * S, 9 * S, C.green)
    draw_text(dl, font_regular(), 9.5 * S, right_x + 14 * S, ty, right_w - 16 * S,
      C.faint, src)
  end
end

local function draw_queue_page(L, dl)
  local m = L.main
  local pad = 16 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end

  draw_text(dl, font_medium(), 19 * S, x, y, w - 170 * S, C.text, 'Queue')
  draw_text(dl, font_regular(), 10.5 * S, x, y + 24 * S, w - 170 * S, C.faint,
    string.format('%d songs  •  %s', #state.queue,
      state.shuffle and 'shuffle on' or 'normal order'))

  if draw_icon_button('##q_shuffle', GLYPH.shuffle, x + w - 68 * S, y, 30 * S, 13 * S,
      state.shuffle and C.green or C.dim, true) then
    toggle_shuffle()
  end
  if draw_icon_button('##q_repeat', GLYPH.loop, x + w - 34 * S, y, 30 * S, 13 * S,
      state.repeat_one and C.green or C.dim, true) then
    state.repeat_one = not state.repeat_one
  end

  local list_y = y + 44 * S
  local list_h = y + h - list_y
  if list_h <= 0 then return end

  if #state.queue == 0 then
    draw_icon(dl, GLYPH.list, x + w / 2, list_y + list_h / 2 - 20 * S, 28 * S, C.faint)
    draw_text_center(dl, font_regular(), 11.5 * S, x + w / 2, list_y + list_h / 2 + 14 * S,
      w - 30 * S, C.dim, 'Queue is empty. Play a song from Home or Search.')
    return
  end

  local row_h = 46 * S
  local content_h = #state.queue * row_h + 6 * S
  local st = list_scroll('queue', x, list_y, w, list_h, content_h)
  dl:PushClipRect(V(x, list_y), V(x + w, list_y + list_h), true)
  local first = math.max(1, math.floor(st / row_h) + 1)
  local last = math.min(#state.queue, math.ceil((st + list_h) / row_h))
  for i = first, last do
    local item = state.queue[i]
    local ry = list_y + (i - 1) * row_h - st
    if draw_track_row('##tr_queue_' .. i, x, ry, w, row_h, item, i, false) then
      play_from_list(item, state.queue, i)
    end
  end
  dl:PopClipRect()
  draw_scrollbar(dl, 'queue', x, list_y, w, list_h, st, content_h - list_h)
end

local function draw_mini_row(id, x, y, w, h, item)
  local pressed, hovered = hit(id, x, y, w, h)
  local dl = imgui.GetWindowDrawList()
  if hovered then
    dl:AddRectFilled(V(x, y), V(x + w, y + h), C.card, 6 * S)
  end
  draw_text(dl, font_medium(), 11.5 * S, x + 6 * S, y + 7 * S, w - 16 * S, C.text, item.title)
  draw_text(dl, font_regular(), 9.5 * S, x + 6 * S, y + 22 * S, w - 16 * S, C.dim, item.artists)
  draw_text(dl, font_regular(), 9 * S, x + w - 36 * S, y + h / 2 - 4.5 * S, 30 * S,
    C.faint, fmt_time(item.duration))
  return pressed
end

local function draw_queue_drawer(L, dl)
  local q = L.queue
  if q.w <= 0 then return end
  local pad = 12 * S
  local x, y, w, h = q.x, q.y, q.w, q.h

  dl:AddRectFilled(V(x, y), V(x + w, y + h), C.panel_hi, 12 * S)
  dl:AddRect(V(x, y), V(x + w, y + h), C.line, 12 * S, nil, 1)

  draw_text(dl, font_medium(), 15 * S, x + pad, y + pad, w - 50 * S, C.text, 'Queue')
  draw_text(dl, font_regular(), 9.5 * S, x + pad, y + pad + 19 * S, w - 50 * S, C.faint,
    string.format('%d songs', #state.queue))
  if draw_icon_button('##qd_open', GLYPH.arrow, x + w - pad - 26 * S, y + pad - 4 * S,
      26 * S, 11 * S, C.dim, true) then
    go_tab('queue')
  end

  local iy = y + pad + 34 * S
  if state.now then
    local card_h = 58 * S
    dl:AddRectFilled(V(x + pad, iy), V(x + w - pad, iy + card_h), C.card, 8 * S)
    draw_cover(dl, state.now.cover, x + pad + 6 * S, iy + 6 * S, card_h - 12 * S,
      card_h - 12 * S, 5 * S)
    local tx = x + pad + 6 * S + card_h - 12 * S + 9 * S
    draw_text(dl, font_medium(), 11.5 * S, tx, iy + 9 * S, x + w - pad - tx - 6 * S,
      C.text, state.now.title)
    draw_text(dl, font_regular(), 9.5 * S, tx, iy + 25 * S, x + w - pad - tx - 6 * S,
      C.dim, state.now.artists)
    local dur, pos = now_position()
    draw_progress('##seek_drawer', x + pad + 8 * S, iy + card_h - 9 * S,
      w - pad * 2 - 16 * S, dur, pos)
    iy = iy + card_h + 12 * S
  else
    draw_text(dl, font_regular(), 10 * S, x + pad, iy, w - pad * 2, C.faint,
      'Nothing playing.')
    iy = iy + 20 * S
  end

  draw_text(dl, font_medium(), 9.5 * S, x + pad, iy, w - pad * 2, C.faint, 'UP NEXT')
  iy = iy + 16 * S

  local list_h = y + h - pad - iy
  if list_h <= 0 then return end
  local next_list = {}
  for i = state.queue_index + 1, #state.queue do
    next_list[#next_list + 1] = { item = state.queue[i], index = i }
  end

  if #next_list == 0 then
    draw_text(dl, font_regular(), 10 * S, x + pad, iy + 4 * S, w - pad * 2, C.faint,
      #state.queue == 0 and 'Add songs from other pages.' or 'No more songs.')
    return
  end

  local row_h = 42 * S
  local content_h = #next_list * row_h + 4 * S
  local st = list_scroll('drawer', x + pad, iy, w - pad * 2, list_h, content_h)
  dl:PushClipRect(V(x + pad, iy), V(x + w - pad, iy + list_h), true)
  local first = math.max(1, math.floor(st / row_h) + 1)
  local last = math.min(#next_list, math.ceil((st + list_h) / row_h))
  for i = first, last do
    local entry = next_list[i]
    local ry = iy + (i - 1) * row_h - st
    if draw_mini_row('##qd_row_' .. i, x + pad, ry, w - pad * 2, row_h, entry.item) then
      play_from_list(entry.item, state.queue, entry.index)
    end
  end
  dl:PopClipRect()
  draw_scrollbar(dl, 'drawer', x + pad, iy, w - pad * 2, list_h, st, content_h - list_h)
end

local function draw_dock(L, dl)
  local x, y, w, h = L.dock.x, L.dock.y, L.dock.w, L.dock.h
  dl:AddRectFilled(V(x, y), V(x + w, y + h), col(24, 24, 24, 255), 13 * S)
  dl:AddRect(V(x, y), V(x + w, y + h), C.line, 13 * S, nil, 1)

  local now = state.now
  local cy = y + h * 0.46
  local cover_size = 44 * S
  draw_cover(dl, now and now.cover, x + 12 * S, cy - cover_size / 2, cover_size, cover_size,
    6 * S)

  local tx = x + 12 * S + cover_size + 10 * S
  local left_w = clamp(w * 0.26, 110 * S, 270 * S)
  if now then
    draw_text(dl, font_medium(), 12.5 * S, tx, cy - 15 * S, left_w, C.text, now.title)
    draw_text(dl, font_regular(), 10 * S, tx, cy + 2 * S, left_w, C.dim, now.artists)
    local label, color = status_info()
    draw_text(dl, font_regular(), 9 * S, tx, cy + 16 * S, left_w, color, label)
  else
    draw_text(dl, font_medium(), 12 * S, tx, cy - 14 * S, left_w, C.text, 'Nothing playing')
    draw_text(dl, font_regular(), 9.5 * S, tx, cy + 3 * S, left_w, C.faint,
      'Pick from Home or Search')
  end

  local center_w = math.min(w * 0.42, 470 * S)
  local center_x = x + (w - center_w) / 2
  local ctrl_y = y + h * 0.34
  local play_size = 34 * S
  local side = 20 * S
  local step = 25 * S
  local play_x = center_x + center_w / 2 - play_size / 2
  local play_cy = ctrl_y + play_size / 2

  if center_w > 300 * S then
    local shuffle_x = play_x - 10 * S - step - side
    local repeat_x = play_x + play_size + 10 * S + step
    if draw_icon_button('##d_shuffle', GLYPH.shuffle, shuffle_x, ctrl_y + 7 * S, side,
        11 * S, state.shuffle and C.green or C.dim, false) then
      toggle_shuffle()
    end
    if draw_icon_button('##d_repeat', GLYPH.loop, repeat_x, ctrl_y + 7 * S, side,
        11 * S, state.repeat_one and C.green or C.dim, false) then
      state.repeat_one = not state.repeat_one
    end
  end

  if draw_icon_button('##d_prev', GLYPH.prev, play_x - 8 * S - step, ctrl_y + 5 * S,
      24 * S, 14 * S, C.text, false) then
    play_prev()
  end
  if draw_icon_button('##d_next', GLYPH.next, play_x + play_size + 8 * S, ctrl_y + 5 * S,
      24 * S, 14 * S, C.text, false) then
    play_next(true)
  end

  local pressed, hovered = hit('##d_play', play_x, ctrl_y, play_size, play_size)
  dl:AddCircleFilled(V(play_x + play_size / 2, play_cy), play_size / 2,
    now and ((hovered or pressed) and C.green_hi or C.green) or C.card_hi, 28)
  if state.status == 'resolving' then
    draw_spinner(dl, play_x + play_size / 2, play_cy, play_size * 0.22, C.black, 2.5 * S)
  else
    local playing = state.audio_state == 2 or state.audio_state == 4
    draw_icon(dl, playing and GLYPH.pause or GLYPH.play, play_x + play_size / 2,
      play_cy, play_size * 0.38, now and C.black or C.faint)
  end
  if pressed then toggle_play() end

  local bar_y = y + h * 0.76
  local dur, pos = now_position()
  draw_progress('##seek_dock', center_x, bar_y, center_w, dur, pos)
  draw_text(dl, font_regular(), 9 * S, center_x, bar_y + 6 * S, 60 * S, C.faint, fmt_time(pos))
  local right_time = fmt_time(dur)
  local right_w = text_w(font_regular(), 9 * S, right_time)
  draw_text(dl, font_regular(), 9 * S, center_x + center_w - right_w, bar_y + 6 * S,
    nil, C.faint, right_time)

  if w > 520 * S then
    local vol_w = clamp(w * 0.11, 58 * S, 120 * S)
    local vx = x + w - 12 * S - vol_w
    draw_volume_slider('##vol_dock', vx, cy - 1 * S, vol_w)
  end
end

local function draw_toast(L, dl)
  if not state.toast_text or tick() >= state.toast_until then return end
  local font = font_medium()
  local size = 10.5 * S
  local maxw = L.sw * 0.6
  local text = ellipsize(font, size, state.toast_text, maxw)
  local bw = text_w(font, size, text) + 30 * S
  local bh = 30 * S
  local bx = L.sx + (L.sw - bw) / 2
  local by = L.sy + L.top_h + 12 * S
  dl:AddRectFilled(V(bx, by), V(bx + bw, by + bh), col(28, 28, 28, 250), bh / 2)
  dl:AddRect(V(bx, by), V(bx + bw, by + bh), C.line, bh / 2, nil, 1)
  draw_text_center(dl, font, size, bx + bw / 2, by + (bh - size) / 2 - 1 * S, nil,
    C.text, text)
end

local INFO_CREDITS = {
  { 'Author', 'Senaa' },
  { 'License', 'GPL-3.0-only' },
}

local INFO_LICENSE = 'GPL-3.0 is a copyleft license: you may fork, modify, and share ' ..
  'this project, but a distributed modified version must keep its source open ' ..
  'under GPL-3.0 and preserve the original author\'s copyright notice. ' ..
  'Private use is unrestricted.'

local INFO_LINKS = {
  {
    id = 'discord',
    icon = GLYPH.discord,
    title = 'Discord Community',
    value = 'discord.gg/apeUr47XCc',
    url = 'https://discord.gg/apeUr47XCc',
    tint = col(88, 101, 242, 255),
  },
  {
    id = 'youtube',
    icon = GLYPH.youtube,
    title = 'YouTube',
    value = '@sena-omp',
    url = 'https://youtube.com/@sena-omp?si=5xHb5jwLyErY5RCA',
    tint = col(255, 0, 0, 255),
  },
}

local function open_external(url)
  if not lib then return end
  local ok, result = pcall(function() return lib.sp_open_url(url) end)
  if not ok or result ~= 0 then
    set_toast('Could not open the link')
  end
end

local function draw_info_page(L, dl)
  local m = L.main
  local pad = 16 * S
  local x, y, w, h = m.x + pad, m.y + pad, m.w - pad * 2, m.h - pad * 2
  if w <= 0 or h <= 0 then return end

  local hero_h = 104 * S
  local row_h = 42 * S
  local link_h = 64 * S
  local gap = 8 * S
  local license_size = 10.5 * S
  local license_text_w = w - 28 * S
  local license_text_h = text_height(font_regular(), license_size, license_text_w,
    INFO_LICENSE)
  local license_h = 34 * S + license_text_h + 14 * S
  local content_h = 46 * S + hero_h + 22 * S + 18 * S + #INFO_CREDITS * (row_h + gap)
    + 14 * S + 18 * S + license_h + 22 * S + 18 * S
    + #INFO_LINKS * (link_h + gap) + 26 * S
  local st = list_scroll('info', x, y, w, h, content_h)
  dl:PushClipRect(V(x, y), V(x + w, y + h), true)

  local cy = y - st
  draw_text(dl, font_medium(), 19 * S, x, cy, w - 120 * S, C.text, 'Info')
  draw_text(dl, font_regular(), 10.5 * S, x, cy + 24 * S, w - 120 * S, C.faint,
    'About spotify.lua and its community')
  cy = cy + 46 * S

  dl:AddRectFilled(V(x, cy), V(x + w, cy + hero_h), C.panel_hi, 14 * S)
  dl:AddRectFilledMultiColor(V(x + 8 * S, cy + 8 * S), V(x + w - 8 * S, cy + hero_h - 8 * S),
    C.green_soft, C.panel_hi, C.panel_hi, C.green_soft)
  dl:AddRect(V(x, cy), V(x + w, cy + hero_h), C.line, 14 * S, nil, 1)

  local art = hero_h - 28 * S
  local ax, ay = x + 14 * S, cy + 14 * S
  dl:AddRectFilled(V(ax, ay), V(ax + art, ay + art), col(30, 215, 96, 26), 12 * S)
  draw_brand_icon(dl, ax + art / 2, ay + art / 2, art * 0.54, C.green)

  local tx = ax + art + 16 * S
  local tw = x + w - 14 * S - tx
  draw_text(dl, font_medium(), 20 * S, tx, cy + 18 * S, tw, C.text, 'spotify.lua')
  draw_text(dl, font_medium(), 9.5 * S, tx, cy + 45 * S, tw, C.green, 'VERSION 1.0.2')
  draw_text(dl, font_regular(), 11.5 * S, tx, cy + 62 * S, tw, C.dim,
    'Spotify-style player for SA-MP Mobile')
  draw_text(dl, font_regular(), 9.5 * S, tx, cy + 81 * S, tw, C.faint,
    'Full-length audio from YouTube  •  GPL-3.0')
  cy = cy + hero_h + 22 * S

  draw_text(dl, font_medium(), 9.5 * S, x, cy, w, C.faint, 'CREDITS')
  cy = cy + 18 * S
  for i = 1, #INFO_CREDITS do
    local credit = INFO_CREDITS[i]
    dl:AddRectFilled(V(x, cy), V(x + w, cy + row_h), C.card, 10 * S)
    draw_text(dl, font_regular(), 10.5 * S, x + 14 * S, cy + 13 * S, w * 0.38, C.dim,
      credit[1])
    draw_text(dl, font_medium(), 12 * S, x + w * 0.42, cy + 11 * S, w * 0.58 - 14 * S,
      C.text, credit[2])
    cy = cy + row_h + gap
  end

  cy = cy + 14 * S
  draw_text(dl, font_medium(), 9.5 * S, x, cy, w, C.faint, 'LICENSE')
  cy = cy + 18 * S
  dl:AddRectFilled(V(x, cy), V(x + w, cy + license_h), C.card, 10 * S)
  dl:AddRect(V(x, cy), V(x + w, cy + license_h), C.line, 10 * S, nil, 1)
  draw_text(dl, font_medium(), 11.5 * S, x + 14 * S, cy + 13 * S, license_text_w,
    C.green, 'GNU GPL-3.0-only  •  copyleft')
  draw_wrapped(dl, font_regular(), license_size, x + 14 * S, cy + 33 * S,
    license_text_w, 8, C.dim, INFO_LICENSE)
  cy = cy + license_h + 22 * S

  draw_text(dl, font_medium(), 9.5 * S, x, cy, w, C.faint, 'COMMUNITY')
  cy = cy + 18 * S
  for i = 1, #INFO_LINKS do
    local link = INFO_LINKS[i]
    local pressed, hovered = hit('##info_' .. link.id, x, cy, w, link_h)
    dl:AddRectFilled(V(x, cy), V(x + w, cy + link_h),
      hovered and C.card_hi or C.card, 12 * S)
    dl:AddRect(V(x, cy), V(x + w, cy + link_h), C.line, 12 * S, nil, 1)

    local tile = 40 * S
    local tile_x = x + 12 * S
    local tile_y = cy + (link_h - tile) / 2
    dl:AddRectFilled(V(tile_x, tile_y), V(tile_x + tile, tile_y + tile),
      col(col_r(link.tint), col_g(link.tint), col_b(link.tint), 30), 10 * S)
    draw_brand(dl, link.icon, tile_x + tile / 2, tile_y + tile / 2, 21 * S, link.tint)

    local lx = tile_x + tile + 12 * S
    draw_text(dl, font_medium(), 12.5 * S, lx, cy + 12 * S, x + w - lx - 40 * S,
      C.text, link.title)
    draw_text(dl, font_regular(), 10 * S, lx, cy + 32 * S, x + w - lx - 40 * S,
      C.faint, link.value)
    draw_icon(dl, GLYPH.arrow, x + w - 22 * S, cy + link_h / 2, 10 * S,
      hovered and C.text or C.faint)
    if pressed then open_external(link.url) end
    cy = cy + link_h + gap
  end

  draw_text(dl, font_regular(), 9 * S, x, cy + 2 * S, w, C.faint,
    'Links open in the Discord or YouTube app when installed.')
  dl:PopClipRect()
  draw_scrollbar(dl, 'info', x, y, w, h, st, content_h - h)
end

local CANVAS_FLAGS = imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.NoResize +
  imgui.WindowFlags.NoMove + imgui.WindowFlags.NoCollapse +
  imgui.WindowFlags.NoSavedSettings + imgui.WindowFlags.NoScrollbar +
  imgui.WindowFlags.NoScrollWithMouse + imgui.WindowFlags.NoNav +
  imgui.WindowFlags.NoBackground + imgui.WindowFlags.NoBringToFrontOnFocus

local function begin_canvas()
  imgui.SetNextWindowPos(V(0, 0), imgui.Cond.Always)
  imgui.SetNextWindowSize(V(RES.w, RES.h), imgui.Cond.Always)
  imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, V(0, 0))
  imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing, V(0, 0))
  imgui.PushStyleVarFloat(imgui.StyleVar.FrameRounding, 6 * S)
  imgui.PushStyleColorU32(imgui.Col.WindowBg, 0)
  local font = font_regular()
  if font then
    local k = clamp((15 * S) / FONT_ATLAS, 0.05, 1.0)
    font.Scale = k
    if FONT.medium then FONT.medium.Scale = k end
    imgui.PushFont(font)
  end
  imgui.Begin('##spotify_canvas', nil, CANVAS_FLAGS)
  return imgui.GetWindowDrawList()
end

local function end_canvas()
  imgui.End()
  if FONT.regular then imgui.PopFont() end
  imgui.PopStyleColor()
  imgui.PopStyleVar(3)
end

local function draw_main()
  local L = compute_layout()
  local dl = begin_canvas()

  dl:AddRectFilled(V(0, 0), V(RES.w, RES.h), C.overlay)
  dl:AddRectFilled(V(L.sx - 4 * S, L.sy + 5 * S), V(L.sx + L.sw + 4 * S, L.sy + L.sh + 8 * S),
    col(0, 0, 0, 70), 20 * S)
  dl:AddRectFilled(V(L.sx, L.sy), V(L.sx + L.sw, L.sy + L.sh), col(10, 10, 10, 251), 18 * S)
  dl:AddRect(V(L.sx, L.sy), V(L.sx + L.sw, L.sy + L.sh), col(255, 255, 255, 18), 18 * S,
    nil, 1)

  dl:PushClipRect(V(L.sx + 1, L.sy + 1), V(L.sx + L.sw - 1, L.sy + L.sh - 1), true)
  draw_topbar(L, dl)
  draw_nav(L, dl)

  dl:AddRectFilled(V(L.main.x, L.main.y), V(L.main.x + L.main.w, L.main.y + L.main.h),
    C.panel, 12 * S)
  dl:AddRect(V(L.main.x, L.main.y), V(L.main.x + L.main.w, L.main.y + L.main.h),
    C.line, 12 * S, nil, 1)

  dl:PushClipRect(V(L.main.x + 1, L.main.y + 1),
    V(L.main.x + L.main.w - 1, L.main.y + L.main.h - 1), true)
  if state.detail then
    draw_detail(L, dl)
  elseif state.tab == 'search' then
    draw_search_page(L, dl)
  elseif state.tab == 'now' then
    draw_now_page(L, dl)
  elseif state.tab == 'queue' then
    draw_queue_page(L, dl)
  elseif state.tab == 'info' then
    draw_info_page(L, dl)
  else
    draw_home(L, dl)
  end
  dl:PopClipRect()

  draw_queue_drawer(L, dl)
  draw_dock(L, dl)
  if ui.seeking and not imgui.IsMouseDown(0) and not imgui.IsMouseReleased(0) then
    ui.seeking = false
    ui.seek_id = nil
  end
  draw_toast(L, dl)
  dl:PopClipRect()
  end_canvas()
end

local frame_sub

local function frame_condition()
  if frame_sub then
    frame_sub.HideCursor = not ui.open[0]
    frame_sub.LockPlayer = ui.open[0]
  end
  return ui.open[0]
end

frame_sub = imgui.OnFrame(frame_condition, function()
  process_textures()
  if ui.open[0] then draw_main() end
end)

local function toggle_panel()
  ui.open[0] = not ui.open[0]
  if ui.open[0] then
    load_home_playlists()
    if state.tab == 'search' then ui.focus_search = true end
  end
end

addEventHandler('onScriptTerminate', function(scr)
  if scr ~= script.this then return end
  pcall(save_cfg)
  if lib then
    pcall(function()
      if lib.sp_http_shutdown then lib.sp_http_shutdown() end
    end)
    pcall(function() lib.sp_audio_stop() end)
  end
  for url, tex in pairs(covers) do
    release_texture(tex)
    covers[url] = nil
  end
  cover_order = {}
  if frame_sub and frame_sub.Unsubscribe then pcall(frame_sub.Unsubscribe, frame_sub) end
end)

function main()
  while not isSampAvailable() do wait(100) end
  wait(300)

  local ok, loaded, err = pcall(ensure_lib)
  if not ok then
    notify('Failed to start: ' .. tostring(loaded))
    return
  end
  if not loaded then
    notify('Failed to start: ' .. tostring(err))
    return
  end

  local vol = clamp(cfg.volume, 0, 1)
  ui.volume[0] = math.floor(vol * 100 + 0.5)
  lib.sp_audio_set_volume(vol, vol)

  if type(sampRegisterChatCommand) == 'function' then
    pcall(sampRegisterChatCommand, 'spotify', toggle_panel)
    pcall(sampRegisterChatCommand, 'sp', toggle_panel)
  end

  notify('v1.0.2 ready. Type /spotify to open the player.')

  local last_save = os.time()
  while true do
    local poll_ok, poll_err = pcall(poll_http)
    if not poll_ok then print('[spotify] poll_http error: ' .. tostring(poll_err)) end
    poll_ok, poll_err = pcall(poll_audio)
    if not poll_ok then print('[spotify] poll_audio error: ' .. tostring(poll_err)) end
    if cfg_dirty and os.time() - last_save >= 5 then
      save_cfg()
      last_save = os.time()
    end
    wait(100)
  end
end
