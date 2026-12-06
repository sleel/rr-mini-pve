#!/usr/bin/env bash
# Repacks a compiled RR image into a minimal Jun-style direct-boot image (~195-230 MiB virtual, ~100-120 MiB actual)
# Keeps MBR GRUB (BIOS+UEFI), RR1 (50 MiB), RR2 (50 MiB), and a freshly sized RR3 with ONLY
# zImage-dsm + initrd-dsm (+ optional microcode.img) and permanent direct-boot grub.cfg.

set -euo pipefail

SRC_IMG="${1:?Usage: $0 <src_rr.img> <grub.img.gz> <build-meta.env> <out_mini.img>}"
GRUB_IMG_GZ="${2:?Missing grub.img.gz}"
META_ENV="${3:?Missing build-meta.env}"
OUT_IMG="${4:?Missing output .img path}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-common.sh"

# Metadata variables (MODEL, PLATFORM, DSM_FULL_VER, KVER, KVER_MAJOR, KERNEL,
# RR_VERSION, SATADOM, DSM_CMDLINE_BASE) are imported from build-meta.env.
# shellcheck source=/dev/null
# shellcheck disable=SC2154
source "${META_ENV}"

WORK_TMP="$(mktemp -d)"
LOOP_SRC=""
LOOP_DST=""
LOOP_VER=""

cleanup() {
  set +e
  for M in "${WORK_TMP}/src_p1" "${WORK_TMP}/src_p2" "${WORK_TMP}/src_p3" \
           "${WORK_TMP}/dst_p1" "${WORK_TMP}/dst_p2" "${WORK_TMP}/dst_p3" \
           "${WORK_TMP}/ver_p1" "${WORK_TMP}/ver_p2" "${WORK_TMP}/ver_p3"; do
    mountpoint -q "${M}" 2>/dev/null && sudo umount "${M}"
  done
  [ -n "${LOOP_SRC}" ] && sudo losetup -d "${LOOP_SRC}" 2>/dev/null
  [ -n "${LOOP_DST}" ] && sudo losetup -d "${LOOP_DST}" 2>/dev/null
  [ -n "${LOOP_VER}" ] && sudo losetup -d "${LOOP_VER}" 2>/dev/null
  sudo rm -rf "${WORK_TMP}"
}
trap cleanup EXIT

mkdir -p "${WORK_TMP}"/{src_p1,src_p2,src_p3,dst_p1,dst_p2,dst_p3,ver_p1,ver_p2,ver_p3}

echo "=== [1/5] Preparing base GRUB MBR image ==="
mkdir -p "$(dirname "${OUT_IMG}")"
gzip -dc "${GRUB_IMG_GZ}" >"${OUT_IMG}"

