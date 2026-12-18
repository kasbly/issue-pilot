#!/usr/bin/env bash
# refill: when the ready-issue queue runs low, run the scanner to generate more.
. "$(dirname "$0")/lib.sh"

paused && { log "system paused — refill skipped"; exit 0; }

# hourly housekeeping: release claims whose worker died, so issues re-queue
bash "$PKG_DIR/bin/claim-janitor.sh" || true
# and detect base-branch breakage (many pilot PRs red on the same check)
bash "$PKG_DIR/bin/pr-doctor.sh" || true
# and land green orphan PRs whose batch died before CI concluded
bash "$PKG_DIR/bin/merge-janitor.sh" || true

count=$(ready_issues | wc -l | tr -d ' ')
log "ready issues: $count (threshold: $REFILL_THRESHOLD)"

# panel "Run now": state/refill-force bypasses the queue threshold and the Claude
# pace gate for one run — a human clicked, so the quota hit is deliberate
force=""
[ -f "$STATE_DIR/refill-force" ] && force=1

if [ -z "$force" ] && [ "$count" -ge "$REFILL_THRESHOLD" ]; then
  log "queue healthy, nothing to do"
  echo "$(date +%s) skipped queue=$count" >"$STATE_DIR/refill-last"
  exit 0
fi

# scanner switched off on the panel: the housekeeping above still ran, no new scan
# starts. "Run now" is a deliberate click and still works.
if [ -z "$force" ] && feature_off scanner; then
  log "scanner switched off from the panel — no scan"
  echo "$(date +%s) off queue=$count" >"$STATE_DIR/refill-last"
  exit 0
fi

# ponytail: flock so an overlapping timer fire never runs two scanners at once
# (a force click during a running scan keeps its flag and applies to the next run)
exec 9>"$STATE_DIR/refill.lock"
flock -n 9 || { log "refill already running, skipping"; exit 0; }
if [ -n "$force" ]; then
  rm -f "$STATE_DIR/refill-force"
  # still route to the least-ahead account, just without the behind-pace requirement
  export ORCH_MAX_DRIFT="${FORCE_MAX_DRIFT:-9999}" ORCH_MAX_USED="${FORCE_MAX_USED:-98}"
  log "manual force-run — bypassing queue threshold and Claude pace gate"
fi

log "queue low — running scanner"
cd "$ISSUE_PILOT_HOME"

