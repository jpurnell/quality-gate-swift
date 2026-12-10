# Reclaiming Disk Space

What each cleanup command removes, what it refuses to remove, and how to protect something.

## The commands

```bash
quality-gate clean                       # this project's .build and .docc-build; --preview to look first
quality-gate clean sweep --root ~/code   # idle build output under a directory
quality-gate clean landed                # this repository's landed worktrees and branches
quality-gate clean landed --root ~/code  # the same, for every repository directly below
```

`sweep` and `landed` only preview until `--apply` is added. `--dry-run` or `--preview` anywhere on the line wins
over `--apply`.

## Sweeping build output

A candidate is a `.build` beside `Package.swift` or holding `CACHEDIR.TAG`, a `.docc-build`, a `node_modules`
beside `package.json`, or a child of `--derived-data`. Symbolic links are not followed.

A project is dated by its newest change, in source or in build output. The gate's own cache, timing and index
database files do not count, so running the gate over many projects does not make them all look busy.

Output is removed when the project has been unchanged for `--idle-days` (3). With `--ceiling-gb`, the oldest output
is also removed while the total exceeds it, sparing anything changed in the last hour.

## Removing landed work

`origin` is fetched first; a repository that cannot be fetched is left alone. A branch has landed when it had
commits of its own and all of them are on the default branch, or a merged pull request records its tip (through
`gh`, when installed). Work whose history was rewritten is not recognised, and is kept.

A worktree is kept when it is locked, detached, unlanded, in use, has uncommitted or untracked files, or holds
ignored files other than build output. `--remote` also deletes landed branches on `origin`, running the usual
pre-push hook; `--build` also deletes the main checkout's `.build`.

## What is never taken

- Files git tracks, even inside a directory named `.build`.
- Anything a running process is working in or names. If that cannot be determined, nothing is removed.
- A project whose `.quality-gate.yml` cannot be read.

## Protecting something yourself

```yaml
clean:
  keepBuild: true                       # something runs a binary from .build
  preserve: [".build/gallery-shots"]    # removed around, never removed
```

## What this cannot see

The in-use check looks at working directories and command lines at one moment. A scheduled job that runs a binary
from `.build` through a script is invisible between runs: set `keepBuild` for it.
