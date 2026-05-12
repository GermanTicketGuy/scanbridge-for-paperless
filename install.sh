#!/bin/bash
# scanbridge-for-paperless installer
# Tested on Raspberry Pi OS Lite (Trixie, 32-bit armhf)
#
# What this script does:
#   1. Installs APT dependencies (sane, curl, img2pdf, tcmalloc, ...)
#   2. Downloads & installs Epson's epsonscan2 driver + non-free plugin
#   3. Disables conflicting SANE backends (epsonds, epson2)
#   4. Sets up LD_PRELOAD globally for tcmalloc workaround
#   5. Installs scan-doc and scan-watch to /usr/local/bin
#   6. Installs systemd units (scan-watch service + healthcheck timer)
#   7. Generates /etc/scanbridge.env from template
#
# Usage: sudo ./install.sh
#
# After installation, edit /etc/scanbridge.env with your Paperless URL and
# token, then: sudo systemctl start scan-watch

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$EUID" -ne 0 ]; then
  echo "Please run as root (sudo ./install.sh)"
  exit 1
fi

# -------------------------------------------------------------------------
# Sanity checks
# -------------------------------------------------------------------------
echo "==> Checking environment..."

ARCH=$(dpkg --print-architecture)
if [ "$ARCH" != "armhf" ]; then
  echo "WARNING: Your dpkg architecture is '$ARCH', but Epson's plugin only"
  echo "         ships as armv7l (armhf) or amd64. This installer was tested"
  echo "         on armhf userspace. Continue at your own risk."
  read -rp "Continue anyway? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || exit 1
fi

if ! command -v lsusb >/dev/null 2>&1; then
  apt-get install -y usbutils
fi

if ! lsusb | grep -qi "epson"; then
  echo "WARNING: No Epson USB device detected. Plug in the scanner before continuing."
  read -rp "Continue anyway? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || exit 1
fi

# -------------------------------------------------------------------------
# APT dependencies
# -------------------------------------------------------------------------
echo "==> Installing system packages..."
apt-get update
apt-get install -y \
  sane-utils \
  curl \
  wget \
  img2pdf \
  poppler-utils \
  libtcmalloc-minimal4t64 \
  libqt5widgets5t64 libqt5gui5t64 libqt5network5t64 libqt5core5t64

# -------------------------------------------------------------------------
# Epson epsonscan2 driver
# -------------------------------------------------------------------------
EPSON_VERSION="6.7.80.0"
EPSON_URL="https://download3.ebz.epson.net/dsc/f/03/00/17/08/16/ec9aaa15e4cc6ae6bb906ce999595644426ad2c8/epsonscan2-bundle-${EPSON_VERSION}.armv7l.deb.tar.gz"
EPSON_TARBALL="epsonscan2-bundle-${EPSON_VERSION}.armv7l.deb.tar.gz"

if [ ! -d "/usr/lib/arm-linux-gnueabihf/epsonscan2" ]; then
  echo "==> Downloading Epson driver bundle..."
  TMPDL=$(mktemp -d)
  cd "$TMPDL"
  wget -q --show-progress "$EPSON_URL"
  tar xzf "$EPSON_TARBALL"
  cd "epsonscan2-bundle-${EPSON_VERSION}.armv7l.deb"
  echo "==> Installing Epson driver (license + non-free plugin)..."
  # install.sh in the bundle is interactive — accept license and plugin
  yes | ./install.sh
  cd /
  rm -rf "$TMPDL"
else
  echo "==> Epson driver already installed, skipping download."
fi

# -------------------------------------------------------------------------
# SANE backend conflicts
# -------------------------------------------------------------------------
echo "==> Disabling conflicting SANE backends (epsonds, epson2)..."
sed -i 's/^epsonds/#epsonds/' /etc/sane.d/dll.conf || true
sed -i 's/^epson2/#epson2/'  /etc/sane.d/dll.conf || true
sed -i 's/^epson$/#epson/'   /etc/sane.d/dll.conf || true

# -------------------------------------------------------------------------
# tcmalloc workaround
# -------------------------------------------------------------------------
TCMALLOC_PATH=$(find /usr/lib -name 'libtcmalloc_minimal.so.4' 2>/dev/null | head -1)
if [ -z "$TCMALLOC_PATH" ]; then
  echo "ERROR: libtcmalloc_minimal.so.4 not found after install. Aborting."
  exit 1
fi
echo "==> tcmalloc path: $TCMALLOC_PATH"

if ! grep -q "LD_PRELOAD=.*libtcmalloc" /etc/environment; then
  echo "==> Adding LD_PRELOAD to /etc/environment..."
  echo "LD_PRELOAD=$TCMALLOC_PATH" >> /etc/environment
fi

# -------------------------------------------------------------------------
# User must be in scanner group for USB access
# -------------------------------------------------------------------------
TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || echo "")}"
if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
  echo "==> Adding $TARGET_USER to scanner group..."
  usermod -aG scanner "$TARGET_USER"

  # Patch the service to run as that user
  sed -i "s/^User=.*/User=$TARGET_USER/" "${REPO_DIR}/systemd/scan-watch.service"
fi

# -------------------------------------------------------------------------
# Scripts
# -------------------------------------------------------------------------
echo "==> Installing scripts to /usr/local/bin..."
install -m 0755 "${REPO_DIR}/scripts/scan-doc"   /usr/local/bin/scan-doc
install -m 0755 "${REPO_DIR}/scripts/scan-watch" /usr/local/bin/scan-watch

# -------------------------------------------------------------------------
# systemd units
# -------------------------------------------------------------------------
echo "==> Installing systemd units..."
install -m 0644 "${REPO_DIR}/systemd/scan-watch.service"           /etc/systemd/system/
install -m 0644 "${REPO_DIR}/systemd/scanner-healthcheck.service"  /etc/systemd/system/
install -m 0644 "${REPO_DIR}/systemd/scanner-healthcheck.timer"    /etc/systemd/system/
systemctl daemon-reload

# -------------------------------------------------------------------------
# Config
# -------------------------------------------------------------------------
if [ ! -f /etc/scanbridge.env ]; then
  echo "==> Creating /etc/scanbridge.env from template..."
  install -m 0600 "${REPO_DIR}/.env.example" /etc/scanbridge.env
  chown root:root /etc/scanbridge.env
else
  echo "==> /etc/scanbridge.env already exists, leaving as-is."
fi

# -------------------------------------------------------------------------
# Done
# -------------------------------------------------------------------------
cat <<EOF

================================================================
 scanbridge-for-paperless installed successfully.
================================================================

Next steps:

  1. Edit /etc/scanbridge.env and set PAPERLESS_URL + PAPERLESS_TOKEN
     (get a token in Paperless: Settings > API Tokens)

       sudo nano /etc/scanbridge.env

  2. Verify the scanner is detected:

       scanimage -L

     You should see something like:
       device 'epsonscan2:DS-530:...' is a EPSON DS-530 ...

  3. Test a single scan manually (place a sheet in the ADF first):

       scan-doc

  4. Enable continuous scanning:

       sudo systemctl enable --now scan-watch
       sudo systemctl enable --now scanner-healthcheck.timer

  5. Watch logs:

       journalctl -u scan-watch -f

If you added yourself to the 'scanner' group, log out and back in.

EOF
