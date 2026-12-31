#!/bin/bash
# Installs a git pre-push hook that verifies a clean build and passing tests.
# Usage: ./scripts/install-hooks.sh [--force]
#
# Re-running updates hooks this script previously wrote. --force replaces hooks it
# did not write.

set -euo pipefail

# `--git-path hooks`, not `<toplevel>/.git/hooks`. In a worktree `.git` is a *file*, so the
# composed path is not a directory and this script died with "Not a directory" — in every
# worktree, which is where all the work happens. The hook therefore could not be reinstalled
# from anywhere useful and silently stayed at whatever version predated the worktrees: an
# installer that only runs where nobody stands is indistinguishable from no installer.
HOOK_DIR="$(git rev-parse --git-path hooks)"
HOOK_FILE="$HOOK_DIR/pre-push"

# Refusing outright to touch an existing hook made this script write-once: every
# repository that had ever run it was pinned to whatever the hook said that day, and a
# correction here reached none of them. That is how the pre-push hook stayed on the
# default checker set across the fleet. A hook this script wrote carries the marker
# below and is safe to replace; anything else is someone's own work and still needs
# --force.
MARKER="installed by scripts/install-hooks.sh"
FORCE="${1:-}"
if [ -f "$HOOK_FILE" ]; then
    if grep -q "$MARKER" "$HOOK_FILE" 2>/dev/null; then
        echo "Updating pre-push hook at $HOOK_FILE (previously installed by this script)"
    elif [ "$FORCE" = "--force" ]; then
        echo "Replacing pre-push hook at $HOOK_FILE (--force)"
    else
        echo "pre-push hook at $HOOK_FILE was not written by this script."
        echo "Inspect it, then re-run with --force to replace it."
        exit 1
    fi
fi

cat > "$HOOK_FILE" << 'HOOK'
#!/bin/bash
# quality-gate pre-push hook (installed by scripts/install-hooks.sh)
set -euo pipefail

# Drain the ref list git writes to our stdin, and keep the build tools off that
# pipe. Without this the hook runs, passes, prints its success line — and then
# git dies with SIGPIPE (exit 141) and the ref never moves. A push that reports
# success and does nothing is worse than one that fails, because the only
# evidence is a `git ls-remote` nobody runs.
#
# This is one of two mechanisms that produce that same silent failure, and it is
# not the one to remove if pushes start dying again. The other is the transport:
# git opens the ssh connection to the remote BEFORE running this hook, then
# leaves it idle for however long the build and tests take. The server drops an
# idle connection well before ten minutes, so git writes the pack to a closed
# socket and takes SIGPIPE after this hook has already printed success. The
# defence for that one lives in ~/.ssh/config, not here:
#
#     Host github.com
#         ServerAliveInterval 30
#         ServerAliveCountMax 40
#
# A push that landed under a hook WITHOUT this drain, but with those keepalives
# set, is on record (4470dfa) — so the two are complementary rather than
# alternatives. Keep both. Removing either leaves a failure whose only symptom
# is a ref that did not move.
#
# Related but distinct: `git push … | tail` reports tail's exit code, so the
# failure looks like a clean push. Verify by transfer — `git ls-remote origin
# <branch>` — never by exit status.
#
# The list is read in full before anything is judged, so it still drains even when a check
# below refuses the push.
REFS="$(cat)"

# Refuse commits that change no files.
#
# `git commit` will not make one by default, but a stash-and-rebase sequence can leave a commit
# whose message describes work that sits in a stash instead. That happened in jpurnell.github.io:
# "Add ORCID references" (5afd06c) pushed, passed the gate, deployed — and changed nothing,
# because the edits were in stash@{0}. The site simply did not update, which looked like a
# failed push. Merges are skipped (diff-tree prints nothing for them), and a new branch is
# judged only on commits the remote does not already have, so history that predates this check
# never blocks a push. An intentionally empty commit can still go with `--no-verify`.
ZERO="0000000000000000000000000000000000000000"
while read -r _local_ref local_sha _remote_ref remote_sha; do
    [ -z "${local_sha:-}" ] && continue
    [ "$local_sha" = "$ZERO" ] && continue
    if [ "$remote_sha" = "$ZERO" ]; then
        new_commits="$(git rev-list --no-merges "$local_sha" --not --remotes)"
    else
        new_commits="$(git rev-list --no-merges "$remote_sha..$local_sha")"
    fi
    for commit in $new_commits; do
        if [ -z "$(git diff-tree --no-commit-id --name-only -r "$commit")" ]; then
            echo "❌ $(git log -1 --format='%h %s' "$commit") changes no files — push blocked."
            echo "   Its changes may be in a stash: run \`git stash list\`."
            exit 1
        fi
    done
