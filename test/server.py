# Fake Proton NAT-PMP gateway. The first port comes from /tmp/port. Others,
# delivered to 56789 and up, are 1000 higher. While /tmp/split exists, TCP keeps
# its old port until that lease runs out, as if only UDP had moved. /tmp/slow has
# the seconds every answer takes. /tmp/lapsed gets a line for each lease renewed late.
import os, socket, struct, threading, time
leases = {}
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.2.0.1", 5351))
def answer(data, to):
    slow = float(open("/tmp/slow").read()) if os.path.exists("/tmp/slow") else 0
    threading.Timer(slow, s.sendto, (data, to)).start()
while True:
    d, a = s.recvfrom(64)
    if d[1] == 0:
        answer(struct.pack("!BBHI4B", 0, 128, 0, 1, 8, 8, 8, 8), a)
    else:
        port = int(open("/tmp/port").read())
        private = struct.unpack("!H", d[4:6])[0]
        if private:
            port += 1000 + private - 56789
        old, ends = leases.get((d[1], private), (port, 0))
        if d[1] == 2 and os.path.exists("/tmp/split") and time.time() < ends:
            port = old
        if ends and time.time() > ends:
            open("/tmp/lapsed", "a").write("late\n")
        leases[d[1], private] = port, time.time() + 60
        answer(struct.pack("!BBHIHHI", 0, 128 + d[1], 0, 1, private, port, 60), a)
