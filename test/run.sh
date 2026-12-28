#!/bin/bash
# Runs protonforward and real torrent clients against a fake Proton server.
# Needs Docker with WireGuard in its kernel.
#   test/run.sh             every suite, side by side
#   test/run.sh killswitch  just that one
cd "$(dirname "$0")/.." || exit 1
suites=(clients remote killswitch reconnect failover slow)

if [ $# = 0 ]; then
  docker build -q -t protonforward:test . >/dev/null || exit 1
  docker build -q -t pft-tools - >/dev/null <<'D' || exit 1
FROM alpine:3.22
RUN apk add --no-cache python3 iproute2 nftables wireguard-tools-wg dnsmasq curl tcpdump socat
D
  for i in qbittorrent transmission deluge; do docker pull -q lscr.io/linuxserver/$i >/dev/null || exit 1; done
  out=$(mktemp -d); pids=()
  for s in "${suites[@]}"; do "$0" "$s" >"$out/$s" 2>&1 & pids+=($!); done
  bad=0
  for i in "${!suites[@]}"; do wait "${pids[$i]}" || bad=1; echo "== ${suites[$i]}"; cat "$out/${suites[$i]}"; done
  rm -rf "$out"; [ $bad = 0 ] && echo "All passed" || echo "SOME TESTS FAILED"
  exit $bad
fi

suite=$1; n=
for i in "${!suites[@]}"; do [ "${suites[$i]}" = "$suite" ] && n=$i; done
[ -n "$n" ] || { echo "suites: ${suites[*]}"; exit 2; }
p=pft-$suite wan=10.99.$n net=10.98.$n fails=0
tmp=$(mktemp -d)
clean() {
  docker rm -fv "$p"-{client,client2,client3,client4,client5,cap,vpn,server,server2,web,lan} >/dev/null 2>&1
  docker network rm "$p-wan" "$p-net" >/dev/null 2>&1; rm -rf "$tmp"
}
trap clean EXIT
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (wanted '$3', got '$2')"; fails=$((fails+1)); fi; }
wait_for() { local end=$((SECONDS+$1)); while [ $SECONDS -lt $end ]; do eval "$2" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# wan: where the tunnel runs. net: the "internet", reachable only through the server.
docker network create --subnet $wan.0/24 "$p-wan" >/dev/null || exit 1
docker network create --subnet $net.0/24 "$p-net" >/dev/null || exit 1
gen() { docker run --rm pft-tools sh -c 'k=$(wg genkey); echo "$k $(echo "$k" | wg pubkey)"'; }
read -r spriv spub <<<"$(gen)"; read -r cpriv cpub <<<"$(gen)"

# "Website" that answers with the IP it sees
docker run -d --name "$p-web" --network "$p-net" --ip $net.20 pft-tools python3 -c '
from http.server import *
class H(BaseHTTPRequestHandler):
    def do_GET(s): s.send_response(200); s.end_headers(); s.wfile.write(s.client_address[0].encode())
HTTPServer(("",80),H).serve_forever()' >/dev/null
docker run -d --name "$p-lan" --network "$p-wan" --ip $wan.30 --cap-add NET_ADMIN pft-tools sleep infinity >/dev/null
server() { # name, last part of its IPs, private key, client's public key, port it gives
  docker create --name "$p-$1" --network "$p-wan" --ip "$wan.$2" --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
    -v "$PWD/test/server.py:/server.py:ro" pft-tools sh -c "
    echo $5 > /tmp/port; echo '$3' > /tmp/k
    ip link add wg0 type wireguard; wg set wg0 listen-port 51820 private-key /tmp/k peer '$4' allowed-ips 10.2.0.2/32
    ip addr add 10.2.0.1/24 dev wg0; ip link set wg0 up
    nft 'table ip n { chain p { type nat hook postrouting priority 100; iifname wg0 masquerade; }; }'
    dnsmasq --no-resolv --listen-address=10.2.0.1 --bind-interfaces --address=/tunnel.test/$net.20
    exec python3 /server.py" >/dev/null
  docker network connect --ip "$net.$2" "$p-net" "$p-$1"
  docker start "$p-$1" >/dev/null
}
server server 10 "$spriv" "$cpub" 40001

case $suite in
  clients) opts=(-e STATUS_PORT=8000 -p 127.0.0.1::8000 -e CLIENT_1_TYPE=qbittorrent -e CLIENT_1_PORT=8484 -e CLIENT_2_PORT=8485
    -e CLIENT_3_TYPE=transmission -e CLIENT_3_PORT=9091 -e CLIENT_3_USER=me -e 'CLIENT_3_PASS=se"cr$et'
    -e CLIENT_4_TYPE=deluge -e CLIENT_4_PORT=8112 -e CLIENT_5_PORT=8486) ;;
  remote) opts=(-e "CLIENT_1_NAME=my qbit" -e "CLIENT_1_HOST=$wan.30" -e CLIENT_1_PORT=8484 -e CLIENT_1_USER=admin -e CLIENT_1_PASS=adminadmin
    -e CLIENT_2_PORT=8485 -e CLIENT_4_TYPE=deluge -e CLIENT_4_PORT=8112 -e CLIENT_4_PASS=wrong
    -e CLIENT_5_TYPE=transmission -e CLIENT_5_PORT=9999) ;;
  killswitch | reconnect | failover | slow) opts=(-e CLIENT_1_PORT=8484) ;;
