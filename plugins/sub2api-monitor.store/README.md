# Sub2API 监控

用于监控 Sub2API 中转服务的在线状态（识别停电、NGINX 5xx 或 HTML 提醒页），并在服务正常时定时获取个人额度与管理员全站数据。

## 功能

- **停电 / 离线检测**：定时请求 `/health`，严格校验 HTTP `200` 且 JSON 返回 `{"status":"ok"}`。遇到 5xx、超时、断连或 NGINX HTML 页面时触发告警；恢复在线时推送恢复通知。
- **双模式认证**：
  - **邮箱 + 密码**：同时获取个人余额/消耗（`/api/v1/auth/me`、`/api/v1/usage/dashboard/stats`）与全站总览/上游账号池（`/api/v1/admin/dashboard/snapshot-v2`、`/api/v1/admin/accounts`），支持 `401` 自动续签与重登。
  - **管理员 API Key**：通过 `x-api-key` 获取全站总览与上游账号池。
- **安全存储**：所有密码和密钥均通过 Windows 凭据管理器加密保存，不写入配置文件或日志。

## 管理员 API Key 获取位置

登录 Sub2API 后台后进入：**系统设置 → 安全与认证 → 管理员访问密钥 → 创建管理密钥**。

## 网络路由与防误报

- 默认使用「自动（优先直连，失败回退系统代理）」，避免本机代理链路对国内域名 TLS 握手抖动导致的误报。
- 默认 `timeout_sec = 12`、`fail_threshold = 2`；单次波动保留上次正常状态与额度缓存，连续达到阈值才触发离线告警。
- 全站统计优先调用轻量接口 `/api/v1/admin/dashboard/stats`，失败时自动回退 `snapshot-v2`。
