#!/usr/bin/env bash
# Runs inside wjz304/rr:<tag> Docker container mounted at /opt/rr/build.sh
# Thin PVE orchestrator: delegates model/version selection, default addons, patching,
# cmdline generation (boot.sh), and single-platform pruning (onePlatform) directly to
# upstream RROrg/rr scripts to eliminate upstream drift.
#
# Variables such as WORK_PATH, USER_CONFIG_FILE, USER_GRUBENVFILE, CKS_PATH,
# MOD_ZIMAGE_FILE, MOD_RDGZ_FILE, PART3_PATH, and RR_VERSION come from /opt/rr/include/consts.sh.
# shellcheck disable=SC2154

set -eo pipefail

export TERM="${TERM:-xterm}"

TARGET_MODEL="${TARGET_MODEL:?TARGET_MODEL is required (e.g. SA6400 or DS920+)}"
TARGET_KERNEL="${TARGET_KERNEL:-official}"
TARGET_DSM_VERSION="${TARGET_DSM_VERSION:-latest}"
LOADER_EDITION="${LOADER_EDITION:-mini}"
REQUIRE_VIRTIO_BALLOON="${REQUIRE_VIRTIO_BALLOON:-false}"
OUT_DIR="${OUT_DIR:-/work}"

# Strict input allowlist validation
case "${TARGET_MODEL}" in
  SA6400|DS920+) ;;
  *) echo "ERROR: Unsupported TARGET_MODEL='${TARGET_MODEL}'" >&2; exit 1 ;;
esac
case "${TARGET_KERNEL}" in
  official|custom) ;;
  *) echo "ERROR: Unsupported TARGET_KERNEL='${TARGET_KERNEL}'" >&2; exit 1 ;;
esac
case "${LOADER_EDITION}" in
  all|mini|buildroot) ;;
  *) echo "ERROR: Unsupported LOADER_EDITION='${LOADER_EDITION}' (expected 'all', 'mini', or 'buildroot')" >&2; exit 1 ;;
esac
if [ "${TARGET_DSM_VERSION}" != "latest" ] && ! [[ "${TARGET_DSM_VERSION}" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: Invalid TARGET_DSM_VERSION='${TARGET_DSM_VERSION}' (expected 'latest' or 'X.Y')" >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
cd /opt/rr

# Ensure RR container profile env (e.g. LOADER_DISK) is loaded in non-login shells
if [ -z "${LOADER_DISK:-}" ] && [ -f /etc/profile ]; then
  # shellcheck source=/dev/null
  . /etc/profile >/dev/null 2>&1 || true
fi

# Load RR core helpers and constants
# shellcheck source=/dev/null
. /opt/rr/include/functions.sh

[ -n "${LOADER_DISK:-}" ] || die "LOADER_DISK is not initialized (host losetup missing?)"
checkBootLoader || die "RR loader partitions (/mnt/p1..p3) are not writable inside container"

echo "=== [1/6] Initializing upstream defaults & applying minimal PVE overrides ==="
# Run upstream init.sh with a bounded timeout if user-config.yml or default addons are not yet initialized
if [ ! -f "${USER_CONFIG_FILE}" ] || [ -z "$(readConfigMap "addons" "${USER_CONFIG_FILE}")" ]; then
  timeout 25 /opt/rr/init.sh || true
fi
[ -s "${USER_CONFIG_FILE}" ] || die "Upstream init.sh did not initialize ${USER_CONFIG_FILE}"

# Inherit upstream init.sh default addons (which already include DSM 7.4 diskcompat);
# enforce vmtools for PVE Guest Agent/balloon integration, and drop reboottoloader only in mini mode.
initConfigKey "addons.vmtools" "" "${USER_CONFIG_FILE}"
if [ "${LOADER_EDITION}" = "mini" ]; then
  deleteConfigKey "addons.reboottoloader" "${USER_CONFIG_FILE}" || true
fi

# Minimal PVE overrides:
# - rd-compressed=true & directboot=true & mev=kvm
# - nomodeset + video=efifb:off: prevents 5.10 custom kernel (SA6400) efifb/DRM from wiping the GRUB
#   info screen to a blank blinking cursor on PVE noVNC, keeping boot info permanently visible.
writeConfigKey "rd-compressed" "true" "${USER_CONFIG_FILE}"
writeConfigKey "directboot" "true" "${USER_CONFIG_FILE}"
writeConfigKey "dsmlogo" "true" "${USER_CONFIG_FILE}"
writeConfigKey "odp" "false" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.mev" "kvm" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.nomodeset" "" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.video" "efifb:off" "${USER_CONFIG_FILE}"

echo "=== [2/6] Selecting model: ${TARGET_MODEL} ==="
/opt/rr/menu.sh modelMenu "${TARGET_MODEL}"

MODEL="$(readConfigKey "model" "${USER_CONFIG_FILE}")"
PLATFORM="$(readConfigKey "platform" "${USER_CONFIG_FILE}")"
[ -n "${MODEL}" ] && [ -n "${PLATFORM}" ] || die "Failed to select model ${TARGET_MODEL}"
echo "Resolved model=${MODEL}, platform=${PLATFORM}"

echo "=== [3/6] Resolving DSM version (requested: ${TARGET_DSM_VERSION}, kernel: ${TARGET_KERNEL}) ==="
has_cks_for_ver() {
  local ver="$1"
  local kpre kver pkver
  kpre="$(readConfigKey "platforms.${PLATFORM}.productvers.\"${ver}\".kpre" "${WORK_PATH}/platforms.yml")"
  kver="$(readConfigKey "platforms.${PLATFORM}.productvers.\"${ver}\".kver" "${WORK_PATH}/platforms.yml")"
  [ -n "${kver}" ] || return 1
  pkver="${kpre:+${kpre}-}${kver}"
  [ -f "${CKS_PATH}/bzImage-${PLATFORM}-${pkver}.gz" ] && [ -f "${CKS_PATH}/modules-${PLATFORM}-${pkver}.tgz" ]
}

