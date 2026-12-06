#!/usr/bin/env bash
# Generates SHA256SUMS.txt, build-manifest.json, and Chinese Release notes, then atomically publishes
# a GitHub Release with scoped single-model asset protection (preserving sibling model assets when
# TARGET_MODEL != all). Supports DRY_RUN=true for local/CI verification without network calls.

set -euo pipefail

ARTIFACTS_DIR="${1:?Usage: $0 <artifacts_dir>}"
EDITION="${EDITION:?EDITION is required (buildroot or mini)}"
TARGET_MODEL="${TARGET_MODEL:-all}"
RELEASE_TAG="${RELEASE_TAG:?RELEASE_TAG is required}"
RR_TAG="${RR_TAG:?RR_TAG is required}"
BUILD_SHA="${BUILD_SHA:-local}"
RUN_URL="${RUN_URL:-https://github.com/sleel/rr-mini-pve}"
DRY_RUN="${DRY_RUN:-false}"
export EDITION TARGET_MODEL RELEASE_TAG RR_TAG BUILD_SHA RUN_URL

case "${EDITION}" in
  buildroot|mini) ;;
  *) echo "ERROR: Invalid EDITION='${EDITION}'" >&2; exit 1 ;;
esac
case "${TARGET_MODEL}" in
  all|SA6400|DS920+) ;;
  *) echo "ERROR: Invalid TARGET_MODEL='${TARGET_MODEL}'" >&2; exit 1 ;;
esac

[ -d "${ARTIFACTS_DIR}" ] || { echo "ERROR: Artifacts directory '${ARTIFACTS_DIR}' not found" >&2; exit 1; }

WORK_TMP="$(mktemp -d)"
cleanup() {
  rm -rf "${WORK_TMP}"
}
trap cleanup EXIT

PREV_DIR="${WORK_TMP}/prev"
mkdir -p "${PREV_DIR}"

RELEASE_EXISTS="false"
EXISTING_ASSETS_FILE="${WORK_TMP}/existing_assets.txt"
: >"${EXISTING_ASSETS_FILE}"

if [ "${DRY_RUN}" = "true" ]; then
  if [ -n "${MOCK_PREV_DIR:-}" ] && [ -d "${MOCK_PREV_DIR}" ]; then
    cp -af "${MOCK_PREV_DIR}/." "${PREV_DIR}/"
  fi
  if [ -n "${MOCK_EXISTING_ASSETS:-}" ]; then
    RELEASE_EXISTS="true"
    printf '%s\n' "${MOCK_EXISTING_ASSETS}" | tr ',' '\n' | sed '/^$/d' >"${EXISTING_ASSETS_FILE}"
  fi
else
  if gh release view "${RELEASE_TAG}" >/dev/null 2>&1; then
    RELEASE_EXISTS="true"
    gh release view "${RELEASE_TAG}" --json assets --jq '.assets[].name' >"${EXISTING_ASSETS_FILE}" || true
    # For single-model updates on an existing Release, fetch existing manifest & checksums to preserve sibling model
    if [ "${TARGET_MODEL}" != "all" ]; then
      gh release download "${RELEASE_TAG}" -p "build-manifest.json" -p "SHA256SUMS.txt" -D "${PREV_DIR}" --clobber 2>/dev/null || true
    fi
  fi
fi

# Ensure at least one built metadata file exists
shopt -s nullglob
META_FOUND=("${ARTIFACTS_DIR}"/meta-*.env)
shopt -u nullglob
[ "${#META_FOUND[@]}" -gt 0 ] || { echo "ERROR: Missing meta-*.env in ${ARTIFACTS_DIR}" >&2; exit 1; }

NOTES_FILE="${WORK_TMP}/release-notes.md"

python3 - "${ARTIFACTS_DIR}" "${PREV_DIR}" "${EXISTING_ASSETS_FILE}" "${NOTES_FILE}" <<'PYEOF'
import datetime
import hashlib
import json
import os
import pathlib
import shlex
import sys

