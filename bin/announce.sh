#!/usr/bin/env bash
# announce: turn the commits that reached PROD_BRANCH since the last note into a
# short note for NON-technical users and post it. ANNOUNCE_CMD is any model command
# that prints the note (the prompt is yours, see examples/announce.md);
# ANNOUNCE_POST_CMD posts it ($MSG). When: after each verified promotion
# (ANNOUNCE_SCHEDULE=release) or once a week (ANNOUNCE_SCHEDULE=weekly, fired from
# promote.sh's hourly tick). The range is "since the last announcement"
# (state/announce-last-sha), so a deferred or failed run never loses a change — it
# catches up on the next one. ANNOUNCE_AUDIENCES fans out to one note per audience.
#   issue-pilot announce            post the pending range (no-op when empty)
#   issue-pilot announce --dry-run  write the note to state/announce-preview.txt, post nothing
. "$(dirname "$0")/lib.sh"
cd "$ISSUE_PILOT_HOME" || exit 1

# Optional multi-audience mode. Each audience owns its delivery cursor and retry
# state; shared account pacing/cost state remains in STATE_DIR.
if [ -n "${ANNOUNCE_AUDIENCES:-}" ] && [ -z "${ANNOUNCE_AUDIENCE:-}" ]; then
  exec bash "$PKG_DIR/bin/announce-audiences.sh" "$@"
fi
ANNOUNCE_STATE="$STATE_DIR"
if [ -n "${ANNOUNCE_AUDIENCE:-}" ]; then
  [[ "$ANNOUNCE_AUDIENCE" =~ ^[a-zA-Z0-9_-]+$ ]] || { log "invalid announcement audience"; exit 1; }
  # shellcheck disable=SC1090
  . "$ISSUE_PILOT_HOME/announce-audiences/$ANNOUNCE_AUDIENCE.conf"
  ANNOUNCE_STATE="$ANNOUNCE_STATE/announce-audiences/$ANNOUNCE_AUDIENCE"
  mkdir -p "$ANNOUNCE_STATE"
fi

dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
# conf vars are plain assignments; the model/post commands run in child shells
# Export the variables named by the ANNOUNCE_ prefix expansion, not v itself.
# shellcheck disable=SC2163
# release | weekly — the prompt uses it for the header ("this week" vs "new release");
# a manual post in weekly mode is still the weekly summary
export ANNOUNCE_PERIOD="${ANNOUNCE_PERIOD:-$([ "${ANNOUNCE_SCHEDULE:-release}" = weekly ] && echo weekly || echo release)}"
for v in "${!ANNOUNCE_@}"; do export "$v"; done
prod="${PROD_BRANCH:-main}"
exec 9>"$ANNOUNCE_STATE/announce.lock"
flock -n 9 || { log "announce already running — skipping"; exit 0; }
refresh() { bash "$PKG_DIR/bin/status.sh" >/dev/null 2>&1 || true; }

head=$(gh api "repos/$GH_REPO/commits/$prod" --jq .sha)
from=$(cat "$ANNOUNCE_STATE/announce-last-sha" 2>/dev/null || echo "${ANNOUNCE_FROM:-}")
if [ -z "$from" ]; then
  [ "$dry" -eq 1 ] || echo "$head" >"$ANNOUNCE_STATE/announce-last-sha"
  log "announce: no starting point — seeded at $prod $head; the next release will be announced"; exit 0
fi
[ "$from" = "$head" ] && { log "announce: nothing new on $prod since the last announcement"; exit 0; }

# non-merge commit subjects that can carry a user-visible change; the model does
# the real filtering (tests, CI, refactors never reach users)
if ! subjects=$(gh api --paginate "repos/$GH_REPO/compare/$from...$head" \
  --jq '.commits[] | select(.parents | length == 1) | .commit.message | split("\n")[0]'); then
  touch "$ANNOUNCE_STATE/announce-pending"
  log "announce: could not fetch commit range - cursor unchanged"; refresh; exit 1
fi
commits=$(printf '%s\n' "$subjects" \
  | grep -E "${ANNOUNCE_COMMIT_FILTER:-^(feat|fix|perf)(\(|:|!)}" | head -"${ANNOUNCE_MAX_COMMITS:-1500}" || true)
n=$(printf '%s' "$commits" | grep -c . || true)
if [ "$n" -eq 0 ]; then
  [ "$dry" -eq 1 ] || echo "$head" >"$ANNOUNCE_STATE/announce-last-sha"
  log "announce: no matching commits in ${from:0:9}..${head:0:9} — nothing to announce"; exit 0
