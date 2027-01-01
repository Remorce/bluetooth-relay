"""Linux's half of cross.ps1: plugs in a pretend adapter, so this Linux has Bluetooth to share or swap."""
import os
import sys

from linux_real import DEVICE, fake, plug_in, relay

if not os.path.exists("/proc/sys/fs/binfmt_misc/WSLInterop") and "microsoft" not in os.uname().release.lower():
    sys.exit("Only for the WSL test.")
relay.load_vhci()
for module in ("bluetooth", "btusb"):
    print(relay.run("modprobe", module).stdout, end="")
process = fake(4240, *DEVICE)
_, adapter = plug_in(4240)
print(f"plugged in {adapter.label if adapter else 'nothing'}", flush=True)
process.wait()
