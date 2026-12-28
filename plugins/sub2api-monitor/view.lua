-- Sub2API 监控插件声明式桌面 View 与预览构建模块
-- 仅使用 island.d.lua 中合法的语义图标与自适应颜色引用

local M = {}

local function fmt_usd(v, compact)
  local n = tonumber(v) or 0
  if compact then
    if n >= 1000 then
      return string.format("$%.2fK", n / 1000)
    elseif n >= 100 then
      return string.format("$%.2f", n)
    end
  end
  if n == 0 then
    return "$0.00"
  elseif math.abs(n) < 0.01 then
    return string.format("$%.4f", n)
  elseif math.abs(n) < 10000 then
    return string.format("$%.2f", n)
  else
    return string.format("$%.2fK", n / 1000)
  end
end

local function fmt_tokens(v)
  local n = tonumber(v) or 0
  if n >= 1e9 then
    return string.format("%.2fB", n / 1e9)
  elseif n >= 1e6 then
    return string.format("%.1fM", n / 1e6)
  elseif n >= 1e3 then
    return string.format("%.1fK", n / 1e3)
  end
  return string.format("%.0f", n)
end

local function fmt_count(v)
  local n = math.floor(tonumber(v) or 0)
  if n >= 1e6 then
    return string.format("%.1fM", n / 1e6)
  elseif n >= 1e4 then
    return string.format("%.1fK", n / 1e3)
  end
  return tostring(n)
end

local function fmt_duration(sec)
  local s = math.max(0, math.floor(tonumber(sec) or 0))
  if s < 60 then
    return string.format("%d 秒", s)
  elseif s < 3600 then
    return string.format("%d 分 %d 秒", math.floor(s / 60), s % 60)
  else
    local h = math.floor(s / 3600)
    local m = math.floor((s % 3600) / 60)
    return string.format("%d 小时 %d 分", h, m)
  end
end

local function fmt_time(ts)
  if type(ts) ~= "number" or ts <= 0 then
    return "尚未同步"
  end
  return os.date("%H:%M:%S", ts)
end

local function platform_badge(platform)
  local p = tostring(platform or ""):lower()
  if p:find("anthropic", 1, true) or p:find("claude", 1, true) then
    return "CLD"
  elseif p:find("openai", 1, true) or p:find("gpt", 1, true) then
    return "OAI"
  elseif p:find("gemini", 1, true) or p:find("google", 1, true) then
    return "GEM"
  elseif p:find("antigravity", 1, true) then
    return "AGY"
  elseif p:find("grok", 1, true) then
    return "GRK"
  end
  local short = p:sub(1, 3):upper()
  return short ~= "" and short or "API"
end

local function status_badge_info(status_key, raw_status, C)
  if status_key == "normal" then
    return "正常", C.positive
  elseif status_key == "error" then
    return "错误", C.destructive
  elseif status_key == "warning" then
    return "限流", C.warning
  elseif status_key == "paused" then
    return "暂停", C.text.secondary
  elseif status_key == "disabled" then
    return "停用", C.text.tertiary
  end
  return tostring(raw_status or "未知"), C.text.secondary
end

local function is_low_balance(state, settings)
  local threshold = tonumber(settings.low_balance_usd) or 0
  if threshold <= 0 then
    return false
  end
  local p = state.personal
  if type(p) ~= "table" or p.mode == "admin_key_only" or type(p.balance) ~= "number" then
    return false
  end
  return p.balance < threshold
end

local function resolve_visual_status(state, settings, C)
  if state.is_down or (state.health and state.health.ok == false) then
    return "Error", C.destructive, "down"
  end
  if state.auth_error then
    return "Warning", C.warning, "auth"
  end
  if not state.configured then
    if state.health and state.health.ok then
      return "Cloud", C.positive, "unconfigured"
    end
    return "Cloud", C.text.secondary, "unconfigured"
  end
  if is_low_balance(state, settings) then
    return "Warning", C.warning, "low_balance"
  end
  local stats = state.admin_stats
  if stats and (tonumber(stats.error_accounts) or 0) > 0 then
    return "Warning", C.warning, "account_error"
  end
  if state.health and state.health.ok then
    return "Check", C.positive, "ok"
  end
  return "Cloud", C.text.secondary, "init"
