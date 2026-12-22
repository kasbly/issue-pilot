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
#   quality.sh --read          one reading round: judge the next batch of the backlog,
#                              change nothing, append real problems to findings.md
#   quality.sh --catch-up [N]  reading rounds back to back until one reports nothing
#                              left (at most N, QUALITY_CATCHUP_MAX, default 8)
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME"
umask 077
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

if [ "${1:-}" = "--catch-up" ]; then
  # stops early for the daily pass, so a long catch-up never holds its slot
  max="${2:-${QUALITY_CATCHUP_MAX:-8}}"
  [[ "$max" =~ ^[1-9][0-9]*$ ]] || { log "invalid reading round limit"; exit 2; }
  log "quality catch-up: up to $max reading rounds"
  for round in $(seq 1 "$max"); do
    paused && { log "quality catch-up: paused"; break; }
    quality_due && { log "quality catch-up: the daily pass is due — stopping"; break; }
    # A failed child cannot inherit the previous round's success.
    if ! bash "$PKG_DIR/bin/quality.sh" --read; then
      r="reading failed"; log "quality catch-up: $r"; break
    fi
    r=$(cut -d' ' -f2- "$QDIR/read-last" 2>/dev/null)
    case "$r" in
      "finished, nothing left") log "quality catch-up: done after $round rounds"; break ;;
      finished) ;;
      *) log "quality catch-up: round $round ended '$r' — stopping"; break ;;
    esac
  done
  [ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: quality catch-up stopped after round $round — ${r:-no round ran}" bash -c "$NOTIFY_CMD" || true; }
  exit 0
fi
mode=pass
drain_dir="$PKG_DIR/quality-drain-v1"
drain=false
if [ -d "$drain_dir" ]; then
  drain=true
  if [ -f "$QDIR/open-slot" ] && [ "${1:-tick}" = --read ]; then
    log "quality repair queue pending; manual reading deferred"
    exit 1
  fi
fi
[ "${1:-}" = "--read" ] && mode=read

if [ "${1:-}" = --window-worker ]; then
  # Only the coordinator may pass its already locked descriptor to a child.
  [ -s "$drain_dir/quality-window.mjs" ] || exit 1
  python3 -c 'import os,sys; sys.exit(not os.path.samestat(os.fstat(9),os.stat(sys.argv[1])))' "$QDIR/run.lock"
else
  exec 9>"$QDIR/run.lock"
fi
if ! flock -n 9; then
  log "quality pass already running — skipping"
  [ "$mode" = read ] && echo "$(date +%s) busy" >"$QDIR/read-last"
  exit 0
fi

# Keep one exclusive descriptor and one refresh interlock across all batches.
# Subshells isolate site settings, PRs, retries, and the local day gate.
quality_fetch() (
  if [ -n "${window_end:-}" ]; then
    exec 8>"$STATE_DIR/quality/fetch.lock"
    flock -w 120 8 || exit 1
  fi
  timeout 5m git -C "$REPO_DIR" fetch -q origin "$BASE_BRANCH" 2>/dev/null
)
run_quality_slot() {
today=$(quality_date +%F)
if [ -n "${workspace_slug:-}" ]; then
  QDIR="$QDIR/workspaces/$workspace_slug"
  mkdir -p "$QDIR"
  quality_due() {
    [ "$(cat "$QDIR/day" 2>/dev/null)" != "$(quality_date +%F)" ] &&
      [ "$((10#$(quality_date +%H)))" -ge "${QUALITY_HOUR:-3}" ]
  }
fi
if [ "${1:-tick}" != "--now" ] && [ "$mode" = pass ]; then
  paused && { log "system paused — quality pass skipped"; exit 0; }
  [ "${QUALITY_ENABLED:-false}" = "true" ] || exit 0
  if [ "$drain" = true ] && [ -s "$QDIR/open-slot" ]; then
    read -r slot resume <"$QDIR/open-slot"
    [[ "$slot" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$resume" =~ ^[0-9]+$ ]] || exit 1
    if ! quality_due; then
      [ "$(date +%s)" -ge "$resume" ] || exit 0
      today="$slot"
    fi
  else
    quality_due || exit 0
  fi
fi

# the pace gate follows the model, as for promote/campaign: a Claude model bills a
# paced account (defer when none is behind its line); gpt-* use their own quota
uses_claude="${QUALITY_USES_CLAUDE:-true}"
case "${QUALITY_MODEL:-}" in gpt-*) uses_claude=false ;; ?*) uses_claude=true ;; esac
if [ "$uses_claude" = "true" ] && ! pick_claude_account; then
  [ "$mode" = read ] && echo "$(date +%s) deferred" >"$QDIR/read-last"
  log "quality pass deferred — the next hourly check retries"
  exit 0
fi

log "quality $mode starting"
touch "$STATE_DIR/quality/active"
# also on a stop or timeout: a stale marker reads as "running" to anything that waits on it
if [ "$rotate" = false ]; then trap 'rm -f "$STATE_DIR/quality/active"' EXIT; fi
trap 'exit 143' TERM INT
start=$(date +%s)
start_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
slot_name="${workspace_slug:+$workspace_slug-}$today"
branch="quality/$slot_name" report="$QDIR/report-$today.md"
# a reading round's branch is only its worktree's: never pushed
[ "$mode" = read ] && { branch="quality/$today-read-$(quality_date +%H%M)"; report="$QDIR/report-${branch#quality/}.md"; }
# Never accept a stale report on a manual retry or two reads in the same minute.
if [ -e "$report" ]; then
  report="${report%.md}-$start-$$.md"
  [ "$mode" != read ] || branch="$branch-$start-$$"
fi
export GH_REPO READY_LABEL BASE_BRANCH="${BASE_BRANCH:-main}" \
  REPO_DIR="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}" QUALITY_FINDINGS="$QDIR/findings.md" \
  QUALITY_LABEL="${QUALITY_LABEL:-quality/needs-you}" QUALITY_BRANCH="$branch" \
  QUALITY_PIPELINE_DOC="${QUALITY_PIPELINE_DOC:-}" QUALITY_REPORT="$report" \
  QUALITY_MODEL="${QUALITY_MODEL:-}" QUALITY_EFFORT="${QUALITY_EFFORT:-}"
# render the prompt here, once: the CMD sends "$QUALITY_PROMPT", and the panel shows
# this exact text as "as sent last run"
# the pass follows the pipeline document as it is on BASE_BRANCH right now
# All preflight failures leave the slot unclaimed. The next timer tick may retry
# without repeating a publish, a decision card, or a branch push.
preflight_failed() {
  log "quality $mode preflight failed: $1"
  if [ "$mode" = read ]; then
    echo "$(date +%s) preflight failed" >"$QDIR/read-last"
  else
    echo "$(date +%s) - 0 preflight failed" >"$QDIR/last"
  fi
  exit 1
}
quality_fetch || preflight_failed fetch
[ -n "${QUALITY_CMD:-}" ] || preflight_failed command
private="${QUALITY_PRIVATE_REVIEW:-false}"
if [ -n "$QUALITY_PIPELINE_DOC" ]; then
  doc=$(git -C "$REPO_DIR" show "origin/$BASE_BRANCH:$QUALITY_PIPELINE_DOC" 2>/dev/null) || preflight_failed document
  [ -n "$doc" ] || preflight_failed document
  if grep -Fxq '<!-- issue-pilot: private-review-v1 -->' <<<"$doc"; then
    private=true
  elif [ -d "$PKG_DIR/quality-bootstrap" ]; then
    # Explicit, site-installed transition bundle. Keep the checkout on the base
    # branch. The first merged private-review document supersedes this bundle.
    export QUALITY_PIPELINE_DOC="$PKG_DIR/quality-bootstrap/QUALITY_PIPELINE_PROMPT.md"
    for f in "$QUALITY_PIPELINE_DOC" "$PKG_DIR"/quality-bootstrap/quality-{inbox,ledger,redaction,jev}.mjs; do
      [ -s "$f" ] || preflight_failed bootstrap
    done
    grep -Fxq '<!-- issue-pilot: private-review-v1 -->' "$QUALITY_PIPELINE_DOC" || preflight_failed bootstrap
    private=true
  fi
fi
# A site may install a versioned repair bundle while its product PR is pending.
# Switch to the merged instructions and protocol as soon as both are present.
if [ "$drain" = true ]; then
  [ "$BASE_BRANCH" = dev ] && [ "$private" = true ] || preflight_failed drain-policy
  if ! grep -Fxq '<!-- issue-pilot: quality-drain-v1 -->' <<<"${doc:-}"; then
    export QUALITY_PIPELINE_DOC="$drain_dir/QUALITY_PIPELINE_PROMPT.md"
    grep -Fxq '<!-- issue-pilot: quality-drain-v1 -->' "$QUALITY_PIPELINE_DOC" || preflight_failed drain-document
    for module in inbox ledger jev redaction; do
      [ -s "$drain_dir/quality-$module.mjs" ] || preflight_failed drain-bundle
    done
  fi
fi
case "$private" in
  true)
    export QUALITY_DECISION_RULE="Use dashboard decision cards only. Never create or change GitHub issues."
    export QUALITY_BACKLOG_RULE="Use the private review ledger from the pipeline document. Never open legacy findings, exports or logs in an agent session."
    export QUALITY_READ_RULE="Record only confirmed, structured verdicts in the private ledger. If screening is unavailable, report BLOCKED and stop. Never classify from IDs alone."
    ;;
  false)
    export QUALITY_DECISION_RULE="Record each unresolved business decision in one GitHub issue labelled $QUALITY_LABEL, never $READY_LABEL. Search open issues first and avoid duplicates."
    export QUALITY_BACKLOG_RULE="Take earlier findings in $QUALITY_FINDINGS first within budget. Remove only handled entries."
    export QUALITY_READ_RULE="Add each real problem to $QUALITY_FINDINGS with source, ID and evidence. Extend existing entries rather than repeating them."
    ;;
  *) preflight_failed policy ;;
