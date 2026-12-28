--[=[
==IslandPlugin==
@id sub2api-monitor
@name Sub2API 监控
@version 0.2.1
@api 1
@min_host 0.4.15
@author NodeLane User
@description 监控 Sub2API 中转服务在线状态（防停电/NGINX 异常）、主力号 5h/7d 被动缓存额度与个人/全站今日消费占比
@icon Cloud
@tags AI 效率 系统
==/IslandPlugin==
==Settings==
poll_interval = { type = "slider", label = "检测间隔", description = "每隔多少秒自动检测一次（降低频率可减轻服务器负担，急用可随时手动刷新）", default = 300, min = 60, max = 3600, step = 30, unit = "秒" }
timeout_sec = { type = "slider", label = "请求超时", default = 12, min = 5, max = 30, step = 1, unit = "秒" }
fail_threshold = { type = "slider", label = "离线告警阈值", description = "连续失败多少次后触发停电/离线告警", default = 2, min = 1, max = 5, step = 1, unit = "次" }
focus_account_id = { type = "number", label = "关注账号 ID", description = "填写账号管理中的数字 ID；填 0 自动选择首个启用中的 OAuth 账号", default = 0, min = 0, max = 999999, step = 1 }
window_warn_percent = { type = "slider", label = "5h/7d 额度预警阈值", description = "主力号 5h 或 7d 已用占比达到该值时提醒，设为 0 关闭", default = 85, min = 0, max = 95, step = 5, unit = "%" }
low_balance_usd = { type = "number", label = "低余额预警阈值", description = "个人余额低于该金额时提醒，设为 0 关闭", default = 10, min = 0, max = 100000, step = 1, unit = "USD" }
compact_metric = { type = "select", label = "收起态显示指标", default = "window", options = [{ value = "window", label = "主力号 5h/7d" }, { value = "today_share", label = "今日个人/全站" }, { value = "balance", label = "个人余额" }, { value = "accounts", label = "上游账号数" }] }
connection = { type = "custom", label = "服务连接", default = { base_url = "", auth_mode = "email_password", proxy_mode = "auto", email = "" } }
==/Settings==
==Channels==
status = { kind = "activity", label = "服务与额度状态", resident = "always" }
outage = { kind = "alert", label = "服务异常 / 停电告警", level = "prominent", sound = "default" }
recovered = { kind = "alert", label = "服务恢复通知", level = "banner", sound = "builtin:clear" }
account_error = { kind = "alert", label = "主力账号异常告警", level = "prominent", sound = "default" }
window_quota = { kind = "alert", label = "5h / 7d 额度预警", level = "banner", sound = "default" }
quota = { kind = "alert", label = "低额度预警", level = "banner", sound = "default" }
==/Channels==
==Commands==
refresh = { label = "立即刷新状态与额度", description = "手动触发一次健康检测与额度同步" }
==/Commands==
]=]

local api = require "api"
local view = require "view"
local prefs = require "prefs"

local state = {
  loading = false,
  configured = false,
  auth_mode = "email_password",
  health = nil,
  is_down = false,
  down_since = nil,
  consecutive_failures = 0,
  last_warning = nil,
  warnings = {},
  quota_alerted = false,
  focus_account_bad = false,
  warned_5h = false,
  warned_7d = false,
  auth_error = nil,
  personal = nil,
  personal_usage = nil,
  admin_stats = nil,
  accounts = nil,
  focus_account = nil,
  focus_missing_id = nil,
  last_success_at = nil,
  last_test_ok = nil,
  last_test_message = nil,
  page = 1,
}

local auth_cache = {}
local poll_handle = nil
local active_cancel = nil
local last_connection_key = nil
local last_poll_interval = nil
local last_focus_account_id = nil
local act = nil
local pref_session = nil

local function read_secret(slot)
  if type(slot) ~= "string" or slot == "" then
    return ""
  end
  local ok, val = pcall(island.secrets.get, slot)
  if ok and type(val) == "string" then
    return val
  end
  return ""
end

local function read_connection_cfg()
  local conn = type(island.settings.connection) == "table" and island.settings.connection or {}
  local timeout_sec = tonumber(island.settings.timeout_sec) or 12
  local auth_mode = conn.auth_mode == "admin_key" and "admin_key" or "email_password"
  local proxy_mode = (conn.proxy_mode == "direct" or conn.proxy_mode == "system") and conn.proxy_mode or "auto"
  return {
    base_url = conn.base_url or "",
    auth_mode = auth_mode,
    proxy_mode = proxy_mode,
    focus_account_id = math.max(0, math.floor(tonumber(island.settings.focus_account_id) or 0)),
    email = conn.email or "",
    password = read_secret(conn.password),
    admin_key = read_secret(conn.admin_key),
    timeout_ms = math.floor(timeout_sec * 1000),
    password_slot = type(conn.password) == "string" and conn.password or "",
    admin_key_slot = type(conn.admin_key) == "string" and conn.admin_key or "",
  }
