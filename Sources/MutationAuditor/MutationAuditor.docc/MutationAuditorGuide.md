# Finding faults the tests do not notice

Run the mutation checker on the code you changed, read what survives, and decide what each survivor means.

## Overview

A **mutant** is a copy of your code with one small fault in it. If the tests fail against the mutant, they noticed the
fault: the mutant is **killed**. If every test passes, a real bug of the same shape would ship: the mutant **survived**,
and the checker reports it where it was made.

### Running it

```bash
quality-gate mutation                                # files changed against the merge base
quality-gate mutation --file Sources/Pricing/Tax.swift
quality-gate mutation --module Pricing
quality-gate mutation --all
quality-gate mutation --regression main..HEAD        # replay fix: commits against their parents
```

`quality-gate --check mutation` runs the same checker inside an ordinary gate run, on the configured scope.

It runs **only when named**: `--check mutation`, `quality-gate mutation`, or `mutation` listed in `enabledCheckers` or
`includedCheckers`. `--check all`, `enabledCheckers: [all]`, a `--profile` and `--full` never select it. The pre-push
hook and CI run `--check all`, and a checker that builds and tests the package once per mutant has no place on every
push.

### What it does to your tree

Nothing. Every mutant is written to a clone under `.build/gate-mutation/clone`, re-synced from the working tree at the
start of each run so its build stays incremental. The working tree's digest is taken before and after; if something
else edited the tree during the run, a note says so.

### The operators

| Family | Edit |
|---|---|
| boundary | `<` ↔ `<=`, `>` ↔ `>=` |
| equality | `==` ↔ `!=` |
| arithmetic | `+` ↔ `-`, `*` ↔ `/` |
| logical | `&&` ↔ `\|\|` |
| constant | an integer literal plus one |
| negate | an `if`, `guard` or `while` condition, as a whole |

Not mutated: attributes, string literals, `#if` conditions, `#if DEBUG` code, enum raw values, macro arguments, and the
arguments of `precondition`, `assert`, `fatalError`, `print` and logging calls. Floating-point literals are left alone
in this release. Three sites are skipped and counted: a strict/non-strict comparison against zero inside a condition
(at zero both forms almost always agree; every equivalent mutant the spike found had this shape), a `+`/`-` swap whose
right operand is `0` or a `*`/`/` swap whose right operand is `1` (the result cannot change), and an integer literal
beside a bitwise operator.

### Reading a run

```text
Sources/Adult/Adult.swift:2:9: warning: [mutation.survived] `>=` → `>` in isAdult(_:): no test failed (AdultTests)
Sources/Adult/Adult.swift:6: note: [mutation.uncovered] no test executes this line (1 mutant not run)
note: [mutation.summary] mutation: 3 generated · 2 viable · 0 unviable · 1 killed · 0 timeout · 1 survived · 1 uncovered — score 0.500 · scope files (1 files) · complete
```

- **killed** and **timeout** count as detected. A timeout is believed only after a retry at twice the limit.
- **survived** is the finding.
- **unviable** mutants did not build; they are counted and left out of the score.
- **uncovered** lines are executed by no test at all, which is a more basic finding than a survivor.

The score is detected over detected plus survived. A run that could not examine something says so: a red, flaky or
empty baseline makes its files *not analyzed*, and a capped run is *incomplete*. Both are warnings, never a pass.

### Cost

The first pass in a repository runs every covered mutant, however long that takes. It records each verdict against the
file's content, the content of the tests that ran, the operator set and the toolchain, and later passes reuse every
verdict whose key is unchanged. Each mutant is timed out at the mean plus three standard deviations of recent mutant
durations. Optional caps, `maxMutantsPerRun`, `maxMinutes` and `targetMinutes`, trade completeness for time, and a
capped run says it is incomplete.

### What to do with a survivor

Every survivor comes with a recommendation (`note: [mutation.fix]` in text output, `advice` in `--json`, the
diagnostic's suggested fix in Xcode and the reporters). Where the code compares a parameter with a literal it names the
input that separates the original from the mutant, and what each gives there:

```text
Sources/Adult/Adult.swift:2:9: warning: [mutation.survived] `>=` → `>` in isAdult(_:): no test failed (AdultTests)
Sources/Adult/Adult.swift:2:9: note: [mutation.fix] Test `isAdult(_:)` with `age` = 18: there `>=` gives true and `>` gives false; no other input tells them apart.
```

In a longer expression, or against a value the caller cannot set, it names the case (both sides equal, exactly one side
true, both branches) without inventing a value. It never writes the assertion: what the *function* should return is
not knowable from the syntax, and a guessed expectation is a test that passes for the wrong reason.

1. **Write the test that kills it.** The recommendation says which; the diagnostic names the tests that ran.
2. **Remove the code**, if nothing observable depends on it.
3. **Acknowledge it as equivalent**, if the change cannot alter behaviour. Check the claim with a test first where you
   can: two arithmetic forms that are equal in algebra are not equal in floating point, and that has been mistaken for
   equivalence before.

```bash
quality-gate mutation acknowledge 'Sources/Pricing/Tax.swift:41:17:boundary:>=' \
  --reason "At zero both branches return the untaxed amount, so the two comparisons agree everywhere."
```

The acknowledgement is stored in `.quality-gate-mutation-equivalents.json` with the file's digest. It stops applying the
moment the file changes, it is listed on every run, and a justification the gate's validator refuses is reported.

### Fix commits

A regression test should fail on the code it guards against. `--regression` takes each `fix:` commit in a range, puts
its new and changed tests on its parent's source, and runs only their suites. **reproduced** is the good outcome.
**not-reproduced** is a warning at the test file: the test passes on the old code, so it does not show the bug.
**unbuildable** means the test uses API the fix added; when several files changed, each is tried alone, so one that
does compile is still checked. With `mutation.regression.onPush: true`, the pre-push hook replays every pushed fix —
and only that: no mutants run at a push unless the run named `mutation`.

### Configuration

```yaml
mutation:
  scope: changed
  maxMinutes: 120
  exempt:
    - path: "Sources/*/Generated/*"
      reason: "Generated by the schema tool each build; tests cover the generator, not its output."
  regression:
    onPush: true
```
