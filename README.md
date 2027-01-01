# Bluetooth Relay

Use one computer's Bluetooth from another over your home network.

It's for when a Bluetooth device is out of range of the computer that needs it. For example, a launch monitor in the shed with a laptop beside it, and the gaming PC in the house. The laptop shares its Bluetooth, and the gaming PC uses it as if the device were in the same room.

- One click to start and stop on each computer
- Turns the receiving computer's own Bluetooth off while it's in use, then back on
- Windows and Linux, in any combination
- Free and open source

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/window-dark.png">
  <img alt="The app on both computers: one sharing its Bluetooth, the other using it" src="docs/window-light.png">
</picture>

## Install

[Download the ZIP](https://github.com/Remorce/bluetooth-relay/archive/refs/heads/main.zip) and extract it on both computers.

**Windows 10 or 11:** open **Bluetooth Relay.cmd**.

**Linux:** open a terminal in the `linux` folder and run `python3 bluetooth-relay`.

Choose **Share its Bluetooth** on the computer near the device and **Use another computer's Bluetooth** on the other, then press **Install** on both. If the second one runs Windows, restart it afterwards.

## Use

1. On the computer near the device, press **Share Bluetooth**.
2. On the other computer, press **Use remote Bluetooth**.
3. Connect to your device from the second computer as usual.

When you're done, press **Switch back** on the second computer and **Stop sharing** on the first.

## Good to know

- Only share on a network you trust. There's no password or encryption, so any device on the network can connect to the shared adapter.
- The Windows driver for using remote Bluetooth has a [known bug](https://github.com/vadimgrn/usbip-win2/issues/209) that can crash Windows. The app runs it in a mode meant to avoid that, but save your work before connecting.
- The sharing computer can't use its Bluetooth adapter while it's shared.
- To share from Windows, the adapter has to connect through USB inside the computer. Most built-in ones do, and so do USB dongles. Linux can share any adapter it supports, but without voice audio, so headset microphones won't work.
- On Windows, keep the app open while sharing. On Linux, sharing carries on after you close the window.

## Linux without a screen

Everything also works from a terminal. This sets up a computer such as a Raspberry Pi to share whenever it's switched on:

```bash
sudo python3 bluetooth-relay install
sudo bluetooth-relay share
sudo bluetooth-relay boot on
```

Use `sudo bluetooth-relay use` to use another computer's Bluetooth and `sudo bluetooth-relay stop` to stop either one. `bluetooth-relay --help` lists the rest.

## If it doesn't connect

- **The other computer isn't found.** Check that both are on the same network, not a guest network. A VPN may need to allow local connections, and a Linux firewall needs to allow TCP port 3240.
- **The link drops.** Keep the sharing laptop's lid open. A wired connection is steadier than Wi-Fi.
- **Your own Bluetooth is still off.** Open the app and press **Switch back**.

## Uninstall

**Windows:** Settings > Apps > Installed apps. **Linux:** right-click the app menu icon and choose **Remove Bluetooth Relay**.

## How it works

Bluetooth Relay uses USB/IP, which carries a USB device over the network. On Windows, it downloads and sets up [usbipd-win](https://github.com/dorssel/usbipd-win) for sharing and [usbip-win2](https://github.com/vadimgrn/usbip-win2) for receiving. On Linux, it does the sharing itself and uses the kernel's built-in support for receiving.

## License

[MIT](LICENSE)
