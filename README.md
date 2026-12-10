# usbtablet.koplugin: use your Kindle as a USB touchpad, drawing tablet or pen

A [KOReader](https://github.com/koreader/koreader) plugin and a small helper that turn a **jailbroken Kindle** into a **USB touchpad, drawing tablet or pen** for your PC. Tap once on the Kindle, plug in the cable, and Windows sees a standard USB device. **No driver or app is needed on the computer.**

> **Experimental. Read the warnings first.** This swaps the Kindle's USB gadget at runtime. It has been tried on exactly one device. A mistake can reboot your Kindle.

## Features

- **One-tap start** from the Kindle menu. No terminal or PC commands.
- **Pen mode:** Windows sees a pen (Windows Ink), so you can draw and handwrite. No pressure sensitivity.
- **Mousepad mode:** slide to move the cursor, like a laptop touchpad.
- **Tablet mode:** the Kindle's screen maps to your whole PC screen.
- **Mousepad speed** setting (0.5x to 3x) in the menu. The Kindle adds no acceleration of its own; your PC's pointer settings apply.
- **Tap to click**, double tap to double-click, tap-then-slide to drag.
- **Charge limit** (USB only, on by default): while a session runs, charging pauses at 80% and resumes at 40%, so a Kindle left plugged in doesn't sit full.
- On-screen **EXIT** bar. Unplugging or pressing the power button also exits and restores normal USB.
- Nothing starts at boot and nothing is installed into the system. A reboot returns the Kindle to stock USB.

## Tested on

| | |
|---|---|
| Device | Kindle Paperwhite Signature Edition (11th gen, 2021) |
| Firmware | 5.19.2 |
| Kernel | 4.9.77-lab126 |
| KOReader | v2026.07.1 (kindlehf) |
| Host | Windows 11 |

Verified on hardware: one-tap start, Pen mode, USB detection, cursor control from real touches in Mousepad and Tablet modes, tap to click in Mousepad mode, the charge limit pausing at 80% over USB, a session lasting past 10 minutes, and automatic restore on unplug and on the power button.

**Not yet verified on hardware:** the Mousepad speed setting, charging resuming at 40%, and tap to click in Tablet mode (tested on a PC only). macOS and Linux hosts are untested.

Other Kindle models will probably need changes: the scripts expect the `mtu3` USB controller, a stock `usb_f_fs.ko` module, the stock `g_mass_storage` gadget and a 1236x1648 touch panel.

## Warnings

- You need a jailbroken Kindle with KOReader. Use at your own risk.
- Keep the **cable unplugged** until the Kindle asks you to plug it in.
- Keep the battery **at 40% or more**.
- Never `rmmod usb_f_fs` after a session. Reboot instead.
- If the Kindle misbehaves, hold the power button for about 40 seconds. A reboot restores stock USB.

## Install

1. Download `usbtablet.koplugin.zip` from the [latest release](../../releases/latest) and unzip it.
2. Copy the whole `usbtablet.koplugin` folder, including `helper/`, to `koreader/plugins/` on the Kindle.
3. Restart KOReader.

## Use

1. With the cable **unplugged**, open **Tools → USB tablet mode** and tap **Start: Mousepad**, **Start: Tablet** or **Start: Pen**.
2. Wait until the Kindle says to plug in the USB cable, then plug it into your computer.
3. When done, tap **EXIT** and unplug.

If setup fails, or you cancel it, the Kindle restores normal USB by itself. A safety timer also restores it within 10 minutes if KOReader hangs or the connection drops. The setup scripts can still be run by hand over SSH; see the comments at the top of `helper/setup.sh`.

## Charge limit

Toggle **Charge limit (USB only)** in the **USB tablet mode** menu. It only acts while a session is running. Charging is switched back on when you exit or unplug, and a reboot resets it. Wireless (Qi) charging is not affected.

## How it works

```
finger → KOReader plugin → /tmp/kusbtab.fifo → kusbtab → USB FunctionFS → your PC (USB HID mouse or pen)
```

KOReader holds an exclusive grab on the touchscreen, so the plugin forwards touches through a FIFO. `kusbtab` is a userspace HID device built on the Kindle's stock FunctionFS module, so no custom kernel module is needed.

## Build and test

On Linux or WSL with `gcc-arm-linux-gnueabihf`:

```sh
cd helper
make            # static ARM binary: build/kusbtab
make check      # unit tests
make fifotest   # touch pipe tests
make plugin     # copy the new binary into helper/ with its checksums
bash tests/charge_test.sh .   # charge limit and safety timer
```

## Uninstall

Reboot the Kindle, then delete `koreader/plugins/usbtablet.koplugin`.

## Keywords

Kindle as drawing tablet, Kindle as pen tablet, Kindle USB touchpad, Kindle as mouse, e-ink graphics tablet, Kindle Paperwhite jailbreak, KOReader plugin, USB HID gadget, FunctionFS.

## License

[AGPL-3.0](LICENSE). Not affiliated with Amazon or the KOReader project.
