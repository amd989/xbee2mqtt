# Raspberry Pi appliance setup

`setup.sh` turns a Raspberry Pi running Raspberry Pi OS into a dedicated
xbee2mqtt box that behaves like a microcontroller:

- **The SD card is never written.** The root filesystem runs in a RAM overlay
  and the boot partition is mounted read-only, so pulling the plug can't
  corrupt anything and the card doesn't wear out. Every reboot starts from the
  same clean state.
- **xbee2mqtt starts at boot** and restarts 10 s after any crash, forever.
- **A hung system reboots itself** through the hardware watchdog, and a kernel
  panic reboots after 10 s.
- **Low power:** no HDMI, audio, camera, Bluetooth or Ethernet, and the green
  ACT LED blinks like a heartbeat so you can see it's alive.

It was written for a Raspberry Pi 1 Model B (512 MB) running Raspberry Pi OS 13
(Trixie), with the XBee on the GPIO UART (`/dev/serial0`). The script runs on
other models and Bookworm too, but has only been tested on that setup.

## Rebuilding from scratch

1. Flash Raspberry Pi OS Lite with Raspberry Pi Imager. In its settings, set
   the hostname, your user, SSH, and the Wi-Fi network. This script doesn't
   handle Wi-Fi credentials.
2. Boot it, SSH in, and clone the repository:

   ```bash
   sudo apt-get install -y git
   git clone https://github.com/amd989/xbee2mqtt.git
   cd xbee2mqtt
   ```

3. Create the config. The daemon section's pidfile and log paths should stay
   in `/tmp`:

   ```bash
   cp config/xbee2mqtt.yaml.sample config/xbee2mqtt.yaml
   nano config/xbee2mqtt.yaml   # radio port /dev/serial0, MQTT broker
   ```

4. Run the setup, then reboot:

   ```bash
   sudo deploy/raspberry-pi/setup.sh
   sudo reboot
   ```

   The first run takes a while on a Pi 1: creating the virtualenv and
   rebuilding the initramfs for the overlay each take several minutes.

5. Check that everything is in place:

   ```bash
   sudo deploy/raspberry-pi/setup.sh --check
   systemctl status xbee2mqtt
   ```

`--check` reports every item without changing anything, so it also works as a
health check on a running Pi.

## Options

| Option | Effect |
|---|---|
| `--check` | Only report what is and isn't set up |
| `--no-readonly` | Keep the SD card writable |
| `--keep-ethernet` | Leave Ethernet on |
| `--no-app` | Skip the xbee2mqtt service, e.g. when using the `.deb` package, which brings its own |
| `--app-dir DIR` | Checkout to run (default: this repository) |
| `--user USER` | User that runs xbee2mqtt (default: owner of the checkout) |
| `--force` | Run even with the overlay on; root filesystem changes are lost at reboot |

## Making changes later

With the overlay on, anything you change (including `git pull`) is gone after
the next reboot. To make a lasting change:

```bash
sudo rw-mode    # reboots with a writable SD card
# make your changes, e.g. git pull, edit config/xbee2mqtt.yaml
sudo ro-mode    # turns the overlay back on and reboots
```

In `rw-mode` the boot partition is still read-only. To edit `config.txt` by
hand, first run `sudo mount -o remount,rw /boot/firmware`. `setup.sh` does
this on its own.

Use `sudo systemctl restart xbee2mqtt`, not `./do restart`, since systemd owns
the process.

If the Pi ever won't boot, put the SD card in a computer and delete
`overlayroot=tmpfs ` from the start of `cmdline.txt` on the boot partition.
That turns read-only mode off.

## What it changes

| Area | Change |
|---|---|
| `config.txt` | `dtparam=audio=off`, `camera_auto_detect=0`, `display_auto_detect=0`, `dtoverlay=vc4-kms-v3d,nohdmi,noaudio`, `dtparam=act_led_trigger=heartbeat`, `enable_uart=1`, `dtoverlay=disable-bt`. Existing lines are edited in place. Missing ones go into an `[all]` block at the end |
| `cmdline.txt` | Removes any serial console on the XBee UART. `overlayroot=tmpfs` is added by `raspi-config` |
| Kernel modules | Camera and video codec drivers blacklisted (`/etc/modprobe.d/power-trim-blacklist.conf`) |
| Services off | bluetooth, hciuart, udisks2, ModemManager, rpi-eeprom-update, getty@tty1, keyboard-setup, console-setup |
| Wi-Fi | Every Wi-Fi connection retries forever instead of giving up. cloud-init is disabled |
| Ethernet | Off at boot (`eth-off.service`). If Wi-Fi hasn't connected after 3 minutes, `eth-fallback.service` turns it on so you can still reach the Pi with a cable |
| Watchdog | Raspberry Pi OS already turns on the hardware watchdog (1 min). On other systems the script adds it. Don't make it much shorter: on a Pi 1, `systemctl daemon-reload` freezes systemd for about 18 s, and a 14 s watchdog reset the board |
| Kernel panic | Reboots after 10 s (`/etc/sysctl.d/90-reboot-on-panic.conf`) |
| Swap | zram only, the `/var/swap` file is deleted |
| Journal | RAM only, 16 MB cap |
| Timers off | apt-daily, apt-daily-upgrade, man-db, dpkg-db-backup, e2scrub_all, fstrim, rpi-zram-writeback |
| Log rotation | Hourly, the daemon's log files are capped at 1 MB |
| xbee2mqtt | `/etc/systemd/system/xbee2mqtt.service` runs the checkout's virtualenv as the checkout's owner, with `Restart=always`. The user is added to `dialout` |
| Read-only | `raspi-config` overlay root and read-only boot partition, plus the `rw-mode` and `ro-mode` commands. `systemd-remount-fs` is skipped under the overlay, where it always fails |

The static files are in [`rootfs/`](rootfs), at the paths they're installed
to. The service and log rotation rule are generated from the checkout's path
and its config.

## Caveats

- **Logs don't survive a reboot**, including the journal. That's the price of
  never writing the SD card.
- **The clock** is wrong at each boot until NTP syncs over Wi-Fi, a few
  seconds after it connects, because the Pi has no real-time clock and the
  last saved time is lost with the overlay.
- **No automatic updates.** Apply them with `sudo rw-mode`, then
  `sudo apt update && sudo apt upgrade`, then `sudo ro-mode`.
