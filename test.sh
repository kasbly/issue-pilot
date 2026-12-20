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

# cost-log: a command naming several engines is attributed by the model, not the first name
mkdir -p "$tmp/codex/sessions/2026/12/17"
echo '{"payload":{"info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":7}}}}' \
  >"$tmp/codex/sessions/2026/12/17/rollout.jsonl"
rm -f "$tmp/state/costs.jsonl"
HOME="$tmp" CODEX_HOME="$tmp/codex" bash bin/cost-log.sh quality t "$(( $(date +%s) - 5 ))" \
  'case m in gpt-*) codex exec ;; *) claude -p ;; esac' gpt-x
grep -q '"engine":"codex".*"in":60,"cached":40,"out":7' "$tmp/state/costs.jsonl" 2>/dev/null \
  || { echo "FAIL cost-log: multi-engine command not attributed to codex"; exit 1; }
echo "ok   cost-log picks the engine from the model"
echo '{"prompt":"Batch first. Read status.","total_token_usage":{"input_tokens":4,"output_tokens":2}}' > "$tmp/codex/sessions/2026/12/17/first.jsonl"
HOME="$tmp" CODEX_HOME="$tmp/codex" bash bin/cost-log.sh quality isolated "$(( $(date +%s) - 5 ))" codex gpt-x first
grep -q '"detail":"isolated".*"tok":6}' "$tmp/state/costs.jsonl" || exit 1