get_latest_pat_ver() {
  local ver="$1"
  local attempt pj parsed
  for attempt in 1 2 3; do
    pj="$(python3 "${WORK_PATH}/include/functions.py" getpats4mv -m "${MODEL}" -v "${ver}" 2>/dev/null || echo "{}")"
    parsed="$(python3 - "${pj}" <<'PYEOF'
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    data = {}
if not isinstance(data, dict) or not data:
    sys.exit(1)
def key(v):
    return [int(x) if x.isdigit() else x for x in v.replace("-", ".").split(".")]
# Prefer full installable DSM_*.pat firmware packages; skip small incremental /criticalupdate/ nano packs
full = {
    k: v for k, v in data.items()
    if isinstance(v, dict)
    and "/criticalupdate/" not in str(v.get("url", "")).lower()
    and "DSM_" in str(v.get("url", ""))
}
pool = full if full else data
print(sorted(pool.keys(), key=key, reverse=True)[0])
PYEOF
    )" || parsed=""
    if [ -n "${parsed}" ]; then
      echo "${parsed}"
      return 0
    fi
    if [ "${attempt}" -lt 3 ]; then
      echo "  -> Synology PAT query for ${MODEL} DSM ${ver} returned empty (attempt ${attempt}/3); retrying in $((attempt * 3))s..." >&2
      sleep $((attempt * 3))
    fi
  done
  return 1
}

sort_versions_desc() {
  python3 -c '
import sys
items = [line.strip() for line in sys.stdin if line.strip()]
def key(v):
    return [int(x) if x.isdigit() else x for x in v.replace("-", ".").split(".")]
for v in sorted(set(items), key=key, reverse=True):
    print(v)
'
}