# strict round-robin over scanning dimensions: each refill runs the NEXT one in
# SCANNER_ROTATION (= the enabled set, in order). state/next-scanner, written by
# the web panel's "Run next", overrides the rotation once.
if [ -n "${SCANNER_ROTATION:-}" ]; then
  # per-scanner cadence: SCANNER_INTERVAL_<dim> ("3d", "12h", or seconds) is the
  # minimum time between runs of that dimension; rotation skips resting scanners
  interval_secs() {
    case "$1" in
      "") echo 0 ;;
      *d) echo $(( ${1%d} * 86400 )) ;;
      *h) echo $(( ${1%h} * 3600 )) ;;
      *)  echo "$1" ;;
    esac
  }
  scanner_eligible() {
    local key v iv last_ts
    key=$(tr '-' '_' <<<"$1"); v="SCANNER_INTERVAL_$key"
    iv=$(interval_secs "${!v:-}")
    [ "$iv" -eq 0 ] && return 0
    last_ts=$(awk -v d="$1" '$1 == d { print $2 }' "$STATE_DIR/scanner-runs" 2>/dev/null)
    [ -z "$last_ts" ] && return 0
    [ $(( $(date +%s) - last_ts )) -ge "$iv" ]
  }

  if [ -s "$STATE_DIR/next-scanner" ]; then
    next=$(cat "$STATE_DIR/next-scanner")
    rm -f "$STATE_DIR/next-scanner"
    was_override=1
    log "scanner rotation: dimension=$next (one-shot override, interval bypassed)"
  else
    last=$(cat "$STATE_DIR/last-scanner" 2>/dev/null || true)
    ring=""
    if [ -n "$last" ]; then
      seen=0
      for d in $SCANNER_ROTATION; do [ "$seen" = 1 ] && ring="$ring $d"; [ "$d" = "$last" ] && seen=1; done
      for d in $SCANNER_ROTATION; do [ "$d" = "$last" ] && break; ring="$ring $d"; done
      [ "$seen" = 1 ] && ring="$ring $last" || ring="$SCANNER_ROTATION"
    else
      ring="$SCANNER_ROTATION"
    fi
    next=""
    for d in $ring; do scanner_eligible "$d" && { next=$d; break; }; done
    if [ -z "$next" ]; then
      log "scanner: every rotation dimension is resting (per-scanner intervals) — skipping this refill"
      exit 0
    fi
    log "scanner rotation: dimension=$next"
  fi
  export SCANNER_DIMENSION=$next
  # methodology file: working dir overrides the scanned repo's scanners/, which
  # overrides the built-in library
  resolve_prompt_file() {
    for base in "$ISSUE_PILOT_HOME/scanners" "${REPO_DIR:-$ISSUE_PILOT_HOME/repo}/scanners" "$PKG_DIR/scanners"; do
      if [ -f "$base/$1.md" ]; then export SCANNER_PROMPT_FILE="$base/$1.md"; return; fi
    done
  }
  resolve_prompt_file "$next"
  # per-dimension model/effort (hyphens become underscores in the var name):
  # SCANNER_MODEL_security="fable" beats SCANNER_MODEL_DEFAULT
  dim_key=$(tr '-' '_' <<<"$next")
  v="SCANNER_MODEL_$dim_key";  export SCANNER_RUN_MODEL="${!v:-${SCANNER_MODEL_DEFAULT:-sonnet}}"
  v="SCANNER_EFFORT_$dim_key"; export SCANNER_RUN_EFFORT="${!v:-${SCANNER_EFFORT_DEFAULT:-high}}"
  # SCANNER_ACCOUNT_<dim> pins the Claude account (empty = most headroom)
  v="SCANNER_ACCOUNT_$dim_key"; export ONLY_ACCOUNT="${!v:-}"
  log "scanner model for $next: $SCANNER_RUN_MODEL ($SCANNER_RUN_EFFORT)${ONLY_ACCOUNT:+ on account $ONLY_ACCOUNT}"
fi

# location focus ring: code-reading dims (SCANNER_FOCUS_DIMS) rotate through
# SCANNER_FOCUS_AREAS (comma-separated; entries may be prose) so every corner of
# the repo gets a deep read on a predictable cycle instead of each run resampling
# the same salient hotspots. Sensor dims scan their own data, not the tree.
export SCANNER_FOCUS=""
case " ${SCANNER_FOCUS_DIMS:-} " in
  *" ${SCANNER_DIMENSION:-none} "*)
    if [ -n "${SCANNER_FOCUS_AREAS:-}" ]; then
      lastf=$(cat "$STATE_DIR/last-focus" 2>/dev/null || true)
      IFS=',' read -ra fring <<<"$SCANNER_FOCUS_AREAS"
      nextf="${fring[0]}"
      for i in "${!fring[@]}"; do
        [ "${fring[$i]}" = "$lastf" ] && nextf="${fring[$(( (i + 1) % ${#fring[@]} ))]}"
      done
      nextf="${nextf# }"
      export SCANNER_FOCUS="$nextf"
      log "scanner focus: $SCANNER_FOCUS"
    fi
  ;;
esac

# run ledger: what previous scans examined, ruled out, and left as leads. The
# prompt injects the recent tail and orders every run to append its own entry —
# this is the scanner's memory across otherwise-stateless sessions.
export LEDGER_FILE="$STATE_DIR/scan-ledger.md"
if [ -f "$LEDGER_FILE" ]; then
  tail -n 400 "$LEDGER_FILE" >"$LEDGER_FILE.tmp" && mv "$LEDGER_FILE.tmp" "$LEDGER_FILE"
