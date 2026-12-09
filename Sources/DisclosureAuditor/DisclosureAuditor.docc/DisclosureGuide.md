# Any repository could go public today

The standing property this checker protects, and how to read what it says.

## Overview

The usual way to publish a private repository is a preparation step: read everything, cut files, export a snapshot. That step
has been taken three different ways, was improvised each time, and let things through each time. The position behind this
module is that there should be no preparation step. Information that cannot be published should never reach even a private
repository, so flipping a repository to public needs no work.

That is a property to *check on every commit*, not a state to reach before a release.

## Where each kind of information lives

| You need to write down | It goes in |
|---|---|
| Why a feature exists, who asked, the plan | the companion repository `<name>-project`, private, with `project/` git-ignored here |
| Hostnames, addresses, deployment steps | an ops repository, or the companion |
| The words that must not appear | a terms file outside the repository (`disclosure.termsPath`) |
| A credential | the Keychain |
| A path to a sibling repository | a relative path |
| An address in documentation | a reserved documentation address (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) |

## What the checker needs no list for

Four rules are structural: they look at a path or a line and nothing else.

- `disclosure.companion-content`: a tracked top-level `project/`, `HANDOFF.md`, `MIGRATION_REPORT.md`, `CLAUDE.local.md` or
  `.claude/settings.local.json`.
- `disclosure.private-address`: an RFC 1918, tailnet (carrier-grade NAT) or link-local address. Documentation ranges and loopback
  are fine, and a version string such as `10.0.1.5.2` is not an address.
- `local-hostname` (under `disclosure.`): a `.local` name. Swift members named `local` are not host names.
- `disclosure.derived`: a value this machine says is its own. The account is matched as a home path
  (`/Users/<account>`), never as a bare name, because the owner's public login appears in every repository URL.
  The owner's name on an attribution line (`// Created by …`, `// Copyright …`, a LICENSE's `Copyright …`) is authorship, not a
  finding; an address or a home path on that line, and the same name anywhere else, still are.

### An address under test

A test that proves a library refuses a private or link-local address must contain one. Write the reason on the line directly
above it:

```text
// Justification: the refusal test hands the client the cloud metadata address to prove it is refused
let target = metadataAddress
```

`disclosure.private-address` then excuses that one line. This is for addresses under test, not a general escape hatch:

- The grammar is the other auditors': a whole-line `//` comment containing `Justification:` and a reason, held to the same bar
  (at least eight words, not a stock phrase). A missing or empty reason is still a finding.
- It covers the next line only, and only `private-address`: a name, host, home path, term, trailer or companion file on the
  same line is still a finding. It works only in files where `//` is a comment (swift, c, cpp, m, java, kt, js, ts, go, rs, cs).
- Excused lines are not dropped. Each is a `disclosure.justified` note with its place and reason (never the address), the
  coverage note counts them, and `--flip-readiness` prints the counts. The pre-commit hook applies the same rule.
- History is judged per commit on that commit's own diff: a commit that added the address with the justification above it
  is justified; one that did not is a finding. A bare address in an older commit stays a finding after a later commit adds the
  comment, because that published blob had none. Remedies: rewrite history with `disclosure scrub`, or accept the finding for a
  repository that is not being flipped.

`disclosure.term` needs a terms file. It lives outside the repository, because a list of the names being hidden, committed to
the repository they are hidden from, is the index an attacker would look for first.

## Three levels, off by default

```yaml
disclosure:
  enforcement: advisory   # off | advisory | enforce
  termsPath: ../Thing-project/disclosure-terms.txt
```

`off` is the default for every existing repository: the checker does not run in the gate, though the questions the owner asks
still work. `advisory` reports warnings and never fails. `enforce` makes findings errors. A repository moves
`off`, `advisory`, `enforce`. The coverage note states the level on every run, so a repository left on `off` reads as off and
not as a green result.

### The hooks

`scripts/install-hooks.sh` installs two hooks that follow the same level. The pre-commit hook runs
`quality-gate disclosure --staged` first, which reads only the lines the commit would add, so a refusal comes before the
build is warmed. The commit-msg hook runs `quality-gate disclosure --commit-msg <file>`, which checks the message for
forbidden trailers (`Claude-Session` and `Co-Authored-By` by default, `trailers.forbid` to change them), the address the
commit will be made under, and the same terms and structural rules as the tree. At `off` both are silent. At `advisory`
they print and let the commit through. At `enforce` they refuse it, and a staged diff or message that could not be read is
also a refusal, because a hook that could not look did not look.

