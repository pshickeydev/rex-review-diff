# rex-review-diff

A [Rex](https://www.superlogical.com/rex) Lua application that displays a live,
colorized Git diff in a tiled split beside the originating Rex block. Every
hunk receives a visible `D<n>` reference, so you can request refinements such
as `D4: extract this helper` without quoting the surrounding file.

With the default less viewer, opening the review does not move keyboard focus
or block the calling program's turn. Output from the program and any
advisor/reviewer role remains visible while the diff refreshes. The less
viewer creates **no temporary files or directories**, in the repository or
elsewhere. The optional revdiff backend (see below) is blocking, takes focus,
and uses one short-lived private temp dir.

**The application only displays diffs and their hunk references.** It does not
approve or certify reviews, enforce commit readiness, stage files, create
commits, or push refs. Those decisions and operations belong to the user and
the calling program's separate workflow.

## Requirements

Set up these prerequisites before building or running the development checks
locally. The local scripts do not install interpreters, LuaRocks, or other
system tools; CI installs its own prerequisites explicitly.

| Prerequisite | Version or setup | Purpose |
| --- | --- | --- |
| Rex server and `rex` CLI | Available on `PATH`; a running server for live captures | Session layout, terminal sizing, detached watching, and `rex do` execution. |
| Lua 5.1 | Supplied by Rex at runtime | Runs generated `build/review-diff.lua`; Teal is not embedded. |
| LuaRocks | Lua 5.1 support; 3.13.0 tested | Installs the explicitly pinned development rocks. |
| PUC Lua | 5.1.5, with `lua5.1`, `luac5.1`, and development headers | Generated syntax checks, the PUC test run, and C-rock builds. |
| LuaJIT | 2.1, with `luajit` on `PATH` | Generated module-load checks and the second test run. |
| C compiler and `make` | With Lua 5.1 development headers | Builds C rocks such as `luafilesystem` and `luasystem`. |
| Cyan and Teal | Cyan 0.4.1-1 and Teal 0.24.8-1 from the rockspec | Build-time compiler and build system, installed by the command below. |
| Git | Any compatible version for normal use; exactly 2.98.0 for fixture digest comparisons | Captures and hashes the exact diff bytes. |
| `jq` | Available on `PATH` | Development fixture and capture-check scripts. |
| POSIX `sh`, `pwd`, and `less` | Available on `PATH` | Pager pipeline, path resolution, and the default interactive viewer. |
| `curl` or `wget`, with CA certificates | As required by the local LuaRocks configuration | Downloads development rocks. |
| `revdiff` | Optional | Selects the blocking floating-pane reviewer instead of `less`. |

Git, the shell, and `less` are executed directly; the application does not
require an agent program or agent-specific API. After source changes, run
`cyan build --update-all`. Deploy `build/review-diff.lua` with the sibling
`rex_review_diff/` directory; the entrypoint cannot be copied alone. `build/`
and `.luarocks/` are disposable and gitignored. The less viewer creates no
files, directories, or persistent state; the optional revdiff backend creates
one short-lived private temp dir per review.

For contributors, `scripts/check-build.sh` runs declaration checks, Cyan
builds, generated syntax/load checks, and all 44 tests under both LuaJIT and
PUC Lua 5.1. Both interpreters are required. `LUAJIT`, `LUA51`, and `LUAC51`
can name their absolute paths when the executables are not named `luajit`,
`lua5.1`, and `luac5.1`. Fixture captures additionally require `jq`, a running
Rex server, and Git 2.98.0. Serverless CI sets `SKIP_REX=1` explicitly to skip
only those live captures; local runs probe `rex ls` and fail if the CLI or
server is unavailable.
[`stylua`](https://github.com/JohnnyMorganz/StyLua) formats only Lua files,
such as `stylua tlconfig.lua rex-review-diff-dev-1.rockspec`; it does not parse
Teal. Teal style is maintained manually and checked by Cyan. Tests use fake
Git/Rex adapters and do not open viewers or modify the repository. Coverage
includes ownership, watcher races, render sizing/errors, and revdiff
open/cleanup failures.

## Install and run

Install the system prerequisites above, then explicitly install and load the
pinned development rocks:

```sh
git clone https://github.com/pshickeydev/rex-review-diff.git
cd /path/to/rex-review-diff
luarocks --lua-version=5.1 --tree "$PWD/.luarocks" make rex-review-diff-dev-1.rockspec
eval "$(luarocks --lua-version=5.1 --tree "$PWD/.luarocks" path)"
export PATH="$PWD/.luarocks/bin:$PATH"
cyan build --update-all
rex do /path/to/rex-review-diff/build/review-diff.lua dir=/path/to/repo
```

Repeat the `luarocks make` and environment-loading commands after changing the
rockspec or starting a fresh shell. These commands install project-local rocks
only; they do not install or upgrade system prerequisites.

Run the generated entrypoint by its absolute path from the target repository,
or pass `dir=` from elsewhere. Keep `build/rex_review_diff/` beside the
entrypoint when copying or installing it. `build/` is generated output; do not
edit or commit it. Nothing is copied into the target repository.

## Project layout

- `src/review-diff.tl` is the entrypoint source.
- `src/rex_review_diff/` contains the Teal runtime modules and shared types.
- `src/tests/` contains the Teal regression suite.
- `tlconfig.lua` configures Cyan; `rex-review-diff-dev-1.rockspec` pins the
  development rocks.
- `build/` contains generated Lua and is gitignored.
- `scripts/` contains verification and fixture helpers.

## Usage

```sh
rex do /path/to/rex-review-diff/build/review-diff.lua
rex do /path/to/rex-review-diff/build/review-diff.lua staged=true
rex do /path/to/rex-review-diff/build/review-diff.lua untracked=true
rex do /path/to/rex-review-diff/build/review-diff.lua rev=HEAD~1
rex do /path/to/rex-review-diff/build/review-diff.lua rev=main..HEAD
rex do /path/to/rex-review-diff/build/review-diff.lua dir=/path/to/repo
rex do /path/to/rex-review-diff/build/review-diff.lua label='My Review'
rex do /path/to/rex-review-diff/build/review-diff.lua anchor=block:ORIGINAL stop=3
rex do /path/to/rex-review-diff/build/review-diff.lua stop=3
rex do /path/to/rex-review-diff/build/review-diff.lua mode=list --json
```

| Argument | Effect |
| --- | --- |
| `dir` | Repository or subdirectory; defaults to the current directory. |
| `staged` | `true` diffs the index (`--cached`). |
| `rev` | A revision or range passed to `git diff` as one argument. |
| `untracked` | `true` appends each non-ignored untracked file to the capture. |
| `label` | Identifies the review in this Rex session (default `Diff Review`), up to 48 UTF-8 bytes. Use different labels for concurrent reviews. |
| `anchor` | Originating Rex block ID. Normally inferred from `rex.block_id`; callers using a fresh invocation block must pass the original ID explicitly on every `diff`, `list`, and `stop` call. |
| `mode` | `diff` (default) displays the diff; `list` returns its hunk manifest as JSON. |
| `stop` | Replaces the review with an isolated view of one positive hunk number. Not supported by the revdiff backend. |

`render`, `watch`, and `cleanup` are internal modes used by the pager
pipeline, live refresher, and revdiff temp-dir reaper.

Set `REX_REVIEW_DIFF_REVDIFF=0` to disable the revdiff backend (always less) or
`REX_REVIEW_DIFF_REVDIFF=1` to force it (error if missing).

## Optional revdiff backend

When [`revdiff`](https://github.com/umputun/revdiff) is installed on `PATH`,
the diff viewer uses it instead of `less`. revdiff is a single Go binary you
install from its releases (Homebrew, direct binary, or
`go install github.com/umputun/revdiff/app/revdiff@latest`). The less path
is unchanged when revdiff is absent. A `stop=N` request in diff mode is
rejected with a clear error — revdiff has no hunk-targeting equivalent —
and `mode=list` stays a pure manifest in both backends.

| Argument | Effect |
| --- | --- |
| `REX_REVIEW_DIFF_REVDIFF` | `auto` (default): use revdiff when installed; `0` (or `false`/`no`/`off`): force the less path even when installed; `1` (or `true`/`yes`/`on`): force revdiff and fail if it is missing. |

Backend selection is per-process; `mode=list` reports `backend` and
`revdiff_available` without opening anything.

The revdiff review opens as a floating pane (`session.new_layer`) above the
caller's window: revdiff takes keyboard focus inside the pane while the
existing layout stays visible behind it. The pane is created focused and its
layer closes when the review block exits, exactly like any other Rex layer;
zoom is not involved. `rex do` blocks until the review closes. Differences
from the less path: focus is taken (not preserved), the command blocks (it
does not return immediately), there is no live refresh, `stop=N` is rejected,
annotations are captured, and one short-lived private temp dir is used.

The viewer shows the exact same capture the less viewer renders (the same
`git diff` bytes, parsed the same way); revdiff receives a plain unified diff
over stdin, with ANSI escape codes stripped. Annotations collected inside
revdiff are written to a private temporary file which the application reads and
returns as `annotations` (a JSON string field) on the manifest. A clean quit
with no annotations returns `annotated: false` and `annotations: ""`.
`annotated` is derived from the annotations file, so it is `true` whenever
annotations exist; `exit_code` is 10 on revdiff builds that honor the
`REVDIFF_EXIT_CODE_ON_ANNOTATIONS=true` environment variable exported for the
review, and may be 0 on older builds that ignore it. The private temp dir
(created with `umask 077` + `mktemp -d`) has cleanup attempted on every handled
path, and removal failures are logged. If the application is cancelled or killed
mid-review (SIGTERM), a detached cleanup helper — started with the review,
watching a
heartbeat file in the temp dir — closes the stranded review block and reaps the
directory within roughly 30 seconds. Only a kill of the whole process group
including that helper, or a Rex server crash before the review's cleanup
helper started, can leave a directory behind.

revdiff's history auto-save is redirected to the same temporary directory, so
nothing is written under `~/.config/revdiff/history/`; revdiff's config and
environment are neutralized (`--config` pointed at an empty file and every
`REVDIFF_*` variable present in the environment unset via `env -u`), so your
`~/.config/revdiff/config` and color/theme/behavior variables are
ignored.
The capture is fed via `--stdin`, so revdiff's own VCS detection, `R` reload,
history, and `--annotations` preloading are all unused.

Failure behavior: a revdiff review that does not complete within 1 hour, a
non-zero exit code (anything other than `0` or `10`), or a missing rc file
fails the command with a clear error; the block is closed and the private temp
dir removed.
`stop=N` in diff mode is rejected before any viewer opens (reopen in less
mode to use it). An empty capture falls back to the less viewer, which prints
`No changes.`

Not supported in revdiff mode: live refresh/auto-reload, `stop=N`, isolated
hunk views. Use the less viewer for those.

Security note: revdiff is an unpinned external binary not covered by any
published OpenSSF Scorecard results. It is executed with arguments derived
only from `rex.args`; the stdin review flow itself requires no network access,
and the launcher redirects revdiff's known state paths (config, history,
output) into the private temp dir. This is a convention, not a sandbox: the
launcher does not enforce network or filesystem isolation, so revdiff still
runs with the full privileges of the user.

## Scope, views, and live generations

The selected **scope** is the repository plus `rev`/index/worktree selection,
the `untracked` setting, and the originating Rex block. Including the block
prevents cross-anchor reuse from reporting misleading ownership metadata. A
**view** is either the complete diff or one isolated stop. These choices
control what is displayed, not what may be committed.

Commands normally derive the anchor from `rex.block_id`. If your caller runs
each command in a new block, pass `anchor=ORIGINAL_BLOCK_ID` explicitly on every
`diff`, `list`, and `stop` invocation. Otherwise the new block is intentionally
treated as a different review scope.

Scope fingerprints use `rex-review-diff-v3`. Reviews created by earlier versions
have different scope keys and are replaced on their next open.

A matching scope and view is reused. Changing scope replaces the old review and
its watcher. `stop=N` creates an isolated view; reopening without `stop`
restores the complete diff. Unique Rex block IDs let a watcher distinguish its
current pager from a replacement or externally closed review.

Rex block labels hold compact scope and digest keys, the view, the generation,
and any rendering state. They stay within Rex's 128-byte limit and every
update is checked for length and success. These are display synchronization
details, not review approval or identity tokens. Generations increase
monotonically while the same labelled review is replaced.

`mode=list` requires the active review scope when one exists, including the
originating block; use another label for a concurrent scope or reopen diff mode
to replace it. The manifest reports the selected arguments, `view`,
`generation`, `digest`, `total`, and `stops` so D
references can be resolved against the current diff. `backend` reports the
selected viewer; `revdiff_available` reports whether revdiff was installed on
`PATH` (independent of the operator's override); `block_id`, `anchor_id`, and
`reused` identify display ownership when a live view exists. In revdiff mode the
manifest also carries `annotated`, `annotations`, and `exit_code`, populated
after the review completes.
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

In the less viewer, the diff opens to the right of the originating Rex block
with `focus=false`. The helper targets 100 columns for the diff while
preserving 60 columns for the calling pane. If the window is narrower, the
diff receives the remaining width; if no positive width remains, creation
fails before changing the layout.

The revdiff backend opens the review as a floating pane (`focus=true`) over
the calling block's window — revdiff is a keyboard-first TUI and takes the
keyboard inside the pane; the application blocks until the review closes. Live
refresh and `stop=N` do not apply to it.

The less viewer's pager pipeline is `rex do … mode=render | less -R`. Before rendering, the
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

With the less viewer, the opening `rex do` is non-blocking: a review may
remain open and update while work continues. With the revdiff backend, the
opening `rex do` blocks until the review closes (the same contract revdiff
ships in its Rex launcher). A calling program may require the user to see the
latest complete diff and explicitly approve before publishing changes; that is
a conversation and workflow rule, not state controlled by this application.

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

The revdiff backend is the one exception to the no-temp-files rule: it
creates a short-lived private temp dir (spool, config, output, stderr, rc, and
a bounded history dir). Cleanup is attempted after the review completes,
whether the review succeeds, fails, or is cancelled by the user, and removal
failures are logged. The revdiff binary
itself is not vendored or pinned — it is expected on `PATH` and is executed
with arguments derived only from `rex.args` and the capture; the stdin review
flow requires no network access, though no isolation is enforced.
