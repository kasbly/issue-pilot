# Sourced by quality.sh inside the existing exclusive lock. Only for sites
# with the durable nightly protocol. A timer tick resumes an incomplete slot.
mkdir -p "$QUALITY_BATCH_DIR" "$STATE_DIR/prompts" "$(dirname "$QUALITY_DB")"
suffix="${QUALITY_PROMPT#"$base_prompt"}"
daily="$QDIR/report-$today.md"
queue() {
  node --no-warnings "$QUALITY_QUEUE" "$@" --day "$today" --db "$QUALITY_DB"
}
write_slot() {
  printf '%s %s\n' "$today" "$1" >"$QDIR/open-slot.tmp"
  mv "$QDIR/open-slot.tmp" "$QDIR/open-slot"
}
observe_pr() {
  # Never accept a fork, different target or an unpushed local commit as proof.
  local candidates
  candidates=$(timeout 2m gh pr list -R "$GH_REPO" --head "$branch" --base "$BASE_BRANCH" --state all \
    --json number,state,url,headRefOid,isCrossRepository 2>/dev/null) || return 1
  pr_info=$(jq -ce 'map(select(.isCrossRepository==false)) | sort_by(.number) | last // {}' <<<"$candidates") || return 1
  pr=$(jq -r '.url // "-"' <<<"$pr_info")
  pr_state=$(jq -r '.state // "NONE"' <<<"$pr_info")
}
summarize() {
  local outcome="$1" now units
  now=$(date +%s)
  printf '%s %s 0 %s\n' "$now" "${pr:--}" "$outcome" >"$QDIR/last"
  units=$(jq -s --arg prefix "$slot_name-batch-" \
    '[.[] | select(.kind=="quality" and ((.detail // "")|startswith($prefix))) | .tok] | if length>0 then add else null end' \
    "$STATE_DIR/costs.jsonl" 2>/dev/null || echo null)
  jq -r --arg phase "$outcome" --arg pr "${pr:--}" --arg units "$units" '
    "# تقرير الجودة " + .day,
    (if $phase=="finished" then "اكتملت المراجعة" elif $phase=="waiting" then "بانتظار دليل جديد أو موعد إعادة المحاولة التقنية" else "العمل مستمر · " + $phase end),
    "دفعات موثّقة " + (.batches|tostring),
    "عناصر المشاكل والقرارات " + (.problems|tostring),
    "عناصر أُصلحت في طلب دمج " + ((.totals.fixed//0)|tostring),
    "مغطاة باختبار ناجح " + ((.totals.covered//0)|tostring),
    "تحتاج قرار المالك " + ((.totals.owner//0)|tostring),
    "عناصر مفتوحة " + (.pending|tostring) + " منها إعادة محاولة " + (.retries|tostring),
    "جاهزة " + ((.ready//.pending)|tostring) + " ضمن " + ((.groups//0)|tostring) + " مجموعات محتملة، معلّقة " + ((.waiting//0)|tostring),
    (if (.repeated//0)>0 then "تجنّبنا إعادة فحص دليل سبق تقييمه اليوم في " + (.repeated|tostring) + " حالة مفتوحة" else empty end),
    "أسباب التعثّر · نقص الأدلة " + ((.blockers.evidence//0)|tostring) + " · اختبار " + ((.blockers.test//0)|tostring)
      + " · اعتماد خارجي " + ((.blockers.dependency//0)|tostring) + " · نشر " + ((.blockers.publish//0)|tostring) + " · بنية تحتية " + ((.blockers.infra//0)|tostring),
    (if (.sync and .inventoried) then "اكتمل جرد المصادر" else "الجرد غير مكتمل" end),
    "تشغيلات الاختبارات " + (.cost.tests|tostring),
    "تشغيلات في دفعات انتهت كلها بإعادة المحاولة " + ((.retryTests//0)|tostring),
    (if (.unknownTests//0)>0 then "تشغيلات قديمة دون تفصيل " + (.unknownTests|tostring) else empty end),
    "التكلفة المرصودة بالدولار · Jev " + (.cost.jevUsd|tostring) + " · التقييم " + (.cost.evalUsd|tostring),
    "استهلاك وكيل الإصلاح بالرموز " + $units,
    "التكلفة تخص الدفعات الموثّقة فقط. التكلفة الفعلية قد تشمل محاولات منقطعة.",
    (if .cost.unknown then "بعض التكاليف غير متاحة" else empty end),
    $pr' <<<"$snapshot" >"$daily.tmp"
  mv "$daily.tmp" "$daily"
  log "quality $slot_name $outcome, pending $(jq -r .pending <<<"$snapshot")"
  if [ -z "${window_end:-}" ]; then morning_brief; fi
}
. "$PKG_DIR/bin/quality-brief.sh"
retry_slot() {
  # Technical failure is a resumable state. Avoid repeated model calls while
  # nothing changes. Other work bypasses this delay as long as progress is made.
  local reason="$1" failures=0 delay
  if [ -s "$QUALITY_BATCH_DIR/failures" ]; then failures=$(cat "$QUALITY_BATCH_DIR/failures"); fi
  failures=$((failures+1))
  echo "$failures" >"$QUALITY_BATCH_DIR/failures"
  case "$failures" in 1) delay=900 ;; 2) delay=1800 ;; *) delay=3600 ;; esac
  write_slot "$(( $(date +%s) + delay - 5 ))"
  if [ -n "${snapshot:-}" ]; then summarize "retry $reason"; else echo "$(date +%s) - 0 retry $reason" >"$QDIR/last"; fi
  if [ "$failures" -eq 1 ] && [ -n "${NOTIFY_CMD:-}" ]; then
    MSG="issue-pilot: quality $slot_name retrying automatically ($reason)" bash -c "$NOTIFY_CMD" || true
  fi
  exit 1
}

write_slot 0
printf '%s\n' "$today" >"$QDIR/day.tmp"
mv "$QDIR/day.tmp" "$QDIR/day"
snapshot=$(queue status) || retry_slot ledger
while :; do
  paused && retry_slot paused
  if [ -n "${window_end:-}" ]; then
    window_eligible || exit 0
  fi
  # If a worker crossed tomorrow's slot, allow its new snapshot to take over.
  if quality_due; then log "quality: next daily slot due"; exit 0; fi
  # The site owns clone access. Never expose the probe payload, or treat a
  # failed lookup as an empty inventory. No paid agent for an unchanged queue.
  if [ -f "$drain_dir/probe.sh" ] && jq -e '.sync and .inventoried' <<<"$snapshot" >/dev/null; then
    snapshot=$(set -o pipefail; queue refs | bash "$drain_dir/probe.sh" | queue plan) || retry_slot probe
  fi
  if jq -e '.sleeping' <<<"$snapshot" >/dev/null; then
    if [ -z "${pr:-}" ] && [ -s "$QDIR/last" ]; then pr=$(awk 'NR==1 {print $2}' "$QDIR/last"); fi
    summarize waiting
    exit 0
  fi
  observe_pr || retry_slot github
  if [ "$pr_state" = MERGED ] || [ "$pr_state" = CLOSED ]; then
    # A reviewer may merge between batches. Never push to a closed PR.
    n=2
    while [ "$pr_state" = MERGED ] || [ "$pr_state" = CLOSED ]; do
      branch="quality/$slot_name-part-$n"; n=$((n+1))
      observe_pr || retry_slot github
    done
    quality_fetch || retry_slot fetch
  fi
  start=$(date +%s)
  if [ -n "${window_end:-}" ]; then window_eligible || exit 0; fi
  dir=$(mktemp -d "$QUALITY_BATCH_DIR/$start.XXXXXXXX")
  batch="${dir##*/}"
  report="$dir/report.md"
  export QUALITY_BRANCH="$branch" QUALITY_REPORT="$report" QUALITY_RECEIPT="$dir/receipt.json"
  QUALITY_PROMPT=$(envsubst <"$template") || retry_slot template
  QUALITY_PROMPT+="$suffix"
  if [ -n "${window_end:-}" ]; then
    QUALITY_PROMPT+=$'\n'"$(cat "$drain_dir/QUALITY_WINDOW.md")"
    QUALITY_PROMPT+=$'\n'"Checkpoint by $(quality_date -d "@$((window_end-300))" +%H:%M) $QUALITY_TZ. Hard deadline $(quality_date -d "@$window_end" +%H:%M) $QUALITY_TZ. Record confirmed defects with: node \"$drain_dir/quality-window.mjs\" confirm --db \"$QUALITY_DB\" --day $today --workspace $(basename "$QUALITY_DB" .sqlite) --id REF --test TEST --failed COUNT"
  fi
  if [ -f "$drain_dir/probe.sh" ]; then
    QUALITY_PROMPT+=$'\n'"After inventory and screening use: set -o pipefail; night refs | bash \"$drain_dir/probe.sh\" | night plan"
    if [ -s "$drain_dir/QUALITY_RETRY.md" ]; then
      QUALITY_PROMPT+=$'\n'"$(cat "$drain_dir/QUALITY_RETRY.md")"
    fi
  fi
  QUALITY_PROMPT+=$'\n'"Existing PR: $pr. Batch $batch. Read night status before starting."
  if [ -n "$workspace_slug" ]; then
    QUALITY_PROMPT+=$'\n'"Your only workspace is $workspace_slug. Tenant ID $workspace_id. Inbox tools from $QUALITY_WORKSPACE_TOOLS."
  fi
  export QUALITY_PROMPT
  printf '%s\n' "$QUALITY_PROMPT" >"$STATE_DIR/prompts/quality${workspace_slug:+-$workspace_slug}.sent.md"
  log "quality $slot_name batch $batch starting"
  success=true
  if [ -n "${window_end:-}" ]; then
    # Setup (including template expansion and roster checks) can cross the
    # cutoff. Check the clock again immediately before paying for a worker.
    launch_time=$(date +%s)
    if [ "$launch_time" -gt "$last_start" ]; then
      summarize cutoff
      exit 0
    fi
    seconds_left=$((window_end-launch_time-90))
    timeout --kill-after=10s "${seconds_left}s" bash -c "$QUALITY_CMD" 9>&- >/dev/null 2>&1 || success=false
  else
    timeout --kill-after=90s 4h bash -c "$QUALITY_CMD" 9>&- >/dev/null 2>&1 || success=false
  fi
  bash "$PKG_DIR/bin/cost-log.sh" quality "$slot_name-batch-$batch" "$start" "$QUALITY_CMD" "${QUALITY_MODEL:-}" "${window_end:+$batch}" || true
  printf '%s %s %s success=%s\n' "$start" "$branch" "$batch" "$success" >>"$QDIR/quality.log"
  previous=$(jq -r .progress <<<"$snapshot")
  snapshot=$(queue status) || retry_slot ledger
  [ "$success" = true ] || retry_slot agent
  [ -s "$report" ] && [ -s "$QUALITY_RECEIPT" ] || retry_slot missing-receipt
  grep -q '[^[:space:]]' "$report" || retry_slot blank-report
  if grep -Eq '^[[:space:]]*BLOCKED[[:space:]]*$' "$report"; then retry_slot blocked; fi
  observe_pr || retry_slot github
  [ "$pr_state" != CLOSED ] || retry_slot closed
  proof=(--head '' --pr '')
  if [ "$pr_state" = OPEN ] || [ "$pr_state" = MERGED ]; then
    proof=(--head "$(jq -r .headRefOid <<<"$pr_info")" --pr "$(jq -r .number <<<"$pr_info")")
  fi
  verified=$(queue finish --batch "$batch" "${proof[@]}" <"$QUALITY_RECEIPT") || retry_slot invalid-receipt
  snapshot="$verified"
  # A worker can lose stdout after the completed checks have been published.
  # Reconcile only explicitly requested tests against this sealed receipt.
  if [ -n "$workspace_slug" ] && [ -s "$PKG_DIR/quality-workspaces-v1/quality-coverage.mjs" ] &&
    jq -e 'any(.results[]; .recover==true)' "$QUALITY_RECEIPT" >/dev/null; then
    if node --no-warnings "$PKG_DIR/quality-workspaces-v1/quality-coverage.mjs" --db "$QUALITY_DB" --day "$today" \
        --receipt "$QUALITY_RECEIPT" --apply >/dev/null; then
      snapshot=$(queue status) || retry_slot ledger
    else
      log "quality: could not verify coverage, keeping checks open"
    fi
  fi
  jq 'del(.items)' <<<"$snapshot" >"$dir/verified.json"
  if jq -e .finished >/dev/null <<<"$snapshot"; then
    summarize finished
    rm -f "$QDIR/open-slot" "$QUALITY_BATCH_DIR/failures"
    if [ "$pr_state" = OPEN ] && [ -n "${QUALITY_ASSIGNEE:-}" ]; then
      gh pr edit "$pr" -R "$GH_REPO" --add-assignee "$QUALITY_ASSIGNEE" --add-reviewer "$QUALITY_ASSIGNEE" >/dev/null 2>&1 || log "quality: could not assign $pr"
    fi
    if [ -n "${NOTIFY_CMD:-}" ]; then
      MSG="issue-pilot: quality $slot_name finished, PR $pr, decisions $(jq -r '.totals.owner//0' <<<"$snapshot")" bash -c "$NOTIFY_CMD" || true
    fi
    break
  fi
  if jq -e '.sleeping' <<<"$snapshot" >/dev/null; then
    summarize waiting
    exit 0
  fi
  [ "$(jq -r .progress <<<"$snapshot")" != "$previous" ] || retry_slot no-progress
  rm -f "$QUALITY_BATCH_DIR/failures"
  summarize continuing
  if [ "$rotate" = true ] && [ -z "${window_end:-}" ]; then exit 75; fi
done
