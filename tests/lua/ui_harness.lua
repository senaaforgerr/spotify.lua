-- Headless UI harness for spotify.lua (mocks MonetLoader + mimgui).
local script_path = arg and arg[0] or 'tests/lua/ui_harness.lua'
local root = script_path:match('^(.*)/tests/lua/[^/]+$') or '.'
local ffi = require 'ffi'
ffi.cdef[[
typedef unsigned short ImWchar;
typedef struct ImVec2 { float x; float y; } ImVec2;
]]
local ImVec2 = ffi.metatype('ImVec2', {
  __add = function(a, b) return ImVec2(a.x + b.x, a.y + b.y) end,
  __sub = function(a, b) return ImVec2(a.x - b.x, a.y - b.y) end,
})

local frame_no = 0
local click_id = nil
local draw_callback = nil
local init_callback = nil

local function enum()
  return setmetatable({}, { __index = function() return 0 end })
end

local function make_font()
  return {
    Scale = 1.0,
    CalcTextSizeA = function(self, size, maxw, wrapw, text)
      text = tostring(text or '')
      local lines = 1
      for _ in text:gmatch('\n') do lines = lines + 1 end
      local longest = 0
      for line in (text .. '\n'):gmatch('(.-)\n') do
        if #line > longest then longest = #line end
      end
      return ImVec2(longest * size * 0.55, lines * size * 1.18)
    end,
  }
end

local dl = {}
for _, name in ipairs({
  'AddRectFilled', 'AddRect', 'AddLine', 'AddCircleFilled', 'AddImageRounded',
  'AddRectFilledMultiColor', 'AddTextFontPtr', 'PushClipRect', 'PopClipRect',
  'PathClear', 'PathLineTo', 'PathStroke',
}) do
  dl[name] = function() end
end

local atlas = {
  Clear = function() end,
  GetGlyphRangesDefault = function() return ffi.new('ImWchar[2]', { 0, 0 }) end,
  AddFontFromFileTTF = function() return make_font() end,
  AddFontDefault = function() return make_font() end,
}

local io = {
  DisplaySize = ImVec2(1280, 720),
  DisplayFramebufferScale = ImVec2(1, 1),
  MousePos = ImVec2(0, 0),
  MouseWheel = 0,
  DeltaTime = 0.016,
  Fonts = atlas,
  FontDefault = nil,
}

local imgui = {
  ImVec2 = ImVec2,
  new = {
    bool = function(v) return { [0] = v or false } end,
    int = function(v) return { [0] = v or 0 } end,
    char = setmetatable({}, { __index = function(_, n)
      return function() return ffi.new('char[?]', n) end
    end }),
  },
  Col = enum(), StyleVar = enum(), Cond = enum(), WindowFlags = enum(),
  InputTextFlags = enum(), MouseCursor = enum(),
  GetIO = function() return io end,
  GetFrameCount = function() return frame_no end,
  GetWindowDrawList = function() return dl end,
  OnInitialize = function(cb) init_callback = cb end,
  OnFrame = function(cond, cb) draw_callback = cb; return { Unsubscribe = function() end } end,
  Begin = function() return true end,
  End = function() end,
  InvisibleButton = function(id)
    if click_id == id then
      click_id = nil
      return true
    end
    return false
  end,
  IsItemHovered = function() return false end,
  IsItemActive = function() return false end,
  IsAnyItemActive = function() return false end,
  IsItemEdited = function() return false end,
  IsMouseDown = function() return false end,
  IsMouseClicked = function() return false end,
  IsMouseReleased = function() return false end,
  IsMouseWheel = function() return false end,
  SetCursorScreenPos = function() end,
  SetNextWindowPos = function() end,
  SetNextWindowSize = function() end,
  SetKeyboardFocusHere = function() end,
  PushFont = function() end,
  PopFont = function() end,
  PushItemWidth = function() end,
  PopItemWidth = function() end,
  PushStyleColorU32 = function() end,
  PushStyleVarVec2 = function() end,
  PushStyleVarFloat = function() end,
  PopStyleColor = function() end,
  PopStyleVar = function() end,
  InputTextWithHint = function() return false end,
  CreateTextureFromFileInMemory = function() return nil end,
  ReleaseTexture = function() end,
}

