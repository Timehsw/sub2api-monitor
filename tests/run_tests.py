# -*- coding: utf-8 -*-
"""
使用本机 NodeLane Island 自带的真实 LuaJIT 2.1 动态库 (lua51.dll)
运行 sub2api-monitor 插件的端到端自动化测试。
"""

import ctypes
import os
import sys

LUA_DLL = os.environ.get("ISLAND_LUA_DLL") or os.path.join(
    os.environ.get("LOCALAPPDATA", ""), "Programs", "NodeLane Island", "lua51.dll"
)
PLUGIN_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "plugins", "sub2api-monitor"))
SDK_LUA_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "sdk"))

LUA_GLOBALSINDEX = -10002
LUA_TNONE = -1
LUA_OK = 0


def load_luajit():
    if not os.path.exists(LUA_DLL):
        raise FileNotFoundError(f"找不到 lua51.dll: {LUA_DLL}")
    lib = ctypes.CDLL(LUA_DLL)
    lib.luaL_newstate.restype = ctypes.c_void_p
    lib.luaL_newstate.argtypes = []
    lib.luaL_openlibs.argtypes = [ctypes.c_void_p]
    lib.luaL_loadstring.restype = ctypes.c_int
    lib.luaL_loadstring.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.lua_pcall.restype = ctypes.c_int
    lib.lua_pcall.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
    lib.lua_tolstring.restype = ctypes.c_char_p
    lib.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
    lib.lua_close.argtypes = [ctypes.c_void_p]
    lib.lua_settop.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.lua_pushstring.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.lua_setfield.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p]
    return lib


def run_lua(lib, L, code: str, label: str = "test"):
    res = lib.luaL_loadstring(L, code.encode("utf-8"))
    if res != LUA_OK:
        msg = lib.lua_tolstring(L, -1, None)
        lib.lua_settop(L, -2)
        raise RuntimeError(f"[{label}] 编译失败: {msg.decode('utf-8', errors='replace')}")
    res = lib.lua_pcall(L, 0, 0, 0)
    if res != LUA_OK:
        msg = lib.lua_tolstring(L, -1, None)
        lib.lua_settop(L, -2)
        raise RuntimeError(f"[{label}] 运行失败: {msg.decode('utf-8', errors='replace')}")


