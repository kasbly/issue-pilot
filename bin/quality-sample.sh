#!/usr/bin/env bash
# Run in the unprivileged evaluation worktree. The caller's one-case command
# must emit only a receipt digest. Votes and reply text never cross this pipe.
set -euo pipefail
umask 077
: "${QUALITY_DB:?}" "${QUALITY_DAY:?}" "${QUALITY_ASTRA_REVISION:?}" "${QUALITY_SAMPLE_CHECK:?}"
test "$#" -ge 2
test_name=$1
shift
[[ "$test_name" =~ ^[a-zA-Z0-9_-]{1,150}$ ]]
ids='[]'
for ((i=1; i<=5; i++)); do
  if [[ -n "${QUALITY_SAMPLE_END:-}" ]] && (( $(date +%s) >= QUALITY_SAMPLE_END )); then
    echo "Checkpoint reached. Keep sample open." >&2
    exit 1
  fi
  id=$("$@")
  [[ "$id" =~ ^[a-f0-9]{64}$ ]] || exit 1
  ids=$(jq -ce --arg id "$id" 'if index($id) then error("duplicate") else .+[$id] end' <<<"$ids")
  if ((i==3 || i==5)); then
    result=$(jq -cn --arg test "$test_name" --argjson astra "$ids" '{test:$test, astra:$astra}' |
      node --no-warnings "$QUALITY_SAMPLE_CHECK")
    if ((i==3)) && jq -e '.action=="extend" and .additional==2' <<<"$result" >/dev/null; then
      continue
    fi
    jq -ce --argjson astra "$ids" 'select(.additional==0 and (.action=="reproduced" or .action=="intermittent" or .action=="not-reproduced")) | {action,astra:$astra}' <<<"$result"
    exit 0
  fi
done
