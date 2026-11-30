# ``DisclosureAuditor``

Whether a repository could be made public today, with its full history.

## Overview

Most of what stops a repository being published is not a secret. It is a proposal that names the client who asked for the
feature, a session link in a commit message, the owner's home directory in a configuration file, a `*.local` host name in a
deployment note. Each arrived innocently, and each is permanent once it is in history.

This module finds them, and answers one question about any repository: *could it be made public today?* The checker reads
the working tree at the level the repository configures; `quality-gate disclosure --flip-readiness` reads the tree and all
of history; `quality-gate disclosure --fleet` asks the question of every repository in a directory.

A finding names a class and a place and **never the match**. ``DisclosureFinding`` has no field that could hold what it
found, so a report, a SARIF upload and a corpus record cannot leak it. See <doc:DisclosureGuide> for the design, the
three enforcement levels and what the verdicts mean.

## Topics

### Articles

- <doc:DisclosureGuide>

### The checker and its questions

- ``DisclosureChecker``
- ``FlipReadinessAnalyzer``
- ``FleetSurvey``

### What it looks for

- ``StructuralRules``
- ``DerivedTerms``
- ``TermsFile``
- ``LineMatcher``
- ``MachineIdentity``
- ``LiveMachine``

### Results

- ``DisclosureClass``
- ``DisclosureFinding``
- ``ClassCounts``
- ``FlipReadiness``
- ``FixTier``
- ``FleetEntry``

### Reading git

- ``GitRepository``
- ``TreeScanner``
- ``HistoryScanner``
