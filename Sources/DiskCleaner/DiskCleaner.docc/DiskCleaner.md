# ``DiskCleaner``

Reclaims disk space from build output and landed branches without taking anything that is still wanted.

## Overview

Three commands, all outside the gate: `quality-gate clean` for this project, `clean sweep` for idle build output
across many, and `clean landed` for worktrees and branches whose work is on the default branch. None of this is a
`QualityChecker`: checkers observe and report, and this deletes the very `.build` that index-backed checkers read.

See <doc:ReclaimingDiskSpaceGuide> for the commands and the rules each one follows.

## Topics

### Guides

- <doc:ReclaimingDiskSpaceGuide>

### This project

- ``DiskCleaner/DiskCleaner``
- ``CleanupSummary``

### Across projects

- ``BuildSweep``
- ``LandedWork``
- ``PullRequestSource``
- ``GitHubPullRequests``

### Plans and safety

- ``CleanupItem``
- ``Decision``
- ``RemovalReason``
- ``KeepReason``
- ``Remover``
- ``UsageProbe``
- ``SystemUsageProbe``
- ``UsageSnapshot``
- ``CleanupFlags``
