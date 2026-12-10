# usbtablet.koplugin: use your Kindle as a USB touchpad or drawing tablet

A [KOReader](https://github.com/koreader/koreader) plugin and a small helper that turn a **jailbroken Kindle** into a **USB HID touchpad / drawing tablet** for your PC. Plug in the cable and Windows sees an ordinary mouse. **No driver or app is needed on the computer.**

> **Experimental. Read the warnings first.** This swaps the Kindle's USB gadget at runtime. It has been tried on exactly one device. A mistake can reboot your Kindle.

## Features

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

Verified on hardware: USB detection, cursor control from real touches in Mousepad and Tablet modes, tap to click in Mousepad mode, the charge limit pausing at 80% over USB, a session lasting past 10 minutes, and automatic restore on unplug and on the power button.

**Not yet verified on hardware:** the Mousepad speed setting, charging resuming at 40%, and tap to click in Tablet mode (tested on a PC only). macOS and Linux hosts are untested.

Other Kindle models will probably need changes: the scripts expect the `mtu3` USB controller, a stock `usb_f_fs.ko` module, the stock `g_mass_storage` gadget and a 1236x1648 touch panel.

## Warnings

- You need a jailbroken Kindle with KOReader and root SSH. Use at your own risk.
- Keep the **cable unplugged** during setup.
- Keep the battery **at 40% or more**.
- Never `rmmod usb_f_fs` after a session. Reboot instead.
- If the Kindle misbehaves, hold the power button for about 40 seconds. A reboot restores stock USB.

## Install

1. Download `usbtablet.koplugin.zip` from the [latest release](../../releases/latest) and unzip it.
2. Copy the `usbtablet.koplugin` folder to `koreader/plugins/` on the Kindle.
3. Restart KOReader.

A KOReader plugin store can install the plugin too, but you still need the helper files below on your computer.

## Use

Turn on KOReader's **SSH server** and **Keep alive**. From the unzipped folder on your computer, copy the helper to the Kindle's `/tmp` (replace `KINDLE_IP`; KOReader's SSH server uses port 2222):

```sh
cd usbtablet.koplugin/helper
for f in kusbtab setup.sh restore.sh; do ssh -p 2222 root@KINDLE_IP "cat > /tmp/$f" < $f; done
ssh -p 2222 root@KINDLE_IP "chmod +x /tmp/kusbtab; sh /tmp/setup.sh preflight"
```

If preflight passes, run these **one at a time** on the Kindle, checking each succeeds:

```sh
sh /tmp/setup.sh deadman       # safety timer: restores stock USB after 10 minutes unless a session is running
sh /tmp/setup.sh configfs
sh /tmp/setup.sh ffsmod
sh /tmp/setup.sh stockout
sh /tmp/setup.sh gadget
sh /tmp/setup.sh helper fifo
sh /tmp/setup.sh bind
```

Then:

1. Plug the Kindle into your computer.
2. In KOReader open **Tools → USB tablet mode** and pick **Mousepad** or **Tablet**.
3. When done, tap **EXIT** and unplug.

The plugin keeps resetting the safety timer while a session is running and connected, so you are not cut off. If KOReader hangs or the connection drops, it restores stock USB within 10 minutes. `/tmp` is cleared on reboot, so copy the files again afterwards.

To undo everything at any point: `sh /tmp/restore.sh`.

## Charge limit

Toggle **Charge limit (USB only)** in the **USB tablet mode** menu. It only acts while a session is running. Charging is switched back on when you exit or unplug, and a reboot resets it. Wireless (Qi) charging is not affected.

## How it works

```
finger → KOReader plugin → /tmp/kusbtab.fifo → kusbtab → USB FunctionFS → your PC (HID mouse)
```

KOReader holds an exclusive grab on the touchscreen, so the plugin forwards touches through a FIFO. `kusbtab` is a userspace HID device built on the Kindle's stock FunctionFS module, so no custom kernel module is needed.

## Build and test

On Linux or WSL with `gcc-arm-linux-gnueabihf`:

```sh
cd helper
make            # static ARM binary: build/kusbtab
make check      # unit tests
make fifotest   # touch pipe tests
bash tests/charge_test.sh .   # charge limit and safety timer
```

## Uninstall

Reboot the Kindle, then delete `koreader/plugins/usbtablet.koplugin`.

## Keywords

Kindle as drawing tablet, Kindle USB touchpad, Kindle as mouse, e-ink graphics tablet, Kindle Paperwhite jailbreak, KOReader plugin, USB HID gadget, FunctionFS.

## License

[AGPL-3.0](LICENSE). Not affiliated with Amazon or the KOReader project.
