#!/usr/bin/env bash
# marketing-quality: the nightly marketing design check. After the reply quality pass, one
# agent session follows the repo's own marketing pipeline document: collect what merchants
# did with the designs, check the ones they left or changed, and publish the checks.
#   marketing-quality.sh tick      timer entrypoint: run tonight's pass if it is due
#   marketing-quality.sh --now     run a pass now, past the switches and the hours
#   marketing-quality.sh --trial   a pass that publishes nothing: READ, without the keys
# It has its own script because bin/quality.sh holds the reply loop's private-review and
# repair-queue rules, which do not fit this pass. Nothing here changes the reply loop: the
# two share one lock, so they never run side by side on the same model quota.
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME"
umask 077
action="${1:-tick}"
case "$action" in
  tick|--now|--trial) ;;
  *) echo "usage: marketing-quality [tick | --now | --trial]" >&2; exit 2 ;;
esac

REPLY_DIR="$STATE_DIR/quality"
MDIR="$STATE_DIR/quality-marketing"
reply_hour="${QUALITY_HOUR:-3}"
read_clock() { read -r today h m s < <(quality_date '+%F %H %M %S'); h=$((10#$h)) m=$((10#$m)) s=$((10#$s)); }

# reply_done: 0 once tonight's reply pass is over. A site with the repair window works a
# fixed two hours and then writes its summary; any other site claims the day when it starts
# and holds the lock until it ends (the lock itself is taken below).
reply_done() {
  [ "${QUALITY_ENABLED:-false}" = true ] || return 0
  if [ -s "$PKG_DIR/quality-drain-v1/quality-window.mjs" ]; then
    [ "$h" -ge $((reply_hour + 2)) ] || return 1
    [ ! -s "$REPLY_DIR/window-$today.started" ] || [ -s "$REPLY_DIR/window-$today.json" ]
  else
    [ "$(cat "$REPLY_DIR/day" 2>/dev/null)" = "$today" ]
  fi
}
# due: 0 when the timer may start tonight's pass. From QUALITY_MARKETING_NIGHT_END on it
# stops waiting for a reply pass that never came or never finished its summary.
due() {
  [ "$(cat "$MDIR/day" 2>/dev/null)" != "$today" ] || return 1
  [ "$h" -ge "${QUALITY_MARKETING_HOUR:-5}" ] || return 1
  [ "$h" -ge "$night_end" ] || reply_done
}
night_end="${QUALITY_MARKETING_NIGHT_END:-7}"

read_clock
if [ "$action" = tick ]; then
  [ "${QUALITY_MARKETING_ENABLED:-false}" = true ] || exit 0
  paused && { log "system paused — marketing quality pass skipped"; exit 0; }
  # before touching the reply loop's lock: holding it even briefly at 03:00 would make the
  # reply timer skip its slot
  due || exit 0
fi

mkdir -p "$MDIR" "$REPLY_DIR"
exec 9>"$MDIR/run.lock"
flock -n 9 || { log "marketing quality pass already running — skipping"; exit 0; }
exec 8>"$REPLY_DIR/run.lock"
flock -n 8 || { log "marketing quality: the reply pass is running — waiting for it"; exit 0; }
read_clock
if [ "$action" = tick ]; then due || exit 0; fi

# the reply loop's lock is held for the whole pass, so end well before its next slot
limit=$(( ${QUALITY_MARKETING_MAX_HOURS:-4} * 3600 ))
if [ "${QUALITY_ENABLED:-false}" = true ]; then
  left=$(( (reply_hour * 3600 - h * 3600 - m * 60 - s + 86400) % 86400 - 600 ))
  [ "$left" -ge "$limit" ] || limit=$left
fi
if [ "$limit" -lt 1800 ]; then
  log "marketing quality: the reply pass starts soon — not starting"
  [ "$action" = tick ] && exit 0 || exit 1
fi

fail() { echo "$(date +%s) - preflight failed: $1" >"$MDIR/last"; log "marketing quality preflight failed: $1"; exit 1; }
pass_mode="${QUALITY_MARKETING_PASS_MODE:-READ}"
case "$pass_mode" in READ|PR) ;; *) fail "QUALITY_MARKETING_PASS_MODE must be READ or PR" ;; esac
# a pass the timer starts after the night only reads: fixes wait for the next night
if [ "$action" = tick ] && [ "$h" -ge "$night_end" ]; then pass_mode=READ; fi
[ "$action" != --trial ] || pass_mode=TRIAL

MODEL="${QUALITY_MARKETING_MODEL:-${QUALITY_MODEL:-}}"
CMD="${QUALITY_MARKETING_CMD:-${QUALITY_CMD:-}}"
[ -n "$CMD" ] || fail "no QUALITY_MARKETING_CMD or QUALITY_CMD"
[ -n "${QUALITY_MARKETING_WORKSPACE:-}" ] || fail "no QUALITY_MARKETING_WORKSPACE"
[ -n "${QUALITY_MARKETING_PIPELINE_DOC:-}" ] || fail "no QUALITY_MARKETING_PIPELINE_DOC"
BASE_BRANCH="${BASE_BRANCH:-main}" REPO_DIR="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}"
timeout 5m git -C "$REPO_DIR" fetch -q origin "$BASE_BRANCH" 2>/dev/null || fail "git fetch"
doc=$(git -C "$REPO_DIR" show "origin/$BASE_BRANCH:$QUALITY_MARKETING_PIPELINE_DOC" 2>/dev/null) || doc=
[ -n "$doc" ] || fail "$QUALITY_MARKETING_PIPELINE_DOC is not on $BASE_BRANCH"

# the pace gate follows the model, as in quality.sh
uses_claude="${QUALITY_MARKETING_USES_CLAUDE:-${QUALITY_USES_CLAUDE:-true}}"
case "$MODEL" in gpt-*) uses_claude=false ;; ?*) uses_claude=true ;; esac
if [ "$uses_claude" = true ] && ! pick_claude_account; then
  log "marketing quality pass deferred — the next hourly check retries"
  exit 0
