#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

export PATH="$repo_root/.luarocks/bin:$PATH"
luajit_cmd=${LUAJIT:-luajit}
lua51_cmd=${LUA51:-lua5.1}
luac51_cmd=${LUAC51:-luac5.1}
for tool in cyan tl "$luajit_cmd" "$lua51_cmd" "$luac51_cmd" git; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "required prerequisite not found on PATH: $tool; see README.md Requirements" >&2
    exit 1
  fi
done

if [ -f src/rex.d.tl ]; then
  tl check -I src src/rex.d.tl
fi

cyan build --update-all --check-only
cyan build --update-all

if grep -R -n -E 'goto|bit32|compat53' build; then
  echo 'generated output contains a forbidden compatibility construct' >&2
  exit 1
fi

find build -name '*.lua' -print0 | xargs -0 -n1 "$luac51_cmd" -p

modules=$(find build/rex_review_diff -name '*.lua' -print | sort |
  sed -e 's|^build/||' -e 's|\.lua$||' -e 's|/|.|g')
MODULES="$modules" "$luajit_cmd" -e '
  package.path = "build/?.lua;build/?/init.lua;" .. package.path
  for module in (os.getenv("MODULES") or ""):gmatch("%S+") do
    local ok, err = pcall(require, module)
    if not ok then
      io.stderr:write("load failed: ", module, ": ", tostring(err), "\n")
      os.exit(1)
    end
  end
'

runner=build/tests/run.lua
"$luajit_cmd" "$runner"
"$lua51_cmd" "$runner"

if [ "${SKIP_REX:-0}" = "1" ]; then
  echo 'SKIP_REX=1; skipping Rex fixture captures' >&2
else
  if ! command -v jq >/dev/null 2>&1; then
    echo 'jq is required for fixture captures; see README.md Requirements' >&2
    exit 1
  fi
  if ! command -v rex >/dev/null 2>&1; then
    echo 'Rex CLI is required for fixture captures; set SKIP_REX=1 only in serverless CI' >&2
    exit 1
  fi
  if ! rex ls >/dev/null 2>&1; then
    echo 'Rex server is unavailable; start it or set SKIP_REX=1 only in serverless CI' >&2
    exit 1
  fi
  if [ -z "${ENTRYPOINT:-}" ]; then
    ENTRYPOINT="$repo_root/build/review-diff.lua"
  fi
  export ENTRYPOINT
  if [ ! -d .luarocks/fixture-repo ]; then
    scripts/create-fixture.sh
  fi
  scripts/check-captures.sh
fi
