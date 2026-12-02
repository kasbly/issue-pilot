#!/usr/bin/env bash
# pace: decides each lane's batch concurrency and writes it to state/lane-<id>.concurrency.
#   always → the lane's fixed CONCURRENCY, unconditionally
#   window → pace follower: whenever the account's usage falls behind the straight-line
#            burn toward its weekly reset, run enough workers to catch back up to the
#            line; once on (or ahead of) pace, idle
#   off    → 0
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME"

# paused: leave every lane's concurrency file untouched (dispatch is already
# holding the lanes down) so resuming picks up where it left off, not at zero
paused && { log "system paused — pacing skipped"; exit 0; }

# Server resource budget: how many workers the box can afford right now, shared by
# all lanes (allocated in LANES order). Probe prints "<cores> <load5> <mem_avail_mb>".
probe="${RESOURCE_PROBE_CMD:-echo \"\$(nproc) \$(awk '{print \$2}' /proc/loadavg) \$(awk '/MemAvailable/{print int(\$2/1024)}' /proc/meminfo)\"}"
read -r cores load5 mem_mb < <(bash -c "$probe")
budget=$(awk -v c="$cores" -v l="$load5" -v m="$mem_mb" \
  -v cpw="${CORES_PER_WORKER:-2}" -v mpw="${MEM_MB_PER_WORKER:-3000}" \
  -v floor="${RESOURCE_MIN_BUDGET:-3}" \
  'BEGIN { cpu = int((c - l) / cpw); mem = int(m / mpw);
           b = (cpu < mem) ? cpu : mem; if (b < floor) b = floor; print b }')
echo "$budget $load5 $cores $mem_mb" >"$STATE_DIR/resource-budget"
log "resource budget: $budget workers (load ${load5}/${cores} cores, ${mem_mb}MB avail)"

