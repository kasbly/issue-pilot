# Sourced with the timer's exclusive lock. Only sites with the paired private
# ledger reader enable this protocol. A resume always uses the original cutoff.
today=$(quality_date +%F)
window_start=$(quality_date -d "$today ${QUALITY_HOUR:-3}:00" +%s)
window_end=$((window_start+7200))
# Reserve the final ten minutes for running work, receipts and alerts.
# A batch may start with exactly ten minutes left, never with less.
last_start=$((window_end-600))
now=$(date +%s)
[ "$now" -ge "$window_start" ] || exit 0
marker="$QDIR/window-$today.started"
summary="$QDIR/window-$today.json"
if [ "$now" -ge "$window_end" ]; then
  # Only the notification hook can retry after the deadline, even if open-slot remains.
  [ -s "$marker" ] && [ ! -s "$summary" ] || exit 0
fi
slots=$(roster) || { log "quality: invalid roster"; exit 1; }
[ -s "$drain_dir/QUALITY_WINDOW.md" ] || exit 1
window_eligible() {
  [ "$(date +%s)" -le "$last_start" ] || return 1
  local current
  current=$(roster) || return 1
  grep -Fxq -- "$window_target $workspace_id" <<<"$current"
}
if [ -n "${window_target:-}" ]; then
  workspace_id=$(awk -v k="$window_target" '$1==k {print $2}' <<<"$slots")
  [ -n "$workspace_id" ] || exit 1
  window_eligible || exit 0
  workspace_slug="$window_target"
  if [ "$workspace_id" = - ]; then workspace_slug=; fi
  run_quality_slot tick
  exit $?
fi

# Keep the refresh interlock until BOTH children have released their evaluation
# APIs. Only the parent writes the aggregate, after the per-slot reports settle.
. "$PKG_DIR/bin/quality-brief.sh"
launch_slot() {
  local label="$1" dir="$QDIR" left
  if [ "$2" != - ]; then dir="$QDIR/workspaces/$label"; fi
  if [ ! -s "$dir/open-slot" ] && [ "$(cat "$dir/day" 2>/dev/null || true)" = "$today" ]; then return 0; fi
  left=$((window_end-$(date +%s)))
  [ "$left" -ge 600 ] || return 0
  timeout --kill-after=10s "$((left-40))s" bash "$PKG_DIR/bin/quality.sh" --window-worker "$label" </dev/null
}
other_slots() {
  # All non-pack sites share one private evaluation port. Serialize only these.
  local name ident rc=0
  while read -r name ident; do
    if [ "$ident" != - ]; then launch_slot "$name" "$ident" || rc=1; fi
  done <<<"$slots"
  return "$rc"
}

if [ "$now" -le "$last_start" ]; then
  printf '%s\n' "$window_end" > "$marker"
  touch "$QDIR/active"
  trap 'rm -f "$QDIR/active"' EXIT
  trap 'exit 143' TERM INT
  launch_slot pack - & main_pid=$!
  other_slots & other_pid=$!
  wait "$main_pid" || failed=1
  wait "$other_pid" || failed=1
fi
[ -s "$marker" ] || exit 0
morning_brief
# The last timer tick may be late. Never start another repair while finalizing.
if [ "$(date +%s)" -gt "$last_start" ]; then
  primary=$(cat "$drain_dir/inbox.path")
  [[ "$primary" =~ ^/[a-zA-Z0-9_./-]+[.]sqlite$ ]] || exit 1
  counts='{}'
  while read -r label ident; do
    db="$primary"
    if [ "$ident" != - ]; then db="${primary%/*}/$label.sqlite"; fi
    slug=$(basename "$db" .sqlite)
    if ! result=$(timeout 5s node --no-warnings "$drain_dir/quality-window.mjs" summary --db "$db" --day "$today" --workspace "$slug"); then
      # A missing ledger must not silence a verified alert for another slot.
      printf '\n%s · تعذّرت قراءة سجل الجودة\n' "$slug" >> "$QDIR/morning-$today.md"
      failed=1
      continue
    fi
    counts=$(jq -ce --arg name "$slug" --argjson result "$result" '. + {($name):$result}' <<<"$counts")
  done <<<"$slots"
  jq -cn --arg day "$today" --argjson workspaces "$counts" '{day:$day,workspaces:$workspaces}' > "$summary.tmp"
  mv "$summary.tmp" "$summary"
  printf '\n## نهاية نافذة الإصلاح\nانتهى تشغيل اليوم، وتبقى الحالات المفتوحة محفوظة.\n' >> "$QDIR/morning-$today.md"
  jq -r '.workspaces|to_entries[]|.key+" · مشاكل مؤكدة متبقية "+(.value.confirmed|tostring)' "$summary" >> "$QDIR/morning-$today.md"
fi
exit "$failed"
