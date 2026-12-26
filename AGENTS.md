# Instructions for AI agents and contributors

This repository contains one Rex Lua script, `review-diff.lua`, plus
`stylua.toml`.

## Project overview

`review-diff.lua` opens the pending git ref/index/working-tree diff in a tiled
split beside the originating Rex block. Every hunk has a visible `D<n>` marker.
It displays only the requested scope; it never certifies approval or controls
commit readiness.
A detached local `rex do` watcher keeps live state in memory and refreshes the
`rex do ... mode=render | less -R` pager pipeline. There is no build step and no
dependency beyond the Rex server, `git`, `less`, `sh`, and `pwd`. It does not
depend on any particular agent program. No temporary files or directories are
created.

## Commands

```sh
# Format
stylua .

# Check formatting
stylua --check .

# From another repository, use the absolute script path
cd /path/to/project
rex do /path/to/rex-review-diff/review-diff.lua

# Or from here with dir=
rex do ./review-diff.lua dir=/path/to/project
```

There is no test suite. The correctness contract is behavioral: bad `rev` or a
`--cached` range must fail before the existing review split is touched; refresh
must not move calling-pane focus; `stop=N` replaces only after validation; `q`
and stale watcher cancellation must close all of that watcher's pagers.
The public modes are only `diff` and `list`; `render` and `watch` are internal.
There are no approval, verification, staging, commit, or push controls.

## Invariants

- Rex runs Lua 5.1: no `goto`, no integer division.
- Every individual `git diff --color=always` capture must feed its own parsing,
  rendering, hashing, and manifest. Keep one `git_diff_argv` builder for every
  capture, including approval checks. Accept only Git diff exit codes 0 and 1.
  Hash with `git hash-object --stdin`; never create temporary state.
- The initial `rex do` is one-shot and exits after creating the split. Live
  refresh uses `rex.exec.start(..., {detach=true})` to run `mode=watch`; do not
  add helper scripts, runtime files, or pager-exit waits to the public command.
- Splits are anchored to the originating Rex block with `focus=false`, whatever
  program runs there. Ratios are computed from terminal dimensions: target 100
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
  selection, untracked), view (full or D-stop), and unique Rex block instance.
  Reuse requires an exact scope+view match; reopening an isolated view without
  stop must restore the full view. List rejects scope ownership mismatches.
  User labels are at most 64 UTF-8 bytes. Block labels use compact metadata
  keys within Rex's 128-byte limit and every update is checked. Generation,
  scope keys, block IDs, and digests synchronize display ownership only; they
  are not authorization state. Error-label generation needs no Git call.
- Watchers reconcile against the actual rendered label/digest, not just their
  own older capture. Retry completed render errors with bounded attempts;
  sizing must fail rather than wait forever. Recheck instance/scope after
  blocking capture/parsing and close owned pagers on stale cancellation/q.
- Keep commit readiness and human approval outside this script. Do not add
  approval modes, retained tokens, or Git write operations to the viewer.
- Split creation and resizing use `session.new_split` and `session.resize_pane`.

## Style

Formatting is pinned by `stylua.toml` (2-space indent, double quotes,
`syntax = "Lua51"`, one-line guards preserved via
`collapse_simple_statement = "Input"`). Run `stylua .` before committing.
