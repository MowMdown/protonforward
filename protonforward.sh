#!/bin/sh
# shellcheck disable=SC2154,SC2086  # variables set by eval, and lists split on purpose
# ProtonVPN WireGuard tunnel with a kill switch and automatic port forwarding.
set -eu

MARK=51820
GATEWAY=10.2.0.1
PORT_FILE=/run/forwarded_port
PATIENCE=60   # seconds something may take to start before it's logged as a problem
EXTRA_PORT=56789   # Proton delivers the 2nd to 5th ports here, and up
DOWN_PORT=56788   # answers for the WebUIs while the VPN is down
RENEW=30   # seconds between renewals. A lease lasts 60, which leaves time to reconnect and keep the port
WAIT=15   # seconds Proton gets to answer a port request, at first
WATCH=3   # seconds between checks that the tunnel still works
TRIES=3   # connections to try before moving to the next .conf file
STUCK=120   # seconds without a port before a tunnel that works is reconnected
HOLD=65   # seconds for a port's 60 second lease to run out
WWW=/run/www

log() { echo "$(date '+%F %T') $*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# Kill switch. Loaded before anything else and never removed.
# New connections can only leave through wg0. eth0 carries the encrypted
# tunnel, replies to connections that came in on it (the WebUI), and the WebUIs
# named in CLIENT_n_HOST.
load_firewall() {
  nft -f - <<EOF
table inet protonforward
delete table inet protonforward
table inet protonforward {
  set forwarded { type inet_service; }
  map redirects { type inet_service : inet_service; }
  set clients { type ipv4_addr . inet_service; }
  set webuis { type inet_service; }
  chain prerouting {
    type filter hook prerouting priority mangle;
    iifname != { "lo", "wg0" } ct state new ct mark set $MARK
    ct mark $MARK meta mark set $MARK
  }
  chain deliver {
    type nat hook prerouting priority dstnat;
    iifname "wg0" meta l4proto { tcp, udp } redirect to :th dport map @redirects
    iifname != { "lo", "wg0" } tcp dport @webuis redirect to :$DOWN_PORT
  }
  chain reroute {
    type route hook output priority mangle;
    ip daddr . tcp dport @clients meta mark set $MARK
    ct mark $MARK meta mark set $MARK
    meta mark $MARK ct mark set $MARK
  }
  chain input {
    type filter hook input priority filter; policy drop;
    iifname "lo" accept
    iifname != "wg0" tcp dport @webuis reject with tcp reset
    ct state established,related accept
    iifname "wg0" meta l4proto { tcp, udp } th dport @forwarded accept
    iifname != "wg0" accept
  }
  chain forward { type filter hook forward priority filter; policy drop; }
  chain output {
    type filter hook output priority filter; policy drop;
    ip daddr 127.0.0.11 drop comment "Docker DNS would bypass the tunnel"
    oifname { "lo", "wg0" } accept
    ct direction reply ct mark $MARK accept
    ip daddr . tcp dport @clients accept
    $1
  }
}
EOF
}

# Point wg0 at the server in the WIREGUARD_ variables, from a new local port.
set_server() {
  printf '%s\n' "$WIREGUARD_PRIVATE_KEY" | wg set wg0 listen-port 0 fwmark $MARK private-key /dev/stdin \
    peer "$WIREGUARD_PUBLIC_KEY" endpoint "$WIREGUARD_ENDPOINT" \
    allowed-ips 0.0.0.0/0 persistent-keepalive 25 || return 1
  echo "${WIREGUARD_ENDPOINT%:*}" > /run/server
}

start_tunnel() {
  ip link del wg0 2>/dev/null || true
  ip link add wg0 type wireguard || die "can't create wg0: the host needs WireGuard and the container needs NET_ADMIN"
  set_server || die "WireGuard rejected the keys or endpoint"
  ip address add 10.2.0.2/32 dev wg0
  ip link set wg0 mtu 1420 up
  ip route replace $GATEWAY dev wg0
  ip route replace default dev wg0 table $MARK
  # Everything uses the tunnel except local subnets, which must stay on eth0
  # for ARP to work. The kill switch still blocks new connections to them.
  while ip rule del priority 100 2>/dev/null; do :; done
  while ip rule del priority 101 2>/dev/null; do :; done
  ip rule add priority 100 table main suppress_prefixlength 0
  ip rule add priority 101 not fwmark $MARK table $MARK
  echo "nameserver $GATEWAY" > /etc/resolv.conf
}

# True if wg0 received anything since the last time this was asked.
heard() {
  was=$rx
  { read -r rx < /sys/class/net/wg0/statistics/rx_bytes; } 2>/dev/null || rx=''
  [ -n "$rx" ] && [ "$rx" != "$was" ]
}

# A silent tunnel may only be idle, so ask Proton's gateway something. Any answer will do.
tunnel_works() {
  ! heard || return 0
  timeout 5 natpmpc -g $GATEWAY >/dev/null 2>&1 &
  ping -c 2 -W 3 $GATEWAY >/dev/null 2>&1 &
  for _ in 1 2 3 4 5; do
    sleep 1
    ! heard || return 0
  done
  return 1
}

# reconnect <why>. Proton, or something on the way there, can drop one connection
# while the server is fine, or the server can forget it. Adding the server again, from
# a new local port, makes it a new connection. After TRIES of them, move to the next
# .conf file, if there is one. wg0 stays, so the kill switch holds and the clients
# don't notice.
reconnect() {
  clock; tried=$up tries=$((tries + 1)) text=''
  if [ $tries = 1 ]; then text="$1. Reconnecting to Proton from a new local port"
  elif [ $tries = $((TRIES * configs + 1)) ]; then
    if [ $configs -gt 1 ]; then text="None of the $configs .conf files works. Is the internet connection up? Still trying them all"
    elif [ "$(wg show wg0 latest-handshakes | cut -f 2)" -gt 0 ] 2>/dev/null; then text="Proton's server answers, but gives no port. If this lasts, use another server's .conf file"
    else text="Proton's server still doesn't answer. If this lasts, use another server's .conf file"; fi
  fi
  wg set wg0 peer "$WIREGUARD_PUBLIC_KEY" remove 2>/dev/null || true
  if [ $configs -gt 1 ] && [ $tries -gt 1 ] && [ $((tries % TRIES)) = 1 ]; then
    use_config $((config % configs + 1))
    rm -f /run/hold_* /run/wait_*   # those leases were the other server's
    [ $tries -gt $((TRIES * configs)) ] || text="$1. Switching to $config_name ($WIREGUARD_ENDPOINT)"
  fi
  [ -z "$text" ] || log "$text"
  if [ ! -e /sys/class/net/wg0 ]; then start_tunnel
  else set_server || log "WireGuard rejected ${config_name:-the keys or endpoint}"; fi
}

tunnel_down() {
  echo 5 > /run/wait_udp   # find out soon if the new connection works
  reconnect "No answer through the tunnel"
  [ $tries = 1 ] || webuis down   # most drops are over after the first try
}

# webuis <up|down>. While the VPN is down, the WebUIs' ports show a page that says so,
# and pages that are already open are cut off. The clients keep running, and this
# container still reaches them.
webuis() {
  [ "$shown" != "$1" ] || return 0
  shown=$1
  {
    echo "flush set inet protonforward webuis"
    [ "$1" = up ] || for p in $webui_ports; do echo "add element inet protonforward webuis { $p }"; done
  } | nft -f -
}

# Sets $up to the seconds since boot, which don't jump when the clock is set.
clock() { read -r up _ < /proc/uptime; up=${up%.*}; }

# Ask Proton for a port, or renew it. Prints the port.
#   request_port <udp|tcp> <public port wanted> <port it is delivered to>
# Proton can be slow. Each request without an answer gives the next one twice as long,
# up to a minute, and quick answers bring that down again. /run/wait_<udp|tcp> has it,
# as this runs in a subshell.
request_port() {
  limit=$(cat /run/wait_$1 2>/dev/null || echo $WAIT)
  clock; asked=$up
  { reply=$(timeout $limit natpmpc -g $GATEWAY -a "$2" "$3" "$1" 60); } 2>/dev/null || true   # also hides the shell's "Terminated"
  clock; took=$((up - asked))
  public=$(echo "$reply" | sed -n 's/^Mapped public port \([0-9]*\) .*/\1/p')
  if [ -z "$public" ]; then limit=$((limit * 2))
  elif [ $took -ge 25 ]; then limit=60
  elif [ $took -ge 10 ]; then limit=30
  else limit=$WAIT; fi
  [ $limit -le 60 ] || limit=60
  echo $limit > /run/wait_$1
  ip=$(echo "$reply" | sed -n 's/^Public IP address : //p')
  [ -z "$ip" ] || echo "$ip" > /run/public_ip
  echo "$public"
}

# get_port <slot> <current port>. Only the first can be delivered to its own
# number (0 -> 1). The others arrive on EXTRA_PORT and up, and are redirected.
# If UDP and TCP get different ports, asking again would renew both and keep them
# apart, so /run/hold_<slot> says when both leases will have run out.
get_port() {
  slot=$1 tcp=''
  if [ -f /run/hold_$slot ]; then
    [ "$(date +%s)" -ge "$(cat /run/hold_$slot)" ] || return 1
    rm /run/hold_$slot
  fi
  if [ $slot = 0 ]; then set -- 1 0; else set -- "${2:-0}" $((EXTRA_PORT + slot - 1)); fi
  udp=$(request_port udp "$1" "$2")
  if [ -n "$udp" ]; then
    [ $slot = 0 ] || set -- "$udp" "$2"
    tcp=$(request_port tcp "$1" "$2")
  fi
  now=$(date +%s)
  echo "$now $udp $tcp" > /run/ports_$slot
  if [ -n "$tcp" ] && [ "$udp" != "$tcp" ]; then
    echo $((now + HOLD)) > /run/hold_$slot
    log "Proton gave different UDP and TCP ports ($udp and $tcp)${who:+ for $who}. Asking again in $HOLD seconds" >&2
  fi
  [ -n "$udp" ] && [ "$udp" = "$tcp" ] && echo "$udp"
}

# Each set_<type> gives port $2 to the client at $1 (HOST:PORT), using $user,
# $pass and $cookies. Returns 0 if it changed the port, 3 if it was already set,
# 1 if the client didn't answer and 2 if it refused the login.
http() { curl -sf -m 5 -b "$cookies" -c "$cookies" "$@"; }
# For a failed http: 2 if the client refused (curl's 22), 1 if it was slow or gone
why() { [ "$1" = 22 ] && return 2; return 1; }
json() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }

