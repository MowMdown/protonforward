# Fake Proton NAT-PMP gateway. The first port comes from /tmp/port. Others,
# delivered to 56789 and up, are 1000 higher. While /tmp/split exists, TCP keeps
# its old port until that lease runs out, as if only UDP had moved.
import os, socket, struct, time
leases = {}
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.2.0.1", 5351))
while True:
    d, a = s.recvfrom(64)
    if d[1] == 0:
        s.sendto(struct.pack("!BBHI4B", 0, 128, 0, 1, 8, 8, 8, 8), a)
    else:
        port = int(open("/tmp/port").read())
        private = struct.unpack("!H", d[4:6])[0]
        if private:
            port += 1000 + private - 56789
        old, ends = leases.get((d[1], private), (port, 0))
        if d[1] == 2 and os.path.exists("/tmp/split") and time.time() < ends:
            port = old
        leases[d[1], private] = port, time.time() + 60
        s.sendto(struct.pack("!BBHIHHI", 0, 128 + d[1], 0, 1, private, port, 60), a)
