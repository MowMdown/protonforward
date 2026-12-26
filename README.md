# protonforward

A small ProtonVPN container for torrent clients: a WireGuard tunnel, a kill
switch, and Proton's forwarded port sent to your client whenever it changes.

## Setup

1. At account.protonvpn.com, go to **Downloads → WireGuard configuration**. Turn
   on **NAT-PMP (Port Forwarding)**, choose a P2P server, and create the config.
2. Put the downloaded `.conf` file in the folder mounted at `/config`. Any name
   works, but keep only one there. Or set these variables from it instead:

   | Config file | Variable |
   |---|---|
   | `PrivateKey` | `WIREGUARD_PRIVATE_KEY` |
   | `PublicKey` | `WIREGUARD_PUBLIC_KEY` |
   | `Endpoint` | `WIREGUARD_ENDPOINT` |

   If both are there, the file is used.

3. Start it with your torrent client on its network. See
   [compose.example.yml](compose.example.yml).

The host's kernel needs WireGuard, which Unraid and current Linux distros have.

## Torrent clients

Up to five, numbered `CLIENT_1_` to `CLIENT_5_`. Each gets its own Proton port.

| Variable | Default | |
|---|---|---|
| `CLIENT_1_TYPE` | `qbittorrent` | `qbittorrent`, `transmission` or `deluge` |
| `CLIENT_1_NAME` | type and port | What the log calls it, such as the container's name |
| `CLIENT_1_HOST` | `127.0.0.1` | Or a private IP, such as your server's |
| `CLIENT_1_PORT` | none | **WebUI** port, not the torrent port |
| `CLIENT_1_USER` | none | qBittorrent and Transmission |
| `CLIENT_1_PASS` | none | Deluge's default is `deluge` |

```yaml
      CLIENT_1_TYPE: qbittorrent
      CLIENT_1_NAME: qbittorrent-vpn
      CLIENT_1_PORT: 8484
      CLIENT_1_USER: admin
      CLIENT_1_PASS: ${QBIT_PASSWORD}

      CLIENT_2_TYPE: deluge
      CLIENT_2_PORT: 8112
      CLIENT_2_PASS: ${DELUGE_PASSWORD}
```

- **Every client must use this container's network**
  (`network_mode: "service:protonforward"`), whatever `HOST` is set to. One that
  doesn't is not on the VPN.
- **Give each client its own WebUI port**, and publish it on protonforward, not
  on the client.
- **qBittorrent needs no login** on `127.0.0.1` if you turn on **Options → WebUI
  → Bypass authentication for clients on localhost**.
- A refused password is tried once, so the client doesn't ban protonforward. Fix
  it and restart.
- The ports are also in `/run/forwarded_port`, one per line.

Other containers can use the VPN too, with no limit. They need no `CLIENT_`
settings.

## Kill switch

New connections can only leave through the tunnel. If it goes down, they stop.
The only other traffic allowed out is the encrypted tunnel itself, replies to
connections that came in, such as you opening the WebUI, and the exact private
`HOST` and `PORT` of each client you list. This also means:

- The client can't start connections to your LAN or other containers. They can
  still connect to it, at `protonforward:<WebUI port>`.
- DNS only uses Proton's server. IPv6 is blocked.

Recreating protonforward also means recreating or restarting the client.

## Test

`test/run.sh` runs everything against a fake Proton server in local Docker.
