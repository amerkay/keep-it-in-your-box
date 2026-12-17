# Design notes

The architecture, rationale, and dead ends behind **Keep It in Your Box**. `CLAUDE.md` (repo root)
holds the terse rules and points into these files by name — read the relevant one **before
changing a subsystem**; most "obvious simplifications" here are documented dead ends that cost real
debugging time.

| File | Covers |
|---|---|
| [architecture.md](architecture.md) | Component/file map, build & run, aliases |
| [container-lifecycle.md](container-lifecycle.md) | Per-project config dirs, one-container-per-project, locks |
| [redaction-config-guard.md](redaction-config-guard.md) | `.kibignore` view (host NFS server) + the audit gate, host-executed config guard, shared config surface |
| [credential-broker.md](credential-broker.md) | `kib/broker/`, providers, delivery modes, MCP interception, `kib --rc` |
| [clipboard-and-dns.md](clipboard-and-dns.md) | Wayland clipboard proxy, live-DNS sync |
| [sleep-guard.md](sleep-guard.md) | Per-session sleep inhibition, proactive suspend, incident diagnosis |
| [macos.md](macos.md) | macOS engine support: portability contract, virtiofs, pbpaste bridge |
| [microvm.md](microvm.md) | Why not a VM per container; why Docker runs in one Lima VM (always on macOS) and projects reach it as NFS views |
| [platform-matrix.md](platform-matrix.md) | Ubuntu vs macOS, row by row: what differs, how each row is proven, what still needs a Mac |
| [terminal-and-security.md](terminal-and-security.md) | `tput`/left-arrow/daemon.log quirks, security posture, accepted risks |
| [userspace-tools.md](userspace-tools.md) | The slim image: why the agent installs Node, Python, services and Chrome per project into `~/.cache`, and how root stays clear of them |
