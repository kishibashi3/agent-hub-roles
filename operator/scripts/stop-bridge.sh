#!/usr/bin/env bash
# stop-bridge.sh — bridge worker を停止して inventory を更新する
#
# 使い方:
#   stop-bridge.sh --user <handle>   # 単体停止
#   stop-bridge.sh --all             # inventory 記載の全 bridge を一括停止
#   stop-bridge.sh --dead            # hub 切断中 (dead marker あり) の bridge を一括停止
#
# --all モード:
#   inventory の "Currently running" テーブルに載っている全 handle を停止する。
#   hub crash 後に全 bridge を一掃する場合などに使用する (issue #9)。
#
# --dead モード:
#   circuit breaker が書いた /tmp/agent-hub-bridge-*.dead マーカーを検索し、
#   対応するプロセスを kill して inventory を更新する (issue #9)。
#   hub が生きている bridge には触れない。
#   設計参考: kishibashi3/agent-hub-bridges#86
#
# 環境変数:
#   BRIDGE_INVENTORY   inventory ファイルの絶対パス (省略時は AGENT_HUB_ROLES から自動検出)
#   AGENT_HUB_ROLES    自動検出用 — パスを '-' で置換して .claude/projects/ の key にする

set -euo pipefail

# ---------------------------------------------------------------------------
# inventory ファイルのパス解決
# ---------------------------------------------------------------------------
if [[ -z "${BRIDGE_INVENTORY:-}" ]]; then
    : "${AGENT_HUB_ROLES:?AGENT_HUB_ROLES is not set — add it to .bashrc}"
    project_key=$(echo "$AGENT_HUB_ROLES" | sed 's|/|-|g')
    BRIDGE_INVENTORY="$HOME/.claude/projects/${project_key}/bridge-inventory.md"
fi

# ---------------------------------------------------------------------------
# 引数パース
# ---------------------------------------------------------------------------
mode="user"
user_handle=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --user)
            user_handle="$2"
            mode="user"
            shift 2
            ;;
        --all)
            mode="all"
            shift
            ;;
        --dead)
            mode="dead"
            shift
            ;;
        -h|--help)
            echo "usage: $0 --user <handle>" >&2
            echo "       $0 --all" >&2
            echo "       $0 --dead" >&2
            echo "" >&2
            echo "  --user <handle>  指定 bridge を停止して inventory を更新する" >&2
            echo "  --all            inventory に記載された全 bridge を一括停止する" >&2
            echo "  --dead           dead marker (/tmp/agent-hub-bridge-*.dead) の" >&2
            echo "                   bridge を一括 kill して inventory を更新する" >&2
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            echo "usage: $0 --user <handle> | --all | --dead" >&2
            exit 2
            ;;
    esac
done

