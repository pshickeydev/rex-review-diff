#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fixture="$repo_root/.luarocks/fixture-repo"

if [ -e "$fixture" ]; then
  echo "fixture already exists: $fixture" >&2
  exit 1
fi

mkdir -p "$fixture"
cd "$fixture"
git init -q
git config user.name 'Teal Baseline'
git config user.email 'teal-baseline@localhost'

printf 'one\ntwo\n' > alpha.txt
printf 'alpha\n' > 'space name.txt'
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git add .
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git commit -q -m 'initial fixture'

printf 'rev1\n' > revision.txt
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git add revision.txt
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git commit -q -m 'add revision fixture'

printf 'one\nchanged\nthree\n' > alpha.txt
printf 'alpha\nbeta\n' > 'space name.txt'
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git add 'space name.txt'
printf 'rev2\n' > revision.txt
printf 'new\n' > 'new file.txt'