fi
changelog=""
if [ -n "${ANNOUNCE_CHANGELOG_FILE:-}" ]; then
  cl() { gh api -H "Accept: application/vnd.github.raw" "repos/$GH_REPO/contents/$ANNOUNCE_CHANGELOG_FILE?ref=$1" 2>/dev/null || true; }
  changelog=$(diff <(cl "$from") <(cl "$head") | sed -n 's/^> //p' | head -c 12000 || true)
fi
# release version = newest ANNOUNCE_TAG_PREFIX* tag reachable from the prod head (tags
# are usually cut on the staging merge, so they sit behind head, not on it)
ver=""
for t in $(gh api --paginate "repos/$GH_REPO/git/matching-refs/tags/${ANNOUNCE_TAG_PREFIX:-v}" \
             --jq '.[].ref | ltrimstr("refs/tags/")' 2>/dev/null | sort -rV | head -20); do
  case "$(gh api "repos/$GH_REPO/compare/$t...$head" --jq .status 2>/dev/null)" in
    identical|ahead) ver="${t#"${ANNOUNCE_TAG_PREFIX:-v}"}"; break ;;
  esac
done
export ANNOUNCE_RANGE="${from:0:9}..${head:0:9}" ANNOUNCE_COUNT="$n" ANNOUNCE_VERSION="$ver" \
  ANNOUNCE_COMMITS="$commits" ANNOUNCE_CHANGELOG="${changelog:-<none>}"

# model: a paced Claude account, else the Codex fallback, else defer — promote.sh
# retries a pending announcement on its hourly tick
run="${ANNOUNCE_CMD:?ANNOUNCE_CMD is not set}"
if ! pick_claude_account; then
  if [ -n "${ANNOUNCE_FALLBACK_CMD:-}" ] \
     && read -r fb_name fb_home < <(bash "$PKG_DIR/bin/pick-codex-account.sh" 2>/dev/null) && [ -n "${fb_home:-}" ]; then
    export CODEX_HOME="$fb_home"; run="$ANNOUNCE_FALLBACK_CMD"
    log "announce: using Codex account '$fb_name'"
  else
    touch "$ANNOUNCE_STATE/announce-pending"; log "announce: deferred — no account available"; refresh; exit 0
  fi
fi
# the command prints the note on stdout, or writes it to $ANNOUNCE_OUT (for tools
# whose stdout is noisy)
export ANNOUNCE_OUT="$ANNOUNCE_STATE/announce-out.txt"; : >"$ANNOUNCE_OUT"
log "announce: summarizing $n commits ($ANNOUNCE_RANGE)$([ "$dry" -eq 1 ] && echo ', dry run')"
note_start=$(date +%s)
model_ok=1
out=$(bash -c "$run" </dev/null 2>>"$ANNOUNCE_STATE/announce.log") || model_ok=0
bash "$PKG_DIR/bin/cost-log.sh" note release "$note_start" "$run" || true  # no stdin: codex exec would wait on it
if [ "$model_ok" -ne 1 ]; then
  touch "$ANNOUNCE_STATE/announce-pending"
  log "announce: model command failed — no message posted"; refresh; exit 1
fi
[ -s "$ANNOUNCE_OUT" ] && out=$(cat "$ANNOUNCE_OUT")
msg=$(printf '%s\n' "$out" | sed 's/[[:space:]]*$//' \
  | awk 'NF{p=1} p{l[++c]=$0} END{while(c && l[c]=="") c--; for(i=1;i<=c;i++) print l[i]}')
if [ -z "$msg" ]; then
  touch "$ANNOUNCE_STATE/announce-pending"; log "announce: model returned nothing (see state/announce.log)"; refresh; exit 1
fi
printf '%s\n' "$msg" >"$ANNOUNCE_STATE/announce-preview.txt"

if [ "$dry" -eq 1 ]; then log "announce: dry run — note written to state/announce-preview.txt"; refresh; exit 0; fi
if [ "$msg" = "SKIP" ]; then
  echo "$head" >"$ANNOUNCE_STATE/announce-last-sha"; rm -f "$ANNOUNCE_STATE/announce-pending"
  echo "$(date +%s) skipped $n" >"$ANNOUNCE_STATE/announce-last"
  log "announce: nothing user-visible in this release — skipped"; refresh; exit 0
fi
if MSG="$msg" bash -c "${ANNOUNCE_POST_CMD:?ANNOUNCE_POST_CMD is not set}" >>"$ANNOUNCE_STATE/announce.log" 2>&1; then
  echo "$head" >"$ANNOUNCE_STATE/announce-last-sha"; rm -f "$ANNOUNCE_STATE/announce-pending"
  echo "$(date +%s) posted $n" >"$ANNOUNCE_STATE/announce-last"
  log "announce: posted ($n commits${ver:+, version $ver})"; refresh
else
  touch "$ANNOUNCE_STATE/announce-pending"; log "announce: post FAILED (see state/announce.log) — will retry"; refresh; exit 1
fi
