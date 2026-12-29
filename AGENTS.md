# Instructions for AI agents and contributors

This repository contains a Teal entrypoint, `src/review-diff.tl`, runtime
modules under `src/rex_review_diff/`, regressions under `src/tests/`, Cyan
configuration in `tlconfig.lua`, a development rockspec, and `stylua.toml` for
Lua configuration files.

## Project overview

The application opens the pending git ref/index/working-tree diff in a tiled
split beside the originating Rex block. Every hunk has a visible `D<n>` marker.
The generated entrypoint resolves sibling modules relative to its own absolute
path. `app.tl` owns mode dispatch, `config.tl`/`git.tl` own arguments and
capture, `diff.tl`/`labels.tl` contain pure parsing/formatting,
`rex_adapter.tl` owns Rex RPC traversal, and `viewer.tl`/`revdiff.tl`/
`watcher.tl` own their respective lifecycles. Modules return tables and do not
dispatch modes when loaded. The application displays only the requested scope;
it never certifies approval or controls commit readiness.
A detached local `rex do` watcher keeps live state in memory and refreshes the
`rex do ... mode=render | less -R` pager pipeline. Set up the prerequisites in
README.md, explicitly install the development rockspec, and load its environment
before running `cyan build --update-all` after source changes; generated `build/`
is gitignored. Runtime dependencies are the Rex server, `git`, `less`, `sh`, and
`pwd`; Cyan, Teal, LuaRocks, LuaJIT, and PUC Lua are build/test prerequisites.
The application does not depend on any particular agent program. The less viewer
creates no temporary files or directories. The optional revdiff backend
(`REX_REVIEW_DIFF_REVDIFF`, see
README) creates one short-lived private temp dir per review. Cleanup is
attempted on every handled path and failures are logged; it is not vendored or
pinned.

## Commands

```sh
# After setting up the README prerequisites, install and load pinned build rocks
luarocks --lua-version=5.1 --tree "$PWD/.luarocks" make rex-review-diff-dev-1.rockspec
eval "$(luarocks --lua-version=5.1 --tree "$PWD/.luarocks" path)"
export PATH="$PWD/.luarocks/bin:$PATH"

# Format Lua configuration only; StyLua does not parse Teal
stylua tlconfig.lua rex-review-diff-dev-1.rockspec
stylua --check tlconfig.lua rex-review-diff-dev-1.rockspec

# Full declaration, build, load, dual-interpreter test, and capture gate
scripts/check-build.sh

# Serverless CI only: omit live Rex fixture captures explicitly
SKIP_REX=1 scripts/check-build.sh

# From another repository, use the absolute generated entrypoint
cd /path/to/project
rex do /path/to/rex-review-diff/build/review-diff.lua

# Or from here with dir=
rex do ./build/review-diff.lua dir=/path/to/project
```

The correctness contract is behavioral and has focused Teal regressions in
`src/tests/`: bad `rev` or a `--cached` range must fail before the existing
review split is touched; refresh must not move calling-pane focus; `stop=N`
replaces only after validation; `q` and stale watcher cancellation must close
all of that watcher's pagers. Tests assert consumer-visible behavior and side
effects rather than internal RPC sequences. Render/pager and revdiff open-error
regressions live in `src/tests/viewer_test.tl` and
`src/tests/revdiff_open_test.tl`.
The public modes are only `diff` and `list`; `render`, `watch`, and `cleanup`
are internal.
There are no approval, verification, staging, commit, or push controls.

## Invariants

- Rex runs Lua 5.1: no `goto`, no integer division. Generated output is checked
  with PUC Lua 5.1 `luac -p` and scanned for `goto`, unexpected `bit32`, and
  `compat53` dependencies.
- `src/` contains canonical Teal sources; `build/` is disposable, gitignored
  output and is never hand-edited. Contributors and CI set up the documented
  prerequisites and run `scripts/check-build.sh` from a clean checkout. Tests
  require both LuaJIT and PUC Lua 5.1; `LUAJIT`, `LUA51`, and `LUAC51` override
  their executable paths. Live fixture captures require `rex ls` and Git
  2.98.0; only serverless CI may set `SKIP_REX=1` to omit them.
- The generated entrypoint resolves runtime modules relative to its own path.
  Modules return tables and must not execute mode dispatch when required;
  internal `rex do` commands continue to use the absolute generated entrypoint.
