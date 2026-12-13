#!/bin/bash
# scripts/setup_pi.sh — bring up a Pi for SailinGrace's SignalK ingest (the Pi as signal hub)
#
# Run on a fresh Bookworm or Trixie Pi *after* you have:
#   - SSH working
#   - Wi-Fi or Ethernet working
#
# What this does (idempotent — safe to re-run):
#   1. Enables SPI + I2C
#   2. Adds the MCP2515 CAN HAT overlay to /boot/firmware/config.txt
#      (PiCAN-M by default; CAN_HAT=waveshare for the Waveshare RS485 CAN HAT)
#   3. Brings up can0 at 250 kbps via systemd-networkd
#   4. Installs can-utils, i2c-tools, smbus2, Node.js LTS, signalk-server
#   5. Installs the Waveshare UPS HAT (D) monitor systemd unit (only when
#      the script is run from inside a SailinGrace repo clone that has
#      scripts/systemd/ups-monitor.service)
#   6. Optional, SAILINGRACE_DIR=<SailinGrace checkout>: installs SailinGrace
#      itself on the Pi (combinations A/B) via its install_native.sh
#
# What this does NOT do (do these manually):
#   - Hostname / Wi-Fi (use the Pi Imager customize step, or raspi-config)
#   - signalk-server first-time bootstrap (run `signalk-server-setup` once
#     to pick port + run-as-user)
#   - signalk-server can0 connection (configure once via the admin web UI
#     at http://<pi>:3000/admin)
#
# Usage — from inside a SailinGrace-pi clone on the Pi:
#   git clone https://github.com/atrainathought/SailinGrace-pi.git ~/SailinGrace-pi
#   bash ~/SailinGrace-pi/scripts/setup_pi.sh
#
# Usage — one-shot from a fresh Pi without cloning:
#   curl -fsSL https://raw.githubusercontent.com/atrainathought/SailinGrace-pi/master/scripts/setup_pi.sh | bash
#   (the UPS monitor, logger and config UI are skipped — clone to get them)

set -euo pipefail

# ── helpers ──────────────────────────────────────────────────────────

log()  { printf "\033[1;34m==>\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m!! \033[0m %s\n" "$*" >&2; }

# Append a heredoc block to a file only if a marker line is not already
# there. Lets the script be re-run without duplicating config lines.
# Usage:
#   append_if_missing /path/to/file "# unique marker string" <<'EOF'
#   ...block...
#   EOF
append_if_missing() {
  local file="$1" marker="$2"
  local block
  block=$(cat)
  if [ -f "$file" ] && grep -qF "$marker" "$file"; then
    log "block already in $file — skipping"
  else
    log "appending block to $file"
    printf "%s\n" "$block" | sudo tee -a "$file" > /dev/null
  fi
}

# ── 1. SPI + I2C ─────────────────────────────────────────────────────

log "enabling SPI + I2C via raspi-config"
sudo raspi-config nonint do_spi 0
sudo raspi-config nonint do_i2c 0

# ── 2. CAN HAT (MCP2515) device-tree overlay ─────────────────────────

# Which MCP2515 CAN HAT is fitted. The oscillator MUST match the crystal on
# the board: a wrong value gives a can0 that comes up clean but hears nothing.
#   CAN_HAT=pican-m    (default) Copperhill PiCAN-M — 16 MHz, the boat unit
#   CAN_HAT=waveshare  Waveshare RS485 CAN HAT — 12 MHz on current boards
#                      (crystal marked 12.000); older ones are 8 MHz
#   CAN_OSCILLATOR=8000000   override the crystal for either (clones, old boards)
# e.g.  CAN_HAT=waveshare bash scripts/setup_pi.sh
# On a re-run the existing overlay line is only rewritten when CAN_HAT or
# CAN_OSCILLATOR is set explicitly, so a plain re-run never changes it.
CAN_HAT_EXPLICIT=0
if [ -n "${CAN_HAT:-}" ] || [ -n "${CAN_OSCILLATOR:-}" ]; then CAN_HAT_EXPLICIT=1; fi
CAN_HAT="${CAN_HAT:-pican-m}"
case "$CAN_HAT" in
  pican-m)   CAN_HAT_NAME="PiCAN-M (NMEA 2000 HAT)"; CAN_OSC_DEFAULT=16000000; CAN_OVERLAY_EXTRA="" ;;
  waveshare) CAN_HAT_NAME="Waveshare RS485 CAN HAT"; CAN_OSC_DEFAULT=12000000; CAN_OVERLAY_EXTRA=",spimaxfrequency=2000000" ;;
  *) warn "unknown CAN_HAT='$CAN_HAT' (expected pican-m or waveshare)"; exit 1 ;;
