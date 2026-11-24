# Investigation

## 1. Define the question

If the goal or scope is unclear, interview the user before researching. Write down the question the investigation must answer; a topic is not a question.

## 2. Gather evidence

Use documentation, local source, tools, skills, MCP servers, web search, and subagents. For open-source references, prefer projects updated in the last year, high-star projects, or projects maintained by a known person or organization.

If `.agents/local/AGENTS.md` or another local file lists references, include them. `.agents/local/` is not tracked by Git; when working in a worktree, check the main worktree for those files.

Temporary experiments belong in a temporary directory. Remove their output when the investigation ends.

## 3. Write the report

Store the report in `.agents/local/docs/surveys/<yyyy-mm-dd>.<subject>.md` unless the user asks for another location. Follow the Markdown rules in [doc.md](doc.md).

The report has at least three parts:

- **Goal**: the question or object being investigated.
- **Options**: for each option, why it was considered, how it works, its strengths and weaknesses, and what to adopt or reject.
- **Conclusion**: a decision, not a summary of trade-offs. For a yes/no question, give the answer. For a choice, name the preferred option or options. For an open design, describe the proposed design.

If the options genuinely depend on context, state the recommendation first and the condition after it.

Diagrams, screenshots, links, and concrete analogies are welcome when they make an option easier to understand. Do not add them as decoration.
