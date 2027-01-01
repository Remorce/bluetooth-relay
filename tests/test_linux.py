"""Tests for linux/bluetooth-relay that need no Bluetooth, no Linux and no administrator rights."""
import io
import socket
import struct
import sys
import threading
import time
import unittest
from unittest import mock

from fake_adapter import FakeRadio, MODES, relay, serve


class Client:
    """The other computer, as far as the USB/IP conversation goes."""

    def __init__(self, port):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.seq = 0

    def attach(self, bus_id=b"1-1"):
        self.sock.sendall(struct.pack(">HHI", 0x0111, 0x8003, 0) + bus_id.ljust(32, b"\0"))
        status = struct.unpack(">HHI", relay.receive(self.sock, 8))[2]
        if status == 0:
            relay.receive(self.sock, 312)
        return status

    def submit(self, endpoint, incoming, size=0, data=b"", setup=bytes(8), frames=()):
        self.seq += 1
        size = len(data) or size
        iso = b"".join(struct.pack(">IIII", *f) for f in frames)
        self.sock.sendall(struct.pack(">IIIIIIiiii", 1, self.seq, 0, incoming, endpoint, 0, size, 0, len(frames), 0) + setup + data + iso)
        return self.seq

    def unlink(self, target):
        self.seq += 1
        self.sock.sendall(struct.pack(">IIIIII24x", 2, self.seq, 0, 0, 0, target))
        return self.seq

    def result(self, data=True):
        head = struct.unpack(">IIIIIiiiii8x", relay.receive(self.sock, 48))
        return head[0], head[1], head[5], head[6], relay.receive(self.sock, head[6]) if data and head[0] == 3 and head[6] > 0 else b"", head[8]

    def descriptor(self, kind, index=0, size=255):
        self.submit(0, 1, size, setup=struct.pack("<BBHHH", 0x80, 6, kind << 8 | index, 0, size))
        return self.result()


class Sharing(unittest.TestCase):
    def setUp(self):
        self.server = relay.Server()
        self.server.radio = FakeRadio()
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.peer = None
        threading.Thread(target=self.accept, daemon=True).start()
        self.addCleanup(self.listener.close)

    def accept(self):
        while True:
            try:
                sock, peer = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self.server.handle, args=(sock, self.peer or peer[0]), daemon=True).start()

    def connect(self, peer=None):
        self.peer = peer
        client = Client(self.port)
        self.addCleanup(client.sock.close)
        return client

    def test_listing(self):
        with mock.patch.object(relay, "PORT", self.port):
            self.assertEqual(relay.shared_by("127.0.0.1"), ["1-1"])
            self.server.radio.alive = False
            self.assertEqual(relay.shared_by("127.0.0.1"), [])

    def test_wrong_name_is_refused(self):
        self.assertEqual(self.connect().attach(b"9-9"), 4)

    def test_descriptors(self):
        c = self.connect()
        self.assertEqual(c.attach(), 0)
        self.assertEqual(c.descriptor(1)[4], relay.DEVICE)
        self.assertEqual(c.descriptor(1, size=8)[4], relay.DEVICE[:8])
        configuration = c.descriptor(2)[4]
        self.assertEqual(struct.unpack("<H", configuration[2:4])[0], len(configuration))
        self.assertEqual(c.descriptor(3, 1)[4][2:].decode("utf-16-le"), "Bluetooth Relay")
        self.assertEqual(c.descriptor(3, 0xEE)[2], relay.STALL)

    def test_commands_and_events(self):
        c = self.connect()
        c.attach()
        read = c.submit(1, 1, 16)
        c.submit(0, 0, data=b"\x09\x10\x00", setup=struct.pack("<BBHHH", 0x20, 0, 0, 0, 3))
        results = {r[1]: r for r in (c.result(False), )}
        first = next(iter(results.values()))
        self.assertEqual((first[1], first[2], first[3]), (read + 1, 0, 3))
        event = c.result()
        self.assertEqual(event[1], read)
        self.assertEqual(event[4][:6], bytes([0x0E, 10, 1, 0x09, 0x10, 0]))

    def test_long_events_are_split_and_never_merged(self):
        c = self.connect()
        c.attach()
        for opcode in (b"\x14\x0c\x00", b"\x09\x10\x00"):   # a 252-byte answer, then a short one
            c.submit(0, 0, data=opcode, setup=struct.pack("<BBHHH", 0x20, 0, 0, 0, 3))
            c.result(False)
            time.sleep(0.1)
        got = b""
        while len(got) < 254:
            c.submit(1, 1, 100)
            got += c.result()[4]
        self.assertEqual(len(got), 254)
        c.submit(1, 1, 100)
        self.assertEqual(c.result()[4][3:5], b"\x09\x10")

    def test_data_both_ways(self):
        c = self.connect()
        c.attach()
        data = bytes(range(200)) * 4
        write = c.submit(2, 0, data=data)
        self.assertEqual(c.result(False)[1:4], (write, 0, len(data)))
        read = c.submit(2, 1, 1028)
        self.assertEqual(c.result()[1:5], (read, 0, len(data), data))

    def test_cancelling_a_read(self):
        c = self.connect()
        c.attach()
        read = c.submit(2, 1, 64)
        cancel = c.unlink(read)
        self.assertEqual(c.result(False)[:3], (4, cancel, relay.UNLINKED))
        cancel = c.unlink(read)
        self.assertEqual(c.result(False)[:3], (4, cancel, 0))

    def test_voice_is_accepted_and_dropped(self):
        c = self.connect()
        c.attach()
        c.submit(3, 0, data=bytes(18), frames=[(0, 9, 0, 0), (9, 9, 0, 0)])
        result = c.result(False)
        self.assertEqual((result[2], result[3], result[5]), (0, 18, 2))
        frames = struct.unpack(">8I", relay.receive(c.sock, 32))
        self.assertEqual(frames, (0, 9, 9, 0, 9, 9, 9, 0))

    @unittest.skipIf(sys.platform == "win32", "Windows doesn't interrupt a read when another thread closes the socket")
    def test_one_computer_at_a_time(self):
        first = self.connect("192.168.1.5")
        self.assertEqual(first.attach(), 0)
        self.assertEqual(self.connect("192.168.1.6").attach(), 2)
        self.assertEqual(self.connect("192.168.1.5").attach(), 0)   # its old link had dropped
        with self.assertRaises(ConnectionError):
            relay.receive(first.sock, 1)

    def test_free_again_after_leaving(self):
        first = self.connect("192.168.1.5")
        first.attach()
        first.sock.close()
        self.assertTrue(relay.wait_until(lambda: self.server.client is None, 5))
        self.assertEqual(self.connect("192.168.1.6").attach(), 0)

    def test_who_may_connect(self):
        self.assertTrue(self.server.allowed("192.168.1.5"))
        self.assertTrue(self.server.allowed("10.1.2.3"))
        self.assertFalse(self.server.allowed("8.8.8.8"))
        self.server.only = "192.168.1.5"
        self.assertTrue(self.server.allowed("192.168.1.5"))
        self.assertFalse(self.server.allowed("192.168.1.6"))

    def test_nonsense_ends_the_session(self):
        c = self.connect()
        c.attach()
        c.sock.sendall(b"\xff" * 48)
        with self.assertRaises(ConnectionError):
            relay.receive(c.sock, 1)
        self.assertTrue(relay.wait_until(lambda: self.server.client is None, 5))


