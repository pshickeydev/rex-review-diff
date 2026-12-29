# Instructions for AI agents and contributors

This repository contains a thin Rex Lua entrypoint, `review-diff.lua`, runtime
modules under `lua/rex_review_diff/`, regressions under `tests/`, and
`stylua.toml`.

## Project overview

The application opens the pending git ref/index/working-tree diff in a tiled
split beside the originating Rex block. Every hunk has a visible `D<n>` marker.
The entrypoint resolves sibling modules relative to its own absolute path.
`app.lua` owns mode dispatch, `config.lua`/`git.lua` own arguments and capture,
`diff.lua`/`labels.lua` contain pure parsing/formatting, `rex_adapter.lua` owns
Rex RPC traversal, and `viewer.lua`/`revdiff.lua`/`watcher.lua` own their
respective lifecycles. Modules return tables and do not dispatch modes when
loaded. The application displays only the requested scope; it never certifies
approval or controls commit readiness.
A detached local `rex do` watcher keeps live state in memory and refreshes the
`rex do ... mode=render | less -R` pager pipeline. Deploy `review-diff.lua`
with the sibling `lua/` directory. There is no build step and no dependency
beyond the Rex server, `git`, `less`, `sh`, and `pwd`. It does not
depend on any particular agent program. The less viewer creates no temporary
files or directories. The optional revdiff backend (`REX_REVIEW_DIFF_REVDIFF`,
see README) creates one short-lived private temp dir per review. Cleanup is
attempted on every handled path and failures are logged; it is not vendored or
pinned.

## Commands

```sh
# Format
stylua .

# Check formatting
stylua --check .

# Test
lua tests/run.lua
# Or: luajit tests/run.lua

# From another repository, use the absolute script path
cd /path/to/project
rex do /path/to/rex-review-diff/review-diff.lua

# Or from here with dir=
rex do ./review-diff.lua dir=/path/to/project
```

The correctness contract is behavioral and has focused Lua regressions in
`tests/`: bad `rev` or a `--cached` range must fail before the existing review
split is touched; refresh must not move calling-pane focus; `stop=N` replaces
only after validation; `q`
and stale watcher cancellation must close all of that watcher's pagers.
Tests assert consumer-visible behavior and side effects rather than internal RPC
sequences. Render/pager and revdiff open-error regressions live in
`tests/viewer_test.lua` and
`tests/revdiff_open_test.lua`.
The public modes are only `diff` and `list`; `render`, `watch`, and `cleanup`
are internal.
There are no approval, verification, staging, commit, or push controls.

## Invariants

- Rex runs Lua 5.1: no `goto`, no integer division.
- The entrypoint resolves runtime modules relative to its own path. Modules
  return tables and must not execute mode dispatch when required; internal
  `rex do` commands continue to use the absolute entrypoint path.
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

Formatting is pinned by `stylua.toml` (2-space indent, double quotes,
`syntax = "Lua51"`, one-line guards preserved via
`collapse_simple_statement = "Input"`). Run `stylua .` and `lua tests/run.lua`
before committing.
