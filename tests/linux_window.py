"""Opens the real Linux window and presses its real buttons. Needs a display, such as: xvfb-run python3 linux_window.py

  linux_window.py [--pictures FOLDER]     what each button does; changes nothing on the computer
  linux_window.py --real use|share        the real thing, for linux_real.py
  linux_window.py --password              also installs and removes the program through the system's
                                          own permission check. Only runs on GitHub Actions.
"""
import argparse
import os
import subprocess
import sys
import tempfile
import time
from unittest import mock

from fake_adapter import relay

fails = 0


def check(name, ok):
    global fails
    print(("PASS " if ok else "FAIL ") + name, flush=True)
    fails += not ok


def settle(seconds=0.0, until=None, limit=10):
    """Lets the window run, for a time or until something is true."""
    end = time.monotonic() + (limit if until else seconds)
    while time.monotonic() < end:
        while relay.Gtk.events_pending():
            relay.Gtk.main_iteration_do(False)
        if until and until():
            return True
        time.sleep(0.005)
    return bool(until and until())


class Computer:
    """A made-up computer for the window to show and change."""

    def __init__(self):
        self.files, self.installed, self.shared, self.remote = {}, False, False, False
        self.own = [mock.Mock(device="1-7:1.0", label="hci0  Intel AX200", switched_on=True)]
        self.fail = self.decline = False
        self.asked = []

    def patches(self):
        return mock.patch.multiple(relay, installed=lambda: self.installed, sharing_active=lambda: self.shared, own_adapters=lambda: self.own,
                                   remote_adapter=lambda: self.remote or None, load=lambda p: dict(self.files.get(p, {})), save=self.files.__setitem__)

    def run(self, _, command, report):
        self.asked.append(command)
        report("Looking for the other computer...")
        time.sleep(0.7)
        if self.decline:
            raise relay.Declined
        if self.fail:
            raise relay.Problem("Simulated failure.")
        action = command[0]
        if action in ("install", "uninstall"):
            self.installed = action == "install"
        elif action == "share":
            self.shared = True
            self.files[relay.SHARING] = {"adapter": "hci0", "client": ""}
            report(relay.FIREWALL + " If the other computer can't connect, run: sudo ufw allow 3240")
        elif action == "use":
            off = self.files.get(relay.USING, {}).get("off", self.own)   # reconnecting keeps what was already off
            self.files[relay.USING] = {"off": off, "address": "192.168.1.30"}
            self.own, self.remote = [], True
        else:
            self.own = self.files.pop(relay.USING, {}).get("off", self.own)
            self.shared = self.remote = False


def picture(window, folder, name):
    settle(0.6)
    if os.environ.get("GDK_BACKEND") == "wayland":   # a whole screen, with the corners and shadow the desktop draws
        subprocess.run(["grim", os.path.join(folder, name + ".png")], check=True)
        return
    gdk_window = window.window.get_window()
    relay.Gdk.pixbuf_get_from_window(gdk_window, 0, 0, gdk_window.get_width(), gdk_window.get_height()).savev(os.path.join(folder, name + ".png"), "png", [], [])