SELECTED_VER=""
SELECTED_PAT_VER=""
if [ "${TARGET_DSM_VERSION}" = "latest" ]; then
  CANDIDATES="$(readConfigEntriesArray "platforms.${PLATFORM}.productvers" "${WORK_PATH}/platforms.yml" | sort_versions_desc)"
  while IFS= read -r V; do
    [ -n "${V}" ] || continue
    echo "Checking candidate DSM ${V} for ${MODEL} (${PLATFORM})..."
    if [ "${TARGET_KERNEL}" = "custom" ] && ! has_cks_for_ver "${V}"; then
      echo "  -> Skipping DSM ${V}: no custom kernel (rr-cks) found for ${PLATFORM}-${V}"
      continue
    fi
    PAT_VER="$(get_latest_pat_ver "${V}" || true)"
    if [ -z "${PAT_VER}" ]; then
      echo "  -> Skipping DSM ${V}: no downloadable Synology PAT found yet"
      continue
    fi
    SELECTED_VER="${V}"
    SELECTED_PAT_VER="${PAT_VER}"
    echo "  -> Selected latest buildable DSM ${SELECTED_VER} (PAT ${SELECTED_PAT_VER})"
    break
  done <<<"${CANDIDATES}"
  [ -n "${SELECTED_VER}" ] || die "No buildable DSM version found for ${MODEL} (kernel=${TARGET_KERNEL})"
else
  SELECTED_VER="${TARGET_DSM_VERSION}"
  if [ "${TARGET_KERNEL}" = "custom" ] && ! has_cks_for_ver "${SELECTED_VER}"; then
    die "Requested custom kernel for ${MODEL} DSM ${SELECTED_VER}, but matching CKs files are missing in ${CKS_PATH}"
  fi
  SELECTED_PAT_VER="$(get_latest_pat_ver "${SELECTED_VER}" || true)"
  [ -n "${SELECTED_PAT_VER}" ] || die "No downloadable Synology PAT found for ${MODEL} DSM ${SELECTED_VER}"
  echo "Resolved pinned DSM ${SELECTED_VER} -> PAT ${SELECTED_PAT_VER}"
fi

# Set kernel BEFORE productversMenu so reconfiguringV populates matching kernel modules;
# passing the exact naturally-sorted PAT key avoids lexicographical sort bugs (e.g. u10 vs u2).
writeConfigKey "kernel" "${TARGET_KERNEL}" "${USER_CONFIG_FILE}"
/opt/rr/menu.sh productversMenu "${SELECTED_PAT_VER}"

# Guard against menu.sh returning 0 on dialog cancel/mismatch
RESOLVED_PRODUCTVER="$(readConfigKey "productver" "${USER_CONFIG_FILE}")"
RESOLVED_PATURL="$(readConfigKey "paturl" "${USER_CONFIG_FILE}")"
RESOLVED_KVER="$(readConfigKey "kver" "${USER_CONFIG_FILE}")"
RESOLVED_SN="$(readConfigKey "sn" "${USER_CONFIG_FILE}")"
RESOLVED_MAC1="$(readConfigKey "mac1" "${USER_CONFIG_FILE}")"
[ -n "${RESOLVED_PRODUCTVER}" ] || die "productversMenu did not populate productver for ${MODEL} ${SELECTED_VER}"
[ -n "${RESOLVED_PATURL}" ] || die "productversMenu did not populate paturl for ${MODEL} ${SELECTED_VER}"
[ -n "${RESOLVED_KVER}" ] || die "productversMenu did not populate kver for ${MODEL} ${SELECTED_VER}"
[ -n "${RESOLVED_SN}" ] || die "modelMenu did not generate sn for ${MODEL}"
[ -n "${RESOLVED_MAC1}" ] || die "modelMenu did not generate mac1 for ${MODEL}"

ACTUAL_KERNEL="$(readConfigKey "kernel" "${USER_CONFIG_FILE}")"
if [ "${TARGET_KERNEL}" = "custom" ] && [ "${ACTUAL_KERNEL}" != "custom" ]; then
  die "Expected kernel=custom for ${MODEL} DSM ${SELECTED_VER}, but RR fell back to kernel=${ACTUAL_KERNEL}"
fi

# Re-assert minimal PVE flags & mandatory addons after reconfiguringV
initConfigKey "addons.vmtools" "" "${USER_CONFIG_FILE}"
initConfigKey "addons.diskcompat" "" "${USER_CONFIG_FILE}"
if [ "${LOADER_EDITION}" = "mini" ]; then
  deleteConfigKey "addons.reboottoloader" "${USER_CONFIG_FILE}" || true
fi
writeConfigKey "rd-compressed" "true" "${USER_CONFIG_FILE}"
writeConfigKey "directboot" "true" "${USER_CONFIG_FILE}"
writeConfigKey "dsmlogo" "true" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.mev" "kvm" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.nomodeset" "" "${USER_CONFIG_FILE}"
writeConfigKey "cmdline.video" "efifb:off" "${USER_CONFIG_FILE}"

