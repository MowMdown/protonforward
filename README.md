# protonforward

A small ProtonVPN container for torrent clients: a WireGuard tunnel, a kill
switch, and Proton's forwarded port sent to your client whenever it changes.
Works with qBittorrent, Transmission and Deluge. Needs a paid Proton plan.

Using Docker Compose? Read steps 1 and 3 here, then go to
[Docker Compose](#docker-compose).

## Unraid setup

### 1. Get a Proton config

At account.protonvpn.com, go to **Downloads → WireGuard configuration**. Turn on
**NAT-PMP (Port Forwarding)**, choose a P2P server, and download the `.conf`
file. Use it only for protonforward: two connections sharing one config
disconnect each other.

### 2. Install protonforward

1. Put the `.conf` file in `/mnt/user/appdata/protonforward`. Any name
   works. Add a second server's file if you want one to fall back on.
2. Add the container from the
   [protonforward template](https://github.com/mowmdown/unraid-plugins/blob/main/templates/protonforward.xml).
3. Set **Client 1 type**, and set **Client 1 WebUI port** to the port your
   torrent client's WebUI uses.
4. Set both sides of **Publish client 1 WebUI** to that same port.
5. Enter the client's WebUI username and password, then click **Apply**.

### 3. Put your torrent client on the VPN

1. Edit the torrent container and set its network to the protonforward
   container.
2. Remove its own WebUI port mapping. protonforward publishes that port now.
3. Apply, then open the WebUI at your server's IP and the same port as before.

protonforward's log should say your client is `now listening on port ...`.

**A client that isn't on protonforward's network is not on the VPN**, whatever
its settings here say.

If you update or recreate protonforward, restart or recreate the torrent client
too.

## More torrent clients

You can add up to five, and each gets its own Proton port. In the template,
clients 2 to 5 are under the advanced settings.

- Give each client a different WebUI port, set in the client itself.
- Add a port to protonforward for each one: **Add another Path, Port, Variable →
  Port**.

Other containers can use the VPN too, with no limit. Put them on protonforward's
network. They need no client settings.

## Status page

Shows the tunnel, the VPN IP, and each client's port, speed and traffic. The
Unraid template turns it on: click protonforward's icon, then **WebUI**, or open
`http://<server IP>:8000`.

It's read-only and has no password, so anyone on your network can open it. Clear
**Status page port** to turn it off. If a client's WebUI already uses 8000, pick
another port and change the published container port to match.

If you installed protonforward before v0.0.2 and don't see these settings, use
**Add another Path, Port, Variable** to add a variable `STATUS_PORT` set to
`8000`, and a port with container and host port `8000`.

## When the VPN is down

If protonforward can't reconnect at once, your clients' WebUIs show a "Check VPN
status" page instead, about 20 seconds after the VPN went down. It links to the
status page if that's on, and turns back into the WebUI when the VPN returns.

The clients keep running. Apps that use a client through its WebUI port, such as
Sonarr and Radarr, get an error (503) in the meantime.

## If something isn't working

- **Login refused:** fix the username or password, then restart protonforward. It
  tries a wrong password only once, so the client doesn't ban it.
- **qBittorrent without a login:** leave the host as `127.0.0.1`, and turn on
  **Options → WebUI → Bypass authentication for clients on localhost**.
- **Deluge:** it only has a password. The default is `deluge`.
- **No port from Proton:** check that the config was made with NAT-PMP on and a
  P2P server.
- **The tunnel drops:** protonforward notices within about 10 seconds, reconnects
  from a new local port, and keeps trying. The kill switch stays on, and your client
  doesn't need a restart.
- **Only the port is lost:** your client stays online, so protonforward asks for the
  port again for 2 minutes before it reconnects.
- **A Proton server that goes down:** put `.conf` files for two or more servers in
  the config folder. After 3 failed tries, usually within a minute, protonforward
  switches to the next one. It starts with the first by name, so `1-CH.conf` comes
  before `2-NL.conf`, and stays on the one that works. Losing your own internet
  connection for a minute can also make it switch.
- **Different UDP and TCP ports:** protonforward waits 65 seconds for Proton to
  release both, then asks again.

## Kill switch

New connections can only leave through the tunnel. If it goes down, they stop.
The only other traffic allowed out is the encrypted tunnel itself, replies to
connections that came in, such as you opening the WebUI, and the exact private
IP and port of each client you list. This also means:

- The client can't start connections to your LAN or other containers. They can
  still connect to it, at protonforward's address and the WebUI port.
- DNS only uses Proton's server. IPv6 is blocked.

## Docker Compose

Start from [compose.example.yml](compose.example.yml). The host's kernel needs
WireGuard, which current Linux distros have. Each torrent client needs
`network_mode: "service:protonforward"`, with its WebUI port published on
protonforward.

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

## All settings

The Unraid template has all of these.

| Variable | Default | |
|---|---|---|
| `CLIENT_1_TYPE` | `qbittorrent` | `qbittorrent`, `transmission` or `deluge` |
| `CLIENT_1_NAME` | type and port | What the log and status page call it |
| `CLIENT_1_HOST` | `127.0.0.1` | Or a private IP, such as your server's |
| `CLIENT_1_PORT` | none | **WebUI** port, not the torrent port |
| `CLIENT_1_USER` | none | qBittorrent and Transmission |
| `CLIENT_1_PASS` | none | Deluge's default is `deluge` |
| `STATUS_PORT` | off | Port for the status page |

Clients 2 to 5 use `CLIENT_2_` to `CLIENT_5_`.

Instead of a `.conf` file in `/config`, you can copy these from it. If both are
there, the file is used.

| Config file | Variable |
|---|---|
| `PrivateKey` | `WIREGUARD_PRIVATE_KEY` |
| `PublicKey` | `WIREGUARD_PUBLIC_KEY` |
| `Endpoint` | `WIREGUARD_ENDPOINT` |

The forwarded ports are also in `/run/forwarded_port`, one per line.

## Development

`test/run.sh` runs everything against a fake Proton server in local Docker.