set_qbittorrent() {
  curl -s -m 5 -o /dev/null "http://$1/" || return 1
  api=http://$1/api/v2
  rc=0; prefs=$(http "$api/app/preferences") || rc=$?
  if [ $rc = 22 ] && [ -n "$pass" ]; then
    http -o /dev/null "$api/auth/login" --data-urlencode "username=$user" --data-urlencode "password=$pass" || { why $?; return; }
    rc=0; prefs=$(http "$api/app/preferences") || rc=$?
  fi
  [ $rc = 0 ] || { why $rc; return; }
  case $prefs in *"\"listen_port\":$2,"*) return 3 ;; esac
  http "$api/app/setPreferences" --data-urlencode \
    "json={\"listen_port\":$2,\"current_network_interface\":\"wg0\",\"random_port\":false,\"upnp\":false}" || why $?
}

set_transmission() {
  url=http://$1/transmission/rpc
  # The first request is always refused with the session ID to use
  headers=$(curl -s -m 5 -u "$user:$pass" -o /dev/null -D - "$url") || return 1
  id=$(echo "$headers" | tr -d '\r' | grep -i '^x-transmission-session-id:') || return 2
  now=$(http -u "$user:$pass" -H "$id" "$url" -d '{"method":"session-get","arguments":{"fields":["peer-port"]}}') || { why $?; return; }
  echo "$now" | grep -Eq "\"peer-port\": ?$2[,}]" && return 3
  # Can take several seconds to answer
  http -m 30 -u "$user:$pass" -H "$id" "$url" -d "{\"method\":\"session-set\",\"arguments\":{\"peer-port\":$2,\"peer-port-random-on-start\":false,\"port-forwarding-enabled\":false}}" |
    grep -q '"success"' || return 1
}

