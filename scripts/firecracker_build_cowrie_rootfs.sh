#!/usr/bin/env bash
# Build a Cowrie-enabled Ubuntu rootfs for Firecracker under images/

set -euo pipefail

# Cleanup handler - always called on exit to unmount mounts
cleanup() {
  local exit_code=$?
  echo "[build-cowrie] Cleanup handler invoked (exit code: $exit_code)"

  # Force unmount all bind mounts
  sudo umount -lf "${ROOTFS_DIR}/dev/pts" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/shm" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/mqueue" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/proc" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/sys" 2>/dev/null || true
  sudo umount -lf "${MNT_DIR}" 2>/dev/null || true

  return $exit_code
}
trap cleanup EXIT

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="${ROOT_DIR}/images"
ROOTFS_DIR="${WORK_DIR}/cowrie-rootfs"
TARBALL="${WORK_DIR}/ubuntu-jammy-core-cloudimg-amd64-root.tar.gz"
EXT4_IMG="${WORK_DIR}/cowrie.ext4"
MNT_DIR="${WORK_DIR}/mnt"

JAMMY_URL="https://partner-images.canonical.com/core/jammy/current/ubuntu-jammy-core-cloudimg-amd64-root.tar.gz"

log() { echo "[build-cowrie] $*"; }
run() { echo "+ $*"; "$@"; }

LOG_FILE="${ROOT_DIR}/scripts/build_cowrie_rootfs.txt"
mkdir -p "${WORK_DIR}"
exec 1> >(tee "$LOG_FILE")
exec 2>&1

# Ensure host has a functional PTY subsystem for sudo prompts
if ! mountpoint -q /dev/pts; then
  log "/dev/pts not mounted on host; mounting devpts to allow sudo PTY allocation."
  sudo mount -t devpts devpts /dev/pts || true
fi

mkdir -p "${WORK_DIR}"

log "Working directory: ${WORK_DIR}"

if [ ! -f "${TARBALL}" ]; then
  log "Downloading Ubuntu Jammy minimal rootfs."
  run wget -O "${TARBALL}" "${JAMMY_URL}"
else
  log "Found existing tarball: ${TARBALL}"
fi

if [ -d "${ROOTFS_DIR}" ]; then
  log "Removing existing rootfs directory for clean rebuild."
  sudo rm -rf "${ROOTFS_DIR}"
fi
log "Extracting rootfs to ${ROOTFS_DIR}."
run mkdir -p "${ROOTFS_DIR}"
run sudo tar -xzf "${TARBALL}" -C "${ROOTFS_DIR}"

# Ensure DNS works in chroot
log "Copying resolver config into rootfs."
run sudo mkdir -p "${ROOTFS_DIR}/etc"
run sudo cp /etc/resolv.conf "${ROOTFS_DIR}/etc/resolv.conf"

log "Bind mounting /dev, /proc, and /sys into rootfs."
run sudo mount --bind /dev "${ROOTFS_DIR}/dev" || true
run sudo mount --bind /proc "${ROOTFS_DIR}/proc" || true
run sudo mount --bind /sys "${ROOTFS_DIR}/sys" || true

PROVISION_SCRIPT="${ROOTFS_DIR}/root/provision_cowrie.sh"
log "Writing provisioning script inside the rootfs."
run sudo mkdir -p "${ROOTFS_DIR}/root"
cat <<'PROV' | sudo tee "${PROVISION_SCRIPT}" >/dev/null
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# Ensure /dev/null exists and is writable (fixes apt-key writing errors)
if [ ! -e /dev/null ]; then
  mknod -m 666 /dev/null c 1 3 || true
fi
chmod 666 /dev/null || true

# Base packages and tools
apt-get update || true
apt-get install -y gpgv || true
apt-get update
apt-get install -y \
  ca-certificates \
  apt-transport-https \
  curl \
  gnupg \
  gpgv \
  systemd systemd-sysv dbus \
  python3 \
  python3-venv \
  python3-pip \
  python3-dev \
  build-essential \
  libssl-dev \
  libffi-dev \
  git \
  vim \
  netbase \
  tzdata

if ! id cowrie >/dev/null 2>&1; then
  useradd -m cowrie
fi

# Test network connectivity before running git clone (using bash /dev/tcp)
echo "[provision] Testing network connectivity to github.com."
if timeout 5 bash -c '</dev/tcp/github.com/443' 2>/dev/null; then
  echo "[provision] Network test passed."
else
  echo "[provision] WARNING: Could not reach github.com git clone may fail."
fi

# Force-remove any existing /home/cowrie/cowrie directory before cloning
rm -rf /home/cowrie/cowrie

# Clone cowrie as the cowrie user
su - cowrie -c "git clone --depth 1 https://github.com/cowrie/cowrie.git"

# Create venv and install requirements using absolute paths 
if [ ! -d /home/cowrie/cowrie/cowrie-env ]; then
  su - cowrie -c "python3 -m venv /home/cowrie/cowrie/cowrie-env"
fi