esac
# The remote suite uses a .conf file, with Windows line endings as the worst case
keys=(-e WIREGUARD_PRIVATE_KEY="$cpriv" -e WIREGUARD_PUBLIC_KEY="$spub" -e "WIREGUARD_ENDPOINT=$wan.10:51820")
if [ "$suite" = remote ]; then
  mkdir "$tmp/config"
  printf '%s\r\n' '[Interface]' '# NAT-PMP (Port Forwarding) = on' "PrivateKey = $cpriv" 'Address = 10.2.0.2/32, 2a07:b944::2:2/128' 'DNS = 10.2.0.1' '' \
    '[Peer]' '# CH#1' "PublicKey = $spub" 'AllowedIPs = 0.0.0.0/0, ::/0' '# Endpoint = [2001:db8::1]:51820' "Endpoint = $wan.10:51820" > "$tmp/config/wg-CH-1.conf"
  keys=(-v "$tmp/config:/config:ro")
fi
# The failover suite has a config for each of two servers
if [ "$suite" = failover ]; then
  read -r spriv2 spub2 <<<"$(gen)"; read -r cpriv2 cpub2 <<<"$(gen)"
  server server2 11 "$spriv2" "$cpub2" 40051
  mkdir "$tmp/config"
  conf() { printf '%s\n' '[Interface]' "PrivateKey = $1" '[Peer]' "PublicKey = $2" "Endpoint = $3:51820"; }
  conf "$cpriv" "$spub" $wan.10 > "$tmp/config/a CH-1.conf"; conf "$cpriv2" "$spub2" $wan.11 > "$tmp/config/b NL-2.conf"
  keys=(-v "$tmp/config:/config:ro")
fi
# rp_filter=1 is the strictest host setting
vip=$wan.40
docker run -d --name "$p-vpn" --network "$p-wan" --ip $vip --cap-add NET_ADMIN -p 127.0.0.1::8484 \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 --sysctl net.ipv4.conf.all.rp_filter=1 \
  "${keys[@]}" "${opts[@]}" protonforward:test >/dev/null
sleep 2
[ "$(docker inspect -f '{{.State.Running}}' "$p-vpn")" = true ] || { echo "FAIL  protonforward didn't start"; docker logs "$p-vpn" 2>&1 | tail; exit 1; }
client() { local c=$1; shift; docker run -d --name "$p-$c" --network "container:$p-vpn" "$@" >/dev/null; }
qbit() { # name, WebUI port, WebUI setting
  mkdir -p "$tmp/$1/qBittorrent"
  printf '[LegalNotice]\nAccepted=true\n\n[Preferences]\nWebUI\\%s\n' "${3:-LocalHostAuth=false}" > "$tmp/$1/qBittorrent/qBittorrent.conf"
  client "$1" -e WEBUI_PORT="$2" -v "$tmp/$1:/config" lscr.io/linuxserver/qbittorrent
}

