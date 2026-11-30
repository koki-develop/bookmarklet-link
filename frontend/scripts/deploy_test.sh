#!/usr/bin/env bash
# Runs deploy.sh with fake aws and curl commands on PATH, and checks the order
# of the calls and that a failed step stops everything after it.
#
#   frontend/scripts/deploy_test.sh
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin"

# Fake aws: logs its arguments to FAKE_LOG and fails when they start with
# FAKE_AWS_FAIL. create-invalidation prints FAKE_INVALIDATION_ID (I2EXAMPLE).
cat > "$work/bin/aws" <<'FAKE'
#!/usr/bin/env bash
echo "aws $*" >> "$FAKE_LOG"
if [[ -n "${FAKE_AWS_FAIL:-}" && "$*" == "$FAKE_AWS_FAIL"* ]]; then
  echo "fake aws: $FAKE_AWS_FAIL failed" >&2
  exit 1
fi
if [[ "$1 $2" == "cloudfront create-invalidation" ]]; then
  echo "${FAKE_INVALIDATION_ID-I2EXAMPLE}"
fi
FAKE

# Fake curl: the top page gets a cache-control of FAKE_INDEX_CACHE_CONTROL and
# the body of FAKE_INDEX; any other URL gets FAKE_JS_STATUS and FAKE_JS_TYPE.
cat > "$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
headers="" out="" fmt="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -D) headers=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
echo "curl $url" >> "$FAKE_LOG"
if [[ "$url" == "https://bookmarklet.link/" ]]; then
  {
    echo "HTTP/2 200"
    echo "content-type: text/html"
    if [[ -n "${FAKE_INDEX_CACHE_CONTROL-no-cache}" ]]; then
      echo "cache-control: ${FAKE_INDEX_CACHE_CONTROL-no-cache}"
    fi
  } > "$headers"
  cp "$FAKE_INDEX" "$out"
else
  [[ "$out" == /dev/null ]] || : > "$out"
  status=${FAKE_JS_STATUS:-200}
  type=${FAKE_JS_TYPE:-text/javascript}
  printf '%s' "${fmt//\%\{http_code\}/$status}" | sed "s|%{content_type}|$type|"
fi
FAKE
chmod +x "$work/bin/aws" "$work/bin/curl"

fixture_index=$work/index.html
cat > "$fixture_index" <<'HTML'
<!doctype html>
<html lang="ja">
  <head><base href="/"><link rel="stylesheet" href="styles-AAAA.css"></head>
  <body><app-root></app-root><script src="polyfills-BBBB.js" type="module"></script><script src="main-CCCC.js" type="module"></script></body>
</html>
HTML

failures=0

# run <name> [--no-id] [--no-index] [<var>=<value>...]
# Runs deploy.sh inside a copy of the frontend layout, and sets status to its
# exit code and log to the calls it made. It uses no arrays and expands the
# arguments as ${1+"$@"}, so that the macOS bash 3.2 can run it under set -u.
run() {
  current=$1
  shift
  local with_id=1 with_index=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-id) with_id=0; shift ;;
      --no-index) with_index=0; shift ;;
      *) break ;;
    esac
  done
  local case_dir=$work/cases/$current
  mkdir -p "$case_dir/frontend/scripts" "$case_dir/frontend/dist/frontend/browser"
  cp "$script_dir/deploy.sh" "$case_dir/frontend/scripts/deploy.sh"
  if [[ $with_index == 1 ]]; then
    cp "$fixture_index" "$case_dir/frontend/dist/frontend/browser/index.html"
  fi
  : > "$case_dir/log"
  set -- PATH="$work/bin:$PATH" FAKE_LOG="$case_dir/log" FAKE_INDEX="$fixture_index" ${1+"$@"}
  if [[ $with_id == 1 ]]; then
    set -- DISTRIBUTION_ID=E1EXAMPLE "$@"
  fi
  status=0
  env -u DISTRIBUTION_ID "$@" \
    bash "$case_dir/frontend/scripts/deploy.sh" > "$case_dir/out" 2>&1 || status=$?
  log=$(cat "$case_dir/log")
}

fail() {
  echo "FAIL $current: $1"
  echo "--- calls"; echo "$log"
  echo "--- output"; cat "$work/cases/$current/out"
  failures=$((failures + 1))
}

expect_status() {
  if [[ "$1" == 0 && "$status" != 0 ]] || [[ "$1" != 0 && "$status" == 0 ]]; then
    fail "exit status $status, want $1"
  fi
}

expect_log() {
  if [[ "$log" != "$1" ]]; then
    fail "calls differ, want:
$1"
  fi
}

