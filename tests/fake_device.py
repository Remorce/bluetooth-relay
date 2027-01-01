"""A virtual radio with a Bluetooth LE device in range of it, for tests that send real data.

The device is called "Relay Test". Write a number to it and it sends that many numbered
notifications back. Write "later" and it stays quiet for 8 seconds, then sends one.
Write anything else, then read, and it returns what you wrote.
Uses Google's Bumble (pip install bumble), which only the tests need.
"""
import asyncio
import struct
import threading

from bumble.controller import Controller
from bumble.core import AdvertisingData
from bumble.device import Device
from bumble.gatt import Characteristic, CharacteristicValue, Service
from bumble.hci import Address
from bumble.host import Host
from bumble.link import LocalLink
from bumble.transport.common import AsyncPipeSink

NAME = "Relay Test"
SERVICE = "7f8e0001-5b1c-4d0c-9e57-3f1f6a7d2b10"
CONTROL = "7f8e0002-5b1c-4d0c-9e57-3f1f6a7d2b10"
STREAM = "7f8e0003-5b1c-4d0c-9e57-3f1f6a7d2b10"
SIZE = 20
# Questions about what the adapter can do: classic features and buffers, and LE buffers, features, list size, states and lengths.
PLAIN = [struct.pack("<H", c) for c in (0x1003, 0x1005, 0x2002, 0x2003, 0x200F, 0x201C, 0x202F)]


class Radio:
    def __init__(self, log=lambda text: None, basic=None):
        self.basic = basic
        self.log, self.sink, self.alive = log, None, True
        self.loop = asyncio.new_event_loop()
        started = threading.Event()
        threading.Thread(target=self._run, args=(started,), daemon=True).start()
        started.wait(20)

    def _run(self, started):
        asyncio.set_event_loop(self.loop)
        self.loop.run_until_complete(self._start())
        started.set()
        self.loop.run_forever()

    async def _start(self):
        link = LocalLink()
        self.controller = Controller("adapter", host_sink=self, link=link, public_address="C0:FF:EE:00:00:01")
        self.controller.random_address = Address("C2:FF:EE:00:00:01")
        theirs = Controller("device", link=link, public_address="C0:FF:EE:00:00:02")
        self.device = Device(name=NAME, address=Address("F0:F1:F2:F3:F4:F5"), host=Host(theirs, AsyncPipeSink(theirs)))
        self.last = b""
        flags = Characteristic.READABLE | Characteristic.WRITEABLE
        control = Characteristic(CONTROL, Characteristic.Properties.READ | Characteristic.Properties.WRITE, flags,
                                 CharacteristicValue(read=lambda _: self.last, write=self._written))
        self.stream = Characteristic(STREAM, Characteristic.Properties.NOTIFY, Characteristic.READABLE, b"")
        self.device.add_services([Service(SERVICE, [control, self.stream])])
        self.device.advertising_data = bytes(AdvertisingData([(AdvertisingData.FLAGS, bytes([6])), (AdvertisingData.COMPLETE_LOCAL_NAME, NAME.encode())]))
        await self.device.power_on()
        await self.device.start_advertising(auto_restart=True)

    async def _drop(self, connection):
        try:
            await connection.disconnect()
        except Exception as e:
            self.log(f"radio error {e!r} while dropping the link")

    def _written(self, _, value):
        self.last = bytes(value)
        self.log(f"written {self.last!r}")
        if self.last.isdigit():
            asyncio.get_running_loop().create_task(self._send(int(self.last)))
        elif self.last == b"later":
            asyncio.get_running_loop().create_task(self._send(1, 8))

    async def _send(self, count, delay=0):
        await asyncio.sleep(delay)
        for n in range(count):
            await self.device.notify_subscribers(self.stream, n.to_bytes(4, "big").ljust(SIZE, b"."))
            await asyncio.sleep(0.01)

    # The adapter side, as the relay sees it
    def send(self, packet):
        self.log(f"hci {packet[2]:02x}{packet[1]:02x}" if packet[0] == 1 else f"to device {packet.hex()}")
        self.loop.call_soon_threadsafe(self._receive, packet)

    def _receive(self, packet):
        # Things real adapters do and Bumble 0.0.236 doesn't.
        command = packet[1:3] if packet[0] == 1 else b""
        if command == b"\x1d\x04":   # what version is the other device?
            self.on_packet(b"\x04\x0f\x04\x00\x01\x1d\x04")
            self.on_packet(b"\x04\x0c\x08\x00" + packet[4:6] + b"\x09\xff\xff\x00\x00")
            return
        if command == b"\x15\x20":   # which channels is this connection using?
            self.on_packet(b"\x04\x0e\x0b\x01\x15\x20\x00" + packet[4:6] + b"\xff\xff\xff\xff\x1f")
            return
        if command == b"\x03\x0c":   # a reset drops the link, which the device then notices
            for connection in list(self.device.connections.values()):
                self.loop.create_task(self._drop(connection))
        if command == b"\x04\x10":
            self.on_packet(b"\x04" + self.basic(packet[1:])[1])
            return
        own = {b"\x0d\x20": 16, b"\x43\x20": 5}.get(command)
        if own:   # its link only delivers data between random addresses
            packet = packet[:own] + b"\x01" + packet[own + 1:]
        try:
            self.controller.on_packet(packet)
            if command == b"\x0e\x20" and self.controller.pending_le_connection:   # give up connecting
                self.controller.pending_le_connection = None
                self.on_packet(b"\x04\x3e\x13\x01\x02" + bytes(17))
        except Exception as e:   # a virtual radio must not die on an unusual command
            self.log(f"radio error {e!r} for {packet[:8].hex()}")

    def on_packet(self, packet):
        packet = bytes(packet)
        # Windows won't use the abilities Bumble claims (no classic Bluetooth, for one), and it lacks some
        # commands that real adapters have. Answer those like the plain pretend adapter.
        if packet[:2] == b"\x04\x0e":
            plain = b"\x04" + self.basic(packet[4:6] + b"\0")[1]
            if packet[4:6] in PLAIN or packet[6] == 1:
                packet = plain
            elif packet[4:6] == b"\x02\x10":   # supported commands: both lists together
                packet = packet[:7] + bytes(a | b for a, b in zip(packet[7:], plain[7:]))
        elif packet[0] == 2 or packet[1] not in (0x0E, 0x0F, 0x13):
            self.log(f"from device {packet.hex()}")
        sink = self.sink
        if sink:
            sink(packet)

    def reset(self):
        self.sink = None
        self.send(b"\x01\x03\x0c\x00")
