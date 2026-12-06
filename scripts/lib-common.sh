#!/usr/bin/env bash
# Shared host helper functions for repack, smoke-test, and unit-test scripts.

# Wait for udev to expose loop partition block nodes (p1..p3) after losetup -P
wait_loop_parts() {
  local dev="$1"
  sudo udevadm settle --timeout=10 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if [ -b "${dev}p1" ] && [ -b "${dev}p2" ] && [ -b "${dev}p3" ]; then
      return 0
    fi
    sleep 0.2
  done
  echo "ERROR: Timed out waiting for loop partition nodes ${dev}p1..p3" >&2
  return 1
}

# Zero unused blocks/clusters inside a mounted filesystem (P1 FAT32 / P2 ext2) without touching
# MBR/VBR boot sectors, so compressed QCOW2 and PVE LVM-thin skip previously deleted upstream blocks.
zero_free_space() {
  local mnt="$1"
  local zfile="${mnt}/.rr_zero_fill"
  sudo dd if=/dev/zero of="${zfile}" bs=64K status=none 2>/dev/null || true
  sync
  sudo rm -f "${zfile}"
  sync
  [ ! -e "${zfile}" ] || { echo "ERROR: Failed to remove temporary zero-fill file ${zfile}" >&2; return 1; }
}
