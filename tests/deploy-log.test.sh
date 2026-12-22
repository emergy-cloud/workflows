#!/usr/bin/env bash
# Runs deploy.yml's two real Lambda update scripts with a fake `aws` that, like
# the real one, answers update-function-code with the whole function
# configuration, environment variables included. None of those values may reach
# the log: anyone who can read the repository can read it, and GitHub masks
# only the values stored as GitHub secrets. An AWS error must still be shown,
# and a busy worker must still be retried.
#
#   bash tests/deploy-log.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/deploy-log-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
CANARY=canary-value-of-a-secret
mkdir -p "$TMP/bin"
# FAKE_BUSY: how many updates answer "in progress" first. FAKE_ERROR: the
# message every update fails with.
cat > "$TMP/bin/aws" <<'EOF_AWS'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ "$1 $2" = "lambda update-function-code" ] || exit 0
if [ -n "${FAKE_ERROR:-}" ]; then echo "$FAKE_ERROR" >&2; exit 254; fi
if [ "$(grep -c '^lambda update-function-code' "$FAKE_LOG")" -le "${FAKE_BUSY:-0}" ]; then
  echo "An error occurred (ResourceConflictException): an update is in progress" >&2
  exit 254
fi
case " $* " in
  *" --query Version "*) echo 42 ;;
  *) echo "{\"FunctionName\":\"f\",\"Version\":\"42\",\"Environment\":{\"Variables\":{\"API_KEY\":\"$CANARY\"}}}" ;;
esac
EOF_AWS
chmod +x "$TMP/bin/aws"

extract() { # <step name>: the step's run: block, unindented
  awk -v step="$1" '
    index($0, "- name: " step) { found = 1; next }
    found && !inrun && /^[[:space:]]*run: \|[[:space:]]*$/ { inrun = 1; match($0, /^[[:space:]]*/); base = RLENGTH; next }
    inrun { if ($0 ~ /^[[:space:]]*$/) { print ""; next }
            match($0, /^[[:space:]]*/); if (RLENGTH <= base) exit
            print substr($0, base + 3) }
  ' "$ROOT/.github/workflows/deploy.yml"
}
extract "Update SSR Lambda" > "$TMP/ssr.sh"
extract "Update control-plane worker Lambda" > "$TMP/worker.sh"

failed=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
status=0
run() { # <script> [VAR=value...]: sets $status, the output lands in $TMP/out
  local script="$1"
  shift
  : > "$TMP/log"
  status=0
  env PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" CANARY="$CANARY" ARTIFACT_BUCKET=art \
    COMMIT_SHA=abc PROJECT_ID=p ENV=prod "$@" bash "$TMP/$script.sh" > "$TMP/out" 2>&1 || status=$?
}
no_secret() { ! grep -qF -- "$CANARY" "$TMP/out"; }
updates() { grep -c '^lambda update-function-code' "$TMP/log"; }

for s in ssr worker; do
  zip="$s.zip"; [ "$s" = worker ] || zip=server.zip
  [ -s "$TMP/$s.sh" ] || { echo "FAIL could not extract the $s script"; exit 1; }
  run "$s"
  check "$s: succeeds" test "$status" = 0
  check "$s: publishes $zip of this build" grep -qF -- "--s3-key builds/abc/$zip --publish" "$TMP/log"
  check "$s: no environment variable in the log" no_secret
  check "$s: prints the published version" grep -qx 42 "$TMP/out"
  run "$s" FAKE_ERROR="An error occurred (AccessDeniedException): not authorized"
  check "$s: an AWS error fails the step" test "$status" != 0
  check "$s: and is in the log" grep -qF AccessDeniedException "$TMP/out"
done
run worker FAKE_BUSY=2
check "worker: retried while busy" test "$status $(updates)" = "0 3"
check "worker: no environment variable in the log after a retry" no_secret
run worker FAKE_BUSY=99
check "worker: gives up after 6 attempts" test "$status $(updates)" = "1 6"
(( failed == 0 ))
