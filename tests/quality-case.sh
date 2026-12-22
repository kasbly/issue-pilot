# Exercise the real workspace entrypoint against a synthetic evaluation tree.
(
  set -euo pipefail
  base="$(cd "$tmp" && pwd -P)/cases"
  work="$base/worktrees/quality/sample-test"
  mkdir -p "$work/packages/ai/node_modules/promptfoo" "$work/scripts"
  sed -e "s|/data/quality-eval|$base|g" -e 's|/[a-z][a-z]*\.env |/fixture.env |g' bin/quality-case.sh >"$base/quality-case.sh"
  echo '[{"mode":"workspace","slug":"sample","id":"root","start":"2000","until":"3000"}]' >"$base/quality-workspaces.json"
  touch "$base/fixture.env"
  ln -s "$base/fixture.env" "$work/.env"
  printf '#!/bin/sh\nexit 0\n' >"$work/scripts/eval-api.sh"
  printf '#!/bin/sh\necho synthetic\n' >"$base/mint-eval-token.sh"
  cd "$work/packages/ai"
  mkdir -p promptfoo/tests/sample/conversation promptfoo/assertions promptfoo/output/quality-pipeline/inbox
  export QUALITY_DB="$PWD/promptfoo/output/quality-pipeline/inbox/sample.sqlite"
  export QUALITY_DAY=$(TZ=Asia/Riyadh date +%F)
  export QUALITY_ASTRA_REVISION=$(printf '%064d' 1)
  touch "$QUALITY_DB"
  echo synthetic >promptfoo/assertions/astra.cjs
  echo '{"bin":{"promptfoo":"mock.cjs"}}' >node_modules/promptfoo/package.json
  touch promptfoo/tests/sample/conversation/{first,second}.yaml
  cat >node_modules/promptfoo/mock.cjs <<'STUB'
const fs=require('node:fs')
const assertion=JSON.parse(fs.readFileSync(process.argv[4])).defaultTest.assert[0]
if(assertion.metric!=='astraReview'||!fs.existsSync(assertion.value.slice(7))) process.exit(2)
const file=process.argv[6], name=require('node:path').basename(file,'.json')
fs.writeFileSync(file,JSON.stringify({results:{results:[{vars:{scenario_id:'sample-'+name},success:name==='first',failureReason:1,gradingResult:{componentResults:[{assertion}]},response:{output:JSON.stringify({runs:[{}],summary:{errors:[]}})}}]}}))
STUB
  cat >"$base/quality-case-proof.mjs" <<'STUB'
if(process.env.INCOMPLETE===process.argv[5]) process.exit(1)
console.log(JSON.stringify({id:'proof',verdict:process.argv[5]==='first'?'pass':'fail',turns:1,tokens:5}))
STUB
  chmod +x "$work/scripts/eval-api.sh" "$base/mint-eval-token.sh"
  export QUALITY_RECEIPT="$tmp/one/receipt.json"
  output=$(bash "$base/quality-case.sh" sample root suite --queue)
  jq -e '.summary=={"first":true,"second":false} and .astra.first.tokens==5 and .astra.second.verdict=="fail"' <<<"$output" >/dev/null
  runs=promptfoo/output/quality-pipeline/runs/sample
  test "$(cat "$runs"/*/batch)" = one
  test "$(bash "$base/quality-case.sh" sample root first)" = '{"first":true}'
  if QUALITY_ASTRA_REVISION=bad bash "$base/quality-case.sh" sample root first --queue; then exit 1; fi
  if INCOMPLETE=first bash "$base/quality-case.sh" sample root first --queue; then exit 1; fi
  test "$(find "$runs" -name review-target.json | wc -l | tr -d ' ')" = 1
  test "$(find "$runs" -name batch | wc -l | tr -d ' ')" = 1
  output=$(INCOMPLETE=first bash "$base/quality-case.sh" sample root suite --queue)
  jq -e '.summary=={"second":false} and .incomplete==["first"] and (.astra|keys)==["second"]' <<<"$output" >/dev/null
  test "$(find "$runs" -name first.incomplete | wc -l | tr -d ' ')" = 1
  if INCOMPLETE=second bash "$base/quality-case.sh" sample root suite; then exit 1; fi
)
echo "ok   compact workspace results, scheduled batch and trial isolation"
