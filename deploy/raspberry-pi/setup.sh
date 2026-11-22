#!/bin/bash
# Turn a Raspberry Pi running Raspberry Pi OS into a low-power, read-only
# xbee2mqtt appliance that behaves like a microcontroller: the SD card is
# never written, a power cut can't corrupt it, xbee2mqtt starts at boot and
# restarts itself, and a hung system reboots on its own.
#
# Every step checks before it changes anything, so it is safe to run again.
# Tested on a Raspberry Pi 1 Model B running Raspberry Pi OS 13 (Trixie).
# README.md next to this script explains each step and how to make changes
# once the SD card is read-only.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: sudo deploy/raspberry-pi/setup.sh [options]

  --check          Only report what is and isn't set up. Changes nothing.
  --no-readonly    Leave the SD card writable (skip the read-only overlay).
  --keep-ethernet  Leave Ethernet on. By default it stays off unless Wi-Fi
                   hasn't connected 3 minutes after boot.
  --no-app         Don't set up the xbee2mqtt service, for example because
                   you installed the .deb package, which brings its own.
  --app-dir DIR    xbee2mqtt checkout to run (default: this repository).
  --user USER      User that runs xbee2mqtt (default: owner of the checkout).
  --force          Run even though the read-only overlay is on. Changes to
                   the root filesystem are lost at the next reboot.
  -h, --help       Show this help.
EOF
}

HERE=$(cd "$(dirname "$0")" && pwd)
ROOTFS=$HERE/rootfs
APP_DIR=$(cd "$HERE/../.." && pwd)
APP_USER=
CHECK=0 READONLY=1 ETHERNET_OFF=1 APP=1 FORCE=0
ARGS=("$@")

while [ $# -gt 0 ]; do
  case $1 in
    --check) CHECK=1 ;;
    --no-readonly) READONLY=0 ;;
    --keep-ethernet) ETHERNET_OFF=0 ;;
    --no-app) APP=0 ;;
    --app-dir) APP_DIR=$(cd "${2:?--app-dir needs a folder}" && pwd); shift ;;
    --user) APP_USER=${2:?--user needs a name}; shift ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ "$(id -u)" = 0 ] || exec sudo bash "$0" ${ARGS[@]+"${ARGS[@]}"}

APP_USER=${APP_USER:-$(stat -c %U "$APP_DIR")}
APP_CFG=$APP_DIR/config/xbee2mqtt.yaml
BOOT=/boot/firmware
[ -f $BOOT/config.txt ] || BOOT=/boot
CONFIG_TXT=$BOOT/config.txt
CMDLINE_TXT=$BOOT/cmdline.txt
MARK='# Added by xbee2mqtt deploy/raspberry-pi/setup.sh'
TMPD=$(mktemp -d)

