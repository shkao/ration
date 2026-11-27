#!/bin/bash
# Integration tests for ration.1m.sh.
#
# Each test runs the real plugin end to end against stub `gh`,
# `antigravity-usage`, `security`, and `curl` binaries and an isolated
# $HOME, then asserts on the rendered SwiftBar output. Requires macOS (the
# plugin uses BSD `date`) and a real `jq` on PATH.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN="$ROOT/ration.1m.sh"
JQ="$(command -v jq)"

if [[ -z "$JQ" ]]; then
  echo "SKIP: jq is required to run the tests" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
CURRENT_TEST=""
OUTPUT=""

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------

# Fresh isolated HOME per test so caches and helper scripts never leak
# between cases (or from the developer's real account).
new_home() {
  FAKE_HOME="$(mktemp -d "$TMP/home.XXXXXX")"
}

# Write a stub `gh`. $1 is the body handling `gh api ...`; `gh auth token`
# succeeds unless AUTH_EXIT is exported as nonzero.
make_gh() {
  GH_STUB="$TMP/gh-$RANDOM"
  cat > "$GH_STUB" <<EOF
#!/bin/bash
if [[ "\$1" == "auth" ]]; then exit "\${AUTH_EXIT:-0}"; fi
$1
EOF
  chmod +x "$GH_STUB"
}

make_agy() {
  AGY_STUB="$TMP/agy-$RANDOM"
  printf '#!/bin/bash\n%s\n' "$1" > "$AGY_STUB"
  chmod +x "$AGY_STUB"
}

make_counting_jq() {
  JQ_STUB="$TMP/jq-$RANDOM"
  printf '#!/bin/bash\nprintf x >> "%s/jq-calls"\nexec "%s" "$@"\n' \
    "$FAKE_HOME" "$JQ" > "$JQ_STUB"
  chmod +x "$JQ_STUB"
}

# The two most common stub setups, factored from repeated call sites.
make_gh_ok() {
  make_gh "echo '$(copilot_json "${1:-75}" "${2:-750}")'; exit 0"
}

make_agy_json() {
  make_agy "cat <<'JSON'
$(agy_json)
JSON"
}

