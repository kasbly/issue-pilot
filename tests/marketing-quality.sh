# Sourced by test.sh. The nightly marketing pass with a fake clock, git and agent: no
# remote, credentials or model. flock is real (or a stand-in with the same -n semantics),
# because waiting for the reply pass's lock is the point.
(
  mt="$tmp/mq"; fake="$mt/fake"; mkdir -p "$fake" "$mt/pkg"
  cp -R bin examples "$mt/pkg/"
  export ISSUE_PILOT_HOME="$mt/home" ISSUE_PILOT_CONF="$mt/home/issue-pilot.conf"
  r="$mt/home/state/quality" m="$mt/home/state/quality-marketing"
  if ! command -v flock >/dev/null; then
    printf '%s\n' '#!/usr/bin/env python3' 'import fcntl, sys' \
      'try: fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' 'except OSError: sys.exit(1)' >"$fake/flock"
  fi
  cat >"$fake/timeout" <<'SH'
#!/bin/sh
case "$1" in --kill-after=*) echo "$2" >"$MQ/limit"; shift ;; esac
shift; exec "$@"
SH
  cat >"$fake/date" <<'SH'
#!/bin/sh
case "$*" in '+%F %H %M %S') echo "2026-12-20 $CLOCK" ;; *) exec /bin/date "$@" ;; esac
SH
  cat >"$fake/git" <<'SH'
#!/bin/sh
case "$3" in fetch) ;; show) [ ! -e "$MQ/nodoc" ] && echo pipeline ;; *) exit 1 ;; esac
SH
  cat >"$fake/gh" <<'SH'
#!/bin/sh
echo "$*" >>"$MQ/gh"; case "$1 $2" in "pr list") echo https://example.test/pull/7 ;; esac
SH
  cat >"$fake/agent" <<'SH'
#!/bin/sh
echo "$QUALITY_PASS_MODE ${KASBLY_REVIEW_API_KEY:-nokey} $QUALITY_BRANCH" >>"$MQ/ran"
echo done >"$QUALITY_REPORT"
SH
  chmod +x "$fake"/*
  export PATH="$fake:$PATH" MQ="$mt" CLOCK
  no() { echo "FAIL marketing quality: $1"; exit 1; }
  setup() { # $1 = extra conf lines; a fresh site each time
    rm -rf "$mt/home" "$mt/ran" "$mt/gh" "$mt/limit" "$mt/nodoc" "$mt/pkg/quality-drain-v1"; mkdir -p "$r"
    cat >"$ISSUE_PILOT_CONF" <<EOF
GH_REPO=x/y; BASE_BRANCH=dev; QUALITY_TZ=Asia/Riyadh; QUALITY_ENABLED=true; QUALITY_HOUR=3
QUALITY_PRIVATE_REVIEW=true; QUALITY_MODEL=gpt-x; QUALITY_CMD=agent; QUALITY_ASSIGNEE=owner
QUALITY_MARKETING_ENABLED=true; QUALITY_MARKETING_WORKSPACE=shop; QUALITY_MARKETING_PIPELINE_DOC=docs/m.md
QUALITY_MARKETING_PASS_MODE=PR; QUALITY_MARKETING_EXPORT="KASBLY_REVIEW_API_KEY"; KASBLY_REVIEW_API_KEY=secret-value
${1:-}
EOF
  }
  window() { mkdir -p "$mt/pkg/quality-drain-v1"; echo x >"$mt/pkg/quality-drain-v1/quality-window.mjs"; }
  mq() { bash "$mt/pkg/bin/marketing-quality.sh" "$@" </dev/null >"$mt/out" 2>&1; }
  ran() { [ "$(cat "$mt/ran" 2>/dev/null)" = "$1" ]; }

  setup 'QUALITY_MARKETING_ENABLED=false'; CLOCK='08 00 00'; mq tick
  ran "" && [ ! -e "$m" ] && [ ! -e "$r/run.lock" ] || no "off must do nothing"

  # a site with the repair window and private review: wait for its summary, then run
  setup; window; echo 2026-12-20 >"$r/day"; echo 1 >"$r/window-2026-12-20.started"
  CLOCK='04 59 00'; mq tick; CLOCK='05 20 00'; mq tick
  ran "" && [ ! -e "$r/run.lock" ] || no "ran before the repair window wrote its summary"
  echo '{}' >"$r/window-2026-12-20.json"; mq tick
  ran "PR secret-value marketing-quality/2026-12-20" || no "should run after the window ($(cat "$mt/out"))"
  mq tick; [ "$(wc -l <"$mt/ran")" -eq 1 ] || no "ran twice in one night"
  grep -q ' https://example.test/pull/7 PR finished$' "$m/last" || no "PR not recorded"
  if grep -q '^issue' "$mt/gh"; then no "touched issues"; fi
  if grep -rq secret-value "$mt/home/state"; then no "a key reached the state files"; fi
  grep -q '^Mode: PR$' "$mt/home/state/prompts/quality-marketing.sent.md" &&
    grep -q '`shop` workspace' "$mt/home/state/prompts/quality-marketing.sent.md" || no "prompt not filled in"
  if grep -Eq '\$(QUALITY|GH|BASE|REPO)_' "$mt/home/state/prompts/quality-marketing.sent.md"; then no "a variable was left in the prompt"; fi
  [ "$(cat "$r/day")" = 2026-12-20 ] && [ ! -e "$r/last" ] && [ ! -e "$r/active" ] || no "changed the reply pass's state"

  # without the window: wait for today's reply pass, and never longer than the night
  setup; CLOCK='06 20 00'; mq tick; ran "" || no "ran before a due reply pass"
  CLOCK='07 20 00'; mq tick; ran "READ secret-value marketing-quality/2026-12-20" || no "after the night: READ, without waiting"

  # the reply pass holds its lock: wait, and leave the night unclaimed
  setup; echo 2026-12-20 >"$r/day"; CLOCK='06 20 00'
  exec 7>"$r/run.lock"; flock -n 7; mq tick; exec 7>&-
  ran "" && [ ! -e "$m/day" ] && grep -q 'reply pass is running' "$mt/out" || no "ran beside the reply pass"

  # never into the next reply slot
  setup; CLOCK='23 30 00'; mq tick; [ "$(cat "$mt/limit")" = 12000s ] || no "limit should end 10 minutes before 03:00"
  setup; CLOCK='02 40 00'; if mq --now; then no "--now started just before the reply pass"; fi
  ran "" || no "ran just before the reply pass"

  # a trial gets no key, publishes nothing and does not claim the night
  setup 'QUALITY_MARKETING_ENABLED=false'; CLOCK='12 00 00'; mq --trial || no "trial failed ($(cat "$mt/out"))"
  grep -q '^TRIAL nokey ' "$mt/ran" && [ ! -e "$m/day" ] && [ ! -e "$mt/gh" ] || no "trial: $(cat "$mt/ran")"

  # a missing document leaves the night open for the next hourly check
  setup; echo 2026-12-20 >"$r/day"; CLOCK='06 20 00'; touch "$mt/nodoc"
  if mq tick; then no "a missing document should fail"; fi
  [ ! -e "$m/day" ] || no "a failed preflight claimed the night"
  rm "$mt/nodoc"; mq tick; ran "PR secret-value marketing-quality/2026-12-20" || no "no retry after a failed preflight"
) || exit 1
echo "ok   marketing quality: after the reply pass, own state, keys, trial and time limit"
