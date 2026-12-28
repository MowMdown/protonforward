#!/bin/sh
# Answers one request. The torrent clients' WebUIs show this while the VPN is down.
while read -t 5 -r line && [ ${#line} -gt 1 ]; do :; done   # skip the request, up to its empty line
printf '%s\r\n' 'HTTP/1.1 503 Service Unavailable' 'Content-Type: text/html; charset=utf-8' 'Cache-Control: no-store' 'Retry-After: 10' 'Connection: close' ''
cat <<'EOF'
<!DOCTYPE html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="10">
<title>Check VPN status</title>
<style>
  :root { color-scheme: light dark; }
  body { font: 15px/1.5 system-ui, sans-serif; max-width: 32rem; margin: 20vh auto; padding: 0 1rem; }
  h1 { font-size: 1.25rem; color: light-dark(#c62a2f, #ff8589); }
</style>
<h1>The VPN is down. Check VPN status</h1>
<p>Your torrent client is still running, but it's offline until protonforward reconnects. This page reloads by itself.</p>
EOF
[ -z "${STATUS_PORT:-}" ] || cat <<EOF
<p><a id="status">Open the status page</a></p>
<script>document.getElementById('status').href = 'http://' + location.hostname + ':$STATUS_PORT/'</script>
EOF