# scanner switched off on the panel: refill scans nothing; "Run now" still does
make_conf always "SCANNER_CMD='touch $tmp/scanned'; SCANNER_MODEL=m; SCANNER_ROTATION=bugs" 3
mkdir -p "$tmp/stub"; printf '#!/bin/sh\nexit 0\n' >"$tmp/stub/gh"
command -v flock >/dev/null || printf '#!/bin/sh\nexit 0\n' >"$tmp/stub/flock"
command -v timeout >/dev/null || printf '#!/bin/sh\nshift 3; exec "$@"\n' >"$tmp/stub/timeout"
chmod +x "$tmp"/stub/*; touch "$tmp/state/scanner.off"
PATH="$tmp/stub:$PATH" bash bin/refill.sh >"$tmp/refill.out" 2>&1 </dev/null || { tail -20 "$tmp/refill.out"; echo "FAIL scanner off: refill errored"; exit 1; }
[ ! -f "$tmp/scanned" ] && grep -q "^[0-9]* off " "$tmp/state/refill-last" || { echo "FAIL scanner off: a scan ran"; exit 1; }
touch "$tmp/state/refill-force"
PATH="$tmp/stub:$PATH" bash bin/refill.sh >"$tmp/refill.out" 2>&1 </dev/null || true
[ -f "$tmp/scanned" ] || { tail -20 "$tmp/refill.out"; echo "FAIL scanner off: Run now did not scan"; exit 1; }
rm -f "$tmp/state/scanner.off"
echo "ok   scanner switch"

# Exercise the actual runner in a disposable home. No remote, credentials or agents.
(
  make_conf always 'BASE_BRANCH=dev
QUALITY_ENABLED=true
QUALITY_TZ=Asia/Riyadh
QUALITY_HOUR=0
QUALITY_MODEL=fixture
QUALITY_CATCHUP_AFTER_PASS=true
QUALITY_PIPELINE_DOC=quality.md
QUALITY_PROMPT_EXTRA=site.md
QUALITY_CMD="bash $ISSUE_PILOT_HOME/agent"' 3
  mkdir -p "$tmp/tools"
  export PATH="$tmp/tools:$PATH"
  # The macOS test host has no util-linux flock. Serialize via the test process.
  printf '#!/bin/sh\nexit 0\n' > "$tmp/tools/flock"
  cat > "$tmp/tools/git" <<'STUB'
#!/bin/sh
case "$3" in
  fetch) test ! -e fail-fetch ;;
  show) if [ -e old ]; then echo legacy; else echo '<!-- issue-pilot: private-review-v1 -->'; fi ;;
  *) exit 1 ;;
esac
STUB
  cat > "$tmp/tools/gh" <<'STUB'
#!/bin/sh
echo "$1 $2" >> calls
STUB
  chmod +x "$tmp/tools/"*
  cat > "$tmp/agent" <<'STUB'
echo private-sentinel >&2
echo "$QUALITY_BRANCH" >> launched
case "$(cat result)" in
  fail) exit 1 ;;
  empty) exit 0 ;;
  blocked) echo BLOCKED > "$QUALITY_REPORT" ;;
  ok) echo 'NOTHING LEFT' > "$QUALITY_REPORT" ;;
esac
STUB
  cat > "$tmp/site.md" <<'SITE'
- Step 1 cheap filter (Jev): obsolete
  private-sentinel
- Step 6 (republish): keep this step
SITE
  q="$tmp/state/quality"
  rm -f "$q/day"
  touch "$tmp/fail-fetch"
  if bash bin/quality.sh tick; then exit 1; fi
  test ! -e "$q/day" && test ! -e "$tmp/launched" || exit 1
  rm "$tmp/fail-fetch"
  echo fail > "$tmp/result"
  bash bin/quality.sh tick
  bash bin/quality.sh tick
  test "$(wc -l < "$tmp/launched")" -eq 1
  grep -q 'agent exited non-zero' "$q/last"
  today=$(TZ=Asia/Riyadh date +%F)
  echo 'old report' > "$q/report-$today.md"
  echo empty > "$tmp/result"
  bash bin/quality.sh --now
  grep -q 'no report' "$q/last"
  echo blocked > "$tmp/result"
  bash bin/quality.sh --now
  grep -q 'blocked' "$q/last"
  test ! -e "$q/read-last"
  echo ok > "$tmp/result"
  bash bin/quality.sh --now
  grep -q 'finished, nothing left' "$q/read-last"
  test "$(wc -l < "$tmp/launched")" -eq 5
  test ! -e "$q/active"
  grep -q 'keep this step' "$tmp/state/prompts/quality.sent.md"
  grep -q 'dashboard decision cards' "$tmp/state/prompts/quality-read.sent.md"
  grep -q 'masked fields to Jev through OpenRouter' "$tmp/state/prompts/quality.sent.md"
  if grep -Eiq 'private-sentinel|jev-ask|findings.md' "$tmp/state/prompts/"*.md "$q/quality.log"; then exit 1; fi
  if grep -q '^issue ' "$tmp/calls"; then exit 1; fi
  # Before the product PR merges, a site bundle supplies the private document.
  # A missing component blocks launch. A merged document wins even with a stale bundle.
  bundle="$tmp/runner/quality-bootstrap"
  mkdir -p "$tmp/runner/bin" "$tmp/runner/examples" "$bundle"
  cp bin/{quality,lib,cost-log}.sh "$tmp/runner/bin"
  cp examples/quality*.md "$tmp/runner/examples"
  echo '<!-- issue-pilot: private-review-v1 -->' > "$bundle/QUALITY_PIPELINE_PROMPT.md"
  touch "$tmp/old"
  if bash "$tmp/runner/bin/quality.sh" --read; then exit 1; fi
  test "$(wc -l < "$tmp/launched")" -eq 5
  for module in inbox ledger redaction jev; do echo fixture > "$bundle/quality-$module.mjs"; done
  bash "$tmp/runner/bin/quality.sh" --read
  grep -Fq "$bundle/QUALITY_PIPELINE_PROMPT.md" "$tmp/state/prompts/quality-read.sent.md"
  rm "$tmp/old" "$bundle/quality-jev.mjs"
  bash "$tmp/runner/bin/quality.sh" --read
  grep -Fq 'quality.md' "$tmp/state/prompts/quality-read.sent.md"
  if grep -Fq "$bundle/" "$tmp/state/prompts/quality-read.sent.md"; then exit 1; fi
  echo 'Use Jev' > "$tmp/site.md"
  if bash bin/quality.sh --now; then exit 1; fi
  test "$(wc -l < "$tmp/launched")" -eq 7
  if [ -n "${QUALITY_TEST_QUEUE:-}" ]; then . tests/quality-drain.sh; fi
)
echo "ok   private quality runner, preflight recovery and catch-up"

. tests/quality-case.sh
. tests/marketing-quality.sh
echo "all checks passed"
