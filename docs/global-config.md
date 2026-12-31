# Your global rules and skills, in git

`kib global` opens a session on `~/.claude` itself. The first run makes that folder a git repo; the files stay where they are, so an edit is live at once and there is nothing to sync.

```bash
kib global
```

| In the session and in git | Never in either |
|---|---|
| `CLAUDE.md`, `settings.json`, `keybindings.json` | logins (`.credentials.json`, `.claude.json`) |
| `skills/`, `agents/`, `commands/`, `hooks/` | every project's transcripts and memories (`projects/`), prompt history |
| `README.md`, `.gitignore` | installed plugins, caches, backups, anything new |

This is about files in the folder. Claude itself works as in any project: sessions opened with `kib global` share one box, their own transcripts, `--resume`, memory and messages between sessions. Other projects' stay out of reach, as they are from every box.

The list is [`guest/policy/claude-home.scope`](../guest/policy/claude-home.scope). kib writes `.gitignore` from it, so change the list there, not in `.gitignore`.

## Start a repo

Run `kib global`, ask for a commit, and check it before anything leaves your machine. Then, in a host terminal, with an empty **private** repo:

```bash
cd ~/.claude &&
# read this list: every file about to leave your machine
git ls-files | grep -v '[.]svg$' &&
git remote add origin git@github.com:YOU/claude-home.git &&
git push -u origin main
```

## Add a second machine

Run `kib global` there once and close it. This keeps that machine's files, and shows how they differ from the repo:

```bash
cd ~/.claude &&
git remote add origin git@github.com:YOU/claude-home.git &&
git fetch origin &&
# point the branch at the repo; no file is changed
git reset origin/main &&
git branch -u origin/main &&
git status
```

Keep what you want from that machine by committing it. `git restore <file>` takes the repo's version instead.

## Good to know

- **`.env` files and installed packages stay out**, inside a skill too. Any other secret you write into a skill does not: git takes what the file says.
- **Never run `git clean -x` in `~/.claude` on the host.** It deletes ignored files, and there that means your transcripts, memories and login.
- **`settings.json` is read-only in this session.** Change it with `/config`, or on the host. A `/config` change shows up as a diff after the session closes.
- **Read a `settings.json` diff before you pull or restore it.** It can name commands Claude runs. `kib audit` in `~/.claude`, and the end of each session there, report any in the committed version.
- **Pull on the host.** The session cannot write `settings.json` or `.gitignore`, so a pull that touches them fails in there.
- **Plugins from a marketplace don't load in this session.** Your skills do. Other projects are not affected.
- **Other open sessions** see a changed skill at once, and a changed `CLAUDE.md` or `settings.json` the next time their project starts from closed.
