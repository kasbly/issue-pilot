#!/usr/bin/env bash
# quality: the nightly quality loops. Each loop is one agent session (QUALITY_CMD) a
# day that follows one of the repo's own quality pipelines. The "reply" loop (the
# AI-reply pass, the default) collects reports, judges them, writes a failing test for
# each real problem, fixes it at the source, proves it, and opens ONE PR against
# BASE_BRANCH; anything that needs a human decision becomes an issue labelled
# QUALITY_LABEL. Another loop (e.g. "marketing", QUALITY_MARKETING_* keys) runs its own
# prompt the same way, after the reply loop and never beside it: both share the model
# quota. PRs and issues go to QUALITY_ASSIGNEE: the pilot never merges a PR, and its
# lanes never take those issues.
#   quality.sh tick            timer entrypoint: each loop in QUALITY_LOOPS, in order,
#                              runs today's pass if its slot passed
#   quality.sh --now           run a pass now (panel "Run now"), past the gates
#   quality.sh after-release   after a verified promotion: QUALITY_AFTER_RELEASE_CMD
#   quality.sh --read          one reading round: judge the next batch of the backlog,
#                              change nothing, append real problems to findings.md
#   quality.sh --catch-up [N]  reading rounds back to back until one reports nothing
#                              left (at most N, QUALITY_CATCHUP_MAX, default 8)
# `--loop NAME` (or QUALITY_LOOP=NAME) picks the loop for the modes above; without
# it they act on the reply loop, as they always did.
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME"

# --loop may come anywhere: "--now --loop marketing" must never start a reply pass
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --loop) export QUALITY_LOOP="${2:?--loop needs a loop name}"; shift 2 ;;
    --loop=*) export QUALITY_LOOP="${1#--loop=}"; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- ${args[@]+"${args[@]}"}

if [ "${1:-tick}" = "tick" ] && [ -z "${QUALITY_LOOP:-}" ]; then
  # one timer for every loop: in order, each in its own process, so the reply pass ends
  # before the next loop looks at the night
  rc=0
  for l in $(quality_loops); do
    [ "$l" = reply ] || [ "$(quality_get "$l" ENABLED false)" = "true" ] || continue
    QUALITY_LOOP="$l" bash "$PKG_DIR/bin/quality.sh" tick || { r=$?; [ "$rc" -ne 0 ] || rc=$r; }
  done
  exit "$rc"
fi

loop="${QUALITY_LOOP:-reply}"
[[ "$loop" =~ ^[a-z][a-z0-9-]*$ ]] || { echo "quality: bad loop name '$loop'" >&2; exit 1; }
QDIR=$(quality_dir "$loop")
mkdir -p "$QDIR"
if [ "$loop" = reply ]; then
  name=quality prefix=quality tag=quality
  def_prompt=examples/quality.md def_read=examples/quality-read.md def_label=quality/needs-you
else
  # another loop: its own branch prefix, prompt, state; no issues and no reading prompt
  # unless configured (its pipeline may need to publish what it read to move on)
  name="$loop quality" tag="quality-$loop"
  prefix=$(quality_get "$loop" BRANCH_PREFIX "$loop-quality")
  def_prompt="examples/$loop-quality.md" def_read="" def_label=""
fi
prompt_file=$(quality_get "$loop" PROMPT_FILE "$def_prompt")
read_prompt_file=$(quality_get "$loop" READ_PROMPT_FILE "$def_read")
prompt_extra=$(quality_get "$loop" PROMPT_EXTRA)
label=$(quality_get "$loop" LABEL "$def_label")
# shared with the reply loop unless the loop sets its own
q_cmd=$(quality_get "$loop" CMD "${QUALITY_CMD:-}")
q_model=$(quality_get "$loop" MODEL "${QUALITY_MODEL:-}")
q_effort=$(quality_get "$loop" EFFORT "${QUALITY_EFFORT:-}")
q_assignee=$(quality_get "$loop" ASSIGNEE "${QUALITY_ASSIGNEE:-}")

# other loops that are due: the reply loop's backlog reading gives way to them
others_due() {
  local l
  for l in $(quality_loops); do
    [ "$l" != "$loop" ] && [ "$(quality_get "$l" ENABLED false)" = "true" ] && quality_due "$l" && return 0
  done
  return 1
}

