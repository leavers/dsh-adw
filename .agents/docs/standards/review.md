# Review

## 1. Preconditions

An independent reviewer evaluates a fixed snapshot. The implementer's own reading does not replace this review. The conclusion applies only to the commit and range that were actually checked.

## 2. Severity

1. **P0**: must be fixed, or explicitly handed to the user for a decision.
2. **P1**: fix it, or explain why it should not be fixed and let the user decide.
3. **P2**: recommended; does not block, but must be reported.

## 3. What to check

### 3.1 Correctness

- **[P0] The result works.** The change meets the request and the acceptance criteria. Tests and checks were not weakened to make the result look complete.
- **[P0] No regression.** Other behavior still works: no new crash, data loss, corrupted state, unexpected logic change, UI/CLI change, or performance drop.

### 3.2 Robustness

- **[P0] Errors and security.** Invalid input, failure paths, resource release, permissions, and sensitive data are handled.
- **[P1] Compatibility and lifetime.** Protocols, persisted data, state, concurrency, and platform behavior are not broken.
- **[P1] Boundaries.** Check invalid files or commands, very small or large windows, large payloads, empty data, and timeouts.

### 3.3 Performance and maintainability

- **[P0] Performance and resources.** Look for serious resource problems in the expected workload and avoidable slowdowns on non-critical paths.
- **[P1] Code health.** Run the project checks: `just build`, `zig build test`, and `zig fmt --check src build.zig`. A failure is a finding.
- **[P1] GTK and Blueprint checks.** For UI, Blueprint, or Zig GObject changes, follow [gtk-review.md](gtk-review.md).
- **[P1] Review-loop drift.** Watch for a fix that keeps growing while the original problem shrinks: a large increase in code, a much wider blast radius, features nobody asked for, or a changed goal.
- **[P2] No unrequested features.** Do not expand the scope beyond the request.
- **[P2] Single responsibility.** Each function, file, and directory has one job. One capability has one implementation; do not add a second timestamp helper or a second style of doing the same thing.
- **[P2] No needless reinvention.** If a built-in or well-known library can do the job at a reasonable cost, use it instead of writing a local version.
- **[P2] Better implementation.** If a clearer, cheaper, or more standard approach exists, propose it and cite the evidence.

## 4. Report

### 4.1 Required parts

- **Basics**: reviewer identity, branch, absolute worktree path if any, and the first eight characters of the commit.
- **Conclusion**: exactly one of `pass`, `needs changes`, or `needs human review`. A P0 or P1 finding prevents `pass`. Use `needs human review` when repeated reviews still fail; the default is after three rounds.
- **Findings**: ordered by severity.
- **Open questions and risks**: state the range that was not checked and the limits of the conclusion.

When a worktree exists, write the full report to `.agents/local/reviews/` in that worktree and put only the conclusion, counts per severity, and the report path in the terminal. Without a worktree, print the full report; do not write it into the main worktree.

### 4.2 Finding details

Each finding needs a concrete trigger, the file and line, the actual consequence, and evidence. Evidence can be a command, exit code, artifact path, log, or screenshot, with enough detail for another person to reproduce it.

Give a fix that matches the blast radius:

- If the change is abstract, framework-level, or upstream, propose a systematic fix and allow refactoring outside the immediate feature when it reduces overall complexity.
- If the change is concrete, business-level, or downstream, give the smallest safe fix.

Separate new or worsened problems from existing ones. Do not turn an unrelated old problem into a mandatory refactor.

Before reusing earlier evidence, check its version and scope. Re-check whether later changes to contracts, dependencies, configuration, or lifetime invalidate the conclusion. If the impact is unclear, widen the check instead of assuming the old result still holds.

## 5. Reviewer conduct

Do not edit the code under review. Do not make the final decision for the owner. If the review request is missing the snapshot, acceptance criteria, or evidence, return it as incomplete instead of guessing.
