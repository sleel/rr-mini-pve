#!/usr/bin/env bash
# Fast offline unit tests for BOTH scripts/repack-mini.sh and scripts/repack-buildroot.sh.
# Runs on every push/PR in ci-lint.yml without downloading the 4GB upstream RR image.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-common.sh"

WORK_TMP="$(mktemp -d)"
LOOP_DEV=""
LOOP_CHK=""

cleanup() {
  set +e
  for M in "${WORK_TMP}/m1" "${WORK_TMP}/m2" "${WORK_TMP}/m3" "${WORK_TMP}/c1" "${WORK_TMP}/c3"; do
    mountpoint -q "${M}" 2>/dev/null && sudo umount "${M}"
  done
  [ -n "${LOOP_DEV}" ] && sudo losetup -d "${LOOP_DEV}" 2>/dev/null
  [ -n "${LOOP_CHK}" ] && sudo losetup -d "${LOOP_CHK}" 2>/dev/null
  sudo rm -rf "${WORK_TMP}"
}
trap cleanup EXIT

mkdir -p "${WORK_TMP}"/{m1,m2,m3,c1,c3}

echo "=== [Unit Test] Creating synthetic base grub.img (220 MiB) ==="
GRUB_IMG="${WORK_TMP}/grub.img"
truncate -s $((220 * 1024 * 1024)) "${GRUB_IMG}"
sfdisk "${GRUB_IMG}" <<'EOF'
label: dos
unit: sectors

start=2048, size=102400, type=83, bootable
start=104448, size=102400, type=83
start=206848, size=237568, type=83
EOF

LOOP_DEV="$(sudo losetup -P -f --show "${GRUB_IMG}")"
wait_loop_parts "${LOOP_DEV}"
sudo mkfs.vfat -F 32 -n "RR1" "${LOOP_DEV}p1" >/dev/null
sudo mkfs.ext2 -F -L "RR2" "${LOOP_DEV}p2" >/dev/null
sudo mkfs.ext4 -F -L "RR3" "${LOOP_DEV}p3" >/dev/null
sudo losetup -d "${LOOP_DEV}"; LOOP_DEV=""

gzip -1 -c "${GRUB_IMG}" >"${WORK_TMP}/grub.img.gz"

echo "=== [Unit Test] Populating synthetic multi-platform source rr.img ==="
SRC_IMG="${WORK_TMP}/src-rr.img"
cp "${GRUB_IMG}" "${SRC_IMG}"
LOOP_DEV="$(sudo losetup -P -f --show "${SRC_IMG}")"
wait_loop_parts "${LOOP_DEV}"
sudo mount "${LOOP_DEV}p1" "${WORK_TMP}/m1"
sudo mount "${LOOP_DEV}p2" "${WORK_TMP}/m2"
sudo mount "${LOOP_DEV}p3" "${WORK_TMP}/m3"

sudo mkdir -p "${WORK_TMP}/m1/boot/grub" "${WORK_TMP}/m1/EFI/BOOT"
echo "dummy-efi" | sudo tee "${WORK_TMP}/m1/EFI/BOOT/BOOTX64.EFI" >/dev/null
sudo tee "${WORK_TMP}/m1/boot/grub/grub.cfg" >/dev/null <<'GRUBEOF'
set timeout="5"
set timeout_style="menu"
if [ "${next_entry}" ]; then
  set default="${next_entry}"
  unset next_entry
  save_env next_entry
else
   set default="boot"
fi
if [ "${default}" = "direct" ]; then
  set timeout="1"
  menuentry direct {
      echo "RRVersion: ${rr_version}"
  }
fi
GRUBEOF
sudo grub-editenv "${WORK_TMP}/m1/boot/grub/rsysenv" create
sudo grub-editenv "${WORK_TMP}/m1/boot/grub/rsysenv" set rr_version="DOCKER_RUNNER_STALE_MARKER" sys_mev="hyperv"
echo "dummy-zimage" | sudo tee "${WORK_TMP}/m2/zImage" >/dev/null
echo "dummy-rd" | sudo tee "${WORK_TMP}/m2/rd.gz" >/dev/null