deluge() { http --compressed -H 'Content-Type: application/json' "http://$1/json" -d "{\"id\":1,\"method\":\"$2\",\"params\":$3}"; }

set_deluge() {
  login=$(deluge "$1" auth.login "[\"$(json "${pass:-deluge}")\"]") || return 1
  echo "$login" | grep -q '"result": true' || return 2
  if ! deluge "$1" web.connected '[]' | grep -q '"result": true'; then
    id=$(deluge "$1" web.get_hosts '[]' | sed -n 's/.*"result": \[\["\([^"]*\)".*/\1/p')
    [ -n "$id" ] && deluge "$1" web.connect "[\"$id\"]" >/dev/null || return 1
  fi
  deluge "$1" core.get_config_value '["listen_ports"]' | grep -q "\[$2, $2\]" && return 3
  deluge "$1" core.set_config "[{\"listen_ports\":[$2,$2],\"random_port\":false,\"upnp\":false,\"natpmp\":false}]" |
    grep -q '"error": null' || return 1
}

# setting <n> <name>: the value of CLIENT_<n>_<name>
setting() { printenv "CLIENT_$1_$2" || true; }

# What the log calls a client: its name, or its type and port. Nothing for 0.
label() {
  [ "$1" != 0 ] || return 0
  name=$(setting "$1" NAME) type=$(setting "$1" TYPE)
  echo "${name:-${type:-qbittorrent} ($(setting "$1" PORT))}"
}

