#!/usr/bin/env bash
# Headless QEMU + OVMF (UEFI) + AHCI SATA + virtio-scsi + virtio-balloon boot smoke test.
# Supports:
#   mode=direct    : verifies OVMF -> GRUB -> RR3 -> zImage-dsm -> initrd-dsm + PVE cmdline
#   mode=buildroot : Boot #1 verifies permanent default direct-boot DSM kernel handoff (no next_entry),
#                    Boot #2 simulates loader-reboot.sh "boot" (next_entry=boot) -> RR Buildroot handoff!

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-common.sh"

MINI_IMG="${1:?Usage: $0 <image.img> <build-meta.env> [timeout_sec] [direct|buildroot] [log_dir]}"
META_ENV="${2:?Missing build-meta.env}"
TIMEOUT_SEC="${3:-120}"
BOOT_MODE="${4:-direct}"
LOG_DIR="${5:-}"

# Metadata variables (MODEL, KERNEL, KVER_MAJOR) are imported from build-meta.env.
# shellcheck source=/dev/null
# shellcheck disable=SC2154
source "${META_ENV}"

case "${BOOT_MODE}" in
  direct|buildroot) ;;
  *) echo "ERROR: Invalid BOOT_MODE='${BOOT_MODE}' (expected direct or buildroot)" >&2; exit 1 ;;
esac

WORK_TMP="$(mktemp -d)"
QEMU_PID=""
LOOP_SMOKE=""

cleanup() {
  set +e
  if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null
    sleep 1
    kill -9 "${QEMU_PID}" 2>/dev/null
  fi
  mountpoint -q "${WORK_TMP}/p1" 2>/dev/null && sudo umount "${WORK_TMP}/p1"
  [ -n "${LOOP_SMOKE}" ] && sudo losetup -d "${LOOP_SMOKE}" 2>/dev/null
  sudo rm -rf "${WORK_TMP}"
}
trap cleanup EXIT

# Locate OVMF UEFI firmware on Ubuntu runners
OVMF_ARGS=()
if [ -f /usr/share/OVMF/OVMF_CODE_4M.fd ] && [ -f /usr/share/OVMF/OVMF_VARS_4M.fd ]; then
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "${WORK_TMP}/OVMF_VARS.fd"
  OVMF_ARGS=(
    -drive "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd"
    -drive "if=pflash,format=raw,file=${WORK_TMP}/OVMF_VARS.fd"
  )
elif [ -f /usr/share/OVMF/OVMF_CODE.fd ] && [ -f /usr/share/OVMF/OVMF_VARS.fd ]; then
  cp /usr/share/OVMF/OVMF_VARS.fd "${WORK_TMP}/OVMF_VARS.fd"
  OVMF_ARGS=(
    -drive "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE.fd"
    -drive "if=pflash,format=raw,file=${WORK_TMP}/OVMF_VARS.fd"
  )
elif [ -f /usr/share/ovmf/OVMF.fd ]; then
  OVMF_ARGS=(-bios /usr/share/ovmf/OVMF.fd)
else
  echo "ERROR: OVMF UEFI firmware not found (install ovmf package)" >&2
  exit 1
fi

# Prefer KVM when available on runner, gracefully fall back to TCG software emulation
ACCEL_ARGS=(-accel tcg -cpu max)
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  ACCEL_ARGS=(-enable-kvm -cpu host)
  echo "QEMU mode: KVM hardware virtualization"
else
  echo "QEMU mode: TCG software emulation (no /dev/kvm)"
fi

# Boot a writable temporary copy so the release artifact remains untouched, plus a dummy 16 MiB virtio-scsi data disk
cp "${MINI_IMG}" "${WORK_TMP}/boot.img"
truncate -s 16M "${WORK_TMP}/data-scsi.img"