esac
CAN_OSCILLATOR="${CAN_OSCILLATOR:-$CAN_OSC_DEFAULT}"
CAN_OVERLAY="dtoverlay=mcp2515-can0,oscillator=${CAN_OSCILLATOR},interrupt=25${CAN_OVERLAY_EXTRA}"
CONFIG_TXT=/boot/firmware/config.txt

if [ -f "$CONFIG_TXT" ] && grep -q '^dtoverlay=mcp2515-can0' "$CONFIG_TXT"; then
  current=$(grep -m1 '^dtoverlay=mcp2515-can0' "$CONFIG_TXT")
  if [ "$current" = "$CAN_OVERLAY" ]; then
    log "CAN overlay already set: $current"
  elif [ "$CAN_HAT_EXPLICIT" = 1 ]; then
    log "CAN overlay: $current -> $CAN_OVERLAY ($CAN_HAT_NAME; reboot to apply)"
    sudo sed -i "s|^dtoverlay=mcp2515-can0.*|$CAN_OVERLAY|" "$CONFIG_TXT"
  else
    log "keeping existing CAN overlay: $current (set CAN_HAT / CAN_OSCILLATOR to change it)"
  fi
else
  append_if_missing "$CONFIG_TXT" "# SailinGrace CAN HAT" <<EOF

# SailinGrace CAN HAT: $CAN_HAT_NAME - ${CAN_OSCILLATOR} Hz oscillator, IRQ on GPIO 25
dtparam=spi=on
dtparam=i2c_arm=on
$CAN_OVERLAY
EOF
fi

# ── 3. can0 persistence via systemd-networkd ─────────────────────────

if [ ! -f /etc/systemd/network/80-can.network ]; then
  log "writing /etc/systemd/network/80-can.network"
  sudo tee /etc/systemd/network/80-can.network > /dev/null <<'EOF'
[Match]
Name=can0

[CAN]
BitRate=250000
# Auto-recover from bus-off (a short, a hot-unplug, a babbling node).
# Without this the kernel leaves can0 in BUS-OFF until a manual down/up.
RestartSec=100ms
EOF
elif ! grep -q '^RestartSec=' /etc/systemd/network/80-can.network; then
  # Older installs wrote the file without bus-off recovery — add it.
  log "adding RestartSec=100ms (bus-off recovery) to 80-can.network"
  sudo sed -i '/^\[CAN\]/a RestartSec=100ms' /etc/systemd/network/80-can.network
  sudo networkctl reload 2>/dev/null && sudo networkctl reconfigure can0 2>/dev/null || true
else
  log "/etc/systemd/network/80-can.network already exists — skipping"
fi

# systemd-networkd may already be running; --now is a no-op then
sudo systemctl enable --now systemd-networkd

# ── 4. User-space tools ──────────────────────────────────────────────

log "installing can-utils + i2c-tools + python helpers"
sudo apt update
sudo apt install -y can-utils i2c-tools python3-smbus python3-venv git

# ── 5. Node.js LTS + signalk-server ──────────────────────────────────

if ! command -v node >/dev/null 2>&1; then
  log "installing Node.js LTS (NodeSource)"
  curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo bash -
  sudo apt install -y nodejs
else
  log "Node.js already installed ($(node --version)) — skipping"
fi

if ! command -v signalk-server >/dev/null 2>&1; then
  log "installing signalk-server (npm global; takes 2-3 min on a Pi)"
  # npm global installs are network-heavy and the most common point of
  # failure on a fresh Pi. Retry a few times for a transient blip, and if
  # it STILL fails do not abort — the venv/logger/config-UI steps below
  # don't need signalk-server at install time (the logger just retries
  # connecting at runtime). A hard `set -e` exit here used to silently
  # skip all of those. Re-run this script to finish once the net is back.
  for attempt in 1 2 3; do
    if sudo npm install -g signalk-server; then break; fi
    if [ "$attempt" -lt 3 ]; then
      warn "signalk-server install attempt $attempt failed — retrying in 10s"
      sleep 10
    else
      warn "signalk-server did not install after 3 attempts — continuing anyway."
      warn "→ fix the network, then re-run this script (it resumes the remaining steps)"
      warn "→ or install it alone later: sudo npm install -g signalk-server"
      SIGNALK_FAILED=1
    fi
  done