# Core payloads + AddTips branding + synthetic future RR3 top-level dir + transient dl/ cache
sudo dd if=/dev/zero of="${WORK_TMP}/m3/zImage-dsm" bs=1M count=8 status=none
sudo dd if=/dev/zero of="${WORK_TMP}/m3/initrd-dsm" bs=1M count=24 status=none
sudo dd if=/dev/zero of="${WORK_TMP}/m3/bzImage-rr" bs=1M count=10 status=none
sudo dd if=/dev/zero of="${WORK_TMP}/m3/initrd-rr" bs=1M count=20 status=none
echo "rr-mini-pve unit test tips" | sudo tee "${WORK_TMP}/m3/AddTips" >/dev/null
sudo mkdir -p "${WORK_TMP}/m3/future_dir" "${WORK_TMP}/m3/dl"
echo "future-data" | sudo tee "${WORK_TMP}/m3/future_dir/data.bin" >/dev/null
echo "root-secret" | sudo tee "${WORK_TMP}/m3/future_dir/secret.key" >/dev/null
sudo chmod 0600 "${WORK_TMP}/m3/future_dir/secret.key"
echo "cache-junk" | sudo tee "${WORK_TMP}/m3/dl/cached.pat" >/dev/null

# Multi-platform trees to verify single-platform filtering (incl. geminilake vs geminilakenk) & dynamic system:true addons
sudo mkdir -p "${WORK_TMP}/m3"/{lkms,modules,cks,addons/vmtools,addons/diskcompat,addons/redpill,addons/future_sys,addons/unusedaddon}
echo "1.0" | sudo tee "${WORK_TMP}/m3/lkms/VERSION" "${WORK_TMP}/m3/modules/VERSION" "${WORK_TMP}/m3/cks/VERSION" "${WORK_TMP}/m3/addons/VERSION" >/dev/null
echo "dummy" | sudo tee \
  "${WORK_TMP}/m3/lkms/rp-epyc7002-7.4-5.10.55-prod.ko.gz" \
  "${WORK_TMP}/m3/lkms/rp-geminilake-7.4-4.4.302-prod.ko.gz" \
  "${WORK_TMP}/m3/lkms/rp-geminilakenk-7.4-5.10.55-prod.ko.gz" \
  "${WORK_TMP}/m3/lkms/rp-apollolake-7.4-4.4.302-prod.ko.gz" \
  "${WORK_TMP}/m3/cks/bzImage-epyc7002-7.4-5.10.55.gz" \
  "${WORK_TMP}/m3/cks/modules-epyc7002-7.4-5.10.55.tgz" \
  "${WORK_TMP}/m3/cks/firmware.tgz" \
  "${WORK_TMP}/m3/cks/bzImage-other-7.4.gz" \
  "${WORK_TMP}/m3/modules/geminilake-7.4-4.4.302.tgz" \
  "${WORK_TMP}/m3/modules/geminilakenk-7.4-5.10.55.tgz" \
  "${WORK_TMP}/m3/modules/epyc7002-7.4-5.10.55.tgz" \
  "${WORK_TMP}/m3/modules/firmware.tgz" \
  "${WORK_TMP}/m3/addons/vmtools/all.tgz" \
  "${WORK_TMP}/m3/addons/vmtools/epyc7002-7.4.tgz" \
  "${WORK_TMP}/m3/addons/vmtools/geminilake-7.4.tgz" \
  "${WORK_TMP}/m3/addons/vmtools/geminilakenk-7.4.tgz" \
  "${WORK_TMP}/m3/addons/vmtools/apollolake-7.4.tgz" \
  "${WORK_TMP}/m3/addons/diskcompat/all.tgz" \
  "${WORK_TMP}/m3/addons/redpill/all.tgz" \
  "${WORK_TMP}/m3/addons/future_sys/all.tgz" \
  "${WORK_TMP}/m3/addons/unusedaddon/all.tgz" >/dev/null
