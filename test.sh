#!/usr/bin/env bash
# Self-check for the lane pacer — the only branchy logic in the repo.
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export ISSUE_PILOT_HOME="$tmp"
export ISSUE_PILOT_CONF="$tmp/issue-pilot.conf"

make_conf() { # $1 = lane MODE, $2 = extra conf lines, $3 = seed concurrency (optional)
  cat >"$ISSUE_PILOT_CONF" <<EOF
GH_REPO=x/y; READY_LABEL=r; CLAIM_LABEL=c
REFILL_THRESHOLD=10; SCANNER_CMD=true; POLL_SECS=1; BATCH_SIZE=25
LANES="t"
LANE_t_LABEL="T"; LANE_t_MODE="$1"; LANE_t_CMD=true
PACE_TOLERANCE_PCT=5; CATCHUP_HOURS=4; MIN_CONCURRENCY=1; MAX_CONCURRENCY=6
BURN_PCT_PER_WORKER_HOUR=2
DEFAULT_CONCURRENCY=3; CORES_PER_WORKER=2; MEM_MB_PER_WORKER=3000; RESOURCE_MIN_BUDGET=1
RESOURCE_PROBE_CMD='echo "32 0 64000"'
NOTIFY_CMD="cat >> $tmp/notified"
$2
EOF
  mkdir -p "$tmp/state"
  [ -n "${3:-}" ] && echo "$3" >"$tmp/state/lane-t.concurrency" || rm -f "$tmp/state/lane-t.concurrency"
}

check() { # $1 = name, $2 = expected concurrency
  bash bin/pace.sh >/dev/null
  got=$(cat "$tmp/state/lane-t.concurrency")
  [ "$got" = "$2" ] || { echo "FAIL $1: concurrency=$got expected=$2"; exit 1; }
  echo "ok   $1"
}

make_conf always 'LANE_t_CONCURRENCY=4'
check "always mode uses fixed concurrency" 4

make_conf off ''
check "off mode writes 0" 0

# pace line = 100 * (1 - secs_left/604800); tol 5, catchup 4h, burn 2 from template
make_conf window 'LANE_t_USAGE_CMD="echo 60 302400"'          # line at 50%, we are ahead
check "ahead of pace idles" 0

make_conf window 'LANE_t_USAGE_CMD="echo 47 302400"'          # 3% behind — within tolerance
check "within tolerance idles" 0

make_conf window 'LANE_t_USAGE_CMD="echo 20 302400"'          # 30% behind: 30/(4*2) → 4
check "behind pace catches up" 4

make_conf window 'LANE_t_USAGE_CMD="echo 40 21600"'           # 6h to reset, 56% behind → clamp
check "big deficit clamps at MAX_CONCURRENCY" 6

make_conf window 'LANE_t_USAGE_CMD="echo 42 302400" LANE_t_MIN_CONCURRENCY=2'  # 8% behind, tiny need
check "clamped at per-lane MIN_CONCURRENCY" 2

make_conf window 'LANE_t_USAGE_CMD="false"' 5
check "usage unavailable keeps previous" 5

make_conf window 'LANE_t_USAGE_CMD="echo 20 302400 95 1200" FIVE_HOUR_THROTTLE_PCT=85'
check "hot 5h window throttles to cap" 1

make_conf window 'LANE_t_USAGE_CMD="echo 20 302400 50 1200" FIVE_HOUR_THROTTLE_PCT=85'
check "cool 5h window leaves target alone" 4

make_conf always ''
check "always mode defaults to DEFAULT_CONCURRENCY" 3

make_conf always 'LANE_t_CONCURRENCY=4 RESOURCE_PROBE_CMD="echo 8 6 64000"'   # (8-6)/2 → 1 slot
check "cpu load caps concurrency" 1

make_conf always 'LANE_t_CONCURRENCY=4 RESOURCE_PROBE_CMD="echo 32 0 4000"'   # 4000/3000 → 1 slot
check "low memory caps concurrency" 1

make_conf always 'LANE_t_CONCURRENCY=4 RESOURCE_PROBE_CMD="echo 8 20 64000" RESOURCE_MIN_BUDGET=3'  # overloaded box
check "RESOURCE_MIN_BUDGET floors the budget" 3

