# ``MutationAuditor``

Tests must fail when the code is wrong: surviving mutants, and fix commits whose tests pass on the code they fixed.

## Overview

A test suite can be green, well shaped and well reviewed and still not notice a `>=` that became `>`, because no test
sits on the boundary. This checker measures that directly. It makes one small fault at a time in a scratch clone of the
package, runs the tests that exercise the file, and reports each fault no test noticed where it was made.

It is opt-in and advisory: not in the default set, and every finding is a warning or a note. See
<doc:MutationAuditorGuide> for how to run it, read it, and act on what it reports.

## Topics

### Guides

- <doc:MutationAuditorGuide>

### The checker

- ``MutationAuditor/MutationAuditor``
- ``MutationDiagnostics``
- ``MutationAdvice``

### Mutants

- ``MutantEnumerator``
- ``Mutant``
- ``MutationSite``
- ``MutationOperator``
- ``MutantClass``

### Running them

- ``MutationEngine``
- ``MutationRequest``
- ``MutationReport``
- ``ScratchClone``
- ``DurationHistory``
- ``CoverageMap``

### Fix commits

- ``RegressionValidator``

### Equivalent mutants

- ``EquivalenceLedger``