end

local function compact_metric_text(state, settings)
  if state.is_down or (state.health and state.health.ok == false) then
    return (state.health and state.health.short_label) or "离线"
  end
  if state.auth_error then
    return "认证失效"
  end
  if not state.configured then
    if state.health and state.health.ok then
      return "在线 · 待配置"
    end
    return "待配置"
  end
  if not state.health then
    return "检测中"
  end

  local metric = settings.compact_metric or "balance"
  if metric == "today_cost" and state.admin_stats then
    return "今日 " .. fmt_usd(state.admin_stats.today_actual_cost, true)
  elseif metric == "accounts" and state.admin_stats then
    return string.format("账号 %d/%d",
      math.floor(state.admin_stats.normal_accounts or 0),
      math.floor(state.admin_stats.total_accounts or 0))
  end

  -- 默认展示个人余额；若当前是 admin_key 模式则回退全站今日消费或账号数
  if state.personal and type(state.personal.balance) == "number" then
    return fmt_usd(state.personal.balance, true)
  elseif state.admin_stats then
    return "今日 " .. fmt_usd(state.admin_stats.today_actual_cost, true)
  end
  return "在线"
end

local function compact_vertical_text(state, settings)
  if state.is_down or (state.health and state.health.ok == false) then
    return "离线"
  end
  if state.auth_error then
    return "认证"
  end
  if not state.configured then
    return "待配"
  end
  if state.personal and type(state.personal.balance) == "number" then
    local b = state.personal.balance
    if b >= 1000 then
      return string.format("$%.0fk", b / 1000)
    end
    return string.format("$%.0f", b)
  end
  if state.admin_stats then
    return string.format("%d/%d",
      math.floor(state.admin_stats.normal_accounts or 0),
      math.floor(state.admin_stats.total_accounts or 0))
  end
  return "OK"
end

local function build_personal_page(ui, C, state, settings)
  local p = state.personal
  local u = state.personal_usage
  if type(p) == "table" and p.mode == "admin_key_only" then
    return ui.vstack {
      key = "page-personal",
      spacing = 8,
      ui.hstack {
        spacing = 6,
        ui.symbol("Info", { color = C.text.secondary }),
        ui.text("当前为管理员 API Key 模式", { style = "subtitle" }),
      },
      ui.text("管理员密钥仅用于拉取全站总览与上游账号池。如需同时查看个人余额，请在设置中切换为「邮箱 + 密码」。", {
        style = "caption",
        color = C.text.secondary,
        lines = 3,
      }),
      ui.text("提示：向下滚动或切到第 2 页查看全站数据。", {
        style = "caption",
        color = C.text.tertiary,
      }),
    }
  end

  if type(p) ~= "table" then
    return ui.vstack {
      key = "page-personal",
      spacing = 6,
      ui.text("个人额度", { style = "title" }),
      ui.text(state.loading and "正在获取个人账户数据…" or "暂无个人额度数据", {
        style = "caption",
        color = C.text.secondary,
      }),
    }
  end

  local low = is_low_balance(state, settings)
  local bal_color = low and C.warning or C.text.primary
  local today_actual = u and u.today_actual_cost or 0
  local today_std = u and u.today_cost or 0
  local total_actual = u and u.total_actual_cost or 0
  local total_std = u and u.total_cost or 0
  local today_req = u and u.today_requests or 0
  local total_req = u and u.total_requests or 0
  local today_tok = u and u.today_tokens or 0
  local total_tok = u and u.total_tokens or 0

  return ui.vstack {
    key = "page-personal",
    spacing = 8,
    ui.hstack {
      spacing = 8,
      align = "center",
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("个人可用余额", { style = "caption", color = C.text.secondary }),
        ui.text(fmt_usd(p.balance), {
          key = "personal-balance",
          style = "kpi",
          color = bal_color,
          transition = "numeric",
        }),
      },
      ui.vstack {
        spacing = 2,
        align = "end",
        ui.zstack {
          surface = low and "warning" or "positive",
          padding = { x = 6, y = 2 },
          ui.text(low and "低于预警线" or "个人额度", { style = "caption" }),
        },
        ui.text(string.format("冻结 %s · RPM %s", fmt_usd(p.frozen_balance), fmt_count(p.rpm_limit)), {
          style = "caption",
          color = C.text.tertiary,
        }),
      },
    },
    ui.hstack {
      spacing = 12,
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("今日消费 (实/标)", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_usd(today_actual) .. " / " .. fmt_usd(today_std), { style = "metric" }),
      },
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("累计消费 (实/标)", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_usd(total_actual) .. " / " .. fmt_usd(total_std), { style = "metric" }),
      },
    },
    ui.hstack {
      spacing = 12,
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("今日请求 / Token", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_count(today_req) .. " · " .. fmt_tokens(today_tok), { style = "metric" }),
      },
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("累计请求 / Token", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_count(total_req) .. " · " .. fmt_tokens(total_tok), { style = "metric" }),
      },
    },
  }
