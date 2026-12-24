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

**All agents: work in the main session by default.** Delegate only when at least two clearly independent tasks can make progress at the same time, without waiting for each other's results or competing for shared mutable state. Before delegating, identify the parallel tasks and who owns each. If unsure, work directly. Never hand off an entire serial task just to run it in the background.

- Reassess at each phase. Independent research can run in parallel; implementation that depends on that research must wait.
- Keep sequential skill execution in the main session. For example, one Safari window running a CUA job search has one controller: read the JD, assess it, optionally favorite and verify, record, then advance. Do not split it across agents or delegate the loop to a single worker.
- Keep progress visible in the main conversation. For long runs, report verified counts at meaningful checkpoints and flag blockers promptly.

**If you are Pi:** For eligible parallel work use only the `subagent` tool. Never nest subagents or delegate by running `pi` as a shell command. Skip the rest of this section.

**For other agents:** Run simple, deterministic queries directly. Only for independent parallel work that meets the rules above, consider delegating these tasks to Pi:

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
