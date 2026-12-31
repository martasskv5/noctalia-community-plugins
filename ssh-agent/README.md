# SSH Agent

Manage your SSH keys and saved sessions directly from the Noctalia bar. This plugin keeps an SSH agent running in the background, lets you add or remove keys, and provides a panel for quick session management.

## Plugin

| Field | Value |
| --- | --- |
| ID | `martasskv5/ssh-agent` |
| Entries | Bar widget: `ssh-agent-widget`; panel: `ssh-agent-panel`; service: `ssh-agent-service` |

## Requirements

Install the following on `PATH`:

- `ssh-agent`, `ssh-add`, `ssh-keygen` (OpenSSH)
- `zenity` (key file picker and confirmation dialogs)
- `pkill` (procps)

For passphrase prompts (and for **Confirm Each Key Use**), install one of these as well:

- `ksshaskpass`
- `ssh-askpass`
- `lxqt-openssh-askpass`

## Agent socket

By default the agent listens on:

```
$XDG_RUNTIME_DIR/noctalia-ssh-agent.sock     # usually /run/user/<uid>/noctalia-ssh-agent.sock
```

`$XDG_RUNTIME_DIR` is private to your user (mode `0700`). If it is not set, the plugin falls back to `~/.ssh/noctalia-ssh-agent.sock`.

Before it talks to the agent, the plugin checks that the socket is a real socket (not a symlink) **owned by you**. Otherwise another local user could create the socket first and receive every key you add. If the check fails, the widget turns red and the plugin refuses to start, use, or replace that socket.

> **Upgrading from 1.0.x:** the old default was `/tmp/ssh-agent-$USER.sock`. Update `SSH_AUTH_SOCK` in your shell and compositor config as shown below. Avoid putting the socket in `/tmp`.

To make the agent available outside the plugin, set `SSH_AUTH_SOCK` in your shell and in your desktop environment.

### Shell

```sh
export SSH_AUTH_SOCK="$XDG_RUNTIME_DIR/noctalia-ssh-agent.sock"
```

### Niri

```kdl
environment {
    SSH_ASKPASS "/usr/bin/ksshaskpass"
    SSH_ASKPASS_REQUIRE "prefer"
    SSH_AUTH_SOCK "/run/user/<your uid>/noctalia-ssh-agent.sock"
}
```

### Hyprland

```conf
env = SSH_ASKPASS,/usr/bin/ksshaskpass
env = SSH_ASKPASS_REQUIRE,prefer
env = SSH_AUTH_SOCK,$XDG_RUNTIME_DIR/noctalia-ssh-agent.sock
```

Find your uid with `id -u`.

## Usage

Add the `SSH Agent` widget under Settings → Bar.

- **Left click:** open the panel.
- **Right click:** refresh.
- **Middle click:** plugin settings.

The panel lets you:

- start and stop the agent
- add keys: type a path, or leave the field empty and click **Browse…**
- remove keys
- manage saved SSH sessions

Open the panel from a script:

```sh
noctalia msg panel-toggle martasskv5/ssh-agent:ssh-agent-panel
```

Control the service over IPC:

```sh
noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all refresh
noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all start-agent
noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all restart-agent
noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all stop-agent
noctalia msg plugin martasskv5/ssh-agent:ssh-agent-service all remove-all-keys
```

## Saved sessions

Sessions are stored as JSON in `sessions_file` (default `~/.ssh/sessions.json`, written with mode `0600`):

```json
[
  { "name": "web", "host": "web.example.com", "user": "deploy", "port": "22", "key_path": "~/.ssh/id_ed25519", "extra_args": "-A" }
]
```

- `host` and `user` may not start with `-` or contain spaces or `@`. The port must be 1–65535. The destination is always passed after `--`, so a session field can never be read as an ssh option.
- `extra_args` is split shell-style and passed to `ssh` as separate arguments. Some options can run commands on your computer: `ProxyCommand`, `LocalCommand`, `PermitLocalCommand`, `KnownHostsCommand`, `Include`, `Match`, and `-F`. If a session uses any of them, the plugin asks for confirmation before launching it. Be careful with sessions files you didn't write yourself.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `socket_path` | `string` | `""` | Path to the agent socket. Empty means `$XDG_RUNTIME_DIR/noctalia-ssh-agent.sock`. |
| `sessions_file` | `string` | `"~/.ssh/sessions.json"` | JSON file used to store saved SSH sessions. |
| `default_key_browse_path` | `string` | `"~/.ssh/"` | Folder the **Browse…** dialog opens in. |
| `terminal_command` | `string` | `""` | Terminal used to launch sessions, e.g. `kitty`. The plugin runs it through the shell with `-e sh -lc '<ssh command>'` appended. Empty means the system default terminal. |
| `show_saved_sessions` | `bool` | `true` | Show saved sessions in the panel. |
| `show_notifications` | `bool` | `true` | Show success toasts. Errors are always shown. |
| `key_lifetime` | `number` | `0` | Minutes before added keys are removed from the agent automatically (`ssh-add -t`). `0` keeps them until the agent stops. |
| `confirm_key_use` | `bool` | `false` | Ask for confirmation every time a key is used (`ssh-add -c`). Needs an askpass program. |
| `auto_start_mode` | `select` | `"connect_existing"` | What happens when Noctalia starts. `connect_existing` reuses a running agent or starts one. `create_new` always replaces the agent. `ask_each_time` asks with a dialog. |

## Notes

- **Stopping or replacing an agent:** the plugin only kills `ssh-agent` processes that belong to you and listen on the configured socket.
- **Stale sockets:** a socket left behind by a crashed agent is detected and replaced. A socket with a live agent is never removed.
