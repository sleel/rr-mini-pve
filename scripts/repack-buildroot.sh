#!/usr/bin/env bash
# Repacks a compiled RR image (after upstream `menu.sh onePlatform` + `boot.sh`) into a compact
# single-platform Buildroot image (~860-910 MiB virtual, ~490-530 MiB actual on PVE local-lvm).
# Preserves ALL upstream RR3 top-level files/dirs (excluding dl/lost+found) and writes a clean PVE rsysenv,
# applying only two targeted space trims: dropping the inactive kernel tree and disabled non-system addons.

set -euo pipefail

SRC_IMG="${1:?Usage: $0 <src_rr.img> <grub.img.gz> <build-meta.env> <out_buildroot.img>}"
GRUB_IMG_GZ="${2:?Missing grub.img.gz}"
META_ENV="${3:?Missing build-meta.env}"
OUT_IMG="${4:?Missing output .img path}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-common.sh"

# Metadata variables imported from build-meta.env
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

mkdir -p "${WORK_TMP}"/{src_p1,src_p2,src_p3,dst_p1,dst_p2,dst_p3,ver_p1,ver_p2,ver_p3,stage_p3}

echo "=== [1/5] Preparing base GRUB MBR image ==="
mkdir -p "$(dirname "${OUT_IMG}")"
gzip -dc "${GRUB_IMG_GZ}" >"${OUT_IMG}"