# shared budget: (16-8)/2 = 4 slots for two lanes wanting 3 each → 3 then 1
cat >"$ISSUE_PILOT_CONF" <<EOF
GH_REPO=x/y; READY_LABEL=r; CLAIM_LABEL=c
REFILL_THRESHOLD=10; SCANNER_CMD=true; POLL_SECS=1; BATCH_SIZE=25
LANES="a b"
LANE_a_LABEL=A; LANE_a_MODE=always; LANE_a_CONCURRENCY=3; LANE_a_CMD=true
LANE_b_LABEL=B; LANE_b_MODE=always; LANE_b_CONCURRENCY=3; LANE_b_CMD=true
CORES_PER_WORKER=2; MEM_MB_PER_WORKER=3000
RESOURCE_PROBE_CMD='echo "16 8 64000"'
EOF
bash bin/pace.sh >/dev/null
got_a=$(cat "$tmp/state/lane-a.concurrency"); got_b=$(cat "$tmp/state/lane-b.concurrency")
[ "$got_a" = 3 ] && [ "$got_b" = 1 ] || { echo "FAIL shared budget: a=$got_a b=$got_b expected 3/1"; exit 1; }
echo "ok   shared budget allocated in lane order"

# tight budget (3 slots, two lanes wanting 3): nobody starves — 2 / 1, not 3 / 0
sed -i.bak "s/echo \"16 8 64000\"/echo \"16 10 64000\"/" "$ISSUE_PILOT_CONF"
bash bin/pace.sh >/dev/null
got_a=$(cat "$tmp/state/lane-a.concurrency"); got_b=$(cat "$tmp/state/lane-b.concurrency")
[ "$got_a" = 2 ] && [ "$got_b" = 1 ] || { echo "FAIL no-starve: a=$got_a b=$got_b expected 2/1"; exit 1; }
echo "ok   tight budget never starves an active lane"

# panel switches
make_conf always 'LANE_t_CONCURRENCY=4' 4
touch "$tmp/state/lane-t.disabled"
check "deactivated lane gets 0" 0
rm -f "$tmp/state/lane-t.disabled"
check "reactivated lane comes back" 4

touch "$tmp/state/paused"
check "paused system leaves concurrency untouched" 4   # resume must not restart at 0
rm -f "$tmp/state/paused"

[ -f "$tmp/notified" ] || { echo "FAIL: concurrency changes did not notify"; exit 1; }
echo "ok   changes notify"

