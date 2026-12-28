[CmdletBinding()]
param(
    [string]$RootDir = "",
    [ValidateSet("all", "csharp", "lua")]
    [string]$Core = "all",
    [string]$Branch = "main",
    [switch]$StoreCredential,
    [switch]$Verify
)

$ErrorActionPreference = "Stop"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw "未找到 git 命令，请先安装 Git 并加入 PATH。"
}

function Resolve-TargetRoot([string]$ExplicitRoot) {
    if (-not [string]::IsNullOrWhiteSpace($ExplicitRoot)) {
        if (-not (Test-Path -LiteralPath $ExplicitRoot)) {
            New-Item -ItemType Directory -Path $ExplicitRoot -Force | Out-Null
        }
        return (Resolve-Path -LiteralPath $ExplicitRoot).Path
    }

    $scriptParent = Split-Path -Parent $PSScriptRoot
    $repoLeaf = Split-Path -Leaf $scriptParent
    if ((Test-Path -LiteralPath (Join-Path $scriptParent ".git")) -and
        ($repoLeaf -in @("engine-free-core", "gamecore-csharp", "lua-rpg", "gamecore-lua"))) {
        return (Split-Path -Parent $scriptParent)
    }

    return (Get-Location).Path
}

function Get-PlainToken([switch]$PromptIfMissing) {
    $envToken = $env:GAMECORE_READ_TOKEN
    if (-not [string]::IsNullOrWhiteSpace($envToken)) {
        $trimmed = $envToken.Trim()
        if ($trimmed -match "\s") {
            throw "GAMECORE_READ_TOKEN 不能包含空白或换行字符。"
        }
        return $trimmed
    }

    if (-not $PromptIfMissing) {
        return $null
    }

    $sec = Read-Host "请输入只读 Fine-grained Token (仅内存中读取)" -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        if ([string]::IsNullOrWhiteSpace($plain)) {
            throw "未提供有效的 Token。"
        }
        $trimmed = $plain.Trim()
        if ($trimmed -match "\s") {
            throw "Token 不能包含空白或换行字符。"
        }
        return $trimmed
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Invoke-GitWithAuth([string[]]$GitArgs, [string]$Token) {
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $prevToken = $env:GAMECORE_READ_TOKEN
    $helperScript = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($Token)) {
            $env:GAMECORE_READ_TOKEN = $Token
            $env:GIT_TERMINAL_PROMPT = "0"
            $helperScript = Join-Path ([System.IO.Path]::GetTempPath()) ("gamecore-cred-" + [guid]::NewGuid().ToString("N") + ".sh")
            $scriptBody = "#!/usr/bin/env sh`n" +
                'if [ "$1" = "get" ]; then' + "`n" +
                '  is_github=0' + "`n" +
                '  while IFS= read -r line; do' + "`n" +
                '    case "$line" in' + "`n" +
                '      "host=github.com"|"host=github.com\r") is_github=1 ;;' + "`n" +
                '    esac' + "`n" +
                '  done' + "`n" +
                '  if [ "$is_github" -eq 1 ]; then' + "`n" +
                '    printf "username=x-access-token\npassword=%s\n" "$GAMECORE_READ_TOKEN"' + "`n" +
                '  fi' + "`n" +
                'fi' + "`n"
            [System.IO.File]::WriteAllText($helperScript, $scriptBody, [System.Text.UTF8Encoding]::new($false))
            $helperPosix = $helperScript.Replace("\", "/")
            & git -c "credential.helper=" -c "credential.helper=!$helperPosix" @GitArgs
        }
        else {
            & git @GitArgs
        }

        if ($LASTEXITCODE -ne 0) {
            throw "Git 命令执行失败 (退出码 $LASTEXITCODE): git $($GitArgs -join ' ')"
        }
    }
    finally {
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
        $env:GAMECORE_READ_TOKEN = $prevToken
        if ($null -ne $helperScript -and (Test-Path -LiteralPath $helperScript)) {
            Remove-Item -LiteralPath $helperScript -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($Branch.StartsWith("-") -or [string]::IsNullOrWhiteSpace($Branch)) {
    throw "分支名非法：'$Branch'。"
}

$resolvedRoot = Resolve-TargetRoot $RootDir
$token = Get-PlainToken -PromptIfMissing:$StoreCredential

if ($StoreCredential) {
    $helperConfigured = (& git config --get credential.helper)
    if ([string]::IsNullOrWhiteSpace($helperConfigured)) {
        throw "当前系统未配置 git credential.helper，请先手动配置（如 git config --global credential.helper manager），或改用环境变量 GAMECORE_READ_TOKEN。"
    }

    "protocol=https`nhost=github.com`nusername=x-access-token`npassword=$token`n`n" | & git credential approve
    if ($LASTEXITCODE -ne 0) {
        throw "写入 Git 凭据管理器失败 (退出码 $LASTEXITCODE)。"
    }
    Write-Output "[OK] 已将 github.com 只读凭据写入系统 Git Credential Manager。"
}

$targets = @()
if ($Core -eq "all" -or $Core -eq "csharp") {
    $targets += @{
        Key = "csharp"
        DefaultDir = "gamecore-csharp"
        AltDir = "engine-free-core"
        Url = "https://github.com/elinkos/gamecore-csharp.git"
    }
}
if ($Core -eq "all" -or $Core -eq "lua") {
    $targets += @{
        Key = "lua"
        DefaultDir = "gamecore-lua"
        AltDir = "lua-rpg"
        Url = "https://github.com/elinkos/gamecore-lua.git"
    }
}

$syncedPaths = @{}

foreach ($item in $targets) {
    $defaultPath = Join-Path $resolvedRoot $item.DefaultDir
    $altPath = Join-Path $resolvedRoot $item.AltDir
    $repoPath = if (Test-Path -LiteralPath (Join-Path $altPath ".git")) {
        $altPath
    }
    elseif (Test-Path -LiteralPath (Join-Path $defaultPath ".git")) {
        $defaultPath
    }
    else {
        $defaultPath
    }

    if (Test-Path -LiteralPath (Join-Path $repoPath ".git")) {
        $dirty = & git -C $repoPath status --porcelain
        if ($LASTEXITCODE -ne 0) {
            throw "检查仓库 '$repoPath' 状态失败 (退出码 $LASTEXITCODE)。"
        }
        if (-not [string]::IsNullOrWhiteSpace(($dirty -join ""))) {
            throw "仓库 '$repoPath' 存在未提交改动，已中止同步以避免覆盖本地修改。"
        }

        Write-Output "正在更新 $($item.Key): $repoPath ($Branch)..."
        $refspec = "+refs/heads/${Branch}:refs/remotes/origin/${Branch}"
        Invoke-GitWithAuth -GitArgs @("-C", $repoPath, "fetch", "--prune", "origin", $refspec) -Token $token
        $currentBranch = (& git -C $repoPath rev-parse --abbrev-ref HEAD).Trim()
        if ($currentBranch -ne $Branch) {
            & git -C $repoPath rev-parse --verify "refs/heads/$Branch" *> $null
            if ($LASTEXITCODE -eq 0) {
                Invoke-GitWithAuth -GitArgs @("-C", $repoPath, "checkout", $Branch) -Token $token
            }
            else {
                Invoke-GitWithAuth -GitArgs @("-C", $repoPath, "checkout", "-b", $Branch, "--track", "origin/$Branch") -Token $token
            }
        }
        Invoke-GitWithAuth -GitArgs @("-C", $repoPath, "merge", "--ff-only", "origin/$Branch") -Token $token
    }
    else {
        Write-Output "正在克隆 $($item.Key) 到 $repoPath..."
        Invoke-GitWithAuth -GitArgs @("clone", "--branch", $Branch, "--single-branch", $item.Url, $repoPath) -Token $token
    }

    $sha = (& git -C $repoPath rev-parse --short HEAD).Trim()
    Write-Output "[SYNCED] $($item.Key) -> $repoPath @ $sha"
    $syncedPaths[$item.Key] = $repoPath
}

if ($Verify) {
    if ($syncedPaths.ContainsKey("csharp")) {
        $csDir = $syncedPaths["csharp"]
        $sln = Join-Path $csDir "engine-free-core.sln"
        if (-not (Test-Path -LiteralPath $sln)) {
            throw "未找到 C# 解决方案文件：$sln"
        }
        if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
            throw "未检测到 dotnet CLI，无法完成 C# -Verify 验证。"
        }
        Write-Output "验证 C# 构建与测试 ($csDir)..."
        & dotnet build $sln -c Release --nologo
        if ($LASTEXITCODE -ne 0) {
            throw "C# Release 构建验证失败。"
        }
        & dotnet test $sln -c Release --no-build --filter "Scope!=HostRepo" --nologo
        if ($LASTEXITCODE -ne 0) {
            throw "C# 测试验证失败。"
        }
    }

    if ($syncedPaths.ContainsKey("lua")) {
        $luaDir = $syncedPaths["lua"]
        $runTestsPy = Join-Path $luaDir "scripts/run_tests.py"
        $lupaDir = Join-Path $luaDir "tools/lupa-lua51"
        if (-not (Test-Path -LiteralPath $runTestsPy)) {
            throw "未找到 Lua 测试脚本：$runTestsPy"
        }
        if (-not (Test-Path -LiteralPath $lupaDir)) {
            Write-Warning "缺少 $lupaDir，跳过 Lua 测试验证（可先执行 python -I -m pip install --target $lupaDir lupa）。"
        }
        elseif (-not (Get-Command python -ErrorAction SilentlyContinue)) {
            throw "未检测到 python，无法完成 Lua -Verify 验证。"
        }
        else {
            Write-Output "验证 Lua 测试套件 ($luaDir)..."
            & python -I $runTestsPy -q
            if ($LASTEXITCODE -ne 0) {
                throw "Lua 测试验证失败。"
            }
        }
    }
}