check_client() {
  type=$(setting "$1" TYPE) host=$(setting "$1" HOST) webui=$(setting "$1" PORT)
  case ${type:-qbittorrent} in qbittorrent | transmission | deluge) ;; *) die "CLIENT_$1_TYPE must be qbittorrent, transmission or deluge" ;; esac
  echo "$webui" | grep -Eq '^[0-9]{1,5}$' || die "CLIENT_$1_PORT must be the client's WebUI port"
  [ "$webui" = "${STATUS_PORT:-}" ] || webui_ports="$webui_ports $webui"
  case ${host:=127.0.0.1} in 127.0.0.1 | localhost) return 0 ;; esac
  echo "$host" | grep -Eq '^(10(\.[0-9]{1,3}){3}|192\.168(\.[0-9]{1,3}){2}|172\.(1[6-9]|2[0-9]|3[01])(\.[0-9]{1,3}){2})$' ||
    die "CLIENT_$1_HOST must be 127.0.0.1 or a private IP, such as 10.0.0.2"
  nft add element inet protonforward clients "{ $host . $webui }" || die "CLIENT_$1_HOST or CLIENT_$1_PORT isn't valid"
}

# update_client <n> <port>: send the port, and log only when something changes.
update_client() {
  type=$(setting "$1" TYPE) host=$(setting "$1" HOST) webui=$(setting "$1" PORT)
  type=${type:-qbittorrent} host=${host:-127.0.0.1}
  user=$(setting "$1" USER) pass=$(setting "$1" PASS) cookies=/run/client_$1
  eval "last=\${state_$1:-}"
  # Clients ban an address after a few wrong passwords, so try each only once
  [ "$last" != "refused $2" ] || [ -z "$pass" ] || return 0
  rc=0; "set_$type" "$host:$webui" "$2" || rc=$?
  case $rc in
    0 | 3) state="ok $2" text="now listening on port $2" ;;
    1) delay=10 now=$(date +%s)
      case $last in
        down) state=down ;;
        "waiting "*) state=$last
          [ $((now - ${last#* })) -lt $PATIENCE ] || state=down text="no answer from $type at $host:$webui. Is it running, with its network set to this container? Still trying" ;;
        *) state="waiting $now" text="waiting for it to start" ;;
      esac ;;
    *) state="refused $2" text="refused the login. "
      if [ -n "$pass" ]; then text="${text}Check CLIENT_$1_USER and CLIENT_$1_PASS, then restart this container"
      elif [ "$type" = qbittorrent ]; then text="${text}Set CLIENT_$1_USER and CLIENT_$1_PASS, or turn on \"Bypass authentication for clients on localhost\""
      else text="${text}Set CLIENT_$1_PASS"; fi ;;
  esac
  eval "state_$1=\$state"
  echo "$state" > /run/state_$1
  [ "$state" = "$last" ] || log "$(label "$1"): $text"
}

# Let the forwarded ports in, and redirect the 2nd to 5th to their client.
update_firewall() {
  {
    echo "flush set inet protonforward forwarded; flush map inet protonforward redirects"
    slot=0
    for n in $clients; do
      eval "p=\${port_$n:-}"
      if [ -n "$p" ]; then
        echo "add element inet protonforward forwarded { $p }"
        [ $slot = 0 ] || echo "add element inet protonforward redirects { $((EXTRA_PORT + slot - 1)) : $p }"
      fi
      slot=$((slot + 1))
    done
  } | nft -f -
}

# Each stats_<type> prints download and upload speed, then bytes downloaded and
# uploaded, for the client at $1. They use update_client's login, never their own.
num() { echo "$2" | sed -n "s/.*\"$1\": *\([0-9]*\).*/\1/p"; }

stats_qbittorrent() {
  s=$(http "http://$1/api/v2/transfer/info") || return 0
  echo "$(num dl_info_speed "$s") $(num up_info_speed "$s") $(num dl_info_data "$s") $(num up_info_data "$s")"
}

stats_transmission() {
  url=http://$1/transmission/rpc
  id=$(curl -s -m 3 -u "$user:$pass" -o /dev/null -D - "$url" | tr -d '\r' | grep -i '^x-transmission-session-id:') || return 0
  s=$(http -u "$user:$pass" -H "$id" "$url" -d '{"method":"session-stats"}' | tr -d '\n') || return 0
  now=$(echo "$s" | sed 's/.*"current-stats": *{\([^}]*\)}.*/\1/')
  echo "$(num downloadSpeed "$s") $(num uploadSpeed "$s") $(num downloadedBytes "$now") $(num uploadedBytes "$now")"
}

stats_deluge() {
  s=$(deluge "$1" core.get_session_status '[["payload_download_rate","payload_upload_rate","total_payload_download","total_payload_upload"]]') || return 0
  echo "$(num payload_download_rate "$s") $(num payload_upload_rate "$s") $(num total_payload_download "$s") $(num total_payload_upload "$s")"
}

# Rewrites status.json for the status page every 5 seconds.
write_status() {
  set +e
  http() { curl -sf -m 3 -b "$cookies" "$@"; }   # leaves the cookies to update_client
  while :; do
    list='' slot=0
    for n in $clients; do
      at='' udp='' tcp='' state=''
      [ ! -f /run/ports_$slot ] || read -r at udp tcp < /run/ports_$slot
      [ ! -f /run/state_$n ] || read -r state _ < /run/state_$n
      set --
      if [ "$state" = ok ]; then
        type=$(setting $n TYPE) host=$(setting $n HOST) user=$(setting $n USER) pass=$(setting $n PASS) cookies=/run/client_$n
        set -- $("stats_${type:-qbittorrent}" "${host:-127.0.0.1}:$(setting $n PORT)")
        [ $# = 4 ] || state=down
      fi
      list="$list${list:+,}{\"name\":\"$(json "$(label $n)")\",\"state\":\"$state\",\"asked\":${at:-0},\"udp\":${udp:-0},\"tcp\":${tcp:-0}"
      list="$list,\"down\":${1:-null},\"up\":${2:-null},\"downloaded\":${3:-null},\"uploaded\":${4:-null}}"
      slot=$((slot + 1))
    done
    set -- $(cat /sys/class/net/wg0/statistics/[rt]x_bytes 2>/dev/null) $(wg show wg0 latest-handshakes 2>/dev/null)   # received, sent, key, time
    echo "{\"now\":$(date +%s),\"server\":\"$(cat /run/server)\",\"ip\":\"$(cat /run/public_ip 2>/dev/null)\",\"handshake\":${4:-0},\"rx\":${1:-0},\"tx\":${2:-0},\"clients\":[$list]}" > $WWW/status.tmp
    mv $WWW/status.tmp $WWW/status.json
    sleep 5
  done
}

# Proton .conf files in /config replace the three WIREGUARD_ variables. They are all
# checked at the start, and used in the order of their names.
read_configs() {
  configs=0
  for file in /config/*.conf; do
    [ -f "$file" ] || continue
    configs=$((configs + 1))
    eval "config_$configs=\$file"
    eval "key_$configs=\$(conf_value PrivateKey \"\$file\") peer_$configs=\$(conf_value PublicKey \"\$file\") endpoint_$configs=\$(conf_value Endpoint \"\$file\")"
    use_config $configs
    [ -n "$WIREGUARD_PRIVATE_KEY" ] && [ -n "$WIREGUARD_PUBLIC_KEY" ] && [ -n "$WIREGUARD_ENDPOINT" ] ||
      die "$config_name needs a PrivateKey, PublicKey and Endpoint. Download it again from Proton"
    allow_endpoint
  done
  if [ $configs = 0 ]; then
    [ -n "${WIREGUARD_PRIVATE_KEY:-}" ] && [ -n "${WIREGUARD_PUBLIC_KEY:-}" ] && [ -n "${WIREGUARD_ENDPOINT:-}" ] ||
      die "Put your Proton WireGuard .conf file in /config, or set WIREGUARD_PRIVATE_KEY, WIREGUARD_PUBLIC_KEY and WIREGUARD_ENDPOINT"
    allow_endpoint
    configs=1
    return 0
  fi
  use_config 1
  log "Using $config_name"
  [ $configs = 1 ] || log "$((configs - 1)) more .conf files to switch to if it stops working"
}

use_config() {
  config=$1
  eval "config_name=\${config_$1##*/} WIREGUARD_PRIVATE_KEY=\$key_$1 WIREGUARD_PUBLIC_KEY=\$peer_$1 WIREGUARD_ENDPOINT=\$endpoint_$1"
}

# Checks the endpoint, and adds it to the kill switch's rules.
allow_endpoint() {
  echo "$WIREGUARD_ENDPOINT" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$' ||
    die "${config_name:-WIREGUARD_ENDPOINT}: the endpoint must be an IP and port, such as 203.0.113.5:51820"
  endpoints="$endpoints
    ip daddr ${WIREGUARD_ENDPOINT%:*} udp dport ${WIREGUARD_ENDPOINT#*:} meta mark $MARK accept"
}
conf_value() { tr -d '\r' < "$2" | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p" | head -n 1; }

rm -f "$PORT_FILE" /run/ports_* /run/hold_* /run/state_* /run/public_ip
load_firewall ""
trap 'exit 0' TERM INT

endpoints='' config_name=''
read_configs
load_firewall "$endpoints"
clients='' webui_ports='' shown=up
for n in 1 2 3 4 5; do
  [ -n "$(setting $n PORT)" ] || continue
  check_client $n
  clients="$clients $n"
done
start_tunnel
log "Tunnel started to $WIREGUARD_ENDPOINT, kill switch on"
[ -n "$clients" ] || log "No CLIENT_n_PORT is set, so the port is only written to $PORT_FILE"
clients=${clients:-0}   # still ask for one port
tried=0 tries=0 rx=''

if [ -n "${STATUS_PORT:-}" ]; then
  echo "$STATUS_PORT" | grep -Eq '^[0-9]{1,5}$' || die "STATUS_PORT must be a port number"
  mkdir -p $WWW
  cp /usr/local/share/protonforward.html $WWW/index.html
  httpd -p "$STATUS_PORT" -u nobody -h $WWW || die "Can't start the status page on port $STATUS_PORT"
  write_status &
  log "Status page on port $STATUS_PORT"
fi

[ -z "$webui_ports" ] || nc -lk -p $DOWN_PORT -e /usr/local/share/protonforward-down.sh &

while :; do
  delay=$RENEW slot=0 changed='' got=''
  clock; begun=$up
  for n in $clients; do
    # since: when this port stopped working. warned: that it was logged
    who=$(label "$n")
    eval "old=\${port_$n:-} since=\${since_$n:-} warned=\${warned_$n:-}"
    if new=$(get_port $slot "$old"); then
      eval "since_$n='' warned_$n=''"
      if [ $slot = 0 ] && [ $tries -gt 0 ]; then
        tries=0
        webuis up
        log "Reconnected${config_name:+ with $config_name}"
      fi
      if [ "$new" != "$old" ]; then
        eval "port_$n=\$new"; changed=1
        log "Proton forwarded port $new${who:+ for $who}"
      elif [ -n "$warned" ]; then log "Port $new is working again"; fi
      got="$got $new"
    elif [ -f /run/hold_$slot ]; then delay=5   # get_port logged it
    else
      clock; delay=5 now=$up
      [ -n "$since" ] || eval "since_$n=$now"
      if [ -z "$warned" ] && [ $((now - ${since:-$now})) -ge $PATIENCE ]; then
        eval "warned_$n=1"
        if [ $slot = 0 ]; then log "No port from Proton. Check the keys and endpoint, and that the server is P2P with NAT-PMP on. Still trying"
        else log "No port from Proton for $who. Still trying"; fi
      elif [ -z "$since$old" ]; then log "Waiting for a port from Proton${who:+ for $who}"; fi
      if [ $slot = 0 ]; then   # is it only the port, or the whole tunnel?
        if ! tunnel_works; then delay=0; tunnel_down
        else
          webuis up
          if [ $((now - ${since:-$now})) -ge $STUCK ] && [ $((now - tried)) -ge $PATIENCE ]; then delay=0; reconnect "Still no port"; fi
        fi
        break
      fi
    fi
    slot=$((slot + 1))
  done
  [ -z "$changed" ] || update_firewall
  if [ -n "$got" ]; then
    printf '%s\n' $got > "$PORT_FILE"
    for n in $clients; do
      eval "p=\${port_$n:-}"
      [ "$n" = 0 ] || [ -z "$p" ] || update_client "$n" "$p"
    done
  fi
  # Renewals count from the last one's start: slow answers must not outlast the lease
  if [ $delay = $RENEW ]; then next=$((begun + RENEW)); else clock; next=$((up + delay)); fi
  while clock; [ $up -lt $next ]; do
    sleep $WATCH & wait $!
    tunnel_works || { tunnel_down; break; }
  done
done