def buttons():
    computer = Computer()
    with computer.patches(), mock.patch.object(relay.Administrator, "run", lambda *a: computer.run(*a)):
        w = relay.Window(palette=relay.LIGHT)
        w.refresh()
        w.window.show()
        settle(0.3)
        title, body = w.title.get_text, w.body.get_text
        check("first run asks what this computer should do", w.choice.get_mapped() and not w.main.get_mapped())
        w.roles["use"].clicked()
        check("receiving: setup screen", title() == "Install Bluetooth Relay" and w.main.get_mapped())
        check("the choice was saved", computer.files[w.settings_path]["role"] == "use")
        w.change.clicked()
        check("the choice can be changed", w.view["role"] == "share")
        w.change.clicked()
        computer.fail = True
        w.primary.clicked()
        settle(0.3)
        check("busy while working, button off", title() == "Setting up" and not w.primary.get_sensitive() and body() == "Looking for the other computer...")
        check("it can't be closed while working", w._closing())
        settle(until=lambda: not w.busy)
        check("a failure shows in the window", title() == "Setup didn't finish" and body() == "Simulated failure." and w.primary.get_sensitive())
        settle(2.5)
        check("and stays there", title() == "Setup didn't finish")
        computer.fail, computer.decline = False, True
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("cancelling the password changes nothing", title() == "Install Bluetooth Relay")
        computer.decline = False
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("installs", title() == "Ready to connect" and w.here.get_text() == "Own Bluetooth on")
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("connects", title() == "Using remote Bluetooth" and w.here.get_text() == "Own Bluetooth off" and computer.asked[-1] == ["use"])
        check("closing asks first", w._closing() and title() == "Close while still connected?")
        w.secondary.clicked()
        check("and can be called off", title() == "Using remote Bluetooth" and not w.secondary.get_mapped())
        computer.remote = False
        check("a lost link is noticed by itself", settle(until=lambda: title() == "Link lost") and w.secondary.get_label() == "Switch back")
        w.secondary.clicked()
        settle(until=lambda: not w.busy)
        check("switches back", title() == "Ready to connect" and computer.asked[-1] == ["stop"])
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        computer.remote = False
        settle(until=lambda: title() == "Link lost")
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("or reconnects", title() == "Using remote Bluetooth" and computer.asked[-1] == ["use"])
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        w.change.clicked()
        check("one adapter needs no picking", title() == "Ready to share" and not w.picker.get_mapped() and w.primary.get_sensitive())
        computer.own = [*computer.own, mock.Mock(device="usb2", label="hci1  Dongle")]
        check("a second adapter appears by itself", settle(until=lambda: w.picker.get_mapped()) and w.devices.get_active_id() is None and not w.primary.get_sensitive())
        width = w.window.get_size()[0]
        computer.own = [computer.own[0], mock.Mock(device="usb2", label="hci1  " + "A very long name " * 9)]
        settle(2.5)
        check("a long name doesn't stretch the window", w.window.get_size()[0] == width)
        w.devices.set_active(1)
        check("picking one allows sharing", w.primary.get_sensitive() and title() == "Ready to share")
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("shares the picked adapter", computer.asked[-1] == ["share", "--adapter", "usb2"] and title() == "Waiting for the other computer")
        check("the firewall is mentioned", "sudo ufw allow" in body())
        computer.files[relay.SHARING] = {"adapter": "hci1", "client": "192.168.1.20"}
        check("the other computer shows up by itself", settle(until=lambda: title() == "Sharing Bluetooth") and w.there.get_text() == "192.168.1.20")
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("stops sharing", title() == "Ready to share" and not computer.shared)
        w.ask_removal()
        check("removal asks first", title() == "Remove Bluetooth Relay?" and w.secondary.get_label() == "Cancel")
        w.primary.clicked()
        settle(until=lambda: not w.busy)
        check("removes", title() == "Bluetooth Relay was removed" and not computer.installed)
        gone = []
        w.window.connect("destroy", gone.append)
        w.primary.clicked()
        settle(0.2)
        check("closes", bool(gone))


def pictures(folder):
    os.makedirs(folder, exist_ok=True)
    relay.Gtk.Settings.get_default().props.gtk_font_name = "Inter 11"   # close to what GNOME uses
    screen = relay.Gdk.Screen.get_default()
    if os.environ.get("GDK_BACKEND") != "wayland":
        relay.Gdk.Display.get_default().get_default_seat().get_pointer().warp(screen, 0, 0)
    long = ("This Linux kernel is missing the vhci-hcd module, which receiving needs. On Ubuntu 24.04 and older, try: sudo apt install linux-modules-extra-6.8.0-51-generic"
            "\nThis computer's own Bluetooth is back on.")
    for theme, palette in (("light", relay.LIGHT), ("dark", relay.DARK)):
        def shot(name, role, change=None, then=None):
            computer = Computer()
            computer.installed = True
            if change:
                change(computer)
            with computer.patches():
                w = relay.Window(palette=palette)
                w.settings = {"role": role}
                w.refresh()
                if then:
                    then(w)
                w.window.show()
                picture(w, folder, f"{theme}-{name}")
                w.close()
                settle(0.05)

        def using(c, remote=True):
            c.files[relay.USING], c.own, c.remote = {"off": [1]}, [], remote

        def sharing(c, client):
            c.shared, c.files[relay.SHARING] = True, {"adapter": "hci0", "client": client}

        def busy(w):
            w._run(["use"])
            w._say("Looking for the other computer...")

        def failed(w):
            w.problem = ("Couldn't connect", long)
            w.refresh()

        shot("01-choice", None)
        shot("02-setup", "use", lambda c: setattr(c, "installed", False))
        shot("03-ready", "use")
        with mock.patch.object(relay.Administrator, "run", lambda *a: time.sleep(1.5)):
            shot("04-busy", "use", then=busy)
        shot("05-using", "use", using)
        shot("06-lost", "use", lambda c: using(c, False))
        shot("07-failed", "use", then=failed)
        shot("08-pick", "share", lambda c: c.own.append(mock.Mock(device="usb2", label="hci1  A dongle with quite a long name that goes on and on and on")), lambda w: w.devices.set_active(1))
        shot("09-waiting", "share", lambda c: sharing(c, ""))
        shot("10-sharing", "share", lambda c: sharing(c, "192.168.1.20"))
        shot("11-closing", "use", using, lambda w: w._closing())
        shot("12-remove", "use", then=lambda w: w.ask_removal())
    print(f"pictures: {len(os.listdir(folder))}")


