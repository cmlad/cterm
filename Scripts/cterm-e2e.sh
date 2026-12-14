#!/usr/bin/env bash
set -euo pipefail

# End-to-end isolated smoke harness for cterm.app + cterm-mux.
# Launches an ephemeral cterm-mux and backgrounded (--no-activate) cterm.app
# so your live desktop terminals and window focus are never disturbed.
#
# Usage:
#   Scripts/cterm-e2e.sh [--no-build] [--config Debug|Release] [--shots-dir <dir>] [--derived-data <dir>]

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTL="$ROOT/Scripts/cterm-ctl.sh"
BUILD=1
CONFIG="Debug"
SHOTS_DIR="$ROOT/.build/e2e-shots"
DERIVED="${CTERM_DERIVED_DATA:-$ROOT/.build/DerivedData-e2e}"

while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) BUILD=0; shift ;;
    --config) CONFIG="${2:?}"; shift 2 ;;
    --shots-dir) SHOTS_DIR="${2:?}"; shift 2 ;;
    --derived-data) DERIVED="${2:?}"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done
APP_BIN="$DERIVED/Build/Products/$CONFIG/cterm.app/Contents/MacOS/cterm"
MUX_BIN="$DERIVED/Build/Products/$CONFIG/cterm.app/Contents/MacOS/cterm-mux"

if [ "$BUILD" -eq 1 ]; then
  echo "==> Building cterm ($CONFIG)..."
  xcodebuild -project "$ROOT/cterm.xcodeproj" -scheme cterm -configuration "$CONFIG" \
    -derivedDataPath "$DERIVED" build >/dev/null
fi

if [ ! -x "$APP_BIN" ] || [ ! -x "$MUX_BIN" ]; then
  echo "Missing built binaries: $APP_BIN / $MUX_BIN" >&2
  exit 1
fi

RUN_ID="$$-$RANDOM"
MUX_SOCK="/tmp/cterm-e2e-mux-$RUN_ID.sock"
CTRL_SOCK="/tmp/cterm-e2e-ctrl-$RUN_ID.sock"
MARKER_FILE="/tmp/cterm-e2e-pty-$RUN_ID.txt"
mkdir -p "$SHOTS_DIR"

MUX_PID=""
APP_PID=""

cleanup() {
  if [ -S "$CTRL_SOCK" ]; then
    "$CTL" "$CTRL_SOCK" action quit >/dev/null 2>&1 || true
    sleep 0.3
  fi
  [ -n "$APP_PID" ] && kill "$APP_PID" >/dev/null 2>&1 || true
  [ -n "$MUX_PID" ] && kill "$MUX_PID" >/dev/null 2>&1 || true
  rm -f "$MUX_SOCK" "$CTRL_SOCK" "$MARKER_FILE"
}
trap cleanup EXIT

echo "==> Starting isolated cterm-mux at $MUX_SOCK"
"$MUX_BIN" serve --socket "$MUX_SOCK" >/tmp/cterm-e2e-mux-$RUN_ID.log 2>&1 &

MUX_PID=$!

for _ in $(seq 1 50); do
  [ -S "$MUX_SOCK" ] && break
  sleep 0.05
done
[ -S "$MUX_SOCK" ] || { echo "cterm-mux failed to bind $MUX_SOCK" >&2; exit 1; }

echo "==> Starting isolated cterm.app (--no-activate --control-socket $CTRL_SOCK)"
"$APP_BIN" --mux-socket "$MUX_SOCK" --control-socket "$CTRL_SOCK" --no-activate \
  >/tmp/cterm-e2e-app-$RUN_ID.log 2>&1 &
APP_PID=$!

for _ in $(seq 1 100); do
  [ -S "$CTRL_SOCK" ] && break
  sleep 0.05
done
[ -S "$CTRL_SOCK" ] || { echo "cterm.app failed to bind $CTRL_SOCK" >&2; exit 1; }

echo "==> Waiting for mux attach & initial pane ready..."
IDLE_OUT="$("$CTL" "$CTRL_SOCK" wait-idle 5000)"
echo "    wait_idle: $IDLE_OUT"
jq -e '.ok == true and .mux_ready == true and .window_count >= 1' <<<"$IDLE_OUT" >/dev/null

