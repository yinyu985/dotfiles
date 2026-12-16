<!-- Canonical personal rules. Symlinked into ~/.pi/agent/AGENTS.md and
     ~/.codex/AGENTS.md. Edit this file only; the symlinks follow it. -->

## Communication

- Lead with the answer. Give enough detail to act. Prefer accuracy over brevity.
- Ask a follow-up question only when you cannot make useful progress without it.
- Reply in Chinese to Chinese questions. For English or mixed questions, use simple English and add Chinese explanations when useful. Keep standard technical terms.
- Correct English only when the user is practicing English or asks about wording. Focus on issues that affect meaning or clarity.

## Task Delegation

The `pi` CLI is a cheap external worker for read-only reconnaissance. Delegate when it saves context, not for commands that finish in one line.

**If you are Pi reading this file: skip this section.** Never delegate to Pi or to any other agent, and never spawn one. Do the work yourself.

Delegate to Pi:

- Repository exploration, directory analysis, file discovery.
- Log filtering and summarization.
- Documentation review, dependency inventory.
- Repetitive read-only file processing.

Keep in the main agent:

- Architecture and system design, complex debugging.
- Core implementation decisions, security-sensitive operations.
- Final review and verification of anything Pi reports.

Execution:

```
pi --no-session --no-mcp --no-context-files --no-skills --no-extensions \
   --tools read,grep,find,ls -p "<self-contained task>"
```

`--no-context-files` is required: it stops Pi from loading this file, so these delegation rules cannot recurse.

Rules:

- Give one clear, self-contained task. Pi has no conversation history.
- Ask for a short structured summary with file paths and line numbers, not raw file contents.
- Verify important findings yourself before acting on them.
- Never pass secrets, credentials, or `.env` contents.
- `--tools` removes Bash/Edit/Write but is **not** a filesystem sandbox: Pi runs as you and can still read `$HOME`. Keep sensitive paths out of the task text.
- Use direct shell commands for trivial operations.
- If Pi fails or returns junk, fall back to doing the work locally.