# ---------------------------------------------------------------------------
# helper: handle の形式を検証する (sed injection 防止)
# handle は英数字・ハイフン・アンダースコアのみ許可する。
# ---------------------------------------------------------------------------
_validate_handle() {
    local h="$1"
    if [[ -z "$h" ]]; then
        echo "error: handle is empty" >&2
        return 1
    fi
    if [[ ! "$h" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "error: invalid handle format: '${h}' (must match [a-zA-Z0-9_-]+)" >&2
        return 1
    fi
}

# ---------------------------------------------------------------------------
# helper: bridge を 1 件停止して inventory を更新する
# ---------------------------------------------------------------------------
_stop_one() {
    local handle="$1"
    local reason="${2:-manual}"

    _validate_handle "$handle" || return 1

    local PID=""
    PID=$(pgrep -f "agent-hub-bridge-claude --user ${handle} " | head -1 || true)

    if [[ -z "$PID" ]]; then
        echo "info: @${handle} — no running process found" >&2
    else
        if kill "$PID" 2>/dev/null; then
            echo "killed @${handle} (pid=${PID})" >&2
        else
            echo "warning: kill failed for @${handle} (pid=${PID})" >&2
        fi
    fi

    # inventory 更新
    if [[ -f "$BRIDGE_INVENTORY" ]]; then
        local NOW
        NOW=$(date '+%Y-%m-%d %H:%M')

        # BSD sed 互換: -i.bak で macOS/BSD sed に対応し、即 .bak 削除 (PR #11 参照)
        sed -i.bak "/\`@${handle}\`/d" "$BRIDGE_INVENTORY" \
            && rm -f "${BRIDGE_INVENTORY}.bak"
        sed -i.bak "/^新しいエントリを上に追加/a - ${NOW} — **stop** \`@${handle}\` — ${reason} (pid=${PID:-unknown})" \
            "$BRIDGE_INVENTORY" \
            && rm -f "${BRIDGE_INVENTORY}.bak"

        echo "inventory updated: $BRIDGE_INVENTORY" >&2
    fi

    # dead marker が残っていれば削除
    local dead_marker="/tmp/agent-hub-bridge-${handle}.dead"
    if [[ -f "$dead_marker" ]]; then
        rm -f "$dead_marker"
        echo "removed dead marker: $dead_marker" >&2
    fi
}

# ---------------------------------------------------------------------------
# --all モード: inventory に記載された全 bridge を停止
# ---------------------------------------------------------------------------
if [[ "$mode" == "all" ]]; then
    if [[ ! -f "$BRIDGE_INVENTORY" ]]; then
        echo "info: inventory not found — no bridges to stop" >&2
        exit 0
    fi

    # "Currently running" テーブルから handle を抽出
    # テーブル行フォーマット: | `@handle` | `tenant` | ...
    # bash 3.2 互換: mapfile は使わず while read で配列に積む
    handles=()
    while IFS= read -r h; do
        [[ -n "$h" ]] && handles+=("$h")
    done < <(
        grep -E '^\| `@[a-zA-Z0-9_-]+`' "$BRIDGE_INVENTORY" \
            | sed 's/^| `@\([a-zA-Z0-9_-]*\)`.*/\1/' \
            || true
    )

    if [[ ${#handles[@]} -eq 0 ]]; then
        echo "info: no bridges found in inventory" >&2
        exit 0
    fi

    count=0
    for handle in "${handles[@]}"; do
        echo "stopping bridge: @${handle}" >&2
        _stop_one "$handle" "all stop" || {
            echo "warning: failed to stop @${handle}, skipping" >&2
            continue
        }
        (( count++ )) || true
    done

    echo "done: stopped ${count} bridge(s)" >&2
    exit 0
fi

# ---------------------------------------------------------------------------
# --dead モード: dead marker を持つ bridge を一括終了
# ---------------------------------------------------------------------------
if [[ "$mode" == "dead" ]]; then
    # nullglob で 0 件でもエラーにしない
    shopt -s nullglob
    dead_files=(/tmp/agent-hub-bridge-*.dead)
    shopt -u nullglob

    if [[ ${#dead_files[@]} -eq 0 ]]; then
        echo "info: no dead bridges found (no /tmp/agent-hub-bridge-*.dead files)" >&2
        exit 0
    fi

    count=0
    for dead_file in "${dead_files[@]}"; do
        [[ -f "$dead_file" ]] || continue

        # ファイル名から handle を取得:
        #   /tmp/agent-hub-bridge-reviewer.dead → reviewer
        local_handle=$(basename "$dead_file" .dead)
        local_handle="${local_handle#agent-hub-bridge-}"

        echo "processing dead bridge: @${local_handle} (marker=${dead_file})" >&2
        _stop_one "$local_handle" "dead bridge cleanup" || {
            echo "warning: failed to stop @${local_handle}, skipping" >&2
            continue
        }
        (( count++ )) || true
    done

    echo "done: cleaned up ${count} dead bridge(s)" >&2
    exit 0
fi

# ---------------------------------------------------------------------------
# --user モード: 単体停止
# ---------------------------------------------------------------------------
if [[ -z "$user_handle" ]]; then
    echo "error: --user <handle> is required" >&2
    echo "usage: $0 --user <handle>" >&2
    echo "       $0 --all" >&2
    echo "       $0 --dead" >&2
    exit 2
fi

_stop_one "$user_handle" "manual stop"
