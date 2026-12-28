# NodeLane Island 插件：Sub2API 监控

监控任意 Sub2API 中转服务的存活状态（识别停电、NGINX 5xx 或 HTML 提醒页），并在服务正常时定时拉取 **管理员全站总览（A）** 与 **个人额度（B）**。

## 交付安装包

- [sub2api-monitor-0.1.1.island](dist/sub2api-monitor-0.1.1.island)（已按 NodeLane Island `v0.5.0` 规范完成 Ed25519 签名与验签）

## 安装方式

1. 直接将 `dist/sub2api-monitor-0.1.1.island` **拖到桌面灵动岛或偏好设置窗口**（或双击该文件），确认后完成安装。
2. 点击灵动岛展开体右上角的「设置」图标（或托盘 →「已安装插件」→「Sub2API 监控」）。
3. 进入「**连接与凭据**」→ 点击「**服务连接与认证**」：
   - **邮箱 + 密码（推荐）**：同时获取个人余额/消耗与全站总览/上游账号池，支持 `401` 自动续签与重登。
   - **管理员 API Key**：仅获取全站总览与上游账号池。创建路径：Sub2API 后台 → **系统设置** → **安全与认证** → **管理员访问密钥** → **创建管理密钥**。
4. 点击「测试连接」验证通过后保存（所有密码与密钥经 Windows 凭据管理器加密存储）。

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
node scripts/pack-island.mjs plugins/sub2api-monitor dist/sub2api-monitor-0.1.1.island
node scripts/verify-island.mjs dist/sub2api-monitor-0.1.1.island
```
