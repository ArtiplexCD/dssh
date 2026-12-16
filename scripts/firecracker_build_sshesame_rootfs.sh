#!/usr/bin/env bash
# Build an sshesame-enabled Ubuntu rootfs for Firecracker under images/

set -euo pipefail

SSHESAME_VERSION="v0.0.39"
SSHESAME_BINARY_URL="https://github.com/jaksi/sshesame/releases/download/${SSHESAME_VERSION}/sshesame-linux-amd64"

cleanup() {
  local exit_code=$?
  echo "[build-sshesame] Cleanup handler invoked (exit code: $exit_code)"

  sudo umount -lf "${ROOTFS_DIR}/dev/pts"      2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/shm"      2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/mqueue"   2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev"          2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/proc"         2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/sys"          2>/dev/null || true
  sudo umount -lf "${MNT_DIR}"                 2>/dev/null || true

  return $exit_code
}
trap cleanup EXIT

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="${ROOT_DIR}/images"
ROOTFS_DIR="${WORK_DIR}/sshesame-rootfs"
TARBALL="${WORK_DIR}/ubuntu-jammy-core-cloudimg-amd64-root-sshesame.tar.gz"
EXT4_IMG="${WORK_DIR}/sshesame.ext4"
MNT_DIR="${WORK_DIR}/mnt"

JAMMY_URL="https://partner-images.canonical.com/core/jammy/current/ubuntu-jammy-core-cloudimg-amd64-root.tar.gz"

log() { echo "[build-sshesame] $*"; }
run() { echo "+ $*"; "$@"; }

LOG_FILE="${ROOT_DIR}/scripts/build_sshesame_rootfs.txt"
mkdir -p "${WORK_DIR}"
exec 1> >(tee "$LOG_FILE")
exec 2>&1

if ! mountpoint -q /dev/pts; then
  log "/dev/pts not mounted on host; mounting devpts."
  sudo mount -t devpts devpts /dev/pts || true
fi

log "Working directory: ${WORK_DIR}"
log "sshesame version:  ${SSHESAME_VERSION}"
log "Binary URL:        ${SSHESAME_BINARY_URL}"

if [ ! -f "${TARBALL}" ]; then
  log "Downloading Ubuntu Jammy minimal rootfs."
  run wget -O "${TARBALL}" "${JAMMY_URL}"
else
  log "Found existing tarball: ${TARBALL}"
fi

if [ -d "${ROOTFS_DIR}" ]; then
  log "Removing existing sshesame rootfs directory for clean rebuild."
  sudo rm -rf "${ROOTFS_DIR}"
fi
log "Extracting rootfs to ${ROOTFS_DIR}."
run mkdir -p "${ROOTFS_DIR}"
run sudo tar -xzf "${TARBALL}" -C "${ROOTFS_DIR}"

log "Copying resolver config into rootfs."
run sudo mkdir -p "${ROOTFS_DIR}/etc"
run sudo cp /etc/resolv.conf "${ROOTFS_DIR}/etc/resolv.conf"

log "Bind-mounting /dev, /proc, /sys into rootfs."
run sudo mount --bind /dev   "${ROOTFS_DIR}/dev"  || true
run sudo mount --bind /proc  "${ROOTFS_DIR}/proc" || true
run sudo mount --bind /sys   "${ROOTFS_DIR}/sys"  || true

PROVISION_SCRIPT="${ROOTFS_DIR}/root/provision_sshesame.sh"
log "Writing provisioning script inside the rootfs."
run sudo mkdir -p "${ROOTFS_DIR}/root"

cat <<PROV | sudo tee "${PROVISION_SCRIPT}" >/dev/null
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

if [ ! -e /dev/null ]; then
  mknod -m 666 /dev/null c 1 3 || true
fi
chmod 666 /dev/null || true

echo "[provision] Updating package lists."
apt-get update || true
apt-get install -y gpgv || true
apt-get update

# Minimal package set — no Python, no build tools needed for sshesame
# Just enough for a bootable systemd Ubuntu guest + wget to fetch the binary
echo "[provision] Installing minimal system packages."
apt-get install -y \
  ca-certificates \
  wget \
  systemd \
  systemd-sysv \
  dbus \
  netbase \
  tzdata

echo "[provision] Creating sshesame system user."
if ! id sshesame >/dev/null 2>&1; then
  useradd -r -s /sbin/nologin -d /var/lib/sshesame -M sshesame
fi

mkdir -p /var/lib/sshesame
chown sshesame:sshesame /var/lib/sshesame
chmod 700 /var/lib/sshesame

# Do NOT use apt — the Ubuntu package is v0.0~git20210926 (over 3 years old).
echo "[provision] Downloading sshesame ${SSHESAME_VERSION} binary."
if ! timeout 5 bash -c '</dev/tcp/github.com/443' 2>/dev/null; then
  echo "[provision] WARNING: Could not reach github.com; wget may fail."
fi

wget -O /usr/local/bin/sshesame \
  "https://github.com/jaksi/sshesame/releases/download/${SSHESAME_VERSION}/sshesame-linux-amd64"

chmod +x /usr/local/bin/sshesame