inside() { docker run --rm --network "container:$p-vpn" pft-tools "$@"; }
get() { inside curl -s -m 5 "$@"; }
web() { get http://$net.20; }
prefs() { get "http://127.0.0.1:$1/api/v2/app/preferences"; }
qport() { prefs "$1" | grep -o '"listen_port":[0-9]*' | cut -d: -f2; }
peer() { docker exec "$p-server" python3 -c "import socket;socket.create_connection(('10.2.0.2',$1),3)" 2>/dev/null && echo open || echo closed; }
peer_soon() { wait_for 15 "[ \$(peer $1) = open ]" && echo open || echo closed; }
logged() { docker logs "$p-vpn" 2>&1 | grep -c "$1"; }
set_port() { docker exec "$p-server" sh -c "echo $1 > /tmp/port"; }

# Leaks: anything leaving eth0 that isn't the encrypted tunnel, or the WebUI answering the browser on lan
capture() {
  docker run -d --name "$p-cap" --network "container:$p-vpn" --cap-add NET_RAW --cap-add NET_ADMIN pft-tools \
    tcpdump -lnni eth0 "src host $vip and not arp and not (udp and (dst host $wan.10 or dst host $wan.11) and dst port 51820) and not (tcp src port 8484 and dst host $wan.30)" >/dev/null
  wait_for 10 "docker logs $p-cap 2>&1 | grep -q 'listening on'"
}
leaks() { docker logs "$p-cap" 2>/dev/null | grep -c .; docker rm -f "$p-cap" >/dev/null; }
try_all() { inside sh -c "curl -s -m 3 http://$net.20; curl -s -m 3 http://1.1.1.1; curl -s -m 3 http://$wan.30; nslookup example.com 1.1.1.1; ping -c1 -W1 1.1.1.1" >/dev/null 2>&1; }

case $suite in
clients)
  qbit client 8484; qbit client2 8485; qbit client5 8486
  client client3 -e USER=me -e 'PASS=se"cr$et' lscr.io/linuxserver/transmission
  client client4 lscr.io/linuxserver/deluge
  wait_for 90 '[ "$(logged "now listening on port 4[01]00")" = 5 ]'
  ok "a normal start logs no problems" "$(logged 'Still trying\|refused')" 0
  ok "each qBittorrent gets its own port" "$(qport 8484) $(qport 8485) $(qport 8486)" "40001 41001 41004"
  ok "qBittorrent is bound to wg0" "$(prefs 8484 | grep -o '"current_network_interface":"[^"]*"')" '"current_network_interface":"wg0"'
  ok "peers reach CLIENT_1 (qbittorrent)" "$(peer_soon 40001)" open
  ok "peers reach CLIENT_2 (qbittorrent)" "$(peer_soon 56789)" open
  ok "peers reach CLIENT_3 (transmission)" "$(peer_soon 56790)" open
  ok "peers reach CLIENT_4 (deluge)" "$(peer_soon 56791)" open
  ok "peers reach CLIENT_5 (qbittorrent)" "$(peer_soon 56792)" open
  ok "WebUI is not reachable from the VPN" "$(peer 8484)" closed
  ok "WebUI opens through the published port" "$(curl -s -m 5 -H 'Host: 127.0.0.1:8484' -o /dev/null -w '%{http_code}' "http://$(docker port "$p-vpn" 8484)")" 200
  ok "WebUI opens from another container" "$(docker exec "$p-lan" curl -s -m 5 -o /dev/null -w '%{http_code}' http://$vip:8484)" 200
  # A PC on another subnet, behind the container's gateway
  docker exec "$p-lan" ip addr add 172.31.99.1/32 dev lo
  docker exec "$p-vpn" ip route replace default via $wan.30 dev eth0
  ok "WebUI opens from another subnet" "$(docker exec "$p-lan" curl -s -m 5 --interface 172.31.99.1 -o /dev/null -w '%{http_code}' http://$vip:8484)" 200
  set_port 40101
  wait_for 80 '[ "$(logged "now listening on port 4[01]10")" = 5 ]'
  ok "port changes log no problems" "$(logged 'Still trying\|refused')" 0
  ok "port changes reach every qBittorrent" "$(qport 8484) $(qport 8485) $(qport 8486)" "40101 41101 41104"
  for i in 40101 56789 56790 56791 56792; do ok "peers can still connect ($i)" "$(peer_soon $i)" open; done
  ok "old port is closed" "$(peer 40001)" closed
  status() { curl -s -m 5 "http://$(docker port "$p-vpn" 8000)/$1"; }
  wait_for 20 '[ "$(status status.json | grep -o "\"udp\":4[01]10[0-9],\"tcp\":4[01]10[0-9],\"down\":[0-9]" | grep -c .)" = 5 ]'
  json=$(status status.json)
  ok "status page opens" "$(status | grep -c '<title>protonforward')" 1
  ok "status shows the VPN IP and every client's port and traffic" "$(echo "$json" | docker run --rm -i pft-tools python3 -c '
import json, sys
s = json.load(sys.stdin)
print(s["ip"], s["now"] - s["handshake"] < 180, s["rx"] > 0, [c["udp"] for c in s["clients"] if c["udp"] == c["tcp"] and c["state"] == "ok" and None not in c.values()])')" \
    "8.8.8.8 True True [40101, 41101, 41102, 41103, 41104]"
  ok "status shows no secrets" "$(echo "$json" | grep -c -F -e "$cpriv" -e 'cr$et')" 0
  ok "status page is not reachable from the VPN" "$(peer 8000)" closed
  docker exec "$p-server" touch /tmp/split; set_port 40201
  wait_for 60 '[ "$(logged "different UDP and TCP ports (40201 and 40101)")" -ge 1 ]'
  ok "a split port change is logged" "$(logged 'different UDP and TCP ports (40201 and 40101)')" 1
  wait_for 150 '[ "$(logged "now listening on port 4[01]20")" = 5 ]'
  ok "a split port change reaches every client" "$(logged 'now listening on port 4[01]20')" 5
  ;;
remote)
  # CLIENT_1 by IP and password: lan passes the port on, as a published port does.
  # CLIENT_2 has no login set, CLIENT_4 the wrong password, CLIENT_5 isn't there.
  hash='Password_PBKDF2="@ByteArray(ARQ77eY1NUZaQsuDHbIMCA==:0WMRkYTUWVT9wVvdDtHAjU9b3b7uB8NR1Gur2hmQCvCDpm39Q+PsJRJPaCU51dEiz+dTzh8qbPsL8WkFljQYFQ==)"'
  docker exec -d "$p-lan" socat TCP-LISTEN:8484,fork,reuseaddr TCP:$vip:8484
  qbit client 8484 "$hash"; qbit client2 8485 "$hash"; client client4 lscr.io/linuxserver/deluge
  wait_for 90 '[ "$(logged "my qbit: .*now listening")" = 1 ] && [ "$(logged refused)" -ge 2 ]'
  ok "the .conf file is used" "$(logged 'Using wg-CH-1.conf')" 1
  ok "CLIENT_1 is updated by IP and password" "$(logged "my qbit: now listening on port 40001")" 1
  ok "Proton's port is logged with the name" "$(logged 'forwarded port 40001 for my qbit')" 1
  ok "peers can reach it" "$(peer_soon 40001)" open
  ok "a missing login is explained" "$(logged 'qbittorrent (8485): refused.*CLIENT_2_USER.*Bypass authentication')" 1
  ok "a wrong password is explained" "$(logged 'deluge (8112): refused.*CLIENT_4_PASS')" 1
  ok "a missing client is only waited for at first" "$(logged 'transmission (9999): waiting') $(logged 'transmission (9999): no answer')" "1 0"
  wait_for 80 '[ "$(logged "transmission (9999): no answer")" = 1 ]'
  ok "a missing client is explained after a minute" "$(logged 'transmission (9999): no answer')" 1
  ok "only the listed LAN port is open" "$(inside curl -s -m 3 http://$wan.30:80 >/dev/null; echo $?)" 28
  ;;