# weekly release-note slot (lib.sh announce_due / announce_next), relative to "now" in UTC
make_conf always "" 3
( . bin/lib.sh
  ANNOUNCE_TZ=UTC
  read -r dow hour week < <(TZ=UTC date '+%u %H %G-W%V'); hour=$((10#$hour))
  rm -f "$STATE_DIR/announce-week"
  ANNOUNCE_WEEKDAY=$dow ANNOUNCE_HOUR=0
  announce_due || { echo "FAIL weekly: slot passed today, nothing sent — should be due"; exit 1; }
  echo "$week" >"$STATE_DIR/announce-week"
  ! announce_due || { echo "FAIL weekly: already sent this week — should not be due"; exit 1; }
  rm -f "$STATE_DIR/announce-week"
  if [ "$hour" -lt 23 ]; then ANNOUNCE_HOUR=$((hour + 1))
    ! announce_due || { echo "FAIL weekly: slot later today — should not be due yet"; exit 1; }; fi
  if [ "$dow" -gt 1 ]; then ANNOUNCE_WEEKDAY=$((dow - 1)) ANNOUNCE_HOUR=23
    announce_due || { echo "FAIL weekly: slot was earlier this week — should be due"; exit 1; }; fi
  if date -d now >/dev/null 2>&1; then   # GNU date only (the server); BSD date has no -d
    ANNOUNCE_WEEKDAY=$dow ANNOUNCE_HOUR=0; echo "$week" >"$STATE_DIR/announce-week"
    n=$(announce_next); [ "$n" -gt $(( $(date +%s) + 5 * 86400 )) ] || { echo "FAIL weekly: after this week's note, next should be next week"; exit 1; }
  fi
) || exit 1
echo "ok   weekly release-note slot"

# daily quality slot (lib.sh quality_due / quality_next), relative to "now" in UTC
make_conf always "" 3
( . bin/lib.sh
  QUALITY_TZ=UTC; hour=$((10#$(TZ=UTC date +%H))); mkdir -p "$STATE_DIR/quality"
  rm -f "$STATE_DIR/quality/day"; QUALITY_HOUR=0
  quality_due || { echo "FAIL daily: slot passed, nothing run today — should be due"; exit 1; }
  TZ=UTC date +%F >"$STATE_DIR/quality/day"
  ! quality_due || { echo "FAIL daily: already run today — should not be due"; exit 1; }
  echo 2000-01-01 >"$STATE_DIR/quality/day"
  quality_due || { echo "FAIL daily: last run on another day — should be due"; exit 1; }
  if [ "$hour" -lt 23 ]; then QUALITY_HOUR=$((hour + 1))
    ! quality_due || { echo "FAIL daily: slot later today — should not be due yet"; exit 1; }; fi
  if date -d now >/dev/null 2>&1; then   # GNU date only (the server)
    QUALITY_HOUR=0; TZ=UTC date +%F >"$STATE_DIR/quality/day"
    n=$(quality_next); [ "$n" -gt "$(date +%s)" ] && [ "$n" -le $(( $(date +%s) + 86400 )) ] \
      || { echo "FAIL daily: after today's pass, next should be within a day"; exit 1; }
  fi
) || exit 1
echo "ok   daily quality slot"

# named quality loops: config lookup, per-loop state and slot, the night window
make_conf always "" 3
( . bin/lib.sh
  QUALITY_TZ=UTC QUALITY_HOUR=3 QUALITY_MODEL=m1 QUALITY_MARKETING_HOUR=4 QUALITY_MARKETING_PROMPT_FILE=p.md
  [ "$(quality_get reply HOUR)" = 3 ] && [ "$(quality_get marketing HOUR)" = 4 ] \
    || { echo "FAIL loops: per-loop key lookup"; exit 1; }
  [ "$(quality_get marketing MODEL "$QUALITY_MODEL")" = m1 ] && [ -z "$(quality_get marketing PIPELINE_DOC)" ] \
    || { echo "FAIL loops: shared keys fall back to the reply loop's, others never do"; exit 1; }
  [ "$(quality_dir reply)" = "$STATE_DIR/quality" ] && [ "$(quality_dir marketing)" = "$STATE_DIR/quality-marketing" ] \
    || { echo "FAIL loops: state dirs"; exit 1; }
  QUALITY_MARKETING_HOUR=0; mkdir -p "$STATE_DIR/quality-marketing"; rm -f "$STATE_DIR/quality-marketing/day"
  TZ=UTC date +%F >"$STATE_DIR/quality/day"
  quality_due marketing || { echo "FAIL loops: marketing slot is its own"; exit 1; }
  QUALITY_HOUR=0; ! quality_due || { echo "FAIL loops: the reply loop's day is unchanged"; exit 1; }
  s=$(quality_secs_until "$(TZ=UTC date +%H)"); [ "$s" -gt 82800 ] && [ "$s" -le 86400 ] \
    || { echo "FAIL loops: seconds until this hour again should be about a day ($s)"; exit 1; }
  unset QUALITY_END_HOUR; quality_in_night || { echo "FAIL loops: no end hour, always night"; exit 1; }
  h=$((10#$(TZ=UTC date +%H)))
  QUALITY_HOUR=$h QUALITY_END_HOUR=$(( (h + 1) % 24 )); quality_in_night || { echo "FAIL loops: inside the night"; exit 1; }
  QUALITY_HOUR=$(( (h + 1) % 24 )) QUALITY_END_HOUR=$(( (h + 2) % 24 )); ! quality_in_night || { echo "FAIL loops: outside the night"; exit 1; }
) || exit 1
echo "ok   named quality loops: keys, state, slot, night"

# one reading round per loop, offline (read mode exits before any gh call): the reply
# loop keeps its files, branch and prompt; the marketing loop writes only under its own
fake="$tmp/fakebin"; mkdir -p "$fake"
if ! command -v flock >/dev/null 2>&1; then   # BSD/macOS: a shim with the same -n semantics
  cat >"$fake/flock" <<'EOF'
#!/usr/bin/env python3
import fcntl, sys
try: fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit(1)
EOF
  chmod +x "$fake/flock"
fi
make_conf always "QUALITY_TZ=UTC
QUALITY_CMD='printf \"%s\" \"\$QUALITY_PROMPT\" >\"\$QUALITY_REPORT.prompt\"; echo \"\$QUALITY_LOOP|\${QUALITY_PASS_MODE:-}|\${KASBLY_REVIEW_API_KEY:-}|\$QUALITY_BRANCH\" >\"\$QUALITY_REPORT.env\"; printf \"read\\\\n\\\\nNOTHING LEFT\\\\n\" >\"\$QUALITY_REPORT\"'
QUALITY_MARKETING_PIPELINE_DOC=docs/marketing.md QUALITY_MARKETING_WORKSPACE=shop QUALITY_MARKETING_PASS_MODE=PR
QUALITY_MARKETING_EXPORT='KASBLY_REVIEW_API_KEY'
KASBLY_REVIEW_API_KEY=placeholder-key REPO_DIR=$tmp/norepo" 3
rm -rf "$tmp/state/quality" "$tmp/state/quality-marketing" "$tmp/state/prompts"
cp -R examples "$tmp/examples"
PATH="$fake:$PATH" bash bin/quality.sh --read >/dev/null
PATH="$fake:$PATH" bash bin/quality.sh --loop marketing --read >/dev/null
q="$tmp/state/quality" m="$tmp/state/quality-marketing" d=$(TZ=UTC date +%F)
grep -q ' finished, nothing left$' "$q/read-last" && grep -q ' finished, nothing left$' "$m/read-last" \
  || { echo "FAIL read: each loop records its own round"; exit 1; }
renv=$(cat "$q"/report-"$d"-read-*.md.env) menv=$(cat "$m"/report-"$d"-read-*.md.env)
[[ "$renv" == "||"*"|quality/$d-read-"* ]] || [[ "$renv" == "reply||"*"|quality/$d-read-"* ]] \
  || { echo "FAIL read: reply branch or env changed: $renv"; exit 1; }
[[ "$renv" != *placeholder-key* ]] || { echo "FAIL read: a marketing key reached the reply session"; exit 1; }
[[ "$menv" == "marketing|READ|placeholder-key|marketing-quality/$d-read-"* ]] \
  || { echo "FAIL read: marketing round should be READ, keyed, on its own branch: $menv"; exit 1; }
[ -f "$tmp/state/prompts/quality-read.sent.md" ] && [ -f "$tmp/state/prompts/quality-marketing-read.sent.md" ] \
  || { echo "FAIL read: sent prompts per loop"; exit 1; }
grep -q '^READING ROUND' "$tmp/state/prompts/quality-read.sent.md" \
  || { echo "FAIL read: the reply round still appends the reading prompt"; exit 1; }
! grep -q 'READING ROUND' "$tmp/state/prompts/quality-marketing-read.sent.md" \
  && grep -q '^Mode: READ$' "$tmp/state/prompts/quality-marketing-read.sent.md" \
  && grep -q 'Read `docs/marketing.md`' "$tmp/state/prompts/quality-marketing-read.sent.md" \
  && grep -q '`shop` workspace' "$tmp/state/prompts/quality-marketing-read.sent.md" \
  || { echo "FAIL read: marketing prompt rendering"; exit 1; }
! grep -rq placeholder-key "$tmp/state/prompts" || { echo "FAIL read: a key was written into a sent prompt"; exit 1; }
[ ! -e "$m/day" ] && [ ! -e "$q/day" ] || { echo "FAIL read: a reading round claimed a day"; exit 1; }
echo "ok   reading round per loop: own state, branch, prompt and keys"

# the marketing loop never runs beside the reply loop: it waits on the reply lock
exec 7>"$q/run.lock"; PATH="$fake:$PATH" flock -n 7
PATH="$fake:$PATH" bash bin/quality.sh --loop marketing --read | grep -q 'the reply pass is running' \
  || { echo "FAIL lock: marketing should wait while the reply loop holds its lock"; exit 1; }
grep -q ' busy$' "$m/read-last" || { echo "FAIL lock: a skipped round reads as busy"; exit 1; }
exec 7>&-
echo "ok   marketing waits for the reply loop's lock"

# the timer: the marketing pass waits for a due reply pass inside the night, runs once the
# reply pass has run, and is READ only after the night or after a reply pass that was cut
tick_conf() { # $1 = extra conf lines
  make_conf always "QUALITY_TZ=UTC QUALITY_HOUR=0 QUALITY_ENABLED=true REPO_DIR=$tmp/norepo
QUALITY_MARKETING_ENABLED=true QUALITY_MARKETING_PASS_MODE=PR QUALITY_MARKETING_WORKSPACE=shop
QUALITY_CMD='echo \"\$QUALITY_PASS_MODE\" >\"\$QUALITY_REPORT\"'
$1" 3
  rm -rf "$q" "$m"; mkdir -p "$q"
}
mtick() { PATH="$fake:$PATH" GH_REPO=x/y QUALITY_LOOP=marketing bash bin/quality.sh tick 2>/dev/null </dev/null; }
tick_conf ""
out=$(mtick)
grep -q 'the reply pass has not run yet today' <<<"$out" && [ ! -e "$m/day" ] \
  || { echo "FAIL timer: marketing should wait for a due reply pass ($out)"; exit 1; }
tick_conf ""; echo "$d" >"$q/day"; mtick >/dev/null
[ "$(cat "$m/day" 2>/dev/null)" = "$d" ] && [ "$(cat "$m/report-$d.md")" = PR ] \
  || { echo "FAIL timer: after the reply pass, marketing runs in its own mode"; exit 1; }
tick_conf ""; echo "$d" >"$q/day"; echo "$d" >"$q/capped"; mtick >/dev/null
[ "$(cat "$m/report-$d.md" 2>/dev/null)" = READ ] \
  || { echo "FAIL timer: after a reply pass cut at the end hour, marketing is READ only"; exit 1; }
h=$((10#$(TZ=UTC date +%H)))
if [ "$h" -gt 0 ]; then   # the night [0, h) has ended
  tick_conf "QUALITY_END_HOUR=$h"; mtick >/dev/null
  [ "$(cat "$m/report-$d.md" 2>/dev/null)" = READ ] \
    || { echo "FAIL timer: after the night, marketing stops waiting and runs READ only"; exit 1; }
fi
echo "ok   the timer runs the marketing pass after the reply pass"

# today's cron line with only the reply loop configured: nothing else runs or appears
make_conf always "QUALITY_TZ=UTC REPO_DIR=$tmp/norepo" 3
rm -rf "$q" "$m"
PATH="$fake:$PATH" bash bin/quality.sh tick </dev/null >/dev/null \
  && [ -d "$q" ] && [ ! -e "$q/day" ] && [ ! -e "$m" ] \
  || { echo "FAIL timer: a disabled reply loop alone should do nothing, and no marketing state"; exit 1; }
echo "ok   tick with the defaults behaves as before"

# --loop anywhere on the line picks the loop: "--read --loop marketing" is a marketing round
make_conf always "QUALITY_TZ=UTC REPO_DIR=$tmp/norepo QUALITY_CMD='echo x >\"\$QUALITY_REPORT\"'" 3
rm -rf "$q" "$m"
PATH="$fake:$PATH" bash bin/quality.sh --read --loop marketing </dev/null >/dev/null
[ -s "$m/read-last" ] && [ ! -e "$q/read-last" ] \
  || { echo "FAIL args: --loop after the mode should still pick the loop"; exit 1; }
echo "ok   --loop anywhere on the line"

# cost-log: a command naming several engines is attributed by the model, not the first name
mkdir -p "$tmp/codex/sessions/2026/12/17"
echo '{"payload":{"info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":7}}}}' \
  >"$tmp/codex/sessions/2026/12/17/rollout.jsonl"
rm -f "$tmp/state/costs.jsonl"
HOME="$tmp" CODEX_HOME="$tmp/codex" bash bin/cost-log.sh quality t "$(( $(date +%s) - 5 ))" \
  'case m in grok-*) grok ;; gpt-*) codex exec ;; *) claude -p ;; esac' gpt-x
grep -q '"engine":"codex".*"in":60,"cached":40,"out":7' "$tmp/state/costs.jsonl" 2>/dev/null \
  || { echo "FAIL cost-log: multi-engine command not attributed to codex"; exit 1; }
echo "ok   cost-log picks the engine from the model"

echo "all checks passed"
