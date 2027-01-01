"""A pretend Bluetooth adapter shared over USB/IP, for testing without hardware.

Uses the real USB side of linux/bluetooth-relay, with a made-up radio behind it that
answers enough Bluetooth commands for Windows and Linux to start their drivers on it.

  python fake_adapter.py --port 3240 [--mode adapter|mixed|empty|hostile] [--log file]
"""
import argparse
import importlib.machinery
import importlib.util
import os
import socket
import struct
import threading
import time

PROGRAM = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "linux", "bluetooth-relay")


def load_program():
    loader = importlib.machinery.SourceFileLoader("bluetooth_relay", PROGRAM)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader("bluetooth_relay", loader))
    import sys
    sys.dont_write_bytecode = True
    loader.exec_module(module)
    return module


relay = load_program()
BT = relay.BLUETOOTH

# Return parameters after the status byte, by HCI opcode.
HCI = {
    0x1001: struct.pack("<BHBHH", 9, 0, 9, 0xFFFF, 0),
    0x1002: bytes.fromhex("ffffff03ccffffffffffffff f30fe8fe3ff783ff1c00000061f7ffff7f".replace(" ", "")).ljust(64, b"\0"),
    0x1003: bytes.fromhex("fffffffedbff7b87"),
    0x1005: struct.pack("<HBHH", 1021, 64, 8, 8),
    0x1009: bytes([1, 0, 0, 0xEE, 0xFF, 0xC0]),
    0x0C14: b"Fake adapter".ljust(248, b"\0"),
    0x0C23: bytes(3),
    0x0C25: struct.pack("<H", 0x0060),
    0x0C38: bytes([1]) + bytes(3),
    0x0C58: bytes([0]),
    0x0C6C: bytes(2),
    0x080E: bytes(2), 0x0C0D: bytes(4), 0x0C12: bytes(2), 0x0C15: bytes(2), 0x0C17: bytes(2), 0x0C19: bytes(1),
    0x0C1B: bytes(4), 0x0C1D: bytes(4), 0x0C1F: bytes(1), 0x0C39: bytes([1]), 0x0C44: bytes(1), 0x0C46: bytes(1),
    0x0C55: bytes(1), 0x0C5A: bytes(1), 0x0C5B: bytes(3), 0x0C77: bytes(1), 0x0C79: bytes(1), 0x100A: bytes(4), 0x100B: bytes(2), 0x100D: bytes(2),
    0x203A: struct.pack("<H", 31), 0x203B: bytes([1]), 0x204B: bytes([0xEC, 20]), 0x204C: bytes(4), 0x2060: bytes(6),
    0x2002: struct.pack("<HB", 251, 8),
    0x2003: bytes([0xFF, 0, 0, 0, 0, 0, 0, 0]),
    0x2007: bytes([0]),
    0x200F: bytes([16]),
    0x2017: bytes(16),
    0x2018: bytes(range(8)),
    0x201C: bytes.fromhex("ffffffffff030000"),
    0x2023: struct.pack("<HH", 27, 328),
    0x202A: bytes([16]),
    0x202F: struct.pack("<HHHH", 251, 2120, 251, 2120),
}


def hci_reply(packet):
    opcode, length = struct.unpack("<HB", packet[:3])
    if opcode == 0x1004:
        page = packet[3] if length else 0
        features = {0: HCI[0x1003], 1: bytes([3]) + bytes(7)}.get(page, bytes(8))
        values = bytes([page, 1]) + features
    else:
        values = HCI.get(opcode, b"")
    body = struct.pack("<BHB", 1, opcode, 0) + values
    return opcode, bytes([0x0E, len(body)]) + body


MODES = {
    "adapter": [("1-1", BT, [BT, BT])],
    "mixed": [("1-1", (0, 0, 0), [(8, 6, 80)]), ("2-3", BT, [BT, BT]), ("2-10", (0xEF, 2, 1), [BT, (3, 0, 0)])],
    "empty": [],
    "hostile": [("1-1 --once -x", BT, [BT]), ('1-1" & calc', BT, [BT]), ("1-1.4", BT, [BT])],
}


class FakeRadio:
    """Answers commands. Data sent to it comes straight back, which the tests use."""

    def __init__(self, log=lambda text: None):
        self.log, self.sink, self.alive = log, None, True

    def send(self, packet):
        if packet[0] == relay.COMMAND:
            opcode, event = hci_reply(packet[1:])
            self.log(f"hci {opcode:04x} {'known' if opcode in HCI or opcode == 0x1004 else 'default'}")
            packet = bytes([relay.EVENT]) + event
        if self.sink:
            threading.Thread(target=self.sink, args=(packet,), daemon=True).start()

    def reset(self):
        self.sink = None


def serve(sock, devices, log, radio=FakeRadio):
    try:
        _, code, _ = struct.unpack(">HHI", relay.receive(sock, 8))
        listing = [(b, relay.describe(b, c, len(i)), b"".join(bytes([*x, 0]) for x in i)) for b, c, i in devices]
        if code == 0x8005:
            sock.sendall(struct.pack(">HHII", 0x0111, 5, 0, len(listing)) + b"".join(d + i for _, d, i in listing))
        elif code == 0x8003:
            wanted = relay.receive(sock, 32).rstrip(b"\0").decode()
            match = [d for b, d, _ in listing if b == wanted]
            sock.sendall(struct.pack(">HHI", 0x0111, 3, 0 if match else 1) + (match[0] if match else b""))
            if match:
                log("attached")
                radio = radio(log)
                relay.Session(sock, radio, log).run()
    except OSError:
        log("disconnected")
    finally:
        sock.close()


def main():
    options = argparse.ArgumentParser()
    options.add_argument("--port", type=int, default=3240)
    options.add_argument("--mode", choices=MODES, default="adapter")
    options.add_argument("--log")
    options.add_argument("--wakeup", action="store_true", help="say it can wake the computer, as most real adapters do")
    options.add_argument("--device", action="store_true", help="put a Bluetooth LE device in range (needs bumble)")
    options.add_argument("--seconds", type=int, default=600, help="exit by itself after this long")
    args = options.parse_args()

    def log(text):
        if args.log:
            with open(args.log, "a", encoding="utf-8") as f:
                f.write(f"{time.monotonic():.2f} {text}\n")

    threading.Thread(target=lambda: (time.sleep(args.seconds), os._exit(0)), daemon=True).start()
    if args.wakeup:
        relay.CONFIGURATION = relay.configuration(0xE0)
    radio = FakeRadio
    if args.device:
        from fake_device import Radio
        radio = lambda log: Radio(log, hci_reply)
    server = socket.create_server(("127.0.0.1", args.port))
    log("listening")
    while True:
        sock, _ = server.accept()
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        threading.Thread(target=serve, args=(sock, MODES[args.mode], log, radio), daemon=True).start()


if __name__ == "__main__":
    main()