LUA_HARNESS = r'''
-- 校验 LuaJIT 环境
assert(_VERSION == "Lua 5.1", "期望 Lua 5.1 语义")
assert(jit and jit.version, "期望真实 LuaJIT 运行时")

local passed = 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if not ok then
    error("FAIL [" .. name .. "]: " .. tostring(err), 0)
  end
  passed = passed + 1
  print("PASS: " .. name)
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error((msg or "断言失败") .. " | actual=" .. tostring(actual) .. " expected=" .. tostring(expected), 2)
  end
end

-- 配置包搜索路径：插件目录 + 真实宿主 SDK island.forms
package.path = PLUGIN_DIR .. "/?.lua;" .. SDK_LUA_DIR .. "/?.lua;" .. package.path

-- 合法图标集合（取自 sdk/lua/island.d.lua）
local VALID_SYMBOLS = {
  Timer=true, Clock=true, Play=true, Pause=true, Stop=true, Previous=true, Next=true,
  Music=true, Volume=true, Mute=true, Battery=true, BatteryCharging=true, BatteryLow=true,
  Bluetooth=true, Headphones=true, Mic=true, Video=true, Download=true, Check=true,
  Warning=true, Dismiss=true, Phone=true, PhoneHangUp=true, Calendar=true, Bell=true,
  Wifi=true, Refresh=true, Info=true, Add=true, Remove=true, More=true, Settings=true,
  Search=true, Edit=true, Delete=true, Save=true, Copy=true, Share=true, Pin=true,
  Unpin=true, ChevronLeft=true, ChevronRight=true, ChevronUp=true, ChevronDown=true,
  Shuffle=true, RepeatOne=true, RepeatAll=true, List=true, Heart=true, HeartFill=true,
  Speakers=true, MicOff=true, Camera=true, Brightness=true, QuietHours=true, Airplane=true,
  Lock=true, Unlock=true, Location=true, Globe=true, Cloud=true, Upload=true, Sync=true,
  Folder=true, Document=true, Mail=true, History=true, Error=true,
}

-- 构造完整的宿主 mock
local mock = {
  requests = {},
  http_handler = nil,
  alerts = {},
  activities = {},
  timers = {},
  events = {},
  commands = nil,
  preview_fn = nil,
  prefs_spec = nil,
  secrets = {},
  open_settings_calls = 0,
  logs = {},
  cancelled_count = 0,
}

local function reset_mock()
  mock.requests = {}
  mock.alerts = {}
  mock.logs = {}
  mock.open_settings_calls = 0
  mock.cancelled_count = 0
end

-- Mock island.http
package.preload["island.http"] = function()
  return {
    request_async = function(opts, cb)
      assert(type(opts) == "table" and type(opts.url) == "string", "http.request_async 需要 url")
      assert(not opts.url:find("/accounts/[^/]+/usage"), "严禁调用 /accounts/:id/usage 主动探测上游！")
      local rec = { opts = opts, cb = cb, cancelled = false }
      mock.requests[#mock.requests + 1] = rec
      local cancel_fn = function()
        if not rec.cancelled then
          rec.cancelled = true
          mock.cancelled_count = mock.cancelled_count + 1
        end
      end
      if mock.http_handler then
        mock.http_handler(opts, function(reply, err)
          if not rec.cancelled then
            cb(reply, err)
          end
        end)
      end
      return cancel_fn, nil
    end,
  }
end

-- Mock island.ui
local function color_ref(tag)
  return setmetatable({ __color_ref = tag }, { __tostring = function() return tag end })
end

local ui = {
  color = {
    text = {
      primary = color_ref("text.primary"),
      secondary = color_ref("text.secondary"),
      tertiary = color_ref("text.tertiary"),
      disabled = color_ref("text.disabled"),
    },
    icon = color_ref("icon"),
    divider = color_ref("divider"),
    focus = color_ref("focus"),
    accent = color_ref("accent"),
    positive = color_ref("positive"),
    warning = color_ref("warning"),
    destructive = color_ref("destructive"),
    adaptive = function(seed, opts) return color_ref("adaptive:" .. seed) end,
    fixed = function(raw) return color_ref("fixed:" .. raw) end,
  },
  text = function(content, opts) return { _type = "text", content = content, opts = opts } end,
  symbol = function(name, opts)
    assert(VALID_SYMBOLS[name], "非法的 IslandSymbolName: " .. tostring(name))
    return { _type = "symbol", name = name, opts = opts }
  end,
  hstack = function(spec) return { _type = "hstack", spec = spec } end,
  vstack = function(spec) return { _type = "vstack", spec = spec } end,
  zstack = function(spec) return { _type = "zstack", spec = spec } end,
  button = function(child, on_click, opts) return { _type = "button", child = child, on_click = on_click, opts = opts } end,
  pager = function(spec)
    assert(type(spec) == "table" and #spec >= 1 and #spec <= 8, "pager 页数需在 1..8")
    return { _type = "pager", spec = spec }
  end,
  ring = function(v, opts)
    assert(type(v) == "number" and v >= 0 and v <= 1, "ring 值须在 [0,1]: " .. tostring(v))
    return { _type = "ring", value = v, opts = opts }
  end,
  canvas = function(w, h, draw, opts)
    local paths = {}
    draw({ path = function(_, points, stroke) paths[#paths + 1] = { points = points, stroke = stroke } end })
    return { _type = "canvas", w = w, h = h, paths = paths, opts = opts }
  end,
  gauge = function(v, opts)
    assert(type(v) == "number" and v >= 0 and v <= 1, "gauge 值须在 [0,1]: " .. tostring(v))
    return { _type = "gauge", value = v, opts = opts }
  end,
  progress = function(v, opts)
    assert(type(v) == "number" and v >= 0 and v <= 1, "progress 值须在 [0,1]: " .. tostring(v))
    return { _type = "progress", value = v, opts = opts }
  end,
}

-- Mock island.prefs
local function pref_node(kind)
  return function(spec)
    assert(type(spec) == "table", kind .. " 需要表参数")
    return { _pref = kind, spec = spec }
  end
end

local prefs = {
  page = pref_node("page"),
  stack = pref_node("stack"),
  grid = pref_node("grid"),
  row = pref_node("row"),
  callout = pref_node("callout"),
  key_value = pref_node("key_value"),
  action = pref_node("action"),
  settings_section = pref_node("settings_section"),
  subview = pref_node("subview"),
  text = pref_node("text"),
  textarea = pref_node("textarea"),
  select = pref_node("select"),
  search_select = pref_node("search_select"),
  multiselect = pref_node("multiselect"),
  toggle = pref_node("toggle"),
  number = pref_node("number"),
  slider = pref_node("slider"),
  range_pair = pref_node("range_pair"),
  tags = pref_node("tags"),
  color = pref_node("color"),
  secret = pref_node("secret"),
  time_picker = pref_node("time_picker"),
  file_picker = pref_node("file_picker"),
  status = pref_node("status"),
  badge = pref_node("badge"),
  error = pref_node("error"),
  loading = pref_node("loading"),
  dialog = pref_node("dialog"),
  collection = pref_node("collection"),
  entity_item = pref_node("entity_item"),
  table = pref_node("table"),
}

island = {
  ui = ui,
  prefs = prefs,
  settings = {
    poll_interval = 300,
    timeout_sec = 12,
    fail_threshold = 2,
    focus_account_id = 0,
    window_warn_percent = 85,
    low_balance_usd = 10,
    compact_metric = "window",
    connection = {
      base_url = "https://sub2api.example.com",
      auth_mode = "email_password",
      proxy_mode = "auto",
      email = "",
    },
  },
  secrets = {
    get = function(slot) return mock.secrets[slot] end,
    set = function(slot, val) mock.secrets[slot] = val end,
    has = function(slot) return mock.secrets[slot] ~= nil end,
    delete = function(slot)
      local existed = mock.secrets[slot] ~= nil
      mock.secrets[slot] = nil
      return existed
    end,
    list = function()
      local out = {}
      for k in pairs(mock.secrets) do out[#out + 1] = k end
      table.sort(out)
      return out
    end,
  },
  log = {
    debug = function(...) mock.logs[#mock.logs + 1] = { "debug", ... } end,
    info = function(...) mock.logs[#mock.logs + 1] = { "info", ... } end,
    warn = function(...) mock.logs[#mock.logs + 1] = { "warn", ... } end,
    error = function(...) mock.logs[#mock.logs + 1] = { "error", ... } end,
  },
  open_settings = function()
    mock.open_settings_calls = mock.open_settings_calls + 1
  end,
  activity = function(spec)
    local handle = {
      spec = spec,
      state = {},
      renders = 0,
      last_view = nil,
      finished = false,
    }
    for k, v in pairs(spec.state or {}) do handle.state[k] = v end
    function handle:set(patch)
      for k, v in pairs(patch or {}) do handle.state[k] = v end
      handle.last_view = spec.view(handle.state)
      handle.renders = handle.renders + 1
    end
    function handle:finish() handle.finished = true end
    handle.last_view = spec.view(handle.state)
    handle.renders = 1
    mock.activities[spec.id or "main"] = handle
    return handle
  end,
  alert = function(spec)
    assert(spec.view and spec.view.compact and spec.view.expanded, "Alert 必须包含 compact 和 expanded")
    mock.alerts[#mock.alerts + 1] = spec
    return { update = function() end, dismiss = function() end }
  end,
  commands = function(map)
    mock.commands = map
  end,
  preview = function(fn)
    mock.preview_fn = fn
  end,
  preferences = function(spec)
    mock.prefs_spec = spec
  end,
  every = function(ms, fn)
    local t = { ms = ms, fn = fn, cancelled = false }
    function t:cancel() t.cancelled = true end
    mock.timers[#mock.timers + 1] = t
    return t
  end,
  after = function(ms, fn)
    local t = { ms = ms, fn = fn, cancelled = false }
    function t:cancel() t.cancelled = true end
    return t
  end,
  on = function(ev, fn)
    mock.events[ev] = mock.events[ev] or {}
    mock.events[ev][#mock.events[ev] + 1] = fn
    return { cancel = function() end }
  end,
}

-- ==================== 1. JSON 单元测试 ====================
local json = require "json"

test("json.decode 基础对象/数组/数字/科学计数法", function()
  local v, err = json.decode('{"ok":true,"n":123,"f":3.14,"e":1.5e2,"neg":-7,"nilv":null,"arr":[1,"two",false]}')
  assert(not err, err)
  assert_eq(v.ok, true)
  assert_eq(v.n, 123)
  assert_eq(v.f, 3.14)
  assert_eq(v.e, 150)
  assert_eq(v.neg, -7)
  assert_eq(v.nilv, nil)
  assert_eq(v.arr[1], 1)
  assert_eq(v.arr[2], "two")
  assert_eq(v.arr[3], false)
end)

test("json.decode Unicode 与 UTF-16 代理对", function()
  local v, err = json.decode('{"zh":"\\u4e2d\\u6587","emoji":"\\ud83d\\ude00","esc":"a\\nb\\"c\\\\d"}')
  assert(not err, err)
  assert_eq(v.zh, "中文")
  assert_eq(v.emoji, "\240\159\152\128")
  assert_eq(v.esc, 'a\nb"c\\d')
end)

test("json.decode 畸形 HTML/NGINX 安全返回错误", function()
  local v, err = json.decode("<html><head><title>502 Bad Gateway</title></head><body>nginx</body></html>")
  assert_eq(v, nil)
  assert(type(err) == "string" and #err > 0)
end)

test("json.decode 深度限制保护", function()
  local deep = string.rep("[", 80) .. "1" .. string.rep("]", 80)
  local v, err = json.decode(deep)
  assert_eq(v, nil)
  assert(err:find("深度", 1, true))
end)

test("json.encode 转义与往返一致", function()
  local raw, err = json.encode({ email = 'a"b@c.com', password = "p\\w\n1", ok = true, list = { 1, 2, 3 } })
  assert(not err, err)
  local decoded, derr = json.decode(raw)
  assert(not derr, derr)
  assert_eq(decoded.email, 'a"b@c.com')
  assert_eq(decoded.password, "p\\w\n1")
  assert_eq(decoded.ok, true)
  assert_eq(decoded.list[3], 3)
end)

-- ==================== 2. API 模块单元测试 ====================
local api = require "api"

test("api.normalize_base_url 规范化与页面路径剥离", function()
  local u, err = api.normalize_base_url("  https://sub2api.example.com/admin/dashboard/  ")
  assert(not err, err)
  assert_eq(u, "https://sub2api.example.com")
  local bad, berr = api.normalize_base_url("ftp://example.com")
  assert_eq(bad, nil)
  assert(berr ~= nil)
end)

test("api.check_health 200 ok", function()
  mock.http_handler = function(opts, cb)
    assert_eq(opts.url, "https://sub2api.example.com/health")
    cb({ status = 200, body = '{"status":"ok"}' }, nil)
  end
  local got
  api.check_health("https://sub2api.example.com", 5000, function(h) got = h end)
  assert_eq(got.ok, true)
  assert_eq(got.kind, "ok")
end)

test("api.check_health 识别 502/504 NGINX 停电页", function()
  mock.http_handler = function(_, cb)
    cb({ status = 502, body = "<html><title>502 Bad Gateway</title><center>nginx/1.24.0</center></html>" }, nil)
  end
  local got
  api.check_health("https://sub2api.example.com", 5000, function(h) got = h end)
  assert_eq(got.ok, false)
  assert_eq(got.kind, "outage")
  assert_eq(got.http_status, 502)
  assert_eq(got.short_label, "停电 502")
end)

test("api.check_health 识别 200 NGINX HTML 提醒页", function()
  mock.http_handler = function(_, cb)
    cb({ status = 200, body = "<!doctype html><html><body>NGINX maintenance</body></html>" }, nil)
  end
  local got
  api.check_health("https://sub2api.example.com", 5000, function(h) got = h end)
  assert_eq(got.ok, false)
  assert_eq(got.kind, "outage")
  assert_eq(got.short_label, "NGINX 页")
end)

test("api.check_health 识别超时", function()
  mock.http_handler = function(_, cb) cb(nil, "timeout") end
  local got
  api.check_health("https://sub2api.example.com", 5000, function(h) got = h end)
  assert_eq(got.ok, false)
  assert_eq(got.kind, "timeout")
  assert_eq(got.short_label, "超时")
end)

test("api.fetch_metrics 邮箱密码登录 + A/B 完整数据 + 401 refresh 重试", function()
  local me_calls = 0
  local refresh_called = false
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      cb({ status = 200, body = '{"status":"ok"}' })
    elseif opts.url:find("/api/v1/auth/login$", 1) then
      local body = json.decode(opts.body)
      assert_eq(body.email, "admin@example.com")
      assert_eq(body.password, "s3cr3t")
      cb({ status = 200, body = '{"code":0,"data":{"access_token":"tok1","refresh_token":"ref1"}}' })
    elseif opts.url:find("/api/v1/auth/refresh$", 1) then
      refresh_called = true
      cb({ status = 200, body = '{"code":0,"data":{"access_token":"tok2","refresh_token":"ref2"}}' })
    elseif opts.url:find("/api/v1/auth/me$", 1) then
      me_calls = me_calls + 1
      if me_calls == 1 then
        cb({ status = 401, body = '{"code":401,"message":"expired"}' })
      else
        assert_eq(opts.headers["Authorization"], "Bearer tok2")
        cb({ status = 200, body = '{"code":0,"data":{"balance":125.5,"frozen_balance":0,"rpm_limit":1000,"role":"admin"}}' })
      end
    elseif opts.url:find("/api/v1/usage/dashboard/stats$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"today_requests":12,"total_requests":500,"today_tokens":10000,"total_tokens":1200000,"today_actual_cost":0.5,"today_cost":50,"total_actual_cost":1.5,"total_cost":150.0}}' })
    elseif opts.url:find("/api/v1/admin/dashboard/stats$") then
      cb({ status = 200, body = '{"code":0,"data":{"total_accounts":12,"normal_accounts":2,"error_accounts":1,"total_api_keys":12,"active_api_keys":10,"today_actual_cost":1.2,"today_cost":120,"total_actual_cost":12.34,"total_cost":123.45,"total_requests":1200,"total_tokens":5000000,"rpm":10,"average_duration_ms":13010,"active_users":3}}' })
    elseif opts.url:find("/api/v1/admin/dashboard/snapshot%-v2") then
      error("轻量 /admin/dashboard/stats 成功时不应回退 snapshot-v2")
    elseif opts.url:find("/api/v1/admin/accounts") then
      cb({ status = 200, body = '{"code":0,"data":{"total":2,"items":[{"id":1,"name":"claude-a","platform":"anthropic","type":"oauth","status":"error"},{"id":2,"name":"gpt-pro","platform":"openai","type":"oauth","status":"active","schedulable":true,"extra":{"codex_5h_used_percent":12,"codex_5h_reset_after_seconds":3600,"codex_7d_used_percent":34,"codex_7d_reset_after_seconds":86400}}]}}' })
    else
      error("未预期 URL: " .. opts.url)
    end
  end

  local cache = {}
  local got
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "admin@example.com",
    password = "s3cr3t",
    timeout_ms = 8000,
  }, cache, function(res) got = res end)

  assert_eq(got.healthy, true)
  assert_eq(got.configured, true)
  assert_eq(refresh_called, true)
  assert_eq(got.personal.balance, 125.5)
  assert_eq(got.personal_usage.today_requests, 12)
  assert_eq(got.admin_stats.normal_accounts, 2)
  assert_eq(got.admin_stats.error_accounts, 1)
  assert_eq(got.accounts.items[1].status_key, "error") -- 异常账号优先排序
  assert_eq(got.accounts.items[2].name, "gpt-pro")
  assert_eq(got.focus_account.id, 2) -- 自动选中启用中带 5h/7d 缓存的 OAuth 账号
  assert_eq(got.focus_account.five_hour.used_percent, 12)
  assert_eq(got.focus_account.five_hour.remaining_percent, 88)
  assert_eq(got.focus_account.seven_day.used_percent, 34)
  assert_eq(got.focus_account.seven_day.remaining_percent, 66)
  assert(got.accounts.items[2].window:find("5h 剩88%%"))
end)

test("api.normalize_accounts_response 窗口过期自动归零与指定 focus_account_id", function()
  local now_ts = 1798430000
  local past_reset = os.date("!%Y-%m-%dT%H:%M:%SZ", now_ts - 600)
  local future_reset = os.date("!%Y-%m-%dT%H:%M:%SZ", now_ts + 7200)
  local summary, focus, missing = api.normalize_accounts_response({
    total = 2,
    items = {
      {
        id = 101,
        name = "acct-expired",
        platform = "openai",
        type = "oauth",
        status = "active",
        schedulable = true,
        extra = {
          codex_5h_used_percent = 92,
          codex_5h_reset_at = past_reset,
          codex_7d_used_percent = 40,
          codex_7d_reset_at = future_reset,
        },
      },
      {
        id = 102,
        name = "acct-other",
        platform = "anthropic",
        type = "oauth",
        status = "active",
      },
    },
  }, 101, now_ts)
  assert_eq(missing, nil)
  assert_eq(focus.id, 101)
  assert_eq(focus.five_hour.reset_done, true)
  assert_eq(focus.five_hour.used_percent, 0)
  assert_eq(focus.five_hour.remaining_percent, 100)
  assert_eq(focus.seven_day.reset_done, false)
  assert_eq(focus.seven_day.used_percent, 40)
  assert_eq(focus.seven_day.remaining_percent, 60)
  assert_eq(focus.seven_day.remaining_seconds, 7200)
  assert_eq(#summary.brief_list, 2)

  -- 未匹配 ID 返回 missing
  local _, focus2, missing2 = api.normalize_accounts_response({ total = 1, items = { { id = 101, name = "a" } } }, 999, now_ts)
  assert_eq(focus2, nil)
  assert_eq(missing2, 999)
end)

test("view.compute_today_share 占比计算与除零保护", function()
  local view = require "view"
  local s1 = view.compute_today_share({
    personal = { balance = 10 },
    personal_usage = { today_actual_cost = 1.5, today_cost = 15, today_requests = 3 },
    admin_stats = { today_actual_cost = 6.0, today_cost = 60, today_requests = 12 },
  })
  assert_eq(s1.has_personal, true)
  assert_eq(s1.pct, 25)
  assert_eq(s1.ratio, 0.25)

  local s0 = view.compute_today_share({
    personal = { balance = 10 },
    personal_usage = { today_actual_cost = 0, today_cost = 0, today_requests = 0 },
    admin_stats = { today_actual_cost = 0, today_cost = 0, today_requests = 0 },
  })
  assert_eq(s0.pct, 0)
  assert_eq(s0.ratio, 0)
end)

test("api.fetch_metrics admin_key 模式 + 2FA 提示 + 403 降级", function()
  -- 1. admin_key 模式
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      cb({ status = 200, body = '{"status":"ok"}' })
    elseif opts.url:find("/api/v1/admin/") then
      assert_eq(opts.headers["x-api-key"], "admin-xyz")
      if opts.url:find("dashboard/stats$") then
        cb({ status = 200, body = '{"code":0,"data":{"total_accounts":5,"normal_accounts":5,"error_accounts":0,"today_actual_cost":0.2}}' })
      else
        cb({ status = 200, body = '{"code":0,"data":{"items":[],"total":0}}' })
      end
    end
  end
  local got
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "admin_key",
    admin_key = "admin-xyz",
    timeout_ms = 8000,
  }, {}, function(res) got = res end)
  assert_eq(got.healthy, true)
  assert_eq(got.personal.mode, "admin_key_only")
  assert_eq(got.admin_stats.normal_accounts, 5)

  -- 2. 2FA 提示
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      cb({ status = 200, body = '{"status":"ok"}' })
    elseif opts.url:find("/api/v1/auth/login$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"requires_2fa":true}}' })
    end
  end
  local got2
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "u@example.com",
    password = "pw",
    timeout_ms = 8000,
  }, {}, function(res) got2 = res end)
  assert(got2.auth_error and got2.auth_error:find("2FA", 1, true))

  -- 3. 非管理员 403 降级
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      cb({ status = 200, body = '{"status":"ok"}' })
    elseif opts.url:find("/api/v1/auth/login$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"access_token":"t"}}' })
    elseif opts.url:find("/api/v1/auth/me$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"balance":42.5,"role":"user"}}' })
    elseif opts.url:find("/api/v1/usage/dashboard/stats$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"today_requests":3}}' })
    elseif opts.url:find("/api/v1/admin/") then
      cb({ status = 403, body = '{"code":403,"message":"forbidden"}' })
    end
  end
  local got3
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "user@example.com",
    password = "pw",
    timeout_ms = 8000,
  }, {}, function(res) got3 = res end)
  assert_eq(got3.healthy, true)
  assert_eq(got3.auth_error, nil)
  assert_eq(got3.personal.balance, 42.5)
  assert_eq(got3.admin_stats, nil)
end)

test("api.fetch_metrics auto 路由直连超时后自动回退系统代理 + snapshot-v2 回退", function()
  local health_proxies = {}
  local biz_proxies = {}
  local saw_fallback = false
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      health_proxies[#health_proxies + 1] = opts.proxy == "" and "direct" or "system"
      if opts.proxy == "" then
        cb(nil, "timeout")
      else
        cb({ status = 200, body = '{"status":"ok"}' })
      end
    elseif opts.url:find("/api/v1/admin/dashboard/stats$") then
      biz_proxies[#biz_proxies + 1] = opts.proxy == "" and "direct" or "system"
      cb({ status = 404, body = '{"code":404,"message":"not found"}' })
    elseif opts.url:find("/api/v1/admin/dashboard/snapshot%-v2") then
      saw_fallback = true
      biz_proxies[#biz_proxies + 1] = opts.proxy == "" and "direct" or "system"
      cb({ status = 200, body = '{"code":0,"data":{"stats":{"total_accounts":8,"normal_accounts":6,"error_accounts":1}}}' })
    elseif opts.url:find("/api/v1/admin/accounts") then
      biz_proxies[#biz_proxies + 1] = opts.proxy == "" and "direct" or "system"
      cb({ status = 200, body = '{"code":0,"data":{"items":[],"total":8}}' })
    end
  end
  local got
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "admin_key",
    proxy_mode = "auto",
    admin_key = "admin-xyz",
    timeout_ms = 12000,
  }, {}, function(res) got = res end)
  assert_eq(got.healthy, true)
  assert_eq(got.health.route, "system")
  assert_eq(health_proxies[1], "direct")
  assert_eq(health_proxies[2], "system")
  assert_eq(saw_fallback, true)
  for _, rt in ipairs(biz_proxies) do
    assert_eq(rt, "system", "业务请求应复用健康检查走通的 system 路由")
  end
  assert_eq(got.admin_stats.total_accounts, 8)
end)

test("api.fetch_metrics 严格串行单连接复用 + 超时单次重试 + 5xx 短路", function()
  -- 1. 延迟异步队列验证 max_in_flight == 1，以及 /api/v1/auth/me 首次超时后重试成功
  local pending_cbs = {}
  local in_flight = 0
  local max_in_flight = 0
  local me_attempts = 0
  local req_order = {}

  mock.http_handler = function(opts, cb)
    in_flight = in_flight + 1
    if in_flight > max_in_flight then max_in_flight = in_flight end
    req_order[#req_order + 1] = opts.url
    pending_cbs[#pending_cbs + 1] = function()
      in_flight = in_flight - 1
      if opts.url:find("/health$", 1) then
        cb({ status = 200, body = '{"status":"ok"}' })
      elseif opts.url:find("/api/v1/auth/login$", 1) then
        cb({ status = 200, body = '{"code":0,"data":{"access_token":"tok"}}' })
      elseif opts.url:find("/api/v1/auth/me$", 1) then
        me_attempts = me_attempts + 1
        if me_attempts == 1 then
          cb(nil, "timeout")
        else
          cb({ status = 200, body = '{"code":0,"data":{"balance":88.5,"role":"admin"}}' })
        end
      elseif opts.url:find("/api/v1/usage/dashboard/stats$", 1) then
        cb({ status = 200, body = '{"code":0,"data":{"today_actual_cost":1.0,"today_cost":10,"today_requests":2}}' })
      elseif opts.url:find("/api/v1/admin/dashboard/stats$") then
        cb({ status = 200, body = '{"code":0,"data":{"total_accounts":1,"normal_accounts":1,"error_accounts":0,"today_actual_cost":2.0}}' })
      elseif opts.url:find("/api/v1/admin/accounts") then
        cb({ status = 200, body = '{"code":0,"data":{"total":0,"items":[]}}' })
      end
    end
  end

  local got
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "admin@example.com",
    password = "pw",
    timeout_ms = 12000,
  }, {}, function(res) got = res end)

  local guard = 0
  while #pending_cbs > 0 do
    guard = guard + 1
    assert(guard < 30, "异步回调队列未收敛")
    local fn = table.remove(pending_cbs, 1)
    fn()
  end

  assert_eq(max_in_flight, 1, "任意时刻最多只允许 1 条在途 HTTP 请求")
  assert_eq(me_attempts, 2, "auth/me 首次超时应自动补重试 1 次")
  assert_eq(got.healthy, true)
  assert_eq(got.personal.balance, 88.5)
  assert_eq(#got.warnings, 0)

  -- 2. 中途遇到 HTTP 502（outage）应立即短路，不再请求后续子接口
  local short_urls = {}
  mock.http_handler = function(opts, cb)
    short_urls[#short_urls + 1] = opts.url
    if opts.url:find("/health$", 1) then
      cb({ status = 200, body = '{"status":"ok"}' })
    elseif opts.url:find("/api/v1/auth/me$", 1) then
      cb({ status = 502, body = "<html>502 Bad Gateway</html>" })
    else
      error("遇到 5xx 后不应继续请求后续接口: " .. opts.url)
    end
  end
  local got2
  api.fetch_metrics({
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "admin@example.com",
    password = "pw",
    timeout_ms = 12000,
  }, { base_url = "https://sub2api.example.com", email = "admin@example.com", access_token = "cached" }, function(res) got2 = res end)
  assert_eq(#short_urls, 2, "5xx 短路后应只发出 health 与 auth/me")
  assert(#got2.warnings >= 1)
end)

-- ==================== 3. 收起态视图、init.lua 状态机与真实 island.forms ====================
test("收起态仅显示周额度和紧凑重置倒计时", function()
  local view = require "view"
  local now = os.time()
  local focus = {
    status_key = "normal",
    five_hour = { used_percent = 95, remaining_percent = 5 },
    seven_day = { used_percent = 1, remaining_percent = 99, reset_at = now + 5 * 86400 + 6 * 3600 + 1800 },
  }
  local state = { configured = true, health = { ok = true }, focus_account = focus, personal = { balance = 100 } }
  local settings = { compact_metric = "window", window_warn_percent = 85 }
  local function build()
    return view.build_activity_view(state, settings, {
      on_refresh = function() end, on_open_settings = function() end, on_page = function() end,
    })
  end
  local function check_face(ring, ratio, width)
    assert_eq(ring._type, "ring")
    assert_eq(ring.value, ratio)
    local canvas = ring.opts.center
    assert_eq(canvas._type, "canvas")
    if width then assert_eq(canvas.w, width) end
    assert(#canvas.paths > 0, "读数必须绘制笔画")
    local inner_radius = 24 / 2 - ring.opts.width -- 预留顶部栏压缩空间
    for _, path in ipairs(canvas.paths) do
      local stroke_r = path.stroke.width / 2
      for _, point in ipairs(path.points) do
        local x, y = point[1], point[2]
        assert(x >= stroke_r and x <= canvas.w - stroke_r)
        assert(y >= stroke_r and y <= canvas.h - stroke_r)
        local dx, dy = x - canvas.w / 2, y - canvas.h / 2
        assert(math.sqrt(dx * dx + dy * dy) + stroke_r < inner_radius, "读数不能碰到圆环")
      end
    end
    if ratio > 0 or width ~= 6 then
      assert(#canvas.paths >= 4, "读数应同时包含数字与百分号的笔画")
    end
  end

  local activity = build()
  local compact = activity.compact
  check_face(compact.leading, 0.99, 19)
  assert_eq(compact.leading.opts.color, ui.color.positive, "5h 高占比不能染色周额度圆环")
  assert_eq(activity.accent, ui.color.positive, "5h 高占比不能改变顶部强调色")
  assert_eq(compact.trailing.content, "剩5d6h")
  check_face(compact.vertical.spec[1], 0.99, 19)
  assert_eq(compact.vertical.spec[2].content, "剩5d6h")
  check_face(activity.minimal, 0.99, 19)
  local cards = activity.expanded.bottom.spec[1].spec[1].spec
  assert_eq(cards[1].spec.key, "card-5h")
  assert_eq(cards[2].spec.key, "card-7d")
  assert_eq(activity.expanded.leading.spec[1].name, "Warning", "展开态保留 5h 状态")

  for remaining = 0, 100 do
    focus.seven_day.remaining_percent = remaining
    check_face(build().compact.leading, remaining / 100, remaining >= 10 and 19 or 13.5)
  end
  focus.seven_day.remaining_percent = 99
  focus.seven_day.reset_at = now + 6 * 3600 + 1800
  assert_eq(build().compact.trailing.content, "剩6h")
  focus.seven_day.reset_at = now + 1200
  assert_eq(build().compact.trailing.content, "剩<1h")
  focus.seven_day.reset_at = now - 1
  compact = build().compact
  assert_eq(compact.trailing.content, "已重置")
  check_face(compact.leading, 1, 19)
  focus.seven_day.reset_at = nil
  compact = build().compact
  assert_eq(compact.trailing.content, "—")
  check_face(compact.leading, 0.99, 19)

  focus.seven_day = nil
  compact = build().compact
  assert_eq(compact.trailing.content, "—")
  check_face(compact.leading, 0, 6)
  assert_eq(#compact.leading.opts.center.paths, 1, "仅有 5h 数据时显示横线占位")

  settings.compact_metric = "balance"
  compact = build().compact
  assert_eq(compact.trailing.content, "$100.00")
  assert_eq(compact.leading.name, "Check", "其他收起指标也不显示 5h 预警色")
end)

test("init.lua 状态机：连续失败阈值、防重复告警、恢复通知、低余额预警", function()
  reset_mock()
  mock.secrets["pw-slot"] = "secret-pass"
  island.settings.fail_threshold = 2
  island.settings.low_balance_usd = 20
  island.settings.window_warn_percent = 85
  island.settings.focus_account_id = 0
  island.settings.compact_metric = "window"
  island.settings.connection = {
    base_url = "https://sub2api.example.com",
    auth_mode = "email_password",
    email = "admin@example.com",
    password = "pw-slot",
  }

  local scenario = "ok_high"
  mock.http_handler = function(opts, cb)
    if opts.url:find("/health$", 1) then
      if scenario == "down" then
        cb({ status = 502, body = "<html>nginx</html>" })
      else
        cb({ status = 200, body = '{"status":"ok"}' })
      end
    elseif opts.url:find("/api/v1/auth/login$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"access_token":"tok","refresh_token":"ref"}}' })
    elseif opts.url:find("/api/v1/auth/me$", 1) then
      local bal = (scenario == "ok_low") and 5.5 or 100.0
      cb({ status = 200, body = '{"code":0,"data":{"balance":' .. tostring(bal) .. ',"role":"admin"}}' })
    elseif opts.url:find("/api/v1/usage/dashboard/stats$", 1) then
      cb({ status = 200, body = '{"code":0,"data":{"today_requests":3,"today_actual_cost":1.2,"today_cost":12,"total_requests":10}}' })
    elseif opts.url:find("/api/v1/admin/dashboard/stats$") then
      cb({ status = 200, body = '{"code":0,"data":{"total_accounts":4,"normal_accounts":4,"error_accounts":0,"today_actual_cost":4.8,"today_cost":48,"today_requests":12}}' })
    elseif opts.url:find("/api/v1/admin/accounts") then
      local st = (scenario == "acct_err") and "error" or "active"
      local u5 = (scenario == "win_high") and 88 or 12
      cb({ status = 200, body = '{"code":0,"data":{"total":1,"items":[{"id":77,"name":"oauth-main","platform":"openai","type":"oauth","status":"' .. st .. '","schedulable":true,"extra":{"codex_5h_used_percent":' .. tostring(u5) .. ',"codex_5h_reset_after_seconds":3600,"codex_7d_used_percent":10,"codex_7d_reset_after_seconds":88500}}]}}' })
    end
  end

  local init_chunk, lerr = loadfile(PLUGIN_DIR .. "/init.lua")
  assert(init_chunk, "loadfile init.lua 失败: " .. tostring(lerr))
  init_chunk()

  assert(mock.activities["main"] ~= nil, "应注册 main activity")
  assert(mock.commands and mock.commands.refresh, "应注册 refresh 命令")
  assert(mock.preview_fn ~= nil, "应注册 preview")
  assert(mock.prefs_spec and mock.prefs_spec.mount, "应注册 preferences.mount")
  assert_eq(#mock.alerts, 0, "初始正常不应告警")
  assert_eq(mock.activities["main"].last_view.compact.leading._type, "ring", "默认收起态左侧应为进度环")
  assert_eq(mock.activities["main"].last_view.compact.leading.value, 0.9)
  assert_eq(mock.activities["main"].last_view.compact.trailing.content, "剩1d0h")
  assert_eq(#mock.activities["main"].last_view.expanded.bottom.spec, 2, "展开态应为 2 页卡片布局")

  -- 第 1 次失败（未达阈值 2）：不告警，且保留上次正常界面（不切红屏）
  scenario = "down"
  mock.commands.refresh()
  assert_eq(#mock.alerts, 0, "第 1 次失败不应告警")
  assert_eq(mock.activities["main"].last_view.compact.leading._type, "ring", "单次波动应保留正常进度环")
  assert_eq(mock.activities["main"].last_view.compact.trailing.content, "剩1d0h", "单次波动应保留上次窗口")

  -- 第 2 次失败（达到阈值 2）：触发一次 outage
  mock.commands.refresh()
  assert_eq(#mock.alerts, 1)
  assert_eq(mock.alerts[1].channel, "outage")
  assert_eq(mock.activities["main"].last_view.compact.trailing.content, "停电 502", "达到阈值后应切为离线显示")

  -- 第 3 次失败（持续离线）：不重复告警
  mock.commands.refresh()
  assert_eq(#mock.alerts, 1, "持续离线不应重复告警")

  -- 恢复且余额低于阈值：触发 recovered 和 quota
  scenario = "ok_low"
  mock.commands.refresh()
  assert_eq(#mock.alerts, 3)
  assert_eq(mock.alerts[2].channel, "recovered")
  assert_eq(mock.alerts[3].channel, "quota")

  -- 主力号异常：触发一次 account_error，不重复触发
  scenario = "acct_err"
  mock.commands.refresh()
  assert_eq(#mock.alerts, 4)
  assert_eq(mock.alerts[4].channel, "account_error")
  mock.commands.refresh()
  assert_eq(#mock.alerts, 4, "持续主力号异常不应重复告警")

  -- 主力号恢复且 5h 达到 88% (>= 85%)：触发一次 window_quota，不重复触发
  scenario = "win_high"
  mock.commands.refresh()
  assert_eq(#mock.alerts, 5)
  assert_eq(mock.alerts[5].channel, "window_quota")
  mock.commands.refresh()
  assert_eq(#mock.alerts, 5, "持续窗口高占比不应重复告警")

  -- 再次回到正常低用量：不重复触发旧告警
  scenario = "ok_high"
  mock.commands.refresh()
  assert_eq(#mock.alerts, 5)

  -- 测试 preview 返回全部 6 个渠道预览（1 activity + 5 alert）
  assert(mock.preview_fn({ kind = "activity", channel = "status" }) ~= nil)
  assert(mock.preview_fn({ kind = "alert", channel = "outage" }) ~= nil)
  assert(mock.preview_fn({ kind = "alert", channel = "recovered" }) ~= nil)
  assert(mock.preview_fn({ kind = "alert", channel = "account_error" }) ~= nil)
  assert(mock.preview_fn({ kind = "alert", channel = "window_quota" }) ~= nil)
  assert(mock.preview_fn({ kind = "alert", channel = "quota" }) ~= nil)

  -- 测试真实 island.forms 偏好页挂载与渲染全部 Tab
  local session_open = true
  local ctx = {
    settings = island.settings,
    secrets = island.secrets,
    new_id = function() return "new-id-1" end,
    session = {
      is_open = function() return session_open end,
      set = function() end,
    },
    config = {
      get = function(k) return island.settings[k] end,
      set = function(k, v) island.settings[k] = v end,
      commit = function() end,
    },
  }
  local mount = mock.prefs_spec.mount(ctx)
  local page_node = mount.view()
  assert_eq(page_node._pref, "page")
  assert_eq(#page_node.spec.tabs, 3, "偏好页应包含 3 个 Tab")
  assert(#page_node.spec.tabs[1].children >= 2, "连接与凭据 Tab 应包含说明与表单入口")
  assert(#page_node.spec.tabs[2].children == 1, "监控与提醒 Tab 应包含 settings_section")
  assert(#page_node.spec.tabs[3].children == 1, "运行状态 Tab 应包含状态堆栈")

  -- 打开编辑表单并触发「测试连接」
  local edit_action = mount.actions["edit:connection"]
  assert(type(edit_action) == "function", "应存在 edit:connection 动作")
  edit_action()
  local subview_page = mount.view()
  assert(subview_page.spec.subview ~= nil, "点击编辑后应进入 subview")

  -- 触发 unload 清理定时器
  local unload_fns = mock.events["unload"]
  assert(unload_fns and #unload_fns > 0)
  for _, fn in ipairs(unload_fns) do fn() end
  assert_eq(mock.timers[#mock.timers].cancelled, true, "unload 应取消轮询定时器")
  session_open = false
end)

test("init.lua 未填写 base_url 时不发请求、不告警、显示待配置", function()
  reset_mock()
  mock.requests = {}
  mock.alerts = {}
  island.settings.connection = {
    base_url = "",
    auth_mode = "email_password",
    proxy_mode = "auto",
    email = "",
  }
  local init_chunk, lerr = loadfile(PLUGIN_DIR .. "/init.lua")
  assert(init_chunk, "loadfile init.lua 失败: " .. tostring(lerr))
  init_chunk()

  assert_eq(#mock.requests, 0, "空地址不应发起 HTTP 请求")
  assert_eq(#mock.alerts, 0, "空地址不应触发离线告警")
  assert_eq(mock.activities["main"].last_view.compact.trailing.content, "待配置")

  local unload_fns = mock.events["unload"]
  for _, fn in ipairs(unload_fns) do fn() end
end)

print("ALL TESTS PASSED (" .. tostring(passed) .. " cases)")
'''


def main():
    lib = load_luajit()
    L = lib.luaL_newstate()
    if not L:
        raise RuntimeError("luaL_newstate 返回空指针")
    try:
        lib.luaL_openlibs(L)
        lib.lua_pushstring(L, PLUGIN_DIR.replace("\\", "/").encode("utf-8"))
        lib.lua_setfield(L, LUA_GLOBALSINDEX, b"PLUGIN_DIR")
        lib.lua_pushstring(L, SDK_LUA_DIR.replace("\\", "/").encode("utf-8"))
        lib.lua_setfield(L, LUA_GLOBALSINDEX, b"SDK_LUA_DIR")
        run_lua(lib, L, LUA_HARNESS, "LuaJIT 2.1 测试套件")
    finally:
        lib.lua_close(L)


if __name__ == "__main__":
    main()