package.preload['mimgui'] = function() return imgui end
package.preload['cjson'] = function()
  return { decode = function() return nil end, encode = function() return '{}' end }
end
package.preload['jsoncfg'] = function()
  return { load = function(default) return default end, save = function() end }
end
package.preload['sha1'] = function() return function() return '' end end
package.preload['basexx'] = function() return { from_base64 = function() return '' end } end

script_name = function() end
script_author = function() end
script_version = function() end
script_description = function() end
script = { this = {} }
addEventHandler = function() end
sampAddChatMessage = function() end
sampRegisterChatCommand = function() end
isSampAvailable = function() return true end
wait = function() end
getTickCount = function() return os.clock() * 1000 end
getScreenResolution = function() return 1280, 720 end
getWorkingDirectory = function() return root end

dofile(root .. '/spotify.lua')
assert(init_callback, 'OnInitialize not registered')
init_callback()
assert(draw_callback, 'OnFrame not registered')

local function upvalue(fn, name)
  for i = 1, 60 do
    local n, v = debug.getupvalue(fn, i)
    if not n then break end
    if n == name then return v end
  end
end

AL_VERSION = 3800000
local ensure_lib = assert(upvalue(main, 'ensure_lib'), 'ensure_lib upvalue missing')
local unsupported_backend, unsupported_error = ensure_lib()
assert(unsupported_backend == nil and unsupported_error == 'package not found',
  'AL Loader must not select a separate backend')
AL_VERSION = nil

local ui = upvalue(draw_callback, 'ui')
assert(ui, 'ui upvalue not found')
ui.open[0] = true
local draw_main = upvalue(draw_callback, 'draw_main')
assert(draw_main, 'draw_main upvalue not found')
local state = upvalue(draw_main, 'state')
assert(state, 'state upvalue not found')

local function track(title, artist, dur)
  return {
    id = 'track' .. tostring(math.random(1000, 9999)),
    title = title,
    artists = artist,
    album = 'Test Album',
    duration = dur or 215000,
    cover = nil,
    tint = 0x1ED760,
  }
end

local tracks = { track('Song One', 'Artist A'), track('Song Two', 'Artist B', 185000),
  track('Song Three', 'Artist C', 240000) }

state.home_loaded = true
state.home[1].tracks = tracks
state.home[1].total_ms = 640000
state.home[1].loading = false
state.home[2].error = 'Test error'
state.home[3].loading = true
state.tab = 'home'
state.detail = nil
state.now = nil
state.queue = {}
state.queue_index = 1
state.audio_state = 0
state.duration = 0
state.position = 0
state.status = 'idle'
state.search_items = {}
state.search_query = ''
state.searching = false
state.search_error = nil

local steps = {
  { name = 'home' },
  { name = 'search nav', click = '##nav_search' },
  { name = 'home nav', click = '##nav_home' },
  { name = 'open playlist', click = '##card_1' },
  { name = 'detail' },
  { name = 'detail error', setup = function()
      state.detail = state.home[2]
    end },
  { name = 'detail loading', setup = function()
      state.detail = state.home[3]
    end },
  { name = 'now nav', click = '##nav_now' },
  { name = 'now playing', setup = function()
      state.now = tracks[1]
      state.queue = tracks
      state.queue_index = 1
      state.status = 'playing'
      state.audio_state = 2
      state.duration = 215000
      state.position = 61000
    end },
  { name = 'now resolving', setup = function() state.status = 'resolving' end },
  { name = 'now error', setup = function()
      state.status = 'error'
      state.error = 'Test failure message'
    end },
  { name = 'queue nav', click = '##nav_queue' },
  { name = 'queue list' },
  { name = 'search results', click = '##nav_search', setup = function()
      state.search_query = 'test'
      state.search_items = tracks
      state.searching = false
    end },
  { name = 'searching', setup = function() state.searching = true end },
  { name = 'search error', setup = function()
      state.searching = false
      state.search_error = 'Test search error'
    end },
  { name = 'drawer and dock', click = '##nav_home', setup = function()
      state.detail = nil
      state.now = tracks[2]
      state.queue = tracks
      state.queue_index = 2
      state.status = 'paused'
      state.audio_state = 3
    end },
}

