#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
entrypoint=${ENTRYPOINT:-"$repo_root/build/review-diff.lua"}
fixture="$repo_root/.luarocks/fixture-repo"

cd "$repo_root"

expected_git=2.98.0
actual_git=$(git --version | awk '{print $3}')
if [ "$actual_git" != "$expected_git" ]; then
  echo "exact capture digests require Git $expected_git; found $actual_git" >&2
  exit 1
fi

check_capture() {
  name=$1
  expected_digest=$2
  expected_total=$3
  expected_view=$4
  shift 4

  output=$(REX_REVIEW_DIFF_REVDIFF=0 rex do "$entrypoint" \
    mode=list --json dir="$fixture" label="TealCheck-$name" "$@")
  actual=$(printf '%s' "$output" | jq -r '[.digest, (.total | tostring), .view] | @tsv')
  expected=$(printf '%s\t%s\t%s' "$expected_digest" "$expected_total" "$expected_view")

  if [ "$actual" != "$expected" ]; then
    printf '%s capture mismatch\nexpected:\n%s\nactual:\n%s\n' \
      "$name" "$expected" "$actual" >&2
    return 1
  fi
  printf 'ok - %s capture\n' "$name"
}

check_capture tracked 5dc688b9369526e1d7b2216013b809a5ffc8f786 2 full
check_capture untracked a660d495c363f33b2b5a7945d3548f09ad9ff178 3 full untracked=true
check_capture staged 12e0d99d1aba681627f2d3e061e42a7d4f1be4f4 1 full staged=true
check_capture revision bf5f5e507e083363fa0e86b7ed0fe20ca2226792 3 full rev=HEAD~1
check_capture stop bf5f5e507e083363fa0e86b7ed0fe20ca2226792 3 D1 rev=HEAD~1 stop=1
