#!/usr/bin/env bash
# USAGE_CMD wrapper: prints "<pct_of_weekly_quota_used> <seconds_until_reset>" from
# Claude Code's own OAuth usage endpoint — the exact numbers the /usage screen shows,
# no calibration needed. Reads the access token of whatever account's credentials
# file is given (default: this user's). The token is refreshed whenever Claude Code
# runs, which batch sessions do constantly; on a stale token this exits non-zero and
# the pacer simply skips a tick.
. "$(dirname "$0")/lib.sh"

CREDS="${CLAUDE_CREDENTIALS:-$HOME/.claude/.credentials.json}"
tok=$(jq -r '.claudeAiOauth.accessToken // empty' "$CREDS" 2>/dev/null)
[ -n "$tok" ] || { echo "usage-claude: no access token in $CREDS" >&2; exit 1; }

fetch_usage() {
  tok=$(jq -r '.claudeAiOauth.accessToken // empty' "$CREDS" 2>/dev/null)
  [ -n "$tok" ] || return 1
  curl -sf --max-time 30 https://api.anthropic.com/api/oauth/usage \
    -H "Authorization: Bearer $tok" -H "anthropic-beta: oauth-2025-04-20"
}

if ! resp=$(fetch_usage); then
  # idle accounts stop refreshing their access token; a minimal session refreshes it
  # through the official path, then retry once
  echo "usage-claude: token stale for $CREDS — pinging to refresh" >&2
  # without the long-lived token: this ping exists to refresh the LOGIN, which the token would bypass
  env -u CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR="$(dirname "$CREDS")" timeout 90 claude -p "Reply with exactly: OK" --effort low >/dev/null 2>&1 || true
  resp=$(fetch_usage) || { echo "usage-claude: still failing after refresh" >&2; exit 1; }
fi
pct=$(jq -r '.seven_day.utilization // empty' <<<"$resp")
resets=$(jq -r '.seven_day.resets_at // empty' <<<"$resp")
# a fresh window reports utilization 0 with resets_at null (nothing used yet):
# that is "a whole week of headroom", not a malformed response
[ -n "$pct" ] && [ -z "$resets" ] && resets=$(date -u -d "@$(( $(date +%s) + 604800 ))" +%FT%TZ)
[ -n "$pct" ] && [ -n "$resets" ] || { echo "usage-claude: unexpected response shape" >&2; exit 1; }

secs=$(( $(date -d "$resets" +%s) - $(date +%s) ))
[ "$secs" -gt 0 ] || secs=0

# Included credit: a dollar bucket that covers the account once its plan windows
# are spent. Its key is an opaque promo name, so match the shape, not the name.
# Persisted so the pacer, the account picker and the panel can read it.
cf="$STATE_DIR/credit-$(basename "$(dirname "$CREDS")" | sed 's/^\.//').json"
credit=$(jq -c '[to_entries[] | .value | objects | select(has("limit_dollars") and .limit_dollars != null)] | first // empty
  | {limit: .limit_dollars, used: (.used_dollars // 0), remaining: (.remaining_dollars // 0), expires: (.resets_at // null)}' <<<"$resp" 2>/dev/null || true)
if [ -n "$credit" ]; then
  exp=$(jq -r '.expires // empty' <<<"$credit"); exp_s=0; [ -n "$exp" ] && exp_s=$(date -d "$exp" +%s 2>/dev/null || echo 0)
  jq -c --argjson e "$exp_s" 'del(.expires) + {expires_at: (if $e == 0 then null else $e end)}' <<<"$credit" >"$cf"
else
  rm -f "$cf"
fi

# optional trailing pair: the 5-hour session window (pace.sh throttles on it)
h5pct=$(jq -r '.five_hour.utilization // empty' <<<"$resp")
h5resets=$(jq -r '.five_hour.resets_at // empty' <<<"$resp")
if [ -n "$h5pct" ] && [ -n "$h5resets" ]; then
  h5secs=$(( $(date -d "$h5resets" +%s) - $(date +%s) ))
  [ "$h5secs" -gt 0 ] || h5secs=0
  echo "$pct $secs $h5pct $h5secs"
else
  echo "$pct $secs"
fi
