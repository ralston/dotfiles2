#!/bin/bash
# Opens the apps listed in ~/dotfiles2/.aerospace-layout.json if they are missing, moves their
# windows to their AeroSpace workspaces, and puts those workspaces on their monitors.
#
# Rerunning it is safe: it launches only what has no window and moves only what is misplaced.
# AeroSpace runs it at startup (after-startup-command, with --startup) and on alt-shift-cmd-r.
#
# Usage: .aerospace-reset.sh [--startup] [--dry-run]
#   --startup  wait for AeroSpace and the monitors to settle; end focused on the layout's last
#              visible workspace instead of returning to the workspace focused before the reset
#   --dry-run  log what would be launched/moved without doing it
#
# Monitor setups are matched by monitor names with macOS's " (N)" suffix stripped, because macOS
# can swap "(1)"/"(2)" between identical displays across reboots. Workspaces are placed by
# AeroSpace monitor number (1-based, by screen position), which stays stable. A setup that is not
# in the layout file gets apps and workspaces, but no monitor placement; its signature is logged
# so it can be added.
#
# Log: ~/Library/Logs/aerospace-reset.log
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

LAYOUT_FILE="${AEROSPACE_LAYOUT:-$HOME/dotfiles2/.aerospace-layout.json}"
LOG_FILE="$HOME/Library/Logs/aerospace-reset.log"
CHROME_LOCAL_STATE="$HOME/Library/Application Support/Google/Chrome/Local State"
CHROME_BUNDLE_ID="com.google.Chrome"

STARTUP=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --startup) STARTUP=1 ;;
    --dry-run) DRY_RUN=1 ;;
    *) /usr/bin/printf 'unknown argument: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$$] $*"
  /usr/bin/printf '%s\n' "$line" >>"$LOG_FILE"
  /usr/bin/printf '%s\n' "$line" >&2
}

# Runs a mutating command, or only logs it under --dry-run. A failure is logged, not fatal:
# a window can close between listing and moving it.
act() {
  if (( DRY_RUN )); then
    log "dry-run: $*"
    return 0
  fi
  log "run: $*"
  "$@" >/dev/null 2>&1 || log "failed ($?): $*"
}

LOCK_DIR="${TMPDIR:-/tmp}/aerospace-reset.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if kill -0 "$(cat "$LOCK_DIR/pid" 2>/dev/null || echo 0)" 2>/dev/null; then
    log "another reset is running; exiting"
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR"
fi
/usr/bin/printf '%s\n' "$$" >"$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

LAYOUT="$(jq -c . "$LAYOUT_FILE")"
log "reset start (startup=$STARTUP dry_run=$DRY_RUN)"

wait_for_aerospace() {
  local i
  for ((i = 0; i < 60; i++)); do
    aerospace list-monitors >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  log "AeroSpace server not reachable; giving up"
  exit 1
}

# Displays can still be attaching right after login; wait until the monitor list holds still.
wait_for_monitors() {
  local prev="" cur i
  for ((i = 0; i < 20; i++)); do
    cur="$(aerospace list-monitors --format '%{monitor-name}')"
    [[ -n "$prev" && "$cur" == "$prev" ]] && return 0
    prev="$cur"
    sleep 1
  done
}

is_running() {
  [[ "$(osascript -e "application id \"$1\" is running" 2>/dev/null)" == "true" ]]
}

list_windows() {
  aerospace list-windows --all --json \
    --format '%{window-id} %{workspace} %{app-bundle-id} %{app-name} %{window-title} %{window-layout}'
}

# One line per action for the current windows:
#   missing<TAB>rule-index         no tiled window matches the rule
#   move<TAB>window-id<TAB>ws<TAB>app  a matching window sits on another workspace
# Floating windows (Bitwarden popups, Finder, test browsers) are never touched.
plan() {
  jq -r --argjson w "$1" '
    .windows | to_entries[] | .key as $i | .value as $r
    | [ $w[]
        | select(.["app-bundle-id"] == $r.bundleId and .["window-layout"] != "floating")
        | select($r.chromeProfile == null
                 or (.["window-title"] | endswith(" - Google Chrome - " + $r.chromeProfile))) ] as $m
    | if ($m | length) == 0 then "missing\t\($i)"
      else $m[] | select(.workspace != $r.workspace)
           | "move\t\(.["window-id"])\t\($r.workspace)\t\(.["app-name"])"
      end' <<<"$LAYOUT"
}

rule_field() {
  jq -r --argjson i "$1" --arg f "$2" '.windows[$i][$f] // empty' <<<"$LAYOUT"
}

chrome_profile_dir() {
  jq -r --arg n "$1" 'first(.profile.info_cache | to_entries[] | select(.value.name == $n) | .key) // empty' \
    "$CHROME_LOCAL_STATE" 2>/dev/null || true
}

any_chrome_window() {
  list_windows | jq -e --arg id "$CHROME_BUNDLE_ID" 'any(.[]; .["app-bundle-id"] == $id)' >/dev/null
}

launch_missing() {
  local missing="$1" idx app profile dir i
  local chrome_profiles=""

  while IFS=$'\t' read -r _ idx; do
    [[ -n "$idx" ]] || continue
    app="$(rule_field "$idx" app)"
    profile="$(rule_field "$idx" chromeProfile)"
    if [[ -n "$profile" ]]; then
      chrome_profiles="$chrome_profiles$profile"$'\n'
    else
      act open -ga "$app"
    fi
  done <<<"$(grep '^missing' <<<"$missing" || true)"

  [[ -n "$chrome_profiles" ]] || return 0

  # A cold Chrome start may restore both profiles' windows by itself; give session restore a
  # chance before opening profile windows, so a restored profile does not get a duplicate.
  if ! is_running "$CHROME_BUNDLE_ID"; then
    act open -ga "Google Chrome"
    if (( ! DRY_RUN )); then
      for ((i = 0; i < 15; i++)); do
        any_chrome_window && break
        sleep 1
      done
      sleep 2
      chrome_profiles="$(plan "$(list_windows)" | { grep '^missing' || true; } | cut -f2 | while read -r idx; do
        rule_field "$idx" chromeProfile
      done)"
    fi
  fi

  while IFS= read -r profile; do
    [[ -n "$profile" ]] || continue
    dir="$(chrome_profile_dir "$profile")"
    if [[ -z "$dir" ]]; then
      log "no Chrome profile named '$profile' in Local State; skipping"
      continue
    fi
    act open -gna "Google Chrome" --args --profile-directory="$dir"
  done <<<"$chrome_profiles"
}