end

local function build_admin_page(ui, C, state)
  local s = state.admin_stats
  if not s then
    return ui.vstack {
      key = "page-admin",
      spacing = 6,
      ui.text("全站总览", { style = "title" }),
      ui.text("暂无全站统计数据（当前账号可能无管理员权限）", {
        style = "caption",
        color = C.text.secondary,
        lines = 2,
      }),
    }
  end

  local err_count = math.floor(s.error_accounts or 0)
  local avg_sec = (tonumber(s.average_duration_ms) or 0) / 1000

  return ui.vstack {
    key = "page-admin",
    spacing = 8,
    ui.hstack {
      spacing = 8,
      align = "center",
      ui.text("全站总览", { style = "subtitle", frame = { w = "fill" } }),
      ui.zstack {
        surface = err_count > 0 and "warning" or "positive",
        padding = { x = 6, y = 2 },
        ui.text(string.format("正常 %d / 错误 %d / 总 %d",
          math.floor(s.normal_accounts or 0),
          err_count,
          math.floor(s.total_accounts or 0)), { style = "caption" }),
      },
    },
    ui.hstack {
      spacing = 12,
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("今日全站消费", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_usd(s.today_actual_cost), { style = "metric" }),
        ui.text("标准 " .. fmt_usd(s.today_cost), { style = "caption", color = C.text.secondary }),
      },
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("累计全站消费", { style = "caption", color = C.text.tertiary }),
        ui.text(fmt_usd(s.total_actual_cost), { style = "metric" }),
        ui.text("标准 " .. fmt_usd(s.total_cost, true), { style = "caption", color = C.text.secondary }),
      },
      ui.vstack {
        spacing = 2,
        frame = { w = "fill" },
        ui.text("API 密钥 / 活跃", { style = "caption", color = C.text.tertiary }),
        ui.text(string.format("%d/%d",
          math.floor(s.active_api_keys or 0),
          math.floor(s.total_api_keys or 0)), { style = "metric" }),
        ui.text(string.format("%d 活跃用户", math.floor(s.active_users or 0)), { style = "caption", color = C.text.secondary }),
      },
    },
    ui.hstack {
      spacing = 12,
      ui.text(string.format("总 Token %s · 总请求 %s", fmt_tokens(s.total_tokens), fmt_count(s.total_requests)), {
        style = "caption",
        color = C.text.secondary,
        frame = { w = "fill" },
      }),
      ui.text(string.format("%d RPM · 均响 %.1fs", math.floor(s.rpm or 0), avg_sec), {
        style = "caption",
        color = C.text.tertiary,
      }),
    },
  }
end

