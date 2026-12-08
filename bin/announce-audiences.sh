#!/usr/bin/env bash
# Fan out tenant announcements without coupling delivery cursors.
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME" || exit 1
exec 8>"$STATE_DIR/announce.lock"
flock -n 8 || { log "announce already running — skipping"; exit 0; }
dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
failed=0
preview=$(mktemp "$STATE_DIR/announce-preview.XXXXXX")
trap 'rm -f "$preview"' EXIT
for audience in ${ANNOUNCE_AUDIENCES:?}; do
  if ! [[ "$audience" =~ ^[a-zA-Z0-9_-]+$ ]] || [ ! -f "$ISSUE_PILOT_HOME/announce-audiences/$audience.conf" ]; then
    log "announce: invalid or missing audience config: $audience"
    failed=1
    continue
  fi
  log "announce: audience $audience"
  if ! ANNOUNCE_AUDIENCE="$audience" bash "$PKG_DIR/bin/announce.sh" "$@"; then
    failed=1
  fi
  state="$STATE_DIR/announce-audiences/$audience"
  [ ! -f "$state/announce-pending" ] || failed=1
  if [ -f "$state/announce-preview.txt" ]; then
    printf '\n[%s]\n' "$audience" >>"$preview"
    cat "$state/announce-preview.txt" >>"$preview"
    printf '\n' >>"$preview"
  fi
done
if [ -s "$preview" ]; then mv "$preview" "$STATE_DIR/announce-preview.txt"; fi
if [ "$dry" -eq 0 ]; then
  if [ "$failed" -ne 0 ]; then
    touch "$STATE_DIR/announce-pending"
  else
    rm -f "$STATE_DIR/announce-pending"
    # Keep legacy panel summary compatible; detailed state lives per audience.
    for audience in $ANNOUNCE_AUDIENCES; do
      f="$STATE_DIR/announce-audiences/$audience/announce-last"
      [ ! -f "$f" ] || cat "$f"
    done | sort -rn | head -1 >"$STATE_DIR/announce-last.tmp"
    if [ -s "$STATE_DIR/announce-last.tmp" ]; then mv "$STATE_DIR/announce-last.tmp" "$STATE_DIR/announce-last"; else rm -f "$STATE_DIR/announce-last.tmp"; fi
  fi
fi
bash "$PKG_DIR/bin/status.sh" >/dev/null 2>&1 || true
exit "$failed"