class Receiving(unittest.TestCase):
    def shared_by(self, mode):
        listener = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(listener.close)
        threading.Thread(target=lambda: serve(listener.accept()[0], MODES[mode], lambda t: None), daemon=True).start()
        with mock.patch.object(relay, "PORT", listener.getsockname()[1]):
            return relay.shared_by("127.0.0.1")

    def test_only_bluetooth_is_listed(self):
        self.assertEqual(self.shared_by("mixed"), ["2-3", "2-10"])
        self.assertEqual(self.shared_by("empty"), [])

    def test_malformed_names_are_ignored(self):
        self.assertEqual(self.shared_by("hostile"), ["1-1.4"])

    def test_nothing_there(self):
        with socket.create_server(("127.0.0.1", 0)) as s:
            port = s.getsockname()[1]
        with mock.patch.object(relay, "PORT", port):
            self.assertIsNone(relay.shared_by("127.0.0.1"))

    def test_finding(self):
        answers = {"192.168.1.7": [], "192.168.1.9": ["1-1"]}
        with mock.patch.object(relay, "home_networks", lambda: ["192.168.1.2"]), mock.patch.object(relay, "shared_by", answers.get):
            self.assertEqual(relay.find_sharer(None), "192.168.1.9")
            self.assertEqual(relay.find_sharer("192.168.1.7"), "192.168.1.9")
            del answers["192.168.1.9"]
            with self.assertRaisesRegex(relay.Problem, "192.168.1.7 was found, but"):
                relay.find_sharer(None)
            answers.clear()
            with self.assertRaisesRegex(relay.Problem, "wasn't found"):
                relay.find_sharer(None)

    def test_virtual_ports(self):
        text = "hub port sta spd dev      sockfd local_busid\nhs  0000 006 002 00010001 000003 3-1\nhs  0001 004 000 00000000 000000 0-0\nss  0008 004 000 00000000 000000 0-0"
        with mock.patch.object(relay, "read", lambda *a: text), mock.patch.object(relay, "load", lambda p: {"port": 0}):
            self.assertEqual(relay.vhci_ports()[1], (1, "hs", True, "0-0"))
            self.assertEqual(relay.attached_device(), "3-1")


