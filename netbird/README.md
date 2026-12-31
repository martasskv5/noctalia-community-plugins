# NetBird

NetBird VPN status and controls for Noctalia v5.

This is a port of [Cleboost's NetBird plugin](https://noctalia.dev/plugins/netbird) (MIT) to the Noctalia v5 Luau plugin API.

## Plugin

Manifest id `martasskv5/netbird`.

- `widget`: bar widget showing connection state, NetBird IP and peer count. Left click opens the panel; right click connects or disconnects.
- `panel`: shows peers, with search, copy IP, SSH and ping actions. It also has a connect/disconnect toggle and an admin console link.
- `service`: polls `netbird status --json` in the background and runs `netbird up` / `netbird down`.

## Requirements

- `netbird` on `PATH`, with the NetBird daemon running
- `xdg-open` for the admin console button

## IPC

```sh
noctalia msg panel-toggle martasskv5/netbird:panel
noctalia msg plugin martasskv5/netbird:service all refresh
noctalia msg plugin martasskv5/netbird:service all up
noctalia msg plugin martasskv5/netbird:service all down
noctalia msg plugin martasskv5/netbird:service all toggle
```

## Settings

| Setting | Default | Description |
| --- | --- | --- |
| `refreshInterval` | `5000` | Polling interval in ms (minimum 1000). |
| `compactMode` | `false` | Show only the status glyph in the bar. |
| `showIpAddress` | `true` | Show your NetBird IP in the bar when connected. |
| `showPeerCount` | `true` | Show connected / total peers in the bar. |
| `hideDisconnected` | `false` | Hide idle peers in the panel. |
| `terminalCommand` | `""` | Terminal for SSH, e.g. `kitty -e`. The plugin appends `ssh -- '<peer ip>'` and runs it through the shell. Empty means the default terminal. |
| `pingCount` | `5` | Number of pings (1–100). |
| `defaultPeerAction` | `"copy-ip"` | `copy-ip`, `ssh` or `ping`. |
| `adminConsoleUrl` | `"https://app.netbird.io/"` | Must be an `http://` or `https://` URL. |

## Security notes

- Peer IPs come from the NetBird management server. Before SSH or ping, the panel only accepts plain IPv4/IPv6 addresses, and they are shell-quoted.
- The admin console URL must be http(s), and it is shell-quoted before being passed to `xdg-open`.
