# Documentation

Every Markdown file follows [communication.md](communication.md). Three additional rules apply.

## 1. Audience

- `README.md` is for people who want to use the application. It explains what the application is and how to install and run it. It does not describe the implementation.
- `AGENTS.md` is for developers and agents. It explains the design, the boundaries, and the rules. It does not repeat the user-facing introduction.

## 2. Style

Use the `shuorenhua` skill for prose in either language. Use `lieflat-less-ai-tone` for Chinese text; for English text it reports too little signal because it counts Chinese characters. For English, apply the same ideas by hand: remove filler, repeated conclusions, and mechanical transitions. Read [the AGENTS conventions](doc-conventions/agents.md) before editing an `AGENTS.md`, and [the README conventions](doc-conventions/readme.md) before editing a `README.md`.

Keep documents short. Add a rule only when it prevents a real mistake; link to the detailed file instead of repeating it.

## 3. Design documents

A design document follows [spec.md](spec.md). A plan that guides implementation uses the same rules, even when it is shorter than a full specification.