killswitch)
  qbit client 8484
  wait_for 90 '[ "$(logged "listening on port 40001")" = 1 ]'
  ok "traffic exits through the VPN" "$(web)" $net.10
  ok "DNS goes through the tunnel" "$(get http://tunnel.test)" $net.10
  ok "Docker's DNS is blocked" "$(inside timeout 5 nslookup "$p-web" 127.0.0.11 >/dev/null 2>&1 && echo open || echo blocked)" blocked
  ok "healthcheck passes" "$(wait_for 30 "[ \$(docker inspect -f '{{.State.Health.Status}}' $p-vpn) = healthy ]" && echo yes)" yes
  capture; try_all; ok "no leaks with the VPN up" "$(leaks)" 0
  ui() { curl -s -m 5 -H 'Host: 127.0.0.1:8484' "$@" "http://$(docker port "$p-vpn" 8484)/"; }
  code() { ui -o /dev/null -w '%{http_code}'; }
  ok "the WebUI opens with the VPN up" "$(code)" 200
  # A browser that has the WebUI open the whole time
  docker exec -d "$p-lan" python3 -c "
import http.client, os, time
c = http.client.HTTPConnection('$vip', 8484, timeout=5)
def get(): c.request('GET', '/'); r = c.getresponse(); r.read(); return r.status
open('/tmp/before', 'w').write(str(get()))
while not os.path.exists('/tmp/go'): c.sock.sendall(b'GET / HTTP/1.1\r\nHost: $vip:8484\r\n\r\n'); r = http.client.HTTPResponse(c.sock); r.begin(); r.read(); time.sleep(1)
"
  held() { docker exec "$p-lan" ss -Htn state established "dst $vip:8484" | grep -c .; }
  wait_for 10 '[ "$(held)" = 1 ]'; ok "a browser stays connected to it" "$(held)" 1
  docker stop -t 1 "$p-server" >/dev/null
  capture; try_all; ok "no leaks with the VPN server down" "$(leaks)" 0
  ok "no connection with the VPN server down" "$(web)" ""
  wait_for 130 '[ "$(logged "No port from Proton")" = 1 ]'
  ok "a lost port is logged once" "$(logged 'No port from Proton')" 1
  ok "the log has no noise from it" "$(logged Terminated)" 0
  ok "the WebUI shows that the VPN is down" "$(code) $(ui | grep -c '<title>Check VPN status')" "503 1"
  ok "the open browser is cut off" "$(held)" 0
  ok "the client keeps running" "$(get -o /dev/null -w '%{http_code}' http://127.0.0.1:8484)" 200
  docker start "$p-server" >/dev/null
  wait_for 60 '[ "$(web)" = $net.10 ]'; ok "recovers when the server returns" "$(web)" $net.10
  ok "the WebUI comes back with the VPN" "$(wait_for 30 '[ "$(code)" = 200 ]'; code)" 200
  ok "its recovery is logged" "$(wait_for 40 '[ "$(logged "working again")" = 1 ]' && echo yes)" yes
  docker exec "$p-vpn" ip link del wg0
  capture; try_all; ok "no leaks with wg0 deleted" "$(leaks)" 0
  wait_for 30 '[ "$(web)" = $net.10 ]'; ok "wg0 comes back by itself" "$(web)" $net.10
  docker restart -t 2 "$p-vpn" >/dev/null; docker restart -t 2 "$p-client" >/dev/null
  wait_for 60 '[ "$(web)" = $net.10 ]'; ok "works after a restart" "$(web)" $net.10
  # The capture itself must be able to see a leak
  docker exec "$p-vpn" nft flush ruleset; docker exec "$p-vpn" ip link del wg0
  capture; try_all; ok "the leak check catches a real leak" "$([ "$(leaks)" -gt 0 ] && echo yes)" yes
  ;;
