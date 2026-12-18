#!/usr/bin/env bash
# Collects subscription usage + active work into web/status.json for the status page.
# Linux-only (GNU date, /proc). Run from issue-pilot-status.timer every few minutes.
. "$(dirname "$0")/lib.sh"

# engine of a command: named engine when the command is pinned to ONE CLI, empty
# when it dispatches by model prefix (mentions several engines)
sniff_engine() {
  local c="$1" n=0 e="" k
  for k in grok codex claude; do case "$c" in *"$k"*) n=$((n+1)); e=$k ;; esac; done
  [ "$n" -eq 1 ] && echo "$e" || true
}
cd "$ISSUE_PILOT_HOME"
mkdir -p web
now=$(date +%s)

join_json() { if [ $# -eq 0 ]; then echo '[]'; else printf '%s\n' "$@" | jq -s '.'; fi; }

acc_rows=()
declare -A DIR2NAME=()
CODEX_NAME="Codex"

IFS=';' read -ra ACCTS <<<"${STATUS_ACCOUNTS:-}"
for a in "${ACCTS[@]}"; do
  IFS='|' read -r name kind path <<<"$a"
  used="" resets=0 stale=0 h5="" relogin_by=0 logged_out=false credit=null token_until=0 c_note=""
  if [ "$kind" = "grok" ]; then
    # Grok has no public usage API; usage-grok.sh reads `grok usage` (weekly limit % + reset)
    # a credentials file can outlive its login (xAI revoked it on 2026-11-30 and the
    # card still said "connected"): ask the CLI, which knows
    gbin="${GROK_BIN:-$HOME/.grok/bin/grok}"
    auth=false; (cd /tmp && timeout 30 "$gbin" whoami </dev/null 2>/dev/null) | grep -q "Logged in" && auth=true
    g_used=""; g_resets=0; g_note=""
    if $auth && read -r g_pct g_secs < <(GROK_BIN="$gbin" bash "$PKG_DIR/bin/usage-grok.sh" 2>/dev/null); then
      if [ "$g_pct" = team ]; then g_note="usage limits are managed by your team"
      elif [ -n "${g_secs:-}" ]; then g_used=$g_pct; g_resets=$(( now + g_secs )); fi
    fi
    acc_rows+=("$(jq -n --arg name "$name" --argjson auth "$auth" --arg used "$g_used" --argjson resets "$g_resets" --arg note "$g_note" \
      '{name:$name, kind:"grok",
        used_pct:(if $used=="" then null else ($used|tonumber) end),
        resets_at:(if $resets==0 then null else $resets end),
        five_hour_pct:null, stale_secs:0,
        no_usage_api:(if $used=="" then true else false end), connected:$auth,
        logged_out:($auth|not), usage_note:(if $note=="" then null else $note end)}')")
    continue
  fi
  if [ "$kind" = "claude" ]; then
    DIR2NAME[$(dirname "$path")]=$name
    # OAuth refresh tokens have a hard ~30-day life; surface the deadline and a
    # logged-out state so a dead account is a visible warning, not "no data"
    relogin_by=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' "$path" 2>/dev/null || echo 0)
    relogin_by=$(( ${relogin_by:-0} / 1000 ))
    login_dead=false; [ -z "$(jq -r '.claudeAiOauth.accessToken // empty' "$path" 2>/dev/null)" ] && login_dead=true
    # a long-lived token (DIR/oauth-token, 1 year from when it was saved) keeps the work
    # going when the login dies; the login is then only needed for the usage numbers
    token_until=0; tf="$(dirname "$path")/oauth-token"
    [ -s "$tf" ] && token_until=$(( $(stat -c %Y "$tf") + 365 * 86400 ))
    logged_out=$login_dead; [ "$token_until" -gt 0 ] && logged_out=false
    c_note=""; $login_dead && [ "$token_until" -gt 0 ] && c_note="usage needs a re-login — work continues on the long-lived token"
    # usage-claude.sh self-heals stale tokens (idle accounts stop refreshing them),
    # so the card never shows "no data" for a merely-idle account
    if read -r u_pct u_secs u_h5 _ < <(CLAUDE_CREDENTIALS="$path" bash "$PKG_DIR/bin/usage-claude.sh" 2>/dev/null) && [ -n "${u_secs:-}" ]; then
      used=$u_pct
      resets=$(( $(date +%s) + u_secs ))
      h5=${u_h5:-}
    fi
    cf="$STATE_DIR/credit-$(basename "$(dirname "$path")" | sed 's/^\.//').json"
    [ -s "$cf" ] && credit=$(jq -c . "$cf" 2>/dev/null || echo null)
  else
    CODEX_NAME=$name # fallback attribution for codex procs without LANE_NAME
    # newest codex session file WITH a rate_limits snapshot — a busy lane creates
    # fresh session files faster than snapshots land in them, so the newest file
    # is often still empty; an unguarded grep here once killed status.sh for an
    # hour under set -e. || true everywhere: SIGPIPE + no-match are both benign.
    snap=""
    for f in $(ls -t "$path"/*/*/*/*.jsonl 2>/dev/null | head -20 || true); do
      snap=$(grep -o '"rate_limits":{[^}]*}[^}]*}[^}]*}' "$f" 2>/dev/null | tail -1 || true)
      [ -n "$snap" ] && break
    done
    if [ -n "$snap" ]; then
      # the weekly window is the one the pace math needs: prefer the block whose
      # window_minutes is 10080 (secondary in current codex builds); fall back to
      # the first percent for older snapshot shapes
      wk=$(grep -o '"[a-z]*":{"used_percent":[0-9.]*,"window_minutes":10080,"resets_at":[0-9]*}' <<<"$snap" | head -1 || true)
      used=$(grep -o '"used_percent":[0-9.]*' <<<"${wk:-$snap}" | head -1 | cut -d: -f2 || true)
      resets=$(grep -o '"resets_at":[0-9]*' <<<"${wk:-$snap}" | head -1 | grep -o "[0-9]*$" || true)
      h5b=$(grep -o '"[a-z]*":{"used_percent":[0-9.]*,"window_minutes":300,"resets_at":[0-9]*}' <<<"$snap" | head -1 || true)
      h5=$(grep -o '"used_percent":[0-9.]*' <<<"${h5b:-}" | head -1 | cut -d: -f2 || true)
      # an exhausted account writes a different shape: primary:null, no percent.
      # That IS data — it means 100% used (reset time not machine-readable there).
      [ -z "$used" ] && case "$snap" in *'"primary":null'*) used=100 ;; esac
      stale=$((now - $(stat -c %Y "$f")))
    fi
  fi
  acc_rows+=("$(jq -n --arg name "$name" --arg kind "$kind" --arg used "${used:-}" \
    --argjson resets "${resets:-0}" --argjson stale "${stale:-0}" --arg h5 "${h5:-}" \
    --argjson relogin "${relogin_by:-0}" --argjson logged_out "${logged_out:-false}" --argjson credit "${credit:-null}" \
    --argjson token_until "${token_until:-0}" --arg c_note "${c_note:-}" \
    '{name:$name, kind:$kind, relogin_by:(if $relogin==0 then null else $relogin end), logged_out:$logged_out,
      token_until:(if $token_until==0 then null else $token_until end), usage_note:(if $c_note=="" then null else $c_note end),
      used_pct:(if $used=="" then null else ($used|tonumber) end),
      resets_at:(if $resets==0 then null else $resets end),
      five_hour_pct:(if $h5=="" then null else ($h5|tonumber) end),
      stale_secs:$stale, credit:$credit}')")
done

proc_rows=()
declare -A LIVE=()
while read -r pid etimes rest; do
  [ -n "$pid" ] || continue
  acct="" env_lane=""
  env_lane=$(tr '\0' '\n' </proc/"$pid"/environ 2>/dev/null | sed -n 's/^LANE_NAME=//p')
  case "$rest" in
    *"codex exec"*) acct=${env_lane:-$CODEX_NAME} ;;
    *"grok -p"*)    acct=${env_lane:-Grok} ;;
    *"claude -p"*)
      cfg=$(tr '\0' '\n' </proc/"$pid"/environ 2>/dev/null | sed -n 's/^CLAUDE_CONFIG_DIR=//p')
      acct=${env_lane:-${DIR2NAME[${cfg:-$HOME/.claude}]:-Claude}} ;;
  esac
  [ -n "$acct" ] || continue
  # role from the session's own prompt text — an orchestration session billed to an
  # account is NOT that account's lane worker
  role="agent"
  case "$rest" in
    *"batch orchestrator"*) role="lane batch" ;;
    *"issue scanner"*)      role="scanner" ;;
    *"campaign analyst"*)   role="campaign" ;;
    *"release engineer"*)   role="promotion" ;;
    *"quality engineer"*)   role="quality" ;;
  esac
  [ "$role" = "lane batch" ] && LIVE[$acct]=$(( ${LIVE[$acct]:-0} + 1 ))
  proc_rows+=("$(jq -n --arg a "$acct" --arg role "$role" --argjson pid "$pid" --argjson up "$etimes" \
    '{account:$a, role:$role, pid:$pid, uptime_secs:$up}')")
done < <(ps -u "$(id -un)" -o pid=,etimes=,args= | grep -E 'claude -p|codex exec|grok -p' | grep -v -e 'bash -c' -e grep)

# grok runs its subagents in-process: ps shows ONE grok per batch while three
# subagents work, so the lane read "idle · 0 of 6 workers live" all afternoon.
# The batch's session records each subagent in subagents/<id>/meta.json with a
# live "status": "running" (their own sessions are filed under the subagent's
# cwd, not ours, so they cannot be found by directory). Count those, for batch
# sessions touched in the last 3h, onto the grok lane's row.
grok_sess="${GROK_HOME:-$HOME/.grok}/sessions/$(printf '%s' "$ISSUE_PILOT_HOME" | sed 's|/|%2F|g')"
if [ -d "$grok_sess" ]; then
  # grep -l exits 1 when nothing is running; under pipefail that killed the whole
  # status run (panel frozen 13h, "refill silent" banner on a healthy chain)
  running=$({ find "$grok_sess" -mindepth 4 -maxdepth 4 -path '*/subagents/*' -name meta.json -mmin -180 \
    -exec grep -l '"status": *"running"' {} + 2>/dev/null || true; } | wc -l | tr -d ' ')
  for id in ${LANES:-}; do
    case "$(lane_get "$id" MODEL)" in grok-*) ;; *) continue ;; esac
    glabel=$(lane_get "$id" LABEL "$id")
    [ "${running:-0}" -gt 0 ] && LIVE[$glabel]=$(( ${LIVE[$glabel]:-0} + running ))
    break
  done
fi

dispatch=$(systemctl is-active issue-pilot-dispatch.service 2>/dev/null || true)
claimed=$(gh issue list -R "$GH_REPO" --state open --label "$CLAIM_LABEL" --json number,title,url 2>/dev/null || echo '[]')
all_prs=$(gh pr list -R "$GH_REPO" --author "@me" --state all --limit 100 --json number,title,url,createdAt,headRefName 2>/dev/null || echo '[]')

# queue + refill
ready_count=$(ready_issues | wc -l | tr -d ' ')
open_total=$(gh api "search/issues?q=repo:$GH_REPO+is:issue+is:open&per_page=1" --jq '.total_count' 2>/dev/null || echo 0)
# parked by workers/janitor: a human decision is needed before they can re-queue
blocked_total=$(gh api -X GET search/issues -f q="repo:$GH_REPO is:issue is:open label:\"${BLOCKED_LABEL:-status/blocked}\"" -f per_page=1 --jq '.total_count' 2>/dev/null || echo 0)
next_refill=0
nr=$(systemctl show issue-pilot-refill.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)
[ -n "$nr" ] && [ "$nr" != "n/a" ] && next_refill=$(date -d "$nr" +%s 2>/dev/null || echo 0)
read -r rl_ts rl_action rl_detail 2>/dev/null <"$STATE_DIR/refill-last" || { rl_ts=0; rl_action=""; rl_detail=""; }
# the flag is set/cleared by pr-doctor once an hour, so it outlives the fix by up
# to an hour (a lane closed the suspect issue 4 min after the flag was set, and
# the panel said RED and pace throttled for the rest of the hour). Clear it here
# the moment no suspect issue is open — same query pr-doctor uses.
if [ -f "$STATE_DIR/base-red" ]; then
  open_suspects=$(gh issue list -R "$GH_REPO" --state open --limit 100 --json title \
    --jq '[.[] | select(.title | startswith("[CI] Base breakage suspected"))] | length' 2>/dev/null || echo 1)
  [ "${open_suspects:-1}" -eq 0 ] && rm -f "$STATE_DIR/base-red"
fi
b_red=false; [ -f "$STATE_DIR/base-red" ] && b_red=true
d_low="$(head -c 200 "$STATE_DIR/disk-low" 2>/dev/null || true)"
# the "needs you" pane lists a few parked issues by title (count comes from blocked_total)
blocked_list=$(gh api -X GET search/issues -f q="repo:$GH_REPO is:issue is:open label:\"${BLOCKED_LABEL:-status/blocked}\"" \
  -f per_page=6 --jq '[.items[] | {number, title}]' 2>/dev/null || echo '[]')
refill=$(jq -n --argjson ready "$ready_count" --argjson threshold "${REFILL_THRESHOLD:-0}" \
  --argjson open "$open_total" --argjson blocked "$blocked_total" --argjson blocked_list "$blocked_list" \
  --argjson base_red "$b_red" --arg disklow "$d_low" --argjson batch "${BATCH_SIZE:-25}" --argjson next "$next_refill" \
  --arg model "${SCANNER_MODEL:-}" --arg effort "${SCANNER_EFFORT:-}" \
  --arg fb "$([ -n "${SCANNER_FALLBACK_CMD:-}" ] && echo "${SCANNER_FALLBACK_MODEL:-}${SCANNER_FALLBACK_EFFORT:+/${SCANNER_FALLBACK_EFFORT}}")" \
  --arg fb2 "${SCANNER_FALLBACK2_MODEL:-}${SCANNER_FALLBACK2_MODEL:+${SCANNER_FALLBACK2_EFFORT:+/${SCANNER_FALLBACK2_EFFORT}}}" \
  --arg fb2dims "${SCANNER_FALLBACK2_DIMS:-}" --argjson fbon "$([ "${SCANNER_FALLBACK_ENABLED:-true}" = false ] && echo false || echo true)" \
  --arg fbeng "$(sniff_engine "${SCANNER_FALLBACK_CMD:-}")" \
  --argjson last_ts "${rl_ts:-0}" --arg last_action "${rl_action:-}" --arg last_detail "${rl_detail:-}" \
  '{ready:$ready, threshold:$threshold, open_issues:$open, blocked_issues:$blocked, blocked_list:$blocked_list,
    base_red:$base_red, disk_low:(if $disklow=="" then null else $disklow end), batch_size:$batch, next_run:(if $next==0 then null else $next end),
    scanner_model:(if $model=="" then null else $model end), scanner_effort:(if $effort=="" then null else $effort end),
    scanner_fallback:(if $fb=="" then null else $fb end), fallback_enabled:$fbon,
    scanner_fallback2:(if $fb2=="" then null else $fb2 end), fallback2_dims:(if $fb2dims=="" then null else $fb2dims end),
    fallback_engine:(if $fbeng=="" then null else $fbeng end),
    last:(if $last_ts==0 then null else {ts:$last_ts, action:$last_action, detail:$last_detail} end)}')

# merged-PR throughput (server-local calendar days; mergedAt is UTC — close enough for a scoreboard)
merged=$(gh pr list -R "$GH_REPO" --author "@me" --state merged --limit 500 --json mergedAt 2>/dev/null || echo '[]')
throughput=$(jq -n --argjson m "$merged" --arg today "$(date +%F)" --arg yday "$(date -d yesterday +%F)" \
  '{merged_today:([$m[] | select(.mergedAt|startswith($today))] | length),
    merged_yesterday:([$m[] | select(.mergedAt|startswith($yday))] | length)}')

# per-lane batch progress: PRs are attributed by their pilot-<lane>/ branch prefix
lane_rows=()
# show lanes in the pace allocator's priority order (most pace headroom first),
# appending any lane the allocator hasn't scored yet
lane_order=""
for id in $(cat "$STATE_DIR/alloc-order" 2>/dev/null) ${LANES:-}; do
  case " ${LANES:-} " in *" $id "*) case " $lane_order " in *" $id "*) ;; *) lane_order="$lane_order $id" ;; esac ;; esac
done
for id in $lane_order; do
  conc=$(cat "$STATE_DIR/lane-$id.concurrency" 2>/dev/null || echo 0)
  started=$(cat "$STATE_DIR/lane-$id.batch-started" 2>/dev/null || echo 0)
  l_label=$(lane_get "$id" LABEL "$id")
  l_reason=$(head -c 200 "$STATE_DIR/lane-$id.disabled-reason" 2>/dev/null || true)
  l_engine=$(sniff_engine "$(lane_get "$id" CMD)")
  lane_rows+=("$(jq -n --arg id "$id" --arg label "$l_label" --arg dreason "$l_reason" --arg engine "$l_engine" \
    --arg mode "$(lane_get "$id" MODE off)" --argjson conc "$conc" \
    --argjson disabled "$(lane_disabled "$id" && echo true || echo false)" \
    --argjson live "${LIVE[$l_label]:-0}" \
    --arg model "$(lane_get "$id" MODEL)" --arg effort "$(lane_get "$id" EFFORT)" \
    --argjson started "$started" --argjson target "${BATCH_SIZE:-0}" \
    --argjson prs "$all_prs" '
    {id:$id, label:$label, disabled_reason:(if $dreason=="" then null else $dreason end), engine:(if $engine=="" then null else $engine end), mode:$mode, concurrency:$conc, disabled:$disabled, workers_live:$live, model:$model, effort:$effort,
     batch_started:(if $started==0 then null else $started end),
     batch_target:$target,
     batch_done:([$prs[] | select((.headRefName|startswith("pilot-"+$id+"/"))
                                  and (.createdAt|fromdateiso8601) >= $started)] | length),
     total_done:([$prs[] | select(.headRefName|startswith("pilot-"+$id+"/"))] | length)}')")
done

# promotion state (live commit count; last-run details written by promote.sh)
pw_count=$(gh api "repos/$GH_REPO/compare/${STAGING_BRANCH:-staging}...${BASE_BRANCH:-main}" --jq .total_commits 2>/dev/null || echo 0)
read -r pl_ts pl_outcome 2>/dev/null <"$STATE_DIR/promotion-last" || { pl_ts=0; pl_outcome=""; }
p_active=false; p_since=0; [ -f "$STATE_DIR/promotion-active" ] && { p_active=true; p_since=$(stat -c %Y "$STATE_DIR/promotion-active"); }
# model/effort: the PROMOTE_MODEL/PROMOTE_EFFORT conf vars, else parsed out of PROMOTE_CMD
p_eng=$(sniff_engine "${PROMOTE_CMD:-}")
p_model="${PROMOTE_MODEL:-$(grep -o -E '(-m|--model) [A-Za-z0-9._/-]+' <<<"${PROMOTE_CMD:-}" | head -1 | cut -d' ' -f2 || true)}"
p_effort="${PROMOTE_EFFORT:-$(grep -o -E '(--reasoning-effort|--effort) [a-z]+' <<<"${PROMOTE_CMD:-}" | head -1 | cut -d' ' -f2 || true)}"
promotion=$(jq -n --arg enabled "${PROMOTE_ENABLED:-false}" --argjson waiting "${pw_count:-0}" \
  --arg pmodel "${p_model:-}" --arg peffort "${p_effort:-}" --arg peng "${p_eng:-}" \
  --argjson threshold "${PROMOTE_AFTER_COMMITS:-100}" --argjson active "$p_active" --argjson since "${p_since:-0}" \
  --argjson last_ts "${pl_ts:-0}" --arg last_outcome "${pl_outcome:-}" \
  '{enabled:($enabled=="true"), waiting:$waiting, threshold:$threshold, active:$active, since:(if $since==0 then null else $since end),
    model:(if $pmodel=="" then null else $pmodel end), effort:(if $peffort=="" then null else $peffort end),
    engine:(if $peng=="" then null else $peng end),
    last:(if $last_ts==0 then null else {ts:$last_ts, outcome:$last_outcome} end)}')

# release announcements (announce.sh): last post, pending retry, latest preview text
read -r al_ts al_outcome al_n 2>/dev/null <"$STATE_DIR/announce-last" || { al_ts=0; al_outcome=""; al_n=0; }
a_pending=false; [ -f "$STATE_DIR/announce-pending" ] && a_pending=true
a_prev=""; a_prev_ts=0
if [ -f "$STATE_DIR/announce-preview.txt" ]; then
  a_prev=$(head -c 3000 "$STATE_DIR/announce-preview.txt"); a_prev_ts=$(stat -c %Y "$STATE_DIR/announce-preview.txt")
fi
a_sched="${ANNOUNCE_SCHEDULE:-release}"; a_next=0
[ "$a_sched" = weekly ] && a_next=$(announce_next 2>/dev/null || echo 0)
announce=$(jq -n --arg enabled "${ANNOUNCE_ENABLED:-false}" --argjson pending "$a_pending" \
  --arg sched "$a_sched" --argjson wday "${ANNOUNCE_WEEKDAY:-1}" --argjson hour "${ANNOUNCE_HOUR:-9}" \
  --arg tz "${ANNOUNCE_TZ:-}" --argjson next "${a_next:-0}" \
  --argjson last_ts "${al_ts:-0}" --arg last_outcome "${al_outcome:-}" --argjson last_n "${al_n:-0}" \
  --argjson prev_ts "$a_prev_ts" --arg prev "$a_prev" \
  '{enabled:($enabled=="true"), pending:$pending,
    schedule:$sched, weekday:$wday, hour:$hour, tz:(if $tz=="" then null else $tz end), next_ts:(if $next==0 then null else $next end),
    last:(if $last_ts==0 then null else {ts:$last_ts, outcome:$last_outcome, commits:$last_n} end),
    preview:(if $prev_ts==0 then null else {ts:$prev_ts, text:$prev} end)}')

# scanners: union of rotation entries, working-dir overrides, the SCANNED REPO's own
# scanners/ directory, and the built-in library; enabled = in rotation
scan_rows=()
rot=" ${SCANNER_ROTATION:-} "
peek_next=$(cat "$STATE_DIR/next-scanner" 2>/dev/null || true)
rdir="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}"
ref="origin/${BASE_BRANCH:-main}"
repo_dims=""
if [ -d "$rdir/.git" ]; then
  git -C "$rdir" fetch -q origin "${BASE_BRANCH:-main}" 2>/dev/null || true
  repo_dims=$(git -C "$rdir" ls-tree --name-only "$ref" scanners/ 2>/dev/null \
    | sed -n 's|^scanners/\(.*\)\.md$|\1|p' | grep -vE '^(CONTEXT|README)$' || true)
fi
all_dims=$( { for d in ${SCANNER_ROTATION:-}; do echo "$d"; done
              printf '%s\n' "$repo_dims"
              for base in "$ISSUE_PILOT_HOME/scanners" "$PKG_DIR/scanners"; do
                [ -d "$base" ] && for f in "$base"/*.md; do
                  [ -e "$f" ] || continue
                  n=$(basename "$f" .md)
                  if [ "$n" != "CONTEXT" ] && [ "$n" != "README" ]; then echo "$n"; fi
                done
              done; } | sed '/^$/d' | sort -u )
for d in $all_dims; do
  enabled=false; case "$rot" in *" $d "*) enabled=true ;; esac
  desc=""; src=""
  if [ -f "$ISSUE_PILOT_HOME/scanners/$d.md" ]; then
    desc=$(head -1 "$ISSUE_PILOT_HOME/scanners/$d.md")
    # when working dir == package dir (git-clone install), tracked files are the
    # shipped library, not user overrides
    if [ "$ISSUE_PILOT_HOME" = "$PKG_DIR" ] && git -C "$PKG_DIR" ls-files --error-unmatch "scanners/$d.md" >/dev/null 2>&1; then
      src="built-in"
    else
      src="custom"
    fi
  elif grep -qx "$d" <<<"$repo_dims"; then
    desc=$(git -C "$rdir" show "$ref:scanners/$d.md" 2>/dev/null | head -1)
    src="repo"
  elif [ -f "$PKG_DIR/scanners/$d.md" ]; then
    desc=$(head -1 "$PKG_DIR/scanners/$d.md")
    src="built-in"
  fi
  desc=$(sed 's/^DIMENSION: *[^—-]*[—-] *//; s/^# *//' <<<"$desc")
  dim_key=$(tr '-' '_' <<<"$d")
  mv_var="SCANNER_MODEL_$dim_key"; ev_var="SCANNER_EFFORT_$dim_key"
  d_model="${!mv_var:-${SCANNER_MODEL_DEFAULT:-${SCANNER_MODEL:-}}}"
  d_effort="${!ev_var:-${SCANNER_EFFORT_DEFAULT:-${SCANNER_EFFORT:-}}}"
  d_last=$(awk -v d="$d" '$1 == d { print $2 }' "$STATE_DIR/scanner-runs" 2>/dev/null || true)
  d_filed=$(awk -v d="$d" '$1 == d && NF >= 3 { print $3 }' "$STATE_DIR/scanner-runs" 2>/dev/null || true)
  d_focus=$(awk -v d="$d" '$1 == d && NF >= 4 { out=""; for (i=4; i<=NF; i++) out = out (i>4?" ":"") $i; print out }' "$STATE_DIR/scanner-runs" 2>/dev/null || true)
  iv_var="SCANNER_INTERVAL_$dim_key"; d_interval="${!iv_var:-}"
  av_var="SCANNER_ACCOUNT_$dim_key"; d_account="${!av_var:-}"
  scan_rows+=("$(jq -n --arg name "$d" --argjson enabled "$enabled" --arg desc "$desc" --arg src "$src" \
    --arg model "$d_model" --arg effort "$d_effort" --argjson last "${d_last:-0}" \
    --arg filed "${d_filed:-}" --arg interval "$d_interval" --arg focus "${d_focus:-}" --arg account "$d_account" \
    --argjson next "$([ "$d" = "$peek_next" ] && echo true || echo false)" \
    '{name:$name, enabled:$enabled, desc:$desc, source:(if $src=="" then "rotation-only" else $src end),
      model:(if $model=="" then null else $model end), effort:(if $effort=="" then null else $effort end),
      last_run:(if $last==0 then null else $last end),
      last_filed:(if $filed=="" then null else ($filed | tonumber) end),
      interval:(if $interval=="" then null else $interval end), account:(if $account=="" then null else $account end),
      last_focus:(if $focus=="" then null else $focus end), queued_next:$next}')")
done

# campaign state
CDIR="$STATE_DIR/campaign"
c_goal=$(cat "$CDIR/goal.md" 2>/dev/null || true)
c_status=$(cat "$CDIR/status" 2>/dev/null || true)
c_assess=$(cat "$CDIR/last-assessment.md" 2>/dev/null || true)
c_open=0; c_closed=0
if [ -n "$c_goal" ]; then
  c_open=$(gh issue list -R "$GH_REPO" --state open --label "${CAMPAIGN_LABEL:-campaign}" --json number --jq length 2>/dev/null || echo 0)
  # done counts only THIS campaign's issues: filed after its start timestamp
  c_started=$(cat "$CDIR/started" 2>/dev/null || echo 0)
  if [ "${c_started:-0}" -gt 0 ]; then
    c_since=$(date -u -d "@$c_started" +%Y-%m-%dT%H:%M:%SZ)
    c_closed=$(gh issue list -R "$GH_REPO" --state closed --limit 200 \
      --search "label:${CAMPAIGN_LABEL:-campaign} created:>=$c_since" \
      --json number --jq length 2>/dev/null || echo 0)
  else
    c_closed=$(gh issue list -R "$GH_REPO" --state closed --label "${CAMPAIGN_LABEL:-campaign}" --limit 200 --json number --jq length 2>/dev/null || echo 0)
  fi
fi
c_eng=$(sniff_engine "${CAMPAIGN_CMD:-}")
c_model="${CAMPAIGN_MODEL:-$(grep -o -E '(-m|--model) [A-Za-z0-9._/-]+' <<<"${CAMPAIGN_CMD:-}" | head -1 | cut -d' ' -f2 || true)}"
c_effort="${CAMPAIGN_EFFORT:-$(grep -o -E '(--reasoning-effort|--effort) [a-z]+' <<<"${CAMPAIGN_CMD:-}" | head -1 | cut -d' ' -f2 || true)}"
campaign=$(jq -n --arg cmodel "${c_model:-}" --arg ceffort "${c_effort:-}" --arg ceng "${c_eng:-}" --arg goal "$c_goal" --arg status "$c_status" --arg assess "$c_assess" \
  --argjson open "${c_open:-0}" --argjson closed "${c_closed:-0}" \
  --arg history "$(tail -3 "$CDIR/history.log" 2>/dev/null || true)" \
  '{goal:(if $goal=="" then null else $goal end), status:(if $status=="" then null else $status end),
    model:(if $cmodel=="" then null else $cmodel end), effort:(if $ceffort=="" then null else $ceffort end),
    engine:(if $ceng=="" then null else $ceng end),
    assessment:(if $assess=="" then null else $assess end), open:$open, closed:$closed,
    history:(if $history=="" then null else $history end)}')

# daily quality pass (quality.sh): last run, the open needs-you issues, next slot
QDIR="$STATE_DIR/quality"
read -r ql_ts ql_pr ql_filed ql_outcome 2>/dev/null <"$QDIR/last" || { ql_ts=0; ql_pr=-; ql_filed=0; ql_outcome=""; }
read -r qa_ts qa_outcome 2>/dev/null <"$QDIR/after-release-last" || { qa_ts=0; qa_outcome=""; }
q_active=false; q_since=0; [ -f "$QDIR/active" ] && { q_active=true; q_since=$(stat -c %Y "$QDIR/active"); }
q_needs=$(gh issue list -R "$GH_REPO" --state open --label "${QUALITY_LABEL:-quality/needs-you}" --json number --jq length 2>/dev/null || echo 0)
q_report=$(ls -1t "$QDIR"/report-*.md 2>/dev/null | head -1 || true)
q_eng=$(sniff_engine "${QUALITY_CMD:-}")
quality=$(jq -n --arg enabled "${QUALITY_ENABLED:-false}" --argjson hour "${QUALITY_HOUR:-3}" --arg tz "${QUALITY_TZ:-}" \
  --arg model "${QUALITY_MODEL:-}" --arg effort "${QUALITY_EFFORT:-}" --arg eng "${q_eng:-}" \
  --arg assignee "${QUALITY_ASSIGNEE:-}" --arg label "${QUALITY_LABEL:-quality/needs-you}" \
  --argjson active "$q_active" --argjson since "${q_since:-0}" --argjson next "$(quality_next 2>/dev/null || echo 0)" \
  --argjson needs "${q_needs:-0}" \
  --argjson last_ts "${ql_ts:-0}" --arg last_pr "${ql_pr:--}" --argjson last_filed "${ql_filed:-0}" --arg last_outcome "${ql_outcome:-}" \
  --argjson ar_ts "${qa_ts:-0}" --arg ar_outcome "${qa_outcome:-}" \
  --arg report "$([ -n "$q_report" ] && head -c 4000 "$q_report" || true)" \
  '{enabled:($enabled=="true"), hour:$hour, tz:(if $tz=="" then null else $tz end),
    model:(if $model=="" then null else $model end), effort:(if $effort=="" then null else $effort end),
    engine:(if $eng=="" then null else $eng end), assignee:(if $assignee=="" then null else $assignee end),
    label:$label, active:$active, since:(if $since==0 then null else $since end),
    next:(if $next==0 then null else $next end), needs_you:$needs,
    last:(if $last_ts==0 then null else {ts:$last_ts, pr:(if $last_pr=="-" then null else $last_pr end), filed:$last_filed, outcome:$last_outcome} end),
    after_release:(if $ar_ts==0 then null else {ts:$ar_ts, outcome:$ar_outcome} end),
    report:(if $report=="" then null else $report end)}')

read -r rb_budget rb_load rb_cores rb_mem 2>/dev/null <"$STATE_DIR/resource-budget" || { rb_budget=0; rb_load=0; rb_cores=0; rb_mem=0; }
disk_free_mb=$(df -Pm "$ISSUE_PILOT_HOME" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
resources=$(jq -n --argjson budget "${rb_budget:-0}" --arg load "${rb_load:-0}" \
  --argjson cores "${rb_cores:-0}" --argjson mem_mb "${rb_mem:-0}" \
  --argjson disk "${disk_free_mb:-0}" \
  '{budget:$budget, load5:$load, cores:$cores, mem_mb:$mem_mb, disk_free_mb:$disk}')

sys_paused=false; paused && sys_paused=true

# the panel's per-feature switches; campaign is null when there is none to pause
features=$(jq -n --argjson scanner "$(feature_off scanner && echo false || echo true)" \
  --argjson workers "$(feature_off workers && echo false || echo true)" \
  --arg release "${PROMOTE_ENABLED:-false}" --arg note "${ANNOUNCE_ENABLED:-false}" \
  --arg quality "${QUALITY_ENABLED:-false}" --arg camp "$c_status" \
  '{scanner:$scanner, workers:$workers, release:($release=="true"), tenant:($note=="true"),
    quality:($quality=="true"), campaign:(if $camp=="active" then true elif $camp=="paused" then false else null end)}')

# Claude account keys (CLAUDE_ACCOUNTS "name:dir ..."), for the per-scanner account chip
claude_accounts=$(for e in ${CLAUDE_ACCOUNTS:-}; do echo "${e%%:*}"; done | jq -R . | jq -sc .)

# alias → model id, written daily by claim-janitor next to the CLI updates
claude_aliases='{}'
[ -s "$STATE_DIR/claude-model-aliases.json" ] && claude_aliases=$(jq -c . "$STATE_DIR/claude-model-aliases.json" 2>/dev/null || echo '{}')

# token spend (state/costs.jsonl, written by cost-log.sh after every run)
spend=$(python3 - "$STATE_DIR/costs.jsonl" <<'PYEOF' 2>/dev/null || echo '{"today_tok":0,"by_kind":{},"by_engine":{},"days":[],"runs":[]}'
import json, sys, time
rows = []
try:
    for line in open(sys.argv[1]):
        try: rows.append(json.loads(line))
        except ValueError: pass
except FileNotFoundError: pass
now = time.time()
day0 = time.mktime(time.localtime(now)[:3] + (0, 0, 0, 0, 0, -1))
today = [r for r in rows if r.get("ts", 0) >= day0]
def agg(rs, key):
    d = {}
    for r in rs: d[r.get(key) or "?"] = d.get(r.get(key) or "?", 0) + r.get("tok", 0)
    return d
days = []
for k in range(6, -1, -1):
    lo = day0 - k * 86400; hi = lo + 86400
    days.append({"d": time.strftime("%m-%d", time.localtime(lo)),
                 "tok": sum(r.get("tok", 0) for r in rows if lo <= r.get("ts", 0) < hi)})
print(json.dumps({
    "today_tok": sum(r.get("tok", 0) for r in today),
    "by_kind": agg(today, "kind"), "by_engine": agg(today, "engine"),
    "days": days, "runs": rows[-14:][::-1]}, separators=(",", ":")))
PYEOF
)

# panel role switches: which loops may bill the Claude accounts
cr_i=true; [ -f "$STATE_DIR/claude-role-issues.disabled" ] && cr_i=false
cr_s=true; [ -f "$STATE_DIR/claude-role-scanner.disabled" ] && cr_s=false
cr_p=true; [ -f "$STATE_DIR/claude-role-promote.disabled" ] && cr_p=false
claude_roles=$(jq -n --argjson i "$cr_i" --argjson s "$cr_s" --argjson p "$cr_p" \
  '{issues:$i, scanner:$s, promote:$p}')

clis='[]'
for f in "$STATE_DIR"/cli-version-*; do
  [ -f "$f" ] || continue
  clis=$(jq -c --arg n "${f##*/cli-version-}" --arg v "$(cat "$f")" --argjson t "$(stat -c %Y "$f")" \
    '. + [{name:$n, version:$v, checked_at:$t}]' <<<"$clis")
done

# the Codex catalog the installed CLI is offered (claim-janitor snapshots it daily);
# surface the listed slugs, newest first, so the panel's chips never go stale
codex_models='[]'
[ -s "$STATE_DIR/codex-models.json" ] && codex_models=$(jq -c \
  '[.models[]? | select(.visibility == "list")
     # ponytail: the catalog has no "current" flag; its own prose marks the superseded ones
     | select((.description // "") | test("Older|Legacy|Previous") | not)]
   | sort_by(.priority) | map(.slug)' "$STATE_DIR/codex-models.json" 2>/dev/null || echo '[]')

join_json "${acc_rows[@]}" | jq \
  --argjson gen "$now" --arg dispatch "$dispatch" --argjson paused "$sys_paused" --argjson features "$features" \
  --argjson resources "$resources" \
  --argjson workers "$(join_json "${proc_rows[@]}")" \
  --argjson lanes "$(join_json "${lane_rows[@]}")" \
  --argjson claimed "$claimed" \
  --argjson refill "$refill" --argjson throughput "$throughput" --argjson promotion "$promotion" \
  --argjson announce "$announce" --argjson claude_roles "$claude_roles" --argjson spend "$spend" --argjson clis "$clis" --argjson codex_models "$codex_models" --argjson claude_aliases "$claude_aliases" --argjson claude_accounts "$claude_accounts" \
  --argjson scanners "$(join_json "${scan_rows[@]}")" --argjson campaign "$campaign" --argjson quality "$quality" \
  --argjson prs "$(jq '[.[:8][] | {number,title,url,createdAt}]' <<<"$all_prs")" \
  '{generated_at:$gen, dispatch:$dispatch, paused:$paused, features:$features, accounts:., lanes:$lanes, workers:$workers,
    resources:$resources, refill:$refill, throughput:$throughput, promotion:$promotion,
    announce:$announce, claude_roles:$claude_roles, spend:$spend, clis:$clis, codex_models:$codex_models, claude_aliases:$claude_aliases, claude_accounts:$claude_accounts, scanners:$scanners, campaign:$campaign, quality:$quality, claimed:$claimed, recent_prs:$prs}' \
  >web/status.json.tmp && mv web/status.json.tmp web/status.json
