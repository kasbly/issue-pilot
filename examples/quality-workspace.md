SITE FOR THIS WORKSPACE ONLY
Your scope is the active root $QUALITY_WORKSPACE with ID $QUALITY_TENANT_ID.
Use the assigned daily worktree under /data/quality-eval/worktrees/$QUALITY_BRANCH.
Link the evaluation environment into that worktree as .env without reading or
copying it. The target is /data/quality-eval/kasbly.env. Stop on an unexpected
existing file. Link packages/ai/promptfoo/output to /data/quality-eval/promptfoo/output
without replacing existing data. Keep jobs disabled. The private API helper on
port 3003 uses only the evaluation bot. Never use pack credentials, other users,
the shared publishing path or production access. Install with pnpm install
--frozen-lockfile --prefer-offline and run scripts/eval-api.sh build before
scenario checks. Do not stop any other API. Never open private results or logs.
From packages/ai define
quality_inbox() { node --env-file=../../.env --import tsx "$QUALITY_WORKSPACE_TOOLS/quality-inbox.mjs" --tenant "$QUALITY_WORKSPACE" "$@"; }
quality_cases() { /opt/issue-pilot/quality-workspaces-v1/quality-case.sh "$QUALITY_WORKSPACE" "$QUALITY_TENANT_ID" "$1"; }
Run quality_inbox profile before either helper. Never use another workspace's
result publishing credentials. There is no authorized production publisher in
this workspace lane. Preserve review results privately and record a publish
retry for pending dashboard publications. Never claim a card was published.