expect_no_aws() {
  if grep -q '^aws ' <<< "$log"; then
    fail "aws was called"
  fi
}

ok() { echo "ok   $current"; }

sync='aws s3 sync dist/frontend/browser s3://bookmarklet-link-frontend --exclude index.html'
cp_index='aws s3 cp dist/frontend/browser/index.html s3://bookmarklet-link-frontend/index.html --cache-control no-cache'
invalidate='aws cloudfront create-invalidation --distribution-id E1EXAMPLE --paths /* --query Invalidation.Id --output text'
wait_done='aws cloudfront wait invalidation-completed --distribution-id E1EXAMPLE --id I2EXAMPLE'
uploaded="$sync
$cp_index
$invalidate
$wait_done"
check="curl https://bookmarklet.link/
curl https://bookmarklet.link/polyfills-BBBB.js
curl https://bookmarklet.link/main-CCCC.js"

# T1: new files, then index.html, then invalidation, wait, and the live check
before=$failures
run T1-order
expect_status 0
expect_log "$uploaded
$check"
[[ $failures == "$before" ]] && ok

# T2: nothing is deleted from S3
before=$failures
run T2-no-delete
expect_status 0
if grep -q -- '--delete' <<< "$log"; then fail "--delete was passed"; fi
if grep -Eq '^aws s3 (rm|rb)' <<< "$log"; then fail "objects were removed"; fi
[[ $failures == "$before" ]] && ok

# T3: no DISTRIBUTION_ID fails before touching AWS
before=$failures
run T3-id-unset --no-id
expect_status 1
expect_no_aws
[[ $failures == "$before" ]] && ok

# T4: an empty DISTRIBUTION_ID does the same
before=$failures
run T4-id-empty DISTRIBUTION_ID=
expect_status 1
expect_no_aws
[[ $failures == "$before" ]] && ok

# T5: no built index.html fails before touching AWS
before=$failures
run T5-no-index --no-index
expect_status 1
expect_no_aws
[[ $failures == "$before" ]] && ok

# T6: a failed upload of the new files leaves index.html alone
before=$failures
run T6-sync-fails FAKE_AWS_FAIL="s3 sync"
expect_status 1
expect_log "$sync"
[[ $failures == "$before" ]] && ok

# T7: a failed upload of index.html does not invalidate
before=$failures
run T7-cp-fails FAKE_AWS_FAIL="s3 cp"
expect_status 1
expect_log "$sync
$cp_index"
[[ $failures == "$before" ]] && ok

# T8: a failed invalidation is not waited for
before=$failures
run T8-invalidation-fails FAKE_AWS_FAIL="cloudfront create-invalidation"
expect_status 1
expect_log "$sync
$cp_index
$invalidate"
[[ $failures == "$before" ]] && ok

# T9: no invalidation ID (the CLI prints null as None) is not waited for
before=$failures
run T9-no-invalidation-id FAKE_INVALIDATION_ID=None
expect_status 1
expect_log "$sync
$cp_index
$invalidate"
[[ $failures == "$before" ]] && ok

# T9b: an empty invalidation ID is not waited for either
before=$failures
run T9b-empty-invalidation-id FAKE_INVALIDATION_ID=
expect_status 1
expect_log "$sync
$cp_index
$invalidate"
[[ $failures == "$before" ]] && ok

# T10: a failed wait fails before the live check
before=$failures
run T10-wait-fails FAKE_AWS_FAIL="cloudfront wait"
expect_status 1
expect_log "$sync
$cp_index
$invalidate
$wait_done"
[[ $failures == "$before" ]] && ok

# V1: index.html served without cache-control: no-cache fails at that check
before=$failures
run V1-no-cache-control FAKE_INDEX_CACHE_CONTROL=max-age=86400
expect_status 1
expect_log "$uploaded
curl https://bookmarklet.link/"
[[ $failures == "$before" ]] && ok

# V2: HTML served for a script URL fails at the first script
before=$failures
run V2-js-is-html FAKE_JS_TYPE=text/html
expect_status 1
expect_log "$uploaded
curl https://bookmarklet.link/
curl https://bookmarklet.link/polyfills-BBBB.js"
[[ $failures == "$before" ]] && ok

# V3: a script that is not 200 fails at the first script
before=$failures
run V3-js-404 FAKE_JS_STATUS=404
expect_status 1
expect_log "$uploaded
curl https://bookmarklet.link/
curl https://bookmarklet.link/polyfills-BBBB.js"
[[ $failures == "$before" ]] && ok

if [[ $failures != 0 ]]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all passed"
