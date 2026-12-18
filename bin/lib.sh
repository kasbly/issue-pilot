# shared bootstrap, sourced by every script
set -euo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" # read-only code assets (scanners/, examples/)
ISSUE_PILOT_HOME="${ISSUE_PILOT_HOME:-$PKG_DIR}"
ISSUE_PILOT_CONF="${ISSUE_PILOT_CONF:-$ISSUE_PILOT_HOME/issue-pilot.conf}"

[ -f "$ISSUE_PILOT_CONF" ] || { echo "issue-pilot: config not found: $ISSUE_PILOT_CONF — run 'issue-pilot init <dir>' and set ISSUE_PILOT_HOME=<dir> (or copy issue-pilot.conf.example)" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ISSUE_PILOT_CONF"

STATE_DIR="$ISSUE_PILOT_HOME/state"
mkdir -p "$STATE_DIR"

log() { echo "[$(date '+%F %T')] $*"; }

# panel switches (state files, so a toggle takes effect without editing conf or
# restarting anything): system-wide pause, and per-lane enable/disable
paused() { [ -f "$STATE_DIR/paused" ]; }
lane_disabled() { [ -f "$STATE_DIR/lane-$1.disabled" ]; }
# one feature switched off on its own (scanner | workers). Release, tenant note and
# quality use their conf *_ENABLED key; a campaign uses its own pause state.
feature_off() { [ -f "$STATE_DIR/$1.off" ]; }

# per-lane config lookup with fallback: lane_get <id> <KEY> [default]
lane_get() { local v="LANE_${1}_${2}"; echo "${!v:-${3:-}}"; }

# claude_token DIR: the account's long-lived token from `claude setup-token`, saved
# as DIR/oauth-token (valid 1 year). Sessions run on it (CLAUDE_CODE_OAUTH_TOKEN), so
# a revoked login no longer stops the work. It is inference-only — it cannot read
# the usage endpoint — so usage still comes from DIR's ordinary login.
claude_token() { [ -s "$1/oauth-token" ] && head -1 "$1/oauth-token"; }

# route the next agent session to the Claude account with the most headroom.
# Returns 1 (and exports nothing) when NO account is behind its pace line — callers
# must defer the session rather than burn an account that is already ahead.
# No-op success unless CLAUDE_ACCOUNTS is configured.
pick_claude_account() {
  [ -n "${CLAUDE_ACCOUNTS:-}" ] || return 0
  local name dir
  if read -r name dir < <(bash "$PKG_DIR/bin/pick-account.sh" 2>/dev/null) && [ -n "${dir:-}" ]; then
    export CLAUDE_CONFIG_DIR="$dir"
    local t; if t=$(claude_token "$dir"); then export CLAUDE_CODE_OAUTH_TOKEN="$t"; else unset CLAUDE_CODE_OAUTH_TOKEN; fi
    log "billing this session to Claude account '$name' (${ONLY_ACCOUNT:+pinned}${ONLY_ACCOUNT:-most headroom})"
    return 0
  fi
  log "no Claude account is behind its pace line — deferring this session"
  return 1
}

# --- weekly release note (ANNOUNCE_SCHEDULE=weekly) ---------------------------
# The slot is ANNOUNCE_WEEKDAY (1=Mon … 7=Sun) at ANNOUNCE_HOUR (0-23) in ANNOUNCE_TZ
# (default: the server's zone); state/announce-week holds the ISO week already sent.
ann_date() { env ${ANNOUNCE_TZ:+TZ=$ANNOUNCE_TZ} date "$@"; }
# announce_due: 0 once this week's slot has passed and its note has not been started
announce_due() {
  local dow hour week
  read -r dow hour week < <(ann_date '+%u %H %G-W%V')
  [ "$(cat "$STATE_DIR/announce-week" 2>/dev/null)" != "$week" ] || return 1
  [ "$dow" -gt "${ANNOUNCE_WEEKDAY:-1}" ] ||
    { [ "$dow" -eq "${ANNOUNCE_WEEKDAY:-1}" ] && [ "$((10#$hour))" -ge "${ANNOUNCE_HOUR:-9}" ]; }
}
# announce_next: epoch of the next slot that has not run (now, when one is due)
announce_next() {
  local days=(x monday tuesday wednesday thursday friday saturday sunday)
  local slot="${days[${ANNOUNCE_WEEKDAY:-1}]} ${ANNOUNCE_HOUR:-9}:00"
  if announce_due; then date +%s
  elif [ "$(cat "$STATE_DIR/announce-week" 2>/dev/null)" = "$(ann_date '+%G-W%V')" ]; then ann_date -d "next $slot" +%s
  else ann_date -d "$slot" +%s; fi   # later this week (today, if it is the day)
}

# --- daily quality pass (bin/quality.sh) ----------------------------------------
# The slot is QUALITY_HOUR (0-23) in QUALITY_TZ; state/quality/day holds the date run.
quality_date() { env ${QUALITY_TZ:+TZ=$QUALITY_TZ} date "$@"; }
# quality_due: 0 once today's slot has passed and today's pass has not been started
quality_due() {
  [ "$(cat "$STATE_DIR/quality/day" 2>/dev/null)" != "$(quality_date +%F)" ] &&
    [ "$((10#$(quality_date +%H)))" -ge "${QUALITY_HOUR:-3}" ]
}
# quality_next: epoch of the next slot that has not run (now, when one is due)
quality_next() {
  local slot="${QUALITY_HOUR:-3}:00"
  if quality_due; then date +%s
  elif [ "$(cat "$STATE_DIR/quality/day" 2>/dev/null)" = "$(quality_date +%F)" ]; then quality_date -d "tomorrow $slot" +%s
  else quality_date -d "today $slot" +%s; fi
}

# credit_left CREDENTIALS_FILE: prints the dollars of included credit still backing
# that Claude account (bucket written by usage-claude.sh); fails when none is live.
# A live credit covers the account past its plan windows, so the pace line, the
# hard stop and the 5h throttle do not apply to it — burn it before it expires.
credit_left() {
  local f="$STATE_DIR/credit-$(basename "$(dirname "$1")" | sed 's/^\.//').json"
  [ -s "$f" ] || return 1
  jq -e -r --argjson now "$(date +%s)" \
    'select(.remaining > 0 and ((.expires_at // ($now + 1)) > $now)) | .remaining' "$f" 2>/dev/null
}

# open issues that are ready and unclaimed, one number per line, ISSUE_ORDER first
ready_issues() {
  local dir=asc
  [ "${ISSUE_ORDER:-oldest}" = "newest" ] && dir=desc
  gh issue list -R "$GH_REPO" --state open --label "$READY_LABEL" \
    --search "sort:created-$dir -label:$CLAIM_LABEL -label:\"${QUALITY_LABEL:-quality/needs-you}\"" \
    --limit 100 --json number --jq '.[].number'
}

# --- protected areas: customer-facing AI behaviour ----------------------------
# PROTECTED_PATHS (space-separated path prefixes) are the parts of the repo that
# decide what the AI says and does for customers. The pilot changes them only on
# tenant evidence, never on prose. protected_hit TEXT: 0 when TEXT names one.
protected_hit() {
  local p
  for p in ${PROTECTED_PATHS:-}; do case "$1" in *"$p"*) return 0 ;; esac; done
  return 1
}
# has_evidence BODY LABELS: 0 when the issue is evidence-backed — an evidence type
# label (PROTECTED_EVIDENCE_LABELS) or an "Evidence:" line naming a tenant-truth
# source (PROTECTED_EVIDENCE_RE). A UI hint, README or docs sentence never counts.
has_evidence() {
  local l
  for l in ${PROTECTED_EVIDENCE_LABELS:-type/security type/ai}; do
    case " ${2//,/ } " in *" $l "*) return 0 ;; esac
  done
  grep -qiE "${PROTECTED_EVIDENCE_RE:-^evidence:.*(kb|knowledge|pack |pack-|approved reply|quality[- ]issue|scenario|prod|production|sentry|error log|thumbs|complaint)}" <<<"$1"
}