printf 'name: future_sys\nsystem: true\n' | sudo tee "${WORK_TMP}/m3/addons/future_sys/manifest.yml" >/dev/null
printf 'name: unusedaddon\nsystem: false\n' | sudo tee "${WORK_TMP}/m3/addons/unusedaddon/manifest.yml" >/dev/null

sudo umount "${WORK_TMP}/m1" "${WORK_TMP}/m2" "${WORK_TMP}/m3"
sudo losetup -d "${LOOP_DEV}"; LOOP_DEV=""

write_meta() {
  local meta="$1" edition="$2" model="$3" platform="$4" kver="$5" kmajor="$6" kernel="$7"
  local extra_cmd=""
  # Simulate upstream boot.sh already emitting synoboot_satadom=2 for <5 kernels
  if [ "${kmajor}" -lt 5 ]; then
    extra_cmd=" synoboot_satadom=2"
  fi
  cat <<EOF >"${meta}"
LOADER_EDITION='${edition}'
RR_VERSION='26.9.0'
MODEL='${model}'
PLATFORM='${platform}'
DSM_FULL_VER='7.4.1-90080'
KVER='${kver}'
KVER_MAJOR='${kmajor}'
KERNEL='${kernel}'
LKM='prod'
ADDONS_LIST='acpid,vmtools,diskcompat'
SATADOM='2'
VIRTIO_BALLOON_STATUS='module (virtio_balloon.ko in initrd-dsm)'
DSM_CMDLINE_BASE='HddHotplug=1 mev=kvm nomodeset video=efifb:off root=/dev/md0 syno_hw_version=${model} vid=0x46f4 pid=0x0001${extra_cmd}'
EOF
}

test_mini_case() {
  local model="$1" platform="$2" kver="$3" kmajor="$4" kernel="$5"
  local meta="${WORK_TMP}/meta-mini-${model}.env"
  local out="${WORK_TMP}/mini-${model}.img"
  write_meta "${meta}" "mini" "${model}" "${platform}" "${kver}" "${kmajor}" "${kernel}"

  echo "=== [Unit Test] repack-mini.sh: ${model} (${kernel}) ==="
  bash "${SCRIPT_DIR}/repack-mini.sh" "${SRC_IMG}" "${WORK_TMP}/grub.img.gz" "${meta}" "${out}"

  LOOP_CHK="$(sudo losetup -P -f --show --read-only "${out}")"
  wait_loop_parts "${LOOP_CHK}"
  sudo mount -o ro "${LOOP_CHK}p1" "${WORK_TMP}/c1"
  sudo mount -o ro "${LOOP_CHK}p3" "${WORK_TMP}/c3"

  [ ! -e "${WORK_TMP}/c3/bzImage-rr" ] || { echo "FAIL: bzImage-rr leaked into mini!" >&2; exit 1; }
  [ ! -e "${WORK_TMP}/c3/initrd-rr" ] || { echo "FAIL: initrd-rr leaked into mini!" >&2; exit 1; }
  [ -s "${WORK_TMP}/c3/zImage-dsm" ]
  [ -s "${WORK_TMP}/c3/initrd-dsm" ]
  grep -q 'rr-mini-pve (Mini Direct-Boot)' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'nomodeset' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'video=efifb:off' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'terminal_output gfxterm' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  ! grep -q 'terminal_output --append gfxterm' "${WORK_TMP}/c1/boot/grub/grub.cfg" || { echo "FAIL: duplicate serial terminal_output in mini grub.cfg!" >&2; exit 1; }

  if [ "${kmajor}" -lt 5 ]; then
    grep -q 'synoboot_satadom=2' "${WORK_TMP}/c1/boot/grub/grub.cfg"
    ! grep -q 'synoboot_satadom=.*synoboot_satadom=' "${WORK_TMP}/c1/boot/grub/grub.cfg" || { echo "FAIL: duplicate synoboot_satadom in mini grub.cfg!" >&2; exit 1; }
    grep -q 'dom_szmax=' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  else
    ! grep -q 'dom_szmax=' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  fi

  sudo umount "${WORK_TMP}/c1" "${WORK_TMP}/c3"
  sudo losetup -d "${LOOP_CHK}"; LOOP_CHK=""
  echo "PASS: repack-mini.sh (${model})"
}

