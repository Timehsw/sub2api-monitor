-- Sub2API 异步 HTTP 客户端与认证/数据聚合模块
-- 全部请求经由宿主内置 island.http 异步执行，不阻塞插件线程，不将凭据或令牌写入日志

local http = require "island.http"
local json = require "json"

local M = {}

local DEFAULT_TIMEOUT_MS = 12000

local function normalize_proxy_mode(raw)
  if raw == "direct" or raw == "system" then
    return raw
  end
  return "auto"
end

local function apply_proxy_opt(opts, route)
  if route == "direct" then
    opts.proxy = ""
  end
  return opts
end

local function now_ms()
  return math.floor((os.clock() or 0) * 1000)
end

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function to_num(v, fallback)
  if type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge then
    return v
  end
  return fallback or 0
end

local function looks_like_html_or_nginx(body)
  if type(body) ~= "string" then
    return false
  end
  local head = body:sub(1, 512):lower()
  if head:find("<html", 1, true)
    or head:find("<!doctype", 1, true)
    or head:find("nginx", 1, true)
    or head:find("<title>", 1, true)
  then
    return true
  end
  return false
end

--- 规范化并校验服务基础 URL
---@param raw any
---@return string? url
---@return string? err
function M.normalize_base_url(raw)
  local s = trim(raw)
  if s == "" then
    return nil, "服务地址不能为空"
  end
  s = s:gsub("/+$", "")
  local scheme, host = s:match("^(https?)://([^/?#]+)")
  if not scheme or not host or host == "" then
    return nil, "服务地址须以 http:// 或 https:// 开头"
  end
  if host:find("@", 1, true) then
    return nil, "服务地址不能包含用户信息"
  end
  -- 允许只传站点域名，如用户粘贴了 /admin/dashboard 自动剥离已知页面路径
  s = s:gsub("/admin/dashboard$", "")
  s = s:gsub("/admin/settings$", "")
  s = s:gsub("/admin/accounts$", "")
  s = s:gsub("/dashboard$", "")
  s = s:gsub("/+$", "")
  return s, nil
end