esac
template="${QUALITY_PROMPT_FILE:-$PKG_DIR/examples/quality.md}"
if [ "$drain" = true ] && [ "$mode" = pass ]; then
  template="$PKG_DIR/examples/quality-drain.md"
  export QUALITY_DAY="$today" QUALITY_QUEUE="$drain_dir/quality-night.mjs"
  export QUALITY_BATCH_DIR="$QDIR/batches/$today"
  QUALITY_DB=$(cat "$drain_dir/inbox.path") || preflight_failed drain-ledger
  [[ "$QUALITY_DB" =~ ^/[a-zA-Z0-9_./-]+[.]sqlite$ ]] || preflight_failed drain-ledger
  if [ -n "$workspace_slug" ]; then
    # Don't inherit the pack tenant's exports, setup, publish credentials or paths.
    QUALITY_PROMPT_EXTRA=
    QUALITY_DB="${QUALITY_DB%/*}/$workspace_slug.sqlite"
    export QUALITY_WORKSPACE="$workspace_slug" QUALITY_TENANT_ID="$workspace_id"
    export QUALITY_WORKSPACE_TOOLS="$pilot"
    export QUALITY_PIPELINE_DOC="$pilot/WORKSPACE_QUALITY.md"
    if git -C "$REPO_DIR" show "origin/$BASE_BRANCH:packages/ai/promptfoo/WORKSPACE_QUALITY.md" 2>/dev/null | grep -Fx '<!-- issue-pilot: workspace-v1 -->' >/dev/null; then
      export QUALITY_PIPELINE_DOC="packages/ai/promptfoo/WORKSPACE_QUALITY.md"
      export QUALITY_WORKSPACE_TOOLS=promptfoo/scripts
    fi
    [ -s "$pilot/WORKSPACE_QUALITY.md" ] && [ -s "$pilot/quality-workspace.mjs" ] || preflight_failed workspace
    QUALITY_PROMPT_EXTRA="$pilot/site.md"
  fi
  export QUALITY_DB
  [ -s "$QUALITY_QUEUE" ] && [ -s "$PKG_DIR/bin/quality-drain.sh" ] || preflight_failed drain-tools