for _, step in ipairs(steps) do
  if step.setup then step.setup() end
  click_id = step.click
  frame_no = frame_no + 1
  local ok, err = xpcall(draw_callback, debug.traceback)
  if not ok then
    print('FAIL ' .. step.name .. ': ' .. tostring(err))
    os.exit(1)
  end
  print('ok ' .. step.name)
end
print('harness complete')

-- Shuffle behavior checks. Inject a fake native library so play_item can run
-- without a device.
local fake_lib = {}
for _, name in ipairs({
  'sp_audio_stop', 'sp_audio_pause', 'sp_audio_resume', 'sp_audio_seek',
  'sp_audio_play', 'sp_audio_set_volume',
}) do
  fake_lib[name] = function() return 0 end
end
fake_lib.sp_audio_state = function() return 0 end
fake_lib.sp_audio_get_position_ms = function() return 0 end
fake_lib.sp_audio_get_duration_ms = function() return 0 end
fake_lib.sp_audio_error = function() return 0 end
fake_lib.sp_http_request = function() return -1 end
fake_lib.sp_http_state = function() return -1 end
fake_lib.sp_http_status = function() return 0 end
fake_lib.sp_http_size = function() return 0 end
fake_lib.sp_http_read = function() return 0 end
fake_lib.sp_http_error = function() return 0 end
fake_lib.sp_http_release = function() return 0 end

local draw_now_page = upvalue(draw_main, 'draw_now_page')
assert(draw_now_page, 'draw_now_page upvalue not found')
local toggle_play = upvalue(draw_now_page, 'toggle_play')
assert(toggle_play, 'toggle_play upvalue not found')
local injected = false
for i = 1, 60 do
  local n = debug.getupvalue(toggle_play, i)
  if n == 'lib' then
    debug.setupvalue(toggle_play, i, fake_lib)
    injected = true
    break
  end
end
assert(injected, 'lib upvalue not found')

state.tab = 'queue'
state.detail = nil
state.now = tracks[1]
state.queue = tracks
state.queue_index = 1
state.shuffle = false
state.shuffle_bag = {}
state.shuffle_history = {}
state.audio_state = 3
state.status = 'paused'
state.position = 0

local function frame(click)
  click_id = click
  frame_no = frame_no + 1
  local ok, err = xpcall(draw_callback, debug.traceback)
  if not ok then error('shuffle frame failed: ' .. tostring(err)) end
end