done <<< "$REFS"

# Run the gate, not a private copy of build+test.
#
# This hook used to invoke `swift build` and `swift test` directly. The gate runs both as
# checkers, so the coverage was duplicated — and because the hook never called the gate, it
# could not use the gate's result cache. Every push paid the full build and suite again,
# minutes after the pre-commit hook had just run them over the same tree. Measured at 308s on
# a push where nothing had changed since the commit.
#
# Running the gate instead is the same build and the same suite, plus the twenty-odd static
# checkers the raw commands never ran at all, and it is cache-aware.
#
# The fallback below matters: if the gate is not installed, verifying nothing is not an
# option, so the old commands still run.
# Resolved rather than hardcoded. This was a single absolute path — the one this tool happens
# to be installed at on one machine. Anywhere else the hook found nothing there, printed its
# "skipping" line and exited 0, so a repository with hooks installed was not gated and said so
# only in a line nobody reads. PATH first, that path as a fallback, and QG_BIN to override.
QG_BIN="${QG_BIN:-$(command -v quality-gate 2>/dev/null || echo /usr/local/custom/bin/quality-gate)}"
if [[ ! -x "$QG_BIN" ]]; then
    echo "⚠️  quality-gate not found — falling back to build + test"
    swift build < /dev/null 2>&1 | tee /tmp/qg-build.log
    if grep -q "error:" /tmp/qg-build.log; then
        echo "ERROR: Build failed. Fix before pushing."
        exit 1
    fi
    if ! swift test < /dev/null 2>&1 | tee /tmp/qg-test.log; then
        echo "ERROR: Tests failed. Fix before pushing."
        exit 1
    fi
    echo "Pre-push passed (build + tests, no gate)."
    exit 0
fi

# Warm the build and test caches before the gate runs.
#
# The gate's checkers each carry a wall-clock budget. Those budgets are meant to bound how long
# a check *runs*, but a cold tree makes them bound compilation too — and compiling 120 targets
# is not what a timeout is there to catch. The symptom is a checker that dies at exactly its
# ceiling having found nothing, which reads as a hung tool.
#
# Output is discarded and failure is ignored on purpose: this step exists to move work out from
# under a timer, not to judge anything. A build that genuinely fails is the `build` checker's
# finding to report, with its diagnostics, a moment later.
#
# The gate does the warming (`quality-gate warm`), so what is warmed is exactly the build the
# `build` checker runs next: the same `swift`, the same arguments — `--build-tests`, the
# configured traits, the type-checker threshold when one is set — and the same environment.
# This step used to run `swift build --build-tests` itself, and that was a second definition of
# the build that drifted from the first in two ways. It took `swift` from the hook's PATH, which
# on a Mac with `/usr/bin` ahead of swiftly is Xcode's compiler, so every hook recompiled all of
# the package that the developer had just built with swiftly's. And it passed none of the
# configured traits or flags, so with either set, the `build` checker found the products the
# wrong shape and rebuilt them under its timer — the cost this step exists to move.
#
# Why warm at all, when `build` runs first and is never replayed from the cache: its budget
# follows its last successful run, and that is usually a warm one. A tree gone cold since —
# a toolchain change, a branch switch across the manifest — meets a budget sized for a warm
# tree. `warm` has the cold-tree allowance.
#
# A gate older than `warm` exits 64 (no such subcommand); for that case alone the old command runs.
echo "   warming build and test caches..."
warm_status=0
"$QG_BIN" warm < /dev/null > /dev/null 2>&1 || warm_status=$?
if [[ $warm_status -eq 64 ]] && command -v swift >/dev/null 2>&1; then
    swift build --build-tests < /dev/null > /dev/null 2>&1 || true