# Read Partition 3 start sector from grub.img MBR (expected: 206848)
P3_START="$(sfdisk -d "${OUT_IMG}" | awk -F'[,= ]+' '/3[[:space:]]*:.*start=/{for(i=1;i<=NF;i++) if($i=="start") print $(i+1)}')"
if [ -z "${P3_START}" ] || ! [[ "${P3_START}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Could not parse Partition 3 start sector from ${OUT_IMG}" >&2
  sfdisk -d "${OUT_IMG}" >&2
  exit 1
fi
echo "Partition 3 start sector: ${P3_START}"

echo "=== [2/5] Mounting source RR image & measuring direct-boot payload ==="
LOOP_SRC="$(sudo losetup -P -f --show --read-only "${SRC_IMG}")"
wait_loop_parts "${LOOP_SRC}"
sudo mount -o ro "${LOOP_SRC}p1" "${WORK_TMP}/src_p1"
sudo mount -o ro "${LOOP_SRC}p2" "${WORK_TMP}/src_p2"
sudo mount -o ro "${LOOP_SRC}p3" "${WORK_TMP}/src_p3"

[ -s "${WORK_TMP}/src_p3/zImage-dsm" ] || { echo "ERROR: src_p3/zImage-dsm missing" >&2; exit 1; }
[ -s "${WORK_TMP}/src_p3/initrd-dsm" ] || { echo "ERROR: src_p3/initrd-dsm missing" >&2; exit 1; }

PAYLOAD_BYTES=0
for F in zImage-dsm initrd-dsm microcode.img; do
  if [ -f "${WORK_TMP}/src_p3/${F}" ]; then
    SZ="$(stat -c '%s' "${WORK_TMP}/src_p3/${F}")"
    echo "  Payload ${F}: $((SZ / 1048576)) MiB (${SZ} bytes)"
    PAYLOAD_BYTES=$((PAYLOAD_BYTES + SZ))
  fi
done

# Compute clean P3 size: payload + 32 MiB ext4/journal headroom, rounded up to 16 MiB, min 80 MiB
RAW_P3_MB=$(((PAYLOAD_BYTES + 1048575) / 1048576 + 32))
P3_MB=$((((RAW_P3_MB + 15) / 16) * 16))
[ "${P3_MB}" -lt 80 ] && P3_MB=80

P3_SECTORS=$((P3_MB * 2048))
TOTAL_SECTORS=$((P3_START + P3_SECTORS + 2048)) # +1 MiB trailing slack
TOTAL_BYTES=$((TOTAL_SECTORS * 512))
FINAL_IMG_MB=$((TOTAL_BYTES / 1048576))

echo "Target P3 size: ${P3_MB} MiB -> Total mini image size: ${FINAL_IMG_MB} MiB"

echo "=== [3/5] Resizing mini image & MBR Partition 3 ==="
# Resize backing file FIRST so sfdisk allows both shrinking and growing beyond base grub.img size (MBR lives in sector 0)
truncate -s "${TOTAL_BYTES}" "${OUT_IMG}"
printf '%s,%s,83\n' "${P3_START}" "${P3_SECTORS}" | sfdisk --no-reread --force -N 3 "${OUT_IMG}"

echo "=== [4/5] Formatting RR3 & populating minimal direct-boot partitions ==="
LOOP_DST="$(sudo losetup -P -f --show "${OUT_IMG}")"
wait_loop_parts "${LOOP_DST}"

# Disable newer ext4 features (orphan_file/metadata_csum_seed/64bit) for 100% GRUB2 compatibility
sudo mkfs.ext4 -F -m 0 -L "RR3" -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file "${LOOP_DST}p3" \
  || sudo mkfs.ext4 -F -m 0 -L "RR3" -O ^64bit,^metadata_csum "${LOOP_DST}p3"

sudo mount "${LOOP_DST}p1" "${WORK_TMP}/dst_p1"
sudo mount "${LOOP_DST}p2" "${WORK_TMP}/dst_p2"
sudo mount "${LOOP_DST}p3" "${WORK_TMP}/dst_p3"

# P1 (RR1, FAT32): GRUB, EFI, user-config.yml, grub_cksum.syno, GRUB_VER
sudo find "${WORK_TMP}/dst_p1" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
sudo cp -rf "${WORK_TMP}/src_p1/." "${WORK_TMP}/dst_p1/"

# P2 (RR2, ext2): original DSM zImage/rd.gz/GRUB_VER/grub_cksum.syno (keeps synoboot2 checks valid)
sudo find "${WORK_TMP}/dst_p2" -mindepth 1 -maxdepth 1 ! -name 'lost+found' -exec rm -rf {} +
sudo cp -af "${WORK_TMP}/src_p2/." "${WORK_TMP}/dst_p2/"

# P3 (RR3, ext4): ONLY patched DSM kernel + compressed initramfs (+ optional microcode)
sudo cp -f "${WORK_TMP}/src_p3/zImage-dsm" "${WORK_TMP}/dst_p3/"
sudo cp -f "${WORK_TMP}/src_p3/initrd-dsm" "${WORK_TMP}/dst_p3/"
if [ -f "${WORK_TMP}/src_p3/microcode.img" ]; then
  sudo cp -f "${WORK_TMP}/src_p3/microcode.img" "${WORK_TMP}/dst_p3/"
fi

# Finalize DSM cmdline (for 4.4 kernels like DS920+, add shrunk dom_szmax without duplicating synoboot_satadom)
FINAL_CMDLINE="${DSM_CMDLINE_BASE}"
if [ "${KVER_MAJOR:-4}" -lt 5 ]; then
  if ! echo " ${FINAL_CMDLINE} " | grep -q ' synoboot_satadom='; then
    FINAL_CMDLINE="${FINAL_CMDLINE} synoboot_satadom=${SATADOM:-2}"
  fi
  DOM_SZMAX=$((FINAL_IMG_MB + 64))
  FINAL_CMDLINE="${FINAL_CMDLINE} dom_szmax=${DOM_SZMAX}"
fi

# Write permanent Jun-style direct-boot grub.cfg (auto-detects UEFI/BIOS via grub_platform)
sudo tee "${WORK_TMP}/dst_p1/boot/grub/grub.cfg" >/dev/null <<EOF
set timeout="1"
set timeout_style="menu"
set default="direct"

if [ x"\${feature_menuentry_id}" = xy ]; then
  menuentry_id_option="--id"
else
  menuentry_id_option=""
fi
export menuentry_id_option

function load_video {
  if [ x"\${feature_all_video_module}" = xy ]; then
    insmod all_video
  else
    insmod efi_gop
    insmod efi_uga
    insmod ieee1275_fb
    insmod vbe
    insmod vga
    insmod video_bochs
    insmod video_cirrus
  fi
}

if loadfont \${prefix}/fonts/unicode.pf2; then
  set gfxmode=auto
  load_video
  insmod gfxterm
  terminal_output gfxterm
fi

if serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1; then
  terminal_input --append serial
  terminal_output --append serial
fi

set color_normal=white/black
set menu_color_normal=light-cyan/black
set menu_color_highlight=black/cyan

if [ "\${grub_platform}" = "efi" ]; then
  set efi_opt="withefi"
else
  set efi_opt="noefi"
fi

insmod part_msdos
insmod part_gpt
insmod ext2
search --set=root --label "RR3" --no-floppy
set MCI=""
if [ -e /microcode.img ]; then
  set MCI="/microcode.img"
fi

menuentry 'Boot ${MODEL} DSM ${DSM_FULL_VER} (rr-mini-pve Direct / ${KERNEL})' \${menuentry_id_option} direct {
  set gfxpayload=keep
  echo "================================================================"
  echo " rr-mini-pve (Mini Direct-Boot) | RR v${RR_VERSION}"
  echo " Repo: https://github.com/sleel/rr-mini-pve"
  echo "================================================================"
  echo -n "Boot Time: "; date
  echo ""
  echo "Model:   ${MODEL} (${PLATFORM})"
  echo "Version: DSM ${DSM_FULL_VER} (Kernel ${KVER}, ${KERNEL})"
  echo "Balloon: ${VIRTIO_BALLOON_STATUS:-unknown}"
  echo "MEV:     kvm (Proxmox VE)"
  echo "Cmdline:"
  echo "\${efi_opt} ${FINAL_CMDLINE}"
  echo ""
  echo "Loading DSM kernel..."
  linux /zImage-dsm \${efi_opt} ${FINAL_CMDLINE}
  echo "Loading DSM initramfs..."
  initrd \${MCI} /initrd-dsm
  echo "Booting..."
  echo "Access http://find.synology.com/ to connect the DSM via web."
}

menuentry 'Force re-install ${MODEL} DSM (Junior)' \${menuentry_id_option} junior {
  set gfxpayload=keep
  echo "Booting ${MODEL} in force_junior mode..."
  linux /zImage-dsm \${efi_opt} ${FINAL_CMDLINE} force_junior
  initrd \${MCI} /initrd-dsm
}

menuentry 'Boot ${MODEL} DSM Recovery' \${menuentry_id_option} recovery {
  set gfxpayload=keep
  echo "Booting ${MODEL} in recovery mode..."
  linux /zImage-dsm \${efi_opt} ${FINAL_CMDLINE} force_junior recovery
  initrd \${MCI} /initrd-dsm
}

if [ "\${grub_platform}" = "efi" ]; then
  insmod bli
  menuentry 'UEFI Firmware Settings' \${menuentry_id_option} uefi {
    fwsetup
  }
fi
EOF

# Remove stale grubenv/rsysenv so grub.cfg above is the single source of truth
sudo rm -f "${WORK_TMP}/dst_p1/boot/grub/grubenv" "${WORK_TMP}/dst_p1/boot/grub/rsysenv"

# Zero unused clusters/blocks on inherited P1 (FAT32) & P2 (ext2) to minimize QCOW2 & PVE LVM-thin footprint
zero_free_space "${WORK_TMP}/dst_p1"
zero_free_space "${WORK_TMP}/dst_p2"

sync
for M in "${WORK_TMP}/src_p1" "${WORK_TMP}/src_p2" "${WORK_TMP}/src_p3" \
         "${WORK_TMP}/dst_p1" "${WORK_TMP}/dst_p2" "${WORK_TMP}/dst_p3"; do
  sudo umount "${M}"
done
sudo losetup -d "${LOOP_SRC}"; LOOP_SRC=""
sudo losetup -d "${LOOP_DST}"; LOOP_DST=""

echo "=== [5/5] Verifying final image filesystems, UEFI/BIOS boot files & cmdline ==="
LOOP_VER="$(sudo losetup -P -f --show --read-only "${OUT_IMG}")"
wait_loop_parts "${LOOP_VER}"
sudo fsck.vfat -n "${LOOP_VER}p1"
sudo e2fsck -fn "${LOOP_VER}p2"
sudo e2fsck -fn "${LOOP_VER}p3"

# Verify partition labels match GRUB search expectations
[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p1")" = "RR1" ] || { echo "ERROR: p1 label != RR1" >&2; exit 1; }
[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p2")" = "RR2" ] || { echo "ERROR: p2 label != RR2" >&2; exit 1; }
[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p3")" = "RR3" ] || { echo "ERROR: p3 label != RR3" >&2; exit 1; }

sudo mount -o ro "${LOOP_VER}p1" "${WORK_TMP}/ver_p1"
sudo mount -o ro "${LOOP_VER}p2" "${WORK_TMP}/ver_p2"
sudo mount -o ro "${LOOP_VER}p3" "${WORK_TMP}/ver_p3"

grep -q 'mev=kvm' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'nomodeset' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'video=efifb:off' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'rr-mini-pve (Mini Direct-Boot)' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'terminal_output gfxterm' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q "syno_hw_version=${MODEL}" "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
if [ "${KVER_MAJOR:-4}" -lt 5 ]; then
  grep -q 'synoboot_satadom=' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
  grep -q 'dom_szmax=' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
fi
[ -s "${WORK_TMP}/ver_p1/EFI/BOOT/BOOTX64.EFI" ] || [ -s "${WORK_TMP}/ver_p1/EFI/BOOT/bootx64.efi" ] || {
  echo "ERROR: Missing UEFI bootloader EFI/BOOT/BOOTX64.EFI on RR1" >&2
  exit 1
}
[ ! -e "${WORK_TMP}/ver_p1/.rr_zero_fill" ] && [ ! -e "${WORK_TMP}/ver_p2/.rr_zero_fill" ] || {
  echo "ERROR: Temporary zero-fill marker leaked into image" >&2
  exit 1
}
[ -s "${WORK_TMP}/ver_p3/zImage-dsm" ]
[ -s "${WORK_TMP}/ver_p3/initrd-dsm" ]
echo "Partition 3 usage summary:"
df -h "${WORK_TMP}/ver_p3"
ls -lh "${WORK_TMP}/ver_p3"

sudo umount "${WORK_TMP}/ver_p1" "${WORK_TMP}/ver_p2" "${WORK_TMP}/ver_p3"
sudo losetup -d "${LOOP_VER}"; LOOP_VER=""

# Append final image metrics to build-meta.env for GitHub Release notes & manifest
{
  echo "FINAL_IMG_MB=$(printf '%q' "${FINAL_IMG_MB}")"
  echo "P3_MB=$(printf '%q' "${P3_MB}")"
  echo "FINAL_CMDLINE=$(printf '%q' "${FINAL_CMDLINE}")"
} >>"${META_ENV}"

echo "=== Mini direct-boot image ready: ${OUT_IMG} (${FINAL_IMG_MB} MiB) ==="