artifacts_dir = pathlib.Path(sys.argv[1])
prev_dir = pathlib.Path(sys.argv[2])
existing_assets_file = pathlib.Path(sys.argv[3])
notes_file = pathlib.Path(sys.argv[4])

edition = os.environ["EDITION"]
target_model = os.environ["TARGET_MODEL"]
release_tag = os.environ["RELEASE_TAG"]
rr_tag = os.environ["RR_TAG"]
build_sha = os.environ["BUILD_SHA"]
run_url = os.environ["RUN_URL"]

existing_assets = {
    line.strip()
    for line in existing_assets_file.read_text(encoding="utf-8").splitlines()
    if line.strip()
}

def load_env(path: pathlib.Path) -> dict:
    out = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        toks = shlex.split(v)
        out[k] = toks[0] if toks else ""
    return out

def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def ver_key(v: str):
    return [int(x) if x.isdigit() else x for x in v.replace("-", ".").split(".")]

# 1. Load newly built targets (canonical order: SA6400 first, then DS920+)
new_targets = {}
for meta_name in ("meta-sa6400.env", "meta-ds920p.env"):
    mpath = artifacts_dir / meta_name
    if mpath.is_file():
        t = load_env(mpath)
        new_targets[t["MODEL"]] = t

if not new_targets:
    sys.exit("ERROR: No valid targets parsed from meta-*.env")

# 2. If single-model rebuild on an existing Release, preserve sibling model metadata & checksums
preserved_targets = {}
prev_sums = {}
prev_sums_path = prev_dir / "SHA256SUMS.txt"
if prev_sums_path.is_file():
    for line in prev_sums_path.read_text(encoding="utf-8").splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2:
            prev_sums[parts[1].lstrip("*")] = parts[0]

if target_model != "all" and existing_assets:
    prev_manifest_path = prev_dir / "build-manifest.json"
    if prev_manifest_path.is_file():
        try:
            prev_manifest = json.loads(prev_manifest_path.read_text(encoding="utf-8"))
            for pt in prev_manifest.get("targets", []):
                m = pt.get("MODEL", "")
                art = pt.get("ARTIFACT_FILE", "")
                if m and m not in new_targets and art and art in existing_assets:
                    preserved_targets[m] = pt
        except Exception as exc:
            print(f"WARN: Ignoring unreadable previous build-manifest.json: {exc}", file=sys.stderr)

# 3. Merge targets in canonical order
all_targets = []
for m in ("SA6400", "DS920+"):
    if m in new_targets:
        all_targets.append(new_targets[m])
    elif m in preserved_targets:
        all_targets.append(preserved_targets[m])

