# Guarded files in detail

## Redacted files

- What a read shows depends on the file's **shape, never its name**: whole-file dotenv, JSON or YAML gives key names with values replaced, so `env_vars/env_prod` reads like `.env`. Anything else, or a file only partly in one of those shapes, gives a stub.
- Only `.env.example`, `.env.sample` and `.env.template` are exempt, with their editors' temp files (`<name>.tmp.*`, `<name>~`). `.env.defaults`, `.env.dist` and `.env.example.local` are redacted: they often hold real values.

## Writing a `.kibignore`

It looks like gitignore but isn't, and a rule that matches nothing gives no warning. Check a new rule with `ls -l`, never by reading the file: once covered, a file shows `-r--r--r--` and a folder `dr-xr-xr-x`. If the rule is wrong, a read puts the secret in this conversation.

- **A bare name matches at any depth:** `*.pem`, `_dev_data`.
- **A rule with `/` is anchored at the project root and matches that exact number of components.** `*` never crosses a `/`, and `**` is one component: `**/*.pem` covers `a/k.pem`, but neither `k.pem` nor `a/b/k.pem`. Write `*.pem`.
- A rule with a leading `/` or a `..` is dropped.
- `!` re-includes and the last match wins, but **a matched directory seals everything below it**: `secrets` + `!secrets/README.md` still hides the README. Write `secrets/*` + `!secrets/README.md`.
- `[protect]` and `[redact]` headings work only in kib's own file; here they are read as patterns.
- **`!.env` hands you the whole file, so it is the user's to ask for**, for a `.env` with no secrets. Never write one to get past a redaction. Every launch prints opt-outs like this one. It can't unlock a protected file: `!.vscode` does nothing.

**Tell the user when an edit takes effect:**

- **Adding a rule: within seconds**, if every old rule stays, in order, with no new `!`.
- **Removing a rule or adding a `!`: at the user's next `kib` launch.** If this box is still running, kib shows the diff and asks, and refuses to attach without a yes. If it has closed, the looser rules apply with no question, so tell the user about the edit now.
- A rule does nothing about a copy already in git: kib names the tracked files it matches when the container is created and when the last session exits, and the user must `git rm --cached` them. kib never edits `.gitignore`; suggest the lines if untracked matches should stay out of git too.

## Protected files

- Refused in `.git/config`: keys that run a command (`core.hooksPath`, `core.fsmonitor`, `core.sshCommand`, `core.pager`, `alias.*`, `filter.*.clean`, …) and any new `include`. Submodule and worktree git dirs are covered too.
- **You may copy one, never write one.** Below the root, a protected file (never git's own) is accepted if its bytes match the same name at the project root, so `git worktree add`, `clone`, branch switches and `stash pop` work in a repo that tracks `.vscode/`. Copy with `cp` from the start, since a rename onto the name is refused. After any refusal, stop and report. The root copy can never be written, and committing a file first changes nothing.

## Writable files that run something later

- **A committed, repo-local hook is fine to build**, from `.claude/settings.json` or a plugin's `hooks/hooks.json`. Name the file and what it runs when you write it: your message may be the only notice the user gets.
- When the last session exits, the host's audit lists uncommitted ones, following a `plugin.json`'s `hooks`, `mcpServers` and `lspServers` pointers. A committed file is listed only under `.claude/hooks/`, so if you commit one, say so.
- **`~/.claude-shared/`**, also reached through `~/.claude/` (`skills/`, `agents/`, `commands/`, `plugins/`, `hooks/`): everything here loads in every project's next session and in a host `claude`, which runs it outside any sandbox. Name each file you write. Installing a plugin works normally. kib reports what auto-runs (a `command` under `hooks`, `mcpServers`, `lspServers` or `monitors`, or a symlink out of the tree) only if the host has its own `claude`, and never sees a hook in a skill's frontmatter.