if [ "${1:-tick}" = "after-release" ]; then
  [ "$loop" = reply ] || { echo "quality: after-release belongs to the reply loop" >&2; exit 1; }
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

if [ "${1:-}" = "--catch-up" ]; then
  # stops early for the daily pass (and the loops after it), so a long catch-up never
  # holds their slot
  max="${2:-$(quality_get "$loop" CATCHUP_MAX "${QUALITY_CATCHUP_MAX:-8}")}"
  log "$name catch-up: up to $max reading rounds"
  for round in $(seq 1 "$max"); do
    quality_due "$loop" && { log "$name catch-up: the daily pass is due — stopping"; break; }
    [ "$loop" = reply ] && others_due && { log "$name catch-up: another loop's pass is due — stopping"; break; }
    bash "$PKG_DIR/bin/quality.sh" --read
    r=$(cut -d' ' -f2- "$QDIR/read-last" 2>/dev/null)
    case "$r" in
      "finished, nothing left") log "$name catch-up: done after $round rounds"; break ;;
      finished) ;;
      *) log "$name catch-up: round $round ended '$r' — stopping"; break ;;
    esac
  done
  [ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: $name catch-up stopped after round $round — ${r:-no round ran}" bash -c "$NOTIFY_CMD" || true; }
  exit 0
fi
mode=pass
[ "${1:-}" = "--read" ] && mode=read

exec 9>"$QDIR/run.lock"
if ! flock -n 9; then
  log "$name pass already running — skipping"
  [ "$mode" = read ] && echo "$(date +%s) busy" >"$QDIR/read-last"
  exit 0
fi
# a loop after another (default: after the reply loop) also holds that loop's lock for
# its whole run: the two never run side by side, whoever started them
after=""
if [ "$loop" != reply ]; then
  after=$(quality_get "$loop" AFTER reply)
  [ "$after" = none ] && after=""
fi
if [ -n "$after" ]; then
  adir=$(quality_dir "$after"); mkdir -p "$adir"
  exec 8>"$adir/run.lock"
  if ! flock -n 8; then
    log "$name: the $after pass is running — waiting for it"
    [ "$mode" = read ] && echo "$(date +%s) busy" >"$QDIR/read-last"
    exit 0
  fi
fi

today=$(quality_date +%F)
# what a non-reply pass may do: READ (collect, check, publish, report) or PR (also fix,
# in one PR). The first weeks of a new loop are READ; a reading round is always READ.
pass_mode=$(quality_get "$loop" PASS_MODE READ)
case "$pass_mode" in READ|PR) ;; *) pass_mode=READ ;; esac
[ "$mode" = read ] && pass_mode=READ
if [ "${1:-tick}" != "--now" ] && [ "$mode" = pass ]; then
  paused && { log "system paused — $name pass skipped"; exit 0; }
  [ "$(quality_get "$loop" ENABLED false)" = "true" ] || exit 0
  quality_due "$loop" || exit 0
  if [ -n "$after" ]; then
    # the earlier loop goes first while the night lasts; once the night has ended, this
    # loop no longer waits for a pass that never started
    if [ "$(quality_get "$after" ENABLED false)" = "true" ] && quality_due "$after" && quality_in_night; then
      log "$name: the $after pass has not run yet today — waiting for it"
      exit 0
    fi
    # the earlier pass took the night (cut at the end hour, or this pass starts after the
    # night): read only, and leave fixes for the next night
    if [ "$pass_mode" = PR ] && { [ "$(cat "$adir/capped" 2>/dev/null)" = "$today" ] || ! quality_in_night; }; then
      pass_mode=READ
      log "$name: the $after pass ran past the night — READ only, fixes wait for the next night"
    fi
  fi
fi

# the pace gate follows the model, as for promote/campaign: a Claude model bills a
# paced account (defer when none is behind its line); grok-*/gpt-* use their own quota
uses_claude=$(quality_get "$loop" USES_CLAUDE "${QUALITY_USES_CLAUDE:-true}")
case "$q_model" in grok-*|gpt-*) uses_claude=false ;; ?*) uses_claude=true ;; esac
if [ "$uses_claude" = "true" ] && ! pick_claude_account; then
  log "$name pass deferred — the next hourly check retries"
  exit 0