test_buildroot_case() {
  local model="$1" platform="$2" kver="$3" kmajor="$4" kernel="$5"
  local meta="${WORK_TMP}/meta-br-${model}.env"
  local out="${WORK_TMP}/buildroot-${model}.img"
  write_meta "${meta}" "buildroot" "${model}" "${platform}" "${kver}" "${kmajor}" "${kernel}"

  echo "=== [Unit Test] repack-buildroot.sh: ${model} (${kernel}) ==="
  bash "${SCRIPT_DIR}/repack-buildroot.sh" "${SRC_IMG}" "${WORK_TMP}/grub.img.gz" "${meta}" "${out}"

  LOOP_CHK="$(sudo losetup -P -f --show --read-only "${out}")"
  wait_loop_parts "${LOOP_CHK}"
  sudo mount -o ro "${LOOP_CHK}p1" "${WORK_TMP}/c1"
  sudo mount -o ro "${LOOP_CHK}p3" "${WORK_TMP}/c3"

  # Buildroot + DSM binaries must exist
  for F in bzImage-rr initrd-rr zImage-dsm initrd-dsm; do
    [ -s "${WORK_TMP}/c3/${F}" ] || { echo "FAIL: missing ${F}" >&2; exit 1; }
  done
  # Other platforms (incl. prefix-colliding geminilakenk) & unused addons must be stripped; dynamic system:true addon kept
  [ ! -e "${WORK_TMP}/c3/lkms/rp-apollolake-7.4-4.4.302-prod.ko.gz" ] || { echo "FAIL: foreign LKM leaked!" >&2; exit 1; }
  [ ! -e "${WORK_TMP}/c3/lkms/rp-geminilakenk-7.4-5.10.55-prod.ko.gz" ] || { echo "FAIL: geminilakenk LKM leaked!" >&2; exit 1; }
  [ ! -d "${WORK_TMP}/c3/addons/unusedaddon" ] || { echo "FAIL: unused addon leaked!" >&2; exit 1; }
  [ -d "${WORK_TMP}/c3/addons/vmtools" ] && [ -d "${WORK_TMP}/c3/addons/diskcompat" ] && [ -d "${WORK_TMP}/c3/addons/redpill" ] && [ -d "${WORK_TMP}/c3/addons/future_sys" ]
  [ ! -e "${WORK_TMP}/c3/addons/vmtools/apollolake-7.4.tgz" ] || { echo "FAIL: foreign addon tgz leaked!" >&2; exit 1; }
  [ ! -e "${WORK_TMP}/c3/addons/vmtools/geminilakenk-7.4.tgz" ] || { echo "FAIL: geminilakenk addon tgz leaked!" >&2; exit 1; }

  if [ "${kernel}" = "custom" ]; then
    [ -e "${WORK_TMP}/c3/cks/bzImage-${platform}-7.4-5.10.55.gz" ]
    [ ! -e "${WORK_TMP}/c3/cks/bzImage-other-7.4.gz" ]
    [ ! -e "${WORK_TMP}/c3/modules/${platform}-7.4-5.10.55.tgz" ]
  else
    [ -e "${WORK_TMP}/c3/modules/${platform}-7.4-4.4.302.tgz" ]
    [ ! -e "${WORK_TMP}/c3/modules/geminilakenk-7.4-5.10.55.tgz" ] || { echo "FAIL: geminilakenk module leaked!" >&2; exit 1; }
    [ ! -e "${WORK_TMP}/c3/cks/bzImage-epyc7002-7.4-5.10.55.gz" ]
  fi

  # Verify whole-tree preservation of AddTips & unknown future RR3 dirs (incl. 0600 root files) & exclusion of dl/ cache
  [ -s "${WORK_TMP}/c3/AddTips" ] || { echo "FAIL: AddTips dropped!" >&2; exit 1; }
  [ -s "${WORK_TMP}/c3/future_dir/data.bin" ] || { echo "FAIL: future_dir dropped!" >&2; exit 1; }
  sudo test -s "${WORK_TMP}/c3/future_dir/secret.key" || { echo "FAIL: 0600 root file dropped!" >&2; exit 1; }
  [ ! -e "${WORK_TMP}/c3/dl" ] || { echo "FAIL: dl/ cache leaked!" >&2; exit 1; }

  # Verify stale CI Docker rsysenv is replaced with clean branded PVE rsysenv, permanent direct grub.cfg, & >= 256 MiB RR3 free space
  ! grub-editenv "${WORK_TMP}/c1/boot/grub/rsysenv" list | grep -q 'DOCKER_RUNNER_STALE_MARKER' || { echo "FAIL: stale Docker rsysenv leaked!" >&2; exit 1; }
  grub-editenv "${WORK_TMP}/c1/boot/grub/rsysenv" list | grep -q '^sys_mev=kvm$'
  grub-editenv "${WORK_TMP}/c1/boot/grub/rsysenv" list | grep -q '^rr_booting=Boot Type: \[UEFI\] \[SATA DoM\] | PVE KVM$'
  grub-editenv "${WORK_TMP}/c1/boot/grub/rsysenv" list | grep -q 'rr-mini-pve'
  grep -q '^set timeout="2"$' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'elif \[ "\${dsm_cmdline}" \]; then' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'set default="direct"' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  grep -q 'rr-mini-pve (Buildroot)' "${WORK_TMP}/c1/boot/grub/grub.cfg"
  ! grub-editenv "${WORK_TMP}/c1/boot/grub/grubenv" list | grep -q '^next_entry=' || { echo "FAIL: unexpected next_entry in permanent-direct grubenv!" >&2; exit 1; }
  grub-editenv "${WORK_TMP}/c1/boot/grub/grubenv" list | grep -q 'nomodeset'
  grub-editenv "${WORK_TMP}/c1/boot/grub/grubenv" list | grep -q 'video=efifb:off'
  if [ "${kmajor}" -lt 5 ]; then
    ! grub-editenv "${WORK_TMP}/c1/boot/grub/grubenv" list | grep -q 'synoboot_satadom=.*synoboot_satadom=' || { echo "FAIL: duplicate synoboot_satadom in grubenv!" >&2; exit 1; }
  fi
  FREE_MB="$(df -m "${WORK_TMP}/c3" | awk 'NR==2 {print $4}')"
  [ "${FREE_MB}" -ge 256 ] || { echo "FAIL: RR3 free space too small (${FREE_MB} MiB)" >&2; exit 1; }

  sudo umount "${WORK_TMP}/c1" "${WORK_TMP}/c3"
  sudo losetup -d "${LOOP_CHK}"; LOOP_CHK=""
  echo "PASS: repack-buildroot.sh (${model}, RR3 free=${FREE_MB} MiB)"
}

