# rex-review-diff

A [Rex](https://www.superlogical.com/rex) Lua script that displays a live,
colorized Git diff in a tiled split beside the originating Rex block. Every
hunk receives a visible `D<n>` reference, so you can request refinements such
as `D4: extract this helper` without quoting the surrounding file.

Opening the review does not move keyboard focus or block the calling program's
turn. Output from the program and any advisor/reviewer role remains visible
while the diff refreshes. The script creates **no temporary files or
directories**, in the repository or elsewhere.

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
| `mode` | `diff` (default), `list`, `approve`, or `verify`. |
| `stop` | Replaces the review with an isolated view of one positive hunk number. |
| `instance`, `scope`, `generation`, `digest` | Values returned by `approve`; all are required by `verify`. |

`render` and `watch` are internal modes used by the pager pipeline and live
refresher.

## Scope, views, and instances

A **scope** is the exact repository plus `rev`/index/worktree selection and the
`untracked` setting. A **view** is either the complete diff or one isolated
stop. These are fingerprinted independently, so changing only `stop` does not
change the underlying patch selection.

A matching scope and view is reused. Changing scope replaces the old review and
its watcher. `stop=N` creates an isolated instance; reopening without `stop`
restores the complete diff. Unlike a compatibility no-op, full/isolated changes
therefore have an observable effect.

Rex block labels hold a compact scope key and truncated digest so pending/error
states fit Rex's 128-byte limit; every update is checked for length and success.
Manifests and approval tokens retain the full hashes.

Every replacement has a new Rex block ID, called its **instance**. Approval uses
that instance as well as the scope, generation, and full patch digest. Tokens cannot
be replayed after close/reopen, a scope/view replacement, or a live refresh.
Generations increase monotonically while the same labelled review is replaced.

`mode=list` requires the active scope when one exists; use another label for a
concurrent scope or reopen diff mode to replace it. List/manifest output includes
`scope`, `view`, and `instance` alongside `generation`, `digest`, `total`, and
`stops`. `D1…Dn` are positional references in the latest generation, not stable
content identities. Resolve a `D<n>` comment against the latest manifest
immediately before acting.

### Commit scope and untracked files

The digest certifies the **selected capture**, not an arbitrary future commit:

- Default mode is the ordinary tracked worktree diff. It excludes index-only
  changes and untracked files.
- `staged=true` selects index content (`git diff --cached`) and excludes
  unstaged worktree changes.
- `rev=REV` selects that exact revision/range comparison.
- `untracked=true` additionally runs a `/dev/null` diff for every non-ignored
  untracked file and includes those bytes in parsing, display, and hashing.

Only approve to commit the content represented by that selected scope. For a
normal index commit, stage intended new files and review with `staged=true`; do
not expect `untracked=true` alone to make Git include them in `git commit`.
Keep the same `dir`, `rev`, `staged`, and `untracked` arguments when approving
and verifying. Ignored files are not included by `untracked=true`.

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

`stop=N` is for discussing a portion, not final approval. If a selected stop
disappears during live refresh, the pager says it is absent from the new
generation. Invalid stops and combined diffs fail before an existing review is
replaced.

## Approval before commit

Final approval requires a non-empty **complete view**, a clean completed render,
and a fresh capture whose digest equals the displayed snapshot. An isolated
stop cannot approve unseen hunks, and an empty diff cannot mint an approval
token.

```sh
rex do /path/to/rex-review-diff/review-diff.lua mode=approve dir=/path/to/repo --json
# {
#   "approved": true,
#   "instance": "block:…",
#   "scope": "…",
#   "generation": 3,
#   "digest": "…"
# }
```

Pass every returned value to verification immediately before committing, with
the same Git scope arguments used to open the review:

```sh
rex do /path/to/rex-review-diff/review-diff.lua mode=verify dir=/path/to/repo \
  instance=block:REVIEW_INSTANCE scope=SCOPE_HASH \
  generation=3 digest=DISPLAYED_GIT_BLOB_SHA1 --json
```

Verification fails unless the review is open, the scope matches, the full view
matches the exact instance/generation/digest, and the current capture still has
that digest. Closing the review invalidates its token because its instance can
never be reused. No approval record is written to disk; the calling program
carries the small JSON token in its workflow.

Showing the diff is not a blocking program gate. Review may remain open while
work continues; final approval is requested only after the calling program and
any advisor/reviewer role have settled and all resulting edits are visible in a
complete view.

## Failure behavior

New reviews and manifests validate their Git capture before creating or
replacing a pager. Bad revisions, invalid `--cached` ranges, and capture/parse
failures leave the existing review untouched; these errors mark its block label
`refresh error` and approval remains closed. A healthy capture of the same
snapshot clears that flag.

After replacement starts, split ownership or renderer failures cannot restore
the closed old pager. The new block instead shows a `render error`. Healthy
captures retry rendering with bounded attempts so one transient failure does
not leave a permanent `rendering` block. Approval remains closed until a clean,
complete generation is visibly rendered.

Hashing uses `git hash-object --stdin`; no files are needed for raw captures,
rendered snapshots, manifests, watcher state, scope fingerprints, or approval.
