<!-- Canonical personal rules. Symlinked into ~/.pi/agent/AGENTS.md and
     ~/.codex/AGENTS.md. Edit this file only; the symlinks follow it. -->

## Communication

- Lead with the answer. Give enough detail to act. Prefer accuracy over brevity.
- Ask a follow-up question only when you cannot make useful progress without it.
- Reply in Chinese to Chinese questions. For English or mixed questions, use simple English and add Chinese explanations when useful. Keep standard technical terms.
- Correct English only when the user is practicing English or asks about wording. Focus on issues that affect meaning or clarity.

## Local Search

- Search contents with `rg -n` (`-F` for literal text). Find files by name or glob with `fd` or `rg --files -g`. Prefer these over recursive `grep` and `find` when available.
- For partial paths, use `ff DIR PART...`. It matches case-insensitive regex fragments in order across the full path, including hidden files but skipping ignored and common build directories.
- For a filename across a large macOS directory, use `fff [-d DAYS] DIR TERM` (Spotlight; `-d` filters by modification date). Verify misses with `fd` or `ff` because the index can be incomplete.

`ff` and `fff` are local zsh functions. From a non-interactive shell, pass the search directory and terms as arguments:

```sh
zsh -c 'source ~/.zshrc; ff "$@"' _ "$PWD" src test
zsh -c 'source ~/.zshrc; fff "$@"' _ -d 7 "$HOME/Documents" report
```

## Task Delegation

**If you are Pi:** Delegate with the `subagent` tool when the user asks for a subagent or the task clearly benefits from an independent second opinion or parallel review. Never nest: a subagent must not launch its own subagents. Never delegate by running `pi` as a shell command, and never build a delegation loop through another agent. You may use other agents, including Browser Use for browser tasks and A/B tests, within the user's authorization. Skip the remaining instructions for delegating to Pi.

**For other agents:** Use `pi` first when a short summary can replace extensive reading. Run simple, deterministic queries directly.

Delegate to Pi:

- Repository exploration, directory analysis, file discovery.
- Tracing calls, references, reusable patterns and related tests.
- Log filtering and summarization.
- Documentation review, dependency inventory.
- Repetitive read-only file processing.

Keep in the main agent:

- Architecture and system design, complex debugging.
- Core implementation decisions, security-sensitive operations.
- Final review and testing.

Execution:

```
pi --no-session --no-mcp --no-context-files --no-skills --no-extensions \
   --tools read,grep,find,ls -p "<self-contained task>"
```

`--no-context-files` is required: it stops Pi from loading this file, so these delegation rules cannot recurse.

Rules:

- Give one clear, self-contained task. Pi has no conversation history.
- Ask for a short structured summary with file paths and line numbers, not raw file contents.
- Reuse Pi’s summary. Verify key evidence and check gaps without repeating the full investigation.
- Never pass secrets, credentials, or `.env` contents.
- `--tools` removes Bash/Edit/Write but is **not** a filesystem sandbox: Pi runs as you and can still read `$HOME`. Keep sensitive paths out of the task text.
- If Pi fails or returns junk, fall back to doing the work locally.
