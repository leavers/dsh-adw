# AGENTS.md conventions

## 1. Overview

Read this before editing any `AGENTS.md`. It covers content layers, structure, and maintenance; each directory file still owns its concrete rules.

## 2. Layers

- Use progressive disclosure. Each level describes only its own directory: responsibilities, file relationships, and rules. Link to a child `AGENTS.md` or a standards file instead of copying the same rule in several places.
- The root file holds project-wide rules and the entry points to shared standards. It does not hold details that belong to one directory.
- Keep files short. Before adding a rule, check whether it already exists. Remove stale or duplicate text. Do not put changelogs, long examples, or task plans in an `AGENTS.md`.
- When a skill or document is added, renamed, or moved, update the index and relative links. Do not tell readers to open a file that no longer exists.

## 3. Structure

- Start with `# Title`, without a number.
- Use `## 1. Overview`, then numbered sections such as `## 2.`, `### 2.1`, and `#### 2.1.1`.
- Keep heading numbers unique within a file. Tools may locate a section by its number and title; duplicate headings make that lookup ambiguous.
- Use headings and lists for anything a reader may locate by title. Avoid tables for rules, roles, and procedures; tables are harder to query one section at a time.