--- 创建一个可统一取消多个异步请求的请求组
local function new_group()
  local cancels = {}
  local cancelled = false
  local group = {}

  function group.track(cancel_fn)
    if type(cancel_fn) ~= "function" then
      return
    end
    if cancelled then
      pcall(cancel_fn)
      return
    end
    cancels[#cancels + 1] = cancel_fn
  end

  function group.is_cancelled()
    return cancelled
  end

  function group.cancel()
    if cancelled then
      return
    end
    cancelled = true
    for i = 1, #cancels do
      pcall(cancels[i])
    end
    cancels = {}
  end

  return group
end

local function do_request(group, opts, cb)
  if group and group.is_cancelled() then
    return
  end
  local started = now_ms()
  local cancel_fn, start_err = http.request_async(opts, function(reply, err)
    if group and group.is_cancelled() then
      return
    end
    local latency = now_ms() - started
    if latency < 0 then
      latency = 0
    end
    cb(reply, err, latency)
  end)
  if not cancel_fn then
    cb(nil, tostring(start_err or "请求未启动"), 0)
    return
  end
  if group then
    group.track(cancel_fn)
  end
end

local function classify_health_failure(reply, err, latency_ms)
  if not reply then
    local err_s = tostring(err or "未知网络错误")
    if err_s == "timeout" or err_s:lower():find("timeout", 1, true) then
      return {
        ok = false,
        kind = "timeout",
        reason = "连接超时（疑似停电或断网）",
        short_label = "超时",
        http_status = nil,
        latency_ms = latency_ms,
        detail = err_s,
      }
    end
    return {
      ok = false,
      kind = "network",
      reason = "无法连接服务器（疑似停电或断网）",
      short_label = "离线",
      http_status = nil,
      latency_ms = latency_ms,
      detail = err_s,
    }
  end

  local status = tonumber(reply.status) or 0
  local body = tostring(reply.body or "")
  if status >= 500 and status <= 599 then
    local hint = looks_like_html_or_nginx(body) and "NGINX 后端离线" or "服务器错误"
    return {
      ok = false,
      kind = "outage",
      reason = string.format("HTTP %d（疑似停电 / %s）", status, hint),
      short_label = "停电 " .. tostring(status),
      http_status = status,
      latency_ms = latency_ms,
      detail = hint,
    }
  end

  if status == 200 then
    if looks_like_html_or_nginx(body) then
      return {
        ok = false,
        kind = "outage",
        reason = "返回 NGINX 提醒页（疑似停电）",
        short_label = "NGINX 页",
        http_status = 200,
        latency_ms = latency_ms,
        detail = "响应为 HTML 页面而非健康 JSON",
      }
    end
    local parsed, decode_err = json.decode(body)
    if type(parsed) ~= "table" then
      return {
        ok = false,
        kind = "outage",
        reason = "健康接口返回异常内容",
        short_label = "异常响应",
        http_status = 200,
        latency_ms = latency_ms,
        detail = tostring(decode_err or "JSON 解析失败"),
      }
    end
    if parsed.status ~= "ok" then
      return {
        ok = false,
        kind = "http_error",
        reason = "服务状态异常: " .. tostring(parsed.status),
        short_label = "状态异常",
        http_status = 200,
        latency_ms = latency_ms,
        detail = "health.status != ok",
      }
    end
    return {
      ok = true,
      kind = "ok",
      reason = "服务在线",
      short_label = "在线",
      http_status = 200,
      latency_ms = latency_ms,
    }
  end

  return {
    ok = false,
    kind = "http_error",
    reason = string.format("健康检查返回 HTTP %d", status),
    short_label = "HTTP " .. tostring(status),
    http_status = status,
    latency_ms = latency_ms,
    detail = "非 200 状态码",
  }
end

--- 检查 /health 存活状态（支持直连优先/系统代理自动回退与单次网络抖动重试）
function M.check_health(base_url, timeout_ms, cb, group, proxy_mode)
  local url, url_err = M.normalize_base_url(base_url)
  if not url then
    cb({
      ok = false,
      kind = "config",
      reason = url_err,
      short_label = "配置错误",
      http_status = nil,
      latency_ms = 0,
      route = nil,
    })
    return function() end
  end
  local g = group or new_group()
  local tms = tonumber(timeout_ms) or DEFAULT_TIMEOUT_MS
  if tms < 1000 then tms = 1000 end

  local mode = normalize_proxy_mode(proxy_mode)
  local plan
  if mode == "direct" then
    plan = { "direct", "direct" }
  elseif mode == "system" then
    plan = { "system", "system" }
  else
    plan = { "direct", "system" }
  end

  local function attempt(idx)
    local route = plan[idx]
    local opts = apply_proxy_opt({
      url = url .. "/health",
      method = "GET",
      headers = { Accept = "application/json" },
      timeout_ms = tms,
      connect_timeout_ms = tms,
      follow_redirects = false,
    }, route)
    do_request(g, opts, function(reply, err, latency_ms)
      local res = classify_health_failure(reply, err, latency_ms)
      res.route = route
      if res.ok or (res.kind ~= "timeout" and res.kind ~= "network") or idx >= #plan then
        cb(res)
        return
      end
      attempt(idx + 1)
    end)
  end

  attempt(1)
  return g.cancel
end

local function unwrap_api_response(reply, err)
  if not reply then
    return nil, "network", tostring(err or "网络错误"), nil
  end
  local status = tonumber(reply.status) or 0
  local body = tostring(reply.body or "")
  if status >= 500 and status <= 599 then
    return nil, "outage", string.format("HTTP %d（疑似停电）", status), status
  end
  if status == 401 then
    return nil, "unauthorized", "认证已失效（HTTP 401）", 401
  end
  if status == 403 then
    return nil, "forbidden", "权限不足（HTTP 403）", 403
  end
  if looks_like_html_or_nginx(body) then
    return nil, "outage", "返回 HTML/NGINX 页面", status
  end
  local parsed, decode_err = json.decode(body)
  if type(parsed) ~= "table" then
    return nil, "parse_error", "JSON 解析失败: " .. tostring(decode_err), status
  end
  if status < 200 or status >= 300 then
    local msg = parsed.message or parsed.error or ("HTTP " .. tostring(status))
    return nil, "http_error", tostring(msg), status
  end
  -- Sub2API 标准响应信封：{ code = 0, message = "success", data = ... }
  if type(parsed.code) == "number" and parsed.code ~= 0 then
    return nil, "api_error", tostring(parsed.message or ("错误码 " .. tostring(parsed.code))), status
  end
  local data = parsed.data
  if data == nil then
    data = parsed
  end
  return data, nil, nil, status
end

local function build_auth_headers(auth_mode, auth_cache, admin_key)
  local headers = { Accept = "application/json" }
  if auth_mode == "admin_key" then
    headers["x-api-key"] = admin_key
  elseif auth_cache and auth_cache.access_token then
    headers["Authorization"] = "Bearer " .. auth_cache.access_token
  end
  return headers
end

local function login_with_password(group, base_url, timeout_ms, email, password, auth_cache, route, cb)
  local payload, enc_err = json.encode({
    email = email,
    password = password,
  })
  if not payload then
    cb(false, "登录请求构造失败: " .. tostring(enc_err))
    return
  end
  local opts = apply_proxy_opt({
    url = base_url .. "/api/v1/auth/login",
    method = "POST",
    body = payload,
    headers = {
      ["Content-Type"] = "application/json",
      Accept = "application/json",
    },
    timeout_ms = timeout_ms,
    connect_timeout_ms = timeout_ms,
    follow_redirects = false,
  }, route)
  do_request(group, opts, function(reply, err)
    local data, kind, msg = unwrap_api_response(reply, err)
    if kind then
      if kind == "unauthorized" then
        cb(false, "邮箱或密码错误")
      else
        cb(false, "登录失败: " .. tostring(msg))
      end
      return
    end
    if type(data) == "table" and data.requires_2fa then
      cb(false, "账号已开启 2FA，请改用管理员 API Key")
      return
    end
    local token = type(data) == "table" and data.access_token
    if type(token) ~= "string" or token == "" then
      cb(false, "登录响应缺少 access_token")
      return
    end
    auth_cache.access_token = token
    auth_cache.refresh_token = type(data.refresh_token) == "string" and data.refresh_token or nil
    auth_cache.email = email
    auth_cache.base_url = base_url
    cb(true, nil)
  end)
end

local function refresh_jwt(group, base_url, timeout_ms, auth_cache, route, cb)
  if type(auth_cache.refresh_token) ~= "string" or auth_cache.refresh_token == "" then
    cb(false, "无 refresh_token")
    return
  end
  local payload, enc_err = json.encode({
    refresh_token = auth_cache.refresh_token,
  })
  if not payload then
    cb(false, tostring(enc_err))
    return
  end
  local opts = apply_proxy_opt({
    url = base_url .. "/api/v1/auth/refresh",
    method = "POST",
    body = payload,
    headers = {
      ["Content-Type"] = "application/json",
      Accept = "application/json",
    },
    timeout_ms = timeout_ms,
    connect_timeout_ms = timeout_ms,
    follow_redirects = false,
  }, route)
  do_request(group, opts, function(reply, err)
    local data, kind, msg = unwrap_api_response(reply, err)
    if kind then
      auth_cache.access_token = nil
      auth_cache.refresh_token = nil
      cb(false, msg)
      return
    end
    local token = type(data) == "table" and data.access_token
    if type(token) ~= "string" or token == "" then
      auth_cache.access_token = nil
      auth_cache.refresh_token = nil
      cb(false, "刷新响应缺少 access_token")
      return
    end
    auth_cache.access_token = token
    if type(data.refresh_token) == "string" and data.refresh_token ~= "" then
      auth_cache.refresh_token = data.refresh_token
    end
    cb(true, nil)
  end)
end

local function request_authed_json(group, cfg, auth_cache, path, cb, auth_retried, net_retried)
  if group and group.is_cancelled() then
    return
  end
  local url = cfg.base_url .. path
  local headers = build_auth_headers(cfg.auth_mode, auth_cache, cfg.admin_key)
  local opts = apply_proxy_opt({
    url = url,
    method = "GET",
    headers = headers,
    timeout_ms = cfg.timeout_ms,
    connect_timeout_ms = cfg.timeout_ms,
    follow_redirects = false,
  }, cfg.active_route)
  do_request(group, opts, function(reply, err)
    local data, kind, msg, status = unwrap_api_response(reply, err)
    if kind == "unauthorized" and cfg.auth_mode == "email_password" and not auth_retried then
      -- 先尝试 refresh_token；失败则重新用邮箱密码登录一次并重放请求
      refresh_jwt(group, cfg.base_url, cfg.timeout_ms, auth_cache, cfg.active_route, function(ok)
        if ok then
          request_authed_json(group, cfg, auth_cache, path, cb, true, net_retried)
        else
          login_with_password(group, cfg.base_url, cfg.timeout_ms, cfg.email, cfg.password, auth_cache, cfg.active_route, function(lok, lerr)
            if lok then
              request_authed_json(group, cfg, auth_cache, path, cb, true, net_retried)
            else
              cb(nil, "unauthorized", lerr or "重新登录失败", 401)
            end
          end)
        end
      end)
      return
    end
    if kind == "network" and not net_retried then
      -- 串行队列内单次网络/超时抖动补重试 1 次（仍保持单在途请求）
      request_authed_json(group, cfg, auth_cache, path, cb, auth_retried, true)
      return
    end
    cb(data, kind, msg, status)
  end)
end

local function local_utc_offset()
  local now = os.time()
  local utc = os.date("!*t", now)
  utc.isdst = false
  local loc = os.date("*t", now)
  loc.isdst = false
  return os.time(loc) - os.time(utc)
end

--- 解析 RFC3339 时间字符串或 Unix 秒时间戳为 Unix 秒；失败返回 nil
local function parse_timestamp(raw)
  if type(raw) == "number" and raw == raw and raw > 0 and raw < math.huge then
    -- 兼容毫秒时间戳
    if raw > 1e12 then
      return math.floor(raw / 1000)
    end
    return math.floor(raw)
  end
  if type(raw) ~= "string" or raw == "" then
    return nil
  end
  local num = tonumber(raw)
  if num and num > 0 then
    if num > 1e12 then
      return math.floor(num / 1000)
    end
    return math.floor(num)
  end
  local y, mo, d, h, mi, s, rest = raw:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
  end
  local tz_offset = 0
  local tail = (rest or ""):gsub("^%.%d+", "")
  if tail == "" or tail == "Z" or tail == "z" then
    tz_offset = 0
  else
    local sign, tzh, tzm = tail:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then
      return nil
    end
    tz_offset = (tonumber(tzh) * 3600 + tonumber(tzm) * 60) * (sign == "+" and 1 or -1)
  end
  local ok, fake_local = pcall(os.time, {
    year = tonumber(y),
    month = tonumber(mo),
    day = tonumber(d),
    hour = tonumber(h),
    min = tonumber(mi),
    sec = tonumber(s),
    isdst = false,
  })
  if not ok or type(fake_local) ~= "number" then
    return nil
  end
  return fake_local + local_utc_offset() - tz_offset
end

local function clamp_percent(v)
  local n = tonumber(v) or 0
  if n < 0 then return 0 end
  if n > 100 then return 100 end
  return n
end

--- 复刻 Sub2API buildCodexUsageProgressFromExtra（纯读数据库缓存 extra，0 上游探测）
local function build_window_from_extra(extra, win, now_ts, updated_at)
  local used_key, reset_after_key, reset_at_key
  if win == "5h" then
    used_key = "codex_5h_used_percent"
    reset_after_key = "codex_5h_reset_after_seconds"
    reset_at_key = "codex_5h_reset_at"
  elseif win == "7d" then
    used_key = "codex_7d_used_percent"
    reset_after_key = "codex_7d_reset_after_seconds"
    reset_at_key = "codex_7d_reset_at"
  else
    return nil
  end

  local raw_used = extra[used_key]
  if raw_used == nil and win == "7d" and extra["passive_usage_7d_utilization"] ~= nil then
    -- 兼容 Anthropic 被动缓存（0-1 小数）
    local u = tonumber(extra["passive_usage_7d_utilization"])
    if u then
      raw_used = u <= 1 and (u * 100) or u
      reset_at_key = "passive_usage_7d_reset"
    end
  end
  if raw_used == nil then
    return nil
  end

  local used_num = tonumber(raw_used)
  if not used_num or used_num ~= used_num then
    return nil
  end
  local used = clamp_percent(used_num)
  local reset_at = parse_timestamp(extra[reset_at_key])
  if not reset_at then
    local after_sec = tonumber(extra[reset_after_key])
    if after_sec and after_sec > 0 then
      local base = updated_at or now_ts
      reset_at = math.floor(base + after_sec)
    end
  end

  local remaining_sec = nil
  local reset_done = false
  if reset_at then
    if now_ts >= reset_at then
      -- 窗口已过期，按 Sub2API 规则自动归零视为已重置
      used = 0
      remaining_sec = 0
      reset_done = true
    else
      remaining_sec = reset_at - now_ts
    end
  end

  return {
    used_percent = used,
    remaining_percent = 100 - used,
    reset_at = reset_at,
    remaining_seconds = remaining_sec,
    reset_done = reset_done,
  }
end

local function extract_passive_windows(acc, now_ts)
  local extra = type(acc.extra) == "table" and acc.extra or {}
  local updated_at = parse_timestamp(extra.codex_usage_updated_at)
    or parse_timestamp(extra.passive_usage_sampled_at)
  local five_hour = build_window_from_extra(extra, "5h", now_ts, updated_at)
  local seven_day = build_window_from_extra(extra, "7d", now_ts, updated_at)
  local credits = tonumber(extra.reset_credits or extra.credits or acc.reset_credits)
  if credits and credits <= 0 then
    credits = nil
  end
  return five_hour, seven_day, updated_at, credits
end

--- 从 Sub2API 上游账号对象提取简要窗口摘要文字（用于旧兼容与提示）
local function format_window_brief(five_hour, seven_day, acc)
  local parts = {}
  if five_hour then
    parts[#parts + 1] = string.format("5h 剩%.0f%%", five_hour.remaining_percent)
  end
  if seven_day then
    parts[#parts + 1] = string.format("7d 剩%.0f%%", seven_day.remaining_percent)
  end
  if #parts == 0 then
    local cur = to_num(acc.current_concurrency, 0)
    local cap = to_num(acc.concurrency, 0)
    if cap > 0 then
      parts[#parts + 1] = string.format("并发 %d/%d", cur, cap)
    elseif type(acc.error_message) == "string" and acc.error_message ~= "" then
      parts[#parts + 1] = acc.error_message
    end
  end
  return table.concat(parts, " · ")
end

local function normalize_account_status(acc)
  local st = tostring(acc.status or "unknown"):lower()
  if st == "error" then
    return "error", 1
  elseif st == "ratelimit" or st == "rate_limited" or st == "overload" or st == "overloaded" then
    return "warning", 2
  elseif st == "active" then
    if acc.schedulable == false then
      return "paused", 4
    end
    return "normal", 3
  elseif st == "paused" or st == "inactive" then
    return "paused", 4
  elseif st == "disabled" then
    return "disabled", 5
  end
  return "unknown", 6
end

local function is_oauth_account(item)
  return tostring(item.account_type or ""):lower() == "oauth"
end

local function select_focus_account(list, focus_account_id)
  local target_id = tonumber(focus_account_id) or 0
  target_id = math.floor(target_id)
  if target_id > 0 then
    for i = 1, #list do
      if tonumber(list[i].id) == target_id then
        return list[i], nil
      end
    end
    return nil, target_id
  end

  -- target_id == 0：自动选择主力账号
  -- 1. 启用中 + 有 5h/7d 缓存窗口的 OAuth 账号
  for i = 1, #list do
    local a = list[i]
    if a.status_key == "normal" and is_oauth_account(a) and (a.five_hour or a.seven_day) then
      return a, nil
    end
  end
  -- 2. 启用中的 OAuth 账号
  for i = 1, #list do
    local a = list[i]
    if a.status_key == "normal" and is_oauth_account(a) then
      return a, nil
    end
  end
  -- 3. 任意有 5h/7d 缓存窗口的非停用账号
  for i = 1, #list do
    local a = list[i]
    if a.status_key ~= "disabled" and (a.five_hour or a.seven_day) then
      return a, nil
    end
  end
  -- 4. 首个非停用账号
  for i = 1, #list do
    if list[i].status_key ~= "disabled" then
      return list[i], nil
    end
  end
  return list[1], nil
end

local function normalize_accounts_response(data, focus_account_id, now_ts)
  now_ts = now_ts or os.time()
  local items
  if type(data) == "table" then
    if type(data.items) == "table" then
      items = data.items
    elseif type(data.accounts) == "table" then
      items = data.accounts
    elseif #data > 0 then
      items = data
    else
      items = {}
    end
  else
    items = {}
  end

  local summary = {
    total = (type(data) == "table" and type(data.total) == "number") and data.total or #items,
    normal = 0,
    error = 0,
    warning = 0,
    paused = 0,
    disabled = 0,
    items = {},
    brief_list = {},
  }

  local list = {}
  for i = 1, #items do
    local acc = items[i]
    if type(acc) == "table" then
      local status_key, rank = normalize_account_status(acc)
      if status_key == "normal" then
        summary.normal = summary.normal + 1
      elseif status_key == "error" then
        summary.error = summary.error + 1
      elseif status_key == "warning" then
        summary.warning = summary.warning + 1
      elseif status_key == "paused" then
        summary.paused = summary.paused + 1
      elseif status_key == "disabled" then
        summary.disabled = summary.disabled + 1
      end
      local five_hour, seven_day, updated_at, reset_credits = extract_passive_windows(acc, now_ts)
      list[#list + 1] = {
        id = acc.id,
        name = tostring(acc.name or ("账号 #" .. tostring(acc.id or i))),
        platform = tostring(acc.platform or acc.provider or "unknown"),
        account_type = tostring(acc.type or ""),
        status = tostring(acc.status or "unknown"),
        status_key = status_key,
        schedulable = acc.schedulable ~= false,
        error_message = type(acc.error_message) == "string" and acc.error_message or nil,
        expires_at = parse_timestamp(acc.expires_at),
        current_concurrency = to_num(acc.current_concurrency, 0),
        concurrency = to_num(acc.concurrency, 0),
        five_hour = five_hour,
        seven_day = seven_day,
        updated_at = updated_at,
        reset_credits = reset_credits,
        rank = rank,
        window = format_window_brief(five_hour, seven_day, acc),
      }
    end
  end

  local focus, missing_id = select_focus_account(list, focus_account_id)

  table.sort(list, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
  end)

  local limit = math.min(#list, 6)
  for i = 1, limit do
    summary.items[i] = list[i]
  end

  local brief_limit = math.min(#list, 20)
  for i = 1, brief_limit do
    local a = list[i]
    summary.brief_list[i] = {
      id = a.id,
      name = a.name,
      platform = a.platform,
      account_type = a.account_type,
      status_key = a.status_key,
      status = a.status,
      has_window = (a.five_hour ~= nil or a.seven_day ~= nil),
    }
  end

  return summary, focus, missing_id
end

local function has_credentials(cfg)
  if cfg.auth_mode == "admin_key" then
    return type(cfg.admin_key) == "string" and cfg.admin_key ~= ""
  end
  return type(cfg.email) == "string" and cfg.email ~= ""
    and type(cfg.password) == "string" and cfg.password ~= ""
end

local function normalize_cfg(raw_cfg)
  local url, err = M.normalize_base_url(raw_cfg.base_url)
  if not url then
    return nil, err
  end
  local mode = raw_cfg.auth_mode == "admin_key" and "admin_key" or "email_password"
  local timeout_ms = tonumber(raw_cfg.timeout_ms) or DEFAULT_TIMEOUT_MS
  if timeout_ms < 1000 then timeout_ms = 1000 end
  return {
    base_url = url,
    auth_mode = mode,
    proxy_mode = normalize_proxy_mode(raw_cfg.proxy_mode),
    focus_account_id = math.max(0, math.floor(tonumber(raw_cfg.focus_account_id) or 0)),
    email = trim(raw_cfg.email),
    password = type(raw_cfg.password) == "string" and raw_cfg.password or "",
    admin_key = type(raw_cfg.admin_key) == "string" and trim(raw_cfg.admin_key) or "",
    timeout_ms = timeout_ms,
  }, nil
end

local function fetch_all_data(group, cfg, auth_cache, health, cb)
  local result = {
    healthy = true,
    configured = true,
    auth_mode = cfg.auth_mode,
    health = health,
    personal = nil,
    personal_usage = nil,
    admin_stats = nil,
    accounts = nil,
    focus_account = nil,
    focus_missing_id = nil,
    auth_error = nil,
    warnings = {},
  }

  local steps = {}
  local finished = false

  local function finish()
    if finished then
      return
    end
    finished = true
    cb(result)
  end

  local function add_get(path, handler)
    steps[#steps + 1] = function(next_step)
      request_authed_json(group, cfg, auth_cache, path, function(data, kind, msg, status)
        local abort = handler(data, kind, msg, status)
        if abort or kind == "outage" or result.auth_error then
          finish()
          return
        end
        next_step()
      end, false, false)
    end
  end

  if cfg.auth_mode == "email_password" then
    add_get("/api/v1/auth/me", function(data, kind, msg)
      if kind then
        if kind == "unauthorized" then
          result.auth_error = msg or "登录认证失效"
          return true
        end
        result.warnings[#result.warnings + 1] = "个人账户: " .. tostring(msg)
        return false
      end
      if type(data) == "table" then
        result.personal = {
          balance = to_num(data.balance, 0),
          frozen_balance = to_num(data.frozen_balance, 0),
          concurrency = to_num(data.concurrency, 0),
          rpm_limit = to_num(data.rpm_limit, 0),
          role = tostring(data.role or "user"),
          email = tostring(data.email or ""),
        }
      end
      return false
    end)

    add_get("/api/v1/usage/dashboard/stats", function(data, kind, msg)
      if kind then
        if kind == "unauthorized" then
          result.auth_error = result.auth_error or msg
          return true
        end
        result.warnings[#result.warnings + 1] = "个人用量: " .. tostring(msg)
        return false
      end
      if type(data) == "table" then
        result.personal_usage = {
          today_requests = to_num(data.today_requests, 0),
          total_requests = to_num(data.total_requests, 0),
          today_tokens = to_num(data.today_tokens, 0),
          total_tokens = to_num(data.total_tokens, 0),
          today_actual_cost = to_num(data.today_actual_cost, 0),
          today_cost = to_num(data.today_cost, 0),
          total_actual_cost = to_num(data.total_actual_cost, 0),
          total_cost = to_num(data.total_cost, 0),
          rpm = to_num(data.rpm, 0),
          tpm = to_num(data.tpm, 0),
          average_duration_ms = to_num(data.average_duration_ms, 0),
          active_api_keys = to_num(data.active_api_keys, 0),
          total_api_keys = to_num(data.total_api_keys, 0),
        }
      end
      return false
    end)
  else
    result.personal = { mode = "admin_key_only" }
  end

  local function parse_admin_stats(data)
    local stats = (type(data) == "table" and type(data.stats) == "table") and data.stats or data
    if type(stats) ~= "table" then
      return nil
    end
    return {
      total_accounts = to_num(stats.total_accounts, 0),
      normal_accounts = to_num(stats.normal_accounts, 0),
      error_accounts = to_num(stats.error_accounts, 0),
      ratelimit_accounts = to_num(stats.ratelimit_accounts, 0),
      overload_accounts = to_num(stats.overload_accounts, 0),
      total_api_keys = to_num(stats.total_api_keys, 0),
      active_api_keys = to_num(stats.active_api_keys, 0),
      today_requests = to_num(stats.today_requests, 0),
      total_requests = to_num(stats.total_requests, 0),
      today_tokens = to_num(stats.today_tokens, 0),
      total_tokens = to_num(stats.total_tokens, 0),
      today_actual_cost = to_num(stats.today_actual_cost, 0),
      today_account_cost = to_num(stats.today_account_cost, 0),
      today_cost = to_num(stats.today_cost, 0),
      total_actual_cost = to_num(stats.total_actual_cost, 0),
      total_account_cost = to_num(stats.total_account_cost, 0),
      total_cost = to_num(stats.total_cost, 0),
      rpm = to_num(stats.rpm, 0),
      tpm = to_num(stats.tpm, 0),
      average_duration_ms = to_num(stats.average_duration_ms, 0),
      active_users = to_num(stats.active_users, 0),
      uptime = to_num(stats.uptime, 0),
    }
  end

  -- 优先调用轻量级 /api/v1/admin/dashboard/stats；非 401/403/outage 失败时串行回退 snapshot-v2
  steps[#steps + 1] = function(next_step)
    request_authed_json(group, cfg, auth_cache, "/api/v1/admin/dashboard/stats", function(data, kind, msg)
      if not kind then
        local parsed = parse_admin_stats(data)
        if parsed then
          result.admin_stats = parsed
          next_step()
          return
        end
      end
      if kind == "unauthorized" then
        result.auth_error = result.auth_error or msg
        finish()
        return
      elseif kind == "outage" then
        result.warnings[#result.warnings + 1] = "全站统计: " .. tostring(msg)
        finish()
        return
      elseif kind == "forbidden" then
        result.warnings[#result.warnings + 1] = "当前账号无管理员全站统计权限"
        next_step()
        return
      end
      request_authed_json(group, cfg, auth_cache,
        "/api/v1/admin/dashboard/snapshot-v2?include_stats=true&include_trend=false&include_model_stats=false",
        function(sdata, skind, smsg)
          if skind then
            if skind == "unauthorized" then
              result.auth_error = result.auth_error or smsg
              finish()
              return
            elseif skind == "outage" then
              result.warnings[#result.warnings + 1] = "全站统计: " .. tostring(smsg)
              finish()
              return
            elseif skind == "forbidden" then
              result.warnings[#result.warnings + 1] = "当前账号无管理员全站统计权限"
            else
              result.warnings[#result.warnings + 1] = "全站统计: " .. tostring(smsg)
            end
          else
            local parsed = parse_admin_stats(sdata)
            if parsed then
              result.admin_stats = parsed
            else
              result.warnings[#result.warnings + 1] = "全站统计: 响应缺少 stats 字段"
            end
          end
          next_step()
        end, false, false)
    end, false, false)
  end

  add_get("/api/v1/admin/accounts?page=1&page_size=50", function(data, kind, msg)
    if kind then
      if kind == "unauthorized" then
        result.auth_error = result.auth_error or msg
        return true
      elseif kind ~= "forbidden" then
        result.warnings[#result.warnings + 1] = "账号池: " .. tostring(msg)
      end
      return false
    end
    local summary, focus, missing_id = normalize_accounts_response(data, cfg.focus_account_id, os.time())
    result.accounts = summary
    result.focus_account = focus
    result.focus_missing_id = missing_id
    return false
  end)

  local idx = 0
  local function run_next()
    if finished or (group and group.is_cancelled()) then
      return
    end
    idx = idx + 1
    local step = steps[idx]
    if not step then
      finish()
      return
    end
    step(run_next)
  end

  run_next()
end

--- 执行一次完整检测与额度拉取
---@param raw_cfg table
---@param auth_cache table
---@param cb fun(result: table)
---@return fun() cancel
function M.fetch_metrics(raw_cfg, auth_cache, cb)
  local cfg, cfg_err = normalize_cfg(raw_cfg)
  if not cfg then
    cb({
      healthy = false,
      configured = false,
      health = {
        ok = false,
        kind = "config",
        reason = cfg_err,
        short_label = "配置错误",
        latency_ms = 0,
      },
    })
    return function() end
  end

  local group = new_group()
  M.check_health(cfg.base_url, cfg.timeout_ms, function(health)
    if not health.ok then
      cb({
        healthy = false,
        configured = has_credentials(cfg),
        auth_mode = cfg.auth_mode,
        health = health,
      })
      return
    end

    if not has_credentials(cfg) then
      cb({
        healthy = true,
        configured = false,
        auth_mode = cfg.auth_mode,
        health = health,
      })
      return
    end

    -- 记录健康检查实际走通的路由，后续业务请求复用同一链路
    cfg.active_route = health.route or (cfg.proxy_mode == "system" and "system" or "direct")

    -- 切换地址或邮箱时清空旧会话 token
    if auth_cache.base_url ~= cfg.base_url
      or (cfg.auth_mode == "email_password" and auth_cache.email ~= cfg.email)
    then
      auth_cache.access_token = nil
      auth_cache.refresh_token = nil
      auth_cache.base_url = cfg.base_url
      auth_cache.email = cfg.email
    end

    if cfg.auth_mode == "email_password" and not auth_cache.access_token then
      login_with_password(group, cfg.base_url, cfg.timeout_ms, cfg.email, cfg.password, auth_cache, cfg.active_route, function(ok, err_msg)
        if not ok then
          cb({
            healthy = true,
            configured = true,
            auth_mode = cfg.auth_mode,
            health = health,
            auth_error = err_msg or "登录失败",
          })
          return
        end
        fetch_all_data(group, cfg, auth_cache, health, cb)
      end)
      return
    end

    fetch_all_data(group, cfg, auth_cache, health, cb)
  end, group, cfg.proxy_mode)

  return group.cancel
end

--- 供偏好设置页「测试连接」按钮使用（不污染主 auth_cache）
---@param raw_cfg table
---@param cb fun(ok: boolean, message: string)
---@return fun() cancel
function M.test_connection(raw_cfg, cb)
  local cfg, cfg_err = normalize_cfg(raw_cfg)
  if not cfg then
    cb(false, cfg_err)
    return function() end
  end

  local group = new_group()
  M.check_health(cfg.base_url, cfg.timeout_ms, function(health)
    if not health.ok then
      cb(false, health.reason)
      return
    end
    if not has_credentials(cfg) then
      cb(false, "服务在线（" .. tostring(health.latency_ms) .. "ms），但凭据未填写完整")
      return
    end
    local temp_cache = {}
    cfg.active_route = health.route or (cfg.proxy_mode == "system" and "system" or "direct")
    local route_label = cfg.active_route == "direct" and "直连" or "系统代理"
    if cfg.auth_mode == "admin_key" then
      request_authed_json(group, cfg, temp_cache,
        "/api/v1/admin/dashboard/stats",
        function(_, kind, msg)
          if kind then
            cb(false, "管理密钥校验失败: " .. tostring(msg))
          else
            cb(true, string.format("连接成功（%s %dms，管理密钥有效）", route_label, health.latency_ms))
          end
        end, true)
    else
      login_with_password(group, cfg.base_url, cfg.timeout_ms, cfg.email, cfg.password, temp_cache, cfg.active_route, function(ok, err_msg)
        if not ok then
          cb(false, tostring(err_msg))
          return
        end
        cb(true, string.format("连接成功（%s %dms，账号登录有效）", route_label, health.latency_ms))
      end)
    end
  end, group, cfg.proxy_mode)

  return group.cancel
end

M.parse_timestamp = parse_timestamp
M.normalize_accounts_response = normalize_accounts_response

return M
