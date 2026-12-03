"""Exercise the pure Sig AF_XDP probe in a fresh network namespace."""
from concurrent.futures import ThreadPoolExecutor
import socket
import subprocess
import sys
import threading

binary, mode = sys.argv[1:3]
count = int(sys.argv[3])
clients = 8
chunk = 64
for arguments in (
    ("link", "add", "xdp0", "type", "veth", "peer", "name", "xdp1"),
    ("link", "set", "xdp0", "address", "02:00:00:00:00:10"),
    ("link", "set", "xdp1", "address", "02:00:00:00:00:11"),
    ("link", "set", "xdp0", "up"),
    ("link", "set", "xdp1", "up"),
):
    subprocess.run(("ip", *arguments), check=True)
ifindex = socket.if_nametoindex("xdp0")
local, peer = bytes.fromhex("020000000010"), bytes.fromhex("020000000011")
ethertype = bytes.fromhex("88b5")


def ethernet(wire):
    for n in range(count):
        message = n.to_bytes(4, "big") + bytes((n + i) & 255 for i in range(42))
        assert wire.send(local + peer + ethertype + message) == 60
        assert wire.recv(2048) == peer + local + ethertype + message


def tcp():
    start = threading.Barrier(clients, timeout=3)

    def round_trips(client):
        with socket.create_connection(("10.66.0.2", 15432), timeout=5) as wire:
            wire.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            start.wait()
            for n in range(count):
                expected = bytes((client + n + i) & 255 for i in range(chunk))
                wire.sendall(expected)
                data = bytearray()
                while len(data) < chunk:
                    reply = wire.recv(chunk - len(data))
                    assert reply
                    data.extend(reply)
                assert data == expected

    with ThreadPoolExecutor(max_workers=clients) as executor:
        list(executor.map(round_trips, range(clients)))


def run(test, expected):
    with subprocess.Popen((binary, str(ifindex), mode, str(expected)), stdout=subprocess.PIPE) as worker:
        try:
            assert worker.stdout.readline() == b"ready\n"
            test()
            assert worker.wait(timeout=5) == 0
        finally:
            if worker.poll() is None:
                worker.terminate()


if mode == "ethernet":
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x88b5)) as wire:
        wire.bind(("xdp1", 0x88b5))
        wire.settimeout(3)
        run(lambda: ethernet(wire), count)
    print(f"verified {count} exact bidirectional Ethernet frames on isolated veth")
elif mode == "tcp":
    subprocess.run(("ip", "address", "add", "10.66.0.1/24", "dev", "xdp1"), check=True)
    subprocess.run(("ip", "neigh", "add", "10.66.0.2", "lladdr", "02:00:00:00:00:10",
                    "nud", "permanent", "dev", "xdp1"), check=True)
    subprocess.run(("ethtool", "-K", "xdp1", "tx", "off", "tso", "off", "gso", "off", "gro", "off"), check=True)
    run(tcp, count * clients * chunk)
    print(f"verified {count * clients} exact TCP round trips across {clients} kernel sockets")
else:
    raise ValueError(mode)
