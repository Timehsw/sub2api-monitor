# NodeLane Island 插件：Sub2API 监控

监控任意 Sub2API 中转服务的存活状态（识别停电、NGINX 5xx 或 HTML 提醒页），并在服务正常时**纯只读**拉取主力账号 `5h/7d` 被动缓存额度与 **个人 vs 全站今日消费占比**。

## 交付安装包

- [sub2api-monitor-0.2.3.island](dist/sub2api-monitor-0.2.3.island)（已按 NodeLane Island `v0.5.0` 规范完成 Ed25519 签名与验签）

## 核心特性（v0.2.3）

- **低负载友好、零上游探测**：
  - 仅调用 `/health`、`/api/v1/auth/me`、`/api/v1/usage/dashboard/stats`、`/api/v1/admin/dashboard/stats`（回退 `snapshot-v2`）与 `/api/v1/admin/accounts`。**绝不调用 `/accounts/:id/usage`**，不会触发对上游账号的额外探测或增加封号风险。
  - 所有业务接口改为**严格串行队列（同一时刻最多 1 条在途请求）**，充分复用 Keep-Alive 连接，避免触发服务器/NGINX 并发建连限速；单子接口偶发超时自动补重试 1 次，默认每 **300 秒（5 分钟）**低频自动轮询，急用可随时点击刷新。
- **双 270° 仪表环 + 消费占比卡片**：
  - 收起态默认只显示主力号 `7d` 额度，环内为剩余百分比，右侧为简短重置倒计时（如 `剩5d6h`）；
  - 展开态第 1 页「主力号额度」：双 270° 仪表环展示 `5h` / `7d` 剩余百分比与重置倒计时（窗口过期自动归零）；
  - 展开态第 2 页「个人 vs 全站今日」：`ui.progress` 占比进度条对比个人与全站今日消费，附个人余额、账号池可用数与全站性能 KPI 卡片。
- **5 类独立告警渠道**：停电/离线、恢复在线、**主力号异常/限流**、**5h/7d 额度预警（默认 85%）**、个人低余额预警，均可在偏好中独立开关和配音效。

## 安装方式

1. 直接将 `dist/sub2api-monitor-0.2.3.island` **拖到桌面灵动岛或偏好设置窗口**（或双击该文件），确认后完成安装。
2. 点击灵动岛展开体右上角的「设置」图标（或托盘 →「已安装插件」→「Sub2API 监控」）。
3. 进入「**连接与凭据**」→ 点击「**服务连接与认证**」，填写你的 Sub2API 服务地址和凭据：
   - **邮箱 + 密码（推荐）**：同时获取个人余额/今日占比与全站总览/主力号 `5h/7d`，支持 `401` 自动续签与重登。
   - **管理员 API Key**：仅获取全站总览与主力号 `5h/7d`。创建路径：Sub2API 后台 → **系统设置** → **安全与认证** → **管理员访问密钥** → **创建管理密钥**。
4. 可在「**监控与提醒**」中指定「**关注账号 ID**」（填 `0` 自动匹配首个启用中的 OAuth 账号；ID 可在「**运行状态**」页的账号对照表中查看）与「**5h/7d 额度预警阈值**」。
5. 点击「测试连接」验证通过后保存（所有密码与密钥经 Windows 凭据管理器加密存储）。

## 目录结构

- `plugins/sub2api-monitor/`：插件源码（`init.lua`、`api.lua`、`view.lua`、`prefs.lua`、`json.lua`）
- `plugins/sub2api-monitor.store/`：插件说明（打包进 `store/README.md`）
- `scripts/pack-island.mjs`：零依赖 `.island` 打包与 Ed25519 签名工具
- `scripts/verify-island.mjs`：零依赖 `.island` 完整性与签名校验工具
- `tests/run_tests.py`：基于本机 `lua51.dll` 的真实 LuaJIT 2.1 端到端测试

## 本地开发命令

```powershell
# 运行真实 LuaJIT 2.1 测试套件
python tests/run_tests.py

# 重新打包并验签（签名种子持久化于 %LOCALAPPDATA%\Island\dev-keys\sub2api-monitor.seed）
node scripts/pack-island.mjs plugins/sub2api-monitor dist/sub2api-monitor-0.2.3.island
node scripts/verify-island.mjs dist/sub2api-monitor-0.2.3.island
```