su - cowrie -c "/home/cowrie/cowrie/cowrie-env/bin/pip install --upgrade pip wheel setuptools"
su - cowrie -c "/home/cowrie/cowrie/cowrie-env/bin/pip install -r /home/cowrie/cowrie/requirements.txt"
su - cowrie -c "/home/cowrie/cowrie/cowrie-env/bin/pip install -e /home/cowrie/cowrie"
su - cowrie -c "ln -sf /home/cowrie/cowrie/cowrie-env/bin/cowrie /home/cowrie/cowrie/bin/cowrie"

# Make cowrie-env/bin/cowrie executable and verify its shebang
chmod +x /home/cowrie/cowrie/cowrie-env/bin/cowrie
head -1 /home/cowrie/cowrie/cowrie-env/bin/cowrie | grep -q "python" || {
  echo "[provision] ERROR: bin/cowrie bad shebang" >&2
  exit 1
}

# Copy default configuration
if [ -f /home/cowrie/cowrie/etc/cowrie.cfg.dist ]; then
  cp -f /home/cowrie/cowrie/etc/cowrie.cfg.dist /home/cowrie/cowrie/etc/cowrie.cfg
fi
chown cowrie:cowrie /home/cowrie/cowrie/etc/cowrie.cfg || true

# Network configuration is handled by kernel ip= parameter in boot-source config

# Systemd service for cowrie (preferred)
mkdir -p /etc/systemd/system
cat >/etc/systemd/system/cowrie.service <<'UNIT'
[Unit]
Description=Cowrie Honeypot
After=network.target
Wants=network.target

[Service]
Type=simple
User=cowrie
WorkingDirectory=/home/cowrie/cowrie
ExecStart=/home/cowrie/cowrie/cowrie-env/bin/twistd -n cowrie
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

if command -v systemctl >/dev/null 2>&1; then
  systemctl enable cowrie.service || true
fi

# Avoid 90s boot delay waiting for /dev/ttyS0 by masking serial-getty@ttyS0
mkdir -p /etc/systemd/system
ln -sf /dev/null /etc/systemd/system/serial-getty@ttyS0.service

# Compatibility rc.local (no-op) Cowrie is managed by systemd
cat > /etc/rc.local <<'EOF'
#!/bin/sh
# Cowrie is managed by systemd (cowrie.service). 
exit 0
EOF

chmod +x /etc/rc.local

# Convenience: create a log directory if used by cowrie
mkdir -p /home/cowrie/cowrie/var/log/cowrie
chown -R cowrie:cowrie /home/cowrie/cowrie/var

# Minimal ssh client tools useful for debugging (optional)
apt-get install -y openssh-client || true

echo "[provision] === SANITY CHECK ==="
echo "[provision] cowrie bin:" && ls -la /home/cowrie/cowrie/bin/
echo "[provision] venv python:" && ls /home/cowrie/cowrie/cowrie-env/bin/python3
echo "[provision] etc/rc.local:" && cat /etc/rc.local
echo "[provision] cowrie.service:" && cat /etc/systemd/system/cowrie.service
echo "[provision] cowrie user:" && grep cowrie /etc/passwd
echo "[provision] === SANITY CHECK DONE ==="

PROV
run sudo chmod +x "${PROVISION_SCRIPT}"

log "Running provisioning inside chroot."
run sudo chroot "${ROOTFS_DIR}" /bin/bash /root/provision_cowrie.sh

# Unmount bind mounts 
log "Unmounting bind mounts from rootfs before packaging."
sudo umount "${ROOTFS_DIR}/proc" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/sys" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/pts" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/shm" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/mqueue" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev" 2>/dev/null || true

# Package to ext4 image
if [ -f "${EXT4_IMG}" ]; then
  log "Removing existing ext4 image for clean rebuild."
  sudo rm -f "${EXT4_IMG}"
fi
log "Creating ext4 image."
sudo mkdir -p "${MNT_DIR}"
dd if=/dev/zero of="${EXT4_IMG}" bs=1M count=2048
mkfs.ext4 -F "${EXT4_IMG}"

log "Copying rootfs into ext4 image."
run sudo mkdir -p "${MNT_DIR}"
run sudo mount -o loop "${EXT4_IMG}" "${MNT_DIR}"
# Avoid crossing into virtual filesystems
run sudo rsync -aHAX -x --delete \
  --exclude 'proc/*' \
  --exclude 'sys/*' \
  --exclude 'run/*' \
  --exclude 'tmp/*' \
  --exclude 'dev/*' \
  "${ROOTFS_DIR}/" "${MNT_DIR}/"

# Ensure required mountpoint directories exist in target
run sudo mkdir -p "${MNT_DIR}/proc" "${MNT_DIR}/sys" "${MNT_DIR}/dev" "${MNT_DIR}/run" "${MNT_DIR}/tmp"
run sudo umount "${MNT_DIR}"

log "Cleaning up mounts."
# Try to unmount nested mounts first, then /dev
sudo umount "${ROOTFS_DIR}/dev/pts" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/shm" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/mqueue" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/proc" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/sys" 2>/dev/null || true

log "Done. Image at: ${EXT4_IMG}"