class Readiness(unittest.TestCase):
    def ask(self, *replies):
        sock = mock.MagicMock()
        sock.__enter__.return_value.recv.side_effect = replies
        with mock.patch.object(relay, "bluetooth_socket", return_value=sock):
            return relay.started_adapters()

    def test_started_adapters(self):
        other = struct.pack("<HHHHB", 9, 0, 3, 99, 0)   # an unrelated announcement first
        self.assertEqual(self.ask(other, struct.pack("<HHHHBHHH", 1, 0xFFFF, 9, 3, 0, 2, 0, 3)), [0, 3])
        self.assertEqual(self.ask(struct.pack("<HHHHBH", 1, 0xFFFF, 5, 3, 0, 0)), [])
        self.assertEqual(self.ask(struct.pack("<HHHHB", 2, 0xFFFF, 3, 3, 1)), [])
        self.assertEqual(self.ask(OSError()), [])


class WindowWords(unittest.TestCase):
    """What the window shows for each state of the computer."""

    def status(self, role, using=None, sharing=None, own=("on",), remote=False, ready=True):
        files = {relay.USING: using or {}, relay.SHARING: sharing or {}}
        adapters = [mock.Mock(switched_on=o == "on") for o in own]
        with mock.patch.multiple(relay, load=files.get, own_adapters=lambda: adapters, remote_adapter=lambda: remote or None,
                                 sharing_active=lambda: sharing is not None, installed=lambda: ready):
            return relay.window_status(role)

    def view(self, *args, adapters=1, chosen=True, note="", **kwargs):
        return relay.window_view(self.status(*args, **kwargs), adapters, chosen, note)

    def check(self, view, **expected):
        self.assertEqual({k: view[k] for k in expected}, expected)

    def test_setup(self):
        self.check(self.view("use", ready=False), title="Install Bluetooth Relay", do="install", here="Not set up")

    def test_receiving(self):
        self.check(self.view("use"), title="Ready to connect", do="use", here="Own Bluetooth on", there="Not connected", link="off")
        self.check(self.view("use", own=["off"]), here="Own Bluetooth off")
        self.check(self.view("use", own=[]), here="No Bluetooth of its own", body="Start sharing on the other computer first.")
        self.check(self.view("use", using={"off": [1]}, own=[], remote=True), title="Using remote Bluetooth", primary="Switch back", do="stop", here="Own Bluetooth off", there="Connected", link="on")
        self.check(self.view("use", using={"off": []}, own=[], remote=True), primary="Disconnect", here="No Bluetooth of its own")
        self.check(self.view("use", using={"off": [1]}, own=[]), title="Link lost", do="use", instead="stop", secondary="Switch back")

    def test_sharing(self):
        self.check(self.view("share"), title="Ready to share", do="share", here="Bluetooth not shared")
        self.check(self.view("share", own=[], adapters=0), title="No Bluetooth adapter found", do="check", here="No adapter")
        self.check(self.view("share", adapters=2, chosen=False), title="Choose an adapter")
        self.check(self.view("share", sharing={"adapter": "hci0"}), title="Waiting for the other computer", do="stop", link="busy", here="Bluetooth shared")
        self.check(self.view("share", sharing={"adapter": "hci0", "client": "10.0.0.9"}), title="Sharing Bluetooth", link="on", there="10.0.0.9")
        self.check(self.view("share", sharing={"problem": "Gone."}), title="Sharing is interrupted", body="Gone.", problem=True, do="stop", link="off")
        self.assertIn("ufw", self.view("share", sharing={"adapter": "hci0"}, note="The ufw firewall is on.")["body"])

    def test_the_real_state_wins(self):
        self.assertEqual(self.status("use", sharing={"adapter": "hci0"})["role"], "share")
        self.assertEqual(self.status("share", using={"off": []})["role"], "use")
        self.assertEqual(self.status(None, sharing={"adapter": "hci0"}, ready=False)["mode"], "On")

    def test_versions(self):
        mine = relay.read(relay.__file__)
        for text, expected in (("", False), (mine, True), (mine.replace("\n", "\r\n"), False), ('VERSION = "0.2.0"', False), ('VERSION = "99.0.0"', True)):
            with mock.patch.object(relay, "read", lambda p, text=text: text if p == relay.PROGRAM else mine):
                self.assertEqual(relay.installed(), expected)


class AdministratorRights(unittest.TestCase):
    def start(self, code):
        process = mock.Mock(**{"stdout.readline.return_value": "", "wait.return_value": code})
        with mock.patch.object(relay.subprocess, "Popen", return_value=process), mock.patch.object(relay.shutil, "which", return_value="x"), \
                mock.patch.object(relay, "installed", return_value=True), mock.patch.object(relay.os, "geteuid", return_value=1000, create=True):
            relay.Administrator().run(["stop"], print)

    def test_cancelled_and_refused(self):
        self.assertRaises(relay.Declined, self.start, 126)
        self.assertRaises(relay.Problem, self.start, 127)


class CommandLine(unittest.TestCase):
    def test_problems_are_plain_text(self):
        with mock.patch.object(relay, "stop", mock.Mock(side_effect=relay.Problem("No."))), mock.patch("sys.argv", ["x", "stop"]), mock.patch("sys.stderr", io.StringIO()) as err:
            self.assertEqual(relay.main(), 1)
        self.assertEqual(err.getvalue(), "No.\n")


if __name__ == "__main__":
    unittest.main()
