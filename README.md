# usbtablet.koplugin: use your Kindle as a USB mouse, drawing pad or pen tablet

A [KOReader](https://github.com/koreader/koreader) plugin and a small helper that turn a **jailbroken Kindle** into a **USB mouse, drawing pad or pen tablet** for your PC. Tap once on the Kindle, plug in the cable, and Windows sees a standard USB device. **No driver or app is needed on the computer.**

> **Experimental. Read the warnings first.** This swaps the Kindle's USB gadget at runtime. It has been tried on exactly one device. A mistake can reboot your Kindle.

## Features

- **Mouse & draw:** the whole screen is a touchpad. Slide to move, tap to click, double tap to double-click, tap-then-slide to drag. **Hold DRAW** with one thumb and slide to draw, or tap DRAW to lock it on. Works upright or sideways.
- **Pen tablet:** Windows sees a pen (Windows Ink). Each spot on the Kindle is a spot on your monitor, in the monitor's shape so nothing is stretched. Slide to aim, hold DRAW to draw. Held sideways. No pressure sensitivity.
- **Absolute mouse** (under More): the same mapping, but as a mouse, for apps that don't work well with a pen.
- **One-tap start** with a setup checklist. No terminal or PC commands.
- **Settings:** mouse speed, DRAW button side, portrait or landscape, monitor shape (16:9, 16:10, stretch) and charge limit.
- **Charge limit** (USB only, on by default): while a session runs, charging pauses at 80% and resumes at 40%.
- **EXIT** (tap twice), unplugging or the power button ends the session and restores normal USB.
- Nothing starts at boot and nothing is installed into the system. A reboot returns the Kindle to stock USB.

## Tested on

| | |
|---|---|
| Device | Kindle Paperwhite Signature Edition (11th gen, 2021) |
| Firmware | 5.19.2 |
| Kernel | 4.9.77-lab126 |
| KOReader | v2026.07.1 (kindlehf) |
| Host | Windows 11 |

Verified on hardware: the new Mouse & draw screen (v0.4.0). With earlier versions: one-tap start, pen input, USB detection, the charge limit pausing at 80% over USB, a session lasting past 10 minutes, and automatic restore on unplug and on the power button.

**Not yet verified on hardware:** Pen tablet and Absolute mouse in their new v0.4.0 form, screen rotation being restored after sleep, and charging resuming at 40%. macOS and Linux hosts are untested.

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

1. With the cable **unplugged**, open **Tools → USB tablet** and tap **Mouse & draw** or **Pen tablet**.
2. Wait until the Kindle says to plug in the USB cable, then plug it into your computer.
3. When done, tap **EXIT** twice and unplug.

The **Right** button in Mouse & draw is shown but does nothing yet.

If setup fails, or you cancel it, the Kindle restores normal USB by itself. A safety timer also restores it within 10 minutes if KOReader hangs or the connection drops. The setup scripts can still be run by hand over SSH; see the comments at the top of `helper/setup.sh`.

## Charge limit

Toggle **Charge limit** in the plugin's **Settings** screen. It only acts while a session is running. Charging is switched back on when you exit or unplug, and a reboot resets it. Wireless (Qi) charging is not affected.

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

Kindle as drawing tablet, Kindle drawing pad, Kindle as pen tablet, Kindle USB touchpad, Kindle as mouse, e-ink graphics tablet, Kindle Paperwhite jailbreak, KOReader plugin, USB HID gadget, FunctionFS.

## License

[AGPL-3.0](LICENSE). Not affiliated with Amazon or the KOReader project.