## Reading a verdict

`quality-gate disclosure --flip-readiness` exits 0, 1 or 2.

- **flippable** (0): nothing found, and every source the run was configured to consult answered.
- **not flippable** (1): something was found. It names each class, how many places and commits, and the first commit that
  introduced it, which turns remediation into a decision instead of archaeology.
- **unknown** (2): nothing was found, but a source could not be consulted: no terms file, a machine that cannot say who its
  owner is, a shallow clone. A run that could not look is not a run that looked and found nothing, so this is never
  reported as flippable.

## The fleet survey

`quality-gate disclosure --fleet` surveys every repository under a directory, one after another, and writes nothing inside
any of them. Each lands in a tier:

- **C**: flippable today.
- **B**: the tree has findings and every commit carrying one is unpushed, so an ordinary commit or a local rewrite fixes it.
- **A**: published history carries findings; the remedy is a rewrite into a new repository.
- **X**: cannot be assessed (a shallow clone, no commits, a source that was absent). Never counted as clean.

A repository with no remote has no knowable "unpushed", so its history counts as published.

## What it cannot do

It finds the names it is told or can derive. A client's name nobody put in the terms file passes. The derived set depends on
the machine, so a run in CI, which is not the owner's machine, derives nothing and says so rather than reporting a clean
tree. And there is no `--fix`: a person decides what each finding means, because an automatic replacement would need the
very term it is hiding and would write it into the history.

## Scrubbing a repository that cannot go public as it is

`quality-gate disclosure scrub <repo> --into <path>` rewrites a repository's history into a new one. It is a dry run unless
`--execute`: the same pipeline with the output discarded, so the counts are the real counts and nothing is created.

What it removes is what the checker reports: companion content (`project/`, `HANDOFF.md`, `MIGRATION_REPORT.md`,
`CLAUDE.local.md`, `.claude/settings.local.json`), the forbidden trailers (`disclosure.trailers.forbid`), addresses (every
address that is not a no-reply one becomes the identity given with `--as "Name <address>"`) and private names. A name is
replaced only when the terms file maps it to a public description (`HostApp = a device-monitoring app`), only in the exact
case that was mapped, and only as a whole name: `HostAppKit` is a different thing and is counted and left. A name with no
description is left for the scan to keep reporting.

The engine is this package's own: `git fast-export`, a transform, `git fast-import`. It does not use `git filter-repo`, so the
scan and the scrub share one definition of a leak and nothing needs installing. A commit whose changes were all dropped is
removed and its children reparented on the nearest survivor. Only branches and tags are exported, never `refs/pull/*`.

The original is only read: its refs are recorded before and after. The result is then verified against the original by
recomputation (every ref present, commit counts differing only by the commits that became empty, the tree at every ref equal to
the original's minus exactly the plan, no dropped path anywhere in history) and scanned with `--flip-readiness`. The command
exits 0 when verified and flippable, 1 when the scrub or its verification failed, and 2 when it verified but the result is not
flippable, which means a name still needs a description or a decision. Nothing is pushed and nothing is deleted.

Add `--extract-to <path>` and the companion content is not discarded: the same engine, run the other way, carries it with its
history into a new private repository (the `project/` prefix becomes the root, so `project/master_plan.md` is
`master_plan.md`; messages and addresses are kept as written, because that repository is private). No remote is created.
The two results partition the original: every path ends up in exactly one of them.

## Private names that are not in the terms file

A private repository's name in a public one is a disclosure the terms file would only catch if someone had listed it.
`disclosure.derive: [..., siblings]` derives them instead. `quality-gate disclosure --refresh-names` asks GitHub which of your
repositories are public and writes the names of the others (leaving out clones of other people's) to
`~/.config/quality-gate/disclosure-derived-names`, outside every repository; the `siblings` source reads that file. It is the
one command that uses the network, it prints counts and never a name, and if GitHub cannot be asked it writes nothing.