fi

# `--check all`, not the default set.
#
# The default set omits the checkers that are opt-in on convention — `doc-run`,
# `doc-claims`, `doc-generated` — and `xcode-build`, which opts out on cost. A push
# is the last moment the omission is cheap to correct, and the omission is not
# theoretical: four iConquer repositories carried doc-run failures for two months
# (a crash, three hangs, one non-deterministic article) while every local gate run
# reported 0 errors, 0 warnings. Nothing was broken about the checker. It was simply
# never selected, and CI — which does pass `checks: "all"` — was disabled on two of
# the four and absent on a third.
#
# The cost is small where it is small: `xcode-build` is 1ms on a SwiftPM package with
# no project to build, and `doc-run` is ~0.65s per article on a healthy catalogue.
# Where it is expensive, it is expensive because there is something real to check.
echo "Pre-push: running quality gate (all checkers)..."
if "$QG_BIN" --check all < /dev/null 2>&1; then
    echo "Pre-push passed (quality gate)."
else
    echo ""
    echo "❌ Quality gate FAILED — push blocked."
    exit 1
fi
HOOK

chmod +x "$HOOK_FILE"
echo "Installed pre-push hook at $HOOK_FILE"

# ---------------------------------------------------------------------------
# pre-commit
#
# CLAUDE.md states that a pre-commit hook runs the gate on every commit. That was true of one
# machine and not of the repository: nothing here installed it, so a fresh clone had no
# pre-commit enforcement whatsoever while the documentation said otherwise. Installed here so
# the claim and the repository agree.
# ---------------------------------------------------------------------------
COMMIT_HOOK="$HOOK_DIR/pre-commit"
if [[ -f "$COMMIT_HOOK" ]] && ! grep -q "$MARKER" "$COMMIT_HOOK" 2>/dev/null && [ "$FORCE" != "--force" ]; then
    echo "pre-commit hook at $COMMIT_HOOK was not written by this script; left alone."
else
    cat > "$COMMIT_HOOK" << 'COMMITHOOK'
#!/bin/bash
# quality-gate pre-commit hook (installed by scripts/install-hooks.sh)
#
# Output is never truncated. This ran `| tail -3` for a time, which kept the summary line and
# discarded the findings above it — so a blocked commit reported only that it had been blocked.
# Reading three lines of a report is not reading the report.
set -uo pipefail

# Resolved rather than hardcoded. This was a single absolute path — the one this tool happens
# to be installed at on one machine. Anywhere else the hook found nothing there, printed its
# "skipping" line and exited 0, so a repository with hooks installed was not gated and said so
# only in a line nobody reads. PATH first, that path as a fallback, and QG_BIN to override.
QG_BIN="${QG_BIN:-$(command -v quality-gate 2>/dev/null || echo /usr/local/custom/bin/quality-gate)}"
if [[ ! -x "$QG_BIN" ]]; then
    echo "⚠️  quality-gate not found — skipping pre-commit checks"
    exit 0
fi

# The disclosure check on what this commit adds, before the slow part.
#
# `disclosure.enforcement` decides what it does: `off` (the default) prints nothing and exits 0,
# `advisory` prints warnings and exits 0, `enforce` refuses the commit. It reads only the staged
# diff, so it is quick enough to run first, and a refusal arrives before the build is warmed
# rather than after minutes of it. Exit 64 is "no such subcommand": a gate installed before this
# check existed is not a reason to block a commit, so that one case is skipped, loudly.
"$QG_BIN" disclosure --staged
disclosure_status=$?
if [[ $disclosure_status -eq 64 ]]; then
    echo "⚠️  this quality-gate predates the disclosure check — skipping it"
elif [[ $disclosure_status -ne 0 ]]; then
    echo ""
    echo "❌ Disclosure check FAILED — commit blocked."
    echo "   See the findings above; each names a class and a place, never the match."
    exit 1
fi

