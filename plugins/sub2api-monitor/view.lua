-- Sub2API 监控插件声明式桌面 View 与预览构建模块
-- v0.2.0：卡片式统一视觉设计（双 270° 仪表环 + 个人/全站占比进度条 + 进度环收起态）
-- 仅使用 island.d.lua 中合法的语义图标与自适应颜色引用，100% 数据来源为 Sub2API 只读接口

local M = {}

local function clamp01(v)
  local n = tonumber(v) or 0
  if n ~= n then return 0 end
  if n < 0 then return 0 end
  if n > 1 then return 1 end
  return n
end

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

local function fmt_reset_countdown(sec)
  if type(sec) ~= "number" then
    return "重置时间未知"
  end
  if sec <= 0 then
    return "已重置"
  end
  local s = math.floor(sec)
  if s >= 86400 then
    local d = math.floor(s / 86400)
    local h = math.floor((s % 86400) / 3600)
    return string.format("%dd %dh 后重置", d, h)
  elseif s >= 3600 then
    local h = math.floor(s / 3600)
    local m = math.floor((s % 3600) / 60)
    return string.format("%dh %dm 后重置", h, m)
  elseif s >= 60 then
    return string.format("%dm 后重置", math.floor(s / 60))
  end
  return "即将重置"
end

local function compact_week_countdown(window)
  if not window or not window.reset_at then
    return "—", false
  end
  local remaining = window.reset_at - os.time()
  if remaining <= 0 then
    return "已重置", true
  end
  local hours = math.floor(remaining / 3600)
  if hours >= 24 then
    return string.format("剩%dd%dh", math.floor(hours / 24), hours % 24), false
  elseif hours > 0 then
    return string.format("剩%dh", hours), false
  end
  return "剩<1h", false
end

-- 固定尺寸的数字笔画，不受系统字号或单行省略规则影响。
-- 数字各占 4 DIP 宽，百分号占 6 DIP 宽，统一 8 DIP 高。
local percent_glyphs = {
  ["0"] = {{1,0,3,0,4,1,4,7,3,8,1,8,0,7,0,1,1,0}},
  ["1"] = {{0,2,2,0,2,8}, {0,8,4,8}},
  ["2"] = {{0,1,1,0,3,0,4,1,4,3,0,7,0,8,4,8}},
  ["3"] = {{0,0,3,0,4,1,4,3,3,4,1,4}, {3,4,4,5,4,7,3,8,0,8}},
  ["4"] = {{3,0,0,5,0,6,4,6}, {3,3,3,8}},
  ["5"] = {{4,0,0,0,0,4,3,4,4,5,4,7,3,8,0,8}},
  ["6"] = {{4,0,2,0,0,2,0,7,1,8,3,8,4,7,4,5,3,4,0,4}},
  ["7"] = {{0,0,4,0,1,8}},
  ["8"] = {{1,0,3,0,4,1,4,3,3,4,1,4,0,3,0,1,1,0}, {1,4,0,5,0,7,1,8,3,8,4,7,4,5,3,4}},
  ["9"] = {{4,4,1,4,0,3,0,1,1,0,3,0,4,1,4,6,2,8,0,8}},
  ["%"] = {{0,8,6,0}, {1,0,2,1,1,2,0,1,1,0}, {5,6,6,7,5,8,4,7,5,6}},
  ["—"] = {{0,4,4,4}},
}

