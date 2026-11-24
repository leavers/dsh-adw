# Subagent task brief

## Role and rules

- Role: researcher / architect / developer / reviewer
- Required reading:
  - All tracked changes: `.agents/docs/standards/development.md`
  - Investigation: `.agents/docs/standards/investigation.md`
  - Design: `.agents/docs/standards/spec.md`
  - Development: the nearest `AGENTS.md`
  - Review: `.agents/docs/standards/review.md`
- Use absolute paths for the standards and the workspace. Loading a skill does not exempt the subagent from these rules.

## Goal, acceptance, and non-goals

- Goal:
- Acceptance and failure criteria:
- Non-goals:

## Scope

- Absolute workspace path:
- Files the subagent may change:
- Read-only paths:
- Fixed snapshot or base:

## Handoff

- Write the full result to a file first: path
- Return a summary, evidence, and the parts that were not verified. Do not claim completion without evidence.
- Stop and report if the scope, contract, or user-visible behavior changes. Do not widen the task yourself.