else
  log "signalk-server already installed — skipping"
fi

# ── 6. Python venv for Pi-side services (repo clone only) ────────────
# Both the UPS monitor and the SignalK logger run from $REPO/.venv. The
# curl one-shot has no clone, so these steps are skipped there — re-run
# from a clone to get them.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd)"  # :-. for curl | bash
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
HAVE_REPO=0

# The login user the services run as / whose home holds the logs and
# ~/.signalk. Pi OS images since 2022 have no default `pi` user (Imager
# asks for a name), so never assume it. Under sudo, use the invoking user.
RUN_USER="${SUDO_USER:-$(id -un)}"
RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
RUN_HOME="${RUN_HOME:-$HOME}"
if [ "$RUN_USER" = root ]; then
  warn "running as root without sudo — services will run as root and log under $RUN_HOME"
  warn "→ re-run as your normal user (the script uses sudo itself) to avoid that"
fi

# Copy a systemd unit into place, rewriting the hard-coded defaults the
# units ship with: the /home/pi/SailinGrace install path → wherever this
# repo/bundle actually lives, User=pi → $RUN_USER, and the remaining
# /home/pi paths (logs, ~/.signalk) → $RUN_HOME. The repo path goes through
# a placeholder so the home rewrite can't touch it.
# Escape a value for the replacement side of a `s#…#…#` sed command
# (backslash, '&' and the '#' delimiter), so a path like ~/boat&sail works.
sed_repl() { printf '%s' "$1" | sed -e 's/[\\&#]/\\&/g'; }
# systemd splits ExecStart=/Environment= values on whitespace and expands
# '%' specifiers, so a repo or home path with either can't go into a unit
# unquoted. Refuse it with a clear message instead of writing a unit that
# fails to start.
unit_paths_ok() {
  local p
  for p in "$REPO_ROOT" "$RUN_HOME"; do
    case "$p" in
      *[[:space:]%]*)
        warn "path has a space or '%', which systemd units can't hold: $p"
        warn "→ move the repo (or use a login without one) and re-run"
        return 1 ;;
    esac
  done
}
install_unit() {
  unit_paths_ok || return 1
  local src="$1" dest repo home user
  dest="/etc/systemd/system/$(basename "$1")"
  repo="$(sed_repl "$REPO_ROOT")"; home="$(sed_repl "$RUN_HOME")"; user="$(sed_repl "$RUN_USER")"
  # /home/pi only as a whole path component (/home/pi or /home/pi/…), never
  # /home/pi-data or /home/pippa.
  sed -e "s#/home/pi/SailinGrace#@@SG_REPO@@#g" \
      -e "s#/home/pi\(/\|\$\|[[:space:]]\)#${home}\1#g" \
      -e "s#^User=pi\$#User=${user}#" \
      -e "s#@@SG_REPO@@#${repo}#g" \
      "$src" | sudo tee "$dest" >/dev/null
}
# Check now, before the venv and units, rather than failing at the first unit.
if [ -f "$REPO_ROOT/scripts/capture_signalk.py" ] && ! unit_paths_ok; then
  exit 1
fi
if [ -f "$REPO_ROOT/scripts/capture_signalk.py" ]; then
  HAVE_REPO=1
  if [ ! -d "$REPO_ROOT/.venv" ]; then
    log "creating Python venv at $REPO_ROOT/.venv"
    python3 -m venv "$REPO_ROOT/.venv"
  else
    log "venv already exists at $REPO_ROOT/.venv — skipping create"
  fi
  log "installing Pi-side Python deps (websockets, smbus2, pyserial)"
  "$REPO_ROOT/.venv/bin/pip" install --quiet --upgrade pip
  # websockets: logger + signalk discovery; smbus2: UPS monitor;
  # pyserial: serial-channel signal discovery. N2K discovery uses raw
  # SocketCAN (stdlib), so no python-can needed.
  "$REPO_ROOT/.venv/bin/pip" install --quiet websockets smbus2 pyserial
else
  warn "not running from a repo clone — skipping venv + Pi-side services"
  warn "→ clone the repo and re-run to install the UPS monitor + logger"
fi

