#!/usr/bin/env bash
# Build an nginx-enabled Ubuntu Jammy rootfs for Firecracker under images/

set -euo pipefail

cleanup() {
  local exit_code=$?
  echo "[build-nginx] Cleanup handler invoked (exit code: ${exit_code})"
  sudo umount -lf "${ROOTFS_DIR}/dev/pts"       2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/shm"       2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/mqueue"    2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/dev"           2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/proc"          2>/dev/null || true
  sudo umount -lf "${ROOTFS_DIR}/sys"           2>/dev/null || true
  sudo umount -lf "${MNT_DIR}"                  2>/dev/null || true
  return "${exit_code}"
}
trap cleanup EXIT

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="${ROOT_DIR}/images"
ROOTFS_DIR="${WORK_DIR}/nginx-rootfs"
TARBALL="${WORK_DIR}/ubuntu-jammy-core-cloudimg-amd64-root.tar.gz"
EXT4_IMG="${WORK_DIR}/nginx.ext4"
MNT_DIR="${WORK_DIR}/mnt"

JAMMY_URL="https://partner-images.canonical.com/core/jammy/current/ubuntu-jammy-core-cloudimg-amd64-root.tar.gz"

log() { echo "[build-nginx] $*"; }
run() { echo "+ $*"; "$@"; }

LOG_FILE="${ROOT_DIR}/scripts/build_nginx_rootfs.txt"
mkdir -p "${WORK_DIR}"
exec 1> >(tee "$LOG_FILE")
exec 2>&1

if ! mountpoint -q /dev/pts; then
  log "/dev/pts not mounted on host mounting devpts."
  sudo mount -t devpts devpts /dev/pts || true
fi

log "Working directory: ${WORK_DIR}"

if [ ! -f "${TARBALL}" ]; then
  log "Downloading Ubuntu Jammy core tarball."
  run wget -O "${TARBALL}" "${JAMMY_URL}"
else
  log "Ubuntu Jammy tarball already present."
fi

if [ -d "${ROOTFS_DIR}" ]; then
  log "Removing stale rootfs directory."
  run sudo rm -rf "${ROOTFS_DIR}"
fi
run sudo mkdir -p "${ROOTFS_DIR}"
log "Extracting Ubuntu Jammy tarball into ${ROOTFS_DIR}."
run sudo tar -xzf "${TARBALL}" -C "${ROOTFS_DIR}"

log "Copying resolver config into rootfs."
run sudo mkdir -p "${ROOTFS_DIR}/etc"
run sudo cp /etc/resolv.conf "${ROOTFS_DIR}/etc/resolv.conf"

log "Bind-mounting /dev, /proc, /sys into rootfs."
run sudo mount --bind /dev   "${ROOTFS_DIR}/dev"  || true
run sudo mount --bind /proc  "${ROOTFS_DIR}/proc" || true
run sudo mount --bind /sys   "${ROOTFS_DIR}/sys"  || true

PROVISION_SCRIPT="${ROOTFS_DIR}/root/provision_nginx.sh"
log "Writing provisioning script to ${PROVISION_SCRIPT}."

sudo tee "${PROVISION_SCRIPT}" > /dev/null << 'PROV'
#!/bin/bash
set -euo pipefail
echo "[provision] Starting nginx provisioning."

export DEBIAN_FRONTEND=noninteractive

if [ ! -e /dev/null ]; then
  mknod -m 666 /dev/null c 1 3 || true
fi
chmod 666 /dev/null || true

echo "[provision] Updating package lists."
apt-get update || true
apt-get install -y gpgv || true
apt-get update

echo "[provision] Installing nginx and system packages."
apt-get install -y \
    nginx \
    curl \
    ca-certificates \
    wget \
    systemd \
    systemd-sysv \
    dbus \
    iproute2 \
    iptables \
    netbase \
    tzdata
apt-get clean
rm -rf /var/lib/apt/lists/*

echo "[provision] nginx installed."
nginx -v

cat > /etc/nginx/sites-available/baseline << 'NGINXCONF'
server {
    listen 0.0.0.0:8080 default_server;
    server_name _;

    access_log  off;
    error_log   /dev/null;

    keepalive_timeout 65;

    location / {
        default_type text/plain;
        return 200 'ok\n';
    }

    location /health {
        default_type text/plain;
        return 200 'healthy\n';
    }
}
NGINXCONF

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/baseline /etc/nginx/sites-enabled/baseline

nginx -t
echo "[provision] nginx config verified."

mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/firecracker.conf << 'DROPIN'
[Service]
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
DROPIN

ln -sf /dev/null /etc/systemd/system/serial-getty@ttyS0.service

if command -v systemctl >/dev/null 2>&1; then
    systemctl enable nginx.service || true
fi

cat > /etc/rc.local << 'EOF'
#!/bin/sh
# Compatibility rc.local (no-op), nginx is managed by systemd.
exit 0
EOF
chmod +x /etc/rc.local

rm -f /etc/netplan/*.yaml 2>/dev/null || true

echo "[provision] === SANITY CHECK ==="
echo "[provision] nginx binary:"   && which nginx && nginx -v
echo "[provision] site config:"    && cat /etc/nginx/sites-available/baseline
echo "[provision] sites-enabled:"  && ls -la /etc/nginx/sites-enabled/
echo "[provision] drop-in:"        && cat /etc/systemd/system/nginx.service.d/firecracker.conf
echo "[provision] rc.local:"       && cat /etc/rc.local
echo "[provision] enabled units:"  && ls /etc/systemd/system/multi-user.target.wants/ 2>/dev/null || true
echo "[provision] === SANITY CHECK DONE ==="
PROV

run sudo chmod +x "${PROVISION_SCRIPT}"

log "Running provisioning inside chroot."
run sudo chroot "${ROOTFS_DIR}" /bin/bash /root/provision_nginx.sh

log "Unmounting bind mounts from rootfs before packaging."
sudo umount "${ROOTFS_DIR}/proc"          2>/dev/null || true
sudo umount "${ROOTFS_DIR}/sys"           2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/pts"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/shm"       2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/mqueue"    2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev/hugepages" 2>/dev/null || true
sudo umount "${ROOTFS_DIR}/dev"           2>/dev/null || true

IMAGE_SIZE_MB=512

log "Creating ${IMAGE_SIZE_MB} MB ext4 image at ${EXT4_IMG}."
if [ -f "${EXT4_IMG}" ]; then
  run sudo rm -f "${EXT4_IMG}"
fi
run sudo dd if=/dev/zero of="${EXT4_IMG}" bs=1M count="${IMAGE_SIZE_MB}" status=progress
run sudo mkfs.ext4 -F "${EXT4_IMG}"

log "Mounting ext4 image and copying rootfs."
run sudo mkdir -p "${MNT_DIR}"
run sudo mount -o loop "${EXT4_IMG}" "${MNT_DIR}"
run sudo rsync -aHAX -x --delete \
  --exclude 'proc/*' \
  --exclude 'sys/*' \
  --exclude 'run/*' \
  --exclude 'tmp/*' \
  --exclude 'dev/*' \
  "${ROOTFS_DIR}/" "${MNT_DIR}/"
run sudo mkdir -p "${MNT_DIR}/proc" "${MNT_DIR}/sys" "${MNT_DIR}/dev" \
                  "${MNT_DIR}/run"  "${MNT_DIR}/tmp"
sudo umount "${MNT_DIR}"

sudo rm -f "${PROVISION_SCRIPT}"

log "nginx rootfs build complete."
log "Image: ${EXT4_IMG}  ($(du -sh "${EXT4_IMG}" | cut -f1))"