fi
[ "$mode" = pass ] && echo "$today" >"$QDIR/day"   # claimed: a failed pass waits for tomorrow or "Run now"

log "$name $mode starting"
touch "$QDIR/active"
# also on a stop or timeout: a stale marker reads as "running" to anything that waits on it
trap 'rm -f "$QDIR/active"' EXIT
trap 'exit 143' TERM INT
start=$(date +%s)
start_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
branch="$prefix/$today" report="$QDIR/report-$today.md"
# a reading round's branch is only its worktree's: never pushed
[ "$mode" = read ] && { branch="$prefix/$today-read-$(date +%H%M)"; report="$QDIR/report-${branch#"$prefix"/}.md"; }
export GH_REPO READY_LABEL BASE_BRANCH="${BASE_BRANCH:-main}" \
  REPO_DIR="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}" QUALITY_FINDINGS="$QDIR/findings.md" \
  QUALITY_LABEL="$label" QUALITY_BRANCH="$branch" \
  QUALITY_PIPELINE_DOC="$(quality_get "$loop" PIPELINE_DOC)" QUALITY_REPORT="$report" \
  QUALITY_MODEL="$q_model" QUALITY_EFFORT="$q_effort"
if [ "$loop" != reply ]; then
  export QUALITY_LOOP="$loop" QUALITY_PASS_MODE="$pass_mode" QUALITY_WORKSPACE="$(quality_get "$loop" WORKSPACE)"
  # conf keys this loop's session needs (e.g. a publishing key): exported to its session
  # only, never to the reply loop's, and never printed
  for k in $(quality_get "$loop" EXPORT); do
    if [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [ -n "${!k:-}" ]; then export "${k?}"; fi
  done
fi
# render the prompt here, once: the CMD sends "$QUALITY_PROMPT", and the panel shows
# this exact text as "as sent last run"
# the pass follows the pipeline document as it is on BASE_BRANCH right now
git -C "$REPO_DIR" fetch -q origin "$BASE_BRANCH" 2>/dev/null || log "$name: could not fetch origin/$BASE_BRANCH"
QUALITY_PROMPT="$(envsubst <"$prompt_file")"
[ -n "$prompt_extra" ] && [ -f "$prompt_extra" ] && QUALITY_PROMPT+=$'\n\n'"$(cat "$prompt_extra")"
# last, so it overrides where the work lands in both texts above
[ "$mode" = read ] && [ -n "$read_prompt_file" ] && QUALITY_PROMPT+=$'\n\n'"$(envsubst <"$read_prompt_file")"
export QUALITY_PROMPT
mkdir -p "$STATE_DIR/prompts"
sent="$STATE_DIR/prompts/$tag.sent.md"; [ "$mode" = read ] && sent="$STATE_DIR/prompts/$tag-read.sent.md"
{ printf '<!-- sent %s · %s · %s -->\n' "$start_iso" "${QUALITY_MODEL:-model from QUALITY_CMD}" \
    "$prompt_file${prompt_extra:+ + $prompt_extra}"
  printf '%s\n' "$QUALITY_PROMPT"; } >"$sent"

# a timer-started reply pass ends at QUALITY_END_HOUR, so the loops after it get the rest
# of the night; "Run now", reading rounds and a pass that starts after the night are not cut
cap=""
if [ "$loop" = reply ] && [ "$mode" = pass ] && [ "${1:-tick}" != "--now" ] && [ -n "${QUALITY_END_HOUR:-}" ] && quality_in_night; then
  if command -v timeout >/dev/null 2>&1; then cap=$(quality_secs_until "$QUALITY_END_HOUR")
  else log "$name: no timeout command — the pass is not cut at ${QUALITY_END_HOUR}:00"; fi
fi
outcome=finished
if [ -n "$cap" ]; then
  log "$name: cut at $(printf %02d "$((10#$QUALITY_END_HOUR))"):00, in $((cap / 60))m"
  rc=0
  timeout --kill-after=300 "$cap" bash -c "$q_cmd" >>"$QDIR/quality.log" 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    124|137) outcome="stopped at the $(printf %02d "$((10#$QUALITY_END_HOUR))"):00 cap"; echo "$today" >"$QDIR/capped" ;;
    *) outcome="agent exited non-zero" ;;
  esac
else
  bash -c "$q_cmd" >>"$QDIR/quality.log" 2>&1 || outcome="agent exited non-zero"
fi
bash "$PKG_DIR/bin/cost-log.sh" "$prefix" "${branch#"$prefix"/}" "$start" "$q_cmd" "$q_model" || true

if [ "$mode" = read ]; then
  if [ ! -s "$report" ]; then outcome="$outcome, no report"
  elif [ "$outcome" = finished ] && [ "$(grep -v '^[[:space:]]*$' "$report" | tail -1)" = "NOTHING LEFT" ]; then
    outcome="finished, nothing left"
  fi
  echo "$(date +%s) $outcome" >"$QDIR/read-last"
  log "$name read $outcome after $(( ($(date +%s) - start) / 60 ))m — $(basename "$report")"
  exit 0
fi

# only verified state counts: the PR this pass opened, and the issues it filed
pr=$(gh pr list -R "$GH_REPO" --state all --head "$prefix/$today" --json url,createdAt \
  --jq "[.[] | select(.createdAt >= \"$start_iso\")][0].url // \"\"" 2>/dev/null || true)
# a person reviews and merges the PR and decides the issues: assign them here, not in
# the prompt
if [ -n "$pr" ] && [ -n "$q_assignee" ]; then
  gh pr edit "$pr" -R "$GH_REPO" --add-assignee "$q_assignee" --add-reviewer "$q_assignee" >/dev/null 2>&1 \
    || log "$name: could not assign $pr to $q_assignee"
fi
filed=0
# a loop with no label files no issues (its "needs you" items stay in its report)
if [ -n "$label" ]; then
  new_issues=$(gh issue list -R "$GH_REPO" --state all --label "$label" --search "created:>=$start_iso" \
    --limit 100 --json number --jq '.[].number' 2>/dev/null || true)
  filed=$(grep -c . <<<"$new_issues" || true)
  for n in $new_issues; do
    [ -n "$q_assignee" ] && { gh issue edit "$n" -R "$GH_REPO" --add-assignee "$q_assignee" >/dev/null 2>&1 \
      || log "$name: could not assign #$n to $q_assignee"; }
  done
  # a decision is never worker-lane work, whoever added the ready label
  for n in $(gh issue list -R "$GH_REPO" --state open --label "$label" --label "$READY_LABEL" \
      --limit 100 --json number --jq '.[].number' 2>/dev/null); do
    gh issue edit "$n" -R "$GH_REPO" --remove-label "$READY_LABEL" >/dev/null 2>&1 && log "$name: removed $READY_LABEL from #$n"
  done
fi
[ -s "$report" ] || outcome="$outcome, no report"
echo "$(date +%s) ${pr:--} ${filed:-0} $outcome" >"$QDIR/last"
log "$name pass $outcome after $(( ($(date +%s) - start) / 60 ))m — PR: ${pr:-none}, needs-you issues: ${filed:-0}"
[ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: $name pass $outcome — PR: ${pr:-none}, needs you: ${filed:-0}" bash -c "$NOTIFY_CMD" || true; }
# read what the pass's budget left over, so the next pass starts from the findings
if [ "$(quality_get "$loop" CATCHUP_AFTER_PASS false)" = "true" ]; then
  exec 9>&- 8>&-   # release the locks: each reading round, and the loops after this one, take them
  # the loops after the reply pass come before its backlog reading: they wait for the
  # pass, not for the backlog
  if [ "$loop" = reply ]; then
    for l in $(quality_loops); do
      [ "$l" = reply ] || [ "$(quality_get "$l" ENABLED false)" != "true" ] ||
        QUALITY_LOOP="$l" bash "$PKG_DIR/bin/quality.sh" tick || log "$name: the $l tick exited non-zero"
    done
  fi
  bash "$PKG_DIR/bin/quality.sh" --catch-up
fi
exit 0
