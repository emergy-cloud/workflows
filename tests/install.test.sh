#!/usr/bin/env bash
# Tests scripts/install.sh end to end on scratch target repositories: both
# modes write exactly their files (never ci.yml, claude.yml or anything else),
# pins and the ENVS fallback land where expected, vendored logic is the
# source byte for byte under its stamped header and names this repository
# only in comments, and bad input is refused before anything is written.
# With ACTIONLINT (path to the binary) or actionlint on PATH, the outputs of
# both modes are also linted, inside a git repository so that actionlint
# resolves the local ./.github/workflows/vendored-*.yml calls.
#
#   bash tests/install.test.sh
#
# The bash -c snippets below expand their own positional arguments:
# shellcheck disable=SC2016
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
INSTALL="$ROOT/scripts/install.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/install-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
FILES="build deploy update-infrastructure delete-infrastructure"
HEAD_SHA="$(git -C "$ROOT" rev-parse HEAD)"
ACTIONLINT="${ACTIONLINT:-$(command -v actionlint || true)}"
passed=0
failed=0

check() { # <label> <command...>: one assertion
  local label="$1"; shift
  if "$@"; then passed=$((passed + 1)); echo "ok   $label"; else failed=$((failed + 1)); echo "FAIL $label"; fi
}
run_to() { # <output file> <install.sh args...>
  local out="$1"; shift
  bash "$INSTALL" "$@" > "$out" 2>&1
}
contains() { grep -qF -- "$2" "$1"; }
not_contains() { ! grep -qF -- "$2" "$1"; }
line1_is() { [ "$(head -1 "$1")" = "$2" ]; }
snapshot() { # <dir>: one line per file (path + checksum), .git excluded
  (cd "$1" && find . -path ./.git -prune -o -type f -print | sort | while read -r p; do echo "$p $(cksum < "$p")"; done)
}
changed() { # <before snapshot> <dir>: the paths added or modified since the snapshot
  diff <(echo "$1") <(snapshot "$2") | sed -n 's/^> \([^ ]*\) .*/\1/p' | sort | tr '\n' ' ' | sed 's/ $//'
}
new_target() { # <name> [copy-an-old-build.yml]: a scratch repository with unrelated files
  local d="$TMP/$1"
  mkdir -p "$d/.github/workflows"
  printf 'name: CI\non: [push]\njobs:\n  t:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ci\n' > "$d/.github/workflows/ci.yml"
  printf 'name: Claude\n' > "$d/.github/workflows/claude.yml"
  printf 'readme\n' > "$d/README.md"
  if [ "${2:-}" = old-build ]; then
    printf "# emergy.cloud workflow contract: astro v7\njobs:\n  build:\n    env:\n      ENVS: \${{ inputs.envs || vars.ENVS || 'dev,prod' }}\n" > "$d/.github/workflows/build.yml"
  fi
  echo "$d"
}
lint() { # <dir>: actionlint the files install.sh wrote, inside a git repository
  local d="$1" f files=()
  for f in "$d"/.github/workflows/{build,deploy,update-infrastructure,delete-infrastructure}.yml "$d"/.github/workflows/vendored-*.yml; do
    if [ -f "$f" ]; then files+=("${f#"$d"/}"); fi
  done
  (cd "$d" && { [ -d .git ] || git init -q .; } && "$ACTIONLINT" -no-color -oneline -shellcheck= "${files[@]}")
}

# ---- 1. ref mode, pinned, ENVS fallback taken from the current build.yml ----------
d="$(new_target ref-pinned old-build)"
before="$(snapshot "$d")"
out="$TMP/ref-pinned.out"
check "ref mode v10.0.0 succeeds" run_to "$out" --mode ref --ref v10.0.0 --target "$d"
check "ref mode writes exactly the 4 stubs" [ "$(changed "$before" "$d")" = "./.github/workflows/build.yml ./.github/workflows/delete-infrastructure.yml ./.github/workflows/deploy.yml ./.github/workflows/update-infrastructure.yml" ]
check "ref mode prints 4 wrote lines" [ "$(grep -c '^wrote ' "$out")" = 4 ]
check "ref mode reuses the target's ENVS fallback" contains "$out" "envs fallback: dev,prod (from the target's current build.yml)"
for f in $FILES; do
  s="$d/.github/workflows/$f.yml"
  check "ref $f.yml: marker v10 on line 1" line1_is "$s" "# emergy.cloud workflow contract: astro v10"
  check "ref $f.yml: calls @v10.0.0" contains "$s" "uses: emergy-cloud/workflows/.github/workflows/$f.yml@v10.0.0"
  check "ref $f.yml: fallback dev,prod" contains "$s" "vars.ENVS || 'dev,prod'"
  check "ref $f.yml: no full fallback left" not_contains "$s" "'dev,staging,prod'"
done
if [ -n "$ACTIONLINT" ]; then check "ref mode output passes actionlint" lint "$d"; fi

