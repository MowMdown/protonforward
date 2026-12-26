# Fake Proton NAT-PMP gateway. The first port comes from /tmp/port. Others,
# delivered to 56789 and up, are 1000 higher.
import socket, struct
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
        s.sendto(struct.pack("!BBHIHHI", 0, 128 + d[1], 0, 1, private, port, 60), a)
