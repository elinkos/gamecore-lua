#!/usr/bin/env sh
set -eu
if (set -o pipefail) 2>/dev/null; then
  set -o pipefail
fi

ROOT_DIR=""
CORE="all"
BRANCH="main"
STORE_CREDENTIAL=0
VERIFY=0

usage() {
  printf '%s\n' \
    "用法: sync-gamecore.sh [选项]" \
    "  --root <dir>             存放/更新仓库的父目录（默认自动探测同级目录或当前目录）" \
    "  --core <all|csharp|lua>  同步范围（默认 all）" \
    "  --branch <name>          目标分支（默认 main）" \
    "  --store-credential       将只读 Token 存入系统 Git credential helper（一次配置后可省略 GAMECORE_READ_TOKEN）" \
    "  --verify                 同步完成后执行本地基础编译/测试冒烟" \
    "  -h, --help               显示帮助"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root) ROOT_DIR="${2:?缺少 --root 参数}"; shift 2 ;;
    --core) CORE="${2:?缺少 --core 参数}"; shift 2 ;;
    --branch) BRANCH="${2:?缺少 --branch 参数}"; shift 2 ;;
    --store-credential) STORE_CREDENTIAL=1; shift ;;
    --verify) VERIFY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$CORE" in
  all|csharp|lua) ;;
  *) echo "--core 仅支持 all / csharp / lua" >&2; exit 2 ;;
esac

command -v git >/dev/null 2>&1 || { echo "未找到 git 命令。" >&2; exit 1; }

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_PARENT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
REPO_LEAF="$(basename "$REPO_PARENT")"

if [ -z "$ROOT_DIR" ]; then
  if [ -d "$REPO_PARENT/.git" ] && { [ "$REPO_LEAF" = "engine-free-core" ] || [ "$REPO_LEAF" = "gamecore-csharp" ] || [ "$REPO_LEAF" = "lua-rpg" ] || [ "$REPO_LEAF" = "gamecore-lua" ]; }; then
    ROOT_DIR="$(dirname "$REPO_PARENT")"
  else
    ROOT_DIR="$(pwd)"
  fi
fi
mkdir -p "$ROOT_DIR"
case "$BRANCH" in
  ""|-*) echo "分支名非法: '$BRANCH'" >&2; exit 2 ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$ROOT_DIR" && pwd)"

TOKEN="${GAMECORE_READ_TOKEN:-}"
if [ -n "$TOKEN" ]; then
  case "$TOKEN" in
    *[[:space:]]*) echo "GAMECORE_READ_TOKEN 不能包含空白或换行字符。" >&2; exit 2 ;;
  esac
elif [ "$STORE_CREDENTIAL" -eq 1 ]; then
  printf "请输入只读 Fine-grained Token: " >&2
  trap 'stty echo 2>/dev/null || true' EXIT
  trap 'stty echo 2>/dev/null || true; exit 130' INT TERM
  stty -echo 2>/dev/null || true
  IFS= read -r TOKEN
  stty echo 2>/dev/null || true
  trap - EXIT INT TERM
  printf "\n" >&2
  [ -n "$TOKEN" ] || { echo "未提供有效 Token。" >&2; exit 2; }
  case "$TOKEN" in
    *[[:space:]]*) echo "Token 不能包含空白或换行字符。" >&2; exit 2 ;;
  esac
fi

if [ "$STORE_CREDENTIAL" -eq 1 ]; then
  if [ -z "$(git config --get credential.helper || true)" ]; then
    echo "当前系统未配置 git credential.helper，请先配置 osxkeychain/libsecret/store，或改用 GAMECORE_READ_TOKEN 环境变量。" >&2
    exit 1
  fi
  printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=%s\n\n' "$TOKEN" | git credential approve
  echo "[OK] 已将 github.com 只读凭据写入 Git Credential Helper。"
fi

