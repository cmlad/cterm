#!/usr/bin/env bash
set -euo pipefail

# Lightweight client for cterm's --control-socket NDJSON Unix socket.
# Usage:
#   Scripts/cterm-ctl.sh <socket> ping
#   Scripts/cterm-ctl.sh <socket> state
#   Scripts/cterm-ctl.sh <socket> wait_idle [timeout_ms]        (alias: wait-idle)
#   Scripts/cterm-ctl.sh <socket> action <name> [extra_json]
#   Scripts/cterm-ctl.sh <socket> screenshot <path.png> [window|content|pane|tsp|tabbar] [view|window|content|screencapture]
#   Scripts/cterm-ctl.sh <socket> audit [window|content|pane|tsp|tabbar]
#   Scripts/cterm-ctl.sh <socket> send_pty <text>              (alias: send-pty)
#   Scripts/cterm-ctl.sh <socket> inject_tsp <payload>         (alias: inject-tsp)
#   Scripts/cterm-ctl.sh <socket> dump_tsp <out.json>          (alias: dump-tsp)
#   Scripts/cterm-ctl.sh <socket> key <chars> [key_code] [modifiers_csv]
#   Scripts/cterm-ctl.sh <socket> click <target> <x> <y> [button]
#   Scripts/cterm-ctl.sh <socket> click-node <node_id> [target] [button]
#   Scripts/cterm-ctl.sh <socket> hover <target> <x> <y> | hover clear | hover-node <node_id> [target]
#   Scripts/cterm-ctl.sh <socket> scroll <target> <dy> [dx]
#   Scripts/cterm-ctl.sh <socket> drag <target> <from_x> <from_y> <to_x> <to_y> [steps]
#   Scripts/cterm-ctl.sh <socket> read_terminal [viewport|active|screen|selection]  (alias: read-terminal)
#   Scripts/cterm-ctl.sh <socket> view_tree [window|content|pane|tsp|tabbar] [max_depth] (alias: view-tree)
#   Scripts/cterm-ctl.sh <socket> raw '<json>'

if [ $# -lt 2 ]; then
  echo "Usage: $0 <control-socket> <ping|state|wait_idle|action|screenshot|audit|send_pty|inject_tsp|key|click|click-node|hover|hover-node|scroll|drag|read_terminal|view_tree|raw> [args...]" >&2
  exit 2
fi

SOCK="$1"
CMD="$2"
shift 2

send_json() {
  local payload="$1"
  local with_close
  with_close="$(jq -c '. + {"close": true}' <<<"$payload")"
  printf '%s\n' "$with_close" | nc -U -w 10 "$SOCK"
}

case "$CMD" in
  ping)
    send_json '{"cmd":"ping"}'
    ;;
  state)
    send_json '{"cmd":"state"}'
    ;;
  wait_idle|wait-idle)
    timeout_ms="${1:-3000}"
    send_json "$(jq -nc --argjson t "$timeout_ms" '{cmd:"wait_idle", timeout_ms:$t}')"
    ;;
  action)
    name="${1:?action name required}"
    extra="${2:-{}}"
    send_json "$(jq -nc --arg name "$name" --argjson extra "$extra" '$extra + {cmd:"action", name:$name}')"
    ;;
  screenshot)
    out_path="${1:?output PNG path required}"
    target="${2:-window}"
    mode="${3:-view}"
    send_json "$(jq -nc --arg p "$out_path" --arg t "$target" --arg m "$mode" '{cmd:"screenshot", path:$p, target:$t, mode:$m}')"
    ;;
  audit)
    target="${1:-content}"
    send_json "$(jq -nc --arg t "$target" '{cmd:"audit", target:$t}')"
    ;;
  send_pty|send-pty)
    text="${1:?text required}"
    send_json "$(jq -nc --arg t "$text" '{cmd:"send_pty", text:$t}')"
    ;;
  inject_tsp|inject-tsp)
    payload="${1:?TSP payload required}"
    send_json "$(jq -nc --arg p "$payload" '{cmd:"inject_tsp", payload:$p}')"
    ;;
  dump_tsp|dump-tsp)
    out_path="${1:?output JSON path required}"
    send_json "$(jq -nc --arg p "$out_path" '{cmd:"dump_tsp", path:$p}')"
    ;;
  key)
    chars="${1:?chars required}"
    key_code="${2:-0}"
    mods_csv="${3:-}"
    if [ -n "$mods_csv" ]; then
      send_json "$(jq -nc --arg c "$chars" --argjson kc "$key_code" --arg ms "$mods_csv" \
        '{cmd:"key", chars:$c, key_code:$kc, modifiers:($ms | split(","))}')"
    else
      send_json "$(jq -nc --arg c "$chars" --argjson kc "$key_code" '{cmd:"key", chars:$c, key_code:$kc}')"
    fi
    ;;
  click)
    target="${1:?target required}"
    x="${2:?x required}"
    y="${3:?y required}"
    button="${4:-left}"
    send_json "$(jq -nc --arg t "$target" --argjson x "$x" --argjson y "$y" --arg b "$button" \
      '{cmd:"click", target:$t, x:$x, y:$y, button:$b}')"
    ;;
  click_node|click-node)
    node_id="${1:?node_id required}"
    target="${2:-tsp}"
    button="${3:-left}"
    send_json "$(jq -nc --arg id "$node_id" --arg t "$target" --arg b "$button" \
      '{cmd:"click", target:$t, node_id:$id, button:$b}')"
    ;;
  hover)
    if [ "${1:-}" = "clear" ]; then
      send_json '{"cmd":"hover","clear":true}'
    else
      target="${1:?target required}"
      x="${2:?x required}"
      y="${3:?y required}"
      send_json "$(jq -nc --arg t "$target" --argjson x "$x" --argjson y "$y" \
        '{cmd:"hover", target:$t, x:$x, y:$y}')"
    fi
    ;;
  hover_node|hover-node)
    node_id="${1:?node_id required}"
    target="${2:-tsp}"
    send_json "$(jq -nc --arg id "$node_id" --arg t "$target" '{cmd:"hover", target:$t, node_id:$id}')"
    ;;
  scroll)
    target="${1:-tsp}"
    dy="${2:-0}"
    dx="${3:-0}"
    send_json "$(jq -nc --arg t "$target" --argjson dy "$dy" --argjson dx "$dx" \
      '{cmd:"scroll", target:$t, dy:$dy, dx:$dx}')"
    ;;
  drag)
    target="${1:?target required}"
    fx="${2:?from_x required}"
    fy="${3:?from_y required}"
    tx="${4:?to_x required}"
    ty="${5:?to_y required}"
    steps="${6:-8}"
    send_json "$(jq -nc --arg t "$target" --argjson fx "$fx" --argjson fy "$fy" --argjson tx "$tx" --argjson ty "$ty" --argjson s "$steps" \
      '{cmd:"drag", target:$t, from_x:$fx, from_y:$fy, to_x:$tx, to_y:$ty, steps:$s}')"
    ;;
  read_terminal|read-terminal)
    scope="${1:-viewport}"
    send_json "$(jq -nc --arg s "$scope" '{cmd:"read_terminal", scope:$s}')"
    ;;
  view_tree|view-tree)
    target="${1:-content}"
    depth="${2:-8}"
    send_json "$(jq -nc --arg t "$target" --argjson d "$depth" '{cmd:"view_tree", target:$t, max_depth:$d}')"
    ;;
  raw)
    json="${1:?json object required}"
    send_json "$json"
    ;;
  *)
    echo "Unknown command: $CMD" >&2
    exit 2
    ;;
esac