P3_START="$(sfdisk -d "${OUT_IMG}" | awk -F'[,= ]+' '/3[[:space:]]*:.*start=/{for(i=1;i<=NF;i++) if($i=="start") print $(i+1)}')"
if [ -z "${P3_START}" ] || ! [[ "${P3_START}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Could not parse Partition 3 start sector from ${OUT_IMG}" >&2
  sfdisk -d "${OUT_IMG}" >&2
  exit 1
fi
echo "Partition 3 start sector: ${P3_START}"

echo "=== [2/5] Staging RR3 (whole-tree preserve + minimal single-platform trims) ==="
LOOP_SRC="$(sudo losetup -P -f --show --read-only "${SRC_IMG}")"
wait_loop_parts "${LOOP_SRC}"
sudo mount -o ro "${LOOP_SRC}p1" "${WORK_TMP}/src_p1"
sudo mount -o ro "${LOOP_SRC}p2" "${WORK_TMP}/src_p2"
sudo mount -o ro "${LOOP_SRC}p3" "${WORK_TMP}/src_p3"

for REQ in bzImage-rr initrd-rr zImage-dsm initrd-dsm; do
  [ -s "${WORK_TMP}/src_p3/${REQ}" ] || { echo "ERROR: src_p3/${REQ} missing" >&2; exit 1; }
done

STAGE="${WORK_TMP}/stage_p3"
shopt -s nullglob dotglob
# Preserve ALL upstream top-level files & directories (future-proof against new RR3 layout),
# skipping only ext4 lost+found and transient PAT download cache dl/.
for ENTRY in "${WORK_TMP}/src_p3/"*; do
  NAME="$(basename "${ENTRY}")"
  case "${NAME}" in
    lost+found|dl) continue ;;
  esac
  sudo cp -af "${ENTRY}" "${STAGE}/"
done
shopt -u dotglob

# Ensure foreign-platform files in lkms/modules/cks are pruned even if caller didn't run onePlatform.
# Anchor platform name with (^|-) and (-|\.) so e.g. geminilake never retains geminilakenk files.
for DIR in lkms modules cks; do
  [ -d "${STAGE}/${DIR}" ] || continue
  for F in "${STAGE}/${DIR}/"*; do
    [ -f "${F}" ] || continue
    BASE="$(basename "${F}")"
    if echo "${BASE}" | grep -Eq "((^|-)${PLATFORM}(-|\.)|firmware|VERSION)"; then
      continue
    fi
    sudo rm -f "${F}"
  done
done

# Trim 1: Drop the inactive kernel tree to save ~100-150 MiB (SA6400 custom drops modules/, DS920+ official drops cks/)
if [ "${KERNEL}" = "custom" ]; then
  if [ -d "${STAGE}/modules" ]; then
    for F in "${STAGE}/modules/"*; do
      [ "$(basename "${F}")" = "VERSION" ] && continue
      sudo rm -rf "${F}"
    done
  fi
  [ -s "${STAGE}/cks/firmware.tgz" ] || { echo "ERROR: Missing cks/firmware.tgz for custom kernel repatch" >&2; exit 1; }
  compgen -G "${STAGE}/cks/bzImage-${PLATFORM}-*" >/dev/null || { echo "ERROR: Missing cks/bzImage-${PLATFORM}-*" >&2; exit 1; }
  compgen -G "${STAGE}/cks/modules-${PLATFORM}-*" >/dev/null || { echo "ERROR: Missing cks/modules-${PLATFORM}-*" >&2; exit 1; }
else
  if [ -d "${STAGE}/cks" ]; then
    for F in "${STAGE}/cks/"*; do
      [ "$(basename "${F}")" = "VERSION" ] && continue
      sudo rm -rf "${F}"
    done
  fi
  [ -s "${STAGE}/modules/firmware.tgz" ] || { echo "ERROR: Missing modules/firmware.tgz for official kernel repatch" >&2; exit 1; }
  compgen -G "${STAGE}/modules/${PLATFORM}-*" >/dev/null || { echo "ERROR: Missing modules/${PLATFORM}-*" >&2; exit 1; }
fi
compgen -G "${STAGE}/lkms/rp-${PLATFORM}-*" >/dev/null || { echo "ERROR: Missing lkms/rp-${PLATFORM}-*" >&2; exit 1; }

# Trim 2: Keep all upstream system:true addons + known core system addons + active user addons;
# drop disabled non-system addons and foreign-platform *.tgz archives inside kept addons.
if [ -d "${STAGE}/addons" ]; then
  KEEP_ADDONS=(redpill revert misc eudev disks localrss notify wol)
  for MFILE in "${STAGE}/addons/"*/manifest.yml; do
    if sudo grep -Eq '^system:[[:space:]]*true([[:space:]]|$)' "${MFILE}" 2>/dev/null; then
      KEEP_ADDONS+=("$(basename "$(dirname "${MFILE}")")")
    fi
  done
  if [ -n "${ADDONS_LIST:-}" ]; then
    IFS=',' read -ra USER_ADDON_ARR <<<"${ADDONS_LIST}"
    KEEP_ADDONS+=("${USER_ADDON_ARR[@]}")
  fi

  KEEP_SET="$(printf '%s\n' "${KEEP_ADDONS[@]}" | sort -u)"
  for ADIR in "${STAGE}/addons/"*; do
    [ -d "${ADIR}" ] || continue
    ANAME="$(basename "${ADIR}")"
    if ! printf '%s\n' "${KEEP_SET}" | grep -qx "${ANAME}"; then
      sudo rm -rf "${ADIR}"
      continue
    fi
    # Inside kept addons, drop other platforms' .tgz files (keep manifest.yml, all.tgz, *<platform>-*.tgz)
    for F in "${ADIR}/"*.tgz; do
      BASE="$(basename "${F}")"
      [ "${BASE}" = "all.tgz" ] && continue
      echo "${BASE}" | grep -Eq "(^|-)${PLATFORM}(-|\.)" && continue
      sudo rm -f "${F}"
    done
  done
fi
shopt -u nullglob

echo "Staged single-platform RR3 breakdown:"
sudo du -sh "${STAGE}"/* 2>/dev/null || true

STAGE_MB="$(sudo du -sm "${STAGE}" | awk '{print $1}')"
# Reserve >= 256 MiB usable `df` free space (+48 MiB ext4 inode/journal overhead -> +304 MiB raw)
# so RR menu.sh make (SIZE=256 check) & DSM Update X repatch always succeed.
# Empty sectors remain zeroed -> 0 MiB physical cost on PVE local-lvm thin storage.
RAW_P3_MB=$((STAGE_MB + 304))
P3_MB=$((((RAW_P3_MB + 15) / 16) * 16))
[ "${P3_MB}" -lt 512 ] && P3_MB=512

P3_SECTORS=$((P3_MB * 2048))
TOTAL_SECTORS=$((P3_START + P3_SECTORS + 2048)) # +1 MiB trailing slack
TOTAL_BYTES=$((TOTAL_SECTORS * 512))
FINAL_IMG_MB=$((TOTAL_BYTES / 1048576))

echo "Staged payload: ${STAGE_MB} MiB -> Target P3: ${P3_MB} MiB -> Total virtual disk: ${FINAL_IMG_MB} MiB"

echo "=== [3/5] Resizing image & MBR Partition 3 ==="
# Resize backing file FIRST so sfdisk allows both shrinking and growing beyond base grub.img size (MBR lives in sector 0)
truncate -s "${TOTAL_BYTES}" "${OUT_IMG}"
printf '%s,%s,83\n' "${P3_START}" "${P3_SECTORS}" | sfdisk --no-reread --force -N 3 "${OUT_IMG}"

echo "=== [4/5] Formatting RR3, copying partitions & updating first-boot directboot grubenv ==="
LOOP_DST="$(sudo losetup -P -f --show "${OUT_IMG}")"
wait_loop_parts "${LOOP_DST}"

# Disable newer ext4 features (orphan_file/metadata_csum_seed/64bit) for 100% GRUB2 compatibility
# and set -m 0 (no 5% root-reserved blocks on loader partition) to maximize usable RR3 headroom.
sudo mkfs.ext4 -F -m 0 -L "RR3" -O ^64bit,^metadata_csum,^metadata_csum_seed,^orphan_file "${LOOP_DST}p3" \
  || sudo mkfs.ext4 -F -m 0 -L "RR3" -O ^64bit,^metadata_csum "${LOOP_DST}p3"

sudo mount "${LOOP_DST}p1" "${WORK_TMP}/dst_p1"
sudo mount "${LOOP_DST}p2" "${WORK_TMP}/dst_p2"
sudo mount "${LOOP_DST}p3" "${WORK_TMP}/dst_p3"

# P1 (RR1, FAT32): Copy official RR GRUB/EFI files from src_p1, then customize grub.cfg banner, grubenv & rsysenv below
sudo find "${WORK_TMP}/dst_p1" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
sudo cp -rf "${WORK_TMP}/src_p1/." "${WORK_TMP}/dst_p1/"

# P2 (RR2, ext2): Original DSM zImage/rd.gz/GRUB_VER/grub_cksum.syno
sudo find "${WORK_TMP}/dst_p2" -mindepth 1 -maxdepth 1 ! -name 'lost+found' -exec rm -rf {} +
sudo cp -af "${WORK_TMP}/src_p2/." "${WORK_TMP}/dst_p2/"

# P3 (RR3, ext4): Staged single-platform Buildroot + prebuilt DSM kernel/ramdisk
sudo cp -af "${STAGE}/." "${WORK_TMP}/dst_p3/"

# Finalize Boot #1 directboot cmdline (withefi for PVE OVMF + exact shrunk dom_szmax for 4.4 kernels)
FINAL_CMDLINE="withefi ${DSM_CMDLINE_BASE}"
if [ "${KVER_MAJOR:-4}" -lt 5 ]; then
  if ! echo " ${FINAL_CMDLINE} " | grep -q ' synoboot_satadom='; then
    FINAL_CMDLINE="${FINAL_CMDLINE} synoboot_satadom=${SATADOM:-2}"
  fi
  DOM_SZMAX=$((FINAL_IMG_MB + 64))
  FINAL_CMDLINE="${FINAL_CMDLINE} dom_szmax=${DOM_SZMAX}"
fi

# Enforce GRUB grubenv 1024-byte ceiling before writing (leaving margin for next_entry + linux_gfx_mode)
if [ "${#FINAL_CMDLINE}" -gt 880 ]; then
  echo "ERROR: FINAL_CMDLINE length (${#FINAL_CMDLINE}) exceeds safe grubenv 1024-byte budget" >&2
  exit 1
fi

GRUBENV_DST="${WORK_TMP}/dst_p1/boot/grub/grubenv"
RSYSENV_DST="${WORK_TMP}/dst_p1/boot/grub/rsysenv"
GRUBCFG_DST="${WORK_TMP}/dst_p1/boot/grub/grub.cfg"

# Customize GRUB grub.cfg:
# 1. Set 2s menu timeout (fast boot while keeping a clean window to pick Boot DSM / Configure loader)
# 2. Permanent direct-boot fallback: default="direct" whenever dsm_cmdline is set (avoids double-reboot
#    on normal DSM restarts while still honoring next_entry="config"/"boot" from loader-reboot.sh!)
# 3. Inject unmistakable rr-mini-pve branding banner into the directboot entry
[ -f "${GRUBCFG_DST}" ] || { echo "ERROR: Missing ${GRUBCFG_DST}" >&2; exit 1; }
sudo python3 - "${GRUBCFG_DST}" <<'PYEOF'
import pathlib, re, sys

cfg_path = pathlib.Path(sys.argv[1])
txt = cfg_path.read_text(encoding="utf-8")

txt, n1 = re.subn(r'^set timeout="[0-9]+"$', 'set timeout="2"', txt, count=1, flags=re.M)
if n1 != 1:
    sys.exit("ERROR: Failed to update top-level set timeout in grub.cfg")

txt, _ = re.subn(r'^([ \t]+)set timeout="1"$', r'\1set timeout="2"', txt, count=1, flags=re.M)

default_pat = re.compile(r'^else\n[ \t]+set default="boot"\nfi$', re.M)
replacement = 'elif [ "${dsm_cmdline}" ]; then\n  set default="direct"\nelse\n  set default="boot"\nfi'
txt, n2 = default_pat.subn(replacement, txt, count=1)
if n2 != 1:
    sys.exit("ERROR: Failed to patch permanent direct-boot default in grub.cfg")

if "rr-mini-pve" not in txt:
    banner = (
        '      echo "================================================================"\n'
        '      echo " rr-mini-pve (Buildroot) | https://github.com/sleel/rr-mini-pve"\n'
        '      echo "================================================================"\n'
    )
    txt, n3 = re.subn(r'^([ \t]*echo "RRVersion:)', banner + r"\1", txt, count=1, flags=re.M)
    if n3 != 1:
        sys.exit("ERROR: Failed to inject rr-mini-pve banner into grub.cfg")

cfg_path.write_text(txt, encoding="utf-8", newline="\n")
PYEOF

# Write clean grubenv with permanent dsm_cmdline & linux_gfx_mode=keep (no one-shot next_entry needed)
sudo rm -f "${GRUBENV_DST}"
sudo grub-editenv "${GRUBENV_DST}" create
sudo grub-editenv "${GRUBENV_DST}" set \
  linux_gfx_mode="keep" \
  dsm_cmdline="${FINAL_CMDLINE}"

# Always write a clean PVE rsysenv with rr-mini-pve branding (replacing the CI Docker container's
# host CPU/DMI/RAM banner, while staying well within GRUB's 1024-byte grubenv budget).
# Subsequent reboots through RR Buildroot on the target PVE VM will refresh hardware fields with real VM info.
sudo rm -f "${RSYSENV_DST}"
sudo grub-editenv "${RSYSENV_DST}" create
sudo grub-editenv "${RSYSENV_DST}" set \
  rr_version="rr-mini-pve (Buildroot) | RR v${RR_VERSION}" \
  rr_booting="Boot Type: [UEFI] [SATA DoM] | PVE KVM" \
  dsm_model="${MODEL}(${PLATFORM})" \
  dsm_version="${DSM_FULL_VER}" \
  dsm_kernel="${KERNEL}" \
  dsm_lkm="${LKM:-prod}" \
  sys_mev="kvm"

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

echo "=== [5/5] Verifying final image filesystems, Buildroot & directboot env ==="
LOOP_VER="$(sudo losetup -P -f --show --read-only "${OUT_IMG}")"
wait_loop_parts "${LOOP_VER}"
sudo fsck.vfat -n "${LOOP_VER}p1"
sudo e2fsck -fn "${LOOP_VER}p2"
sudo e2fsck -fn "${LOOP_VER}p3"

[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p1")" = "RR1" ] || { echo "ERROR: p1 label != RR1" >&2; exit 1; }
[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p2")" = "RR2" ] || { echo "ERROR: p2 label != RR2" >&2; exit 1; }
[ "$(sudo blkid -o value -s LABEL "${LOOP_VER}p3")" = "RR3" ] || { echo "ERROR: p3 label != RR3" >&2; exit 1; }

sudo mount -o ro "${LOOP_VER}p1" "${WORK_TMP}/ver_p1"
sudo mount -o ro "${LOOP_VER}p2" "${WORK_TMP}/ver_p2"
sudo mount -o ro "${LOOP_VER}p3" "${WORK_TMP}/ver_p3"

! grub-editenv "${WORK_TMP}/ver_p1/boot/grub/grubenv" list | grep -q '^next_entry=' || { echo "ERROR: Unexpected next_entry in initial grubenv" >&2; exit 1; }
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/grubenv" list | grep -q '^linux_gfx_mode=keep$'
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/grubenv" list | grep -q 'mev=kvm'
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/grubenv" list | grep -q 'nomodeset'
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/grubenv" list | grep -q 'video=efifb:off'
grep -q '^set timeout="2"$' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'elif \[ "\${dsm_cmdline}" \]; then' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'set default="direct"' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
grep -q 'rr-mini-pve (Buildroot)' "${WORK_TMP}/ver_p1/boot/grub/grub.cfg"
[ -s "${WORK_TMP}/ver_p1/boot/grub/rsysenv" ] || { echo "ERROR: Missing rsysenv on RR1" >&2; exit 1; }
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/rsysenv" list | grep -q '^sys_mev=kvm$'
grub-editenv "${WORK_TMP}/ver_p1/boot/grub/rsysenv" list | grep -q 'rr-mini-pve'
[ -s "${WORK_TMP}/ver_p1/EFI/BOOT/BOOTX64.EFI" ] || [ -s "${WORK_TMP}/ver_p1/EFI/BOOT/bootx64.efi" ] || {
  echo "ERROR: Missing UEFI bootloader EFI/BOOT/BOOTX64.EFI on RR1" >&2
  exit 1
}
[ ! -e "${WORK_TMP}/ver_p1/.rr_zero_fill" ] && [ ! -e "${WORK_TMP}/ver_p2/.rr_zero_fill" ] || {
  echo "ERROR: Temporary zero-fill marker leaked into image" >&2
  exit 1
}
for REQ in bzImage-rr initrd-rr zImage-dsm initrd-dsm AddTips; do
  [ -s "${WORK_TMP}/ver_p3/${REQ}" ] || { echo "ERROR: Missing ${REQ} on RR3" >&2; exit 1; }
done

echo "Partition 3 usage summary:"
df -h "${WORK_TMP}/ver_p3"
FREE_P3_MB="$(df -m "${WORK_TMP}/ver_p3" | awk 'NR==2 {print $4}')"
[ "${FREE_P3_MB}" -ge 256 ] || { echo "ERROR: RR3 usable free space (${FREE_P3_MB} MiB) is below 256 MiB" >&2; exit 1; }

sudo umount "${WORK_TMP}/ver_p1" "${WORK_TMP}/ver_p2" "${WORK_TMP}/ver_p3"
sudo losetup -d "${LOOP_VER}"; LOOP_VER=""

{
  echo "STAGED_P3_MB=$(printf '%q' "${STAGE_MB}")"
  echo "FINAL_IMG_MB=$(printf '%q' "${FINAL_IMG_MB}")"
  echo "P3_MB=$(printf '%q' "${P3_MB}")"
  echo "FINAL_CMDLINE=$(printf '%q' "${FINAL_CMDLINE}")"
} >>"${META_ENV}"

echo "=== Single-platform Buildroot image ready: ${OUT_IMG} (virtual ${FINAL_IMG_MB} MiB, real payload ~${STAGE_MB} MiB) ==="