# Warm the build and test caches before the gate runs.
#
# The gate's checkers each carry a wall-clock budget. Those budgets are meant to bound how long
# a check *runs*, but a cold tree makes them bound compilation too — and compiling 120 targets
# is not what a timeout is there to catch. The symptom is a checker that dies at exactly its
# ceiling having found nothing, which reads as a hung tool.
#
# Output is discarded and failure is ignored on purpose: this step exists to move work out from
# under a timer, not to judge anything. A build that genuinely fails is the `build` checker's
# finding to report, with its diagnostics, a moment later.
#
# The gate does the warming (`quality-gate warm`), so what is warmed is exactly the build the
# `build` checker runs next: the same `swift`, the same arguments — `--build-tests`, the
# configured traits, the type-checker threshold when one is set — and the same environment.
# This step used to run `swift build --build-tests` itself, and that was a second definition of
# the build that drifted from the first in two ways. It took `swift` from the hook's PATH, which
# on a Mac with `/usr/bin` ahead of swiftly is Xcode's compiler, so every hook recompiled all of
# the package that the developer had just built with swiftly's. And it passed none of the
# configured traits or flags, so with either set, the `build` checker found the products the
# wrong shape and rebuilt them under its timer — the cost this step exists to move.
#
# Why warm at all, when `build` runs first and is never replayed from the cache: its budget
# follows its last successful run, and that is usually a warm one. A tree gone cold since —
# a toolchain change, a branch switch across the manifest — meets a budget sized for a warm
# tree. `warm` has the cold-tree allowance.
#
# A gate older than `warm` exits 64 (no such subcommand); for that case alone the old command runs.
echo "   warming build and test caches..."
warm_status=0
"$QG_BIN" warm < /dev/null > /dev/null 2>&1 || warm_status=$?
if [[ $warm_status -eq 64 ]] && command -v swift >/dev/null 2>&1; then
    swift build --build-tests < /dev/null > /dev/null 2>&1 || true
fi

echo "🔍 Running quality gate..."
if "$QG_BIN" 2>&1; then
    exit 0
else
    echo ""
    echo "❌ Quality gate FAILED — commit blocked."
    echo "   Fix the issues above. Never --no-verify."
    exit 1
fi
COMMITHOOK
    chmod +x "$COMMIT_HOOK"
    echo "Installed pre-commit hook at $COMMIT_HOOK"
fi
# ---------------------------------------------------------------------------
# commit-msg
#
# The message is the one place a trailer (`Claude-Session:`, `Co-Authored-By:`) or the address
# a commit is made under can be judged before the commit exists. Same levels as the pre-commit
# check: off is silent, advisory warns, enforce refuses. Exit 64 (no such subcommand) is an old
# gate and is skipped, loudly.
# ---------------------------------------------------------------------------
MSG_HOOK="$HOOK_DIR/commit-msg"
if [[ -f "$MSG_HOOK" ]] && ! grep -q "$MARKER" "$MSG_HOOK" 2>/dev/null && [ "$FORCE" != "--force" ]; then
    echo "commit-msg hook at $MSG_HOOK was not written by this script; left alone."
else
    cat > "$MSG_HOOK" << 'MSGHOOK'
#!/bin/bash
# quality-gate commit-msg hook (installed by scripts/install-hooks.sh)
set -uo pipefail

QG_BIN="${QG_BIN:-$(command -v quality-gate 2>/dev/null || echo /usr/local/custom/bin/quality-gate)}"
if [[ ! -x "$QG_BIN" ]]; then
    echo "⚠️  quality-gate not found — skipping the commit-message check"
    exit 0
fi

"$QG_BIN" disclosure --commit-msg "$1"
status=$?
if [[ $status -eq 64 ]]; then
    echo "⚠️  this quality-gate predates the disclosure check — skipping it"
    exit 0
elif [[ $status -ne 0 ]]; then
    echo ""
    echo "❌ Commit message refused. Each finding names a class and a place, never the match."
    exit 1
fi
MSGHOOK
    chmod +x "$MSG_HOOK"
    echo "Installed commit-msg hook at $MSG_HOOK"
fi
echo "pre-commit runs the default checker set; pre-push runs every checker."
echo "To remove: rm $HOOK_FILE"
