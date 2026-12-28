FROM alpine:3.22
RUN apk add --no-cache busybox-extras curl iproute2-minimal libnatpmp nftables wireguard-tools-wg
COPY protonforward.sh /usr/local/bin/protonforward
COPY status.html /usr/local/share/protonforward.html
COPY down.sh /usr/local/share/protonforward-down.sh
# Healthy while Proton keeps renewing the port, which only works through the tunnel.
HEALTHCHECK --interval=15s --timeout=5s --start-period=30s \
  CMD test -n "$(find /run/forwarded_port -mmin -2 2>/dev/null)"
ENTRYPOINT ["protonforward"]