def real(role):
    """The real program and the real kernel. linux_real.py has set up the adapters. Runs as root, so no password."""
    if not os.environ.get("GITHUB_ACTIONS"):
        sys.exit("This takes over the computer's Bluetooth. It only runs on GitHub Actions.")
    w = relay.Window(palette=relay.LIGHT)
    w.settings = {"role": role}
    w.refresh()
    w.window.show()
    title = w.title.get_text

    def press(button):
        said = []
        button.clicked()
        settle(until=lambda: said.append(w.body.get_text()) or not w.busy, limit=100)
        print(f"     {' | '.join(dict.fromkeys(said))}\n     {title()}: {w.here.get_text()}, {w.there.get_text()}", flush=True)

    def adapters():
        return [a.name for a in relay.own_adapters()], bool(relay.remote_adapter())

    if role == "use":
        press(w.primary)
        check("window: uses the other adapter", title() == "Using remote Bluetooth" and w.here.get_text() == "Own Bluetooth off" and adapters() == ([], True))
        press(w.primary)
        check("window: switches back", title() == "Ready to connect" and len(adapters()[0]) == 1 and not adapters()[1])
    else:
        press(w.primary)
        check("window: shares", title() == "Waiting for the other computer" and relay.shared_by("127.0.0.1") == ["1-1"])
        press(w.primary)
        check("window: stops sharing", title() == "Ready to share" and relay.shared_by("127.0.0.1") is None)
    w.close()


def password():
    """The real program, the real permission check and the real folders, started as an ordinary user."""
    if not os.environ.get("GITHUB_ACTIONS") or os.geteuid() == 0:
        sys.exit("This installs the program. It only runs on GitHub Actions, as an ordinary user.")
    rules = {"/etc/polkit-1/rules.d/10-test.rules": 'polkit.addRule(function(a, s) { if (a.id == "%s") return polkit.Result.YES; });\n',
             "/etc/polkit-1/localauthority/50-local.d/test.pkla": "[test]\nIdentity=unix-user:*\nAction=%s\nResultAny=yes\nResultInactive=yes\nResultActive=yes\n"}   # Ubuntu 22.04
    subprocess.run(["sudo", "rm", "-f", *rules])
    w = relay.Window(palette=relay.LIGHT)
    w.settings = {"role": "share"}
    w.refresh()
    w.window.show()
    title, body = w.title.get_text, w.body.get_text

    def press(button, limit=60):
        button.clicked()
        settle(until=lambda: not w.busy, limit=limit)
        print(f"     {title()}: {body()}", flush=True)

    check("it starts at setup", title() == "Install Bluetooth Relay")
    press(w.primary)
    check("without permission it explains", title() == "Setup didn't finish" and "password" in body() and not os.path.exists(relay.PROGRAM))

    def allow(action):
        for path, text in rules.items():
            subprocess.run(["sudo", "mkdir", "-p", os.path.dirname(path)], check=True)
            subprocess.run(["sudo", "tee", path], input=(text % action).encode(), stdout=subprocess.DEVNULL, check=True)
        time.sleep(2)

    allow("org.freedesktop.policykit.exec")
    press(w.primary)
    check("with permission it installs", relay.installed() and all(os.path.exists(p) for p in (relay.MENU_ENTRY, relay.MENU_ICON, relay.PASSWORD_PROMPT)))
    check("the app menu entry is valid", subprocess.run(["desktop-file-validate", relay.MENU_ENTRY]).returncode == 0)
    w.administrator.close()
    allow("io.github.Remorce.BluetoothRelay.manage")
    settle(0.5)
    process = relay.Administrator()
    lines = []
    process.run(["stop"], lines.append)
    check("the installed program asks with its own message", lines == ["Nothing to stop."] and process.process.args[:2] == ["pkexec", relay.PROGRAM])
    first = process.process.pid
    process.run(["stop"], lines.append)
    check("one password covers several actions", process.process.pid == first)
    process.close()
    check("the part with administrator rights ends with the window", process.process.wait(10) == 0)

    w.refresh()
    print(f"     {title()}: {body()}")
    second = subprocess.Popen([relay.PROGRAM], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)   # as the app menu would, near enough
    time.sleep(4)
    third = subprocess.run([relay.PROGRAM, "window", "--remove"], timeout=20)
    check("it opens by its own name, and a second launch hands over to the first", second.poll() is None and third.returncode == 0)
    second.terminate()
    print("     " + second.communicate()[0].decode().strip().replace("\n", "\n     "))

    w.administrator = relay.Administrator()
    w.ask_removal()
    press(w.primary)
    check("removes everything", title() == "Bluetooth Relay was removed" and not any(os.path.exists(p) for p in (relay.PROGRAM, relay.UNIT, relay.MENU_ENTRY, relay.MENU_ICON, relay.PASSWORD_PROMPT)))
    w.close()
    subprocess.run(["sudo", "rm", "-f", *rules])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--pictures")
    parser.add_argument("--real", choices=["use", "share"])
    parser.add_argument("--password", action="store_true")
    options = parser.parse_args()
    os.environ["XDG_CONFIG_HOME"] = tempfile.mkdtemp()
    relay.load_toolkit()
    if options.password:
        password()
    elif options.real:
        real(options.real)
    elif options.pictures:
        pictures(options.pictures)
    else:
        buttons()
    print(f"failures: {fails}")
    sys.exit(bool(fails))