# ── 7. UPS monitor (repo clone only) ─────────────────────────────────
if [ "$HAVE_REPO" = 1 ] \
   && [ -f "$SCRIPT_DIR/systemd/ups-monitor.service" ] \
   && [ -f "$SCRIPT_DIR/ups_monitor.py" ]; then
  if [ ! -f /etc/systemd/system/ups-monitor.service ]; then
    log "installing UPS monitor systemd unit"
    install_unit "$SCRIPT_DIR/systemd/ups-monitor.service"
    sudo systemctl daemon-reload
    log "→ enable later with: sudo systemctl enable --now ups-monitor"
    log "→ only enable when the Waveshare UPS HAT (D) is actually connected"
  else
    log "ups-monitor.service already installed — skipping"
  fi
fi

# ── 8. Pi-side SignalK delta logger (enabled — part of the install) ──
# Captures raw deltas to disk for the post-trip pipeline-adjustment loop.
# Self-limiting on disk (KEEP_DAYS age / MAX_LOG_MB size / MIN_FREE_MB
# free floor — see scripts/pi/log_signalk.sh) so it can never fill the
# SD card and take the Pi down. This is the relay Pi — the logger is NOT
# the SailinGrace app, just a disk capture; SailinGrace runs on a laptop.
if [ "$HAVE_REPO" = 1 ] \
   && [ -f "$SCRIPT_DIR/pi/sailingrace-logger.service" ] \
   && [ -f "$SCRIPT_DIR/pi/log_signalk.sh" ]; then
  log "installing + enabling the raw SignalK delta logger"
  chmod +x "$SCRIPT_DIR/pi/log_signalk.sh"
  install_unit "$SCRIPT_DIR/pi/sailingrace-logger.service"
  sudo systemctl daemon-reload
  # enable --now; it harmlessly retries connecting until signalk-server
  # is bootstrapped (manual step below). A failure here is non-fatal —
  # the unit is enabled and will come up on the post-setup reboot.
  sudo systemctl enable --now sailingrace-logger \
    || warn "logger didn't start yet (signalk-server not bootstrapped?) — enabled for next boot"
  log "→ logs in $RUN_HOME/sailingrace-logs/signalk_<date>.log"
  log "→ disk-safe: 14d age cap, 4000MB size cap, 1000MB free floor (tune in the unit)"
  log "→ feeds the post-trip pipeline-adjustment loop (PROJECT.md #15-19)"
fi

# ── 9. Config UI + USB-C gadget link (browser setup over one cable) ──
# config_server.py is a small browser UI for the bring-up phase: scan +
# join the boat WiFi, run signal discovery, and wire the relay — for when
# full-headless is impractical (figuring out how Lynx connects). It binds
# 0.0.0.0:8080, so it's reachable over WiFi, ethernet, or the USB-C gadget.
#
# USB-C gadget: ONE USB-C cable from a laptop both POWERS the Pi 4 and
# makes it a USB-ethernet device — browse to it, no router. Pi 4 USB-C is
# power-in + USB2 OTG; dr_mode=peripheral makes it a gadget. On the boat
# the UPS powers that same port instead (power needs no data partner) and
# the laptop connects over eth/WiFi.
if [ "$HAVE_REPO" = 1 ] && [ -f "$SCRIPT_DIR/pi/config_server.py" ]; then
  log "installing the config UI + USB-C gadget link"

  # mDNS so <hostname>.local resolves over any interface.
  sudo apt install -y avahi-daemon >/dev/null 2>&1 || warn "avahi-daemon install skipped"

  # Enable the USB-C OTG gadget (USB-ethernet). Takes effect after reboot.
  append_if_missing /boot/firmware/config.txt "# SailinGrace USB-C gadget" <<'EOF'

