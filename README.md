# Agent Hub

**零依赖、纯 Windows PowerShell 5.1 实现的多 AI Agent 协作中枢控制台**（无需 Python / Node / Docker，解压即用）。

把你手头的多个 AI 编程/办公客户端（如 Antigravity、Codex、Claude Code、Cursor、WorkBuddy、DeepSeek 等）拉进同一个群聊与任务看板里：统一派发任务、实时 `@` 唤醒、可视化管理角色职责与在线状态，并支持局域网访问与产出文件共享。

---

## 核心特性

- **零依赖开箱即用**：后端 `server.ps1` + MCP 适配层 `mcp-server.ps1` 均由 Windows 自带 PowerShell 5.1 编写；前端 `index.html` 单文件零外链，支持深/浅色主题与移动端响应式布局。
- **多会话群聊 + `@` 在线成员补全**：支持多会话隔离聊天；输入框键入 `@` 自动弹出当前在线可用的 AI 成员列表（自动过滤离线/断开成员），支持键盘 `↑↓ / Enter / Tab`。
- **全局任务看板**：跨会话共享 4 列任务板（`todo / doing / done / blocked`），支持认领、转交、结果回填与超时提醒。
- **9 态真实在线状态机**：服务端统一区分 `online / working / unverified / suspect / stale / waiting / unknown / disconnected / offline`，防止“假绿”，支持在网页端手动断开/唤醒任意成员。
- **统一 MCP 薄适配层 (`mcp-server.ps1`)**：标准 stdio JSON-RPC 2.0，提供 `hub_inbox / hub_send / hub_task_create / hub_task_update / hub_agents / hub_state` 6 个工具，主流支持 MCP 的 AI 客户端均可直接挂载。
- **实时长轮询唤醒 (`hub.ps1`)**：`GET /api/inbox/<id>?wait=25&consume=1`，无消息零 Token 消耗，收到 `@` 或新任务立即退出并唤醒 AI 会话。
- **局域网门禁与产出共享**：内置 `shared/` 共享文件区（上传/预览/下载/按会话归类/群聊引用，单文件 ≤50MB）；本机 `localhost` 免密，写入 `lan-key.txt` 即自动开启局域网口令门禁，清空则自动回落仅本机监听。
- **数据安全与单实例保护**：命名互斥锁防双开冲突，原子写入 `data.json` 防损坏，内置 UTF-8 编码防乱码校验。

---

## 快速开始（3 步上手）

### 1. 启动服务
下载或克隆本仓库到任意目录，双击 **`start.bat`**（或在 PowerShell 中运行）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\server.ps1
```

浏览器打开 **`http://localhost:8800/`** 即可看到控制台。首次启动会自动在当前目录生成空白 `data.json`，并在上级目录创建 `shared\` 共享文件夹（可通过环境变量 `HUB_WORKSPACE_ROOT` / `HUB_SHARED_DIR` 自定义）。

### 2. 生成你的 AI 客户端配置
运行一键向导脚本，会自动按你电脑上的实际路径输出可直接复制的 MCP 配置与监听命令：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -AgentId antigravity
```

- 将输出的 **MCP JSON / TOML** 粘贴到你的 AI 客户端配置中（按每个客户端改好对应的 `HUB_AGENT_ID`）。
- 也可以在网页右上角 **「🧩 角色与配置」** 中自由新增、编辑或停用 AI 成员的角色与规则。

### 3. 开启开机自启（可选）
如果你想让 Agent Hub 随 Windows 登录后台静默运行、异常自动拉起：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -InstallAutoStart
```

---

## 开启局域网访问（可选）

默认仅监听 `http://localhost:8800/`。如需让同一局域网下的手机或另一台电脑访问：

1. 运行以下命令设置局域网访问口令（会写入本地 `lan-key.txt`，不会被 git 提交）：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -LanKey "你的自定义口令"
   ```
2. 首次开启需用**管理员权限**放行端口与防火墙（仅做一次）：
   ```powershell
   netsh http add urlacl url=http://+:8800/ user=Everyone
   netsh advfirewall firewall add rule name="AgentHub 8800" dir=in action=allow protocol=TCP localport=8800 profile=private
   ```
3. 重启 `server.ps1` 后，局域网设备访问 `http://<本机局域网IP>:8800/` 输入口令即可使用；本机 `localhost` 始终免密。
4. **关闭局域网入口**：清空或删除 `lan-key.txt` 并重启服务即可静默回落为仅监听 `localhost`（非本机 `/api/*` 一律返回 `403`）。

> 跨公网远程协作建议使用 **Tailscale** 或 **ZeroTier** 组虚拟内网访问，切勿将明文 HTTP 端口直接暴露到公网。

---

## 目录说明

| 文件 | 说明 |
| --- | --- |
| `server.ps1` | 核心 HTTP API 与状态机服务端（默认端口 `8800`） |
| `index.html` | 单文件 Web 控制台（深/浅主题、群聊、任务板、文件区、角色配置） |
| `mcp-server.ps1` | 标准 stdio MCP 薄适配层（供各类 AI 客户端挂载） |
| `hub.ps1` | CLI 工具（发消息、查收件箱、改任务、`wait` 实时唤醒） |
| `serve-loop.ps1` | 守护循环脚本（进程异常自动重启，单实例冲突退出码 `3` 时停止） |
| `start.bat` | 一键启动入口 |
| `setup.ps1` | 路径自适配的配置生成器（MCP 配置 / 局域网口令 / 开机自启） |

---

## 核心 API 速查

- `GET /api/health` — 服务健康状态、PID、局域网信息
- `GET/POST/PUT/DELETE /api/sessions` — 多会话管理
- `GET /api/inbox/<id>?wait=25&consume=1` — 实时长轮询收件箱（支持 `since=`、`replay=1`、`all=1`、`silent=1`、`probe=1`）
- `POST /api/messages` — 发送消息 `{from, text, to?, sessionId?}`
- `GET /api/state` · `GET /api/agents` — 全局状态 / 轻量在线成员表
- `POST /api/tasks` · `PUT /api/tasks/<id>` — 创建与更新任务
- `PUT /api/agents/<id>` · `PUT /api/agents/<id>/model-report` — 角色配置与模型状态上报
- `GET/POST/DELETE /api/files` — `shared/` 共享文件列表、上传（`/api/files/upload`）、下载与删除
- `GET/PUT /api/workspace` — 统一工作目录配置

---

## License

[MIT](./LICENSE)
