#!/usr/bin/env bash
set -euo pipefail

# Deploy a built macOS cTerm.app bundle to remote Macs over cterm Remote Access (cterm-net) or SSH.
# Packages the bundle once with ditto, uploads it via `cterm -H <host> upload`, verifies its code
# signature on the target, atomically swaps /Applications/cTerm.app, and relaunches cTerm if running.
#
# Usage: Scripts/deploy-mac.sh [options] [host ...]
#   --app <path>       path to cTerm.app bundle (default: /Applications/cTerm.app)
#   --no-relaunch      replace /Applications/cTerm.app without relaunching a running cTerm
#   --restart-net      force detached restart of com.cmlad.cterm.net LaunchAgent (auto when binary changes)
#   --restart-mux      schedule detached `cterm-mux stop` on target (WARNING: closes all remote terminals)
#   --timeout <sec>    upload timeout in seconds per host (default: 300)
#   -h, --help         show this help
#
# Host resolution when no positional hosts are given:
#   1. CTERM_DEPLOY_PEERS env var (comma- or whitespace-separated)
#   2. ~/.config/cterm/deploy-peers (one host per line; # comments and blank lines ignored)
# Run `cterm hosts` to list paired cterm-net peers and SSH hosts.

usage() {
  sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
}

APP="/Applications/cTerm.app"
relaunch=1
force_restart_net=0
restart_mux=0
upload_timeout=300
hosts=()

while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="${2:?--app requires a path}"; shift 2 ;;
    --no-relaunch) relaunch=0; shift ;;
    --restart-net) force_restart_net=1; shift ;;
    --restart-mux) restart_mux=1; shift ;;
    --timeout) upload_timeout="${2:?--timeout requires seconds}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; while [ $# -gt 0 ]; do hosts+=("$1"); shift; done ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) hosts+=("$1"); shift ;;
  esac
done

# Resolve default host list if none passed on CLI.
if [ "${#hosts[@]}" -eq 0 ] && [ -n "${CTERM_DEPLOY_PEERS:-}" ]; then
  IFS=', ' read -r -a env_hosts <<<"${CTERM_DEPLOY_PEERS//	/ }"
  for h in "${env_hosts[@]+"${env_hosts[@]}"}"; do
    [ -n "$h" ] && hosts+=("$h")
  done
fi