end

local function connection_signature(cfg)
  return table.concat({
    tostring(cfg.base_url),
    tostring(cfg.auth_mode),
    tostring(cfg.proxy_mode),
    tostring(cfg.email),
    tostring(cfg.password_slot),
    tostring(cfg.admin_key_slot),
  }, "\0")
end

local function emit_alert(kind, payload)
  pcall(island.alert, {
    id = kind,
    channel = kind,
    view = view.build_alert_view(kind, payload),
  })
end

local function notify_ui()
  if act then
    act:set { tick = (act.state.tick or 0) + 1 }
  end
  if pref_session and pref_session.is_open and pref_session:is_open() then
    pcall(function() pref_session:set {} end)
  end
end

local function handle_fetch_result(res)
  active_cancel = nil
  state.loading = false
  state.configured = res.configured == true
  state.auth_mode = res.auth_mode or state.auth_mode

  local now_ts = os.time()
  if not res.healthy then
    state.consecutive_failures = state.consecutive_failures + 1
    local threshold = math.max(1, math.floor(tonumber(island.settings.fail_threshold) or 2))
    if not state.is_down and state.consecutive_failures < threshold then
      -- 单次偶发抖动未达阈值：保留上次正常状态与数据，仅记录波动提示，不误切离线红屏
      state.last_warning = res.health and res.health.reason or "网络波动"
      island.log.warn("Sub2API 探测波动（未达离线阈值）:", state.last_warning,
        string.format("(%d/%d)", state.consecutive_failures, threshold))
      notify_ui()
      return
    end
    state.health = res.health
    state.last_warning = nil
    if not state.is_down then
      state.is_down = true
      state.down_since = now_ts
      emit_alert("outage", res.health)
      island.log.warn("Sub2API 离线:", res.health and res.health.reason or "未知原因")
    end
    notify_ui()
    return
  end

  -- 健康恢复判定
  local was_down = state.is_down
  local down_seconds = (was_down and state.down_since) and math.max(0, now_ts - state.down_since) or 0
  state.health = res.health
  state.consecutive_failures = 0
  state.last_warning = nil
  state.is_down = false
  state.down_since = nil
  state.warnings = type(res.warnings) == "table" and res.warnings or {}
  if #state.warnings > 0 then
    island.log.warn("Sub2API 部分接口警告:", table.concat(state.warnings, " | "))
  end
  if was_down then
    emit_alert("recovered", {
      latency_ms = res.health and res.health.latency_ms or 0,
      down_seconds = down_seconds,
    })
    island.log.info("Sub2API 已恢复在线，离线时长秒数:", down_seconds)
  end

  state.auth_error = res.auth_error
  if res.configured and not res.auth_error then
    if res.personal ~= nil then state.personal = res.personal end
    if res.personal_usage ~= nil then state.personal_usage = res.personal_usage end
    if res.admin_stats ~= nil then state.admin_stats = res.admin_stats end
    if res.accounts ~= nil then
      state.accounts = res.accounts
      state.focus_account = res.focus_account
      state.focus_missing_id = res.focus_missing_id
    end
    state.last_success_at = now_ts

    -- 主力账号异常 / 限流告警跳变判定
    local focus = res.focus_account
    if focus then
      local bad = focus.status_key ~= "normal"
      if bad then
        if not state.focus_account_bad then
          state.focus_account_bad = true
          local status_label = (focus.status_key == "error" and "错误")
            or (focus.status_key == "warning" and "限流")
            or (focus.status_key == "paused" and "暂停")
            or (focus.status_key == "disabled" and "停用")
            or "异常"
          emit_alert("account_error", {
            name = focus.name,
            status_label = status_label,
            error_message = focus.error_message,
          })
          island.log.warn("Sub2API 主力账号异常:", tostring(focus.id), status_label)
        end
      else
        state.focus_account_bad = false
      end

      -- 主力号 5h / 7d 窗口额度预警（各自独立防抖）
      local win_thr = tonumber(island.settings.window_warn_percent) or 85
      if win_thr > 0 then
        local function check_win(win_data, flag_key, label)
          if not win_data then return end
          if win_data.used_percent >= win_thr then
            if not state[flag_key] then
              state[flag_key] = true
              emit_alert("window_quota", {
                window_label = label,
                used_percent = win_data.used_percent,
                remaining_percent = win_data.remaining_percent,
                remaining_seconds = win_data.remaining_seconds,
              })
            end
          else
            state[flag_key] = false
          end
        end
        check_win(focus.five_hour, "warned_5h", "5h")
        check_win(focus.seven_day, "warned_7d", "7d")
      end
    end

    -- 低余额预警跳变判定
    local low_thr = tonumber(island.settings.low_balance_usd) or 0
    if low_thr > 0 and type(res.personal) == "table" and type(res.personal.balance) == "number" then
      if res.personal.balance < low_thr then
        if not state.quota_alerted then
          state.quota_alerted = true
          emit_alert("quota", {
            balance = res.personal.balance,
            threshold = low_thr,
          })
        end
      else
        state.quota_alerted = false
      end
    end
  end

  notify_ui()
