# 跨机器免账号只读拉取与 AI 协同指南

本指南用于在**未登录个人 GitHub 账号的另一台电脑 / AI 协同环境**中，通过**双仓只读 Fine-grained Token** 随时拉取 `gamecore-csharp` 与 `gamecore-lua` 的最新 `main` 代码。

---

## 1. 创建双仓只读 Fine-grained Token（仅需 30 秒）

在仓库拥有者浏览器打开：`https://github.com/settings/personal-access-tokens/new`

1. **Token name**：例如 `gamecore-readonly-sync`
2. **Expiration**：按需选择过期时间（例如 `30 days` 或 `90 days`）
3. **Repository access**：选择 **Only select repositories**，勾选：
   - `elinkos/gamecore-csharp`
   - `elinkos/gamecore-lua`
4. **Permissions → Repository permissions**：只开启 **`Contents: Read-only`**（其余全部保留 `No access`）
5. 生成并复制 Token（仅提示一次，切勿写入任何 Git 仓库文件或提交记录）。

---

## 2. 另一台机器首次配置与日常更新

仓库已内置同步脚本：
- Windows PowerShell：[scripts/sync-gamecore.ps1](../scripts/sync-gamecore.ps1)
- macOS / Linux Bash：[scripts/sync-gamecore.sh](../scripts/sync-gamecore.sh)

### 方式 A：一次性写入本机系统凭据管理器（推荐，之后可直接 `git pull`）

Windows PowerShell：
```powershell
.\scripts\sync-gamecore.ps1 -StoreCredential
```

macOS / Linux：
```bash
./scripts/sync-gamecore.sh --store-credential
```

脚本会提示隐藏输入 Token，并将其存入系统 Git Credential Manager（不会明文保存到脚本或 `.git/config`）。之后另一台机器及其上的 AI 每次只需运行：
```powershell
.\scripts\sync-gamecore.ps1
```

### 方式 B：不保存凭据，仅通过临时环境变量 `GAMECORE_READ_TOKEN` 同步

Windows PowerShell：
```powershell
$env:GAMECORE_READ_TOKEN = "github_pat_你的只读Token"
.\scripts\sync-gamecore.ps1 -Verify
Remove-Item Env:GAMECORE_READ_TOKEN
```

macOS / Linux：
```bash
GAMECORE_READ_TOKEN="github_pat_你的只读Token" ./scripts/sync-gamecore.sh --verify
```

---

## 3. 直接发给另一台机器 AI 的标准接入提示词模板

把下面这段直接粘贴给另一台机器上的 AI，即可让它自动同步最新核心并按正确模块化轨道构建新游戏：

```text
请先同步并使用我本机上作为上游基础框架的两份私有游戏内核最新 main 分支：
1. 若本地已有 gamecore-csharp / gamecore-lua（或 engine-free-core / lua-rpg），先执行 `scripts/sync-gamecore.ps1`（或 `.sh`）以 `--ff-only` 拉取最新代码；切勿改动这两个上游核心仓库的源码来塞入当前游戏的专有内容。
2. 若我当前做的是 C# / Godot(.NET) / Unity / .NET 多品类新游戏，请遵循 `gamecore-csharp/docs/modular-multi-genre-guide.md` 走轨道 1（`Game.Core.Runtime.ModularGameRuntime` + `ModularRuntimeHost`），只组合需要的能力与自定义 `IGameCapability`，不要把新玩法硬塞进 `Game.Application.GameSession`。
3. 若我当前做的是 Defold / Love2D / GDScript-Lua 多品类新游戏，请使用 `gamecore-lua/kernel/multi/runtime.lua` 与对应 `adapters/`，通过 `game-config.json` 与自定义 capability 按需组合，不要修改旧版 `kernel/init.lua`。
4. 所有具体游戏的关卡、数值配置、剧情与专有逻辑都写在独立的游戏项目目录中。
```