fi
# A site can pin a private classifier independently of the synthetic grader.
# Keep both lanes on that bundle until their product docs declare compatibility.
screen_dir="$PKG_DIR/quality-screen-v1"
screen_version=quality-screen-v1
screen_modules=(inbox ledger redaction jev draft-review workspace local-sql)
if [ -d "$PKG_DIR/quality-screen-v2" ]; then
  screen_dir="$PKG_DIR/quality-screen-v2"
  screen_version=quality-screen-v2
  screen_modules+=(second second-controls quantities astra-session probe reviews review-gate trial change)
fi
if [ -d "$PKG_DIR/quality-screen-v3" ]; then
  screen_dir="$PKG_DIR/quality-screen-v3"
  screen_version=quality-screen-v3
  screen_modules=(inbox ledger redaction jev draft-review workspace local-sql second second-controls quantities astra-session probe reviews review-gate trial change reproduce)
fi
if [ -d "$PKG_DIR/quality-screen-v4" ]; then
  screen_dir="$PKG_DIR/quality-screen-v4"
  screen_version=quality-screen-v4
  screen_modules=(inbox ledger redaction jev draft-review workspace local-sql second second-controls quantities astra-session probe reviews review-gate trial change reproduce sample)
fi
if [ "$private" = true ] && [ -d "$screen_dir" ]; then
  screen_doc=QUALITY_PIPELINE_PROMPT.md
  if [ -n "$workspace_slug" ]; then screen_doc=WORKSPACE_QUALITY.md; fi
  if ! git -C "$REPO_DIR" show "origin/$BASE_BRANCH:packages/ai/promptfoo/$screen_doc" 2>/dev/null | grep -Fx "<!-- issue-pilot: $screen_version -->" >/dev/null; then
    for module in "${screen_modules[@]}"; do
      [ -s "$screen_dir/quality-$module.mjs" ] || preflight_failed screening-bundle
    done
    for file in "$screen_doc" quality-workspaces.json; do
      [ -s "$screen_dir/$file" ] || preflight_failed screening-bundle
    done
    grep -Fxq "<!-- issue-pilot: $screen_version -->" "$screen_dir/$screen_doc" || preflight_failed screening-document
    export QUALITY_PIPELINE_DOC="$screen_dir/$screen_doc" QUALITY_WORKSPACE_TOOLS="$screen_dir"
  fi
