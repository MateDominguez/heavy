#!/usr/bin/env bash
# Install the system half of memory-policy (needs root): copies memory-policy/system/etc/* to /etc with backups.
# Applies live: MemoryLow on user.slice / user-1000.slice / user@1000.service, and the new earlyoom arguments.
# Applies at the next boot (on purpose, not live): zram off, zswap on, swap sysctls. Turning zram off live would
# need its ~8 GB swapped back in, and zswap in front of an active zram compresses pages twice.
# /swap.img is not touched: hibernation resumes from it (resume_offset on the kernel cmdline).
# usage: sudo ./install-system.sh
set -euo pipefail
[[ $(id -u) == 0 ]] || { echo "run as root" >&2; exit 1; }
SRC=$(cd "$(dirname "$0")/system" && pwd)
BK=/var/backups/memory-policy-$(date +%Y%m%d-%H%M%S)
mkdir -p "$BK"

install_file() {  # relative path under etc/
  local rel=$1 dst=/$1
  if [[ -e $dst ]]; then mkdir -p "$BK/${rel%/*}"; cp -a "$dst" "$BK/$rel"; fi
  install -D -m 644 "$SRC/$rel" "$dst"
  echo "installed $dst"
}

cd "$SRC"
while IFS= read -r f; do install_file "${f#./}"; done < <(find . -type f | sort)

# 99-zram.conf is replaced by 99-swap.conf; removing it changes nothing live (sysctls are not re-applied here).
if [[ -e /etc/sysctl.d/99-zram.conf ]]; then
  mkdir -p "$BK/etc/sysctl.d"; mv /etc/sysctl.d/99-zram.conf "$BK/etc/sysctl.d/"; echo "removed /etc/sysctl.d/99-zram.conf"
fi

systemctl daemon-reload
systemctl restart earlyoom
echo "backups in $BK"

# Check: with the new zram-generator.conf the generator must create no zram device at the next boot.
out=$(mktemp -d)
/usr/lib/systemd/system-generators/zram-generator "$out" "$out" "$out" 2>/dev/null || true
if find "$out" -name '*zram*' | grep -q .; then echo "WARNING: zram-generator still creates a device"; else echo "zram-generator: no device at next boot"; fi
rm -rf "$out"