fi

start=$(date +%s) start_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
name="$today"; [ "$action" = tick ] || name="$today-$(printf '%02d%02d' "$h" "$m")-$$"
end=$(( h * 60 + m + limit / 60 - 5 ))
export GH_REPO BASE_BRANCH REPO_DIR QUALITY_PASS_MODE="$pass_mode" \
  QUALITY_BRANCH="marketing-quality/$name" QUALITY_REPORT="$MDIR/report-$name.md" \
  QUALITY_WORKSPACE="$QUALITY_MARKETING_WORKSPACE" QUALITY_PIPELINE_DOC="$QUALITY_MARKETING_PIPELINE_DOC" \
  QUALITY_FINISH_BY="$(printf '%02d:%02d' $((end / 60 % 24)) $((end % 60)))${QUALITY_TZ:+ $QUALITY_TZ}" \
  QUALITY_MODEL="$MODEL" QUALITY_EFFORT="${QUALITY_MARKETING_EFFORT:-${QUALITY_EFFORT:-}}"
# Only these names are filled in, so a key can never be written into the saved prompt.
vars='$GH_REPO $BASE_BRANCH $REPO_DIR $QUALITY_PASS_MODE $QUALITY_BRANCH $QUALITY_REPORT $QUALITY_WORKSPACE $QUALITY_PIPELINE_DOC $QUALITY_FINISH_BY'
QUALITY_PROMPT=$(envsubst "$vars" <"${QUALITY_MARKETING_PROMPT_FILE:-$PKG_DIR/examples/marketing-quality.md}") || fail "prompt file"
[ -n "$QUALITY_PROMPT" ] || fail "empty prompt"
if [ -n "${QUALITY_MARKETING_PROMPT_EXTRA:-}" ]; then
  [ -s "$QUALITY_MARKETING_PROMPT_EXTRA" ] || fail "QUALITY_MARKETING_PROMPT_EXTRA"
  QUALITY_PROMPT+=$'\n\n'"$(cat "$QUALITY_MARKETING_PROMPT_EXTRA")"
fi
export QUALITY_PROMPT
# the session's own keys, named in conf; a trial gets none, so it cannot publish
for key in ${QUALITY_MARKETING_EXPORT:-}; do
  [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || fail "QUALITY_MARKETING_EXPORT: bad name"
  if [ "$action" = --trial ]; then unset "$key"; elif [ -n "${!key:-}" ]; then export "${key?}"; fi
done

mkdir -p "$STATE_DIR/prompts"
{ printf '<!-- sent %s · %s -->\n' "$start_iso" "${MODEL:-model from the command}"
  printf '%s\n' "$QUALITY_PROMPT"; } >"$STATE_DIR/prompts/quality-marketing.sent.md"
# Once the session starts it may have published: claim the night first, and leave a
# failed one to a person (--now), as the reply loop does.
if [ "$action" = tick ]; then echo "$today" >"$MDIR/day.tmp"; mv "$MDIR/day.tmp" "$MDIR/day"; fi
touch "$MDIR/active"
trap 'rm -f "$MDIR/active"' EXIT
trap 'exit 143' TERM INT
log "marketing quality pass starting: $pass_mode, $QUALITY_WORKSPACE, at most $((limit / 60))m"
outcome=finished rc=0
timeout --kill-after=90s "${limit}s" bash -c "$CMD" 8>&- 9>&- >"$MDIR/session.log" 2>&1 || rc=$?
if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then outcome="stopped at its time limit"; elif [ "$rc" != 0 ]; then outcome="agent exited non-zero"; fi
bash "$PKG_DIR/bin/cost-log.sh" quality "marketing-$name" "$start" "$CMD" "$MODEL" || true
if [ ! -s "$QUALITY_REPORT" ]; then outcome="$outcome, no report"
elif grep -qx 'BLOCKED' "$QUALITY_REPORT"; then outcome=blocked; fi

# only verified state counts: the PR this pass opened from the repo's own branch
pr=
if [ "$pass_mode" = PR ]; then
  pr=$(gh pr list -R "$GH_REPO" --state all --head "$QUALITY_BRANCH" --base "$BASE_BRANCH" --json url,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository == false)][0].url // ""' 2>/dev/null || true)
  assignee="${QUALITY_MARKETING_ASSIGNEE:-${QUALITY_ASSIGNEE:-}}"
  if [ -n "$pr" ] && [ -n "$assignee" ]; then
    gh pr edit "$pr" -R "$GH_REPO" --add-assignee "$assignee" --add-reviewer "$assignee" >/dev/null 2>&1 \
      || log "marketing quality: could not assign $pr"
  fi
fi
echo "$(date +%s) ${pr:--} $pass_mode $outcome" >"$MDIR/last"
log "marketing quality pass $outcome after $(( ($(date +%s) - start) / 60 ))m — PR: ${pr:-none}"
[ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: marketing quality pass ($pass_mode) $outcome — PR: ${pr:-none}" bash -c "$NOTIFY_CMD" || true; }
[ "$outcome" = finished ]