place_windows() {
  local deadline="$1" actions moved=" " id ws app
  while :; do
    actions="$(plan "$(list_windows)")"
    while IFS=$'\t' read -r kind id ws app; do
      [[ "$kind" == "move" ]] || continue
      # Under --dry-run nothing moves, so report each window once.
      [[ "$moved" == *" $id "* ]] && (( DRY_RUN )) && continue
      moved="$moved$id "
      log "moving $app window $id to workspace $ws"
      act aerospace move-node-to-workspace --window-id "$id" "$ws"
    done <<<"$actions"

    if ! grep -q '^missing' <<<"$actions"; then
      grep -q '^move' <<<"$actions" || return 0
    fi
    if (( DRY_RUN )) || (( SECONDS >= deadline )); then
      { grep '^missing' <<<"$actions" || true; } | cut -f2 | while read -r idx; do
        log "no window for $(rule_field "$idx" app) $(rule_field "$idx" chromeProfile) (workspace $(rule_field "$idx" workspace))"
      done
      return 0
    fi
    sleep 1
  done
}

place_workspaces() {
  local signature setup ws mon current
  signature="$(aerospace list-monitors --json --format '%{monitor-name}' \
    | jq -c '[.[]["monitor-name"] | sub(" \\([0-9]+\\)$"; "")] | sort')"
  setup="$(jq -c --argjson s "$signature" \
    'first(.monitorSetups[] | select((.monitors | sort) == $s)) // empty' <<<"$LAYOUT")"
  if [[ -z "$setup" ]]; then
    log "no monitor setup for $signature; skipping monitor placement"
    return 0
  fi
  log "monitor setup: $(jq -r .name <<<"$setup")"

  local workspaces
  workspaces="$(aerospace list-workspaces --all --json --format '%{workspace} %{monitor-id}')"
  while IFS=$'\t' read -r ws mon; do
    [[ -n "$ws" ]] || continue
    current="$(jq -r --arg ws "$ws" '.[] | select(.workspace == $ws) | .["monitor-id"]' <<<"$workspaces")"
    [[ "$current" == "$mon" ]] && continue
    log "moving workspace $ws from monitor ${current:-?} to monitor $mon"
    act aerospace move-workspace-to-monitor --workspace "$ws" "$mon"
  done <<<"$(jq -r '.workspaceMonitors | to_entries[] | "\(.key)\t\(.value)"' <<<"$setup")"

  local focused
  focused="$(aerospace list-workspaces --focused)"
  while IFS= read -r ws; do
    [[ -n "$ws" ]] && act aerospace workspace "$ws"
  done <<<"$(jq -r '.visible[]?' <<<"$setup")"
  (( STARTUP )) || act aerospace workspace "$focused"
}

wait_for_aerospace
if (( STARTUP )); then
  wait_for_monitors
fi

while IFS=$'\t' read -r app bundle; do
  is_running "$bundle" || act open -ga "$app"
done <<<"$(jq -r '.launchOnly[]? | "\(.app)\t\(.bundleId)"' <<<"$LAYOUT")"

launch_missing "$(plan "$(list_windows)")"

if (( STARTUP )); then timeout_s=120; else timeout_s=45; fi
place_windows $((SECONDS + timeout_s))
place_workspaces

log "reset done"
