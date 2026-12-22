# Sourced in the isolated test.sh runner with stub git and gh. Exercise the
# deployed interface against the real product CLI, with synthetic references.
bundle="$tmp/runner/quality-drain-v1"
mkdir -p "$bundle"
cp bin/quality-{drain,brief,window,sample}.sh "$tmp/runner/bin"
cp "$QUALITY_TEST_QUEUE" "$bundle/quality-night.mjs"
echo "$tmp/test.sqlite" > "$bundle/inbox.path"
echo '<!-- issue-pilot: quality-drain-v1 -->' > "$bundle/QUALITY_PIPELINE_PROMPT.md"
for module in inbox ledger redaction jev; do echo fixture > "$bundle/quality-$module.mjs"; done
cat > "$tmp/site.md" <<'SITE'
- Make your worktree
  First clear what an earlier pass left
  git worktree remove --force
- Use the private copy
SITE
cat > "$tmp/tools/gh" <<'STUB'
#!/bin/sh
test "$2" = list || exit 1
if [ -e closed ] && ! echo "$*" | grep -q part-2; then state=MERGED; else state=OPEN; fi
printf '[{"number":7,"state":"%s","url":"fixture","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","isCrossRepository":false}]\n' "$state"
STUB
cat > "$tmp/agent" <<'AGENT'
set -eu
echo "$QUALITY_BRANCH" >> batches
echo "fixture" > "$QUALITY_REPORT"
case "$(cat result)" in
  fail) exit 1 ;;
  empty) exit 0 ;;
  blank) echo ' ' > "$QUALITY_REPORT"; echo '{}' > "$QUALITY_RECEIPT"; exit 0 ;;
  bad) echo 'not JSON' > "$QUALITY_RECEIPT"; exit 0 ;;
esac
night() { node --no-warnings "$QUALITY_QUEUE" "$@" --day "$QUALITY_DAY" --db "$QUALITY_DB"; }
if ! night status | jq -e .sync; then
  node --no-warnings --input-type=module <<'JS'
import {DatabaseSync} from 'node:sqlite'
const db = new DatabaseSync(process.env.QUALITY_DB)
db.exec(`CREATE TABLE night_sync(day,workspace,decided);
 CREATE TABLE drafts(id,verdict,current,reviewed,outcome,created,signal);
 CREATE VIEW pending AS SELECT * FROM drafts;
 CREATE TABLE causes(id,priority);
 CREATE TABLE evidence(cause,draft);
 CREATE TABLE releases(cause,applied);`)
db.prepare('INSERT INTO night_sync VALUES(?,?,?)').run(process.env.QUALITY_DAY,'test',0)
JS
  jq -n '{B:[range(0;12)|tostring],C:[],D:[],E:["review"]}' | night collect
fi
id=$(night status | jq -r '.items[0].id')
case "$id" in
  null) row='[]' ;;
  E:*) row='[{"id":"E:review","result":"owner","proof":"card-7","reason":"business"}]' ;;
  B:0) if test "$(cat result)" = stall; then
      row='[{"id":"B:0","result":"retry","proof":"test"}]'
    else row='[{"id":"B:0","result":"covered","proof":"existing","passes":3}]'; fi ;;
  *) row=$(jq -cn --arg id "$id" '[{id:$id,result:"fixed",proof:"case",passes:3,regression:true,failedFirst:true,head:("a"*40)}]') ;;
esac
jq -n --argjson rows "$row" '{results:$rows,tests:4,jevUsd:0,evalUsd:null,final:true}' > "$QUALITY_RECEIPT"
AGENT
export CODEX_HOME="$tmp/codex" CLAUDE_CONFIG_DIR="$tmp/claude"
run_tick() { bash "$tmp/runner/bin/quality.sh" tick; }
rm -f "$q/day"
for result in fail empty blank bad stall; do
  echo "$result" > "$tmp/result"
  if run_tick; then test "$result" = stall; else test "$result" != stall; fi
  if [ "$result" = blank ]; then grep -q 'retry blank-report' "$q/last"; fi
  test -s "$q/open-slot"
  test ! -e "$q/active"
  n=$(wc -l < "$tmp/batches")
  run_tick
  test "$(wc -l < "$tmp/batches")" -eq "$n"
  echo "$today 0" > "$q/open-slot"
done
grep -q ' waiting$' "$q/last"
grep -q 'اختبار 1' "$q/morning-$today.md"
run_tick
test "$(wc -l < "$tmp/batches")" -eq 17
cat > "$bundle/probe.sh" <<'PROBE'
jq '.rows=[.ids[]|{id:.,family:("a"*32),version:("b"*32),knowledge:true,instruction:false,linked:false,question:false,tools:false,toolFailure:false,deliveryFailure:false,retrievalMiss:false,gap:false,comparison:false}]'
PROBE
grep -q 'عناصر مفتوحة 1' "$q/report-$today.md"
grep -q 'عناصر أُصلحت في طلب دمج 11' "$q/report-$today.md"
grep -q 'تحتاج قرار المالك 1' "$q/report-$today.md"
touch "$tmp/closed"
echo ok > "$tmp/result"
run_tick
test ! -e "$q/open-slot"
grep -q ' finished$' "$q/last"
grep -q 'عناصر مفتوحة 0' "$q/report-$today.md"
grep -q 'مغطاة باختبار ناجح 1' "$q/report-$today.md"
grep -q 'part-2' "$tmp/batches"
grep -Fq 'Use the private copy' "$tmp/state/prompts/quality.sent.md"
if grep -Fq 'worktree remove' "$tmp/state/prompts/quality.sent.md"; then exit 1; fi
run_tick
test "$(wc -l < "$tmp/batches")" -eq 18
echo "ok   real queue, worker failures, 11 fixes, owner decision, stall, backoff and resume"