- Backend selection is per-process and env-controlled. `REX_REVIEW_DIFF_REVDIFF=0`
  forces the less path; `=1` forces revdiff and fails when it is missing;
  unset/auto selects revdiff when installed and falls back to less otherwise.
  Empty captures always fall back to less (revdiff would show an empty scratch
  buffer). `stop=N` is rejected before any viewer opens in revdiff mode.
- In revdiff mode the script blocks until the review closes (`rex.wait` on
  `block_closed`), the review lives in a focused floating layer
  (`session.new_layer`) above the caller's window — layout visible behind,
  layer closes with the block, zoom is not used — and the capture is fed to
  revdiff via `--stdin` (stdin spool, ANSI stripped).
  Annotations and the exit code land in a private temp dir (`umask 077` +
  `mktemp -d`) and are never reused; cleanup is attempted on every handled path
  and removal failures are logged. Each revdiff review also starts a detached
  `mode=cleanup` helper that polls the temp dir's heartbeat and reaps the
  directory (and closes the
  review's block) when it goes stale — covering SIGTERM/cancel of the parent.
  The helper deletes only directories carrying its `.rex-review-diff-cleanup`
  marker. Reuse only matches a live review of the same backend: the block
  label carries a `revdiff` marker parsed by `parse_display_label`, and
  revdiff reviews are never "reused".
  The manifest's `backend`/`revdiff_available`/`annotated`/`annotations`/`exit_code`
  fields are synchronization details, not review-approval state.
- Every individual `git diff --color=always` capture must feed its own parsing,
  rendering, hashing, and manifest. Keep one `git_diff_argv` builder for every
  capture, including approval checks. Accept only Git diff exit codes 0 and 1.
  Hash with `git hash-object --stdin`; never create temporary state.
- The initial `rex do` in less mode is one-shot and exits after creating the
  split; in revdiff mode it blocks until the review closes (the one sanctioned
  pager-exit wait). Live refresh uses `rex.exec.start(..., {detach=true})` to
  run `mode=watch`; do not add helper processes or additional pager-exit waits to
  the public command.
- Less-mode splits are anchored to the originating Rex block with `focus=false`
  (the revdiff review takes focus inside its own floating layer instead).
  Ratios are computed from terminal dimensions: target 100
  diff columns, preserve 60 calling-pane columns, and remember that `ratio`
  belongs to the before/calling side. Gate rendering on the applied dimensions;
  creating the split and receiving its resulting terminal size are asynchronous.
- The detached watcher performs live polling and replaces the pager on each
  new generation. Refresh resets scroll to the top. It holds all state in
  memory and exits when its current review block closes.
- `D<n>` references are positional in the latest generation, not persistent
  content identities. `untracked=true` appends non-ignored untracked `/dev/null`
  patches to the exact same capture, display, and hash.
- Review identity has three parts: scope fingerprint (repository, Git
  selection, untracked, originating Rex block), view (full or D-stop), and
  unique Rex block instance. Reuse requires an exact scope+view match, so a
  request from another anchor replaces rather than misreporting ownership;
  reopening an isolated view without stop must restore the full view. List
  rejects scope ownership mismatches. Callers whose invocation block can change
  must pass `anchor=ORIGINAL_BLOCK_ID` explicitly on every diff/list/stop call;
  otherwise the new block is intentionally treated as a new scope.
  User labels are at most 48 UTF-8 bytes. Block labels use compact metadata
  keys within Rex's 128-byte limit and every update is checked. Generation,
  scope keys, block IDs, and digests synchronize display ownership only; they
  are not authorization state. Error-label generation needs no Git call.
- Watchers reconcile against the actual rendered label/digest, not just their
  own older capture. Retry completed render errors with bounded attempts;
  sizing must fail rather than wait forever. Recheck instance/scope after
  blocking capture/parsing and close owned pagers on stale cancellation/q.
  Shutdown logs pager-close failures and still terminates the watcher.
- Keep commit readiness and human approval outside this script. Do not add
  approval modes, retained tokens, or Git write operations to the viewer.
- Split creation and resizing use `session.new_split` and `session.resize_pane`.

## Style

Lua configuration formatting is pinned by `stylua.toml` (2-space indent, double
quotes, `syntax = "Lua51"`, one-line guards preserved via
`collapse_simple_statement = "Input"`). Run
`stylua tlconfig.lua rex-review-diff-dev-1.rockspec` and
`stylua --check tlconfig.lua rex-review-diff-dev-1.rockspec`. StyLua does not
parse Teal; maintain `.tl` files manually with the same broad layout and rely on
Cyan warnings and type checks. Run `scripts/check-build.sh` before committing.