echo "=== [4/6] Building patched zImage-dsm and initrd-dsm via upstream menu.sh make ==="
/opt/rr/menu.sh make

[ -s "${MOD_ZIMAGE_FILE}" ] || die "Missing built ${MOD_ZIMAGE_FILE}"
[ -s "${MOD_RDGZ_FILE}" ] || die "Missing built ${MOD_RDGZ_FILE}"

echo "=== [5/6] Generating authoritative direct-boot cmdline via upstream boot.sh ==="
# Run upstream boot.sh directly inside Docker (boot.sh skips reboot under /.dockerenv),
# guaranteeing 100% inheritance of all upstream platform cmdline flags & rsysenv!
writeConfigKey "bootwait" "0" "${USER_CONFIG_FILE}"
/opt/rr/boot.sh

# Restore user-facing bootwait (used when entering Buildroot / 7681 menu)
writeConfigKey "bootwait" "1" "${USER_CONFIG_FILE}"

RAW_CMDLINE="$(grub-editenv "${USER_GRUBENVFILE}" list | sed -n 's/^dsm_cmdline=//p')"
[ -n "${RAW_CMDLINE}" ] || die "Upstream boot.sh did not write dsm_cmdline to ${USER_GRUBENVFILE}"
echo "Upstream boot.sh dsm_cmdline: ${RAW_CMDLINE}"

# Strip only container-dependent tokens (noefi/withefi and pre-shrink dom_szmax);
# preserve 100% of upstream platform parameters untouched.
CMDLINE_BASE="$(python3 - "${RAW_CMDLINE}" <<'PYEOF'
import sys
tokens = sys.argv[1].split()
filtered = []
for tok in tokens:
    if tok in ("noefi", "withefi") or tok.startswith("dom_szmax="):
        continue
    filtered.append(tok)
print(" ".join(filtered))
PYEOF
)"

echo "${CMDLINE_BASE}" | grep -qw 'mev=kvm' || die "Expected mev=kvm in upstream boot.sh dsm_cmdline"
echo "${CMDLINE_BASE}" | grep -qw 'nomodeset' || die "Expected nomodeset in upstream boot.sh dsm_cmdline"
echo "${CMDLINE_BASE}" | grep -qw 'video=efifb:off' || die "Expected video=efifb:off in upstream boot.sh dsm_cmdline"
echo "${CMDLINE_BASE}" | grep -q "syno_hw_version=${MODEL}" || die "Expected syno_hw_version=${MODEL} in dsm_cmdline"

# Clean downloaded PAT cache, write rr-mini-pve Buildroot branding banner (AddTips), and run onePlatform
/opt/rr/menu.sh cleanCache || rm -rf "${PART3_PATH}/dl"
if [ "${LOADER_EDITION}" = "buildroot" ] || [ "${LOADER_EDITION}" = "all" ]; then
  cat <<'TIPSEOF' >"${PART3_PATH}/AddTips"
================================================================
 rr-mini-pve (Buildroot Single-Platform for Proxmox VE)
 Repo: https://github.com/sleel/rr-mini-pve
================================================================
TIPSEOF
  echo "Running upstream menu.sh onePlatform..."
  /opt/rr/menu.sh onePlatform
fi

echo "=== [6/6] Inspecting virtio_balloon support (gate=${REQUIRE_VIRTIO_BALLOON}) ==="
PLATFORM="$(readConfigKey "platform" "${USER_CONFIG_FILE}")"
MODEL="$(readConfigKey "model" "${USER_CONFIG_FILE}")"
PRODUCTVER="$(readConfigKey "productver" "${USER_CONFIG_FILE}")"
BUILDNUM="$(readConfigKey "buildnum" "${USER_CONFIG_FILE}")"
SMALLNUM="$(readConfigKey "smallnum" "${USER_CONFIG_FILE}")"
KVER="$(readConfigKey "kver" "${USER_CONFIG_FILE}")"
KVER_MAJOR="$(echo "${KVER:-4}" | cut -d'.' -f1)"
KERNEL="$(readConfigKey "kernel" "${USER_CONFIG_FILE}")"
LKM="$(readConfigKey "lkm" "${USER_CONFIG_FILE}")"
PATURL="$(readConfigKey "paturl" "${USER_CONFIG_FILE}")"
PATSUM="$(readConfigKey "patsum" "${USER_CONFIG_FILE}")"

