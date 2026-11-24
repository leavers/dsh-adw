# Design documents

## 1. When to write one

A small change with clear behavior needs only a short scope table. Write a full design first when the change crosses entry points, changes a core concept, has several user-visible options, adds or removes a dependency, changes a shared contract, or changes persistence or lifetime.

A plan must be executable by a developer who did not join the discussion. A plan that exists only in chat is not a handoff.

## 2. Contents

Write a full plan with [the English spec template](templates/spec.en.md). The goal is the first section: the reader must know what problem is being solved before reading the solution.

The template maps the required content:

| Requirement | Template section |
| --- | --- |
| Background and purpose | Background |
| Goal, non-goals, acceptance, approval scope, open assumptions | Goal, Non-goals, Open decisions |
| Module and directory ownership, dependency direction, data and resource ownership | Implementation |
| Object-level change: variables, functions, types, and line ranges per file | Implementation |
| Shared interfaces, data structures, invariants, authoritative state, errors and cleanup | Implementation |
| Slice IDs, input version, readiness, output, evidence, dependency, owner | Implementation |
| Parallel work and ownership of files, integration branch, runtime resources | Implementation |
| Affected behavior, failure and cleanup paths, migration, old paths, regression checks | Risks and unverified items |
| Lifetime: old registrations, signals, callbacks, actions, resources, partial init, double close, late callbacks, shared ownership | Implementation, Risks and unverified items |
| Independent review points for risky steps | Implementation |
| Trade-offs, rejected routes, risks, rollback | Risks and unverified items, Open decisions |

When files are added, moved, or deleted, start the implementation section with a short simulated `tree` that marks the affected paths. Show only the paths in scope.

Line estimates are ranges. If an estimate crosses a function, file, or parameter limit, split or merge the work while designing; do not leave it for implementation or review.

## 3. Architecture decisions

- When code grows, check whether the new work still belongs to the object's existing responsibility. If it adds a second purpose, split by responsibility and write down the new boundary, callers, dependency direction, and state owner. If files with one responsibility keep accumulating in a directory, make it a subdirectory and update the module table.
- When code shrinks, check whether the old boundary still earns its place. If only a thin wrapper, a duplicate, or a coordination object remains, merge, inline, or delete it, move all callers, and remove the replaced path.
- Do not create a wrapper to hit a line count. Do not keep appending to a large object by default. Do not add modules for architectural completeness.
- Explain why a split, merge, or status quo was chosen, and what it does to readability, dependencies, and user behavior.
- Keep existing input validation, error handling, protocols, persistence, and cleanup order. Move all callers and delete replaced paths.
- A local responsibility change may touch several existing files. It is not permission to rewrite unrelated modules.

Design quality is checked with [review.md](review.md). An 80-line function or a 1000-line file is a signal to inspect, not a score.

## 4. Contract and handoff

Write down interfaces, data structures, invariants, authoritative state, resource ownership, error and cleanup semantics, and the owner of each shared item. If there is no shared interface, say so.

Also record which commit or version a dependency must be ready at, and which callers and checks must change with it. Put investigation conclusions into the relevant decision with a pointer to the evidence.

The main owner accepts the plan and contract; after that, it is the only active version. Mark drafts with their source and handoff state; do not maintain two active versions in parallel. Architecture handoff ends when the first developers confirm they can start.

## 5. Where to save it

Write design documents, technical plans, option evaluations, and implementation plans to `.agents/local/docs/plans/<yyyy-mm-dd>.<subject>.md` by default. That directory is not tracked by Git. Move a plan to tracked `docs/` only after the user agrees.

Use a directory named `<yyyy-mm-dd>.<subject>` when the plan needs several files.
