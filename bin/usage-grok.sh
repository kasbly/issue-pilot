#!/usr/bin/env bash
# usage-grok: Grok's weekly-limit percentage and reset time, from `grok usage`
# (Grok 2.x; older versions had no such command and were screen-scraped).
# Prints "<used_pct> <seconds_until_reset>" (the usage-claude.sh shape), or
# "team" when the plan's limits are managed by a team (no number to pace on).
set -euo pipefail
# the installer only puts grok on PATH for interactive shells; services need the real path
BIN="${GROK_BIN:-$(command -v grok || echo "$HOME/.grok/bin/grok")}"
out=$(cd "${TMPDIR:-/tmp}" && timeout 60 "$BIN" usage </dev/null 2>&1) || { echo "usage-grok: $out" >&2; exit 1; }
grep -qi "managed by your team" <<<"$out" && { echo team; exit 0; }
# "Weekly limit: 47%" / "Next reset: December 4, 08:51" (server local time, no year)
pct=$(sed -n 's/^Weekly limit: *\([0-9.]*\)%.*/\1/p' <<<"$out" | head -1)
reset=$(sed -n 's/^Next reset: *//p' <<<"$out" | head -1 | tr -d ',')
[ -n "$pct" ] && [ -n "$reset" ] || { echo "usage-grok: unexpected output: $out" >&2; exit 1; }
now=$(date +%s)
at=$(date -d "$reset" +%s 2>/dev/null || echo 0)
[ "$at" -le "$now" ] && at=$(date -d "$reset next year" +%s 2>/dev/null || echo 0)
[ "$at" -gt "$now" ] || { echo "usage-grok: unparseable reset time '$reset'" >&2; exit 1; }
echo "$pct $(( at - now ))"
