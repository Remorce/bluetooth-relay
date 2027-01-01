"""Runs the Linux program against the real kernel, with pretend adapters. Run as root.

It takes over the computer's Bluetooth, so it only runs on a throwaway GitHub runner.
"""
import importlib.util
import os
import subprocess
import sys
import time

from fake_adapter import PROGRAM, relay

HERE = os.path.dirname(os.path.abspath(__file__))
fails = 0
DEVICE = ["--device"] if importlib.util.find_spec("bumble") else []


def check(name, ok):
    global fails
    print(("PASS " if ok else "FAIL ") + name, flush=True)
    fails += not ok


def command(*args, program=relay.PROGRAM):
    r = subprocess.run([sys.executable, program, *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, timeout=120)
    print("".join(f"     > {l}\n" for l in [" ".join(args), *r.stdout.splitlines()]), end="", flush=True)
    return r.returncode == 0, r.stdout


def fake(port, *options):
    p = subprocess.Popen([sys.executable, os.path.join(HERE, "fake_adapter.py"), "--port", str(port), "--log", f"/tmp/fake-{port}.log", "--seconds", "1500", *options])
    relay.PORT = port
    relay.wait_until(lambda: relay.shared_by("127.0.0.1"), 10)
    return p


def plug_in(port):
    """Attaches an adapter without the program knowing, as if it were plugged in."""
    relay.PORT = port
    before = {a.name for a in relay.all_adapters()}
    number = relay.attach("127.0.0.1", "1-1")
    found = relay.wait_until(lambda: next((a for a in relay.all_adapters() if a.name not in before and a.ready()), None), 30)
    return number, found


def try_device(turn, adapter):
    client = subprocess.run([sys.executable, os.path.join(HERE, "ble_client.py"), "--adapter", adapter], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, timeout=120)
    print("     " + client.stdout.strip().replace("\n", "\n     "))
    check(f"round {turn}: a Bluetooth LE device works through it", client.returncode == 0)


def try_window(role):
    global fails
    r = subprocess.run(["xvfb-run", "-a", "/usr/bin/python3", "-B", os.path.join(HERE, "linux_window.py"), "--real", role], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True, timeout=240)
    print("".join(l + "\n" for l in r.stdout.splitlines() if l.startswith(("PASS", "FAIL", "     ")) or r.returncode), end="", flush=True)
    fails += r.returncode


def names():
    return [a.name for a in relay.all_adapters()]


def main():
    if not os.environ.get("GITHUB_ACTIONS"):
        sys.exit("This takes over the computer's Bluetooth. It only runs on GitHub Actions.")
    print(subprocess.getoutput("uname -r; . /etc/os-release; echo $PRETTY_NAME; python3 --version"))
    relay.load_vhci()
    for module in ("bluetooth", "btusb"):
        print(relay.run("modprobe", module).stdout, end="")
    if not os.path.isdir("/sys/class/bluetooth"):
        print("::warning::Skipped: this machine's kernel has no Bluetooth support. The same test also runs in the 'Linux and Windows together' job.")
        return
    own_fake, other = fake(4240, *DEVICE), None
    try:
        _, own = plug_in(4240)
        check("Linux starts its Bluetooth driver on the pretend adapter", bool(own))
        if not own:
            print(subprocess.getoutput("dmesg | grep -iE 'bluetooth|hci[0-9]' | tail -40; tail -40 /tmp/fake-4240.log"))
            return
        with open(PROGRAM, "rb") as f:   # as if it had been copied from a Windows computer
            windows_copy = f.read().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        with open("/tmp/windows-copy", "wb") as f:
            f.write(windows_copy)
        ok, _ = command("install", program="/tmp/windows-copy")
        check("runs by its own name", subprocess.run([relay.PROGRAM, "--version"]).returncode == 0)
        check("installs", ok and os.access(relay.PROGRAM, os.X_OK))

        print("--- receiving")
        other = fake(3240, "--wakeup", *DEVICE)
        for turn in (1, 2):
            ok, out = command("use", "127.0.0.1")
            remote = relay.remote_adapter()
            check(f"round {turn}: uses the other adapter", ok and remote and remote.ready())
            check(f"round {turn}: its own is off", ok and names() == [remote.name])
            if DEVICE and remote:
                try_device(turn, remote.name)
            check("status says so", "Using the Bluetooth of 127.0.0.1" in command("status")[1])
            check("sharing is refused meanwhile", not command("share")[0])
            ok, _ = command("stop")
            check(f"round {turn}: its own is back", ok and relay.wait_until(lambda: len(relay.own_adapters()) == 1 and relay.own_adapters()[0].ready(), 15) and not relay.load(relay.USING))
        command("use", "127.0.0.1")
        other.kill(); other.wait()
        check("a lost link is noticed", bool(relay.wait_until(lambda: not relay.remote_adapter(), 40)) and "link was lost" in command("status")[1])
        other = fake(3240)
        check("and can be picked up again", command("use", "127.0.0.1")[0] and command("stop")[0] and bool(relay.wait_until(relay.own_adapters, 10)))
        try_window("use")
        other.kill(); other.wait()
        try_window("share")
        ok, out = command("use", "127.0.0.1")
        check("nothing there: its own Bluetooth is left alone", not ok and "Nothing is sharing" in out and len(relay.own_adapters()) == 1)

        print("--- sharing")
        relay.wait_until(lambda: relay.own_adapters()[0].ready(), 15)
        relay.PORT = 3240
        ok, out = command("share")
        if not ok:
            check("shares", False)
            return
        check("shares", ok and relay.shared_by("127.0.0.1") == ["1-1"])
        for turn in (1, 2):
            port, shared = plug_in(3240)
            check(f"round {turn}: another computer can start the shared adapter", bool(shared))
            check("status shows who is using it", "In use by 127.0.0.1" in command("status")[1])
            print("     " + subprocess.getoutput(f"hciconfig {shared.name if shared else ''} 2>&1 | head -3").replace("\n", "\n     "))
            if DEVICE and shared:
                try_device(turn, shared.name)
            relay.detach(port)
            if shared:   # the next one may get the same name, so let this one go first
                check(f"round {turn}: it unplugs", bool(relay.wait_until(lambda: shared.name not in names(), 15)))
            check(f"round {turn}: free again after it leaves", bool(relay.wait_until(lambda: not relay.load(relay.SHARING).get("client"), 15)))
        print("--- crash")
        subprocess.run(["systemctl", "kill", "-s", "KILL", "bluetooth-relay"])
        check("the service recovers by itself", bool(relay.wait_until(lambda: relay.sharing_active() and relay.shared_by("127.0.0.1"), 20)))
        ok, _ = command("stop")
        check("stops, and Linux has its adapter back", ok and bool(relay.wait_until(lambda: relay.own_adapters()[0].ready(), 15)) and relay.shared_by("127.0.0.1") is None)
        command("boot", "on")
        check("can start with the computer", relay.run("systemctl", "is-enabled", "bluetooth-relay").stdout.strip() == "enabled")
        command("share")
        ok, _ = command("uninstall")
        check("uninstalls and leaves nothing", ok and not any(os.path.exists(p) for p in (relay.PROGRAM, relay.UNIT, relay.CONFIG, relay.MENU_ENTRY, relay.MENU_ICON, relay.PASSWORD_PROMPT, relay.SHARING, relay.USING)) and not relay.sharing_active())
    finally:
        for p in (own_fake, other):
            if p:
                p.kill()
        if fails:
            print(subprocess.getoutput("dmesg | grep -vE 'audit|apparmor' | tail -60; journalctl -u bluetooth-relay --no-pager | tail -40; for f in /tmp/fake-*.log; do echo == $f; tail -70 $f | cut -c1-160; done"))


if __name__ == "__main__":
    main()
    print(f"failures: {fails}")
    sys.exit(bool(fails))