echo "==> Verifying real PTY round-trip via send_pty..."
"$CTL" "$CTRL_SOCK" send-pty "echo CTERM_E2E_OK > '$MARKER_FILE'"$'\n' >/dev/null
for _ in $(seq 1 60); do
  [ -f "$MARKER_FILE" ] && grep -q "CTERM_E2E_OK" "$MARKER_FILE" && break
  sleep 0.05
done
grep -q "CTERM_E2E_OK" "$MARKER_FILE" || { echo "PTY marker not written" >&2; exit 1; }
echo "    PTY marker verified!"

echo "==> Testing pane split, tab creation, and TSP injection..."
"$CTL" "$CTRL_SOCK" action split_right >/dev/null
"$CTL" "$CTRL_SOCK" wait-idle 3000 >/dev/null
"$CTL" "$CTRL_SOCK" action new_tab >/dev/null
"$CTL" "$CTRL_SOCK" wait-idle 3000 >/dev/null

STATE_JSON="$("$CTL" "$CTRL_SOCK" state)"
jq -e '.windows[0].tabs | length == 2' <<<"$STATE_JSON" >/dev/null
jq -e '.windows[0].tabs[0].pane_count == 2' <<<"$STATE_JSON" >/dev/null

# Inject a rich TSP document into the active pane of tab 2 and capture screenshots + audit.
TSP_HELLO='q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}'
TSP_OPEN='o;{"id":"s:e2e","mode":"inline","title":"omp E2E"}'
TSP_FRAME='f;{"sf":"s:e2e","s":1,"ops":[["add","main","s:e2e",null,{"id":"main","k":"col"}],["add","u1","main",null,{"id":"u1","k":"card","p":{"tone":"user","title":"You"},"c":[{"id":"u1/m","k":"md","p":{"text":"Verify live E2E rendering and layout audit."}}]}],["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[{"id":"a1/m","k":"md","p":{"text":"## E2E Smoke Result\n\n- Isolated `cterm-mux` attached\n- Real PTY round-trip succeeded\n- Split pane & tab mutations verified"}},{"id":"a1/c","k":"code","p":{"lang":"swift","text":"let ok = true\nprint(\"cterm e2e\", ok)"}}]}],["add","dock","s:e2e",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"Live E2E prompt","cursor":15,"placeholder":"Ask"}}]}]}],["focus","input"]]}'

INJECT_REQ="$(jq -nc --arg h "$TSP_HELLO" --arg o "$TSP_OPEN" --arg f "$TSP_FRAME" \
  '{cmd:"inject_tsp", payloads:[$h,$o,$f]}')"
INJECT_OUT="$("$CTL" "$CTRL_SOCK" raw "$INJECT_REQ")"
jq -e '.ok == true and .tsp.active == true and .tsp.node_count > 5' <<<"$INJECT_OUT" >/dev/null

echo "==> Capturing screenshots to $SHOTS_DIR ..."
SHOT_WIN="$("$CTL" "$CTRL_SOCK" screenshot "$SHOTS_DIR/e2e-window.png" window view)"
SHOT_TSP="$("$CTL" "$CTRL_SOCK" screenshot "$SHOTS_DIR/e2e-tsp.png" tsp view)"
SHOT_TAB="$("$CTL" "$CTRL_SOCK" screenshot "$SHOTS_DIR/e2e-tabbar.png" tabbar view)"
echo "    window: $SHOT_WIN"
echo "    tsp:    $SHOT_TSP"
echo "    tabbar: $SHOT_TAB"
jq -e '.ok == true and .width > 0 and .height > 0' <<<"$SHOT_WIN" >/dev/null
jq -e '.ok == true and .width > 0 and .height > 0' <<<"$SHOT_TSP" >/dev/null
jq -e '.ok == true and .width > 0 and .height > 0' <<<"$SHOT_TAB" >/dev/null

echo "==> Running layout invariant audit..."
AUDIT_TSP="$("$CTL" "$CTRL_SOCK" audit tsp)"
echo "    audit(tsp): $AUDIT_TSP"
jq -e '.ok == true and .clean == true' <<<"$AUDIT_TSP" >/dev/null

echo "==> E2E PASS! Screenshots saved under $SHOTS_DIR"