# Keychain stub: one file per Claude Code credentials item under
# $FAKE_HOME/keychain, listed by `dump-keychain` and read back by
# `find-generic-password -s NAME -w`, as the real `security` does.
make_security() {
  SECURITY_STUB="$TMP/security-$RANDOM"
  cat > "$SECURITY_STUB" <<EOF
#!/bin/bash
dir='$FAKE_HOME/keychain'
# An item named "<service>#<account>" carries an account; one without "#" has none.
if [[ "\$1" == "dump-keychain" ]]; then
  for item in "\$dir"/*; do
    [[ -e "\$item" ]] || continue
    name="\$(basename "\$item")"
    printf 'keychain: "login.keychain-db"\n'
    [[ "\$name" == *"#"* ]] && printf '    "acct"<blob>="%s"\n' "\${name#*#}"
    printf '    "svce"<blob>="%s"\n' "\${name%%#*}"
  done
  exit 0
fi
[[ "\$1" == "find-generic-password" && "\$2" == "-s" ]] || exit 44
if [[ "\$4" == "-a" ]]; then
  cat "\$dir/\$3#\$5"
else
  for item in "\$dir/\$3" "\$dir/\$3#"*; do
    [[ -e "\$item" ]] && { cat "\$item"; break; }
  done
fi
EOF
  chmod +x "$SECURITY_STUB"
}

# curl stub for the Claude API: the token arrives in the headers on stdin,
# and the response comes from $FAKE_HOME/claude-api/<token>/<endpoint>,
# whose last line is the HTTP status. Every call logs its argv so tests can
# check the token never appears there.
make_curl() {
  CURL_STUB="$TMP/curl-$RANDOM"
  cat > "$CURL_STUB" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> '$FAKE_HOME/curl-argv'
token="\$(sed -n 's/^Authorization: Bearer //p')"
response='$FAKE_HOME/claude-api/'"\$token/\$(basename "\${!#}")"
[[ -e "\$response" ]] || exit 7
body="\$(sed '\$d' "\$response")"
printf '%s\n%s' "\$body" "\$(tail -1 "\$response")"
EOF
  chmod +x "$CURL_STUB"
}

# Run the plugin with the seams pointed at the stubs. Extra VAR=value
# arguments go last so they override the defaults (`env` lets the final
# assignment win).
run_plugin() {
  OUTPUT="$(env \
    HOME="$FAKE_HOME" \
    RATION_GH="${GH_STUB:-}" \
    RATION_JQ="$JQ" \
    RATION_AGY="${AGY_STUB:-}" \
    RATION_SECURITY="${SECURITY_STUB:-}" \
    RATION_CURL="${CURL_STUB:-}" \
    RATION_GCLOUD="${GCLOUD_STUB:-}" \
    "$@" \
    "$PLUGIN" 2>/dev/null)"
}

begin() {
  CURRENT_TEST="$1"
  GH_STUB=""
  AGY_STUB=""
  SECURITY_STUB=""
  CURL_STUB=""
  GCLOUD_STUB=""
  new_home
}

expect_contains() {
  if grep -qF -- "$1" <<< "$OUTPUT"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: ${CURRENT_TEST}: output does not contain: $1" >&2
    echo "--- output ---" >&2
    echo "$OUTPUT" >&2
    echo "--------------" >&2
  fi
}

expect_not_contains() {
  if grep -qF -- "$1" <<< "$OUTPUT"; then
    FAIL=$((FAIL + 1))
    echo "FAIL: ${CURRENT_TEST}: output unexpectedly contains: $1" >&2
  else
    PASS=$((PASS + 1))
  fi
}

expect_check() {
  local description="$1"
  shift
  if "$@"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: ${CURRENT_TEST}: ${description}" >&2
  fi
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# Copilot API response. Reset is ~15 days out so the elapsed share of the
# month sits near 50% regardless of when the tests run, which keeps the
# pace status deterministic: 25% used is always "On pace", 90% used is
# always "Burning fast".
copilot_json() {
  local percent_remaining="$1" remaining="$2"
  local reset
  reset="$(date -u -v+15d "+%Y-%m-%dT%H:%M:%S.000Z")"
  cat <<EOF
{
  "login": "octocat",
  "copilot_plan": "business",
  "organization_list": [{"name": "Acme Corp"}],
  "quota_reset_date_utc": "${reset}",
  "quota_snapshots": {
    "premium_interactions": {
      "quota_remaining": ${remaining},
      "entitlement": 1000,
      "percent_remaining": ${percent_remaining}
    }
  }
}
EOF
}

# Antigravity CLI response. timeUntilResetMs drives the pace tick, so the
# values below are fully deterministic: Gemini is 60% used at 50% of the
# week (slightly over pace), Claude+GPT is untouched with a fresh window.
# Reset times sit in the future so the windows still count as current.
agy_json() {
  local gemini_reset claude_reset
  gemini_reset="$(date -u -v+3d "+%Y-%m-%dT%H:%M:%SZ")"
  claude_reset="$(date -u -v+7d "+%Y-%m-%dT%H:%M:%SZ")"
  cat <<EOF
{
  "email": "octocat@example.com",
  "models": [
    {"label": "Gemini 3 Flash", "modelId": "gemini-3-flash",
     "remainingPercentage": 0.40, "resetTime": "${gemini_reset}",
     "timeUntilResetMs": 302400000, "isAutocompleteOnly": false},
    {"label": "Claude Opus", "modelId": "claude-opus-4-6-thinking",
     "remainingPercentage": 1.0, "resetTime": "${claude_reset}",
     "timeUntilResetMs": 604800000, "isAutocompleteOnly": false}
  ]
}
EOF
}

agy_exhausted_json() {
  agy_json | sed 's/"remainingPercentage": 0.40/"remainingPercentage": 0.0/'
}

codex_jsonl() {
  local five_hour_reset weekly_reset
  five_hour_reset="$(( $(date +%s) + 9000 ))"
  weekly_reset="$(( $(date +%s) + 302400 ))"
  cat <<EOF
{"timestamp":"2026-08-01T10:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":60.0,"window_minutes":300,"resets_at":${five_hour_reset}},"secondary":{"used_percent":25.0,"window_minutes":10080,"resets_at":${weekly_reset}},"plan_type":"plus"}}}
EOF
}

seed_codex_snapshot() {
  mkdir -p "$FAKE_HOME/.codex/sessions/2026/08/01"
  codex_jsonl > "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
}

# $1 is the plan type; an empty one leaves the field out of the snapshot.
seed_codex_weekly_only_snapshot() {
  local plan="${1-plus}" weekly_reset
  weekly_reset="$(( $(date +%s) + 302400 ))"
  mkdir -p "$FAKE_HOME/.codex/sessions/2026/08/01"
  printf '%s\n' \
    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"limit_id\":\"codex\",\"primary\":{\"used_percent\":2.0,\"window_minutes\":10080,\"resets_at\":${weekly_reset}},\"secondary\":null${plan:+,\"plan_type\":\"${plan}\"}}}}" \
    > "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
}

# Claude usage API response. Both windows sit halfway through, so 60% of
# the five-hour limit is slightly over pace and 20% of the week is on pace.
claude_usage_json() {
  local five_hour="${1:-60}" weekly="${2:-20}" five_hour_reset weekly_reset
  five_hour_reset="$(date -u -v+150M "+%Y-%m-%dT%H:%M:%S.123456+00:00")"
  weekly_reset="$(date -u -v+84H "+%Y-%m-%dT%H:%M:%S.123456+00:00")"
  cat <<EOF
{"five_hour": {"utilization": ${five_hour}.0, "resets_at": "${five_hour_reset}"},
 "seven_day": {"utilization": ${weekly}.0, "resets_at": "${weekly_reset}"},
 "limits": [
   {"kind": "session", "percent": ${five_hour}, "resets_at": "${five_hour_reset}"},
   {"kind": "weekly_scoped", "percent": 10, "resets_at": "${weekly_reset}",
    "scope": {"model": {"display_name": "Fable"}}}]}
EOF
}

claude_profile_json() {
  printf '{"account": {"email": "%s"}, "organization": {"name": "%s"}}\n' "$1" "$2"
}

# seed_claude_account SERVICE TOKEN SUBSCRIPTION TIER EMAIL ORG [USAGE] [STATUS]
# stores a Keychain item and the API answers for its token. The access token
# expires in an hour unless EXPIRES_MS is set.
seed_claude_account() {
  local service="$1" token="$2" subscription="$3" tier="$4" email="$5" org="$6"
  local usage="${7:-$(claude_usage_json)}" status="${8:-200}"
  local expires="${EXPIRES_MS:-$(( ($(date +%s) + 3600) * 1000 ))}"
  mkdir -p "$FAKE_HOME/keychain" "$FAKE_HOME/claude-api/$token"
  printf '{"claudeAiOauth": {"accessToken": "%s", "expiresAt": %s, "subscriptionType": "%s", "rateLimitTier": "%s"}}\n' \
    "$token" "$expires" "$subscription" "$tier" > "$FAKE_HOME/keychain/$service"
  printf '%s\n%s\n' "$usage" "$status" > "$FAKE_HOME/claude-api/$token/usage"
  printf '%s\n200\n' "$(claude_profile_json "$email" "$org")" > "$FAKE_HOME/claude-api/$token/profile"
  [[ -n "$SECURITY_STUB" ]] || make_security
  [[ -n "$CURL_STUB" ]] || make_curl
}

seed_personal_claude() {
  seed_claude_account "Claude Code-credentials" tok-personal max default_claude_max_5x \
    me@example.com "Octo Cat" "$@"
}

seed_acme_claude() {
  seed_claude_account "Claude Code-credentials-1a2b3c4d" tok-work team default_claude_team \
    me@acme.example "Acme Corp" "${1:-$(claude_usage_json 95 20)}"
}

seed_copilot_cache() {
  mkdir -p "$FAKE_HOME/Library/Caches/ration"
  copilot_json 75 750 > "$FAKE_HOME/Library/Caches/ration/quota.json"
}

seed_agy_cache() {
  mkdir -p "$FAKE_HOME/Library/Caches/ration"
  agy_json > "$FAKE_HOME/Library/Caches/ration/antigravity.json"
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

begin "happy path renders usage, pace, and account"
make_gh_ok
run_plugin
expect_contains "25% | size=12.5"
expect_contains "● On pace"
expect_contains "25% used"
expect_contains "750 of 1000 left"
expect_contains "octocat · business (Acme Corp)"
# Menu bar identity: gauge glyph plus a tooltip naming the app and status.
expect_contains "sfimage=gauge"
expect_contains 'tooltip="Ration · 25% used · On pace"'
expect_contains 'tooltip="Tick = your fair share spent by now. Fill past it = borrowing from tomorrow."'
expect_not_contains "Antigravity"

begin "heavy usage escalates to burning fast"
make_gh_ok 10 100
run_plugin
expect_contains "● Burning through the ration · may run out before reset"
expect_contains "90% used"
# Off-pace states must surface in the menu bar itself via the alert color,
# and the red state must also swap the glyph so it doesn't rely on color alone.
expect_contains "90% | size=12.5 color="
expect_contains "sfimage=exclamationmark.triangle"

begin "exhausted quota counts down to reset day"
make_gh_ok 0 0
run_plugin
expect_contains "● Ration exhausted · see you on reset day"
expect_contains "100% used"
expect_contains "sfimage=exclamationmark.triangle"

begin "happy path writes the offline cache"
make_gh_ok
run_plugin
if [[ -s "$FAKE_HOME/Library/Caches/ration/quota.json" ]]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  echo "FAIL: ${CURRENT_TEST}: cache file missing" >&2
fi

begin "network failure falls back to cached data"
seed_copilot_cache
make_gh "echo 'error connecting to api.github.com: no such host'; exit 1"
run_plugin
expect_contains "sfimage=wifi.slash"
expect_contains "Offline · cached data from"
expect_contains "25% used"

begin "network failure without cache explains itself"
make_gh "echo 'error connecting to api.github.com: no such host'; exit 1"
run_plugin
expect_contains "GitHub is unreachable and no cached data yet"
expect_not_contains "Sign in with GitHub"

begin "a gh warning on stderr doesn't spoil a good response"
make_gh "echo 'warning: gh is out of date' >&2; echo '$(copilot_json 75 750)'; exit 0"
run_plugin
expect_contains "Monthly:"
expect_contains "25% used"
expect_not_contains "Unexpected response from Copilot API"

begin "cached Copilot data from before the reset is unavailable"
mkdir -p "$FAKE_HOME/Library/Caches/ration"
copilot_json 10 100 | sed 's/"quota_reset_date_utc": "[^"]*"/"quota_reset_date_utc": "2020-01-01T00:00:00.000Z"/' \
  > "$FAKE_HOME/Library/Caches/ration/quota.json"
make_gh "echo 'error connecting to api.github.com: no such host'; exit 1"
run_plugin
expect_contains "Offline · cached data from"
expect_contains "Monthly: usage unavailable"
expect_not_contains "1000 of 1000 left"
expect_not_contains "90% used"

begin "a finished fetch leaves no watchdog sleep behind"
make_gh_ok
run_plugin RATION_TIMEOUT=37
expect_check "watchdog sleep outlived the fetch" sh -c '! pgrep -qx -f "sleep 37"'
pkill -x -f "sleep 37" 2>/dev/null

# RATION_TIMEOUT=1 shrinks the watchdog so these stay fast; the stubs
# sleep past it to simulate a stalled network call.
begin "hung gh call times out instead of hanging the refresh"
make_gh "sleep 2; echo 'never arrives'; exit 0"
run_plugin RATION_TIMEOUT=1
expect_contains "GitHub is unreachable and no cached data yet"
expect_contains "gh api gave no response within 1s"

begin "hung gh call falls back to cached data"
seed_copilot_cache
make_gh "sleep 2; echo 'never arrives'; exit 0"
run_plugin RATION_TIMEOUT=1
expect_contains "Offline · cached data from"
expect_contains "25% used"

begin "hung antigravity CLI times out and degrades to one line"
make_gh_ok
make_agy "sleep 2; exit 0"
run_plugin RATION_TIMEOUT=1
expect_contains "Quota unavailable · try: antigravity-usage doctor"

begin "Copilot and Antigravity fetch concurrently"
make_gh "touch '$FAKE_HOME/gh-started'
for _ in {1..40}; do
  if [[ -e '$FAKE_HOME/agy-started' ]]; then echo '$(copilot_json 75 750)'; exit 0; fi
  sleep 0.05
done
exit 1"
make_agy "touch '$FAKE_HOME/agy-started'
for _ in {1..40}; do
  if [[ -e '$FAKE_HOME/gh-started' ]]; then echo '$(agy_json)'; exit 0; fi
  sleep 0.05
done
exit 1"
run_plugin RATION_TIMEOUT=1
expect_contains "**Copilot**"
expect_contains "750 of 1000 left"
expect_contains "**Antigravity**"

begin "HTTP 401 reported on stderr, as real gh does, asks to sign in again"
make_gh "echo '{\"message\": \"Bad credentials\"}'; echo 'gh: Bad credentials (HTTP 401)' >&2; exit 1"
run_plugin
expect_contains "GitHub sign-in expired"

begin "HTTP 401 asks to sign in again"
make_gh "echo 'HTTP 401: Bad credentials'; exit 1"
run_plugin
expect_contains "GitHub sign-in expired"

begin "HTTP 403 points at Copilot settings, not login"
make_gh "echo 'HTTP 403: forbidden'; exit 1"
run_plugin
expect_contains "GitHub Copilot isn't enabled for this account"
expect_not_contains "sign-in expired"

begin "signed out with no history shows first-run guidance"
make_gh "exit 0"
run_plugin AUTH_EXIT=1
expect_contains "First-time setup · choose at least one quota source"
expect_contains "App requirements"
expect_contains "macOS · SwiftBar · jq"
expect_contains "GitHub CLI + active Copilot seat"
expect_contains "gh auth login"
expect_contains "signed-in local app or CLI"
expect_contains "antigravity-usage login"
expect_contains "Sign in to Claude Code with /login"

begin "signed out with a cache still prompts to sign back in"
make_gh "exit 0"
seed_copilot_cache
run_plugin AUTH_EXIT=1
expect_contains "Not signed in to GitHub"

begin "nothing installed shows first-run guidance"
GH_STUB=""
run_plugin
expect_contains "First-time setup · choose at least one quota source"

begin "README gives first-time requirements"
expect_check "README has no quick start" grep -qF \
  "## Quick start" "$ROOT/README.md"
expect_check "README omits the provider choice requirement" grep -qF \
  "Set up at least one provider" "$ROOT/README.md"
expect_check "README omits the Copilot seat requirement" grep -qF \
  "with a Copilot seat" "$ROOT/README.md"
expect_check "README omits the Codex sign-in requirement" grep -qF \
  "Codex app or CLI" "$ROOT/README.md"

begin "missing jq names the fix"
GH_STUB=""
run_plugin RATION_JQ=
expect_contains "Missing dependencies: jq"
expect_contains "brew install jq"

begin "antigravity section renders groups with pace ticks"
make_gh_ok
make_agy_json
run_plugin
expect_contains "**Antigravity**"
# 60% used, tick at 50% of the week: fill 10 of 16 cells, tick at cell 8.
expect_contains "Gemini:     [████████│█░░░░░░]  60% used"
expect_contains "Claude+GPT: [│░░░░░░░░░░░░░░░]   0% used"
expect_contains "octocat@example.com"
# Gemini at +10 over pace must escalate the header past Copilot's green.
expect_contains "● Antigravity Gemini slightly over pace"
# The title shows the busiest quota across providers, not always Copilot.
expect_contains "60% | size=12.5"

begin "exhausted Antigravity quota reports the countdown state"
GH_STUB=""
make_agy "echo '$(agy_exhausted_json)'"
run_plugin
expect_contains "● Antigravity Gemini exhausted · see you on reset day"
expect_contains "sfimage=exclamationmark.triangle"

begin "antigravity CLI failure falls back to its cache"
make_gh_ok
make_agy "exit 1"
seed_agy_cache
run_plugin
expect_contains "octocat@example.com · cached from"

begin "a cached Antigravity quota past its reset is unavailable"
make_gh_ok
make_agy "exit 1"
mkdir -p "$FAKE_HOME/Library/Caches/ration"
agy_json | sed 's/"resetTime": "[^"]*"/"resetTime": "2020-01-01T00:00:00Z"/' \
  > "$FAKE_HOME/Library/Caches/ration/antigravity.json"
run_plugin
expect_contains "Gemini: usage unavailable"
expect_not_contains "60% used"

begin "antigravity CLI failure without cache degrades to one line"
make_gh_ok
make_agy "exit 1"
run_plugin
expect_contains "Quota unavailable · try: antigravity-usage doctor"

begin "antigravity alone works without gh installed"
GH_STUB=""
make_agy_json
run_plugin
# Title falls back to the busiest Antigravity group.
expect_contains "60% | size=12.5"
expect_contains "**Antigravity**"
expect_not_contains "**Copilot**"
expect_not_contains "Open Copilot settings"

begin "codex section renders local five-hour and weekly limits"
GH_STUB=""
seed_codex_snapshot
run_plugin
expect_contains "**Codex**"
expect_contains "5 hours:    [████████│█░░░░░░]  60% used"
expect_contains "Weekly:     [████░░░░│░░░░░░░]  25% used"
expect_contains "ChatGPT Plus · local Codex snapshot"
expect_contains "● Codex 5 hours slightly over pace"

begin "Codex reads past a half-written line in the live session"
GH_STUB=""
seed_codex_snapshot
printf '{"timestamp":"2026-08-01T10:00:05Z","type":"event_msg","payl' \
  >> "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
run_plugin
expect_contains "5 hours:    [████████│█░░░░░░]  60% used"

begin "a Codex window past its reset is unavailable"
GH_STUB=""
seed_codex_snapshot
sed -i '' 's/"used_percent":60.0,"window_minutes":300,"resets_at":[0-9]*/"used_percent":99.0,"window_minutes":300,"resets_at":1000/' \
  "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
run_plugin
expect_contains "5 hours: usage unavailable"
expect_contains "Codex 5 hours usage unavailable"
expect_contains "25% | size=12.5"
expect_not_contains "99% used"

begin "Codex uses the newest snapshot in an old resumed session"
GH_STUB=""
seed_codex_snapshot
mkdir -p "$FAKE_HOME/.codex/sessions/2025/01/01"
codex_jsonl | sed 's/2026-08-01T10:00:00Z/2026-08-02T10:00:00Z/; s/60.0/80.0/' > "$FAKE_HOME/.codex/sessions/2025/01/01/rollout-old.jsonl"
run_plugin
expect_contains "80% used"
expect_contains "snapshot from"

begin "Codex compares snapshot times even when another session was touched later"
GH_STUB=""
seed_codex_snapshot
mkdir -p "$FAKE_HOME/.codex/archived_sessions"
codex_jsonl | sed 's/2026-08-01T10:00:00Z/2026-08-02T10:00:00Z/; s/60.0/85.0/' > "$FAKE_HOME/.codex/archived_sessions/rollout-old.jsonl"
touch -t 202608031200 "$FAKE_HOME/.codex/archived_sessions/rollout-old.jsonl"
run_plugin
expect_contains "85% used"

# curl stub for ChatGPT's usage endpoint: prints $FAKE_HOME/codex-api when
# the token arrives on stdin, fails like `curl -f` otherwise, and logs argv.
make_codex_curl() {
  CURL_STUB="$TMP/curl-$RANDOM"
  cat > "$CURL_STUB" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> '$FAKE_HOME/curl-argv'
grep -q '^Authorization: Bearer codex-token$' || exit 22
[[ -e '$FAKE_HOME/codex-api' ]] || exit 22
cat '$FAKE_HOME/codex-api'
EOF
  chmod +x "$CURL_STUB"
}

seed_codex_live() {
  mkdir -p "$FAKE_HOME/.codex"
  printf '%s\n' '{"tokens":{"access_token":"codex-token","account_id":"acct"}}' \
    > "$FAKE_HOME/.codex/auth.json"
  printf '{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":96,"limit_window_seconds":18000,"reset_at":%s},"secondary_window":{"used_percent":100,"limit_window_seconds":604800,"reset_at":%s}}}\n' \
    "$(( $(date +%s) + 9000 ))" "$(( $(date +%s) + 302400 ))" > "$FAKE_HOME/codex-api"
  make_codex_curl
}

begin "Codex shows account-wide usage over an older local snapshot"
seed_codex_snapshot
seed_codex_live
run_plugin
expect_contains " 96% used"
expect_contains "100% used"
expect_contains "ChatGPT Plus · fetched at"
expect_not_contains "60% used"
expect_check "the Codex token appeared in curl's argv" \
  bash -c "! grep -q codex-token '$FAKE_HOME/curl-argv'"
run_plugin
expect_check "Codex usage was fetched again within the 50s cache" \
  test "$(wc -l < "$FAKE_HOME/curl-argv")" -eq 1
expect_contains "96% used"

begin "Codex shares live usage with other Macs and never the token"
seed_codex_live
run_plugin RATION_SHARE_DIR="$FAKE_HOME/share"
expect_check "live Codex usage was not shared" test -s "$FAKE_HOME/share/codex-acct"
expect_check "the shared Codex file holds the token" \
  bash -c "! grep -q codex-token '$FAKE_HOME/share/codex-acct'"

begin "Codex shows another Mac's usage when this Mac can't fetch"
seed_codex_snapshot
seed_codex_live
rm "$FAKE_HOME/codex-api"
mkdir -p "$FAKE_HOME/share"
printf '%s\n%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$(date +%s)" plus 42 300 \
  "$(( $(date +%s) + 9000 ))" 7 10080 "$(( $(date +%s) + 302400 ))" > "$FAKE_HOME/share/codex-acct"
run_plugin RATION_SHARE_DIR="$FAKE_HOME/share"
expect_contains " 42% used"
expect_contains "ChatGPT Plus · fetched by another Mac at"
expect_not_contains "60% used"

begin "Codex falls back to local sessions when the usage endpoint fails"
seed_codex_snapshot
seed_codex_live
rm "$FAKE_HOME/codex-api"
run_plugin
expect_contains "60% used"
expect_contains "ChatGPT Plus · local Codex snapshot"

begin "Antigravity bypasses the CLI cache"
make_agy "[[ \"\$*\" == \"--json --refresh\" ]] || exit 1
cat <<'JSON'
$(agy_json)
JSON"
run_plugin
expect_contains "60% used"

begin "fresh remote quotas show fetch times"
make_gh_ok
make_agy_json
run_plugin
expect_contains "Copilot fetched at"
expect_contains "Antigravity fetched at"

begin "codex alone works without other providers"
GH_STUB=""
seed_codex_snapshot
run_plugin
expect_contains "60% | size=12.5"
expect_contains "**Codex**"
expect_not_contains "**Copilot**"
expect_not_contains "**Antigravity**"

begin "codex labels a primary weekly-only limit from its duration"
GH_STUB=""
seed_codex_weekly_only_snapshot
run_plugin
expect_contains "Weekly:"
expect_not_contains "5 hours:"

begin "codex snapshot without a plan keeps its quota fields aligned"
GH_STUB=""
seed_codex_weekly_only_snapshot ""
run_plugin
expect_contains "Weekly:"
expect_contains "  2% used"
expect_contains "ChatGPT · local Codex snapshot"

begin "unchanged Codex snapshot reuses its parsed cache"
GH_STUB=""
seed_codex_snapshot
make_counting_jq
run_plugin RATION_JQ="$JQ_STUB"
run_plugin RATION_JQ="$JQ_STUB"
expect_check "unchanged snapshot was parsed more than once" test "$(wc -c < "$FAKE_HOME/jq-calls")" -eq 1
codex_jsonl >> "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
run_plugin RATION_JQ="$JQ_STUB"
expect_check "changed snapshot did not invalidate the parsed cache" test "$(wc -c < "$FAKE_HOME/jq-calls")" -eq 2

begin "unchanged Codex history without limits reuses its empty cache"
GH_STUB=""
mkdir -p "$FAKE_HOME/.codex/sessions/2026/08/01"
printf '%s\n' '{"type":"session_meta"}' \
  > "$FAKE_HOME/.codex/sessions/2026/08/01/rollout-test.jsonl"
make_counting_jq
run_plugin RATION_JQ="$JQ_STUB"
run_plugin RATION_JQ="$JQ_STUB"
expect_check "empty Codex result was parsed more than once" test "$(wc -c < "$FAKE_HOME/jq-calls")" -eq 1

begin "antigravity can set the title above a quieter codex quota"
GH_STUB=""
seed_codex_weekly_only_snapshot
make_agy_json
run_plugin
expect_contains "60% | size=12.5"

begin "no Copilot seat hides the section when Antigravity has data"
make_gh "echo 'HTTP 403: forbidden'; exit 1"
make_agy_json
run_plugin
expect_contains "**Antigravity**"
expect_not_contains "**Copilot**"
expect_not_contains "isn't enabled"

begin "expired sign-in shrinks to a section line when Antigravity has data"
make_gh "echo 'HTTP 401: Bad credentials'; exit 1"
make_agy_json
run_plugin
expect_contains "**Copilot**"
expect_contains "GitHub sign-in expired"
expect_contains "**Antigravity**"

begin "claude section renders plan limits for the signed-in account"
seed_personal_claude
run_plugin
expect_contains "**Claude**"
expect_contains "Personal · Max 5x | size=12"
expect_contains "5 hours:    [████████│█░░░░░░]  60% used"
expect_contains "Weekly:     [███░░░░░│░░░░░░░]  20% used"
expect_contains "Fable:      [██░░░░░░│░░░░░░░]  10% used"
expect_contains "me@example.com · fetched at"
expect_contains "● Claude 5 hours slightly over pace"
expect_contains "Open Claude usage | href=https://claude.ai/settings/usage"
expect_check "token reached curl's argv" sh -c "! grep -q tok-personal '$FAKE_HOME/curl-argv'"
expect_check "token reached the cache" sh -c "! grep -rq tok-personal '$FAKE_HOME/Library/Caches/ration'"

begin "claude shows each signed-in account and names the one off pace"
seed_personal_claude "$(claude_usage_json 10 5)"
seed_acme_claude
run_plugin
expect_contains "Personal · Max 5x | size=12"
expect_contains "Acme Corp · Team | size=12"
expect_contains "me@acme.example · fetched at"
expect_contains "● Claude Acme Corp 5 hours burning fast"
# The title follows the busiest quota across both accounts.
expect_contains "95% | size=12.5"

begin "claude takes the plan from the profile over a stale Keychain one"
seed_personal_claude
"$JQ" '.organization += {organization_type: "claude_pro", rate_limit_tier: "default_claude_ai"}' \
  <(claude_profile_json me@example.com "Octo Cat") \
  | { cat; echo 200; } > "$FAKE_HOME/claude-api/tok-personal/profile"
run_plugin
expect_contains "Personal · Pro | size=12"
expect_not_contains "Max 5x"

begin "claude ignores Keychain items that aren't Claude Code sign-ins"
seed_personal_claude
mkdir -p "$FAKE_HOME/keychain"
printf '{}\n' > "$FAKE_HOME/keychain/Claude Safe Storage"
run_plugin
expect_not_contains "Claude Safe Storage"
expect_check "a non-credential item was read as an account" test "$(grep -c '^[^-].*| size=12$' <<< "$OUTPUT")" -eq 1

begin "claude asks at most once per interval"
seed_personal_claude
run_plugin
run_plugin
expect_check "second refresh called the API again" test "$(grep -c '/usage' "$FAKE_HOME/curl-argv")" -eq 1
expect_contains "60% used"

begin "an expired Claude usage token does not report a sign-in failure"
EXPIRES_MS=1000 seed_personal_claude
run_plugin
expect_contains "Personal · Max 5x | size=12"
expect_contains "Usage token expired · run /usage in this account's Claude Code"
expect_check "expired token was sent anyway" test ! -e "$FAKE_HOME/curl-argv"

begin "a blanked Claude token warns even with cached limits"
seed_personal_claude
mkdir -p "$FAKE_HOME/Library/Caches/ration"
# shellcheck disable=SC2016
"$JQ" -cn --argjson usage "$(claude_usage_json 40 30)" --argjson profile "$(claude_profile_json me@example.com x)" \
  '{subscription: "max", tier: "default_claude_max_5x", profile: $profile, usage: $usage}' \
  > "$FAKE_HOME/Library/Caches/ration/claude.json"
touch -t 202001010000 "$FAKE_HOME/Library/Caches/ration/claude.json"
EXPIRES_MS=0 seed_claude_account "Claude Code-credentials" "" max default_claude_max_5x me@example.com x
run_plugin
expect_contains "40% used"
expect_contains "Signed out · run /login in this account's Claude Code"
expect_contains "me@example.com · cached from"
expect_check "blank token reached the API" test ! -e "$FAKE_HOME/curl-argv"

begin "a blanked Claude token without a cache keeps the plan"
EXPIRES_MS=0 seed_claude_account "Claude Code-credentials" "" max default_claude_max_5x me@example.com x
run_plugin
expect_contains "Personal · Max 5x | size=12"
expect_contains "Signed out · run /login in this account's Claude Code"

begin "a live Claude token wins over a blanked item under the same service"
seed_personal_claude "$(claude_usage_json 70 40)"
mv "$FAKE_HOME/keychain/Claude Code-credentials" "$FAKE_HOME/keychain/Claude Code-credentials#user"
printf '{"claudeAiOauth": {"accessToken": "", "expiresAt": 0, "subscriptionType": "max"}}\n' \
  > "$FAKE_HOME/keychain/Claude Code-credentials#unknown"
run_plugin
expect_contains "70% used"
expect_contains "me@example.com · fetched at"
expect_not_contains "Signed out"
expect_check "one service showed up as two accounts" test "$(grep -c 'Personal · Max 5x | size=12' <<< "$OUTPUT")" -eq 1

begin "Claude shares fetched usage with other Macs and never the token"
seed_personal_claude
"$JQ" -c '.account.uuid = "acct-1" | .organization.uuid = "org-1"' \
  <(claude_profile_json me@example.com "Octo Cat") \
  | { cat; echo 200; } > "$FAKE_HOME/claude-api/tok-personal/profile"
run_plugin RATION_SHARE_DIR="$FAKE_HOME/share"
expect_check "fetched Claude usage was not shared" test -s "$FAKE_HOME/share/claude-acct-1-org-1"
expect_check "the shared Claude file holds the token" \
  bash -c "! grep -q tok-personal '$FAKE_HOME/share/claude-acct-1-org-1'"

begin "an expired Claude token shows another Mac's newer usage"
EXPIRES_MS=1000 seed_personal_claude
mkdir -p "$FAKE_HOME/Library/Caches/ration" "$FAKE_HOME/share"
profile="$("$JQ" -c '.account.uuid = "acct-1" | .organization.uuid = "org-1"' \
  <(claude_profile_json me@example.com x))"
# shellcheck disable=SC2016
"$JQ" -cn --argjson usage "$(claude_usage_json 40 30)" --argjson profile "$profile" \
  '{subscription: "max", tier: "default_claude_max_5x", profile: $profile, usage: $usage}' \
  > "$FAKE_HOME/Library/Caches/ration/claude.json"
touch -t 202001010000 "$FAKE_HOME/Library/Caches/ration/claude.json"
# shellcheck disable=SC2016
printf '%s\n%s\n' "$(date +%s)" "$("$JQ" -cn --argjson usage "$(claude_usage_json 70 55)" \
  --argjson profile "$profile" \
  '{subscription: "max", tier: "default_claude_max_5x", profile: $profile, usage: $usage}')" \
  > "$FAKE_HOME/share/claude-acct-1-org-1"
run_plugin RATION_SHARE_DIR="$FAKE_HOME/share"
expect_contains " 70% used"
expect_contains "me@example.com · fetched by another Mac at"
expect_not_contains "40% used"
expect_not_contains "cached from"

begin "a rejected Claude token falls back to the cached limits"
seed_personal_claude
mkdir -p "$FAKE_HOME/Library/Caches/ration"
# shellcheck disable=SC2016
"$JQ" -cn --argjson usage "$(claude_usage_json 40 30)" --argjson profile "$(claude_profile_json me@example.com x)" \
  '{subscription: "max", tier: "default_claude_max_5x", profile: $profile, usage: $usage}' \
  > "$FAKE_HOME/Library/Caches/ration/claude.json"
touch -t 202001010000 "$FAKE_HOME/Library/Caches/ration/claude.json"
printf '{"error": "unauthorized"}\n401\n' > "$FAKE_HOME/claude-api/tok-personal/usage"
run_plugin
expect_contains "40% used"
expect_contains "Usage token rejected · run /usage in this account's Claude Code"
expect_contains "me@example.com · cached from"

begin "an expired work token keeps cached usage beside a live personal account"
seed_personal_claude "$(claude_usage_json 10 5)"
seed_acme_claude
run_plugin
# Expire only the work token and age its cache past the polling interval.
EXPIRES_MS=1000 seed_acme_claude
touch -t 202001010000 "$FAKE_HOME/Library/Caches/ration/claude-1a2b3c4d.json"
run_plugin
expect_contains "Personal · Max 5x | size=12"
expect_contains "me@example.com · fetched at"
expect_contains "Acme Corp · Team | size=12"
expect_contains "95% used"
expect_contains "me@acme.example · cached from"
expect_not_contains "Usage token expired"
expect_check "expired work token reached the API again" test "$(grep -c '/usage' "$FAKE_HOME/curl-argv")" -eq 2

begin "a rate-limited Claude API without a cache explains itself"
seed_personal_claude '{"error": "rate_limited"}' 429
run_plugin
expect_contains "Personal · Max 5x | size=12"
expect_contains "Claude usage API answered HTTP 429"
expect_not_contains "% used"

begin "a cached Claude window past its reset is unavailable"
seed_personal_claude '{}' 503
mkdir -p "$FAKE_HOME/Library/Caches/ration"
# shellcheck disable=SC2016
"$JQ" -cn --argjson usage "$(claude_usage_json 90 30 | sed 's/"resets_at": "[^"]*"/"resets_at": "2020-01-01T00:00:00+00:00"/g')" \
  '{subscription: "max", tier: "", profile: {}, usage: $usage}' \
  > "$FAKE_HOME/Library/Caches/ration/claude.json"
touch -t 202001010000 "$FAKE_HOME/Library/Caches/ration/claude.json"
run_plugin
expect_contains "5 hours: usage unavailable"
expect_not_contains "90% used"
expect_contains "Personal · Max | size=12"

pin_menubar_source() {
  mkdir -p "$FAKE_HOME/.config/ration"
  printf '%s\n' "$1" > "$FAKE_HOME/.config/ration/menubar-source"
}

begin "menu bar source picker offers every set-up provider"
make_gh_ok
seed_codex_snapshot
run_plugin
expect_contains "Indicator: Busiest quota |"
expect_contains "--Busiest quota | bash="
expect_contains "--Codex | size=12"
expect_contains "--Busiest limit |"
expect_contains "--5 hours |"
expect_contains "--Weekly |"
# Each tool sits in its own section instead of repeating its name per row.
expect_contains "-----"
expect_not_contains "--Codex · "
expect_not_contains "---5 hours"
expect_not_contains "---Weekly"
expect_contains "param1=--set-menubar-source param2=copilot"
expect_contains "param1=--set-menubar-source param2=codex"
expect_contains "param1=--set-menubar-source param2=codex:5-hours"
expect_contains "param1=--set-menubar-source param2=codex:weekly"
# Antigravity isn't set up here, so pinning to it would be a dead choice.
expect_not_contains "param2=antigravity"
# The default sits on "auto", and clicks must not open a terminal window.
expect_contains "param2=auto terminal=false refresh=true checked=true"

begin "clicking a source persists it and shows that tool in the menu bar"
make_gh_ok
seed_codex_snapshot
OUTPUT="$(env HOME="$FAKE_HOME" RATION_JQ="$JQ" "$PLUGIN" --set-menubar-source codex 2>/dev/null)"
expect_check "click wrote no config file" test -s "$FAKE_HOME/.config/ration/menubar-source"
expect_check "click printed a menu instead of exiting quietly" test -z "$OUTPUT"
run_plugin
# Copilot is the busiest at 25%, but Codex is pinned, so its 60% wins the title.
# The mark replaces both the gauge and the name; the tooltip still spells it out.
expect_contains "60% | size=12.5 templateImage="
expect_not_contains "Codex 60% |"
expect_not_contains "sfimage=gauge tooltip="
expect_contains 'tooltip="Ration · Codex 60% used · 5 hours slightly over pace"'
expect_contains "param2=codex terminal=false refresh=true checked=true tooltip="
# The dropdown header still reports across every provider.
expect_contains "● Codex 5 hours slightly over pace"
expect_contains "**Copilot**"

begin "selecting the Codex five-hour limit drives the menu bar"
make_gh_ok
seed_codex_snapshot
pin_menubar_source codex:5-hours
run_plugin
expect_contains "60% | size=12.5 templateImage="
expect_contains 'tooltip="Ration · Codex 60% used · 5 hours slightly over pace"'
expect_contains "param2=codex:5-hours terminal=false refresh=true checked=true"
expect_contains "Indicator: Codex · 5 hours |"
expect_not_contains "param2=codex:weekly terminal=false refresh=true checked=true"

begin "a Codex window saved under its old id still drives the menu bar"
make_gh_ok
seed_codex_snapshot
pin_menubar_source codex-weekly
run_plugin
expect_contains "25% | size=12.5 templateImage="
expect_contains 'tooltip="Ration · Codex 25% used · On pace"'
expect_contains "param2=codex:weekly terminal=false refresh=true checked=true"
expect_contains "Indicator: Codex · Weekly |"
expect_not_contains "param2=codex:5-hours terminal=false refresh=true checked=true"

begin "Codex with a single window keeps one picker entry"
GH_STUB=""
seed_codex_weekly_only_snapshot
run_plugin
expect_contains "--Codex | bash="
expect_not_contains "param2=codex:5-hours"
expect_not_contains "param2=codex:weekly"

begin "Antigravity limits can be pinned like any other tool's"
GH_STUB=""
make_agy "cat <<'JSON'
$(agy_json)
JSON"
pin_menubar_source antigravity:gemini
run_plugin
expect_contains "Indicator: Antigravity · Gemini |"
expect_contains "--Antigravity | size=12"
expect_contains "param2=antigravity:gemini terminal=false refresh=true checked=true"

begin "a missing pinned Codex window reports no quota data"
GH_STUB=""
seed_codex_weekly_only_snapshot
pin_menubar_source codex-5-hours
run_plugin
expect_contains "? | size=12.5"
expect_contains "tooltip=\"Ration · Codex No quota data\""
expect_not_contains "param2=codex:5-hours terminal=false refresh=true checked=true"

begin "pinned provider colors the menu bar by its own pace, not the worst"
make_gh_ok 5 50
seed_codex_weekly_only_snapshot
pin_menubar_source codex
run_plugin
# Codex sits at 2% used, so the title stays uncolored despite Copilot burning.
expect_contains "2% | size=12.5 templateImage="
expect_contains "● Burning through the ration · may run out before reset"

begin "pinning Claude follows its busiest account"
make_gh_ok
seed_personal_claude
pin_menubar_source claude
run_plugin
expect_contains "60% | size=12.5 templateImage="
expect_contains 'tooltip="Ration · Claude 60% used · 5 hours slightly over pace"'
expect_contains "param2=claude terminal=false refresh=true checked=true"
expect_contains "Indicator: Claude |"

begin "a burning pinned provider keeps the warning glyph over its mark"
GH_STUB=""
make_agy "echo '$(agy_exhausted_json)'"
pin_menubar_source antigravity
run_plugin
# Red must not rely on color alone, so the triangle wins the icon slot, and
# the name comes back, since the mark is no longer there to identify the tool.
expect_contains "Antigravity 100% | size=12.5 color="
expect_contains "sfimage=exclamationmark.triangle"
expect_not_contains "templateImage= "

begin "pinned provider with no data still offers a way back"
GH_STUB=""
seed_codex_snapshot
pin_menubar_source copilot
run_plugin
expect_contains "? | size=12.5"
expect_contains "param2=copilot terminal=false refresh=true checked=true"
expect_contains "param2=auto terminal=false refresh=true"

begin "an unknown pinned source falls back to the busiest quota"
make_gh_ok
pin_menubar_source dropped-provider
run_plugin
expect_contains "25% | size=12.5"
expect_contains "param2=auto terminal=false refresh=true checked=true"

seed_two_claude_accounts() {
  seed_personal_claude
  seed_acme_claude
}

begin "picker offers each Claude account when two are signed in"
seed_two_claude_accounts
run_plugin
expect_contains "--Claude | size=12"
expect_contains "--Busiest account | bash="
expect_contains "--Each account | bash="
expect_contains "--Personal | bash="
expect_contains "--Acme Corp | bash="
expect_contains "param2=claude-default terminal=false"
expect_contains "param2=claude-1a2b3c4d terminal=false"
expect_contains "param2=claude-each terminal=false"

begin "a single Claude account offers only its limits"
seed_personal_claude
run_plugin
expect_contains "--Claude | size=12"
expect_contains "--Busiest limit | bash="
expect_contains "--5 hours | bash="
expect_contains "param2=claude:5-hours terminal=false"
expect_contains "param2=claude:weekly terminal=false"
expect_not_contains "--Limit | size=12"
expect_not_contains "param2=claude-each"
expect_not_contains "param2=claude-default"

begin "a single Claude account without data keeps one picker entry"
seed_claude_account "Claude Code-credentials" tok-personal max default_claude_max_5x \
  me@example.com "" "{}"
run_plugin
expect_contains "--Claude | bash="

begin "pinning one Claude account shows only its quota"
seed_two_claude_accounts
pin_menubar_source claude-default
run_plugin
# Acme's 95% is busier, but Personal is pinned, so its 60% wins the title.
expect_contains "60% | size=12.5"
expect_contains 'tooltip="Ration · Claude Personal 60% used · '
expect_contains "Indicator: Claude · Personal |"
expect_contains "param2=claude-default terminal=false refresh=true checked=true"
# The dropdown still reports both accounts.
expect_contains "Acme Corp · Team | size=12"

begin "all providers show their usage and separate Claude accounts"
seed_two_claude_accounts
seed_codex_snapshot
pin_menubar_source all
run_plugin
expect_contains "Indicator: All providers |"
expect_contains "param2=all terminal=false refresh=true checked=true"
expect_contains ":sun.max.fill: Claude: :person.crop.circle: Personal · :building.2.crop.circle: Team/Enterprise"
expect_contains "templateImage="
expect_contains ":person.crop.circle:60 :building.2.crop.circle:95% | size=12.5"
expect_contains 'tooltip="Ration · Codex 60% · Claude Personal 60% · Claude Acme Corp 95% used · '

begin "all providers can show the weekly limit"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_acme_claude
seed_codex_snapshot
pin_menubar_source all:weekly
run_plugin
expect_contains "Indicator: All providers · Weekly |"
expect_contains "param2=all:weekly terminal=false refresh=true checked=true"
expect_contains "param2=all:5-hours terminal=false refresh=true"
expect_contains ":person.crop.circle:30 :building.2.crop.circle:20% | size=12.5"
expect_contains 'tooltip="Ration · Codex 25% · Claude Personal 30% · Claude Acme Corp 20% used · weekly · '

begin "all providers can show the five-hour limit"
seed_two_claude_accounts
seed_codex_snapshot
pin_menubar_source all:5-hours
run_plugin
expect_contains "Indicator: All providers · 5 hours |"
expect_contains "param2=all:5-hours terminal=false refresh=true checked=true"
expect_contains ":person.crop.circle:60 :building.2.crop.circle:95% | size=12.5"

begin "all-provider limit without matching data reports no quota data"
seed_codex_snapshot
pin_menubar_source all:fable
run_plugin
expect_contains 'tooltip="Ration · No quota data"'
expect_contains "? | size=12.5"

begin "split items show separate providers and share the weekly window"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_acme_claude
seed_codex_snapshot
pin_menubar_source all:weekly
touch "$FAKE_HOME/.config/ration/split-indicators"
run_plugin
expect_contains "25% | size=12.5 templateImage="
expect_not_contains ":person.crop.circle:30 :building.2.crop.circle:20% |"
expect_contains "Indicator: All providers · Weekly |"
run_plugin RATION_SPLIT_ROLE=claude
expect_contains ":person.crop.circle:30% · :building.2.crop.circle:20% | size=12.5"
expect_contains "templateImage="
expect_contains 'tooltip="Ration · Claude Personal 30% · Acme Corp 20% used · '
expect_contains "Indicator: All providers · Weekly |"

begin "Team and Enterprise accounts sharing an icon show their names"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_acme_claude
seed_claude_account "Claude Code-credentials-5e6f7a8b" tok-globex enterprise \
  default_claude_enterprise me@globex.example "Globex" "$(claude_usage_json 40 10)"
pin_menubar_source all:weekly
run_plugin
expect_contains ":person.crop.circle:30 Acme Corp20 Globex10% | size=12.5"
touch "$FAKE_HOME/.config/ration/split-indicators"
run_plugin RATION_SPLIT_ROLE=claude
expect_contains ":person.crop.circle:30% · Acme Corp20% · Globex10% | size=12.5"

begin "a Team plan with a tier suffix keeps the building icon"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_claude_account "Claude Code-credentials-1a2b3c4d" tok-work team \
  default_claude_team_5x me@acme.example "Acme Corp" "$(claude_usage_json 95 20)"
pin_menubar_source all:weekly
run_plugin
expect_contains "Acme Corp · Team 5x | size=12"
expect_contains ":person.crop.circle:30 :building.2.crop.circle:20% | size=12.5"

begin "two personal accounts keep their icons when names can't tell them apart"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_claude_account "Claude Code-credentials-9f8e7d6c" tok-pro pro \
  default_claude_pro me@pro.example "Pro Cat" "$(claude_usage_json 40 15)"
pin_menubar_source all:weekly
run_plugin
expect_contains ":person.crop.circle:30 :person.crop.circle:15% | size=12.5"
expect_not_contains "Personal30"

begin "showing each Claude account puts both numbers in the menu bar"
seed_two_claude_accounts
pin_menubar_source claude-each
run_plugin
expect_contains "P 60% · A 95% | size=12.5"
expect_contains 'tooltip="Ration · Claude Personal 60% · Acme Corp 95% used · Acme Corp 5 hours burning fast"'
expect_contains "Indicator: Claude · each account |"
# Acme is burning, so the warning glyph takes the icon slot.
expect_contains "sfimage=exclamationmark.triangle"

begin "the account and limit choices each keep their own checkmark"
seed_personal_claude "$(claude_usage_json 60 30)"
seed_acme_claude
pin_menubar_source claude-each:weekly
run_plugin
expect_contains "--Limit | size=12"
expect_contains "param2=claude-each:weekly terminal=false refresh=true checked=true"
# Each account row keeps the chosen limit; each limit row keeps the account.
expect_contains "param2=claude-default:weekly terminal=false"
expect_contains "param2=claude-each:5-hours terminal=false"
expect_contains "param2=claude-each terminal=false"
expect_check "more than the account and limit rows were checked" \
  test "$(grep -c 'checked=true' <<< "$OUTPUT")" -eq 2
expect_contains "Indicator: Claude · each account · Weekly |"
# Personal is at 30% weekly and Acme at 20%, not their busiest 60% and 95%.
expect_contains "P 30% · A 20% | size=12.5"

begin "one account on one limit shows only that number"
seed_two_claude_accounts
pin_menubar_source claude-1a2b3c4d:5-hours
run_plugin
expect_contains "Indicator: Claude · Acme Corp · 5 hours |"
expect_contains "95% | size=12.5"
expect_contains "param2=claude-1a2b3c4d:5-hours terminal=false refresh=true checked=true"

begin "an account without the chosen limit drops out of the side-by-side view"
seed_personal_claude
seed_acme_claude "$(claude_usage_json 95 20 | "$JQ" -c 'del(.limits)')"
pin_menubar_source claude-each:fable
run_plugin
expect_contains "Indicator: Claude · each account · Fable |"
# Personal reports Fable at 10%; Acme has no Fable limit, so it isn't shown.
expect_contains "P 10% | size=12.5"
expect_not_contains "A 95%"

begin "a pinned Claude account that signed out reports no quota data"
seed_personal_claude
pin_menubar_source claude-1a2b3c4d
run_plugin
expect_contains "Indicator: Claude · signed out |"
expect_contains "? | size=12.5"

set_providers() {
  mkdir -p "$FAKE_HOME/.config/ration"
  printf '%s\n' "$@" > "$FAKE_HOME/.config/ration/providers"
}

begin "providers file hides unlisted providers without fetching them"
make_gh "touch '$FAKE_HOME/gh-called'; echo '$(copilot_json 75 750)'"
make_agy "touch '$FAKE_HOME/agy-called'; cat <<'JSON'
$(agy_json)
JSON"
seed_codex_snapshot
set_providers codex " claude "
run_plugin
expect_contains "**Codex**"
expect_not_contains "**Copilot**"
expect_not_contains "**Antigravity**"
expect_not_contains "param2=copilot"
expect_not_contains "param2=antigravity"
expect_check "hidden Copilot was still fetched" test ! -e "$FAKE_HOME/gh-called"
expect_check "hidden Antigravity was still fetched" test ! -e "$FAKE_HOME/agy-called"

begin "a pin to a hidden provider falls back to the busiest quota"
make_gh_ok
seed_codex_snapshot
set_providers copilot
pin_menubar_source codex-weekly
run_plugin
expect_contains "25% | size=12.5"
expect_not_contains "**Codex**"
expect_contains "param2=auto terminal=false refresh=true checked=true"

begin "a providers file naming nothing known shows every provider"
make_gh_ok
seed_codex_snapshot
set_providers copliot
run_plugin
expect_contains "**Copilot**"
expect_contains "**Codex**"

# Vertex AI: a config, a gcloud stub that mints token "vtok", and a
# Monitoring response under claude-api/vtok/timeSeries (the curl stub keys
# responses by token and the URL's last segment).
make_gcloud() {
  GCLOUD_STUB="$TMP/gcloud-$RANDOM"
  printf '#!/bin/bash\necho vtok\n' > "$GCLOUD_STUB"
  chmod +x "$GCLOUD_STUB"
}

seed_vertex_config() {
  local today
  today="$(date -u +%Y-%m-%d)"
  mkdir -p "$FAKE_HOME/.config/ration"
  cat > "$FAKE_HOME/.config/ration/vertex" <<EOF
project=p
gcloud_config=$FAKE_HOME/gcloud
currency=NT\$
usd_rate=10
budget=1000
credit_total=1000
credit_start=$(date -u -v-100d +%Y-%m-%d)
credit_end=$(date -u -v+100d +%Y-%m-%d)
credit_left=900
credit_left_at=$today
price=gemini-4-neon 3 15
EOF
}

# One million Neon input and output tokens today (US$18) and 5,000 tokens
# on a model the config doesn't price.
seed_vertex_response() {
  local now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$FAKE_HOME/claude-api/vtok"
  printf '%s\n200\n' "{\"timeSeries\":[
    {\"resource\":{\"labels\":{\"model_user_id\":\"gemini-4-neon\"}},\"metric\":{\"labels\":{\"type\":\"input\"}},\"points\":[{\"interval\":{\"endTime\":\"$now\"},\"value\":{\"int64Value\":\"1000000\"}}]},
    {\"resource\":{\"labels\":{\"model_user_id\":\"gemini-4-neon\"}},\"metric\":{\"labels\":{\"type\":\"output\"}},\"points\":[{\"interval\":{\"endTime\":\"$now\"},\"value\":{\"int64Value\":\"1000000\"}}]},
    {\"resource\":{\"labels\":{\"model_user_id\":\"gemini-3.8-flash\"}},\"metric\":{\"labels\":{\"type\":\"input\"}},\"points\":[{\"interval\":{\"endTime\":\"$now\"},\"value\":{\"int64Value\":\"5000\"}}]}]}" \
    > "$FAKE_HOME/claude-api/vtok/timeSeries"
}

begin "vertex prices Monitoring tokens against the credit and the budget"
make_gcloud
make_curl
seed_vertex_config
seed_vertex_response
set_providers vertex
run_plugin
expect_contains "**Vertex AI**"
# US$18 at 10 to the dollar leaves 720 of 1000: 28% of the credit used,
# with half the trial gone, and 180 of a 1000 budget this month.
expect_contains "Credit:     [████░░░░│░░░░░░░]  28% used"
expect_contains "Ends $(date -j -v+100d '+%-d %b') 00:00"
expect_contains "Month:"
expect_contains "18% used"
expect_contains "Resets 1 "
expect_contains "≈ NT\$720 credit left · NT\$180 of NT\$1000 this month · +5k tokens on unpriced models"
expect_contains "Vertex fetched at"
expect_check "access token stays out of curl's argv" sh -c \
  "! grep -q vtok '$FAKE_HOME/curl-argv'"

begin "vertex falls back to its ledger when Monitoring fails"
make_gcloud
make_curl
seed_vertex_config
printf '%s\tgemini-4-neon\toutput\t1000000\n' "$(date -u +%Y-%m-%d)" \
  > "$FAKE_HOME/.config/ration/vertex-ledger.tsv"
touch -t 202601010000 "$FAKE_HOME/.config/ration/vertex-ledger.tsv"
set_providers vertex
run_plugin
# US$15 from the ledger: 750 left, 25% used.
expect_contains "25% used"
expect_contains "cached from"

begin "vertex without a config stays out of the menu"
make_gh_ok
set_providers copilot vertex
run_plugin
expect_contains "**Copilot**"
expect_not_contains "**Vertex AI**"

begin "all providers implement the shared lifecycle contract"
expect_check "provider registry is missing" grep -qF \
  'PROVIDERS=("copilot" "codex" "claude" "antigravity" "vertex")' "$PLUGIN"
for provider in copilot codex claude antigravity vertex; do
  contract_ok=true
  for hook in fetch export postprocess label logo has_data rows update_header render takeover settings present welcome; do
    grep -qE "^${provider}_${hook}\\(\\)" "$PLUGIN" || contract_ok=false
  done
  expect_check "${provider} provider contract is incomplete" test "$contract_ok" = true
done
expect_check "welcome menu bypasses shared takeover chrome" sh -c \
  "sed -n '/^print_welcome_menu()/,/^}/p' '$PLUGIN' | grep -q 'print_takeover_menu'"

begin "installer reproduces an isolated per-user setup"
PLUGIN_DIR="$FAKE_HOME/custom swiftbar plugins"
mkdir -p "$PLUGIN_DIR" "$FAKE_HOME/.quotapace-helpers"
touch "$PLUGIN_DIR/ration.5m.sh" "$PLUGIN_DIR/quotapace.5m.sh" "$FAKE_HOME/.quotapace-helpers/legacy"
OUTPUT="$(cd /private/tmp && HOME="$FAKE_HOME" SWIFTBAR_PLUGIN_DIR="$PLUGIN_DIR" "$ROOT/install.sh")"
expect_contains "Plugin: $PLUGIN_DIR/ration.1m.sh"
expect_check "installed plugin is executable" test -x "$PLUGIN_DIR/ration.1m.sh"
expect_check "installed helper is executable" test -x "$FAKE_HOME/.ration-helpers/ration-login.sh"
expect_check "installed plugin matches the checkout" cmp -s "$PLUGIN" "$PLUGIN_DIR/ration.1m.sh"
expect_check "installed helper matches the checkout" cmp -s \
  "$ROOT/helpers/ration-login.sh" "$FAKE_HOME/.ration-helpers/ration-login.sh"
expect_check "five-minute plugin was removed" test ! -e "$PLUGIN_DIR/ration.5m.sh"
expect_check "legacy plugin was removed" test ! -e "$PLUGIN_DIR/quotapace.5m.sh"
expect_check "legacy helper directory was removed" test ! -e "$FAKE_HOME/.quotapace-helpers"

# ---------------------------------------------------------------------------

echo
echo "passed ${PASS}, failed ${FAIL}"
[[ $FAIL -eq 0 ]]