# SailinGrace USB-C gadget (laptop one-cable power + network for setup)
dtoverlay=dwc2,dr_mode=peripheral
EOF
  # cmdline.txt loads only dwc2; g_ether comes from sg-usb-gadget.service,
  # after NetworkManager. Loaded at boot, the gadget enumerates on the laptop
  # before NetworkManager takes usb0, and the link stays one-way (laptop → Pi
  # stalls) until the module is reloaded. Older installs had g_ether here.
  CMDLINE=/boot/firmware/cmdline.txt
  if [ -f "$CMDLINE" ] && grep -q "modules-load=dwc2,g_ether" "$CMDLINE"; then
    log "moving g_ether out of $CMDLINE (loaded by sg-usb-gadget.service now)"
    sudo sed -i 's/modules-load=dwc2,g_ether/modules-load=dwc2/' "$CMDLINE"
  elif [ -f "$CMDLINE" ] && ! grep -q "modules-load=dwc2" "$CMDLINE"; then
    log "adding dwc2 to $CMDLINE"
    if grep -qw rootwait "$CMDLINE"; then
      sudo sed -i 's/\brootwait\b/rootwait modules-load=dwc2/' "$CMDLINE"
    else  # no rootwait token — append to the single cmdline line
      sudo sed -i '1 s/$/ modules-load=dwc2/' "$CMDLINE"
    fi
  fi

  # Fixed gadget MACs, from the Pi's serial: g_ether otherwise picks new ones
  # each boot and the laptop makes a new interface + connection every time.
  SERIAL8=$(tr -d '\0' </proc/device-tree/serial-number 2>/dev/null | tail -c 8)
  if [[ "$SERIAL8" =~ ^[0-9a-fA-F]{8}$ ]]; then
    MAC4=$(echo "$SERIAL8" | tr 'A-F' 'a-f' | sed 's/../&:/g; s/:$//')
    echo "options g_ether dev_addr=02:5a:$MAC4 host_addr=02:5b:$MAC4" \
      | sudo tee /etc/modprobe.d/sg-usb-gadget.conf >/dev/null
  else
    warn "no Pi serial number — the gadget gets random MACs each boot"
  fi
  install_unit "$SCRIPT_DIR/systemd/sg-usb-gadget.service"
  sudo systemctl daemon-reload
  sudo systemctl enable sg-usb-gadget >/dev/null 2>&1 \
    || warn "couldn't enable sg-usb-gadget.service — the USB-C link won't come up"

  # Trixie's NetworkManager ships 85-nm-unmanaged.rules, which marks every
  # USB gadget interface (DEVTYPE=gadget) unmanaged — sg-usb below would
  # never activate and the cable link stays dead. Override it for usb0.
  echo 'SUBSYSTEM=="net", ACTION=="add|change|move", ENV{INTERFACE}=="usb0", ENV{NM_UNMANAGED}="0"' \
    | sudo tee /etc/udev/rules.d/86-sailingrace-usb0.rules >/dev/null

  # Give usb0 a fixed address + DHCP via NetworkManager "shared" so the
  # laptop is leased an address automatically and you browse to a known IP.
  # usb0 only appears after the gadget reboot; the profile auto-activates then.
  if ! nmcli -g NAME connection show 2>/dev/null | grep -qx sg-usb; then
    sudo nmcli connection add type ethernet con-name sg-usb ifname usb0 \
      ipv4.method shared ipv4.addresses 10.55.0.1/24 ipv6.method ignore \
      connection.autoconnect yes >/dev/null 2>&1 \
      || warn "couldn't pre-create the usb0 connection (it'll be created on first plug-in)"
  fi

  # Setup token for the config UI on networks other than the USB-C cable.
  # Root-only; kept across re-runs so a token you've written down stays valid.
  CONFIG_TOKEN_FILE=/etc/sailingrace/config-token
  if ! sudo test -s "$CONFIG_TOKEN_FILE"; then
    log "generating config UI setup token at $CONFIG_TOKEN_FILE"
    sudo install -d -m 0700 /etc/sailingrace
    python3 -c 'import secrets; print(secrets.token_urlsafe(9))' \
      | sudo tee "$CONFIG_TOKEN_FILE" >/dev/null
    sudo chmod 0600 "$CONFIG_TOKEN_FILE"
  fi

  # The config UI service. Runs as root so it can drive nmcli / systemctl /
  # can0 on your behalf from the browser.
  install_unit "$SCRIPT_DIR/pi/sailingrace-config.service"
  sudo systemctl daemon-reload
  sudo systemctl enable --now sailingrace-config \
    || warn "config UI didn't start yet — enabled for next boot"
  log "→ config UI: http://10.55.0.1:8080 (USB-C cable) or http://$(hostname).local:8080"
  log "→ USB-C gadget activates after the reboot below"
fi

# ── 10. SailinGrace on the Pi (combinations A/B, opt-in) ─────────────
# SAILINGRACE_DIR=~/SailinGrace runs that checkout's install_native.sh, which
# installs SailinGrace with an auto-start user unit on :8000. The main repo
# is private, so clone it yourself first (docs/install_rpi.md §5). The user
# unit needs the login user's own systemd session, so this runs only when
# setup runs as that user, not under sudo.
if [ -n "${SAILINGRACE_DIR:-}" ]; then
  if [ ! -f "$SAILINGRACE_DIR/scripts/install_native.sh" ]; then
    warn "SAILINGRACE_DIR=$SAILINGRACE_DIR has no scripts/install_native.sh — SailinGrace not installed"
  elif [ "$(id -un)" != "$RUN_USER" ]; then
    warn "SailinGrace not installed: run setup as $RUN_USER (not under sudo), or run:"
    warn "    bash $SAILINGRACE_DIR/scripts/install_native.sh"
  else
    log "installing SailinGrace from $SAILINGRACE_DIR"
    bash "$SAILINGRACE_DIR/scripts/install_native.sh" \
      || warn "SailinGrace install failed — see the output above; re-run setup to retry"
  fi