test_mini_case "SA6400" "epyc7002" "5.10.55" "5" "custom"
test_mini_case "DS920+" "geminilake" "4.4.302" "4" "official"
test_buildroot_case "SA6400" "epyc7002" "5.10.55" "5" "custom"
test_buildroot_case "DS920+" "geminilake" "4.4.302" "4" "official"

echo "=== [Unit Test] Verifying PVE qm importdisk tee/awk progress & volume capture ==="
PVE_ERR="${WORK_TMP}/pve-progress.err"
{
  PVE_VOL="$(printf "importing disk '/root/test.qcow2' to VM 200 ...\ntransferred 50.00%%\nunused0: successfully imported disk 'local-lvm:vm-200-disk-1'\n" \
    | tee /dev/stderr | awk -F"'" '/successfully imported disk/{vol=$2} END{if(vol!="") print vol}')"
} 2>"${PVE_ERR}"
[ "${PVE_VOL}" = "local-lvm:vm-200-disk-1" ] || { echo "FAIL: unexpected PVE_VOL='${PVE_VOL}'" >&2; exit 1; }
grep -q 'transferred 50.00%' "${PVE_ERR}" || { echo "FAIL: live progress missing on stderr!" >&2; exit 1; }
echo "PASS: PVE importdisk progress & volume capture"

