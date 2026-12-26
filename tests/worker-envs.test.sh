#!/usr/bin/env bash
# The worker_envs setting of deploy.yml: a project whose one worker serves
# several environments names the environments whose deploy updates it. Runs
# the real worker and SSR update scripts with a fake `aws` that records its
# calls. With the setting, a deploy of another environment makes no call for
# the worker; without it, every deploy updates the worker, as before.
#
#   bash tests/worker-envs.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/worker-envs-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/aws" <<'EOF_AWS'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ "$1 $2" = "lambda update-function-code" ] && echo 42
exit 0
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
for s in ssr worker; do
  [ -s "$TMP/$s.sh" ] || { echo "FAIL could not extract the $s script"; exit 1; }
done

failed=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
status=0
run() { # <script> [VAR=value...]: sets $status, the output lands in $TMP/out
  local script="$1"
  shift
  : > "$TMP/log"
  status=0
  env -u WORKER_ENVS PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" ARTIFACT_BUCKET=art \
    COMMIT_SHA=abc PROJECT_ID=p "$@" bash "$TMP/$script.sh" > "$TMP/out" 2>&1 || status=$?
}
calls() { wc -l < "$TMP/log" | tr -d ' '; }
updates() { grep -c '^lambda update-function-code' "$TMP/log" || true; }
updated_worker() {
  [ "$status $(updates)" = "0 1" ] \
    && grep -qF -- "--function-name p-worker --s3-bucket art --s3-key builds/abc/worker.zip" "$TMP/log"
}
left_alone() { # <environment> <list>: no aws call at all, and the run says why
  [ "$status $(calls)" = "0 0" ] \
    && grep -qF "::notice title=Worker not updated::this deploy is $1 and only a deploy to $2 updates the worker" "$TMP/out"
}

for e in dev staging; do
  run worker ENV="$e" WORKER_ENVS=prod
  check "prod only, $e deploy: the worker is left alone" left_alone "$e" prod
done
run worker ENV=prod WORKER_ENVS=prod
check "prod only, prod deploy: the worker is updated" updated_worker

for e in dev staging prod; do
  run worker ENV="$e"
  check "no setting, $e deploy: the worker is updated" updated_worker
  run worker ENV="$e" WORKER_ENVS=
  check "empty setting, $e deploy: the worker is updated" updated_worker
done

for e in staging prod; do
  run worker ENV="$e" WORKER_ENVS="staging, prod"
  check "a list with a space, $e deploy: the worker is updated" updated_worker
done
run worker ENV=dev WORKER_ENVS="staging, prod"
check "a list with a space, dev deploy: the worker is left alone" left_alone dev staging,prod
run worker ENV=prod WORKER_ENVS=preprod
check "a name that only contains the environment does not match" left_alone prod preprod

run ssr ENV=dev WORKER_ENVS=prod
check "the setting does not touch the site: dev still updates its SSR Lambda" \
  grep -qF -- "--function-name p_dev_website_ssr" "$TMP/log"
(( failed == 0 ))
