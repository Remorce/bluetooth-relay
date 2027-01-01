"""Finds the device from fake_device.py through this computer's Bluetooth, and exchanges data with it.

Works on Windows and Linux (pip install bleak).   python ble_client.py [--adapter hci0]
"""
import asyncio
import statistics
import sys
import time

from bleak import BleakClient, BleakScanner
from bleak.exc import BleakError

NAME = "Relay Test"
CONTROL = "7f8e0002-5b1c-4d0c-9e57-3f1f6a7d2b10"
STREAM = "7f8e0003-5b1c-4d0c-9e57-3f1f6a7d2b10"
COUNT = 300


async def main():
    options = {"adapter": sys.argv[2]} if sys.argv[1:2] == ["--adapter"] else {}
    device = await BleakScanner.find_device_by_name(NAME, timeout=30, **options)
    if not device:
        sys.exit("FAIL the device wasn't found")
    print(f"found {device.name} {device.address}")
    client = await connect(device, options)
    try:
        await exchange(client)
    finally:
        await client.disconnect()


async def connect(device, options):
    """Windows can hand over its list of the device's features before it is complete, so try again then."""
    for attempt in range(1, 6):
        client = BleakClient(device, timeout=30, **options)
        try:
            await client.connect()
            if client.services.get_characteristic(CONTROL) and client.services.get_characteristic(STREAM):
                print(f"connected on try {attempt}")
                return client
            reason = "the feature list was incomplete"
        except (BleakError, OSError) as e:   # includes timeouts
            reason = repr(e)
        print(f"try {attempt}: {reason}")
        try:
            await client.disconnect()
        except (BleakError, OSError):
            pass
        await asyncio.sleep(2)
    sys.exit("FAIL couldn't connect")


async def exchange(client):
    times = []
    for n in range(30):
        start = time.perf_counter()
        text = f"hello {n}".encode()
        await client.write_gatt_char(CONTROL, text, response=True)
        if bytes(await client.read_gatt_char(CONTROL)) != text:
            sys.exit("FAIL the device returned something else")
        times.append((time.perf_counter() - start) * 500)   # a write and a read, so halve it
    print(f"30 writes and reads are right, {statistics.median(times):.1f} ms each way and back (slowest {max(times):.1f})")
    got = []
    await client.start_notify(STREAM, lambda _, data: got.append(int.from_bytes(data[:4], "big")))
    await client.write_gatt_char(CONTROL, str(COUNT).encode(), response=True)
    for _ in range(100):
        if len(got) >= COUNT:
            break
        await asyncio.sleep(0.2)
    if got != list(range(COUNT)):
        sys.exit(f"FAIL {len(got)} of {COUNT} notifications arrived, in order: {got == sorted(got)}")
    print(f"all {COUNT} notifications arrived in order")
    got.clear()
    await client.write_gatt_char(CONTROL, b"later", response=True)
    start = time.perf_counter()
    while not got and time.perf_counter() - start < 20:
        await asyncio.sleep(0.02)
    waited = time.perf_counter() - start
    if not got or waited > 9.5:
        sys.exit(f"FAIL a message after a quiet spell {'came late' if got else 'never came'} ({waited:.1f} s, should be 8)")
    print(f"a message after a quiet spell arrived on time ({waited:.1f} s, should be 8)")



asyncio.run(main())
print("OK")
