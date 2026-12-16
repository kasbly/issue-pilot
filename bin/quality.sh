#!/usr/bin/env bash
# quality: the daily AI-reply quality pass. Once a day (QUALITY_HOUR in QUALITY_TZ)
# one agent session (QUALITY_CMD) follows the repo's own quality pipeline: collect
# reports, judge them, write a failing test for each real problem, fix it at the
# source, prove it, and open ONE PR against BASE_BRANCH. Anything that needs a human
# decision becomes an issue labelled QUALITY_LABEL. Both go to QUALITY_ASSIGNEE: the
# pilot never merges the PR, and its lanes never take those issues.
#   quality.sh tick            timer entrypoint: run today's pass if its slot passed
#   quality.sh --now           run a pass now (panel "Run now"), past the gates
#   quality.sh after-release   after a verified promotion: QUALITY_AFTER_RELEASE_CMD
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME"
QDIR="$STATE_DIR/quality"
mkdir -p "$QDIR"

if [ "${1:-tick}" = "after-release" ]; then
  # site-specific: e.g. wait for the deploy, apply the changed content, republish the
  # tests people rate. Must wait for the deploy itself — promotion ends at the merge.
  [ -n "${QUALITY_AFTER_RELEASE_CMD:-}" ] || exit 0
  log "quality: after-release step"
  if bash -c "$QUALITY_AFTER_RELEASE_CMD" >>"$QDIR/after-release.log" 2>&1; then r=ok; else r=FAILED; fi
  echo "$(date +%s) $r" >"$QDIR/after-release-last"
  log "quality: after-release $r (details: state/quality/after-release.log)"
  [ "$r" = ok ] || [ -z "${NOTIFY_CMD:-}" ] || MSG="issue-pilot: quality after-release step FAILED" bash -c "$NOTIFY_CMD" || true
  exit 0
fi

exec 9>"$QDIR/run.lock"
flock -n 9 || { log "quality pass already running — skipping"; exit 0; }

today=$(quality_date +%F)
if [ "${1:-tick}" != "--now" ]; then
  paused && { log "system paused — quality pass skipped"; exit 0; }
  [ "${QUALITY_ENABLED:-false}" = "true" ] || exit 0
  quality_due || exit 0
fi

# the pace gate follows the model, as for promote/campaign: a Claude model bills a
# paced account (defer when none is behind its line); grok-*/gpt-* use their own quota
uses_claude="${QUALITY_USES_CLAUDE:-true}"
case "${QUALITY_MODEL:-}" in grok-*|gpt-*) uses_claude=false ;; ?*) uses_claude=true ;; esac
if [ "$uses_claude" = "true" ] && ! pick_claude_account; then
  log "quality pass deferred — the next hourly check retries"
  exit 0
fi
echo "$today" >"$QDIR/day"   # claimed: a failed pass waits for tomorrow or "Run now"

log "quality pass starting"
touch "$QDIR/active"
# also on a stop or timeout: a stale marker reads as "running" to anything that waits on it
trap 'rm -f "$QDIR/active"' EXIT
trap 'exit 143' TERM INT
start=$(date +%s)
start_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
report="$QDIR/report-$today.md"
export GH_REPO READY_LABEL BASE_BRANCH="${BASE_BRANCH:-main}" \
  REPO_DIR="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}" \
  QUALITY_LABEL="${QUALITY_LABEL:-quality/needs-you}" QUALITY_BRANCH="quality/$today" \
  QUALITY_PIPELINE_DOC="${QUALITY_PIPELINE_DOC:-}" QUALITY_REPORT="$report" \
  QUALITY_MODEL="${QUALITY_MODEL:-}" QUALITY_EFFORT="${QUALITY_EFFORT:-}"
# render the prompt here, once: the CMD sends "$QUALITY_PROMPT", and the panel shows
# this exact text as "as sent last run"
# the pass follows the pipeline document as it is on BASE_BRANCH right now
git -C "$REPO_DIR" fetch -q origin "$BASE_BRANCH" 2>/dev/null || log "quality: could not fetch origin/$BASE_BRANCH"
QUALITY_PROMPT="$(envsubst <"${QUALITY_PROMPT_FILE:-examples/quality.md}")"
[ -n "${QUALITY_PROMPT_EXTRA:-}" ] && [ -f "$QUALITY_PROMPT_EXTRA" ] && QUALITY_PROMPT+=$'\n\n'"$(cat "$QUALITY_PROMPT_EXTRA")"
export QUALITY_PROMPT
mkdir -p "$STATE_DIR/prompts"
{ printf '<!-- sent %s · %s · %s -->\n' "$start_iso" "${QUALITY_MODEL:-model from QUALITY_CMD}" \
    "${QUALITY_PROMPT_FILE:-examples/quality.md}${QUALITY_PROMPT_EXTRA:+ + $QUALITY_PROMPT_EXTRA}"
  printf '%s\n' "$QUALITY_PROMPT"; } >"$STATE_DIR/prompts/quality.sent.md"
outcome=finished
bash -c "$QUALITY_CMD" >>"$QDIR/quality.log" 2>&1 || outcome="agent exited non-zero"
bash "$PKG_DIR/bin/cost-log.sh" quality "$today" "$start" "$QUALITY_CMD" "${QUALITY_MODEL:-}" || true

# only verified state counts: the PR this pass opened, and the issues it filed
pr=$(gh pr list -R "$GH_REPO" --state all --head "quality/$today" --json url,createdAt \
  --jq "[.[] | select(.createdAt >= \"$start_iso\")][0].url // \"\"" 2>/dev/null || true)
# a person reviews and merges the PR and decides the issues: assign them here, not in
# the prompt
if [ -n "$pr" ] && [ -n "${QUALITY_ASSIGNEE:-}" ]; then
  gh pr edit "$pr" -R "$GH_REPO" --add-assignee "$QUALITY_ASSIGNEE" --add-reviewer "$QUALITY_ASSIGNEE" >/dev/null 2>&1 \
    || log "quality: could not assign $pr to $QUALITY_ASSIGNEE"
fi
new_issues=$(gh issue list -R "$GH_REPO" --state all --label "$QUALITY_LABEL" --search "created:>=$start_iso" \
  --limit 100 --json number --jq '.[].number' 2>/dev/null || true)
filed=$(grep -c . <<<"$new_issues" || true)
for n in $new_issues; do
  [ -n "${QUALITY_ASSIGNEE:-}" ] && { gh issue edit "$n" -R "$GH_REPO" --add-assignee "$QUALITY_ASSIGNEE" >/dev/null 2>&1 \
    || log "quality: could not assign #$n to $QUALITY_ASSIGNEE"; }
done
# a decision is never worker-lane work, whoever added the ready label
for n in $(gh issue list -R "$GH_REPO" --state open --label "$QUALITY_LABEL" --label "$READY_LABEL" \
    --limit 100 --json number --jq '.[].number' 2>/dev/null); do
  gh issue edit "$n" -R "$GH_REPO" --remove-label "$READY_LABEL" >/dev/null 2>&1 && log "quality: removed $READY_LABEL from #$n"
done
[ -s "$report" ] || outcome="$outcome, no report"
echo "$(date +%s) ${pr:--} ${filed:-0} $outcome" >"$QDIR/last"
log "quality pass $outcome after $(( ($(date +%s) - start) / 60 ))m — PR: ${pr:-none}, needs-you issues: ${filed:-0}"
[ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: quality pass $outcome — PR: ${pr:-none}, needs you: ${filed:-0}" bash -c "$NOTIFY_CMD" || true; }
exit 0
