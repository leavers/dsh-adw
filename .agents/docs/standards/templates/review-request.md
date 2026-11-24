# Review request

## Scope and version

- Task and acceptance:
- Branch:
- Absolute worktree path:
- Comparison base:
- Reviewed commit or fixed snapshot:
- Files and dependencies in scope:
- Changes that predate this task:
- Implementer:

## Required reading

- `.agents/docs/standards/development.md`
- `.agents/docs/standards/review.md`
- The nearest `AGENTS.md`

## Communication

- Language: the one the user chose for this task; otherwise the main workspace `.agents/local/AGENTS.md`; otherwise the language already used with the user.
- Where the full report goes and how the result is announced:

## Evidence

- Acceptance assertion, method, expected result, and failure criterion:
- Input entry point, configuration, and build identity:
- Commands actually run, exit codes, and key output:
- Absolute paths to logs and screenshots:
- Unverified boundaries:

## Return

- In a worktree, write the report to a file under `.agents/local/reviews/`. Without a worktree, print the full report in the terminal; do not write it into the main worktree.
- In the terminal, report only the conclusion, the P0/P1/P2 counts, and the absolute report path. Do not repeat the full report.
- The conclusion is exactly `pass`, `needs changes`, or `needs human review`. An unresolved P0 or P1 prevents `pass`. After three failed rounds, default to `needs human review`.
- The report contains:
  - **Basics**: reviewer identity, branch, absolute worktree path if any, and the first eight characters of the reviewed commit.
  - **Conclusion**: one of the three values above.
  - **Findings**: P0, then P1, then P2, with stable IDs. Each finding gives the trigger, file and line, consequence, evidence (command, exit code, artifact path, log, screenshot), and a fix. For abstract, framework-level, or upstream changes, propose a systematic fix; for concrete, business-level, or downstream changes, propose the smallest safe fix.
  - **Open questions and risks**: the parts not checked and the limits of the conclusion.
- Do not edit the reviewed source or decide the fix on the owner's behalf.