# Binary-safe detection (no dependency on GNU binutils 'strings', immune to SIGPIPE)
VIRTIO_BALLOON_STATUS="not-found"
if (set +o pipefail; xz -dc "${MOD_RDGZ_FILE}" 2>/dev/null | cpio -t 2>/dev/null | grep -q 'virtio_balloon\.ko'); then
  VIRTIO_BALLOON_STATUS="module (virtio_balloon.ko in initrd-dsm)"
else
  VMLINUX_TMP="/tmp/vmlinux-balloon-check"
  rm -f "${VMLINUX_TMP}"
  if extract-vmlinux "${MOD_ZIMAGE_FILE}" >"${VMLINUX_TMP}" 2>/dev/null && [ -s "${VMLINUX_TMP}" ]; then
    if grep -aq 'virtio_balloon' "${VMLINUX_TMP}"; then
      VIRTIO_BALLOON_STATUS="built-in (compiled into zImage-dsm)"
    fi
  fi
  rm -f "${VMLINUX_TMP}"
fi
echo "virtio_balloon check: ${VIRTIO_BALLOON_STATUS}"

if [ "${REQUIRE_VIRTIO_BALLOON}" = "true" ] && [ "${VIRTIO_BALLOON_STATUS}" = "not-found" ]; then
  die "Quality gate failed: REQUIRE_VIRTIO_BALLOON=true for ${MODEL} (${KERNEL}), but virtio_balloon was not found in initrd-dsm or zImage-dsm!"
fi

# Export grub.img.gz from the exact matching RR container
cp -f "${WORK_PATH}/grub.img.gz" "${OUT_DIR}/grub.img.gz"

DSM_FULL_VER="${PRODUCTVER}-${BUILDNUM}$([ "${SMALLNUM:-0}" = "0" ] || echo "u${SMALLNUM}")"
ZIMAGE_MB="$(du -m "${MOD_ZIMAGE_FILE}" | awk '{print $1}')"
INITRD_MB="$(du -m "${MOD_RDGZ_FILE}" | awk '{print $1}')"
ADDONS_LIST="$(readConfigMap "addons" "${USER_CONFIG_FILE}" | awk -F':' '{print $1}' | tr '\n' ',' | sed 's/,$//')"

cat <<EOF >"${OUT_DIR}/build-meta.env"
LOADER_EDITION=$(printf '%q' "${LOADER_EDITION}")
RR_VERSION=$(printf '%q' "${RR_VERSION:-unknown}")
MODEL=$(printf '%q' "${MODEL}")
PLATFORM=$(printf '%q' "${PLATFORM}")
PRODUCTVER=$(printf '%q' "${PRODUCTVER}")
BUILDNUM=$(printf '%q' "${BUILDNUM}")
SMALLNUM=$(printf '%q' "${SMALLNUM:-0}")
DSM_FULL_VER=$(printf '%q' "${DSM_FULL_VER}")
KVER=$(printf '%q' "${KVER}")
KVER_MAJOR=$(printf '%q' "${KVER_MAJOR}")
KERNEL=$(printf '%q' "${KERNEL}")
LKM=$(printf '%q' "${LKM}")
PATURL=$(printf '%q' "${PATURL}")
PATSUM=$(printf '%q' "${PATSUM}")
ADDONS_LIST=$(printf '%q' "${ADDONS_LIST}")
SATADOM=$(printf '%q' "$(readConfigKey "satadom" "${USER_CONFIG_FILE}")")
VIRTIO_BALLOON_STATUS=$(printf '%q' "${VIRTIO_BALLOON_STATUS}")
ZIMAGE_MB=$(printf '%q' "${ZIMAGE_MB}")
INITRD_MB=$(printf '%q' "${INITRD_MB}")
DSM_CMDLINE_BASE=$(printf '%q' "${CMDLINE_BASE}")
EOF

echo "=== Build inside Docker completed ==="
cat "${OUT_DIR}/build-meta.env"