reconnect)
  # The server drops this one connection for good, by the port it comes from
  qbit client 8484
  wait_for 90 '[ "$(logged "listening on port 40001")" = 1 ]'
  lport() { docker exec "$p-vpn" wg show wg0 listen-port; }
  old=$(lport) link=$(docker exec "$p-vpn" cat /sys/class/net/wg0/ifindex)
  capture
  docker exec "$p-server" nft "table ip d { chain i { type filter hook input priority 0; udp dport 51820 udp sport $old drop; }; }"
  ok "the connection is cut" "$(web)" ""
  try_all & wait_for 25 '[ "$(logged "Reconnected")" = 1 ]'
  ok "the port comes back within 30 seconds, without a restart" "$(logged 'Reconnected')" 1
  wait $!
  ok "from a new local port" "$([ "$(lport)" != "$old" ] && echo yes)" yes
  ok "it is logged once" "$(logged 'Reconnecting to Proton')" 1
  ok "clients keep their network" "$(docker exec "$p-vpn" cat /sys/class/net/wg0/ifindex) $(web)" "$link $net.10"
  ok "peers can reach it again" "$(peer_soon 40001)" open
  ok "no leaks while reconnecting" "$(leaks)" 0
  # Losing only the port must not disturb a tunnel that works
  old=$(lport)
  docker exec "$p-server" nft 'table ip m { chain i { type filter hook input priority 0; iifname wg0 udp dport 5351 drop; }; }'
  wait_for 180 '[ "$(logged "No port from Proton")" = 1 ]'
  ok "a lost port is noticed while the tunnel works" "$(logged 'No port from Proton') $(web)" "1 $net.10"
  ok "the tunnel is left alone" "$(lport) $(logged 'Reconnecting to Proton')" "$old 1"
  docker exec "$p-server" nft delete table ip m
  ok "the port comes back on the same connection" "$(wait_for 60 '[ "$(logged "working again")" = 1 ]' && lport)" "$old"
  ;;
