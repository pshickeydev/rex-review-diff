# Instructions for AI agents and contributors

This repository is a single Rex Lua script, `review-diff.lua`, plus `stylua.toml`.

## Project overview

`review-diff.lua` opens the pending git ref/index/working-tree diff in a floating
Rex layer running `less -R`. There is no build step and no dependency beyond the
Rex server, `git`, `less`, and `sh`.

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
`--cached` range must fail before the existing review layer is replaced; refresh
must reuse only all-review-labeled layers; pressing q in the pager must close
the layer.

## Invariants

- Rex runs Lua 5.1: no `goto`, no integer division.
- The script preflights the exact `git diff` argv it will run (`--quiet`,
  `--cached`, `--end-of-options`) before touching the review layer, and rejects
  every exit code except 0 and 1.
- Keep the `git_diff_argv` builder shared between the preflight and the pager
  pipeline. Do not add a second argument builder.
- The floating layer is reused only when every block in it carries the review
  label. If the user changed the layer's block, make a new layer.
- Blocks are created through Rex APIs (`session.new_layer`, `session.new_split`);
  `block.close` ends the stale pager after the new one spans the layer.

## Style

Formatting is pinned by `stylua.toml` (2-space indent, double quotes,
`syntax = "Lua51"`, one-line guards preserved via
`collapse_simple_statement = "Input"`). Run `stylua .` before committing.