fi

# ── done ─────────────────────────────────────────────────────────────

if [ "${SIGNALK_FAILED:-0}" = 1 ]; then
  warn "signalk-server FAILED to install — the relay broker is NOT present."
  warn "→ everything else below was still installed. Once the network is up:"
  warn "    sudo npm install -g signalk-server   # then re-run this script"
fi

cat <<'EOF'

──────────────────────────────────────────────────────────────────────
Setup complete. Next steps (do these manually once):

  1. If this is the first time you ran the script on this SD card,
     REBOOT so the MCP2515 overlay loads:
       sudo reboot

  2. After reboot, verify hardware:
       ip link show can0          # expect state UP
       sudo i2cdetect -y 1        # expect 42 if Waveshare UPS HAT (D)
                                  # is stacked on the GPIO header

  3. First-time signalk-server bootstrap (interactive, ~2 min):
       signalk-server-setup
       # Answers: port 80? NO (keep default 3000). SSL? NO (self-signed
       # cert friction, threat model on a private boat net doesn't
       # justify it). Install as system service via sudo? YES.

  4. Verify the service is up:
       sudo systemctl status signalk.service
       # "Could not parse security config" warnings in the log are
       # NORMAL until step 5 creates security.json. Ignore them.

  5. From your laptop, open the admin UI and create the admin user:
       http://<this-pi>.local:3000/admin
       # First visit prompts for admin username/password. Pick any.
       # This writes ~/.signalk/security.json on the Pi.

  6. In the admin UI, add the can0 connection:
       Server → Connections → Add
         Provider ID: nmea2000      (just a label — pick anything unique)
         Type:        NMEA 2000
         Source:      canboat-js
         Interface:   can0
       Activate. Dashboard "Deltas/sec" should climb if N2K bus is
       connected (zero on the bench is fine).

  7. Allow SailinGrace's WebSocket subscription to read without a
     token — easiest with the global toggle:
       Security → Settings → Allow Readonly: ON → Save
     Verify:
       curl -s http://localhost:3000/signalk/v1/api/vessels/self | head
       # Should return JSON, not "Unauthorized".

  8. On your laptop (NOT the Pi), install SailinGrace — in the SailinGrace
     clone: bash scripts/install_native.sh (or Docker; see install_native.md).
     Set the admin password from the blue banner, then Settings → Network:
       ws://<this-pi>.local:3000/signalk/v1/stream?subscribe=self
     Save — it applies live, no restart.

  NOTE: The raw SignalK delta logger is already enabled and will start
  capturing once signalk-server is up (steps 3-7). It is disk-safe — it
  caps its own size and stops before the SD card fills, so it will not
  crash the Pi. Watch it with:  journalctl -u sailingrace-logger -f

  SIGNAL DISCOVERY: instead of wiring the can0/serial/TCP/UDP source by
  hand in the admin UI (steps 6), you can let the Pi find and configure
  the live source headlessly:
       sudo .venv/bin/python scripts/discover_signals.py scan          # see what's live
       sudo .venv/bin/python scripts/discover_signals.py capture       # record raw for parsing
       sudo .venv/bin/python scripts/discover_signals.py apply --auto   # wire the relay to the best one

  CONFIG UI (easiest for bring-up): after the reboot, plug a USB-C cable
  from your laptop to the Pi's USB-C port — it powers the Pi AND appears as
  a USB-ethernet device. Browse to http://10.55.0.1:8080 to scan/join the
  boat WiFi, run discovery, and wire the relay from a page. Also reachable
  over ethernet/WiFi at http://<this-pi>.local:8080 — there the page asks
  for the setup token below (the USB-C cable needs none).

──────────────────────────────────────────────────────────────────────
EOF
if [ -n "${CONFIG_TOKEN_FILE:-}" ] && sudo test -s "$CONFIG_TOKEN_FILE"; then
  printf '  Config UI setup token (off-cable): \033[1m%s\033[0m\n' "$(sudo cat "$CONFIG_TOKEN_FILE")"
  printf '  (show it again: sudo cat %s)\n\n' "$CONFIG_TOKEN_FILE"
fi