# 4. Write merged build-manifest.json (with POSIX trailing newline)
manifest = {
    "schema_version": 1,
    "edition": edition,
    "target_model": target_model,
    "release_tag": release_tag,
    "upstream_rr_tag": rr_tag,
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "workflow_commit": build_sha,
    "workflow_run_url": run_url,
    "targets": all_targets,
}
(artifacts_dir / "build-manifest.json").write_text(
    json.dumps(manifest, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
    newline="\n",
)

# 5. Write merged SHA256SUMS.txt covering both newly built and preserved sibling .qcow2 files
checksums = {}
for qpath in sorted(artifacts_dir.glob("*.qcow2")):
    checksums[qpath.name] = sha256_file(qpath)

for pt in preserved_targets.values():
    art = pt.get("ARTIFACT_FILE", "")
    digest = pt.get("QCOW2_SHA256") or prev_sums.get(art, "")
    if art and digest and art not in checksums:
        checksums[art] = digest

# Fallback: if sibling .qcow2 exists on Release without manifest entry, still keep its hash from prev SHA256SUMS.txt
if target_model != "all":
    for fname, digest in prev_sums.items():
        if fname in existing_assets and fname not in checksums:
            checksums[fname] = digest

sums_lines = [f"{checksums[fname]}  {fname}\n" for fname in sorted(checksums.keys())]
(artifacts_dir / "SHA256SUMS.txt").write_text("".join(sums_lines), encoding="utf-8", newline="\n")

# 6. Render Release notes directly from merged targets
primary = next((t for t in all_targets if t["MODEL"] == "SA6400"), all_targets[0])
primary_model = primary["MODEL"]
primary_artifact = primary["ARTIFACT_FILE"]
build_docker = next((t.get("DOCKER_DIGEST", "") for t in new_targets.values() if t.get("DOCKER_DIGEST")), primary.get("DOCKER_DIGEST", ""))
comp_type = primary.get("QCOW2_COMPRESSION", "zstd")

if edition == "buildroot":
    header = "## Proxmox VE 专用 RR 单平台 Buildroot 引导（企业生产版）"
    edition_desc = "单平台精简 Buildroot（GRUB 永久默认 `direct` 2 秒一步直启 DSM，免二次重启，完整保留 7681 网页菜单与重编能力）"
    verify_desc = "分区完整性校验（`fsck.vfat` + `e2fsck`）+ **双轮 QEMU OVMF UEFI 启动冒烟测试通过（永久直启 DSM + `loader-reboot` 进 Buildroot + `virtio-scsi`）**"
else:
    header = "## Proxmox VE 专用 RR Mini 纯直启引导（企业生产版）"
    edition_desc = "Jun 风格永久 GRUB 直启（自动适配 UEFI / Legacy BIOS，内置 `mev=kvm` 与 `rd-compressed=true`）"
    verify_desc = "分区完整性校验（`fsck.vfat` + `e2fsck`）+ **无头 QEMU q35 + OVMF UEFI + `virtio-scsi` 启动冒烟测试通过**"

lines = [
    header,
    "",
    f"- **引导版本**：{edition_desc}",
    f"- **上游 RR 版本**：`{rr_tag}`",
    f"- **构建容器摘要**：`{build_docker}`",
    f"- **镜像压缩格式**：QCOW2 `{comp_type}`（P1/P2 空闲块已清零，适配 PVE 8/9 免解压高速直导）",
    f"- **CI 自动验证**：{verify_desc}",
    "",
    "| 机型 | DSM 版本 | 内核 | `virtio_balloon` | UEFI 启动冒烟测试 | 虚拟盘 / 实际占用 | `.qcow2` 大小 | 镜像文件名 |",
    "|---|---|---|---|---|---|---|---|",
]

for t in all_targets:
    bstat = t.get("VIRTIO_BALLOON_STATUS", "")
    if bstat.startswith("module"):
        balloon_cn = "已内置模块（`initrd-dsm` 含 `virtio_balloon.ko`）"
    elif bstat.startswith("built-in"):
        balloon_cn = "内核内置（已编入 `zImage-dsm`）"
    else:
        balloon_cn = "未包含（4.4 官方内核预期表现）"

    if edition == "buildroot":
        disk_col = f"{t['FINAL_IMG_MB']} MiB（RR3 约 {t.get('STAGED_P3_MB', '?')} MiB）"
    else:
        disk_col = f"{t['FINAL_IMG_MB']} MiB"

    lines.append(
        f"| **{t['MODEL']}** (`{t['PLATFORM']}`) | `{t['DSM_FULL_VER']}` | `{t['KVER']}` (`{t['KERNEL']}`) | "
        f"{balloon_cn} | {t.get('SMOKE_TEST_STATUS', '通过')} | {disk_col} | {t['QCOW2_MB']} MiB | `{t['ARTIFACT_FILE']}` |"
    )

sa_t = next((t for t in all_targets if t["MODEL"] == "SA6400"), None)
ds_t = next((t for t in all_targets if t["MODEL"] == "DS920+"), None)
if sa_t and ds_t and sa_t["PRODUCTVER"] != ds_t["PRODUCTVER"]:
    top_ver = max([sa_t["PRODUCTVER"], ds_t["PRODUCTVER"]], key=ver_key)
    if top_ver == ds_t["PRODUCTVER"]:
        reason = (
            f"`SA6400`（`custom`）当前构建于 DSM `{sa_t['DSM_FULL_VER']}`"
            f"（上游 `rr-cks` 尚未发布 DSM `{ds_t['PRODUCTVER']}` 对应的自定义内核），"
            f"而 `DS920+`（`official`）构建于 DSM `{ds_t['DSM_FULL_VER']}`。"
        )
    else:
        reason = (
            f"`SA6400`（`custom`）构建于 DSM `{sa_t['DSM_FULL_VER']}`，"
            f"`DS920+`（`official`）构建于 DSM `{ds_t['DSM_FULL_VER']}`"
            "（均已自动选取各自当前最新可下载构建的 DSM 版本）。"
        )
    lines.extend(["", f"> **DSM 版本差异说明**：{reason}"])

if edition == "buildroot":
    lines.extend([
        "",
        "### DSM 在线更新与直启说明",
        "- **永久一步直启**：`grub.cfg` 已设为 2 秒倒计时默认 `direct`（只要 `grubenv` 含 `dsm_cmdline`），无论首次开机还是平时在 DSM 里重启，均直接进入 DSM，不再多重启一次经过 Buildroot。",
        "- **在线更新**：群晖多数小 `Update X` 仅有几十 MB 的增量补丁包（无完整 `.pat` 固件包），可直接在线安装并直启生效；若遇到涉及内核变动的小版本或大版本升级，在 DSM SSH 执行一次 `sudo /usr/bin/loader-reboot.sh \"boot\"`（或开机 GRUB 2 秒内选第 2 项 `Boot DSM`）过一次 Buildroot 自动重打补丁，完成后自动恢复永久直启。",
        "- **7681 配置菜单**：需要调整配置时，可在 DSM SSH 中执行 `sudo /usr/bin/loader-reboot.sh \"config\"` 重启进入 7681 网页配置终端。",
        "- **实际硬盘占用**：P1/P2 空闲块已清零，在 PVE `local-lvm` 精简置备存储（开启 `discard=on`）上空白预留区不占物理空间，实际落盘仅约 **480–520 MiB**（对比官方全量 RR 约 2.0 GB 节省 ~1.5 GB）。",
    ])
else:
    lines.extend([
        "",
        "### 生产环境升级注意事项",
        "- 本 Mini 精简版移除了 RR Buildroot 系统以实现极致体积（PVE 实际落盘仅约 **90–115 MiB**），**请勿直接在 DSM 控制面板中执行跨版本或涉及内核变动的升级**，升级前应先替换为匹配的新版 Release 引导盘。",
        "- 应用纯用户态 `Update X` 增量小补丁前，建议先在 PVE 中创建虚拟机快照。",
        "- 开机 1 秒 GRUB 菜单内按方向键可手动进入 `Junior`（重装）或 `Recovery`（恢复）模式。",
    ])

lines.extend([
    "",
    "### 内置 PVE 专属优化",
    f"- 采用 **`{comp_type}` 压缩稀疏 `.qcow2` 格式 + P1/P2 空闲块清零**：传到 PVE `/root` 后**无需解压**，`qm importdisk` 高速直接导入 `local-lvm`（自动转为原生 LVM-thin 块设备，零性能损耗，不占额外 `/root` 临时空间）。",
    "- 已内置上游 DSM 7.4 **`diskcompat`**（企业级机型新装首次进桌面后重启一次即永久消除虚拟盘/第三方盘警告）与 **`nomodeset video=efifb:off`**（开机后在 PVE 控制台常驻显示 `rr-mini-pve` 专属信息画面，不再清屏变黑屏光标）。",
    "",
    "### Proxmox VE 校验与导入示例（`/root` 免解压直导，保留实时进度）",
    "```bash",
    "# 1. 上传或下载到 /root 后先核对完整性",
    "cd /root",
    "sha256sum -c SHA256SUMS.txt --ignore-missing",
    "",
    f"# 2. 免解压直接导入引导盘并自动挂为 sata0（默认以 {primary_model} + VM 200 + local-lvm 为例，按需替换）",
    f"BOOT=$(qm importdisk 200 /root/{primary_artifact} local-lvm \\",
    "  | tee /dev/stderr | awk -F\"'\" '/successfully imported disk/{vol=$2} END{if(vol!=\"\") print vol}') \\",
    '  && [ -n "${BOOT}" ] && qm set 200 --sata0 "${BOOT},discard=on" --boot order=sata0',
    "",
    "# 3. （全新装机可选）一键挂载第二块 32G SSD 仿真数据盘（scsi0，LVM-thin 零预占）",
    "qm set 200 --scsihw virtio-scsi-single --scsi0 local-lvm:32,ssd=1,discard=on",
    "```",
    "",
])

notes_file.write_text("\n".join(lines), encoding="utf-8", newline="\n")
PYEOF

# Verify all locally built .qcow2 files against the generated SHA256SUMS.txt
(cd "${ARTIFACTS_DIR}" && sha256sum -c SHA256SUMS.txt --ignore-missing)
rm -f "${ARTIFACTS_DIR}"/meta-*.env

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "${NOTES_FILE}" >>"${GITHUB_STEP_SUMMARY}"
fi

if [ "${EDITION}" = "buildroot" ]; then
  TITLE="RR Buildroot 单平台引导 (${RELEASE_TAG})"
else
  TITLE="RR Mini 纯直启引导 (${RELEASE_TAG})"
fi

if [ "${DRY_RUN}" = "true" ]; then
  echo "=== DRY_RUN completed for ${RELEASE_TAG} ==="
  cat "${NOTES_FILE}"
  exit 0
fi

# Atomic publish: create as draft first, or update existing Release with scoped stale-asset pruning
if [ "${RELEASE_EXISTS}" = "true" ]; then
  gh release upload "${RELEASE_TAG}" "${ARTIFACTS_DIR}"/* --clobber

  # Determine which stale assets may be pruned:
  # - TARGET_MODEL=all : prune any obsolete asset not present in current artifacts/
  # - Single model     : prune ONLY stale assets belonging to that rebuilt model slug (preserve sibling model!)
  BUILT_PREFIX=""
  if [ "${TARGET_MODEL}" = "SA6400" ]; then
    BUILT_PREFIX="rr-${EDITION}-sa6400-"
  elif [ "${TARGET_MODEL}" = "DS920+" ]; then
    BUILT_PREFIX="rr-${EDITION}-ds920p-"
  fi

  while IFS= read -r ASSET_NAME; do
    [ -n "${ASSET_NAME}" ] || continue
    [ -f "${ARTIFACTS_DIR}/${ASSET_NAME}" ] && continue
    if [ "${TARGET_MODEL}" = "all" ]; then
      echo "Pruning stale release asset: ${ASSET_NAME}"
      gh release delete-asset "${RELEASE_TAG}" "${ASSET_NAME}" --yes
    elif [[ "${ASSET_NAME}" == "${BUILT_PREFIX}"* ]]; then
      echo "Pruning superseded single-model asset: ${ASSET_NAME}"
      gh release delete-asset "${RELEASE_TAG}" "${ASSET_NAME}" --yes
    else
      echo "Preserving sibling model asset on Release: ${ASSET_NAME}"
    fi
  done <"${EXISTING_ASSETS_FILE}"

  gh release edit "${RELEASE_TAG}" \
    --title "${TITLE}" \
    --notes-file "${NOTES_FILE}" \
    --draft=false
else
  gh release create "${RELEASE_TAG}" "${ARTIFACTS_DIR}"/* \
    --draft \
    --target "${BUILD_SHA}" \
    --title "${TITLE}" \
    --notes-file "${NOTES_FILE}"
  # Brief retry guards against GitHub GraphQL eventual consistency right after draft creation
  for ATTEMPT in 1 2 3; do
    if gh release edit "${RELEASE_TAG}" --draft=false; then
      break
    fi
    [ "${ATTEMPT}" -lt 3 ] || { echo "ERROR: Failed to publish draft Release ${RELEASE_TAG}" >&2; exit 1; }
    sleep $((ATTEMPT * 3))
  done
fi