run_boot_pass() {
  local pass_name="$1"
  local grub_marker="$2"
  local init_regex="$3"
  local serial_log="${WORK_TMP}/serial-${pass_name}.log"
  local qemu_err="${WORK_TMP}/qemu-${pass_name}.err"
  : >"${serial_log}"

  echo "=== Starting QEMU UEFI boot pass [${pass_name}] for ${MODEL} (${KERNEL}, timeout=${TIMEOUT_SEC}s) ==="
  qemu-system-x86_64 \
    "${ACCEL_ARGS[@]}" \
    -machine q35 \
    -smp 2 \
    -m 2048 \
    "${OVMF_ARGS[@]}" \
    -device ich9-ahci,id=ahci0 \
    -drive "if=none,id=bootdisk,format=raw,cache=writethrough,file=${WORK_TMP}/boot.img" \
    -device ide-hd,drive=bootdisk,bus=ahci0.0,bootindex=1 \
    -device virtio-scsi-pci,id=scsi0 \
    -drive "if=none,id=datadisk,format=raw,cache=unsafe,file=${WORK_TMP}/data-scsi.img" \
    -device scsi-hd,drive=datadisk,bus=scsi0.0 \
    -device virtio-balloon-pci,id=balloon0 \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0 \
    -display none \
    -monitor none \
    -no-reboot \
    -serial "file:${serial_log}" \
    2>"${qemu_err}" &
  QEMU_PID=$!

  local passed=0
  local failed_reason=""
  local elapsed=0

  while [ "${elapsed}" -lt "${TIMEOUT_SEC}" ]; do
    if grep -Eq 'Initramfs unpacking failed|Kernel panic - not syncing|VFS: Unable to mount root' "${serial_log}"; then
      failed_reason="Fatal kernel/initramfs error detected in serial log"
      break
    fi
    if grep -Eq 'error: unknown filesystem|error: file .* not found|grub>' "${serial_log}"; then
      failed_reason="GRUB failed to load kernel/initrd from RR3"
      break
    fi

    if grep -q "${grub_marker}" "${serial_log}" \
       && grep -q 'Linux version ' "${serial_log}" \
       && grep -Eq "${init_regex}" "${serial_log}"; then
      passed=1
      break
    fi

    if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
      failed_reason="QEMU exited unexpectedly before reaching kernel/init handoff"
      break
    fi

    sleep 1
    elapsed=$((elapsed + 1))
  done

  if [ -n "${QEMU_PID}" ] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
    QEMU_PID=""
  fi

  echo "--- [${pass_name}] Serial console output (first 80 lines) ---"
  head -n 80 "${serial_log}" || true
  echo "--- [${pass_name}] Serial console output (last 60 lines) ---"
  tail -n 60 "${serial_log}" || true
  if [ -s "${qemu_err}" ]; then
    echo "--- [${pass_name}] QEMU stderr ---"
    cat "${qemu_err}"
  fi
  if [ -n "${LOG_DIR}" ]; then
    mkdir -p "${LOG_DIR}"
    cp -f "${serial_log}" "${LOG_DIR}/smoke-${pass_name}.serial.log" || true
    [ -s "${qemu_err}" ] && cp -f "${qemu_err}" "${LOG_DIR}/smoke-${pass_name}.stderr.log" || true
  fi

  if [ "${passed}" -ne 1 ]; then
    echo "ERROR: QEMU UEFI smoke test [${pass_name}] FAILED after ${elapsed}s: ${failed_reason:-timed out}" >&2
    exit 1
  fi

  LAST_SERIAL_LOG="${serial_log}"
  echo "=== QEMU pass [${pass_name}] PASSED in ${elapsed}s ==="
}

# Pass 1: Verify directboot -> DSM kernel + PVE cmdline handoff
run_boot_pass \
  "dsm-direct" \
  "Loading DSM kernel" \
  'Freeing unused kernel|Run /init as init process|START /linuxrc|linuxrc\.syno|Unpacking initramfs|Trying to unpack rootfs'

# Verify rr-mini-pve banner rendered on boot & kernel received full PVE cmdline
# Case-insensitive match handles both x86 "Command line:" and "Kernel command line:"
grep -q 'rr-mini-pve' "${LAST_SERIAL_LOG}" || { echo "ERROR: Boot serial output missing rr-mini-pve branding" >&2; exit 1; }
grep -iq 'command line:.*withefi' "${LAST_SERIAL_LOG}" || { echo "ERROR: Kernel cmdline missing withefi" >&2; exit 1; }
grep -iq 'command line:.*mev=kvm' "${LAST_SERIAL_LOG}" || { echo "ERROR: Kernel cmdline missing mev=kvm" >&2; exit 1; }
grep -iq 'command line:.*nomodeset' "${LAST_SERIAL_LOG}" || { echo "ERROR: Kernel cmdline missing nomodeset" >&2; exit 1; }
grep -iq 'command line:.*video=efifb:off' "${LAST_SERIAL_LOG}" || { echo "ERROR: Kernel cmdline missing video=efifb:off" >&2; exit 1; }
grep -iq "command line:.*syno_hw_version=${MODEL}" "${LAST_SERIAL_LOG}" || { echo "ERROR: Kernel cmdline missing syno_hw_version=${MODEL}" >&2; exit 1; }
if [ "${KVER_MAJOR:-4}" -lt 5 ]; then
  grep -iq 'command line:.*synoboot_satadom=' "${LAST_SERIAL_LOG}" || { echo "ERROR: 4.4 kernel cmdline missing synoboot_satadom" >&2; exit 1; }
  grep -iq 'command line:.*dom_szmax=' "${LAST_SERIAL_LOG}" || { echo "ERROR: 4.4 kernel cmdline missing dom_szmax" >&2; exit 1; }
fi

# Pass 2 (Buildroot edition only): Simulate `loader-reboot.sh "boot"` by setting next_entry="boot" in temp boot.img
if [ "${BOOT_MODE}" = "buildroot" ]; then
  mkdir -p "${WORK_TMP}/p1"
  LOOP_SMOKE="$(sudo losetup -P -f --show "${WORK_TMP}/boot.img")"
  wait_loop_parts "${LOOP_SMOKE}"
  sudo mount "${LOOP_SMOKE}p1" "${WORK_TMP}/p1"
  sudo grub-editenv "${WORK_TMP}/p1/boot/grub/grubenv" set next_entry="boot"
  sync
  sudo umount "${WORK_TMP}/p1"
  sudo losetup -d "${LOOP_SMOKE}"; LOOP_SMOKE=""

  run_boot_pass \
    "rr-buildroot" \
    "Loading kernel" \
    'Freeing unused kernel|Run /init as init process|Unpacking initramfs|Trying to unpack rootfs|Welcome to RR|\[RR '
  grep -iq 'command line:.*root=/dev/ram' "${LAST_SERIAL_LOG}" || { echo "ERROR: Buildroot cmdline missing root=/dev/ram" >&2; exit 1; }
fi

echo "=== All QEMU UEFI smoke tests PASSED for ${MODEL} (${KERNEL}, mode=${BOOT_MODE}) ==="
