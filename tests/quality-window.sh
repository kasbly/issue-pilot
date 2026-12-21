# Run inside tests/quality-drain.sh with a private synthetic CLI and a fake clock.
cp "$QUALITY_TEST_WINDOW" "$bundle/quality-window.mjs"
echo "Fixture checkpoint" >"$bundle/QUALITY_WINDOW.md"
echo 'QUALITY_HOUR=3' >>"$tmp/issue-pilot.conf"
echo 'NOTIFY_CMD=' >>"$tmp/issue-pilot.conf"
export WINDOW_DATE WINDOW_EPOCH WINDOW_TIMEOUT
WINDOW_DATE=$(command -v date)
WINDOW_TIMEOUT=$(command -v timeout)
WINDOW_EPOCH=$(TZ=Asia/Riyadh date -d "$today 03:00" +%s)
cat > "$tmp/tools/date" <<'SH'
#!/bin/sh
if [ "$1" = -d ]; then exec "$WINDOW_DATE" "$@"; fi
exec "$WINDOW_DATE" -d "@$((WINDOW_EPOCH+OFFSET))" "$@"
SH
cat > "$tmp/tools/timeout" <<'SH'
#!/bin/sh
if [ "$1" = '--kill-after=10s' ]; then
  echo "$2" >> durations
  if [ "$4" = -c ] && [ "${STALL:-}" = yes ] && [ -z "${QUALITY_WORKSPACE:-}" ]; then
    shift 2
    exec "$WINDOW_TIMEOUT" --kill-after=1s 3s "$@"
  fi
fi
exec "$WINDOW_TIMEOUT" "$@"
SH
chmod +x "$tmp/tools/date" "$tmp/tools/timeout"
cat > "$tmp/agent" <<'SH'
set -eu
slug=${QUALITY_WORKSPACE:-test}
echo "$slug" >> started
touch "running-$slug"
for i in $(seq 1 50); do
  if [ -e running-test ] && [ -e running-sample ]; then break; fi
  sleep 0.1
done
test -e running-test && test -e running-sample
grep -Fq '04:55' <<< "$QUALITY_PROMPT"
grep -Fq '05:00' <<< "$QUALITY_PROMPT"
if [ "$slug" = test ] && [ "${STALL:-}" = yes ]; then sleep 45; exit 1; fi
night() { node --no-warnings "$QUALITY_QUEUE" "$@" --day "$QUALITY_DAY" --db "$QUALITY_DB"; }
node --no-warnings --input-type=module <<'JS'
import { DatabaseSync } from 'node:sqlite'
const db=new DatabaseSync(process.env.QUALITY_DB)
db.exec(`CREATE TABLE night_sync(day,workspace,decided);
 CREATE TABLE drafts(id,verdict,current,reviewed,outcome,created,signal);
 CREATE VIEW pending AS SELECT * FROM drafts;
 CREATE TABLE causes(id,priority);
 CREATE TABLE evidence(cause,draft);
 CREATE TABLE releases(cause,applied);`)
db.prepare('INSERT INTO night_sync VALUES(?,?,?)').run(process.env.QUALITY_DAY,process.env.QUALITY_WORKSPACE||'test',0)
JS
echo '{"B":["item"],"C":[],"D":[],"E":[]}' | night collect
if [ "$slug" = test ]; then
  node --no-warnings "$(dirname "$QUALITY_QUEUE")/quality-window.mjs" confirm --day "$QUALITY_DAY" --db "$QUALITY_DB" --workspace "$slug" --id B:item --test synthetic --failed 1
fi
echo ok >"$QUALITY_REPORT"
echo '{"final":false,"tests":0,"jevUsd":0,"evalUsd":0,"results":[{"id":"B:item","result":"retry","proof":"test"}]}' >"$QUALITY_RECEIPT"
SH
for STALL in no yes; do
  export STALL OFFSET
  mv "$q" "$q.before-$STALL"
  echo "$tmp/test.sqlite" > "$bundle/inbox.path"
  mv "$tmp/test.sqlite" "$tmp/old-main-$STALL"
  mv "$tmp/sample.sqlite" "$tmp/old-sample-$STALL"
  : > "$tmp/started"; : > "$tmp/durations"
  rm -f "$tmp/running-test" "$tmp/running-sample"
  OFFSET=-1; run_tick
  test ! -s "$tmp/started"
  OFFSET=6601; run_tick
  test ! -s "$tmp/started"
  test ! -s "$tmp/durations"
  OFFSET=6600
  if run_tick; then test "$STALL" = no; else test "$STALL" = yes; fi
  test "$(wc -l < "$tmp/started")" -eq 2
  test "$(grep -c '^560s$' "$tmp/durations")" -eq 2
  test "$(grep -c '^510s$' "$tmp/durations")" -eq 2
  test ! -e "$q/active"
  grep -q ' waiting$' "$q/workspaces/sample/last"
  OFFSET=6601; run_tick
  test "$(wc -l < "$tmp/started")" -eq 2
  test -s "$q/window-$today.json"
  OFFSET=7200; run_tick
  jq -e '.workspaces.sample.confirmed==0' "$q/window-$today.json" >/dev/null
  if [ "$STALL" = no ]; then
    jq -e '.workspaces.test.confirmed==1' "$q/window-$today.json" >/dev/null
  else
    grep -q 'retry agent' "$q/last"
  fi
  OFFSET=25200; run_tick
  test "$(wc -l < "$tmp/started")" -eq 2
done
echo "ok   parallel barrier, fixed deadline, independent timeouts, confirmed-only alert, no late resumes"