# want_<id>/grant_<id> via eval instead of associative arrays: macOS bash 3.2
# (where test.sh runs) has no declare -A
for id in ${LANES:-}; do
  label=$(lane_get "$id" LABEL "$id")
  mode=$(lane_get "$id" MODE off)
  prev=$(cat "$STATE_DIR/lane-$id.concurrency" 2>/dev/null || echo 0)
  target=0
  eval "prio_$id=0" # pace headroom ×10; unknown usage sorts as neutral

  if lane_disabled "$id"; then
    log "[$label] disabled from the panel"
    eval "want_$id=0"
    continue
  fi
  # panel role switch: "Claude works on issues" off ⇒ zero every lane whose
  # command runs the claude CLI (other engines are unaffected)
  if [ -f "$STATE_DIR/claude-role-issues.disabled" ]; then
    case "$(lane_get "$id" CMD)" in *"claude -p"*)
      log "[$label] Claude is switched off for issue work (panel)"
      eval "want_$id=0"
      continue ;;
    esac
  fi

  case "$mode" in
    always)
      target=$(lane_get "$id" CONCURRENCY "${DEFAULT_CONCURRENCY:-3}")
      # hard stop: even an always-lane must not grind a spent account against
      # rate limits — resume happens automatically after the reset
      ucmd=$(lane_get "$id" USAGE_CMD)
      creds=$(lane_get "$id" CREDENTIALS)
      [ -z "$ucmd" ] && [ -n "$creds" ] && ucmd="CLAUDE_CREDENTIALS='$creds' bash bin/usage-claude.sh"
      # numeric only: a team-plan Grok reports "team" (no limit), which awk would
      # compare as text — "team" > "98" — and hard-stop the lane
      if [ -n "$ucmd" ] && read -r a_pct a_secs _ < <(bash -c "$ucmd" 2>/dev/null) && [[ "${a_pct:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        if awk -v p="$a_pct" -v h="${HARD_STOP_PCT:-98}" 'BEGIN { exit !(p >= h) }'; then
          log "[$label] account at ${a_pct}% — hard stop until reset"
          target=0
        fi
        # headroom score for the allocation order (same formula as window mode)
        [ -n "${a_secs:-}" ] && eval "prio_$id=$(awk -v s="$a_secs" -v p="$a_pct" \
          'BEGIN { printf "%d", (100 * (1 - s / 604800) - p) * 10 }')"
      fi
      if [ -n "$creds" ] && cr=$(credit_left "$creds"); then
        target=$(lane_get "$id" MAX_CONCURRENCY "${MAX_CONCURRENCY:-6}")
        eval "prio_$id=100000"
        log "[$label] \$$cr included credit left — full speed, hard stop ignored"
      fi
      log "[$label] always-on concurrency=$target"
      ;;
    window)
      ucmd=$(lane_get "$id" USAGE_CMD)
      [ -n "$ucmd" ] || ucmd="CLAUDE_CREDENTIALS='$(lane_get "$id" CREDENTIALS)' bash bin/usage-claude.sh"
      if read -r pct secs h5pct h5secs < <(bash -c "$ucmd" 2>/dev/null) && [ -n "${secs:-}" ]; then
        rm -f "$STATE_DIR/lane-$id.window-open" # obsolete pre-pace-follower state
        tol=$(lane_get "$id" PACE_TOLERANCE_PCT "${PACE_TOLERANCE_PCT:-5}")
        catchup=$(lane_get "$id" CATCHUP_HOURS "${CATCHUP_HOURS:-4}")
        burn=$(lane_get "$id" BURN_PCT_PER_WORKER_HOUR "${BURN_PCT_PER_WORKER_HOUR:-2}")
        hi=$(lane_get "$id" MAX_CONCURRENCY "${MAX_CONCURRENCY:-6}")
        lo=$(lane_get "$id" MIN_CONCURRENCY "${MIN_CONCURRENCY:-1}")
        # Pace follower: the ideal line runs 0% right after a reset to 100% at the
        # next one. Behind the line by more than the tolerance → enough workers to
        # close the gap within CATCHUP_HOURS; on or ahead of it → idle. Near the
        # reset the gap IS the leftover quota, so this subsumes the old drain mode.
        expected=$(awk -v s="$secs" 'BEGIN { printf "%.1f", 100 * (1 - s / 604800) }')
        behind=$(awk -v e="$expected" -v p="$pct" 'BEGIN { printf "%.1f", e - p }')
        if awk -v b="$behind" -v t="$tol" 'BEGIN { exit !(b > t) }'; then
          target=$(awk -v b="$behind" -v c="$catchup" -v r="$burn" -v hi="$hi" -v lo="$lo" \
            'BEGIN { t = int(b / (c * r) + 0.999);
                     if (t < lo) t = lo; if (t > hi) t = hi; print t }')
        fi
        # the weekly window is the goal, but the 5-hour session window is the wall:
        # when it's nearly spent, back off instead of slamming into rate limits
        h5cap=$(lane_get "$id" FIVE_HOUR_THROTTLE_CAP "${FIVE_HOUR_THROTTLE_CAP:-1}")
        h5max=$(lane_get "$id" FIVE_HOUR_THROTTLE_PCT "${FIVE_HOUR_THROTTLE_PCT:-85}")
        if [ -n "${h5pct:-}" ] && [ "$target" -gt "$h5cap" ] && \
           awk -v p="$h5pct" -v m="$h5max" 'BEGIN { exit !(p >= m) }'; then
          log "[$label] 5h window at ${h5pct}% (resets in $(( ${h5secs:-0} / 60 ))m) — throttling $target -> $h5cap"
          target=$h5cap
        fi
        eval "prio_$id=$(awk -v b="$behind" 'BEGIN { printf "%d", b * 10 }')"
        state=on-pace; [ "$target" -gt 0 ] && state=BEHIND
        if cr=$(credit_left "$(lane_get "$id" CREDENTIALS)"); then
          target=$hi; eval "prio_$id=100000"; state="CREDIT(\$$cr left)"
        fi
        log "[$label] used=${pct}% pace=${expected}% behind=${behind}% resets_in=$((secs / 3600))h $state concurrency=$target"
      else
        target=$prev
        log "[$label] usage unavailable — keeping concurrency=$prev"
      fi
      ;;
    off)
      log "[$label] lane off"
      ;;
  esac

  eval "want_$id=\$target"
done

# Allocation order: the lane whose account is furthest BEHIND its pace line goes
# first, so slots keep rotating toward the lowest-usage account instead of a fixed
# ranking burning one provider ahead of pace. Unknown usage scores 0; ties keep
# LANES order (sort -s is stable).
# always-on lanes are burn-first by definition: rank them above every window lane
# (a fixed workhorse should never wait behind a pace follower), then by headroom
alloc_order=$(for id in ${LANES:-}; do
    tier=0; [ "$(lane_get "$id" MODE off)" = "always" ] && tier=1
    eval "printf '%s %s %s\n' \"$tier\" \"\${prio_$id:-0}\" \"$id\""
  done | sort -s -k1,1nr -k2,2nr | awk '{print $3}')
