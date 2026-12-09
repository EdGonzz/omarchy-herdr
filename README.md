# Herdr for Omarchy

> Maintained fork of [fabean/omarchy-herdr](https://github.com/fabean/omarchy-herdr) by Josh Fabean (MIT). Upstream appears inactive; this fork keeps it maintained.

An Omarchy bar widget for monitoring [Herdr](https://herdr.dev) agents. It shows active or blocked agent counts in the bar and opens a detailed, keyboard-accessible panel with the status of every agent.

![Herdr agent activity panel in the Omarchy bar](preview.png)

## Requirements

- Omarchy with the Quattro shell plugin system
- [Herdr](https://herdr.dev)'s `herdr-core` (or `hc`) available on `PATH`, with its server running; the legacy `herdr` CLI is also supported
- `herdr-app` (previously `herdr-gui`) for focusing core agents in the desktop GUI
- `jq`
- GNU coreutils (`timeout`)
- `pw-play` (PipeWire) for periodic attention sound reminders
- OpenSSH when remote hosts are configured
- An Omarchy-compatible Nerd Font for the status icons

The plugin polls `herdr-core ls --json` every three seconds, including agents on machines registered with core. Terminals without an agent status (such as ordinary shells) and finished terminals are excluded. Blocked agents and errors receive the urgent indicator.

If core is unavailable, the plugin falls back to `herdr agent list` and the SSH targets listed in `remote-hosts`. SSH polling uses batch mode and short timeouts, so an offline host or one that needs a password cannot stall the bar. A successful core response, including an empty agent list, takes precedence over the legacy server. Polling does not start a stopped core server.

## Install

Review the source before installing. Omarchy plugins run as unsandboxed code inside the long-running shell process.

```bash
omarchy plugin add https://github.com/EdGonzz/omarchy-herdr.git --enable
```

The widget is placed in the right bar section by default. If it was installed without `--enable`, enable it later:

```bash
omarchy plugin enable io.github.fabean.herdr --section right
```

## Use

- The bar icon is a traffic light that reflects status by color: green while agents are working, red when any are blocked or need attention, and neutral when the herd is at rest.
- Left-click the widget to open or close the agent panel.
- Click an agent to show it in Herdr, including remote agents and sub-agents. The plugin raises the desktop GUI and opens it when needed. Legacy agents still focus or open the terminal-based Herdr client.
- Right-click the widget to refresh immediately.
- In the panel, `Up`/`Down` (or `j`/`k`) move a highlight between agents, `Enter` or `Space` focuses the highlighted agent, `R` refreshes, and `Escape` closes. With no agent highlighted, `Enter` refreshes.
- Each agent row shows how long the agent has been in its current state: while working, the time since it started working; for done, blocked or idle agents, the time since that state began. The label reads `now` under a minute, then `12m`, `3h`, `4d`. Sources that report no timestamp (such as the legacy `herdr agent list` fallback) show no time at all rather than an estimate.
- When Herdr is unavailable, the widget displays an offline indicator.

## Sound reminders

While any agent needs attention, the plugin replays Herdr's attention sound every 5 minutes using `pw-play`:

- **Triggers**: Plays the `blocked` sound whenever at least one agent is `blocked` or in `error`, and otherwise plays the `done` sound when at least one unacknowledged agent is `done`. Stays silent when all agents are `working` or `idle`, or when Herdr is offline.
- **Acknowledgement**: Opening the agent panel acknowledges the current attention states and restarts the 5-minute clock. A pending reminder does not fire again until a new attention state appears (such as another agent blocking or finishing, or an agent leaving and re-entering an attention state).
- **Startup**: No sound plays when the plugin loads or while the shell is starting up.
- **Sound source**: The plugin bundles its own self-contained copies of Herdr's built-in attention MP3s in `assets/herdr-blocked.mp3` and `assets/herdr-done.mp3` (copied from the runtime files extracted by `herdr-app`), and does not touch `~/.config/herdr-app/settings.json`.

## Remote hosts

With herdr-core, use `hc machine add <target>` to register remote machines. The widget discovers these automatically and focuses their agents in the local GUI. No `remote-hosts` file is needed for core; that file is used only by the legacy fallback.

For the legacy Herdr server, add one SSH target per line to `remote-hosts` in the installed plugin directory. Targets may be hostnames, `user@host` values, or aliases from `~/.ssh/config`.

```text
# ~/.config/omarchy/plugins/io.github.fabean.herdr/remote-hosts
Hitmonlee
user@192.0.2.10
```

Set up key-based SSH authentication first. The widget never opens an SSH password prompt.

When at least one core machine or legacy remote host is configured, agent names are prefixed with their source, such as `local: api` or `Hitmonlee: worker`. Without remote hosts, local agent names are shown without a prefix.

## Update

```bash
omarchy plugin update io.github.fabean.herdr
```

## Remove

```bash
omarchy plugin remove io.github.fabean.herdr
```

Removal deletes only the plugin checkout and removes the widget from the Omarchy bar configuration. It does not remove Herdr or its data.

## Develop

Run the compatibility tests (Python 3, Bash, and `jq`):

```bash
python -m unittest discover -s tests -v
```

Validate the plugin against the installed Omarchy manifest schema:

```bash
omarchy plugin validate .
```

For local testing, install from a local Git remote or copy the repository into `~/.config/omarchy/plugins/io.github.fabean.herdr` and rescan plugins.

## License

[MIT](LICENSE)