run_git() {
  if [ -n "$TOKEN" ]; then
    GAMECORE_READ_TOKEN="$TOKEN" GIT_TERMINAL_PROMPT=0 \
      git -c "credential.helper=" \
          -c 'credential.helper=!f() { if [ "$1" = "get" ]; then cr=$(printf "\r"); is_gh=0; while IFS= read -r l; do [ "${l%"$cr"}" = "host=github.com" ] && is_gh=1; done; [ "$is_gh" -eq 1 ] && printf "username=x-access-token\npassword=%s\n" "$GAMECORE_READ_TOKEN"; fi; }; f' \
          "$@"
  else
    git "$@"
  fi
}

SYNCED_CSHARP=""
SYNCED_LUA=""

sync_one() {
  key="$1"
  default_dir="$2"
  alt_dir="$3"
  url="$4"

  if [ -d "$ROOT_DIR/$alt_dir/.git" ]; then
    repo_path="$ROOT_DIR/$alt_dir"
  elif [ -d "$ROOT_DIR/$default_dir/.git" ]; then
    repo_path="$ROOT_DIR/$default_dir"
  else
    repo_path="$ROOT_DIR/$default_dir"
  fi

  if [ -d "$repo_path/.git" ]; then
    status_out="$(git -C "$repo_path" status --porcelain)"
    if [ -n "$status_out" ]; then
      echo "仓库 '$repo_path' 存在未提交改动，已中止同步。" >&2
      exit 1
    fi
    echo "正在更新 $key: $repo_path ($BRANCH)..."
    run_git -C "$repo_path" fetch --prune origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
    current_branch="$(git -C "$repo_path" rev-parse --abbrev-ref HEAD)"
    if [ "$current_branch" != "$BRANCH" ]; then
      if git -C "$repo_path" rev-parse --verify "refs/heads/$BRANCH" >/dev/null 2>&1; then
        run_git -C "$repo_path" checkout "$BRANCH"
      else
        run_git -C "$repo_path" checkout -b "$BRANCH" --track "origin/$BRANCH"
      fi
    fi
    run_git -C "$repo_path" merge --ff-only "origin/$BRANCH"
  else
    echo "正在克隆 $key 到 $repo_path..."
    run_git clone --branch "$BRANCH" --single-branch "$url" "$repo_path"
  fi

  sha="$(git -C "$repo_path" rev-parse --short HEAD)"
  echo "[SYNCED] $key -> $repo_path @ $sha"
  if [ "$key" = "csharp" ]; then
    SYNCED_CSHARP="$repo_path"
  elif [ "$key" = "lua" ]; then
    SYNCED_LUA="$repo_path"
  fi
}

if [ "$CORE" = "all" ] || [ "$CORE" = "csharp" ]; then
  sync_one "csharp" "gamecore-csharp" "engine-free-core" "https://github.com/elinkos/gamecore-csharp.git"
fi

if [ "$CORE" = "all" ] || [ "$CORE" = "lua" ]; then
  sync_one "lua" "gamecore-lua" "lua-rpg" "https://github.com/elinkos/gamecore-lua.git"
fi

if [ "$VERIFY" -eq 1 ]; then
  if [ -n "$SYNCED_CSHARP" ]; then
    [ -f "$SYNCED_CSHARP/engine-free-core.sln" ] || { echo "未找到 C# 解决方案文件。" >&2; exit 1; }
    command -v dotnet >/dev/null 2>&1 || { echo "未检测到 dotnet CLI，无法完成 --verify 验证。" >&2; exit 1; }
    dotnet build "$SYNCED_CSHARP/engine-free-core.sln" -c Release --nologo
    dotnet test "$SYNCED_CSHARP/engine-free-core.sln" -c Release --no-build --filter "Scope!=HostRepo" --nologo
  fi
  if [ -n "$SYNCED_LUA" ]; then
    [ -f "$SYNCED_LUA/scripts/run_tests.py" ] || { echo "未找到 Lua 测试脚本。" >&2; exit 1; }
    if [ ! -d "$SYNCED_LUA/tools/lupa-lua51" ]; then
      echo "[WARN] 缺少 tools/lupa-lua51，跳过 Lua 测试验证。" >&2
    else
      command -v python3 >/dev/null 2>&1 || { echo "未检测到 python3，无法完成 --verify 验证。" >&2; exit 1; }
      python3 -I "$SYNCED_LUA/scripts/run_tests.py" -q
    fi
  fi
fi
