#!/usr/bin/env bash
# Evaluation-only. No general site settings, caller-supplied URLs or pack suite.
set -euo pipefail
set +x
umask 077
slug=$1 tenant=$2 test_name=$3
case "${4:-}" in ''|--queue) ;; *) exit 1 ;; esac
pilot=$(cd "$(dirname "$0")" && pwd)
day=$(TZ=Asia/Riyadh date +%F)
jq -e --arg slug "$slug" --arg id "$tenant" --arg day "$day" '
  [.[]|select(.mode=="workspace" and .slug==$slug and .id==$id and .start<=$day and $day<.until)]|length==1
' "$pilot/quality-workspaces.json" >/dev/null
[[ "$slug" =~ ^[a-z][a-z0-9-]*$ && "$test_name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || exit 1
[[ "$(pwd -P)" == /data/quality-eval/worktrees/quality/"$slug"-*/packages/ai ]] || exit 1
[ ../../.env -ef /data/quality-eval/kasbly.env ] || exit 1
[[ "${QUALITY_DAY:-}" = "$day" && "${QUALITY_ASTRA_REVISION:-}" =~ ^[a-f0-9]{64}$ ]] || exit 1
ledger="promptfoo/output/quality-pipeline/inbox/$slug.sqlite"
[[ "${QUALITY_DB:-}" = */"$slug.sqlite" && "$QUALITY_DB" -ef "$ledger" ]] || exit 1
[ -s "$pilot/quality-case-proof.mjs" ] && [ -s promptfoo/assertions/astra.cjs ] || exit 1
export KASBLY_EVAL_TENANT_ID="$tenant"
cli="node_modules/promptfoo/$(jq -er '.bin.promptfoo' node_modules/promptfoo/package.json)"
[ -s "$cli" ] || exit 1
export BACKGROUND_JOBS_DISABLED=true PROMPTFOO_DISABLE_TELEMETRY=1
export PROMPTFOO_CONFIG_DIR=/data/quality-eval/promptfoo-home-"$slug"
unset KASBLY_EVAL_API_TOKEN KASBLY_EVAL_DRY_RUN KASBLY_EVAL_PRESERVE_CONVERSATIONS KASBLY_REVIEW_API_KEY
export KASBLY_EVAL_API_URL=http://127.0.0.1:3003/api KASBLY_EVAL_CONVERSATION_MODE=api KASBLY_EVAL_RUNS=1
root="promptfoo/tests/$slug/conversation"
output="promptfoo/output/quality-pipeline/runs/$slug"
mkdir -p "$output"
run=$(mktemp -d "$output/$day.XXXXXXXX")
config=$(mktemp .quality-case.XXXXXXXX.json)
cleanup() {
  rm -f "$config"
  (cd ../.. && scripts/eval-api.sh stop 3003) >/dev/null 2>&1 || true
}
trap cleanup EXIT
(cd ../.. && scripts/eval-api.sh stop 3003 && scripts/eval-api.sh start 3003) >/dev/null 2>&1
files=("$root"/*.yaml)
if [ "$test_name" != suite ]; then files=("$root/$test_name.yaml"); fi
echo '{}' >"$run/summary.json"
echo '{}' >"$run/astra.meta"
incomplete='[]'
for file in "${files[@]}"; do
  name=$(basename "$file" .yaml)
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ && -f "$file" && ! -L "$file" ]] || exit 1
  jq -n --arg file "$file" '{
    prompts:["{{scenario_id}}"],
    defaultTest:{assert:[{type:"javascript",metric:"astraReview",value:"file://promptfoo/assertions/astra.cjs"}]},
    providers:[{id:"file://promptfoo/providers/kasbly-conversation-scenario.cjs",config:{mode:"api",runs:1,requestTimeoutMs:180000}}],
    tests:[$file]
  }' > "$config"
  KASBLY_EVAL_SUPER_ADMIN_TOKEN=$(/data/quality-eval/mint-eval-token.sh "$tenant" 2>/dev/null)
  [ -n "$KASBLY_EVAL_SUPER_ADMIN_TOKEN" ] || exit 1
  export KASBLY_EVAL_SUPER_ADMIN_TOKEN
  result="$run/$name.json"
  rc=0
  node --env-file=../../.env "$cli" eval --config "$config" --output "$result" --no-cache -j 1 --no-progress-bar >/dev/null 2>&1 || rc=$?
  unset KASBLY_EVAL_SUPER_ADMIN_TOKEN
  [ "$rc" = 0 ] || [ "$rc" = 100 ] || exit 1
  if ! proof=$(node --no-warnings "$pilot/quality-case-proof.mjs" "$result" "$slug" "$tenant" "$name"); then
    # Isolate missing grades. Never publish a partial result or let a private
    # trial pass on a subset. Other scheduled scenarios remain independent.
    [[ "${4:-}" = --queue && "$test_name" = suite && -f "$result" ]] || exit 1
    mv "$result" "$run/$name.incomplete"
    incomplete=$(jq -c --arg name "$name" '.+[$name]' <<<"$incomplete")
    continue
  fi
  jq -ce --arg name "$name" --argjson proof "$proof" '.[$name]=$proof' "$run/astra.meta" >"$run/next"
  mv "$run/next" "$run/astra.meta"
  # Only actual assertion failures can serve as a failing baseline.
  ok=$(jq -er --arg id "$slug-$name" '
    .results.results | if length==1 and .[0].vars.scenario_id==$id and
      (.[0].success|type=="boolean") and (.[0].success or .[0].failureReason==1) and
      (.[0].gradingResult.componentResults|length>0) and
      (all(.[0].gradingResult.componentResults[]; ((.reason // "")|test("Custom function threw error|Assertion aggregation error|Scoring function error";"i")|not))) and
      (.[0].response.output|fromjson|(.runs|length)>0 and .summary.errors==[])
      then (.[0].success|tostring) else error("incomplete scenario") end' "$result" 2>/dev/null)
  jq -c --arg name "$name" --argjson ok "$ok" '.[$name]=$ok' "$run/summary.json" >"$run/next"
  mv "$run/next" "$run/summary.json"
done
# Exactly one complete JSON object per invocation, including a failing suite.
summary=$(jq -ce 'select(type=="object" and length>0 and all(.[];type=="boolean"))' "$run/summary.json")
# A private trial calls the same helper without --queue. Only a completed
# scheduled check publishes its immutable identity to the local outbox.
if [ "${4:-}" = --queue ]; then
  summary=$(jq -cn --argjson summary "$summary" --slurpfile reviews "$run/astra.meta" --argjson incomplete "$incomplete" \
    '{summary:$summary,astra:$reviews[0],revision:env.QUALITY_ASTRA_REVISION,incomplete:$incomplete}')
  if [ -n "${QUALITY_RECEIPT:-}" ]; then
    basename "$(dirname "$QUALITY_RECEIPT")" >"$run/batch"
  fi
  jq -n --arg workspace "$slug" --arg tenantId "$tenant" --arg runAt "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{workspace:$workspace,tenantId:$tenantId,runAt:$runAt}' >"$run/target.tmp"
  mv "$run/target.tmp" "$run/review-target.json"
else
  # A policy question or an inconclusive review is never a trial baseline.
  jq -e 'all(.[]; .verdict=="pass" or .verdict=="fail")' "$run/astra.meta" >/dev/null
fi
printf '%s\n' "$summary"