fi
QUALITY_PROMPT=$(envsubst <"$template") || preflight_failed template
[ -n "$QUALITY_PROMPT" ] || preflight_failed template
base_prompt="$QUALITY_PROMPT"
if [ -n "${QUALITY_PROMPT_EXTRA:-}" ]; then
  [ -s "$QUALITY_PROMPT_EXTRA" ] || preflight_failed site
  extra=$(cat "$QUALITY_PROMPT_EXTRA") || preflight_failed site
  if [ "$private" = true ]; then
    # Migrate the old site instruction in memory only. Reject any unfamiliar
    # classifier recipe instead of rendering secrets or an ambiguous policy.
    extra=$(awk '/^- Step 1 cheap filter [(]Jev[)]:/ {skip=1; next}
      skip && /^- Step 6 / {skip=0}
      !skip {sub(/and quoted customer messages exactly as they are[.]/, "and omit customer text."); print}
      END {if (skip) exit 1}' <<<"$extra") || preflight_failed site
  fi
  if [ "$drain" = true ]; then
    # The former cleanup instruction would erase work after an interrupted batch.
    extra=$(awk '/First clear what an earlier pass/ {skip=1; next}
      skip && /^- / {skip=0}
      !skip {print}
      END {if (skip) exit 1}' <<<"$extra") || preflight_failed cleanup
    if grep -Eq 'worktree (remove|prune)' <<<"$extra"; then preflight_failed cleanup; fi
  fi
  if [ -n "$workspace_slug" ]; then extra=$(envsubst '$QUALITY_WORKSPACE $QUALITY_TENANT_ID $QUALITY_WORKSPACE_TOOLS' <<<"$extra"); fi
  QUALITY_PROMPT+=$'\n\n'"$extra"
fi
if [ "$mode" = read ]; then
  reading=$(envsubst <"${QUALITY_READ_PROMPT_FILE:-$PKG_DIR/examples/quality-read.md}") || preflight_failed reader
  [ -n "$reading" ] || preflight_failed reader
  if [ "$private" = true ] && [[ "$reading" != *"$QUALITY_READ_RULE"* ]]; then preflight_failed reader; fi
  QUALITY_PROMPT+=$'\n\n'"$reading"
fi
if [ "$private" = true ]; then
  [[ "$QUALITY_PROMPT" == *"$QUALITY_DECISION_RULE"* && "$QUALITY_PROMPT" == *"$QUALITY_BACKLOG_RULE"* ]] || preflight_failed policy
  if grep -Eiq 'jev|findings[.]md' <<<"$QUALITY_PROMPT"; then preflight_failed legacy; fi
  QUALITY_PROMPT+=$'\n\n''Private review. Only structured, non-identifying evidence may enter this session, reports or cards. Never retrieve or transmit private text. Only private inbox screen and screen-replies may send masked fields to Jev through OpenRouter. Reserve Astra for synthetic evaluations. Never use a fallback, dump a request or expose credentials.'
  if [ "$screen_version" != quality-screen-v1 ] && [ "$mode" = pass ]; then
    QUALITY_PROMPT+=$'\n'"Run inbox screen through screened=0 before reporting completion. This includes second review. Count both stages once. Unresolved cases stay open. Synthetic controls never prove a historical fix."
  fi
  if [ "$screen_version" = quality-screen-v3 ] && [ "$mode" = pass ]; then
    QUALITY_PROMPT+=$'\n'"Complete reproduction planning on every daily snapshot. For each triage.reproduce group, run a targeted synthetic scenario three times, verify recurring failures before recording a real cause, then fix and verify the same scenario three times with fresh evidence. A synthetic pass alone cannot dismiss a draft. Retain inconclusive cases and report counts separately."
  fi
  if [ "$screen_version" = quality-screen-v4 ] && [ "$mode" = pass ]; then
    export QUALITY_SAMPLE_CHECK="$screen_dir/quality-sample.mjs" QUALITY_SAMPLE_RUN="$PKG_DIR/bin/quality-sample.sh"
    [ -s "$QUALITY_SAMPLE_CHECK" ] && [ -x "$QUALITY_SAMPLE_RUN" ] || preflight_failed sampler
    if [ -n "${window_end:-}" ]; then export QUALITY_SAMPLE_END=$((window_end-300)); fi
    QUALITY_PROMPT+=$'\n'"Complete reproduction planning. For each triage.reproduce group use the sample runner with a blind negative control. Start with three trials and automatically extend mixed results by two. Keep any isolated failure or missing evidence open. Never select only passing runs. Require three fresh passes after repair."
  fi
  if [ "${QUALITY_WORKSPACE_TOOLS:-}" = "$screen_dir" ]; then
    QUALITY_PROMPT+=$'\n'"Use only the pinned inbox in $screen_dir. Never use the checkout classifier."
  fi
fi
if [ "$drain" = true ] && [ "$mode" = pass ]; then
  # Render anew per batch so report paths and the worker protocol cannot be stale.
  . "$PKG_DIR/bin/quality-drain.sh"
  exit 0
fi
export QUALITY_PROMPT
mkdir -p "$STATE_DIR/prompts"
sent="$STATE_DIR/prompts/quality.sent.md"; [ "$mode" = read ] && sent="$STATE_DIR/prompts/quality-read.sent.md"
{ printf '<!-- sent %s · %s · %s -->\n' "$start_iso" "${QUALITY_MODEL:-model from QUALITY_CMD}" \
    "${QUALITY_PROMPT_FILE:-examples/quality.md}${QUALITY_PROMPT_EXTRA:+ + $QUALITY_PROMPT_EXTRA}"
  printf '%s\n' "$QUALITY_PROMPT"; } >"$sent"
outcome=finished
# Once execution starts the side effects may be ambiguous. Keep the claim even
# on timeout. A person can reconcile the branch and retry explicitly with --now.
if [ "$mode" = pass ]; then
  echo "$today" >"$QDIR/day.tmp" && mv "$QDIR/day.tmp" "$QDIR/day" || exit 1
fi
if [ "$private" = true ]; then
  bash -c "$QUALITY_CMD" >/dev/null 2>&1 || outcome="agent exited non-zero"
  printf '%s %s %s\n' "$start_iso" "$branch" "$outcome" >>"$QDIR/quality.log"
else
  bash -c "$QUALITY_CMD" >>"$QDIR/quality.log" 2>&1 || outcome="agent exited non-zero"
fi
bash "$PKG_DIR/bin/cost-log.sh" quality "${branch#quality/}" "$start" "$QUALITY_CMD" "${QUALITY_MODEL:-}" || true

if [ "$mode" = read ]; then
  if [ ! -s "$report" ]; then outcome="$outcome, no report"
  elif grep -qx 'BLOCKED' "$report"; then outcome="blocked"
  elif [ "$outcome" = finished ] && [ "$(grep -v '^[[:space:]]*$' "$report" | tail -1)" = "NOTHING LEFT" ]; then
    outcome="finished, nothing left"
  fi
  echo "$(date +%s) $outcome" >"$QDIR/read-last"
  log "quality read $outcome after $(( ($(date +%s) - start) / 60 ))m — $(basename "$report")"
  exit 0
fi

# only verified state counts: the PR this pass opened, and the issues it filed
pr=$(gh pr list -R "$GH_REPO" --state all --head "quality/$today" --json url,createdAt \
  --jq "[.[] | select(.createdAt >= \"$start_iso\")][0].url // \"\"" 2>/dev/null || true)
# a person reviews and merges the PR and decides the issues: assign them here, not in
# the prompt
if [ -n "$pr" ] && [ -n "${QUALITY_ASSIGNEE:-}" ]; then
  gh pr edit "$pr" -R "$GH_REPO" --add-assignee "$QUALITY_ASSIGNEE" --add-reviewer "$QUALITY_ASSIGNEE" >/dev/null 2>&1 \
    || log "quality: could not assign $pr to $QUALITY_ASSIGNEE"
fi
filed=0
if [ "$private" = false ]; then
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
fi
if [ -s "$report" ] && grep -qx 'BLOCKED' "$report"; then outcome="blocked"; fi
[ -s "$report" ] || outcome="$outcome, no report"
echo "$(date +%s) ${pr:--} ${filed:-0} $outcome" >"$QDIR/last"
log "quality pass $outcome after $(( ($(date +%s) - start) / 60 ))m — PR: ${pr:-none}, needs-you issues: ${filed:-0}"
[ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: quality pass $outcome — PR: ${pr:-none}, needs you: ${filed:-0}" bash -c "$NOTIFY_CMD" || true; }
# read what the pass's budget left over, so the next pass starts from the findings
if [ "$outcome" = finished ] && [ "${QUALITY_CATCHUP_AFTER_PASS:-false}" = "true" ]; then
  rm -f "$QDIR/active"
  trap - EXIT
  exec 9>&-   # release the lock: each reading round takes it
  bash "$PKG_DIR/bin/quality.sh" --catch-up
fi
exit 0
}

workspace_slug=
rotate=false
pilot="$PKG_DIR/quality-workspaces-v1"
if [ -s "$drain_dir/quality-window.mjs" ]; then
  [ -d "$pilot" ] || exit 1
  case "${1:-tick}" in
    --window-worker) window_target="${2:?}"; set -- tick ;;
    --now) set -- tick ;;
  esac
fi
if [ "$drain" != true ] || [ "${1:-tick}" != tick ] || [ ! -d "$pilot" ]; then
  run_quality_slot "$@"
  exit $?
fi
. "$PKG_DIR/bin/quality-workspaces.sh"