# ---- 2. ref mode, moving major, explicit envs normalized, empty target -------------
d="$TMP/ref-major"; mkdir -p "$d"
check "ref mode v10 on an empty target succeeds" run_to "$TMP/ref-major.out" --mode ref --ref v10 --envs "prod, dev,staging" --target "$d"
check "ref mode v10: stubs call @v10" contains "$d/.github/workflows/deploy.yml" "uses: emergy-cloud/workflows/.github/workflows/deploy.yml@v10"
check "ref mode v10: envs in contract order" contains "$d/.github/workflows/build.yml" "vars.ENVS || 'dev,staging,prod'"

d="$TMP/ref-pipe"; mkdir -p "$d"
check "output piped into head still writes all 4 stubs" bash -c '
  bash "$1" --mode ref --ref v10 --target "$2" | head -1 > /dev/null
  for f in build deploy update-infrastructure delete-infrastructure; do [ -f "$2/.github/workflows/$f.yml" ] || exit 1; done
' _ "$INSTALL" "$d"

# ---- 3. vendor mode from a revision name ----------------------------------------
d="$(new_target vendor old-build)"
before="$(snapshot "$d")"
out="$TMP/vendor.out"
check "vendor mode --ref HEAD succeeds" run_to "$out" --mode vendor --ref HEAD --envs dev,prod --target "$d"
check "vendor mode writes exactly 4 stubs + 4 vendored files" [ "$(changed "$before" "$d")" = "./.github/workflows/build.yml ./.github/workflows/delete-infrastructure.yml ./.github/workflows/deploy.yml ./.github/workflows/update-infrastructure.yml ./.github/workflows/vendored-build.yml ./.github/workflows/vendored-delete-infrastructure.yml ./.github/workflows/vendored-deploy.yml ./.github/workflows/vendored-update-infrastructure.yml" ]
check "vendor mode prints 8 wrote lines" [ "$(grep -c '^wrote ' "$out")" = 8 ]
for f in $FILES; do
  s="$d/.github/workflows/$f.yml"; v="$d/.github/workflows/vendored-$f.yml"
  check "vendor $f.yml: calls the local vendored copy" contains "$s" "uses: ./.github/workflows/vendored-$f.yml"
  check "vendored-$f.yml: stamped header" line1_is "$v" "# vendored from emergy-cloud/workflows@HEAD ($HEAD_SHA): do not edit, refresh with scripts/install.sh"
  check "vendored-$f.yml: the source logic byte for byte" cmp -s <(tail -n +2 "$v") <(git -C "$ROOT" show "$HEAD_SHA:.github/workflows/$f.yml")
done
check "vendor output names emergy-cloud/workflows only in comments" \
  bash -c '! grep -nE "^[^#]*emergy-cloud/workflows" "$1"/.github/workflows/*.yml' _ "$d"
check "vendor output has no checkout of another repository" \
  bash -c '! grep -nE "^[[:space:]]+repository:" "$1"/.github/workflows/vendored-*.yml' _ "$d"
if [ -n "$ACTIONLINT" ]; then check "vendor mode output passes actionlint" lint "$d"; fi

# ---- 4. vendor mode from a full sha, then back to ref mode on the same repo --------
d="$(new_target vendor-sha)"
check "vendor mode --ref <sha> succeeds" run_to "$TMP/vendor-sha.out" --mode vendor --ref "$HEAD_SHA" --target "$d"
check "vendor mode --ref <sha>: header carries the sha" contains "$d/.github/workflows/vendored-build.yml" "# vendored from emergy-cloud/workflows@$HEAD_SHA ($HEAD_SHA)"
check "vendor mode without --envs or build.yml: full fallback" contains "$d/.github/workflows/build.yml" "vars.ENVS || 'dev,staging,prod'"
check "switching to ref mode succeeds" run_to "$TMP/switch.out" --mode ref --ref v10 --target "$d"
check "switching to ref mode flags the vendored leftovers" contains "$TMP/switch.out" "note: .github/workflows/vendored-build.yml is left in place but no longer called"

# ---- 5. refusals leave the target untouched ------------------------------------
d="$(new_target refusals old-build)"
before="$(snapshot "$d")"
refused() { # <expected exit code> <install.sh args...>
  local want="$1" got=0; shift
  bash "$INSTALL" "$@" > "$TMP/refused.out" 2>&1 || got=$?
  [ "$got" = "$want" ] && [ -z "$(changed "$before" "$d")" ]
}
check "ref mode refuses a branch name (exit 2)" refused 2 --mode ref --ref main --target "$d"
check "ref mode refuses a major the stubs are not (exit 1)" refused 1 --mode ref --ref v9.0.0 --target "$d"
check "vendor mode refuses an unknown ref (exit 1)" refused 1 --mode vendor --ref no-such-ref-xyz --target "$d"
check "an unknown environment is refused (exit 1)" refused 1 --mode ref --ref v10 --envs dev,qa --target "$d"
check "a missing --target is refused (exit 2)" refused 2 --mode ref --ref v10
check "--from in vendor mode is refused (exit 2)" refused 2 --mode vendor --ref HEAD --from HEAD --target "$d"
root_before="$(snapshot "$ROOT/.github")"
check "this repository as the target is refused (exit 1)" bash -c '! bash "$1" --mode ref --ref v10 --target "$2" > /dev/null 2>&1' _ "$INSTALL" "$ROOT"
check "this repository's workflows are unchanged by the refusal" [ -z "$(changed "$root_before" "$ROOT/.github")" ]

