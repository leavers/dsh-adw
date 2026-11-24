# README.md conventions

## 1. Overview

A `README.md` is written for someone who has just found the project and wants to use it. This file sets the audience and the required content; directory-specific `AGENTS.md` files cover development details.

## 2. Audience

Assume the reader knows how to run a command but does not know this repository, its architecture, or its build system. Do not assume they have read an `AGENTS.md`.

## 3. Required content

- What the application is and what makes it distinct.
- What the reader can do with it.
- How to install or obtain it.
- How to start development, if the project accepts contributions.
- Where to ask for help.
- The license.

## 4. Keep out

- Detailed implementation notes. Link to developer documentation instead.
- Changelogs and internal changes: a renamed class or a moved function is not useful to a first-time user.
- Every feature and configuration option. Cover the first successful use, then link to the advanced material.

## 5. Writing

- Open with one or two sentences that state the actual use.
- Lead with the user's situation, not the technology.
- Use real screenshots when they help the reader recognize the product.
- Give commands that can be copied and run. State where they run, what they need, and what success looks like.
- Do not skip a step that the first run requires.
- Do not present developer dependency installation as the user installation path.
- Do not document a command, path, flag, or UI label that you have not checked against the code or a real run.

## 6. Before finishing

Read the README as a first-time user. Check that the reader can finish the first run without reading the source, guessing a missing step, or understanding the internal architecture.

Keep the README under 2000 words. Count non-whitespace characters; a CJK character counts as 0.5, a Latin word as 1, and any other non-whitespace character as 1. Round the total.
