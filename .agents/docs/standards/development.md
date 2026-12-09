# Development workflow

## 1. Overview

### 1.1 Default flow

1. Align on the request and research it.
2. Write a design and an implementation plan.
3. Develop.
4. Review with an independent reviewer.
5. Ask the user for a manual review; the user may skip it.
6. Release: open a PR, wait for every required CI check, merge, and remove worktrees and temporary files.

These steps are a menu, not a checklist. Only step 3 is mandatory.

### 1.2 How to choose

The agent chooses the workflow from the user's phrasing, the size of the task, and its difficulty. Do not spend a long time designing the workflow; pick a reasonable one and adjust as the code becomes clearer.

- Step 5 belongs to the user. Do not continue past it without agreement.
- Steps 3 and 4 may repeat, three rounds by default. If quality is still short, ask the user before going back to step 2 or step 1.

### 1.3 What changes the plan

#### Instruction style

Treat each row as a spectrum. A direct instruction ("change this function") needs less planning than a goal ("make startup feel faster"). Work that extends the current design needs less design than work that replaces it.

#### Breadth

When many files or subsystems are involved, split the work into independent slices and use subagents for the slices. Merge the results and review the integration. This map-reduce shape has scheduling overhead; for a small task, serial work may be faster.

#### Depth

When the logic is hard, use a stronger model and add review loops. More depth means more time in steps 3 and 4, not more documents.

### 1.4 Keep it proportionate

Breadth and depth combine. Start with the simplest workflow that can meet the request, then add structure when the code shows it is needed.

## 2. Read the right standard at each stage

| Stage | Required reading |
| --- | --- |
| Investigation | [investigation.md](investigation.md) |
| Design | [spec.md](spec.md) |
| Development | This file and the nearest `AGENTS.md` |
| Review | [review.md](review.md) |

## 3. Subagents

A task brief for a subagent must include the standards path, the role, the scope, the acceptance criteria, the evidence required, and the files the subagent may change. A task slice without those is not ready.

Use the [agent brief template](templates/agent-brief.md) and the [review request template](templates/review-request.md).

## 4. After release

Summarize the workflow used, why it was chosen, where it stalled, and what to change next time.