local function build_accounts_page(ui, C, state)
  local acc = state.accounts
  if not acc or not acc.items or #acc.items == 0 then
    return ui.vstack {
      key = "page-accounts",
      spacing = 6,
      ui.text("上游账号池", { style = "title" }),
      ui.text("暂无上游账号数据", { style = "caption", color = C.text.secondary }),
    }
  end

  local rows = {
    key = "page-accounts",
    spacing = 5,
    ui.hstack {
      spacing = 6,
      ui.text("上游账号池（异常优先）", { style = "subtitle", frame = { w = "fill" } }),
      ui.text(string.format("共 %d · 正常 %d · 错误 %d",
        math.floor(acc.total or #acc.items),
        math.floor(acc.normal or 0),
        math.floor(acc.error or 0)), {
        style = "caption",
        color = C.text.tertiary,
      }),
    },
  }

  local max_rows = math.min(#acc.items, 4)
  for i = 1, max_rows do
    local item = acc.items[i]
    local badge_text, badge_color = status_badge_info(item.status_key, item.status, C)
    local detail = item.window ~= "" and item.window or (item.account_type ~= "" and item.account_type or "-")
    rows[#rows + 1] = ui.hstack {
      key = "acc-" .. tostring(item.id or i),
      spacing = 6,
      align = "center",
      ui.zstack {
        surface = "neutral",
        padding = { x = 5, y = 1 },
        ui.text(platform_badge(item.platform), { style = "caption" }),
      },
      ui.text(item.name, {
        style = "label",
        frame = { w = "fill", min_w = 60 },
        truncate = "tail",
      }),
      ui.text(detail, {
        style = "caption",
        color = C.text.secondary,
        truncate = "tail",
        frame = { max_w = 136 },
      }),
      ui.text(badge_text, {
        style = "caption",
        color = badge_color,
        shrink = false,
      }),
    }
  end

  return ui.vstack(rows)
end

local function build_outage_body(ui, C, state)
  local h = state.health or {}
  local down_for = state.down_since and (os.time() - state.down_since) or 0
  local children = {
    spacing = 8,
    ui.zstack {
      surface = "destructive",
      padding = { x = 10, y = 8 },
      ui.vstack {
        spacing = 4,
        ui.hstack {
          spacing = 6,
          ui.symbol("Error"),
          ui.text(h.reason or "服务不可用（疑似停电）", { style = "subtitle" }),
        },
        ui.text(string.format("持续离线：%s · 开始于 %s", fmt_duration(down_for), fmt_time(state.down_since)), {
          style = "caption",
        }),
      },
    },
  }

  -- 显示上次成功同步的缓存数据，避免离线期间看不到参考额度
  local cache_parts = {}
  if state.personal and type(state.personal.balance) == "number" then
    cache_parts[#cache_parts + 1] = "上次余额 " .. fmt_usd(state.personal.balance)
  end
  if state.admin_stats then
    cache_parts[#cache_parts + 1] = string.format("账号 %d/%d",
      math.floor(state.admin_stats.normal_accounts or 0),
      math.floor(state.admin_stats.total_accounts or 0))
  end
  if #cache_parts > 0 then
    children[#children + 1] = ui.text(
      "缓存数据（" .. fmt_time(state.last_success_at) .. "）：" .. table.concat(cache_parts, " · "),
      { style = "caption", color = C.text.secondary }
    )
  end

  if h.detail and h.detail ~= "" then
    local route_label = h.route == "direct" and "直连" or (h.route == "system" and "系统代理" or nil)
    local suffix = {}
    if type(h.latency_ms) == "number" then
      suffix[#suffix + 1] = string.format("%dms", math.floor(h.latency_ms))
    end
    if route_label then
      suffix[#suffix + 1] = route_label
    end
    local diag = "诊断：" .. tostring(h.detail)
    if #suffix > 0 then
      diag = diag .. "（" .. table.concat(suffix, " · ") .. "）"
    end
    children[#children + 1] = ui.text(diag, {
      style = "caption",
      color = C.text.tertiary,
      truncate = "tail",
    })
  end

  return ui.vstack(children)
end

local function build_header_subtitle(state)
  local parts = {}
  if state.is_down then
    parts[#parts + 1] = (state.health and state.health.short_label) or "离线"
  elseif state.consecutive_failures and state.consecutive_failures > 0 then
    parts[#parts + 1] = string.format("在线 · 刚有 %d 次波动", math.floor(state.consecutive_failures))
  elseif state.health and state.health.ok then
    local route_label = state.health.route == "direct" and "直连" or (state.health.route == "system" and "代理" or nil)
    if route_label then
      parts[#parts + 1] = string.format("在线 %dms (%s)", math.floor(state.health.latency_ms or 0), route_label)
    else
      parts[#parts + 1] = string.format("在线 %dms", math.floor(state.health.latency_ms or 0))
    end
  else
    parts[#parts + 1] = "待检测"
  end
  if state.last_success_at then
    parts[#parts + 1] = "更新 " .. fmt_time(state.last_success_at)
  end
  return table.concat(parts, " · ")
end

--- 构建 Activity 的完整 View（Compact / Minimal / Expanded）
function M.build_activity_view(state, settings, handlers)
  local ui = island.ui
  local C = ui.color
  local sym_name, sym_color, mode_tag = resolve_visual_status(state, settings, C)
  local icon = ui.symbol(sym_name, { key = "status-icon", color = sym_color, shrink = false })
  local metric_str = compact_metric_text(state, settings)
  local metric_color = (mode_tag == "down" and C.destructive)
    or ((mode_tag == "auth" or mode_tag == "low_balance") and C.warning)
    or C.text.primary

  local compact = {
    leading = icon,
    trailing = ui.text(metric_str, {
      key = "compact-metric",
      style = "metric",
      color = metric_color,
      transition = mode_tag == "ok" and "numeric" or "fade",
    }),
    vertical = ui.vstack {
      spacing = 4,
      align = "center",
      ui.symbol(sym_name, { key = "status-icon-v", color = sym_color }),
      ui.text(compact_vertical_text(state, settings), {
        key = "compact-metric-v",
        style = "caption",
        color = metric_color,
      }),
    },
  }

  local refresh_btn = ui.button(
    ui.symbol("Refresh", { color = C.text.primary }),
    handlers.on_refresh,
    {
      key = "btn-refresh",
      accessible_name = "立即刷新",
      loading = state.loading == true,
      frame = { w = 30, h = 30 },
    }
  )
  local settings_btn = ui.button(
    ui.symbol("Settings", { color = C.text.primary }),
    handlers.on_open_settings,
    {
      key = "btn-settings",
      accessible_name = "打开设置",
      frame = { w = 30, h = 30 },
    }
  )

  local bottom
  if state.is_down or (state.health and state.health.ok == false) then
    bottom = build_outage_body(ui, C, state)
  elseif state.auth_error then
    bottom = ui.vstack {
      spacing = 8,
      ui.zstack {
        surface = "warning",
        padding = { x = 10, y = 8 },
        ui.vstack {
          spacing = 4,
          ui.text("认证失败", { style = "subtitle" }),
          ui.text(tostring(state.auth_error), { style = "caption", lines = 2 }),
        },
      },
      ui.button(ui.text("前往设置更新凭据"), handlers.on_open_settings, {
        key = "btn-fix-auth",
        frame = { w = 160, h = 32 },
      }),
    }
  elseif not state.configured then
    local unconf_title = (state.health and state.health.ok)
      and "服务当前在线，尚未配置账号或管理员密钥。"
      or "尚未配置 Sub2API 服务地址与凭据。"
    bottom = ui.vstack {
      spacing = 8,
      ui.text(unconf_title, {
        style = "subtitle",
        lines = 2,
      }),
      ui.text("支持「邮箱 + 密码」（个人 + 全站数据）或「管理员 API Key」（全站与账号池）。", {
        style = "caption",
        color = C.text.secondary,
        lines = 2,
      }),
      ui.button(ui.text("立即配置"), handlers.on_open_settings, {
        key = "btn-setup",
        frame = { w = 112, h = 32 },
      }),
    }
  else
    local page = state.page or 1
    if page < 1 then page = 1 elseif page > 3 then page = 3 end
    bottom = ui.pager {
      key = "sub2api-pages",
      initial_page = page,
      on_change = handlers.on_page,
      build_personal_page(ui, C, state, settings),
      build_admin_page(ui, C, state),
      build_accounts_page(ui, C, state),
    }
  end

  local accent = (mode_tag == "down" and C.destructive)
    or ((mode_tag == "auth" or mode_tag == "low_balance" or mode_tag == "account_error") and C.warning)
    or C.positive

  return {
    accent = accent,
    compact = compact,
    minimal = ui.symbol(sym_name, { key = "minimal-icon", color = sym_color }),
    expanded = {
      size = { tier = "l", w = 440, h = 236 },
      leading = ui.symbol(sym_name, { key = "exp-icon", color = sym_color }),
      center = ui.vstack {
        spacing = 2,
        ui.text("Sub2API 监控", { style = "title" }),
        ui.text(build_header_subtitle(state), {
          style = "caption",
          color = C.text.secondary,
        }),
      },
      trailing = ui.hstack {
        spacing = 6,
        refresh_btn,
        settings_btn,
      },
      bottom = bottom,
    },
  }
end

--- 构建提醒 Alert 视图（必须同时提供有内容的 Compact 和 Expanded）
function M.build_alert_view(kind, payload)
  local ui = island.ui
  local C = ui.color
  payload = payload or {}

  if kind == "outage" then
    local reason = payload.reason or "无法访问服务（疑似停电）"
    local short_label = payload.short_label or "服务离线"
    return {
      accent = C.destructive,
      compact = {
        leading = ui.symbol("Error", { color = C.destructive }),
        trailing = ui.text("Sub2API " .. short_label, { color = C.destructive }),
      },
      expanded = {
        size = "m",
        leading = ui.symbol("Error", { color = C.destructive }),
        center = ui.text("Sub2API 服务异常", { style = "title" }),
        bottom = ui.text(reason, { style = "subtitle", color = C.text.secondary, lines = 2 }),
      },
    }
  elseif kind == "recovered" then
    local dur = fmt_duration(payload.down_seconds or 0)
    local lat = math.floor(payload.latency_ms or 0)
    return {
      accent = C.positive,
      compact = {
        leading = ui.symbol("Check", { color = C.positive }),
        trailing = ui.text("Sub2API 已恢复", { color = C.positive }),
      },
      expanded = {
        size = "s",
        leading = ui.symbol("Check", { color = C.positive }),
        center = ui.text("Sub2API 已恢复在线", { style = "title" }),
        trailing = ui.text(string.format("%dms · 离线 %s", lat, dur), {
          style = "caption",
          color = C.text.secondary,
        }),
      },
    }
  else -- quota
    local bal = fmt_usd(payload.balance or 0)
    local thr = fmt_usd(payload.threshold or 0)
    return {
      accent = C.warning,
      compact = {
        leading = ui.symbol("Warning", { color = C.warning }),
        trailing = ui.text("余额 " .. bal, { color = C.warning }),
      },
      expanded = {
        size = "s",
        leading = ui.symbol("Warning", { color = C.warning }),
        center = ui.text("Sub2API 余额不足", { style = "title" }),
        trailing = ui.text(bal .. " < " .. thr, { style = "metric", color = C.warning }),
      },
    }
  end
end

--- 构建偏好设置卡片预览
function M.build_preview(request, state, settings)
  if type(request) ~= "table" then
    return nil
  end
  if request.kind == "activity" and request.channel == "status" then
    local view = M.build_activity_view(state, settings, {
      on_refresh = function() end,
      on_open_settings = function() end,
      on_page = function() end,
    })
    return { view = view, accent = view.accent }
  elseif request.kind == "alert" then
    if request.channel == "outage" then
      local view = M.build_alert_view("outage", {
        reason = "HTTP 502（疑似停电 / NGINX 后端离线）",
        short_label = "停电 502",
      })
      return { view = view, accent = view.accent }
    elseif request.channel == "recovered" then
      local view = M.build_alert_view("recovered", {
        latency_ms = 86,
        down_seconds = 320,
      })
      return { view = view, accent = view.accent }
    elseif request.channel == "quota" then
      local view = M.build_alert_view("quota", {
        balance = 5.2,
        threshold = tonumber(settings.low_balance_usd) or 10,
      })
      return { view = view, accent = view.accent }
    end
  end
  return nil
end

M.fmt_usd = fmt_usd
M.fmt_tokens = fmt_tokens
M.fmt_duration = fmt_duration
M.fmt_time = fmt_time

return M