# ---- 6. the worker_envs line survives a bump -----------------------------------
WORKER_LINE="      worker_envs: \${{ vars.WORKER_ENVS || 'prod' }}   # only a prod deploy updates the worker"
new_worker_target() { # <name> [line]: a repository whose deploy.yml passes worker_envs
  local d; d="$(new_target "$1")"
  printf '    with:\n      sha: ${{ inputs.sha }}\n%s\n    secrets: inherit\n' "${2:-$WORKER_LINE}" > "$d/.github/workflows/deploy.yml"
  echo "$d"
}
kept_once() { # <dir>: the line, unchanged, once, inside with:
  [ "$(grep -c 'worker_envs:' "$1/.github/workflows/deploy.yml")" = 1 ] \
    && [ "$(grep -A1 -xF '      sha: ${{ inputs.sha }}' "$1/.github/workflows/deploy.yml" | tail -n 1)" = "$WORKER_LINE" ]
}
d="$(new_worker_target worker-ref)"
check "ref mode keeps the worker_envs line" run_to "$TMP/worker-ref.out" --mode ref --ref "$HEAD_SHA" --target "$d"
check "ref mode: once, inside with:" kept_once "$d"
check "ref mode says so" contains "$TMP/worker-ref.out" "worker envs: kept from the target's current deploy.yml"
check "a second bump still keeps it" run_to "$TMP/worker-ref2.out" --mode ref --ref "$HEAD_SHA" --target "$d"
check "and still once" kept_once "$d"
if [ -n "$ACTIONLINT" ]; then check "ref mode output with worker_envs passes actionlint" lint "$d"; fi
d="$(new_worker_target worker-vendor)"
check "vendor mode keeps the worker_envs line" run_to "$TMP/worker-vendor.out" --mode vendor --ref HEAD --target "$d"
check "vendor mode: once, inside with:" kept_once "$d"
if [ -n "$ACTIONLINT" ]; then check "vendor mode output with worker_envs passes actionlint" lint "$d"; fi
d="$TMP/ref-major"
check "a target without the line gets none" not_contains "$d/.github/workflows/deploy.yml" "worker_envs"

# A repository of its own with an older logic (no worker_envs input) tagged v10:
# CI clones this one shallow, so its old commits and tags are not there.
OLD="$TMP/scratch-workflows"
mkdir -p "$OLD"
cp -r "$ROOT/scripts" "$ROOT/stubs" "$ROOT/.github" "$OLD/"
commit_all() { git -C "$OLD" add -A && git -C "$OLD" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm "$1"; }
git init -q "$OLD"
sed '/^      worker_envs:$/,/^        default: ""$/d' "$ROOT/.github/workflows/deploy.yml" > "$OLD/.github/workflows/deploy.yml"
check "the scratch logic really lacks the input" bash -c '! grep -q "^      worker_envs:" "$1"' _ "$OLD/.github/workflows/deploy.yml"
commit_all old
git -C "$OLD" tag v10
cp "$ROOT/.github/workflows/deploy.yml" "$OLD/.github/workflows/deploy.yml"
commit_all new
old_install() { bash "$OLD/scripts/install.sh" "$@" > "$TMP/old.out" 2>&1; }
old_refused() { # <install.sh args...>: exit 1, the reason named, the target untouched
  local got=0
  old_install "$@" || got=$?
  [ "$got" = 1 ] && grep -qF "has no such input" "$TMP/old.out" && [ -z "$(changed "$before" "$d")" ]
}
d="$(new_worker_target worker-old)"
before="$(snapshot "$d")"
check "a ref whose logic lacks the input is refused" old_refused --mode ref --ref v10 --target "$d"
check "also when the templates come from a newer revision" old_refused --mode ref --ref v10 --from HEAD --target "$d"
check "and in vendor mode" old_refused --mode vendor --ref v10 --target "$d"
check "a ref that is not in the clone goes through" old_install --mode ref --ref v10.9.9 --target "$d"
check "with a note that it could not be checked" contains "$TMP/old.out" "v10.9.9 must be v10.1.0 or later"
check "and the line kept" kept_once "$d"
d="$(new_worker_target worker-block '      worker_envs: >-')"
before="$(snapshot "$d")"
check "a worker_envs that is not one line is refused, not dropped" refused 1 --mode ref --ref "$HEAD_SHA" --target "$d"

[ -n "$ACTIONLINT" ] || echo "note: actionlint not found (set ACTIONLINT); outputs were not linted"
echo "install.sh tests: ${passed} passed, ${failed} failed"
(( failed == 0 ))