slow)
  # Proton takes 8 seconds for each answer, and a request needs two
  qbit client 8484
  wait_for 90 '[ "$(logged "listening on port 40001")" = 1 ]'
  old=$(docker exec "$p-vpn" wg show wg0 listen-port)
  docker exec "$p-server" sh -c 'echo 8 > /tmp/slow'
  waits() { docker exec "$p-vpn" cat /run/wait_udp /run/wait_tcp | tr '\n' ' '; }
  wait_for 180 '[ "$(waits)" = "30 30 " ]'; ok "slow answers get more time" "$(waits)" "30 30 "
  docker exec "$p-server" rm -f /tmp/lapsed
  sleep 80; ok "the port is always renewed in time" "$(docker exec "$p-server" cat /tmp/lapsed 2>/dev/null | grep -c .)" 0
  # A change can fall between the UDP and TCP requests, which takes 65 seconds more
  set_port 40101
  ok "a port change still arrives" "$(wait_for 180 '[ "$(logged "now listening on port 40101")" = 1 ]' && echo yes)" yes
  ok "slow answers aren't called a lost port" "$(logged 'No port from Proton\|Reconnecting')" 0
  ok "the tunnel is left alone" "$(docker exec "$p-vpn" wg show wg0 listen-port) $(web)" "$old $net.10"
  docker exec "$p-server" rm /tmp/slow
  wait_for 90 '[ "$(waits)" = "15 15 " ]'; ok "quick answers bring the wait down" "$(waits)" "15 15 "
  ;;
failover)
  qbit client 8484
  wait_for 90 '[ "$(logged "listening on port 40001")" = 1 ]'
  ok "the first config is used" "$(logged 'Using a CH-1.conf') $(web)" "1 $net.10"
  ok "the log says there is another" "$(logged '1 more .conf files')" 1
  link=$(docker exec "$p-vpn" cat /sys/class/net/wg0/ifindex)
  capture; docker stop -t 1 "$p-server" >/dev/null; try_all
  wait_for 75 '[ "$(logged "listening on port 40051")" = 1 ]'
  ok "it reconnects first" "$(docker logs "$p-vpn" 2>&1 | grep -o 'Reconnecting to Proton\|Switching to .*conf' | head -2 | tr '\n' ' ')" "Reconnecting to Proton Switching to b NL-2.conf "
  ok "the client gets the second server's port" "$(qport 8484)" 40051
  ok "traffic exits through the second server" "$(web)" $net.11
  ok "peers can reach it there" "$(peer2() { docker exec "$p-server2" python3 -c "import socket;socket.create_connection(('10.2.0.2',40051),3)" 2>/dev/null; }; wait_for 15 peer2 && echo open)" open
  ok "clients keep their network" "$(docker exec "$p-vpn" cat /sys/class/net/wg0/ifindex)" "$link"
  docker start "$p-server" >/dev/null; docker stop -t 1 "$p-server2" >/dev/null; try_all
  wait_for 75 '[ "$(logged "listening on port 40001")" = 2 ]'
  ok "it goes back to the first when the second is down" "$(web)" $net.10
  ok "no leaks while switching" "$(leaks)" 0
  docker stop -t 1 "$p-server" >/dev/null
  wait_for 120 '[ "$(logged "None of the 2 .conf files works")" = 1 ]'; sleep 30
  ok "it says once when no server answers" "$(logged 'None of the 2 .conf files works') $(logged 'Switching to')" "1 3"
  docker start "$p-server" "$p-server2" >/dev/null
  ok "it recovers when they return" "$(wait_for 40 '[ -n "$(web)" ]' && echo yes)" yes
  ;;
esac
[ $fails = 0 ] || { echo "--- log"; docker logs "$p-vpn" 2>&1 | tail -15; }
exit $fails