log "allocation order (most pace headroom first): $(echo $alloc_order)"
echo $alloc_order >"$STATE_DIR/alloc-order" # panel shows lanes in this order

# Allocate the budget in two passes so no active lane is ever starved to zero:
# pass 1 guarantees every lane that wants workers one slot;
# pass 2 hands out the remainder in the same headroom order.
remaining=$budget
for id in $alloc_order; do
  eval "w=\$want_$id"
  g=0
  if [ "$w" -gt 0 ] && [ "$remaining" -gt 0 ]; then
    g=1
    remaining=$((remaining - 1))
  fi
  eval "grant_$id=\$g"
done
for id in $alloc_order; do
  eval "w=\$want_$id; g=\$grant_$id"
  extra=$((w - g))
  [ "$extra" -gt "$remaining" ] && extra=$remaining
  if [ "$extra" -gt 0 ]; then
    eval "grant_$id=\$((g + extra))"
    remaining=$((remaining - extra))
  fi
done

# one WIP probe per pace tick, shared by every lane (empty on API failure = no throttle)
wip_count=$(gh pr list -R "$GH_REPO" --state open --limit 100 --json headRefName \
  --jq '[.[] | select(.headRefName | startswith("'"${PR_DOCTOR_PREFIX:-pilot-}"'"))] | length' 2>/dev/null || true)

for id in ${LANES:-}; do
  label=$(lane_get "$id" LABEL "$id")
  out="$STATE_DIR/lane-$id.concurrency"
  prev=$(cat "$out" 2>/dev/null || echo 0)
  eval "target=\$grant_$id; wanted=\$want_$id"
  [ "$target" -lt "$wanted" ] && log "[$label] capped by resource budget: $wanted -> $target"
  # base-red (pr-doctor flag): the base branch is broken, so every new PR is born
  # red. Throttle to 1 worker per lane — enough to fix the breakage and drain
  # adopted PRs, without mass-producing doomed ones.
  if [ -f "$STATE_DIR/base-red" ] && [ "$target" -gt 1 ]; then
    log "[$label] base branch red — throttling $target -> 1"
    target=1
  fi
  # WIP limit: when open pilot PRs pile past PR_WIP_LIMIT, stop manufacturing
  # work-in-flight faster than it lands — throttle until the pile drains
  if [ -n "${wip_count:-}" ] && [ "$wip_count" -gt "${PR_WIP_LIMIT:-25}" ] && [ "$target" -gt 1 ]; then
    log "[$label] $wip_count open pilot PRs (> ${PR_WIP_LIMIT:-25}) — throttling $target -> 1"
    target=1
  fi
  echo "$target" >"$out"
  if [ "$target" != "$prev" ] && [ -n "${NOTIFY_CMD:-}" ]; then
    MSG="issue-pilot: lane '$label' concurrency $prev -> $target" bash -c "$NOTIFY_CMD" || true
  fi
done

# The hourly refill chain writes state/refill-last on every pass, even a skipped
# one. Silence means it is dead — a hung scan, a unit edit, a conf typo under
# set -u — and the janitor cannot report it because the janitor runs inside it.
# This loop is a separate unit, so it is the one that can shout. Once per 6h.
rl=$(cut -d" " -f1 "$STATE_DIR/refill-last" 2>/dev/null || echo 0)
if [ "${rl:-0}" -gt 0 ] && [ $(( $(date +%s) - rl )) -ge $(( ${REFILL_SILENT_HOURS:-3} * 3600 )) ]; then
  stamp="$STATE_DIR/refill-silent-warned"
  if [ ! -f "$stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -ge 21600 ]; then
    log "refill chain silent for $(( ($(date +%s) - rl) / 3600 ))h — check 'systemctl status issue-pilot-refill'"
    [ -n "${NOTIFY_CMD:-}" ] && { MSG="issue-pilot: the hourly refill chain has been silent for $(( ($(date +%s) - rl) / 3600 ))h — no janitor, PR doctor or scanner pass; check systemctl status issue-pilot-refill" bash -c "$NOTIFY_CMD" || true; }
    touch "$stamp"
  fi
else
  rm -f "$STATE_DIR/refill-silent-warned"
fi
