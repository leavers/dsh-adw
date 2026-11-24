# Spec: <topic>

<!-- Delete every comment before delivery. Drop optional sections entirely; do not write "N/A". -->

## 1. Goal

<!-- What this solves, what acceptance means, and how far the approval reaches. No solution steps. -->

## 2. Background

<!-- Optional. Why now, and what the previous approach got wrong. -->

## 3. Research

<!-- Required when the findings change the chosen approach. Each item cites a source:
     file path, command, link, reference implementation, or root-cause work in this repo.
     A bare causal sentence without a source belongs in Background. -->

## 4. Non-goals

<!-- Optional. What this explicitly does not fix, to keep the scope from drifting. -->

## 5. Expected changes

User-visible change: <yes / no>

<!-- Describe from the surfaces people already use, not file changes.
     End-user surfaces: GUI, CLI.
     Developer surfaces: performance, API, project structure, scripts, CI. -->

| Who notices | Today | After |
| --- | --- | --- |
|  |  |  |

## 6. Walkthrough

<!-- Required when "Expected changes" says "yes". At least two examples covering different roles.
     Each one states who, in what situation, and what is different. Three to six lines. -->

**Example one:**

**Example two:**

## 7. Flow

<!-- Optional. Use a diagram plus step-by-step text when the plan has stages and ordering. -->

## 8. Implementation

<!-- One row per slice. Each slice states:
     - what changes: files, functions, structs; never "the relevant module";
     - object-level scope: added, removed, or edited variables, functions, and types, with purpose
       and non-blank line ranges before and after;
     - directory and ownership: which layer new or moved files belong to, dependency direction,
       who owns data and resources; for parallel work, which files, integration branch, and
       runtime resources each holds;
     - shared interfaces, data structures, invariants, authoritative state, error and cleanup
       semantics; write "none" when they do not apply;
     - input version, readiness, deliverable, and owner; steps that need joint debugging or an
       upgrade, and risky steps, get an independent review point;
     - failure and cleanup paths, old paths to delete, migration and lifetime (old registrations,
       signals, callbacks, resources, half-initialized failure, double close, late callbacks,
       unfinished-work barriers).
     Line estimates are ranges, not results. -->

| Slice | Surface-visible effect | What changes | Depends on | Acceptance |
| --- | --- | --- | --- | --- |
| S1 |  |  |  |  |

<!-- Two or more slices require a dependency diagram, plus one line naming which run in parallel
     and what they hold. -->

```mermaid
flowchart LR
  S1
```

## 9. Cost and maintainability

<!-- Optional. Use these dimensions when present; write "none" when a dimension does not apply. -->

| Dimension | Assessment |
| --- | --- |
| Performance |  |
| Cost |  |
| Dependencies |  |
| Code and docs delta |  |
| Maintainability |  |
| Security and data boundaries |  |

## 10. Risks and unverified items

<!-- Cover regression checks for affected behavior, failure paths, rollback, rejected options
     with reasons, and which conclusions still lack evidence. -->

## 11. Open decisions

<!-- Every item states how it will be decided. "TBD" alone is not acceptable. Write "None" when
     there are no open items. -->

1. **<item>** Recommendation: <pick one, or do nothing>. How to decide: <what settles it, and who>.

## 12. References