local function compact_percent_canvas(ui, color, remaining, key)
  local label = remaining and string.format("%.0f%%", remaining) or "—"
  local glyphs = remaining and {} or { label }
  if remaining then
    for glyph in label:gmatch(".") do glyphs[#glyphs + 1] = glyph end
  end
  local width = #glyphs * 4 + (#glyphs - 1) * 1.5 + (remaining and 2 or 0)
  local scale_x = math.min(1, 17 / width)
  return ui.canvas(width * scale_x + 2, 9, function(g)
    local x = 0
    for _, glyph in ipairs(glyphs) do
      for _, stroke in ipairs(percent_glyphs[glyph]) do
        local points = {}
        for i = 1, #stroke, 2 do
          points[#points + 1] = { 1 + scale_x * (x + stroke[i]), 1 + 0.875 * stroke[i + 1] }
        end
        g:path(points, { color = color, width = 1.15 })
      end
      x = x + 5.5
    end
  end, { key = key, transition = "none" })
end

local function fmt_time(ts)
  if type(ts) ~= "number" or ts <= 0 then
    return "尚未同步"
  end
  return os.date("%H:%M:%S", ts)
end

local function fmt_short_time(ts)
  if type(ts) ~= "number" or ts <= 0 then
    return "--:--"
  end
  return os.date("%H:%M", ts)
end

local function platform_label(platform, account_type)
  local p = tostring(platform or ""):lower()
  local code = "API"
  if p:find("openai", 1, true) or p:find("gpt", 1, true) then
    code = "OpenAI"
  elseif p:find("anthropic", 1, true) or p:find("claude", 1, true) then
    code = "Claude"
  elseif p:find("gemini", 1, true) or p:find("google", 1, true) then
    code = "Gemini"
  elseif p:find("antigravity", 1, true) then
    code = "Antigravity"
  elseif p:find("grok", 1, true) then
    code = "Grok"
  elseif p ~= "" then
    code = platform:sub(1, 8)
  end
  local t = tostring(account_type or ""):lower()
  if t == "oauth" then
    return code .. " OAuth"
  elseif t == "apikey" or t == "api_key" then
    return code .. " Key"
  end
  return code
end

local function status_badge_info(status_key, raw_status, C)
  if status_key == "normal" then
    return "正常", C.positive, "positive"
  elseif status_key == "error" then
    return "错误", C.destructive, "destructive"
  elseif status_key == "warning" then
    return "限流", C.warning, "warning"
  elseif status_key == "paused" then
    return "暂停", C.text.secondary, "neutral"
  elseif status_key == "disabled" then
    return "停用", C.text.tertiary, "neutral"
  end
  return tostring(raw_status or "未知"), C.text.secondary, "neutral"
end

local function quota_tone_and_color(used_percent, warn_threshold, C)
  local used = tonumber(used_percent) or 0
  local thr = tonumber(warn_threshold) or 85
  if thr > 0 and used >= thr then
    return "destructive", C.destructive
  end
  local amber = thr > 0 and math.max(50, thr - 15) or 70
  if used >= amber then
    return "warning", C.warning
  end
  return "positive", C.positive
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

local function compute_today_share(state)
  local pu = state.personal_usage
  local ad = state.admin_stats
  local my_actual = pu and (tonumber(pu.today_actual_cost) or 0) or 0
  local my_std = pu and (tonumber(pu.today_cost) or 0) or 0
  local my_req = pu and (tonumber(pu.today_requests) or 0) or 0
  local all_actual = ad and (tonumber(ad.today_actual_cost) or 0) or 0
  local all_std = ad and (tonumber(ad.today_cost) or 0) or 0
  local all_req = ad and (tonumber(ad.today_requests) or 0) or 0

  local has_personal = type(state.personal) == "table" and state.personal.mode ~= "admin_key_only" and pu ~= nil
  local pct = 0
  local ratio = 0
  if has_personal then
    if all_actual > 0 then
      ratio = clamp01(my_actual / all_actual)
      pct = math.min(100, (my_actual / all_actual) * 100)
    elseif all_std > 0 then
      ratio = clamp01(my_std / all_std)
      pct = math.min(100, (my_std / all_std) * 100)
    end
  end

  return {
    has_personal = has_personal,
    my_actual = my_actual,
    my_std = my_std,
    my_req = my_req,
    all_actual = all_actual,
    all_std = all_std,
    all_req = all_req,
    pct = pct,
    ratio = ratio,
  }
end

local function resolve_visual_status(state, settings, C, weekly_only)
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

  local focus = state.focus_account
  if focus and (focus.status_key == "error" or focus.status_key == "warning") then
    return "Warning", focus.status_key == "error" and C.destructive or C.warning, "focus_error"
  end

  local thr = tonumber(settings.window_warn_percent) or 85
  if thr > 0 and focus then
    if (not weekly_only and focus.five_hour and focus.five_hour.used_percent >= thr)
      or (focus.seven_day and focus.seven_day.used_percent >= thr)
    then
      return "Warning", C.warning, "window_high"
    end
  end

  if is_low_balance(state, settings) then
    return "Warning", C.warning, "low_balance"
  end
  if state.health and state.health.ok then
    return "Check", C.positive, "ok"
  end
  return "Cloud", C.text.secondary, "init"
end

local function build_compact(ui, C, state, settings, sym_name, sym_color, mode_tag)
  local metric = settings.compact_metric or "window"
  local focus = state.focus_account
  local thr = tonumber(settings.window_warn_percent) or 85

  -- 异常 / 离线 / 未配置态优先显示清晰提示
  if state.is_down or (state.health and state.health.ok == false) then
    local label = (state.health and state.health.short_label) or "离线"
    return {
      leading = ui.symbol("Error", { key = "status-icon", color = C.destructive, shrink = false }),
      trailing = ui.text(label, { key = "compact-metric", style = "metric", color = C.destructive, transition = "fade" }),
      vertical = ui.vstack {
        spacing = 4, align = "center",
        ui.symbol("Error", { key = "status-icon-v", color = C.destructive }),
        ui.text("离线", { key = "compact-metric-v", style = "caption", color = C.destructive }),
      },
    }, ui.symbol("Error", { key = "minimal-icon", color = C.destructive })
  end

  if state.auth_error then
    return {
      leading = ui.symbol("Warning", { key = "status-icon", color = C.warning, shrink = false }),
      trailing = ui.text("认证失效", { key = "compact-metric", style = "metric", color = C.warning, transition = "fade" }),
      vertical = ui.vstack {
        spacing = 4, align = "center",
        ui.symbol("Warning", { key = "status-icon-v", color = C.warning }),
        ui.text("认证", { key = "compact-metric-v", style = "caption", color = C.warning }),
      },
    }, ui.symbol("Warning", { key = "minimal-icon", color = C.warning })
  end

  if not state.configured then
    local label = (state.health and state.health.ok) and "在线 · 待配置" or "待配置"
    return {
      leading = ui.symbol("Cloud", { key = "status-icon", color = sym_color, shrink = false }),
      trailing = ui.text(label, { key = "compact-metric", style = "metric", color = C.text.primary, transition = "fade" }),
      vertical = ui.vstack {
        spacing = 4, align = "center",
        ui.symbol("Cloud", { key = "status-icon-v", color = sym_color }),
        ui.text("待配", { key = "compact-metric-v", style = "caption", color = C.text.secondary }),
      },
    }, ui.symbol("Cloud", { key = "minimal-icon", color = sym_color })
  end

  -- 默认收起态仅读取周额度，缺失时不回退到 5h 或余额。
  if metric == "window" then
    if mode_tag == "focus_error" then
      local bad_text = focus.status_key == "error" and "主力号错误" or "主力号限流"
      return {
        leading = ui.symbol("Warning", { key = "status-icon", color = sym_color, shrink = false }),
        trailing = ui.text(bad_text, { key = "compact-metric", style = "metric", color = sym_color, transition = "fade" }),
        vertical = ui.vstack {
          spacing = 4, align = "center",
          ui.symbol("Warning", { key = "status-icon-v", color = sym_color }),
          ui.text("异常", { key = "compact-metric-v", style = "caption", color = sym_color }),
        },
      }, ui.symbol("Warning", { key = "minimal-icon", color = sym_color })
    end

    local week = focus and focus.seven_day
    local countdown, reset = compact_week_countdown(week)
    local remaining = week and (reset and 100 or week.remaining_percent)
    local ring_color = C.text.tertiary
    if week then
      local _, color = quota_tone_and_color(reset and 0 or week.used_percent, thr, C)
      ring_color = color
    end
    local ratio = remaining and clamp01(remaining / 100) or 0
    local function week_ring(key)
      return ui.ring(ratio, {
        key = key,
        frame = { w = 30, h = 30 },
        width = 2,
        cap = "flat",
        color = ring_color,
        center = compact_percent_canvas(ui, C.text.primary, remaining, key .. "-percent"),
      })
    end
    return {
      leading = week_ring("status-ring"),
      trailing = ui.text(countdown, {
        key = "compact-metric",
        style = "metric",
        color = countdown == "—" and C.text.secondary or C.text.primary,
      }),
      vertical = ui.vstack {
        spacing = 4, align = "center",
        week_ring("status-ring-v"),
        ui.text(countdown, { key = "compact-metric-v", style = "caption", color = C.text.secondary }),
      },
    }, week_ring("minimal-ring")
  end

  -- 其他指标模式
  local text = "在线"
  local vtext = "OK"
  if not state.health then
    text = "检测中"
    vtext = "..."
  elseif metric == "today_share" then
    local sh = compute_today_share(state)
    if sh.has_personal then
      text = string.format("%s / %s", fmt_usd(sh.my_actual, true), fmt_usd(sh.all_actual, true))
      vtext = string.format("%.0f%%", sh.pct)
    elseif state.admin_stats then
      text = "今日 " .. fmt_usd(sh.all_actual, true)
      vtext = fmt_usd(sh.all_actual, true)
    end
  elseif metric == "accounts" and state.admin_stats then
    text = string.format("账号 %d/%d",
      math.floor(state.admin_stats.normal_accounts or 0),
      math.floor(state.admin_stats.total_accounts or 0))
    vtext = string.format("%d/%d",
      math.floor(state.admin_stats.normal_accounts or 0),
      math.floor(state.admin_stats.total_accounts or 0))
  elseif state.personal and type(state.personal.balance) == "number" then
    text = fmt_usd(state.personal.balance, true)
    vtext = state.personal.balance >= 1000
      and string.format("$%.0fk", state.personal.balance / 1000)
      or string.format("$%.0f", state.personal.balance)
  elseif state.admin_stats then
    text = "今日 " .. fmt_usd(state.admin_stats.today_actual_cost, true)
    vtext = fmt_usd(state.admin_stats.today_actual_cost, true)
  end

  local metric_color = (mode_tag == "low_balance" or mode_tag == "focus_error" or mode_tag == "window_high")
    and sym_color or C.text.primary
  return {
    leading = ui.symbol(sym_name, { key = "status-icon", color = sym_color, shrink = false }),
    trailing = ui.text(text, {
      key = "compact-metric",
      style = "metric",
      color = metric_color,
      transition = mode_tag == "ok" and "numeric" or "fade",
    }),
    vertical = ui.vstack {
      spacing = 4, align = "center",
      ui.symbol(sym_name, { key = "status-icon-v", color = sym_color }),
      ui.text(vtext, { key = "compact-metric-v", style = "caption", color = metric_color }),
    },
  }, ui.symbol(sym_name, { key = "minimal-icon", color = sym_color })
end

local function build_window_card(ui, C, key, title, win_data, warn_thr)
  if not win_data then
    return ui.zstack {
      key = key,
      surface = "neutral",
      padding = { x = 12, y = 10 },
      frame = { w = "fill" },
      ui.hstack {
        spacing = 10,
        align = "center",
        ui.gauge(0, {
          key = key .. "-gauge",
          frame = { w = 62, h = 62 },
          width = 5,
          cap = "round",
          color = C.text.tertiary,
          center = ui.text("--", { style = "metric", color = C.text.tertiary }),
        }),
        ui.vstack {
          spacing = 3,
          frame = { w = "fill" },
          ui.text(title, { style = "subtitle" }),
          ui.text("暂无缓存采样", { style = "caption", color = C.text.secondary }),
          ui.text("正常调用后自动同步", { style = "caption", color = C.text.tertiary }),
        },
      },
    }
  end

  local _, color = quota_tone_and_color(win_data.used_percent, warn_thr, C)
  local rem = win_data.remaining_percent
  local ratio = clamp01(rem / 100)
  local used_text = win_data.reset_done
    and "已重置 · 可用满额"
    or string.format("已用 %.0f%%", win_data.used_percent)
  local reset_text = win_data.reset_done
    and "等待下次调用采样"
    or fmt_reset_countdown(win_data.remaining_seconds)

  return ui.zstack {
    key = key,
    surface = "neutral",
    padding = { x = 12, y = 10 },
    frame = { w = "fill" },
    ui.hstack {
      spacing = 10,
      align = "center",
      ui.gauge(ratio, {
        key = key .. "-gauge",
        frame = { w = 62, h = 62 },
        width = 5,
        cap = "round",
        color = color,
        center = ui.text(string.format("%.0f%%", rem), {
          key = key .. "-rem",
          style = "metric",
          color = color,
          transition = "numeric",
        }),
      }),
      ui.vstack {
        spacing = 3,
        frame = { w = "fill" },
        ui.text(title .. " 剩余", { style = "subtitle" }),
        ui.text(used_text, { style = "caption", color = C.text.secondary }),
        ui.text(reset_text, { style = "caption", color = C.text.tertiary, truncate = "tail" }),
      },
    },
  }
end

local function build_focus_page(ui, C, state, settings, handlers)
  if state.focus_missing_id then
    return ui.vstack {
      key = "page-focus",
      spacing = 8,
      ui.zstack {
        surface = "warning",
        padding = { x = 10, y = 8 },
        ui.vstack {
          spacing = 3,
          ui.text("未找到关注的账号 #" .. tostring(state.focus_missing_id), { style = "subtitle" }),
          ui.text("请在设置中确认「关注账号 ID」，或填 0 自动选择启用中的 OAuth 账号。", {
            style = "caption",
            lines = 2,
          }),
        },
      },
      ui.button(ui.text("打开设置"), handlers.on_open_settings, {
        key = "btn-fix-focus",
        frame = { w = 112, h = 30 },
      }),
    }
  end

  local focus = state.focus_account
  if not focus then
    return ui.vstack {
      key = "page-focus",
      spacing = 8,
      ui.zstack {
        surface = "neutral",
        padding = { x = 12, y = 12 },
        ui.vstack {
          spacing = 4,
          ui.text(state.loading and "正在读取 Sub2API 缓存数据…" or "暂无主力账号数据", { style = "subtitle" }),
          ui.text("仅读取 Sub2API 数据库被动缓存，不主动探测上游账号。", {
            style = "caption",
            color = C.text.secondary,
            lines = 2,
          }),
        },
      },
    }
  end

  local warn_thr = tonumber(settings.window_warn_percent) or 85
  local badge_text, _, badge_surface = status_badge_info(focus.status_key, focus.status, C)
  local bar_surface = (focus.status_key == "error" and "destructive")
    or (focus.status_key == "warning" and "warning")
    or "neutral"
  local right_meta = (focus.error_message and focus.error_message ~= "")
    and focus.error_message
    or ("采样 " .. fmt_short_time(focus.updated_at))
  if focus.reset_credits then
    right_meta = string.format("重置点 %.0f · %s", focus.reset_credits, right_meta)
  end

  return ui.vstack {
    key = "page-focus",
    spacing = 8,
    ui.hstack {
      spacing = 8,
      build_window_card(ui, C, "card-5h", "5h 窗口", focus.five_hour, warn_thr),
      build_window_card(ui, C, "card-7d", "7d 窗口", focus.seven_day, warn_thr),
    },
    ui.zstack {
      key = "focus-bar",
      surface = bar_surface,
      padding = { x = 10, y = 6 },
      ui.hstack {
        spacing = 6,
        align = "center",
        ui.zstack {
          surface = badge_surface,
          padding = { x = 6, y = 1 },
          ui.text(badge_text, { style = "caption" }),
        },
        ui.text(platform_label(focus.platform, focus.account_type), {
          style = "caption",
          color = bar_surface == "neutral" and C.text.secondary or nil,
          shrink = false,
        }),
        ui.text("#" .. tostring(focus.id or "?") .. " " .. tostring(focus.name), {
          style = "label",
          frame = { w = "fill", min_w = 50 },
          truncate = "tail",
        }),
        ui.text(right_meta, {
          style = "caption",
          color = bar_surface == "neutral" and C.text.tertiary or nil,
          truncate = "tail",
          frame = { max_w = 132 },
        }),
      },
    },
  }
end

local function build_compare_page(ui, C, state)
  local sh = compute_today_share(state)
  local ad = state.admin_stats
  local p = state.personal

  local share_header_right = sh.has_personal
    and string.format("%.1f%%", sh.pct)
    or "管理密钥模式"
  local left_line = sh.has_personal
    and string.format("个人 %s（标 %s · %s 次）", fmt_usd(sh.my_actual), fmt_usd(sh.my_std), fmt_count(sh.my_req))
    or "个人数据需「邮箱 + 密码」模式"
  local right_line = ad
    and string.format("全站 %s（标 %s · %s 次）", fmt_usd(sh.all_actual), fmt_usd(sh.all_std), fmt_count(sh.all_req))
    or "全站数据暂无"

  local top_card = ui.zstack {
    key = "card-today-share",
    surface = "neutral",
    padding = { x = 12, y = 8 },
    ui.vstack {
      spacing = 5,
      ui.hstack {
        spacing = 6,
        align = "center",
        ui.text("今日消费占比（个人 / 全站）", { style = "subtitle", frame = { w = "fill" } }),
        ui.text(share_header_right, {
          key = "today-share-pct",
          style = "metric",
          color = sh.has_personal and C.accent or C.text.secondary,
          transition = "numeric",
        }),
      },
      ui.progress(sh.has_personal and sh.ratio or 0, {
        key = "today-share-bar",
        color = C.accent,
      }),
      ui.hstack {
        spacing = 8,
        ui.text(left_line, { style = "caption", color = C.text.secondary, frame = { w = "fill" }, truncate = "tail" }),
        ui.text(right_line, { style = "caption", color = C.text.tertiary, truncate = "tail" }),
      },
    },
  }

  local bal_val = (sh.has_personal and p and type(p.balance) == "number") and fmt_usd(p.balance, true) or "--"
  local bal_sub = (sh.has_personal and state.personal_usage)
    and ("累计 " .. fmt_usd(state.personal_usage.total_actual_cost, true))
    or "需账密模式"

  local err_cnt = ad and math.floor(ad.error_accounts or 0) or 0
  local pool_val = ad and string.format("%d / %d", math.floor(ad.normal_accounts or 0), math.floor(ad.total_accounts or 0)) or "--"
  local pool_sub = ad and (err_cnt > 0 and string.format("%d 个异常", err_cnt) or "全部正常") or "暂无统计"
  local pool_sub_color = err_cnt > 0 and C.warning or C.positive

  local perf_val = ad and string.format("%d RPM", math.floor(ad.rpm or 0)) or "--"
  local perf_sub = ad
    and string.format("均响 %.1fs · %s", (tonumber(ad.average_duration_ms) or 0) / 1000, fmt_tokens(ad.total_tokens))
    or "暂无统计"

  local kpi_row = ui.hstack {
    spacing = 8,
    ui.zstack {
      surface = "neutral",
      padding = { x = 9, y = 6 },
      frame = { w = "fill" },
      ui.vstack {
        spacing = 2,
        ui.text("个人余额", { style = "caption", color = C.text.tertiary }),
        ui.text(bal_val, { style = "metric" }),
        ui.text(bal_sub, { style = "caption", color = C.text.secondary, truncate = "tail" }),
      },
    },
    ui.zstack {
      surface = "neutral",
      padding = { x = 9, y = 6 },
      frame = { w = "fill" },
      ui.vstack {
        spacing = 2,
        ui.text("账号池可用", { style = "caption", color = C.text.tertiary }),
        ui.text(pool_val, { style = "metric" }),
        ui.text(pool_sub, { style = "caption", color = pool_sub_color, truncate = "tail" }),
      },
    },
    ui.zstack {
      surface = "neutral",
      padding = { x = 9, y = 6 },
      frame = { w = "fill" },
      ui.vstack {
        spacing = 2,
        ui.text("全站性能", { style = "caption", color = C.text.tertiary }),
        ui.text(perf_val, { style = "metric" }),
        ui.text(perf_sub, { style = "caption", color = C.text.secondary, truncate = "tail" }),
      },
    },
  }

  return ui.vstack {
    key = "page-compare",
    spacing = 8,
    top_card,
    kpi_row,
  }
end

local function build_outage_body(ui, C, state)
  local h = state.health or {}
  local down_for = state.down_since and (os.time() - state.down_since) or 0
  local children = {
    spacing = 8,
    ui.zstack {
      surface = "destructive",
      padding = { x = 12, y = 9 },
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

  local cache_parts = {}
  local f = state.focus_account
  if f then
    if f.five_hour then
      cache_parts[#cache_parts + 1] = string.format("5h 剩%.0f%%", f.five_hour.remaining_percent)
    end
    if f.seven_day then
      cache_parts[#cache_parts + 1] = string.format("7d 剩%.0f%%", f.seven_day.remaining_percent)
    end
  end
  if state.personal and type(state.personal.balance) == "number" then
    cache_parts[#cache_parts + 1] = "余额 " .. fmt_usd(state.personal.balance)
  end
  if #cache_parts > 0 then
    children[#children + 1] = ui.text(
      "离线前缓存（" .. fmt_time(state.last_success_at) .. "）：" .. table.concat(cache_parts, " · "),
      { style = "caption", color = C.text.secondary, truncate = "tail" }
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
    parts[#parts + 1] = "待配置"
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
  local sym_name, _, mode_tag = resolve_visual_status(state, settings, C)
  local compact_sym, compact_color, compact_mode = resolve_visual_status(state, settings, C, true)
  local compact, minimal = build_compact(ui, C, state, settings, compact_sym, compact_color, compact_mode)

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
      ui.zstack {
        surface = "neutral",
        padding = { x = 12, y = 10 },
        ui.vstack {
          spacing = 4,
          ui.text(unconf_title, { style = "subtitle", lines = 2 }),
          ui.text("仅读取 Sub2API 自身只读接口与本地缓存，不主动探测上游账号。", {
            style = "caption",
            color = C.text.secondary,
            lines = 2,
          }),
        },
      },
      ui.button(ui.text("立即配置"), handlers.on_open_settings, {
        key = "btn-setup",
        frame = { w = 112, h = 32 },
      }),
    }
  else
    local page = state.page or 1
    if page < 1 then page = 1 elseif page > 2 then page = 2 end
    bottom = ui.pager {
      key = "sub2api-pages",
      initial_page = page,
      on_change = handlers.on_page,
      build_focus_page(ui, C, state, settings, handlers),
      build_compare_page(ui, C, state),
    }
  end

  local accent = (compact_mode == "down" and C.destructive)
    or ((compact_mode == "auth" or compact_mode == "low_balance" or compact_mode == "focus_error" or compact_mode == "window_high") and C.warning)
    or C.positive

  local badge_surface = (mode_tag == "down" and "destructive")
    or ((mode_tag == "auth" or mode_tag == "low_balance" or mode_tag == "focus_error" or mode_tag == "window_high") and "warning")
    or "positive"

  return {
    accent = accent,
    compact = compact,
    minimal = minimal,
    expanded = {
      size = { tier = "l", w = 460, h = 256 },
      leading = ui.zstack {
        key = "exp-badge",
        surface = badge_surface,
        padding = { x = 6, y = 6 },
        ui.symbol(sym_name, { key = "exp-icon" }),
      },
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
  elseif kind == "account_error" then
    local name = tostring(payload.name or "主力账号")
    local st = tostring(payload.status_label or "异常")
    local detail = tostring(payload.error_message or ("状态已变为 " .. st))
    return {
      accent = C.destructive,
      compact = {
        leading = ui.symbol("Warning", { color = C.destructive }),
        trailing = ui.text("主力号" .. st, { color = C.destructive }),
      },
      expanded = {
        size = "m",
        leading = ui.symbol("Warning", { color = C.destructive }),
        center = ui.text("主力账号异常：" .. name, { style = "title", truncate = "tail" }),
        bottom = ui.text(detail, { style = "subtitle", color = C.text.secondary, lines = 2 }),
      },
    }
  elseif kind == "window_quota" then
    local win = tostring(payload.window_label or "5h")
    local used = tonumber(payload.used_percent) or 0
    local rem = tonumber(payload.remaining_percent) or 0
    local reset_txt = fmt_reset_countdown(payload.remaining_seconds)
    return {
      accent = C.warning,
      compact = {
        leading = ui.ring(clamp01(rem / 100), { frame = { w = 16, h = 16 }, width = 2.5, cap = "round", color = C.warning }),
        trailing = ui.text(string.format("%s 剩%.0f%%", win, rem), { color = C.warning }),
      },
      expanded = {
        size = "s",
        leading = ui.symbol("Warning", { color = C.warning }),
        center = ui.text(string.format("主力号 %s 额度紧张", win), { style = "title" }),
        trailing = ui.text(string.format("已用 %.0f%% · %s", used, reset_txt), {
          style = "caption",
          color = C.warning,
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
    local v = M.build_activity_view(state, settings, {
      on_refresh = function() end,
      on_open_settings = function() end,
      on_page = function() end,
    })
    return { view = v, accent = v.accent }
  elseif request.kind == "alert" then
    if request.channel == "outage" then
      local v = M.build_alert_view("outage", {
        reason = "HTTP 502（疑似停电 / NGINX 后端离线）",
        short_label = "停电 502",
      })
      return { view = v, accent = v.accent }
    elseif request.channel == "recovered" then
      local v = M.build_alert_view("recovered", {
        latency_ms = 86,
        down_seconds = 320,
      })
      return { view = v, accent = v.accent }
    elseif request.channel == "account_error" then
      local v = M.build_alert_view("account_error", {
        name = "主力 OAuth 账号",
        status_label = "错误",
        error_message = "上游返回限流或认证异常",
      })
      return { view = v, accent = v.accent }
    elseif request.channel == "window_quota" then
      local thr = tonumber(settings.window_warn_percent) or 85
      local v = M.build_alert_view("window_quota", {
        window_label = "5h",
        used_percent = thr,
        remaining_percent = math.max(0, 100 - thr),
        remaining_seconds = 5400,
      })
      return { view = v, accent = v.accent }
    elseif request.channel == "quota" then
      local v = M.build_alert_view("quota", {
        balance = 5.2,
        threshold = tonumber(settings.low_balance_usd) or 10,
      })
      return { view = v, accent = v.accent }
    end
  end
  return nil
end

M.fmt_usd = fmt_usd
M.fmt_tokens = fmt_tokens
M.fmt_duration = fmt_duration
M.fmt_reset_countdown = fmt_reset_countdown
M.fmt_time = fmt_time
M.compute_today_share = compute_today_share

return M
