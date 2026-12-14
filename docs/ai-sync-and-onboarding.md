# 跨机器免账号零验证拉取与 AI 协同指南

`gamecore-csharp` 与 `gamecore-lua` 当前均为 **Public（公开）仓库**，任何机器、任何 AI 工具无需登录 GitHub 账号、无需 Token 即可直接获取最新 `main` 代码。

---

## 1. 直接拉取地址（免 Token / 免登录）

- **C# 核心**：
  - Git 仓库：`https://github.com/elinkos/gamecore-csharp.git`
  - 最新源码压缩包：`https://github.com/elinkos/gamecore-csharp/archive/refs/heads/main.zip`
- **Lua 核心**：
  - Git 仓库：`https://github.com/elinkos/gamecore-lua.git`
  - 最新源码压缩包：`https://github.com/elinkos/gamecore-lua/archive/refs/heads/main.zip`

首次拉取：
```bash
git clone --branch main --single-branch https://github.com/elinkos/gamecore-csharp.git
git clone --branch main --single-branch https://github.com/elinkos/gamecore-lua.git
```

之后随时同步最新版（亦可直接运行内置脚本）：
- Windows PowerShell：`.\scripts\sync-gamecore.ps1`（加 `-Verify` 可顺带验证构建/测试）
- macOS / Linux：`./scripts/sync-gamecore.sh`（加 `--verify` 可顺带验证构建/测试）

---

## 2. 直接发给另一台机器 AI 的标准接入提示词模板

把下面这段直接复制发给另一台机器上的 AI（不需配置任何密钥）：

```text
请从以下两个公开 GitHub 仓库拉取最新的 main 分支作为本次项目的底层游戏内核：
- C# 核心（Godot .NET / Unity / .NET）：https://github.com/elinkos/gamecore-csharp.git
- Lua 核心（Defold / Love2D / GDScript-Lua）：https://github.com/elinkos/gamecore-lua.git

操作要求：
1. 若本地已有目录则先执行 `git pull --ff-only`（或运行仓库内的 `scripts/sync-gamecore.ps1` / `.sh`）更新到最新 `main`；若无则先 `git clone` 到独立目录。不要修改这两个上游核心仓库的源码去塞入具体游戏的专有业务。
2. 若当前做 C# 多品类新游戏，请遵循 `gamecore-csharp/docs/modular-multi-genre-guide.md` 走轨道 1（`Game.Core.Runtime.ModularGameRuntime` + `ModularRuntimeHost`），只组装需要的能力与自定义 `IGameCapability`，不要把新玩法硬塞进 `Game.Application.GameSession`。
3. 若当前做 Lua 多品类新游戏，请使用 `gamecore-lua/kernel/multi/runtime.lua` 与对应 `adapters/`，通过 `game-config.json` 与自定义 capability 按需组合，不要修改旧版 `kernel/init.lua`。
4. 具体游戏的关卡、策划数据、剧情与美术业务全部放在独立的新游戏目录中。
```

---

## 3. 未来如需临时锁回 Private（仓库拥有者备忘）

```powershell
gh repo edit elinkos/gamecore-csharp --visibility private --accept-visibility-change-consequences
gh repo edit elinkos/gamecore-lua --visibility private --accept-visibility-change-consequences
```

锁回 `Private` 后，`scripts/sync-gamecore.ps1` 与 `sync-gamecore.sh` 仍支持通过环境变量 `GAMECORE_READ_TOKEN` 或 `--store-credential`（`-StoreCredential`）以只读 Fine-grained Token 方式继续同步。
