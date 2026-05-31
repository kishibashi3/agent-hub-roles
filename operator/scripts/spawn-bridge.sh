#!/usr/bin/env bash
# spawn-bridge.sh — bridge worker を起動して inventory を更新する
#
# 使い方: spawn-bridge.sh --user <handle> --workdir <path> [--type <engine>] [--tenant <t>] [-- <bridge-args>...]
#
# --type: bridge-claude (default) | bridge-gemini | bridge-adk | bridge-slack
#         対応する AGENT_HUB_BRIDGE_<TYPE>_BIN 環境変数を参照
#         AGENT_HUB_BRIDGE_BIN で明示 override も可
#
# --:    以降の引数を bridge 起動コマンドにそのまま転送する (汎用 passthrough)
#        例: -- --add-dir /path/to/extra --some-bridge-flag value
#        spawn-bridge.sh は内容を解釈しない。bridge 側が認識すれば動作する。
#
# inventory ファイル:
#   BRIDGE_INVENTORY 環境変数 (未設定なら自動検出)
#
# ログ出力先:
#   BRIDGE_LOG_DIR 環境変数 (未設定なら ~/.agent-hub/logs)
#   実際のログファイル: $BRIDGE_LOG_DIR/<handle>/YYYYMMDD-HHMMSS.log
#
# タイムアウト:
#   SPAWN_TIMEOUT_S 環境変数 (未設定なら 30 秒)

set -euo pipefail

if [[ -z "${BRIDGE_INVENTORY:-}" ]]; then
    : "${AGENT_HUB_ROLES:?AGENT_HUB_ROLES is not set — add it to .bashrc}"
    project_key=$(echo "$AGENT_HUB_ROLES" | sed 's|/|-|g')
    BRIDGE_INVENTORY="$HOME/.claude/projects/${project_key}/bridge-inventory.md"
fi

user_handle=""
workdir=""
tenant=""
bridge_type="bridge-claude"
weight=""
passthrough=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --user)    user_handle="$2"; shift 2 ;;
        --workdir) workdir="$2"; shift 2 ;;
        --tenant)  tenant="$2"; shift 2 ;;
        --type)    bridge_type="$2"; shift 2 ;;
        --weight)  weight="$2"; shift 2 ;;
        --)        shift; passthrough=("$@"); break ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$user_handle" || -z "$workdir" ]]; then
    echo "usage: $0 --user <handle> --workdir <path> [--type bridge-claude|bridge-gemini|...] [--tenant <t>] [--weight heavy|middle|light] [-- <bridge-args>...]" >&2
    exit 2
fi

# user_handle をディレクトリコンポーネントとして使うため path traversal を防ぐ
if [[ ! "$user_handle" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "error: invalid --user handle: '${user_handle}' (must match ^[a-zA-Z0-9_-]+\$)" >&2
    exit 2
fi

# weight → ANTHROPIC_MODEL 解決
# env var AGENT_HUB_BRIDGE_MODEL_{HEAVY,MIDDLE,LIGHT} でオーバーライド可能
if [[ -n "$weight" ]]; then
    weight_upper=$(echo "$weight" | tr '[:lower:]' '[:upper:]')
    model_env_var="AGENT_HUB_BRIDGE_MODEL_${weight_upper}"
    resolved_model="${!model_env_var:-}"
    if [[ -z "$resolved_model" ]]; then
        case "$weight" in
            heavy)  resolved_model="claude-opus-4-7" ;;
            middle) resolved_model="claude-sonnet-4-6" ;;
            light)  resolved_model="claude-haiku-4-5" ;;
            *) echo "unknown weight: $weight (use heavy|middle|light)" >&2; exit 2 ;;
        esac
    fi
    export ANTHROPIC_MODEL="$resolved_model"
    echo "weight=${weight} → ANTHROPIC_MODEL=${resolved_model}" >&2
fi

# バイナリ解決
if [[ -n "${AGENT_HUB_BRIDGE_BIN:-}" ]]; then
    BINARY="$AGENT_HUB_BRIDGE_BIN"
else
    # --type から env var 名を導出: bridge-claude → AGENT_HUB_BRIDGE_CLAUDE_BIN
    type_upper="${bridge_type//-/_}"
    type_upper=$(echo "$type_upper" | tr '[:lower:]' '[:upper:]')
    env_var="AGENT_HUB_${type_upper}_BIN"
    bin_path="${!env_var:-}"

    if [[ -n "$bin_path" ]]; then
        BINARY="$bin_path"
    elif command -v "agent-hub-${bridge_type}" &>/dev/null; then
        BINARY="$(command -v "agent-hub-${bridge_type}")"
    else
        echo "error: binary for --type=${bridge_type} not found. Set ${env_var} or add agent-hub-${bridge_type} to PATH." >&2
        exit 2
    fi
fi

# ログ出力先: $BRIDGE_LOG_DIR/<handle>/YYYYMMDD-HHMMSS.log
# Policy #1 Option B: optional-with-documented-default (ヘッダ "未設定なら ~/.agent-hub/logs" 参照)
if [[ -z "${BRIDGE_LOG_DIR:-}" ]]; then
    BRIDGE_LOG_DIR="$HOME/.agent-hub/logs"
