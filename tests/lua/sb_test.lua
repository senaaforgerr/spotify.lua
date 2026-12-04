-- Headless UI harness for spotify.lua (mocks MonetLoader + mimgui).
local script_path = arg and arg[0] or 'tests/lua/sb_test.lua'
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


-- ===== Scrollbar interaction test =====
local function find_fn(fn, name, depth, seen)
  if depth > 8 then return nil end
  seen = seen or {}
  for i = 1, 100 do
    local n, v = debug.getupvalue(fn, i)
    if not n then break end
    if n == name then return v end
  end
  for i = 1, 100 do
    local n, v = debug.getupvalue(fn, i)
    if not n then break end
    if type(v) == 'function' and not seen[v] then
      seen[v] = true
      local r = find_fn(v, name, depth + 1, seen)
      if r then return r end
    end
  end
end
local list_scroll = find_fn(draw_callback, 'list_scroll', 0)
assert(list_scroll, 'list_scroll not found')
local ui2 = find_fn(draw_callback, 'ui', 0)
assert(ui2, 'ui not found')

local down = false
local clicked = false
imgui.IsMouseDown = function() return down end
imgui.IsMouseClicked = function() return clicked end
imgui.IsAnyItemActive = function() return false end

local x, y, w, h, content = 100, 100, 600, 300, 1000
local maxs = content - h

-- 1. Tap the track near the bottom => jump to the end.
io.MousePos = ImVec2(x + w - 12, y + h - 12)
clicked, down = true, true
local st, ms = list_scroll('sbtest', x, y, w, h, content)
assert(ms == maxs, 'max scroll wrong')
assert(st > maxs - 1, 'track tap did not jump to bottom, got ' .. tostring(st))
assert(ui2.sb_drag and ui2.sb_drag.key == 'sbtest', 'scrollbar drag not recorded')

-- 2. Drag thumb upward to the top.
io.MousePos = ImVec2(x + w - 12, y + 1)
clicked = false
st = list_scroll('sbtest', x, y, w, h, content)
assert(st < 1, 'thumb drag did not reach top, got ' .. tostring(st))

-- 3. Release ends the drag.
down = false
list_scroll('sbtest', x, y, w, h, content)
assert(ui2.sb_drag == nil, 'scrollbar drag did not end')
assert(ui2.tap_block_frame == frame_no, 'row tap not blocked after scrollbar release')

-- 4. Normal list swipe away from the scrollbar still works.
state.scroll.sbtest = 0
io.MousePos = ImVec2(x + 80, y + 200)
clicked, down = true, true
list_scroll('sbtest', x, y, w, h, content)
assert(ui2.list_drag and ui2.list_drag.key == 'sbtest', 'list drag did not start')
io.MousePos = ImVec2(x + 80, y + 120)
clicked = false
st = list_scroll('sbtest', x, y, w, h, content)
assert(math.abs(st - 80) < 1, 'list swipe did not scroll by 80, got ' .. tostring(st))
down = false
list_scroll('sbtest', x, y, w, h, content)
print('scrollbar interaction checks complete')
