# rex-review-diff

A [Rex](https://www.superlogical.com/rex) Lua script that shows the pending
git diff in a floating Rex window layered over the editor, as a colorized
`less -R` view of `git --no-pager diff --color=always`.

The layer is reused across runs. Re-running while a review pager is still
open attaches a fresh pager in the same floating layer (anchored at the stale
block) and closes the old one. Pressing `q` in the pager exits `less`, which
closes the layer; the next run then opens a new one.

## Requirements

- Rex server running and `rex` CLI on `PATH`.
- `git`, `less`, and `sh` on the machine. The script is Lua 5.1, run by Rex.

## Install

Clone the repository and run the script from it:

```sh
git clone https://github.com/pshickeydev/rex-review-diff.git
```

Two ways to run it, from the clone or from the target repository:

```sh
# From the clone, pointing at the other repository
rex do ./review-diff.lua dir=/path/to/project

# From inside the other repository, using the absolute script path
cd /path/to/project
rex do /path/to/rex-review-diff/review-diff.lua
```

There is no build step and no dependency to install beyond the Rex server,
`git`, and `less`.

## Usage

Run from the target repository with the script at its absolute path, or from
anywhere with `dir=/path/to/project`:

```sh
cd /path/to/project && rex do /path/to/rex-review-diff/review-diff.lua
rex do /path/to/rex-review-diff/review-diff.lua dir=/path/to/project
```

Argument reference (all optional; shown assuming the script is reachable as
`review-diff.lua`):

```sh
rex do review-diff.lua                    # diff the working tree
rex do review-diff.lua staged=true        # the index (--cached)
rex do review-diff.lua rev=HEAD~1         # a revision
rex do review-diff.lua rev=main..HEAD     # a range
rex do review-diff.lua dir=/path/to/repo  # another repository
rex do review-diff.lua focus=false        # don't raise/focus the layer
rex do review-diff.lua label="My Review"  # separate layer per label
rex do review-diff.lua --args '{"bounds":{"x":0.1,"y":0.1,"w":0.8,"h":0.8}}'
```

Arguments:

| Argument | Effect |
| --- | --- |
| `dir` | Repository or subdirectory; defaults to the current directory. |
| `staged` | `true` diffs the index (`--cached`). |
| `rev` | A revision or range passed to `git diff` as a single argument. |
| `label` | Block label used to find the layer to reuse (default `Diff Review`). |
| `bounds` | Layer bounds as `{x, y, w, h}` fractions of the window; JSON object or a JSON string with `key=value` syntax, or via `--args`. Only used when a layer is created. |
| `focus` | Whether to raise and focus the layer (default `true`). |

`rex do ./review-diff.lua` only works when the script is in the current
directory; from another repository, use the absolute path to the script or
pass `dir=/path/to/project`. Nothing is copied into the target repository.

## Safety behavior

The script preflights the exact `git diff` argv (with `--quiet`, including
`--cached` and `--end-of-options` when applicable) before replacing the
current pager. Any exit code other than 0 (no changes) or 1 (changes) — e.g.
128 for a bad revision or 129 for a `--cached` range — fails the script and
leaves the current review layer untouched.

A refresh reuses the layer only when every block in the existing layer carries
the review label. If the user took the layer over with their own block, a
fresh layer is created instead.