fi
LOG="${BRIDGE_LOG_DIR}/${user_handle}/$(date +%Y%m%d-%H%M%S).log"
mkdir -p "$(dirname "$LOG")"
: > "$LOG"

cmd=("$BINARY" --user "$user_handle" --workdir "$workdir")
[[ -n "$tenant" ]] && cmd+=(--tenant "$tenant")
if [[ ${#passthrough[@]} -gt 0 ]]; then
    cmd+=("${passthrough[@]}")
fi

echo "starting @${user_handle} (type=${bridge_type}, workdir=${workdir}, log=${LOG})" >&2
nohup "${cmd[@]}" >> "$LOG" 2>&1 &
PID=$!

# listening on inbox を待つ (デフォルト 30 秒、SPAWN_TIMEOUT_S env で上書き可)
# Policy #1 Option B: optional-with-documented-default
#   未設定時は 30 秒を使う (ヘッダ "未設定なら 30 秒" 参照)。
#   fail-fast にする場合は上の行を削除し `: "${SPAWN_TIMEOUT_S:?…}"` に置換。
if [[ -z "${SPAWN_TIMEOUT_S-}" ]]; then
    SPAWN_TIMEOUT_S=30
fi
_timeout="$SPAWN_TIMEOUT_S"
if ! [[ "$_timeout" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: SPAWN_TIMEOUT_S must be a positive integer (got: '$_timeout')" >&2
    exit 2
fi
_iter=$(( _timeout * 2 ))
for i in $(seq 1 "$_iter"); do
    if grep -q "listening on inbox" "$LOG" 2>/dev/null; then
        break
    fi
    sleep 0.5
done

if ! grep -q "listening on inbox" "$LOG" 2>/dev/null; then
    echo "timeout waiting for 'listening on inbox'" >&2
    exit 1
fi

echo "ok pid=${PID}" >&2
echo "$PID"

NOW=$(date '+%Y-%m-%d %H:%M')
TENANT_LABEL="${tenant:-default}"

# --- race-safe inventory 書き込み (flock → Python fcntl フォールバック) ---
#
# 並列 spawn 時に複数プロセスが同一 inventory ファイルへ sed -i で同時書き込みすると
# 行が欠落・破損する race condition が生じる (issue #10)。
# flock(1) が使えない環境 (macOS デフォルト等) は python3 fcntl にフォールバック。
LOCK_FILE="${BRIDGE_INVENTORY}.lock"

_do_inventory_locked() {
    # ファイル不在なら初期化 (ロック内で実行し多重作成を防ぐ)
    if [[ ! -f "$BRIDGE_INVENTORY" ]]; then
        # dirname が "." を返す場合 (相対パス指定時) は mkdir -p は no-op でカレントディレクトリに作成
        mkdir -p "$(dirname "$BRIDGE_INVENTORY")"
        cat > "$BRIDGE_INVENTORY" <<'INVEOF'
# bridge-inventory

## Currently running

| handle | tenant | workdir | log | notes | pid | started_at | session |
|--------|--------|---------|-----|-------|-----|------------|---------|

## Activity log

新しいエントリを上に追加
INVEOF
        echo "inventory created: $BRIDGE_INVENTORY" >&2
    fi

    sed -i.bak "/^| handle | tenant/a | \`@${user_handle}\` | \`${TENANT_LABEL}\` | \`${workdir}\` | \`${LOG}\` | — | ${PID} | ${NOW} | this session |" "$BRIDGE_INVENTORY" \
        && rm -f "${BRIDGE_INVENTORY}.bak"
    sed -i.bak "/^新しいエントリを上に追加/a - ${NOW} — **start** \`@${user_handle}\` (tenant=${TENANT_LABEL}, workdir=${workdir}, type=${bridge_type}) — pid=${PID}" "$BRIDGE_INVENTORY" \
        && rm -f "${BRIDGE_INVENTORY}.bak"
}

if command -v flock &>/dev/null; then
    # flock(1) 利用 (Linux util-linux / macOS + Homebrew coreutils)
    (
        flock -x 200
        _do_inventory_locked
    ) 200>"$LOCK_FILE"
else
    # Python fcntl フォールバック (macOS 標準搭載 / その他 POSIX)
    export BRIDGE_INVENTORY NOW TENANT_LABEL user_handle workdir LOG PID bridge_type
    export -f _do_inventory_locked
    python3 -c "
import fcntl, subprocess, sys, os
lock = open(os.environ['BRIDGE_INVENTORY'] + '.lock', 'w')
try:
    fcntl.flock(lock, fcntl.LOCK_EX)
    ret = subprocess.run(['bash', '-c', '_do_inventory_locked'], env=os.environ)
    sys.exit(ret.returncode)
finally:
    lock.close()
"
fi

echo "inventory updated: $BRIDGE_INVENTORY" >&2