end

local function refresh_now()
  if active_cancel then
    pcall(active_cancel)
    active_cancel = nil
  end
  local cfg = read_connection_cfg()
  state.auth_mode = cfg.auth_mode
  local trimmed_url = type(cfg.base_url) == "string" and cfg.base_url:gsub("^%s+", ""):gsub("%s+$", "") or ""
  if trimmed_url == "" then
    state.loading = false
    state.configured = false
    state.health = nil
    state.is_down = false
    state.down_since = nil
    state.consecutive_failures = 0
    state.last_warning = nil
    state.auth_error = nil
    notify_ui()
    return
  end
  state.loading = true
  notify_ui()
  active_cancel = api.fetch_metrics(cfg, auth_cache, handle_fetch_result)
end

local function schedule_polling()
  if poll_handle then
    poll_handle:cancel()
    poll_handle = nil
  end
  local sec = tonumber(island.settings.poll_interval) or 300
  if sec < 60 then sec = 60 end
  last_poll_interval = sec
  poll_handle = island.every(math.floor(sec * 1000), refresh_now)
end

local handlers = {
  on_refresh = refresh_now,
  on_open_settings = function()
    island.open_settings()
  end,
  on_page = function(page)
    state.page = page
    notify_ui()
  end,
}

act = island.activity {
  id = "main",
  channel = "status",
  priority = 50,
  state = { tick = 0 },
  view = function()
    return view.build_activity_view(state, island.settings, handlers)
  end,
}

island.commands {
  refresh = function()
    refresh_now()
  end,
}

island.preview(function(request)
  return view.build_preview(request, state, island.settings)
end)

local base_mount = prefs.create_mount(
  state,
  function()
    local sec = tonumber(island.settings.timeout_sec) or 12
    return math.floor(sec * 1000)
  end,
  refresh_now
)

island.preferences {
  mount = function(ctx)
    pref_session = ctx.session
    return base_mount(ctx)
  end,
}

local initial_cfg = read_connection_cfg()
last_connection_key = connection_signature(initial_cfg)
last_focus_account_id = initial_cfg.focus_account_id

island.on("settings", function()
  local new_cfg = read_connection_cfg()
  local new_key = connection_signature(new_cfg)
  local new_interval = tonumber(island.settings.poll_interval) or 300
  if new_interval < 60 then new_interval = 60 end

  if new_interval ~= last_poll_interval then
    schedule_polling()
  end

  if new_key ~= last_connection_key then
    last_connection_key = new_key
    last_focus_account_id = new_cfg.focus_account_id
    auth_cache = {}
    state.auth_error = nil
    state.quota_alerted = false
    state.focus_account_bad = false
    state.warned_5h = false
    state.warned_7d = false
    state.personal = nil
    state.personal_usage = nil
    state.admin_stats = nil
    state.accounts = nil
    state.focus_account = nil
    state.focus_missing_id = nil
    state.warnings = {}
    refresh_now()
  elseif new_cfg.focus_account_id ~= last_focus_account_id then
    last_focus_account_id = new_cfg.focus_account_id
    state.focus_account_bad = false
    state.warned_5h = false
    state.warned_7d = false
    state.focus_account = nil
    state.focus_missing_id = nil
    refresh_now()
  else
    notify_ui()
  end
end)

island.on("unload", function()
  if poll_handle then
    poll_handle:cancel()
    poll_handle = nil
  end
  if active_cancel then
    pcall(active_cancel)
    active_cancel = nil
  end
  auth_cache = {}
  pref_session = nil
end)

schedule_polling()
refresh_now()