frame('##q_shuffle')
assert(state.shuffle == true, 'shuffle did not enable')
assert(#state.shuffle_bag == #tracks - 1, 'shuffle bag not filled')

local first = state.queue_index
frame('##d_next')
assert(state.queue_index ~= first, 'shuffle next did not change track')
assert(#state.shuffle_history == 1, 'shuffle history not recorded')
local second = state.queue_index

frame('##d_prev')
assert(state.queue_index == first, 'shuffle prev did not return to first track')
assert(#state.shuffle_history == 0, 'shuffle history not popped')
assert(state.queue_index ~= second, 'prev left current selection')

frame('##q_shuffle')
assert(state.shuffle == false, 'shuffle did not disable')
assert(#state.shuffle_bag == 0 and #state.shuffle_history == 0, 'shuffle state not cleared')

print('shuffle checks complete')


-- Responsive smoke test across common device sizes.
state.detail = nil
state.now = tracks[1]
state.queue = tracks
state.queue_index = 1
state.search_items = tracks
state.search_query = 'test'
state.searching = false
state.search_error = nil
state.status = 'paused'
state.audio_state = 3
local resolutions = {
  { 480, 320 }, { 640, 360 }, { 800, 480 }, { 960, 540 },
  { 1280, 720 }, { 1920, 1080 }, { 2340, 1080 },
}
local tabs = { 'home', 'search', 'now', 'queue' }
for _, res in ipairs(resolutions) do
  io.DisplaySize = ImVec2(res[1], res[2])
  for _, tab in ipairs(tabs) do
    state.tab = tab
    frame(nil)
  end
  state.detail = { id = 'test', name = 'Test Playlist', cover = nil,
    tracks = tracks, total_ms = 640000, loading = false }
  frame(nil)
  state.detail = nil
end
print('responsive checks complete')

-- Cover download queue checks: at most COVER_PENDING_MAX in flight.
local request_cover
local seen2 = {}
local queue2 = { draw_callback }
while #queue2 > 0 do
  local fn = table.remove(queue2)
  if type(fn) == 'function' and not seen2[fn] then
    seen2[fn] = true
    for i = 1, 60 do
      local name, value = debug.getupvalue(fn, i)
      if not name then break end
      if name == 'request_cover' then request_cover = value end
      if type(value) == 'function' then queue2[#queue2 + 1] = value end
    end
  end
end
assert(request_cover, 'request_cover not reachable')
local pump_cover_queue = upvalue(request_cover, 'pump_cover_queue')
assert(pump_cover_queue, 'pump_cover_queue not found')
local start_cover = upvalue(pump_cover_queue, 'start_cover')
assert(start_cover, 'start_cover not found')
local cover_queue = upvalue(pump_cover_queue, 'cover_queue')
local cover_pending = upvalue(pump_cover_queue, 'cover_pending')
assert(cover_queue and cover_pending, 'cover state not found')

local started, extras = 0, {}
local fake_cover_http = function(kind, method, url, headers, body, extra)
  started = started + 1
  extras[#extras + 1] = { extra = extra, url = url }
  return 1
end
local http_do_ref
for i = 1, 60 do
  local name = debug.getupvalue(start_cover, i)
  if name == 'http_do' then http_do_ref = i end
end
assert(http_do_ref, 'http_do upvalue not found')
debug.setupvalue(start_cover, http_do_ref, fake_cover_http)

for i = 1, 20 do request_cover('https://cover.test/' .. i .. '.jpg') end
local active = 0
for _ in pairs(cover_pending) do active = active + 1 end
assert(active == 6, 'expected 6 active cover downloads, got ' .. active)
assert(#cover_queue == 14, 'expected 14 queued, got ' .. #cover_queue)
extras[1].extra.on_done(nil, 0)
active = 0
for _ in pairs(cover_pending) do active = active + 1 end
assert(active == 6, 'expected 6 active after drain, got ' .. active)
assert(#cover_queue == 13, 'expected 13 queued after drain, got ' .. #cover_queue)
local target = extras[2]
target.extra.on_done(nil, 256)
local before = started
request_cover(target.url)
assert(started == before, 'cover with pending texture was re-requested')
print('cover queue checks complete')

-- UTF-8 safe ellipsis truncation check.
local ellipsize
local seen3 = {}
local queue3 = { draw_callback }
while #queue3 > 0 do
  local fn = table.remove(queue3)
  if type(fn) == 'function' and not seen3[fn] then
    seen3[fn] = true
    for i = 1, 60 do
      local name, value = debug.getupvalue(fn, i)
      if not name then break end
      if name == 'ellipsize' then ellipsize = value end
      if type(value) == 'function' then queue3[#queue3 + 1] = value end
    end
  end
end
assert(ellipsize, 'ellipsize not reachable')
local safe_sub = upvalue(ellipsize, 'utf8_safe_sub')
assert(safe_sub, 'utf8_safe_sub not reachable')
local function valid_utf8(s)
  local i = 1
  while i <= #s do
    local b = s:byte(i)
    local need = 0
    if b < 0x80 then need = 0
    elseif b >= 0xC2 and b <= 0xDF then need = 1
    elseif b >= 0xE0 and b <= 0xEF then need = 2
    elseif b >= 0xF0 and b <= 0xF4 then need = 3
    else return false end
    for j = 1, need do
      local c = s:byte(i + j)
      if not c or c < 0x80 or c > 0xBF then return false end
    end
    i = i + need + 1
  end
  return true
end
local sample = 'A\195\169\226\128\153B\226\128\162C'
for limit = 0, #sample do
  local out = safe_sub(sample, limit)
  assert(valid_utf8(out), 'invalid utf8 at limit ' .. limit)
  assert(#out <= limit or limit >= #sample, 'oversized cut at limit ' .. limit)
end
print('utf8 truncation checks complete')