if [ -t 1 ]; then G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' N=$'\e[0m'; else G='' Y='' C='' N=''; fi
MISSING=0 CHANGED=0 RELOAD=0
step() { printf '\n== %s\n' "$*"; }
ok()   { printf '  %sok%s       %s\n' "$G" "$N" "$*"; }
need() { printf '  %smissing%s  %s\n' "$Y" "$N" "$*"; MISSING=$((MISSING + 1)); }
did()  { printf '  %schanged%s  %s\n' "$C" "$N" "$*"; CHANGED=1; }
note() { printf '  note     %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# fix DESCRIPTION COMMAND...: run COMMAND, or only report it with --check
fix() {
  local what=$1; shift
  if ((CHECK)); then need "$what"; else "$@"; did "$what"; fi
}

# want_file SOURCE DEST [MODE]: DEST must have the same content as SOURCE
want_file() {
  local src=$1 dest=$2 mode=${3:-0644}
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then ok "$dest"; return 0; fi
  if ((CHECK)); then need "$dest"; return 0; fi
  install -D -m "$mode" "$src" "$dest"
  did "$dest"
  case $dest in /etc/systemd/*) RELOAD=1 ;; esac
}
rootfs() { want_file "$ROOTFS$1" "$1" "${2:-0644}"; }

want_disabled() {
  local u state
  for u in "$@"; do
    state=$(systemctl is-enabled "$u" 2>/dev/null || true)
    case $state in
      enabled|enabled-runtime)
        if ((CHECK)); then need "$u disabled (is $state)"; continue; fi
        systemctl --no-reload disable --quiet "$u"
        systemctl stop "$u" 2>/dev/null || true
        did "$u disabled"; RELOAD=1 ;;
      *) ok "$u ${state:-not installed}" ;;
    esac
  done
}

want_enabled() {
  local u state
  for u in "$@"; do
    state=$(systemctl is-enabled "$u" 2>/dev/null || true)
    if [ "$state" = enabled ]; then ok "$u enabled"; continue; fi
    if ((CHECK)); then need "$u enabled (is ${state:-not installed})"; continue; fi
    systemctl --no-reload enable --quiet "$u"
    did "$u enabled"; RELOAD=1
  done
}

# want_config LINE REGEX: config.txt must contain LINE, and no other line
# matching REGEX. The first matching line is replaced in place so it stays
# in its [section]; with no match, LINE goes into an [all] block at the end.
want_config() {
  local line=$1 re=$2 others
  others=$(grep -E "$re" "$CONFIG_TXT" | grep -vxF "$line" || true)
  if grep -qxF "$line" "$CONFIG_TXT" && [ -z "$others" ]; then ok "config.txt: $line"; return 0; fi
  if ((CHECK)); then need "config.txt: $line"; return 0; fi
  if awk -v re="$re" -v want="$line" '
       $0 ~ re { if (!done) print want; done = 1; next }
       { print }
       END { exit done ? 0 : 3 }' "$CONFIG_TXT" > "$TMPD/config.txt"; then
    cat "$TMPD/config.txt" > "$CONFIG_TXT"
  else
    grep -qxF "$MARK" "$CONFIG_TXT" || printf '\n[all]\n%s\n' "$MARK" >> "$CONFIG_TXT"
    sed -i "\\|^$MARK\$|a $line" "$CONFIG_TXT"
  fi
  did "config.txt: $line"
}

# daemon.KEY from the xbee2mqtt config, as an absolute path
cfg_path() {
  local v
  v=$(sed -n '/^daemon:/,/^[^[:space:]#]/p' "$APP_CFG" 2>/dev/null \
      | sed -nE "s/^[[:space:]]+$1:[[:space:]]*([^#[:space:]]+).*/\\1/p" | tr -d "\"'" | head -n1 || true)
  v=${v:-$2}
  case $v in /*) ;; *) v=$APP_DIR/$v ;; esac
  printf '%s\n' "$v"
}

OVERLAY=0 LOWER=''
if [ "$(findmnt -n -o FSTYPE /)" = overlay ]; then OVERLAY=1 LOWER=/media/root-ro; fi
if ((OVERLAY && !CHECK && !FORCE)); then
  die "the read-only overlay is on, so changes would be lost at the next reboot.
Run 'sudo rw-mode', wait for the reboot, then run this again."
fi

# Boot files live on their own partition, which read-only mode also mounts
# read-only. Remount it writable while we work, unless the overlay is on
# (--force), where writing it would defeat the point.
BOOT_REMOUNTED=0 BOOT_LOCKED=0
cleanup() {
  if ((BOOT_REMOUNTED)); then mount -o remount,ro "$BOOT" 2>/dev/null || true; fi
  rm -rf "$TMPD"
}
trap cleanup EXIT
# With several mounts stacked on $BOOT, the last one listed is the one in use
if findmnt -n -l -o OPTIONS "$BOOT" | tail -n1 | tr ',' '\n' | grep -qx ro; then
  if ((CHECK)); then :
  elif ((OVERLAY)); then BOOT_LOCKED=1
  else mount -o remount,rw "$BOOT"; BOOT_REMOUNTED=1
  fi
fi

printf 'xbee2mqtt Raspberry Pi setup%s\n' "$( ((CHECK)) && echo ' (check only, nothing will change)' || true)"
printf 'Model: %s\n' "$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo unknown)"
. /etc/os-release && printf 'OS:    %s\n' "$PRETTY_NAME"

# ---------------------------------------------------------------------------
step "Power: no video, audio, camera or Bluetooth; heartbeat LED; XBee UART"
(
  CHECK=$((CHECK || BOOT_LOCKED))
  ((BOOT_LOCKED)) && note "$BOOT is read-only under the overlay, only checking it"
  want_config dtparam=audio=off '^dtparam=audio='
  want_config camera_auto_detect=0 '^camera_auto_detect='
  want_config display_auto_detect=0 '^display_auto_detect='
  if grep -qE '^dtoverlay=vc4-kms-v3d(,|$)' "$CONFIG_TXT"; then
    want_config dtoverlay=vc4-kms-v3d,nohdmi,noaudio '^dtoverlay=vc4-kms-v3d(,|$)'
  fi
  # ACT LED blinks like a heartbeat while the kernel runs: a quick "alive" check
  want_config dtparam=act_led_trigger=heartbeat '^dtparam=act_led_trigger='
  # XBee on the GPIO UART: enable it, give it the full PL011 on Bluetooth models
  want_config enable_uart=1 '^enable_uart='
  want_config dtoverlay=disable-bt '^dtoverlay=(pi3-)?disable-bt$'
  if grep -qE '(^| )console=(serial0|ttyAMA0|ttyS0),' "$CMDLINE_TXT"; then
    fix "cmdline.txt: no serial console on the XBee UART" \
      sed -i -E -e 's/ ?console=(serial0|ttyAMA0|ttyS0),[0-9]+//g' -e 's/^ +//' "$CMDLINE_TXT"
  else
    ok "cmdline.txt: no serial console on the XBee UART"
  fi
  echo "MISSING=$MISSING CHANGED=$CHANGED" > "$TMPD/counts"
)
. "$TMPD/counts"
rootfs /etc/modprobe.d/power-trim-blacklist.conf
want_disabled bluetooth.service hciuart.service udisks2.service ModemManager.service \
  rpi-eeprom-update.service getty@tty1.service keyboard-setup.service console-setup.service

# ---------------------------------------------------------------------------
step "Network: Wi-Fi retries forever, no cloud-init"
if [ -d /etc/cloud ]; then
  if [ -e /etc/cloud/cloud-init.disabled ]; then ok "cloud-init disabled"
  else fix "cloud-init disabled" touch /etc/cloud/cloud-init.disabled; fi
fi
if command -v nmcli >/dev/null; then
  while IFS=: read -r uuid type; do
    [ "$type" = 802-11-wireless ] || continue
    name=$(nmcli -g connection.id con show "$uuid")
    if [ "$(nmcli -g connection.autoconnect-retries con show "$uuid")" = 0 ]; then
      ok "Wi-Fi '$name' retries forever"
    else
      fix "Wi-Fi '$name' retries forever" nmcli con mod "$uuid" connection.autoconnect-retries 0
    fi
  done < <(nmcli -t -f UUID,TYPE con show)
else
  note "NetworkManager not found, skipping Wi-Fi settings"
fi
if [ -e /sys/class/net/eth0 ] && ((ETHERNET_OFF)); then
  rootfs /usr/local/sbin/eth-fallback 0755
  rootfs /etc/systemd/system/eth-off.service
  rootfs /etc/systemd/system/eth-fallback.service
  want_enabled eth-off.service eth-fallback.service
elif [ -e /sys/class/net/eth0 ]; then
  want_disabled eth-off.service eth-fallback.service
fi

# ---------------------------------------------------------------------------
step "Recovery: hardware watchdog, reboot on kernel panic"
wd=$(systemctl show -p RuntimeWatchdogUSec --value 2>/dev/null || true)
case $wd in
  ''|0|infinity) rootfs /etc/systemd/system.conf.d/90-watchdog.conf ;;
  *) ok "hardware watchdog on ($wd)" ;;
esac
rootfs /etc/sysctl.d/90-reboot-on-panic.conf
if ((!CHECK)); then sysctl -q -p /etc/sysctl.d/90-reboot-on-panic.conf; fi

# ---------------------------------------------------------------------------
step "SD card wear: swap and logs in RAM, no maintenance timers"
if dpkg-query -W -f='${Status}' rpi-swap 2>/dev/null | grep -q 'ok installed'; then
  rootfs /etc/rpi/swap.conf.d/90-zram-only.conf
  if [ -e "$LOWER/var/swap" ]; then
    fix "swap file /var/swap removed" sh -c 'swapoff /var/swap 2>/dev/null; rm -f /var/swap'
  else
    ok "no swap file on the SD card"
  fi
fi
if [ "$(systemctl is-enabled dphys-swapfile.service 2>/dev/null || true)" = enabled ]; then
  fix "dphys-swapfile removed" sh -c 'dphys-swapfile swapoff; dphys-swapfile uninstall'
fi
want_disabled dphys-swapfile.service
rootfs /etc/systemd/journald.conf.d/90-ram-only.conf
want_disabled apt-daily.timer apt-daily-upgrade.timer man-db.timer dpkg-db-backup.timer \
  e2scrub_all.timer fstrim.timer rpi-zram-writeback.timer
# Logs live in RAM, so rotate them hourly to keep them from filling it
rootfs /etc/systemd/system/logrotate.timer.d/hourly.conf
want_enabled logrotate.timer

# ---------------------------------------------------------------------------
step "xbee2mqtt service ($APP_DIR as $APP_USER)"
if ((APP)); then
  id "$APP_USER" >/dev/null 2>&1 || die "user '$APP_USER' does not exist (use --user)"
  [ -f "$APP_DIR/xbee2mqtt.py" ] || die "$APP_DIR is not an xbee2mqtt checkout (use --app-dir)"
  APP_GROUP=$(id -gn "$APP_USER")

  if id -nG "$APP_USER" | tr ' ' '\n' | grep -qx dialout; then ok "$APP_USER in dialout (serial port access)"
  else fix "$APP_USER in dialout (serial port access)" usermod -aG dialout "$APP_USER"; fi

  setup_venv() {
    python3 -c 'import venv, ensurepip' 2>/dev/null || { apt-get update -q; apt-get install -y -q python3-venv; }
    (cd "$APP_DIR" && sudo -u "$APP_USER" bash ./do setup)
  }
  if [ -x "$APP_DIR/.venv/bin/python" ]; then ok "virtualenv $APP_DIR/.venv"
  else fix "virtualenv $APP_DIR/.venv (pip install, slow on a Pi 1)" setup_venv; fi

  PIDFILE=$(cfg_path pidfile /tmp/xbee2mqtt.pid)
  STDOUT=$(cfg_path stdout /dev/null)
  STDERR=$(cfg_path stderr "$STDOUT")

  cat > "$TMPD/xbee2mqtt.service" <<EOF
[Unit]
Description=XBee to MQTT bridge
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=forking
User=$APP_USER
Group=$APP_GROUP
SupplementaryGroups=dialout
WorkingDirectory=$APP_DIR
PIDFile=$PIDFILE
ExecStartPre=-/bin/rm -f $PIDFILE
ExecStart=$APP_DIR/.venv/bin/python $APP_DIR/xbee2mqtt.py start
ExecReload=/bin/kill -USR1 \$MAINPID
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
  want_file "$TMPD/xbee2mqtt.service" /etc/systemd/system/xbee2mqtt.service

  # The daemon appends to its log files forever; cap them
  logs=$(printf '%s\n' "$STDOUT" "$STDERR" | grep -vx /dev/null | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$logs" ]; then
    cat > "$TMPD/logrotate" <<EOF
$logs {
    size 1M
    rotate 1
    copytruncate
    missingok
    notifempty
    nocompress
    su $APP_USER $APP_GROUP
}
EOF
    want_file "$TMPD/logrotate" /etc/logrotate.d/xbee2mqtt
  else
    ok "no log files to rotate (daemon logs go to /dev/null)"
  fi

  if [ -f "$APP_CFG" ]; then
    want_enabled xbee2mqtt.service
  else
    need "$APP_CFG (copy config/xbee2mqtt.yaml.sample and edit it; the service is enabled once it exists)"
  fi
else
  note "skipped (--no-app)"
fi

# ---------------------------------------------------------------------------
step "Read-only SD card"
if ((READONLY)); then
  command -v raspi-config >/dev/null || die "raspi-config not found. On other systems use --no-readonly."
  rootfs /usr/local/sbin/rw-mode 0755
  rootfs /usr/local/sbin/ro-mode 0755
  # systemd-remount-fs fails under the overlay ("No changes allowed in reconfigure")
  rootfs /etc/systemd/system/systemd-remount-fs.service.d/skip-on-overlay.conf
  (
    CHECK=$((CHECK || BOOT_LOCKED))
    if grep -qw 'overlayroot=tmpfs' "$CMDLINE_TXT"; then ok "root filesystem in a RAM overlay"
    else fix "root filesystem in a RAM overlay (rebuilds the initramfs: takes several minutes on a Pi 1)" \
      raspi-config nonint enable_overlayfs; fi
    if awk -v b="$BOOT" '$2 == b { print $4 }' "$LOWER/etc/fstab" | tr ',' '\n' | grep -qx ro; then
      ok "boot partition read-only"
    else fix "boot partition read-only" raspi-config nonint enable_bootro; fi
    echo "MISSING=$MISSING CHANGED=$CHANGED" > "$TMPD/counts"
  )
  . "$TMPD/counts"
else
  note "skipped (--no-readonly)"
fi

# ---------------------------------------------------------------------------
if ((RELOAD && !CHECK)); then
  echo; echo "Reloading systemd (about 20 s on a Pi 1)..."
  systemctl daemon-reload
fi

echo
if ((CHECK)); then
  if ((MISSING)); then
    echo "$MISSING item(s) not set up. Run without --check to fix them."
    exit 1
  fi
  echo "Everything is set up."
  exit 0
fi
if ((MISSING)); then
  echo "$MISSING item(s) could not be set up, see 'missing' above."
fi
if ((CHANGED)); then
  echo "Done. Reboot to apply everything: sudo reboot"
  if ((READONLY)); then
    echo "After that the SD card is read-only. To change anything later, run"
    echo "'sudo rw-mode', make the change, then 'sudo ro-mode'."
  fi
elif ((!MISSING)); then
  echo "Nothing to change."
fi
((MISSING == 0))
