#!/usr/bin/env bash
# Runs build.yml's real "Report the result to Forgejo" script with a fake
# `curl`: with the token it posts this commit's status, without the token (a
# repository that set only FORGEJO_REPO) it does nothing and does not fail.
#
#   bash tests/forgejo-status.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/forgejo-status-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'EOF_CURL'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
exit "${FAKE_EXIT:-0}"
EOF_CURL
chmod +x "$TMP/bin/curl"

STEP="Report the result to Forgejo"
awk -v step="$STEP" '
  index($0, "- name: " step) { found = 1; next }
  found && !inrun && /^[[:space:]]*run: \|[[:space:]]*$/ { inrun = 1; match($0, /^[[:space:]]*/); base = RLENGTH; next }
  inrun { if ($0 ~ /^[[:space:]]*$/) { print ""; next }
          match($0, /^[[:space:]]*/); if (RLENGTH <= base) exit
          print substr($0, base + 3) }
' "$ROOT/.github/workflows/build.yml" > "$TMP/step.sh"
[ -s "$TMP/step.sh" ] || { echo "FAIL could not extract the step"; exit 1; }
# GitHub fills these in before the script runs.
# shellcheck disable=SC2016 # a literal ${{ in the extracted script
sed -i.bak -e 's/\${{ job.status }}/success/g' -e 's/\${{ [a-z._]* }}/x/g' "$TMP/step.sh"

failed=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
status=0
run() { # <token> [VAR=value...]: sets $status, the calls land in $TMP/log
  local token="$1"
  shift
  : > "$TMP/log"
  status=0
  env PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" FORGEJO_STATUS_TOKEN="$token" FORGEJO_URL=https://forgejo.test/ \
    FORGEJO_REPO=org/repo COMMIT_SHA=abc "$@" bash -eo pipefail "$TMP/step.sh" > "$TMP/out" 2>&1 || status=$?
}

run fake-token
check "with the token: succeeds" test "$status" = 0
check "posts the status of this commit" grep -qF -- "https://forgejo.test/api/v1/repos/org/repo/statuses/abc" "$TMP/log"
check "as the bot" grep -qF -- "Authorization: token fake-token" "$TMP/log"
check "with the job's result" grep -qF -- '"state":"success"' "$TMP/log"
run fake-token FAKE_EXIT=22
check "Forgejo unreachable: a warning, no failure" test "$status $(grep -c '^::warning::' "$TMP/out")" = "0 1"
run ""
check "without the token: no call, no failure" test "$status $(wc -l < "$TMP/log" | tr -d ' ')" = "0 0"
exit "$failed"