fi
# ponytail: 30 lines ≈ the last three runs. 120 turned the ledger into the agenda —
# every run chased the previous run's leftovers and filed nothing new.
export SCAN_LEDGER="$(tail -n 30 "$LEDGER_FILE" 2>/dev/null || echo '(no previous runs)')"

export GH_REPO READY_LABEL BASE_BRANCH="${BASE_BRANCH:-main}" REPO_DIR="${REPO_DIR:-$ISSUE_PILOT_HOME/repo}"
export PROTECTED_PATHS="${PROTECTED_PATHS:-}"
export ERROR_LOG_CMD="${ERROR_LOG_CMD:-}" CAMPAIGN_LOGIN_EMAIL="${CAMPAIGN_LOGIN_EMAIL:-}" CAMPAIGN_LOGIN_PASSWORD="${CAMPAIGN_LOGIN_PASSWORD:-}"
RUN_CMD="$SCANNER_CMD"
run_via="claude $SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT"
# models billed outside the Claude subscriptions (SCANNER_PACE_EXEMPT_MODELS,
# space-separated globs, e.g. "grok-*") skip the Claude pace gate entirely
pace_exempt=""
for pat in ${SCANNER_PACE_EXEMPT_MODELS:-}; do
  case "$SCANNER_RUN_MODEL" in $pat) pace_exempt=1 ;; esac
done
if [ -n "$pace_exempt" ]; then
  run_via="$SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT"
# panel role switch: "Claude scans" off ⇒ treat Claude as unavailable, so the dim
# takes the non-Claude fallback or defers — same path as an ahead-of-pace hour
elif [ -f "$STATE_DIR/claude-role-scanner.disabled" ] || ! pick_claude_account; then
  # Codex fallback: while every Claude account rests at its pace line, dims listed
  # in SCANNER_FALLBACK_DIMS ("*" = all) may scan on a Codex account instead.
  # If the dim whose turn it is isn't fallback-listed, walk the rest of the ring —
  # a Claude-rest hour shouldn't idle while an evidence-gated dim is due. The
  # deferred dim keeps its turn: the pointer advances to whichever dim runs.
  fbdim=""
  # SCANNER_FALLBACK_ENABLED=false (panel switch): no fallback at all — a Claude-rest
  # hour defers the scan to the next hourly check
  fb_on=true; [ "${SCANNER_FALLBACK_ENABLED:-true}" = false ] && fb_on=false
  if $fb_on && [ -n "${SCANNER_FALLBACK_CMD:-}" ] && [ -n "${SCANNER_DIMENSION:-}" ]; then
    for d in $SCANNER_DIMENSION ${ring:-${SCANNER_ROTATION:-}}; do
      # "*" = every dimension may fall back
      case " ${SCANNER_FALLBACK_DIMS:-} " in " * "|*" $d "*) ;; *) continue ;; esac
      { [ -n "${was_override:-}" ] && [ "$d" = "$SCANNER_DIMENSION" ]; } || scanner_eligible "$d" || continue
      fbdim=$d; break
    done
  fi
  # third rung candidate (used below when the Codex rung has no account at pace)
  fb2=""
  if $fb_on && [ -n "${SCANNER_FALLBACK2_MODEL:-}" ]; then
    for d in $SCANNER_DIMENSION ${ring:-${SCANNER_ROTATION:-}}; do
      case " ${SCANNER_FALLBACK2_DIMS:-*} " in (" * "|*" $d "*) ;; (*) continue ;; esac
      { [ -n "${was_override:-}" ] && [ "$d" = "$SCANNER_DIMENSION" ]; } || scanner_eligible "$d" || continue
      fb2=$d; break
    done
  fi
  if [ -n "$fbdim" ] && read -r fb_name fb_home < <(bash "$PKG_DIR/bin/pick-codex-account.sh" 2>/dev/null) && [ -n "${fb_home:-}" ]; then
    if [ "$fbdim" != "$SCANNER_DIMENSION" ]; then
      [ -n "${was_override:-}" ] && echo "$SCANNER_DIMENSION" >"$STATE_DIR/next-scanner"
      export SCANNER_DIMENSION=$fbdim
      resolve_prompt_file "$fbdim"
    fi
    export CODEX_HOME="$fb_home"
    export SCANNER_RUN_MODEL="${SCANNER_FALLBACK_MODEL:-$SCANNER_RUN_MODEL}"
    export SCANNER_RUN_EFFORT="${SCANNER_FALLBACK_EFFORT:-$SCANNER_RUN_EFFORT}"
    RUN_CMD="$SCANNER_FALLBACK_CMD"
    run_via="codex $SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT"
    log "scanner fallback: running $SCANNER_DIMENSION on Codex account '$fb_name' ($SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT)"
  elif [ -n "$fb2" ]; then
    # Third rung: every subscription engine is resting at its pace line, but a
    # pace-exempt model (grok, billed by balance) still has headroom. Yield per
    # run is lower than Opus, so SCANNER_FALLBACK2_DIMS keeps the judgment-heavy
    # dims (security, conversation-quality) waiting for their pinned model.
    if [ "$fb2" != "$SCANNER_DIMENSION" ]; then
      [ -n "${was_override:-}" ] && echo "$SCANNER_DIMENSION" >"$STATE_DIR/next-scanner"
      export SCANNER_DIMENSION=$fb2
      resolve_prompt_file "$fb2"
    fi
    export SCANNER_RUN_MODEL="$SCANNER_FALLBACK2_MODEL"
    export SCANNER_RUN_EFFORT="${SCANNER_FALLBACK2_EFFORT:-$SCANNER_RUN_EFFORT}"
    run_via="$SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT"
    log "scanner fallback 2: every subscription at pace — running $SCANNER_DIMENSION on $run_via"
  else
    # a deferred run must not eat a "Run next" click — restore the override
    [ -n "${was_override:-}" ] && echo "$SCANNER_DIMENSION" >"$STATE_DIR/next-scanner"
    log "scanner deferred — next hourly check retries"
    echo "$(date +%s) deferred queue=$count" >"$STATE_DIR/refill-last"
    exit 0
  fi