echo "=== [Unit Test] Verifying publish-release.sh single-model asset preservation ==="
PR_ART="${WORK_TMP}/pr_art"
PR_PREV="${WORK_TMP}/pr_prev"
mkdir -p "${PR_ART}" "${PR_PREV}"
echo "new-sa6400-payload" >"${PR_ART}/rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2"
SA_SHA="$(sha256sum "${PR_ART}/rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2" | awk '{print $1}')"
cat <<EOF >"${PR_ART}/meta-sa6400.env"
MODEL='SA6400'
PLATFORM='epyc7002'
PRODUCTVER='7.4'
DSM_FULL_VER='7.4-90080'
KVER='5.10.55'
KERNEL='custom'
VIRTIO_BALLOON_STATUS='module (virtio_balloon.ko in initrd-dsm)'
SMOKE_TEST_STATUS='通过'
FINAL_IMG_MB='902'
STAGED_P3_MB='483'
QCOW2_MB='510'
QCOW2_COMPRESSION='zstd'
ARTIFACT_FILE='rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2'
QCOW2_SHA256='${SA_SHA}'
DOCKER_DIGEST='wjz304/rr@sha256:test'
EOF
cat <<'EOF' >"${PR_PREV}/build-manifest.json"
{
  "schema_version": 1,
  "targets": [
    {
      "MODEL": "DS920+",
      "PLATFORM": "geminilake",
      "PRODUCTVER": "7.4",
      "DSM_FULL_VER": "7.4-90080",
      "KVER": "4.4.302",
      "KERNEL": "official",
      "VIRTIO_BALLOON_STATUS": "not-found",
      "SMOKE_TEST_STATUS": "通过",
      "FINAL_IMG_MB": "870",
      "STAGED_P3_MB": "450",
      "QCOW2_MB": "465",
      "QCOW2_COMPRESSION": "zstd",
      "ARTIFACT_FILE": "rr-buildroot-ds920p-dsm7.4-90080-official-rr26.9.0.qcow2",
      "QCOW2_SHA256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  ]
}
EOF
echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  rr-buildroot-ds920p-dsm7.4-90080-official-rr26.9.0.qcow2" >"${PR_PREV}/SHA256SUMS.txt"

EDITION="buildroot" TARGET_MODEL="SA6400" RELEASE_TAG="buildroot-rr-26.9.0-dsm-7.4.1-90080" \
  RR_TAG="26.9.0" BUILD_SHA="unit-test" DRY_RUN="true" \
  MOCK_PREV_DIR="${PR_PREV}" \
  MOCK_EXISTING_ASSETS="rr-buildroot-ds920p-dsm7.4-90080-official-rr26.9.0.qcow2,rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2" \
  bash "${SCRIPT_DIR}/publish-release.sh" "${PR_ART}" >/dev/null

grep -q "${SA_SHA}  rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2" "${PR_ART}/SHA256SUMS.txt"
grep -q "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  rr-buildroot-ds920p-dsm7.4-90080-official-rr26.9.0.qcow2" "${PR_ART}/SHA256SUMS.txt"
grep -q '"MODEL": "SA6400"' "${PR_ART}/build-manifest.json"
grep -q '"MODEL": "DS920+"' "${PR_ART}/build-manifest.json"
[ ! -e "${PR_ART}/meta-sa6400.env" ] || { echo "FAIL: meta-sa6400.env not cleaned before upload!" >&2; exit 1; }
echo "PASS: publish-release.sh single-model asset preservation"

echo "=== All mini & buildroot unit tests PASSED ==="