echo "[provision] Verifying sshesame binary."
/usr/local/bin/sshesame -h 2>&1 | head -5 || {
  echo "[provision] ERROR: sshesame binary failed to execute" >&2
  exit 1
}

echo "[provision] Writing /etc/sshesame.yaml."
cat > /etc/sshesame.yaml <<'YAML'
server:
  listen_address: 0.0.0.0:2222

  # Fake internal services for direct-tcpip channels (ssh -L)
  tcpip_services:
    25: SMTP
    80: HTTP
    110: POP3
    587: SMTP
    8080: HTTP

logging:
  # Activity logs to stdout so systemd journal captures them.
  # Set to a path here if you want a separate log file inside the VM.
  file: null
  json: true
  timestamps: true
  debug: false

auth:
  no_auth: false
  max_tries: 0
  password_auth:
    enabled: true
    accepted: true
  public_key_auth:
    enabled: true
    accepted: false

ssh_proto:
  version: SSH-2.0-OpenSSH_8.9p1
  banner: null
YAML

chmod 644 /etc/sshesame.yaml

echo "[provision] Writing /etc/systemd/system/sshesame.service."
mkdir -p /etc/systemd/system
cat > /etc/systemd/system/sshesame.service <<'UNIT'
[Unit]
Description=sshesame SSH honeypot
After=network.target
Wants=network.target

[Service]
Type=simple
User=sshesame
ExecStart=/usr/local/bin/sshesame -config /etc/sshesame.yaml -data_dir /var/lib/sshesame
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

if command -v systemctl >/dev/null 2>&1; then
  systemctl enable sshesame.service || true
fi

# ── Mask serial-getty to avoid 90-second boot delay ───────────────────────────
# Without this, systemd waits 90s for ttyS0 before declaring boot complete.
# Same fix applied to the Cowrie rootfs.
ln -sf /dev/null /etc/systemd/system/serial-getty@ttyS0.service

cat > /etc/rc.local <<'EOF'
#!/bin/sh
# Compatibility rc.local (no-op), sshesame is managed by systemd.
exit 0
EOF
chmod +x /etc/rc.local

# Log directory (optional)
mkdir -p /var/log/sshesame
chown sshesame:sshesame /var/log/sshesame

echo "[provision] === SANITY CHECK ==="
echo "[provision] binary:"        && ls -la /usr/local/bin/sshesame
echo "[provision] binary version:" && /usr/local/bin/sshesame -h 2>&1 | head -3 || true
echo "[provision] config:"        && cat /etc/sshesame.yaml
echo "[provision] service:"       && cat /etc/systemd/system/sshesame.service
echo "[provision] rc.local:"      && cat /etc/rc.local
echo "[provision] data_dir:"      && ls -la /var/lib/sshesame
echo "[provision] sshesame user:" && grep sshesame /etc/passwd
echo "[provision] enabled units:" && ls /etc/systemd/system/multi-user.target.wants/ 2>/dev/null || true
echo "[provision] === SANITY CHECK DONE ==="
PROV

run sudo chmod +x "${PROVISION_SCRIPT}"

log "Running provisioning inside chroot."
run sudo chroot "${ROOTFS_DIR}" /bin/bash /root/provision_sshesame.sh

log "Unmounting bind mounts from rootfs before packaging."
sudo umount "${ROOTFS_DIR}/proc"          2>/dev/null || true
sudo umount "${ROOTFS_DIR}/sys"           2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/pts"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/shm"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/mqueue"    2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev"           2>/dev/null || true

# ── Package as ext4 image ─────────────────────────────────────────────────────
# 1024 MB is sufficient, sshesame is a ~20 MB Go binary.
# Cowrie required 2048 MB due to Python dependencies.
if [ -f "${EXT4_IMG}" ]; then
  log "Removing existing ext4 image for clean rebuild."
  sudo rm -f "${EXT4_IMG}"
fi

log "Creating 1024 MB ext4 image."
sudo mkdir -p "${MNT_DIR}"
dd if=/dev/zero of="${EXT4_IMG}" bs=1M count=1024
mkfs.ext4 -F "${EXT4_IMG}"

log "Copying rootfs into ext4 image."
run sudo mkdir -p "${MNT_DIR}"
run sudo mount -o loop "${EXT4_IMG}" "${MNT_DIR}"
run sudo rsync -aHAX -x --delete \
  --exclude 'proc/*' \
  --exclude 'sys/*' \
  --exclude 'run/*' \
  --exclude 'tmp/*' \
  --exclude 'dev/*' \
  "${ROOTFS_DIR}/" "${MNT_DIR}/"

# Ensure required mountpoint directories exist in the image
run sudo mkdir -p \
  "${MNT_DIR}/proc" \
  "${MNT_DIR}/sys" \
  "${MNT_DIR}/dev" \
  "${MNT_DIR}/run" \
  "${MNT_DIR}/tmp"

run sudo umount "${MNT_DIR}"

log "Cleaning up remaining mounts."
sudo umount "${ROOTFS_DIR}/dev/pts"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/shm"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/mqueue"    2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev"           2>/dev/null || true
sudo umount "${ROOTFS_DIR}/proc"          2>/dev/null || true
sudo umount "${ROOTFS_DIR}/sys"           2>/dev/null || true

log "Done. Image at: ${EXT4_IMG}"