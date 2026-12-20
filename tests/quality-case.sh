# Exercise the real workspace entrypoint against a synthetic evaluation tree.
(
  set -euo pipefail
  base="$(cd "$tmp" && pwd -P)/cases"
  work="$base/worktrees/quality/sample-test"
  mkdir -p "$work/packages/ai/node_modules/.bin" "$work/scripts"
  sed -e "s|/data/quality-eval|$base|g" -e 's|/[a-z][a-z]*\.env |/fixture.env |g' bin/quality-case.sh >"$base/quality-case.sh"
  echo '[{"mode":"workspace","slug":"sample","id":"root","start":"2000","until":"3000"}]' >"$base/quality-workspaces.json"
  touch "$base/fixture.env"
  ln -s "$base/fixture.env" "$work/.env"
  printf '#!/bin/sh\nexit 0\n' >"$work/scripts/eval-api.sh"
  printf '#!/bin/sh\necho synthetic\n' >"$base/mint-eval-token.sh"
  cd "$work/packages/ai"
  mkdir -p promptfoo/tests/sample/conversation
  touch promptfoo/tests/sample/conversation/{first,second}.yaml
  cat >node_modules/.bin/promptfoo <<'STUB'
#!/bin/bash
name=$(basename "$5" .json)
jq -n --arg name "$name" '{results:{results:[{vars:{scenario_id:("sample-"+$name)},success:($name=="first"),failureReason:1,gradingResult:{componentResults:[{}]},response:{output:({runs:[{}],summary:{errors:[]}}|tojson)}}]}}' >"$5"
STUB
  chmod +x "$work/scripts/eval-api.sh" "$base/mint-eval-token.sh" node_modules/.bin/promptfoo
  export QUALITY_RECEIPT="$tmp/one/receipt.json"
  output=$(bash "$base/quality-case.sh" sample root suite --queue)
  test "$output" = '{"first":true,"second":false}'
  runs=promptfoo/output/quality-pipeline/runs/sample
  test "$(cat "$runs"/*/batch)" = one
  test "$(bash "$base/quality-case.sh" sample root first)" = '{"first":true}'
  test "$(find "$runs" -name review-target.json | wc -l | tr -d ' ')" = 1
  test "$(find "$runs" -name batch | wc -l | tr -d ' ')" = 1
)
echo "ok   compact workspace results, scheduled batch and trial isolation"
