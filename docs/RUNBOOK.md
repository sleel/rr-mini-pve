# Proxmox VE Production Operations & Recovery Runbook

## 1. Choosing Between the Two Editions & Upgrade Policy

| Edition | Release Tag Prefix | Actual SSD Usage (`local-lvm`) | DSM `Update X` / Minor Updates |
|---|---|---|---|
| **Single-Platform Buildroot** (Recommended when applying frequent DSM security updates) | `buildroot-rr-*` | **~320–450 MiB** | **Supported directly in DSM Control Panel**: first boot goes straight into DSM (`next_entry=direct`); after installing `Update X` or minor updates, the next reboot enters RR Buildroot once, automatically repatches `zImage-dsm` & `initrd-dsm`, and returns to `directboot`. |
| **Mini Direct-Boot** (Jun-style minimal) | `mini-rr-*` | **~110–160 MiB** | Pure userspace `Update X` usually works (take a PVE snapshot first); **DO NOT** run major/kernel DSM upgrades inside DSM Control Panel without replacing the boot disk with a matching new Release first. |

---

## 2. Standard Deployment / Boot Disk Swap Procedure (Zero-Risk Rollback)

Assuming VM ID `200`, storage `local-lvm`, current boot disk on `sata0`:

### Step 1: Download & Verify Integrity on PVE Host
```bash
cd /tmp
curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/<TAG>/SHA256SUMS.txt"
curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/<TAG>/<FILE.img.gz>"
sha256sum -c SHA256SUMS.txt --ignore-missing
```

### Step 2: Shut Down VM & Keep Old Boot Disk as Rollback Copy
```bash
qm shutdown 200 --timeout 120
# Detach old sata0 (becomes unused0 — DO NOT delete until new boot is verified!)
qm set 200 --delete sata0
```

### Step 3: Import & Attach New Boot Disk
```bash
gzip -dc /tmp/<FILE.img.gz> > /tmp/rr-boot.img
qm importdisk 200 /tmp/rr-boot.img local-lvm
rm -f /tmp/rr-boot.img
# Replace vm-200-disk-N with the newly imported volume printed by qm importdisk
qm set 200 --sata0 local-lvm:vm-200-disk-N,discard=on
qm set 200 --boot order=sata0
qm start 200
```

### Step 4: Verify Space Savings & Clean Up Old Rollback Disk (Important on 32GB SSDs)
After confirming DSM boots cleanly and is healthy:
```bash
# Inspect real thin-pool allocation
lvs -o lv_name,lv_size,data_percent pve
# Once verified, remove old unused0 disk in PVE UI or via:
# qm set 200 --delete unused0
```

### Step 5: Rollback Procedure (If Anything Fails)
```bash
qm stop 200
qm set 200 --delete sata0
qm set 200 --sata0 local-lvm:vm-200-disk-OLD,discard=on
qm start 200
```

---

## 3. Post-Boot Production Acceptance Checks

### 3.1 Verify PVE 9 Memory Reporting & `virtio_balloon` (SA6400)
On the PVE host:
```bash
pvesh get /nodes/$(hostname)/qemu/200/status/current --output-format json-pretty
```
Expected healthy state on **PVE 9 + SA6400 (`custom`)**:
- `ballooninfo` contains valid `last_update` (non-zero timestamp) and `free_mem` / `total_mem`.
- `mem` drops from >100% (`memhost`) down to ~20%–30% matching DSM Resource Monitor.
- Note: When PCIe passthrough (`hostpci0`, e.g., USB xHCI controller) is attached, `memhost` legitimately remains ~102% due to VFIO DMA pinning + QEMU process overhead.

Inside DSM via SSH:
```bash
ls -ld /sys/bus/virtio/drivers/virtio_balloon
lsmod | grep -i virtio
systemctl status qemu-guest-agent || ps aux | grep -i qemu-ga
```

### 3.2 Recommended PVE VM Configuration Baseline
- `machine: q35`, `bios: ovmf`, `cpu: host`
- `net0: virtio=...,bridge=vmbr0`
- `agent: 1`
- `balloon`: omit (default enabled, Min = Max = `memory`, stats-only without reclaiming VFIO-pinned RAM)
- Optional diagnostics: `qm set 200 --serial0 socket` (view GRUB/kernel boot logs via `qm terminal 200`)
- **2GB RAM Note (Buildroot Edition)**: If DSM `Update X` triggers Buildroot auto-repatch in a `2048 MiB` VM, standard `rd.gz` repatching normally succeeds in tmpfs; if a major DSM upgrade ever runs tight on `/tmp`, temporarily bump `memory: 4096` for that single reboot and revert to `2048` afterward.

---

## 4. Emergency Recovery & Configuration Menu

- **Buildroot Edition**:
  - From DSM SSH, run `sudo /usr/bin/loader-reboot.sh "config"` to boot directly into RR 7681 Web Terminal (`Configure loader`).
  - GRUB also exposes `Boot DSM`, `Boot Recovery`, `Force re-install DSM`, and `Configure loader`.
- **Mini Direct-Boot Edition**:
  - Press `Esc` / arrow key during the 1-second GRUB timeout to pick `Force re-install DSM (Junior)` or `Boot DSM Recovery`.

## 5. CI Failure Triage
- **`virtio_balloon` Quality Gate Failed on `SA6400`**: Upstream `rr-cks` dropped or changed `virtio_balloon`. Inspect `build` logs before releasing; emergency manual override is `allow_missing_balloon=true`.
- **QEMU UEFI Boot Smoke Test Failed**: Inspect the serial console dump in GitHub Actions logs (`dsm-direct` or `rr-buildroot` pass) for GRUB ext4 errors, missing files, or kernel/initramfs panics. Releases are automatically blocked on failure.