PEERS_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/cterm/deploy-peers"
if [ "${#hosts[@]}" -eq 0 ] && [ -f "$PEERS_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | awk '{$1=$1; print}')"
    [ -n "$line" ] && hosts+=("$line")
  done <"$PEERS_FILE"
fi

if [ "${#hosts[@]}" -eq 0 ]; then
  cat >&2 <<EOF
No target Macs specified.
Pass host names as arguments, set CTERM_DEPLOY_PEERS, or list one host per line in:
  $PEERS_FILE
Run \`cterm hosts\` to see paired cterm-net peers.
EOF
  exit 2
fi

if [ ! -d "$APP" ] || [ ! -x "$APP/Contents/MacOS/cTerm" ]; then
  echo "Not a valid cTerm.app bundle: $APP" >&2
  exit 1
fi

# Locate cterm CLI binary.
CTERM_BIN=""
for candidate in \
  "$(command -v cterm 2>/dev/null || true)" \
  "$HOME/.local/bin/cterm" \
  "$APP/Contents/Helpers/cterm" \
  "/Applications/cTerm.app/Contents/Helpers/cterm"
do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    CTERM_BIN="$candidate"
    break
  fi
done
if [ -z "$CTERM_BIN" ]; then
  echo "Could not find cterm CLI binary (checked PATH, ~/.local/bin/cterm, and $APP/Contents/Helpers/cterm)" >&2
  exit 1
fi

deploy_start=$SECONDS

echo "==> Verifying local signature: $APP"
codesign --verify --deep "$APP"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cterm-deploy.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT

ZIP_PATH="$TMP_DIR/cTerm.zip"
echo "==> Packaging $APP"
ditto -c -k --keepParent "$APP" "$ZIP_PATH"
zip_size="$(du -h "$ZIP_PATH" | awk '{print $1}')"
zip_sha="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"

local_net_sha=""
if [ -f "$APP/Contents/MacOS/cterm-net" ]; then
  local_net_sha="$(shasum -a 256 "$APP/Contents/MacOS/cterm-net" | awk '{print $1}')"
fi
local_mux_sha=""
if [ -f "$APP/Contents/Helpers/cterm-mux" ]; then
  local_mux_sha="$(shasum -a 256 "$APP/Contents/Helpers/cterm-mux" | awk '{print $1}')"
fi

echo "==> Deploying $zip_size bundle to ${#hosts[@]} Mac(s): ${hosts[*]}"

# Remote install script executed via `cterm -H <host> run -- /bin/sh -c ...`.
# Positional args: $1=remote_zip $2=expected_sha $3=new_net_sha $4=new_mux_sha
#                  $5=relaunch $6=force_restart_net $7=restart_mux
REMOTE_SCRIPT='
set -eu
remote_zip="$1"
expected_sha="$2"
new_net_sha="$3"
new_mux_sha="$4"
relaunch="$5"
force_restart_net="$6"
restart_mux="$7"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Target host is not macOS ($(uname -s))" >&2
  exit 1
fi
if [ ! -f "$remote_zip" ]; then
  echo "Uploaded archive missing: $remote_zip" >&2
  exit 1
fi

stage_dir="$(mktemp -d /tmp/cterm-stage.XXXXXX)"
new_slot="/Applications/.cTerm.app.new.$$"
old_slot="/Applications/.cTerm.app.old.$$"
cleanup_remote() {
  rm -rf "$stage_dir" "$remote_zip" "$new_slot" 2>/dev/null || true
}
trap cleanup_remote EXIT

actual_sha="$(shasum -a 256 "$remote_zip" | awk "{print \$1}")"
if [ "$actual_sha" != "$expected_sha" ]; then
  echo "SHA-256 mismatch (expected $expected_sha, got $actual_sha)" >&2
  exit 1
fi

ditto -x -k "$remote_zip" "$stage_dir"
staged_app="$stage_dir/cTerm.app"
if [ ! -d "$staged_app" ] || [ ! -x "$staged_app/Contents/MacOS/cTerm" ]; then
  echo "Archive did not contain a valid cTerm.app" >&2
  exit 1
fi

codesign --verify --deep "$staged_app"

old_net_sha=""
if [ -f /Applications/cTerm.app/Contents/MacOS/cterm-net ]; then
  old_net_sha="$(shasum -a 256 /Applications/cTerm.app/Contents/MacOS/cterm-net | awk "{print \$1}")"
fi
old_mux_sha=""
if [ -f /Applications/cTerm.app/Contents/Helpers/cterm-mux ]; then
  old_mux_sha="$(shasum -a 256 /Applications/cTerm.app/Contents/Helpers/cterm-mux | awk "{print \$1}")"
fi

was_running=0
if pgrep -f "^/Applications/cTerm\.app/Contents/MacOS/cTerm($| )" >/dev/null 2>&1; then
  was_running=1
fi

if [ ! -w /Applications ]; then
  echo "/Applications is not writable by $(id -un)" >&2
  exit 1
fi

mv "$staged_app" "$new_slot"
if [ -d /Applications/cTerm.app ]; then
  mv /Applications/cTerm.app "$old_slot"
  if ! mv "$new_slot" /Applications/cTerm.app; then
    mv "$old_slot" /Applications/cTerm.app || true
    echo "Failed to swap /Applications/cTerm.app; restored previous version" >&2
    exit 1
  fi
  rm -rf "$old_slot"
else
  mv "$new_slot" /Applications/cTerm.app
fi

mkdir -p "$HOME/.local/bin"
if [ ! -e "$HOME/.local/bin/cterm" ] || [ -L "$HOME/.local/bin/cterm" ]; then
  ln -sf /Applications/cTerm.app/Contents/Helpers/cterm "$HOME/.local/bin/cterm"
fi

if [ "$relaunch" = 1 ] && [ "$was_running" = 1 ]; then
  osascript -e "tell application id \"com.cmlad.cterm\" to quit" >/dev/null 2>&1 || true
  waited=0
  while pgrep -f "^/Applications/cTerm\.app/Contents/MacOS/cTerm($| )" >/dev/null 2>&1; do
    waited=$((waited + 1))
    if [ "$waited" -ge 25 ]; then
      pkill -f "^/Applications/cTerm\.app/Contents/MacOS/cTerm($| )" >/dev/null 2>&1 || true
      sleep 0.5
      break
    fi
    sleep 0.2
  done
  open -g -a /Applications/cTerm.app
  echo "DEPLOY_APP=relaunched"
elif [ "$was_running" = 1 ]; then
  echo "DEPLOY_APP=installed_relaunch_skipped"
else
  echo "DEPLOY_APP=installed_not_running"
fi

net_changed=0
if [ "$force_restart_net" = 1 ]; then
  net_changed=1
elif [ -n "$new_net_sha" ] && [ "$new_net_sha" != "$old_net_sha" ]; then
  net_changed=1
fi

uid="$(id -u)"
if [ "$net_changed" = 1 ] && launchctl print "gui/$uid/com.cmlad.cterm.net" >/dev/null 2>&1; then
  nohup /bin/sh -c "sleep 1; launchctl kickstart -k gui/$uid/com.cmlad.cterm.net" >/dev/null 2>&1 </dev/null &
  echo "DEPLOY_NET=restart_scheduled"
else
  echo "DEPLOY_NET=unchanged"
fi

mux_changed=0
if [ -n "$new_mux_sha" ] && [ "$new_mux_sha" != "$old_mux_sha" ]; then
  mux_changed=1
fi

if [ "$restart_mux" = 1 ]; then
  nohup /bin/sh -c "sleep 1; /Applications/cTerm.app/Contents/Helpers/cterm-mux stop" >/dev/null 2>&1 </dev/null &
  echo "DEPLOY_MUX=restart_scheduled"
elif [ "$mux_changed" = 1 ]; then
  echo "DEPLOY_MUX=restart_required"
else
  echo "DEPLOY_MUX=unchanged"
fi
'

run_id="$$-$(date +%s)"
pids=()
host_logs=()
host_rcs=()

deploy_one() {
  local host="$1"
  local log_file="$2"
  local rc_file="$3"
  local remote_zip="/tmp/cterm-update-${run_id}.zip"
  local t0=$SECONDS
  local rc=0
  {
    echo "[$host] Uploading $zip_size..."
    "$CTERM_BIN" -H "$host" upload --timeout "$upload_timeout" "$ZIP_PATH" "$remote_zip"
    echo "[$host] Installing..."
    "$CTERM_BIN" -H "$host" run -- /bin/sh -c "$REMOTE_SCRIPT" _ \
      "$remote_zip" "$zip_sha" "$local_net_sha" "$local_mux_sha" \
      "$relaunch" "$force_restart_net" "$restart_mux"
    echo "DEPLOY_SECS=$((SECONDS - t0))"
  } >"$log_file" 2>&1 || rc=$?
  echo "$rc" >"$rc_file"
  return "$rc"
}

idx=0
for host in "${hosts[@]}"; do
  log_file="$TMP_DIR/host-${idx}.log"
  rc_file="$TMP_DIR/host-${idx}.rc"
  host_logs+=("$log_file")
  host_rcs+=("$rc_file")
  deploy_one "$host" "$log_file" "$rc_file" &
  pids+=("$!")
  idx=$((idx + 1))
done

failed=0
mux_restart_hosts=()
for i in "${!hosts[@]}"; do
  host="${hosts[$i]}"
  log_file="${host_logs[$i]}"
  rc_file="${host_rcs[$i]}"
  wait "${pids[$i]}" || true
  rc="$(cat "$rc_file" 2>/dev/null || echo 1)"
  if [ "$rc" != 0 ]; then
    failed=1
    echo "FAIL [$host] (exit $rc):" >&2
    sed 's/^/  /' "$log_file" >&2
  else
    app_state="$(tr -d '\r' <"$log_file" | grep '^DEPLOY_APP=' | tail -1 | cut -d= -f2 || true)"
    net_state="$(tr -d '\r' <"$log_file" | grep '^DEPLOY_NET=' | tail -1 | cut -d= -f2 || true)"
    mux_state="$(tr -d '\r' <"$log_file" | grep '^DEPLOY_MUX=' | tail -1 | cut -d= -f2 || true)"
    host_secs="$(tr -d '\r' <"$log_file" | grep '^DEPLOY_SECS=' | tail -1 | cut -d= -f2 || echo '?')"
    summary="OK   [$host] (${host_secs}s): app=${app_state:-ok}"
    [ "$net_state" = "restart_scheduled" ] && summary="$summary, cterm-net=restarting"
    if [ "$mux_state" = "restart_required" ]; then
      summary="$summary, cterm-mux=RESTART REQUIRED"
      mux_restart_hosts+=("$host")
    elif [ "$mux_state" = "restart_scheduled" ]; then
      summary="$summary, cterm-mux=restarting"
    fi
    echo "$summary"
  fi
done

total_secs=$((SECONDS - deploy_start))
if [ "${#mux_restart_hosts[@]}" -gt 0 ]; then
  echo ""
  echo "!!! cterm-mux changed on: ${mux_restart_hosts[*]}"
  echo "!!! Run File > Restart Server on those Macs (or re-run with --restart-mux to stop their mux)."
fi

if [ "$failed" != 0 ]; then
  echo "==> Deploy finished with errors in ${total_secs}s" >&2
  exit 1
fi

echo "==> Deployed to ${#hosts[@]} Mac(s) in ${total_secs}s"