fi
# advance the rotation pointers only when a scan actually launches — a deferred
# hour must not burn every dimension's (or focus area's) turn
[ -n "${SCANNER_DIMENSION:-}" ] && echo "$SCANNER_DIMENSION" >"$STATE_DIR/last-scanner"
[ -n "$SCANNER_FOCUS" ] && echo "$SCANNER_FOCUS" >"$STATE_DIR/last-focus"
scan_start_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
scan_start=$(date +%s)
# snapshot the exact prompt this run sends (same file, same env, same envsubst
# the CMD itself performs) so the panel can show "as sent last run" byte-for-byte
pf=$(grep -o 'envsubst < [^");]*' <<<"$RUN_CMD" | head -1 | sed 's/envsubst < //') || true
pf="${pf:-${SCANNER_PROMPT_FILE:-}}"
if [ -n "$pf" ] && [ -f "$pf" ]; then
  mkdir -p "$STATE_DIR/prompts"
  { printf '<!-- sent %s · %s · %s -->\n' "$scan_start_iso" "$run_via" "$pf"
    envsubst <"$pf"; } >"$STATE_DIR/prompts/${SCANNER_DIMENSION:-scan}.sent.md" 2>/dev/null || true
fi
rc=0; timeout -k 60 "${SCANNER_MAX_SECS:-5400}" bash -c "$RUN_CMD" || rc=$?
# An instant failure is the engine, not the scan: an exhausted balance (Grok 402),
# a revoked login, a broken CLI. Re-run the same dimension on the fallback engine
# instead of losing the hour — forty silent dead hours once drained the queue to 0
# while every lane sat idle. If that fails too, say so (NOTIFY_CMD, once per 6h).
if [ "$rc" -ne 0 ] && [ $(( $(date +%s) - scan_start )) -lt "${SCANNER_CRASH_SECS:-120}" ]; then
  why="scanner ${SCANNER_DIMENSION:-scan} crashed after $(( $(date +%s) - scan_start ))s on $run_via (exit $rc)"
  if [ "${SCANNER_FALLBACK_ENABLED:-true}" != false ] && [ -n "${SCANNER_FALLBACK_CMD:-}" ] && [ "$RUN_CMD" != "$SCANNER_FALLBACK_CMD" ] \
     && read -r fb_name fb_home < <(bash "$PKG_DIR/bin/pick-codex-account.sh" 2>/dev/null) && [ -n "${fb_home:-}" ]; then
    log "$why — retrying on Codex account '$fb_name'"
    export CODEX_HOME="$fb_home"
    export SCANNER_RUN_MODEL="${SCANNER_FALLBACK_MODEL:-$SCANNER_RUN_MODEL}"
    export SCANNER_RUN_EFFORT="${SCANNER_FALLBACK_EFFORT:-$SCANNER_RUN_EFFORT}"
    RUN_CMD="$SCANNER_FALLBACK_CMD"; run_via="codex $SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT"
    scan_start=$(date +%s); rc=0; timeout -k 60 "${SCANNER_MAX_SECS:-5400}" bash -c "$RUN_CMD" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    stamp="$STATE_DIR/scanner-crash-warned"
    if [ ! -f "$stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -ge 21600 ]; then
      [ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: $why — the queue is not being refilled" bash -c "$NOTIFY_CMD" || true; }
      touch "$stamp"
    fi
    echo "$(date +%s) crashed queue=$count via $run_via" >"$STATE_DIR/refill-last"
    log "$why — giving up this hour"
    exit 1
  fi
fi
# A scan that never exits (grok once waited 33h on an MCP child after its last
# turn) holds the refill lock and silently kills the whole hourly chain —
# janitor, pr-doctor, merge-janitor, scanner. The cap above ends it; say so.
if [ "$rc" -eq 124 ]; then
  log "scanner ${SCANNER_DIMENSION:-scan} killed after ${SCANNER_MAX_SECS:-5400}s (hung, not slow) — issues it filed before that still count"
  [ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: scanner ${SCANNER_DIMENSION:-scan} hung and was killed after $(( ${SCANNER_MAX_SECS:-5400} / 60 )) min" bash -c "$NOTIFY_CMD" || true; }
fi
bash "$PKG_DIR/bin/cost-log.sh" scanner "${SCANNER_DIMENSION:-scan}" "$scan_start" "$run_via" "$SCANNER_RUN_MODEL/$SCANNER_RUN_EFFORT" || true
# record when this dimension last ran and how many issues that run filed
if [ -n "${SCANNER_DIMENSION:-}" ]; then
  filed=$(gh issue list -R "$GH_REPO" --state all --limit 100 \
    --search "author:@me created:>=$scan_start_iso" --json number --jq length 2>/dev/null || echo 0)
  log "scanner run ($SCANNER_DIMENSION) filed $filed issue(s)"
  { grep -v "^$SCANNER_DIMENSION " "$STATE_DIR/scanner-runs" 2>/dev/null || true; \
    echo "$SCANNER_DIMENSION $(date +%s) $filed ${SCANNER_FOCUS:-}"; } > "$STATE_DIR/scanner-runs.tmp"
  mv "$STATE_DIR/scanner-runs.tmp" "$STATE_DIR/scanner-runs"
fi
bash "$PKG_DIR/bin/label-guard.sh" || true
after=$(ready_issues | wc -l | tr -d ' ')
echo "$(date +%s) ran queue=$after via $run_via" >"$STATE_DIR/refill-last"
log "scanner finished; ready issues now: $after"
# An empty queue means the lanes are idle right now: one dimension per hour can't
# keep up, so chain a second scan (next dimension in the rotation, same gates).
# REFILL_CHAIN guards against chaining more than once per timer fire.
if [ "${REFILL_DOUBLE_WHEN_EMPTY:-true}" = "true" ] && [ "$count" -eq 0 ] \
   && [ "$after" -lt "$REFILL_THRESHOLD" ] && [ -z "${REFILL_CHAIN:-}" ]; then
  log "queue was empty — chaining a second scanner dimension"
  flock -u 9 || true
  REFILL_CHAIN=1 exec bash "$0"
fi
