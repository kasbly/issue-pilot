# Only a site-installed roster enables extra work. Read it again between
# batches so a busy night never starts an expired organization's next batch.
[ "${QUALITY_ENABLED:-false}" = true ] || exit 0
paused && exit 0
[ "${QUALITY_TZ:-}" = Asia/Riyadh ] || exit 1
roster() {
  jq -er --arg day "$(quality_date +%F)" '
    if (type=="array" and length>0 and
        ([.[].slug]|unique|length)==length and ([.[].id]|unique|length)==length and
        ([.[]|select(.mode=="pack")]|length)==1 and
        all(.[]; (.slug|test("^[a-z][a-z0-9-]{0,62}$")) and (.id|test("^[A-Za-z0-9_-]+$")) and
          (.mode=="pack" or (.mode=="workspace" and
          (.start|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and (.until|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and .start<.until))))
    then "pack -", (.[]|select(.mode=="workspace" and .start<=$day and $day<.until)|.slug+" "+.id)
    else error("invalid workspace roster") end' "$pilot/quality-workspaces.json"
}
rotate=true
failed=0
if [ -s "$drain_dir/quality-window.mjs" ]; then
  . "$PKG_DIR/bin/quality-window.sh"
  exit $?
fi
cleanup_quality() {
  if [ "$claimed" = true ]; then rm -f "$QDIR/active"; fi
}
claimed=false
trap cleanup_quality EXIT
trap 'exit 143' TERM INT
while :; do
  again=false
  roster_day=$(quality_date +%F)
  if ! slots=$(roster); then
    log "quality: invalid trial scope, only the main schedule can run"
    slots='pack -'
    failed=1
  fi
  while read -r workspace_slug workspace_id; do
    if [ "$roster_day" != "$(quality_date +%F)" ]; then again=true; break; fi
    if [ "$workspace_id" = - ]; then workspace_slug=; fi
    slot_dir="$QDIR${workspace_slug:+/workspaces/$workspace_slug}"
    if [ ! -s "$slot_dir/open-slot" ]; then
      [ "$(cat "$slot_dir/day" 2>/dev/null || true)" != "$(quality_date +%F)" ] || continue
      [ "$((10#$(quality_date +%H)))" -ge "${QUALITY_HOUR:-3}" ] || continue
    fi
    claimed=true
    # Keep errexit inside the slot. An if/|| around a shell function disables it.
    set +e
    ( set -e; run_quality_slot tick ) </dev/null
    result=$?
    set -e
    case "$result" in
      75) again=true ;;
      0) ;;
      *) failed=1 ;;
    esac
  done <<<"$slots"
  if [ "$again" = false ]; then break; fi
done
exit "$failed"
