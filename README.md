# rex-review-diff

A [Rex](https://www.superlogical.com/rex) Lua script that displays a live,
colorized Git diff in a tiled split beside the originating Rex block. Every
hunk receives a visible `D<n>` reference, so you can request refinements such
as `D4: extract this helper` without quoting the surrounding file.

Opening the review does not move keyboard focus or block the calling program's
turn. Output from the program and any advisor/reviewer role remains visible
while the diff refreshes. The script creates **no temporary files or
directories**, in the repository or elsewhere.

**The script only displays diffs and their hunk references.** It does not
approve or certify reviews, enforce commit readiness, stage files, create
commits, or push refs. Those decisions and operations belong to the user and
the calling program's separate workflow.

## Requirements

| Dependency | Why it is required |
| --- | --- |
| Rex server and `rex` CLI on `PATH` | Session layout, split management, terminal sizing, detached watching, and `rex do` execution. |
| Lua 5.1 | Runs `review-diff.lua`; Rex supplies it, so no separate Lua installation is needed. |
| `git` | Captures the patch with `git diff` and hashes its exact bytes with `git hash-object --stdin`. |
| POSIX `sh` | Runs the `rex do … mode=render | less -R` pager pipeline. |
| `less` | Provides interactive scrolling, search, colors, and `q` to close the review. |
| POSIX `pwd` | Resolves a relatively invoked script to an absolute path for its internal render/watch commands. |

Git, the shell, and `less` are executed directly; the script does not require an
agent program or agent-specific API. There is no build step, installation helper,
temporary file, or runtime directory.

For contributors, [`stylua`](https://github.com/JohnnyMorganz/StyLua) is also
required to apply and check the pinned Lua formatting: `stylua .` and
`stylua --check .`.

## Install and run

```sh
git clone https://github.com/pshickeydev/rex-review-diff.git
rex do /path/to/rex-review-diff/review-diff.lua dir=/path/to/repo
```

Run the script by its absolute path from the target repository, or pass `dir=`
from elsewhere. Nothing is copied into the target repository.

## Usage

```sh
rex do /path/to/rex-review-diff/review-diff.lua
rex do /path/to/rex-review-diff/review-diff.lua staged=true
rex do /path/to/rex-review-diff/review-diff.lua untracked=true
rex do /path/to/rex-review-diff/review-diff.lua rev=HEAD~1
rex do /path/to/rex-review-diff/review-diff.lua rev=main..HEAD
rex do /path/to/rex-review-diff/review-diff.lua dir=/path/to/repo
rex do /path/to/rex-review-diff/review-diff.lua label='My Review'
rex do /path/to/rex-review-diff/review-diff.lua stop=3
rex do /path/to/rex-review-diff/review-diff.lua mode=list --json
```

| Argument | Effect |
| --- | --- |
| `dir` | Repository or subdirectory; defaults to the current directory. |
| `staged` | `true` diffs the index (`--cached`). |
| `rev` | A revision or range passed to `git diff` as one argument. |
| `untracked` | `true` appends each non-ignored untracked file to the capture. |
| `label` | Identifies the review in this Rex session (default `Diff Review`), up to 64 UTF-8 bytes. Use different labels for concurrent reviews. |
| `mode` | `diff` (default) displays the diff; `list` returns its hunk manifest as JSON. |
| `stop` | Replaces the review with an isolated view of one positive hunk number. |

`render` and `watch` are internal modes used by the pager pipeline and live
refresher.

## Scope, views, and live generations

The selected **scope** is the repository plus `rev`/index/worktree selection
and the `untracked` setting. A **view** is either the complete diff or one
isolated stop. These choices control what is displayed, not what may be
committed.

A matching scope and view is reused. Changing scope replaces the old review and
its watcher. `stop=N` creates an isolated view; reopening without `stop`
restores the complete diff. Unique Rex block IDs let a watcher distinguish its
current pager from a replacement or externally closed review.

Rex block labels hold compact scope and digest keys, the view, the generation,
and any rendering state. They stay within Rex's 128-byte limit and every
update is checked for length and success. These are display synchronization
details, not review approval or identity tokens. Generations increase
monotonically while the same labelled review is replaced.

`mode=list` requires the active scope when one exists; use another label for a
concurrent scope or reopen diff mode to replace it. The manifest reports the
selected arguments, `view`, `generation`, `digest`, `total`, and `stops` so D
references can be resolved against the current diff. `block_id`, `anchor_id`,
and `reused` identify display ownership when a live view exists.
`D1…Dn` are positional references in the latest generation, not stable content
identities. Resolve a `D<n>` comment against the latest manifest immediately
before acting.

### Selected diff content

The display shows the **selected capture**, which is not necessarily a future
commit's entire content:

- Default mode is the ordinary tracked worktree diff. It excludes index-only
  changes and untracked files.
- `staged=true` selects index content (`git diff --cached`) and excludes
  unstaged worktree changes.
- `rev=REV` selects that exact revision/range comparison.
- `untracked=true` additionally runs a `/dev/null` diff for every non-ignored
  untracked file and includes those bytes in parsing and display. Ignored
  files are excluded.

The caller is responsible for choosing a useful review scope and inspecting
repository/staging state before any Git write operation. For example, enabling
`untracked=true` displays new files but does not add them to the index.

## Layout and live refresh

The diff opens to the right of the originating Rex block with `focus=false`.
The helper targets 100 columns for the diff while preserving 60 columns for
the calling pane. If the window is narrower, the diff receives the remaining
width; if no positive width remains, creation fails before changing the
layout.

The pager pipeline is `rex do … mode=render | less -R`. Before rendering, the
internal render command asks Rex to apply the target ratio and waits until the
terminal reports the resulting dimensions. The diff therefore does not render
at an intermediate split width. Missing panes or persistent sizing failures
produce a render error instead of waiting forever.

A detached local `rex do … mode=watch` process polls the same Git command once
per second and reconciles against the actual completed block label rather than
assuming its older capture was displayed. This covers edits between watcher and
renderer captures. After validating a changed capture, it closes the old review
block and opens its replacement at the restored full width. Replacement resets
pager scroll to the top and does not preserve text selection.

Refresh/replacement is instance-aware. The watcher rechecks scope and block
identity after blocking operations, and quits its remaining pagers on a normal
pager exit. `q` therefore closes only the review split(s) and terminates its
watcher, including during an in-flight refresh or a just-replaced pager.

## Hunk references and isolated views

Each stop includes `id`, `ref` (`D<n>`), `file`, old/new line ranges,
addition/deletion counts, and plain-text hunk content. Git-quoted paths are
unescaped; normal file headers provide correct names for unquoted paths that
contain spaces or an embedded `" b/"` sequence. Combined diffs (unresolved
merges) are rejected after ANSI removal.

`stop=N` focuses discussion on a portion. If a selected stop disappears during
live refresh, the pager says it is absent from the new generation. Invalid
stops and combined diffs fail before an existing review is replaced. Showing
an isolated stop has no effect on commit or review approval outside this tool.

## Role in a review workflow

The opening `rex do` is non-blocking. A review may remain open and update while
work continues. A calling program may require the user to see the latest
complete diff and explicitly approve before publishing changes; that is a
conversation and workflow rule, not state controlled by this script.

A caller performing writes must separately check the repository and index,
review the appropriate scope, and obtain whatever approval its workflow
requires. An open or closed pager does not certify any of those conditions.

## Failure behavior

New reviews and manifests validate their Git capture before creating or
replacing a pager. Bad revisions, invalid `--cached` ranges, and capture/parse
failures leave the existing review untouched; these errors mark its block label
`refresh error`. A healthy capture of the same snapshot clears that flag.

After replacement starts, split ownership or renderer failures cannot restore
the closed old pager. The new block instead shows a `render error`. Healthy
captures retry rendering with bounded attempts so one transient failure does
not leave a permanent `rendering` block.

Hashing uses `git hash-object --stdin` only to detect and label displayed
revisions; it does not create repository objects. No files are needed for raw
captures, rendered snapshots, manifests, watcher state, or scope fingerprints.