pilot="$tmp/runner/quality-workspaces-v1"
mkdir "$pilot"
cp bin/quality-workspaces.sh "$tmp/runner/bin"
echo 'QUALITY_TZ=Asia/Riyadh' >> "$tmp/issue-pilot.conf"
echo workspace > "$pilot/WORKSPACE_QUALITY.md"
echo workspace > "$pilot/quality-workspace.mjs"
screen="$tmp/runner/quality-screen-v4"
mkdir "$screen"
for file in QUALITY_PIPELINE_PROMPT.md WORKSPACE_QUALITY.md; do
  echo '<!-- issue-pilot: quality-screen-v4 -->' > "$screen/$file"
done
for module in inbox ledger redaction jev draft-review workspace local-sql second second-controls quantities astra-session probe reviews review-gate trial change reproduce sample; do echo fixture > "$screen/quality-$module.mjs"; done
echo '[]' > "$screen/quality-workspaces.json"
echo 'Trial $QUALITY_WORKSPACE $QUALITY_TENANT_ID $QUALITY_WORKSPACE_TOOLS' > "$pilot/site.md"
cat > "$pilot/quality-workspaces.json" <<'JSON'
[{"slug":"main","id":"root","mode":"pack"},
 {"slug":"sample","id":"sampleid","mode":"workspace","start":"2020-01-01","until":"2090-01-01"},
 {"slug":"expired","id":"old","mode":"workspace","start":"2020-01-01","until":"2020-01-08"},
 {"slug":"future","id":"later","mode":"workspace","start":"2090-01-01","until":"2090-01-08"}]
JSON
rm "$tmp/closed" "$q/day" "$tmp/test.sqlite"
: > "$tmp/batches"
sed -i.bak "s/process.env.QUALITY_DAY,'test'/process.env.QUALITY_DAY,process.env.QUALITY_WORKSPACE||'test'/" "$tmp/agent"
run_tick
test "$(wc -l < "$tmp/batches")" -eq 26
sed -n '1p' "$tmp/batches" | grep -Eq '^quality/[0-9]'
sed -n '2p' "$tmp/batches" | grep -q '^quality/sample-'
test ! -e "$q/active"
test ! -e "$q/workspaces/expired" && test ! -e "$q/workspaces/future"
grep -q ' finished$' "$q/workspaces/sample/last"
grep -q '^## sample$' "$q/morning-$today.md"
if grep -Eq 'expired|future' "$q/morning-$today.md"; then exit 1; fi
grep -q 'Trial sample sampleid' "$tmp/state/prompts/quality-sample.sent.md"
grep -Fq "Trial sample sampleid $screen" "$tmp/state/prompts/quality-sample.sent.md"
grep -Fq "Use only the pinned inbox in $screen" "$tmp/state/prompts/quality.sent.md"
grep -Fq 'This includes second review' "$tmp/state/prompts/quality.sent.md"
grep -Fq 'This includes second review' "$tmp/state/prompts/quality-sample.sent.md"
grep -Fq 'Complete reproduction planning' "$tmp/state/prompts/quality.sent.md"
grep -Fq 'Complete reproduction planning' "$tmp/state/prompts/quality-sample.sent.md"
grep -Fq 'blind negative control' "$tmp/state/prompts/quality-sample.sent.md"
(
  cd "$tmp"
  export QUALITY_SAMPLE_CHECK="$tmp/check.mjs" QUALITY_DAY=day QUALITY_DB=fixture QUALITY_ASTRA_REVISION=rev
  cat > check.mjs <<'JS'
import fs from 'node:fs';
const { astra }=JSON.parse(fs.readFileSync(0));
const more=astra.length===3 && process.env.MIXED;
console.log(JSON.stringify({action:more?'extend':'intermittent',additional:more?2:0}));
JS
  cat > trial <<'CMD'
echo trial >> attempts
printf '%064x\n' "$(wc -l <attempts)"
CMD
  sample() { bash runner/bin/quality-sample.sh fixture bash trial; }
  sample | jq -e '.astra|length==3' >/dev/null
  MIXED=1 sample | jq -e '.action=="intermittent" and (.astra|length)==5' >/dev/null
  if QUALITY_SAMPLE_END=1 sample >/dev/null 2>&1; then exit 1; fi
  test "$(wc -l <attempts)" -eq 8
  if bash runner/bin/quality-sample.sh fixture printf '%064x\n' 1 >/dev/null 2>&1; then exit 1; fi
)
echo 'ok   bounded follow-up, duplicate proofs and checkpoint'
rm -r "$screen"
if grep -q 'Use the private copy' "$tmp/state/prompts/quality-sample.sent.md"; then exit 1; fi
test -s "$tmp/sample.sqlite"
run_tick
test "$(wc -l < "$tmp/batches")" -eq 26
echo "ok   isolated slots, rotation, private prompts and trial expiry"
if [ -n "${QUALITY_TEST_WINDOW:-}" ]; then . tests/quality-window.sh; fi
