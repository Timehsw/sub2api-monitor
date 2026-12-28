-- Sub2API 监控插件 GPUI 偏好设置页模块

local f = require "island.forms"
local api = require "api"
local view = require "view"

local M = {}

local function build_status_nodes(state, on_refresh_now)
  local p = island.prefs
  local tone = "neutral"
  local status_text = (not state.configured and not state.health) and "尚未配置服务地址与凭据" or "等待首次检测"
  if state.is_down or (state.health and state.health.ok == false) then
    tone = "destructive"
    status_text = (state.health and state.health.reason) or "服务离线（疑似停电）"
  elseif state.auth_error then
    tone = "warning"
    status_text = "认证失败：" .. tostring(state.auth_error)
  elseif state.health and state.health.ok then
    local route_label = state.health.route == "direct" and "直连" or (state.health.route == "system" and "系统代理" or "默认")
    tone = state.configured and "positive" or "warning"
    if state.consecutive_failures and state.consecutive_failures > 0 then
      tone = "warning"
      status_text = string.format("在线（刚有 %d 次波动：%s）",
        math.floor(state.consecutive_failures), tostring(state.last_warning or "超时"))
    else
      status_text = state.configured
        and string.format("在线（%s · 延迟 %dms）", route_label, math.floor(state.health.latency_ms or 0))
        or string.format("在线（%s · 延迟 %dms，待配置凭据）", route_label, math.floor(state.health.latency_ms or 0))
    end
  end

  local nodes = {
    p.callout {
      title = "当前服务状态",
      message = status_text,
      tone = tone,
    },
    p.key_value {
      label = "上次成功同步",
      value = view.fmt_time(state.last_success_at),
    },
    p.key_value {
      label = "当前认证模式",
      value = state.auth_mode == "admin_key" and "管理员 API Key" or "邮箱 + 密码",
    },
  }

  if state.warnings and #state.warnings > 0 then
    nodes[#nodes + 1] = p.callout {
      title = "部分接口提示",
      message = table.concat(state.warnings, "；"),
      tone = "warning",
    }
  end

  if state.focus_account then
    local f = state.focus_account
    local parts = { "#" .. tostring(f.id or "?"), tostring(f.name) }
    if f.five_hour then
      parts[#parts + 1] = string.format("5h 剩%.0f%%", f.five_hour.remaining_percent)
    end
    if f.seven_day then
      parts[#parts + 1] = string.format("7d 剩%.0f%%", f.seven_day.remaining_percent)
    end
    nodes[#nodes + 1] = p.key_value {
      label = "当前关注主力号",
      value = table.concat(parts, " · "),
    }
  elseif state.focus_missing_id then
    nodes[#nodes + 1] = p.callout {
      title = "关注账号 ID 未匹配",
      message = "未找到账号 #" .. tostring(state.focus_missing_id) .. "，请在「监控与提醒」中核对或设为 0 自动选取。",
      tone = "warning",
    }
  end

  local sh = view.compute_today_share(state)
  if sh.has_personal and state.admin_stats then
    nodes[#nodes + 1] = p.key_value {
      label = "今日消费占比（个人 / 全站）",
      value = string.format("%s / %s（%.1f%%）", view.fmt_usd(sh.my_actual), view.fmt_usd(sh.all_actual), sh.pct),
    }
  elseif state.admin_stats then
    nodes[#nodes + 1] = p.key_value {
      label = "全站今日消费（实际 / 标准）",
      value = view.fmt_usd(state.admin_stats.today_actual_cost) .. " / " .. view.fmt_usd(state.admin_stats.today_cost),
    }
  end
  if state.personal and type(state.personal.balance) == "number" then
    nodes[#nodes + 1] = p.key_value {
      label = "个人可用余额",
      value = view.fmt_usd(state.personal.balance),
    }
  end
  if state.accounts and state.accounts.brief_list and #state.accounts.brief_list > 0 then
    local rows = {}
    for i = 1, #state.accounts.brief_list do
      local a = state.accounts.brief_list[i]
      rows[i] = {
        "#" .. tostring(a.id or "?"),
        tostring(a.platform) .. (a.account_type ~= "" and ("/" .. a.account_type) or ""),
        tostring(a.name),
        tostring(a.status) .. (a.has_window and " · 含5h/7d" or ""),
      }
    end
    nodes[#nodes + 1] = p.table {
      columns = { "ID", "平台/类型", "名称", "状态" },
      rows = rows,
    }
  end
  if state.last_test_message then
    nodes[#nodes + 1] = p.callout {
      title = "最近一次连接测试",
      message = state.last_test_message,
      tone = state.last_test_ok and "positive" or "warning",
    }
  end
  nodes[#nodes + 1] = p.action {
    label = state.loading and "正在刷新…" or "立即检测并刷新",
    style = "primary",
    loading = state.loading == true,
    on_click = on_refresh_now,
  }
  return nodes
end

--- 创建 island.preferences 的 mount 回调
---@param state table
---@param get_timeout_ms fun(): number
---@param on_refresh_now fun()
function M.create_mount(state, get_timeout_ms, on_refresh_now)
  local p = island.prefs

  local connection_form = f.form {
    key = "connection",
    title = "服务连接与认证",
    fields = {
      f.text("base_url", "服务地址", {
        required = true,
        default = "",
        placeholder = "https://your-sub2api.example.com",
        validate = function(v)
          local _, err = api.normalize_base_url(v)
          return err
        end,
      }),
      f.select("auth_mode", "认证方式", {
        default = "email_password",
        options = {
          { value = "email_password", label = "邮箱 + 密码（个人 + 全站完整数据）" },
          { value = "admin_key", label = "管理员 API Key（仅全站与账号池）" },
        },
      }),
      f.select("proxy_mode", "网络路由", {
        default = "auto",
        options = {
          { value = "auto", label = "自动（优先直连，失败回退系统代理）" },
          { value = "direct", label = "始终直连（跳过本地代理，推荐国内站点）" },
          { value = "system", label = "跟随 Windows 系统代理" },
        },
      }),
      f.text("email", "登录邮箱", {
        visible_when = { auth_mode = "email_password" },
        required = true,
        placeholder = "admin@example.com",
        validate = function(v)
          if type(v) ~= "string" or not v:find("@", 1, true) then
            return "请输入有效的邮箱地址"
          end
          return nil
        end,
      }),
      f.secret("password", "登录密码", {
        visible_when = { auth_mode = "email_password" },
        required = true,
        placeholder = "加密存入 Windows 凭据库",
      }),
      f.secret("admin_key", "管理员 API Key", {
        visible_when = { auth_mode = "admin_key" },
        required = true,
        placeholder = "admin-...",
      }),
    },
    test = function(values, secret, done)
      local cfg = {
        base_url = values.base_url,
        auth_mode = values.auth_mode,
        proxy_mode = values.proxy_mode or "auto",
        email = values.email,
        password = secret("password") or "",
        admin_key = secret("admin_key") or "",
        timeout_ms = get_timeout_ms(),
      }
      return api.test_connection(cfg, function(ok, message)
        state.last_test_ok = ok
        state.last_test_message = message
        done(ok)
      end)
    end,
  }

  return f.page {
    tabs = {
      {
        id = "connection",
        title = "连接与凭据",
        children = {
          function()
            return p.callout {
              title = "认证方式说明",
              message = "所有密码与密钥均加密保存在 Windows 凭据管理器中，不写入配置文件或日志。如需创建管理员 API Key，请前往后台：系统设置 → 安全与认证 → 管理员访问密钥 → 创建管理密钥。",
              tone = "neutral",
            }
          end,
          connection_form,
        },
      },
      {
        id = "monitor",
        title = "监控与提醒",
        children = {
          function()
            return p.settings_section {
              title = "轮询与展示",
              keys = {
                "poll_interval",
                "timeout_sec",
                "fail_threshold",
                "focus_account_id",
                "window_warn_percent",
                "low_balance_usd",
                "compact_metric",
              },
            }
          end,
        },
      },
      {
        id = "status",
        title = "运行状态",
        children = {
          function()
            local nodes = build_status_nodes(state, on_refresh_now)
            return p.stack { children = nodes }
          end,
        },
      },
    },
  }
end

return M
