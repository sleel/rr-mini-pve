# Proxmox VE 生产环境部署、验收与回滚运维手册

## 一、两个版本如何选择与升级策略

| 版本 | Release 标签前缀 | PVE `local-lvm` 实际落盘占用 | DSM `Update X` / 小版本更新策略 |
|---|---|---|---|
| **Buildroot 单平台版**（推荐日常长期使用，适合常跟进安全补丁） | `buildroot-rr-*` | 约 **480–520 MiB** | **永久 2 秒 `direct` 一步直启 + 保留 Buildroot 退路**：平时开关机直接进 DSM 不再二次重启；纯用户态增量 `Update X` 直接在线升级，遇动内核/跨版本升级执行 `sudo /usr/bin/loader-reboot.sh "boot"`（或开机 GRUB 2 秒内选 `Boot DSM`）过一次 Buildroot 自动重打补丁，并完整保留 7681 网页配置菜单。 |
| **Mini 纯直启版**（Jun 风格极致省空间） | `mini-rr-*` | 约 **90–115 MiB** | 纯用户态增量 `Update X` 补丁通常可直接更新（更新前务必先打 PVE 快照）；**切勿**在 DSM 控制面板直接跨大版本或更新内核，升级前需先替换为对应新版 Release 引导盘。 |

> **关于 DSM `Update X` 小升级包的重要说明**：群晖发布的很多 `Update X` 安全补丁仅有几十 MB 的增量升级包（`/criticalupdate/`），并没有重新打包完整 `.pat` 固件。因此本仓库 CI 仅跟踪**完整 `.pat` 固件包**与上游 `RROrg/rr` 新版本——遇到纯增量 `Update X` 时**无需等待新引导 Release**，直接沿用现有引导盘在 DSM 控制面板在线更新即可。

---

## 二、标准部署与引导盘无损切换流程（零风险回滚）

以下示例假设虚拟机 ID 为 `200`，存储池为 `local-lvm`，当前引导盘挂载在 `sata0`：

### 第 1 步：在 PVE 宿主机 `/root` 自动拉取最新 Release（或手动上传）并校验完整性
```bash
cd /root
# 自动查询最新 Buildroot Release 并下载 SHA256SUMS.txt 与 SA6400 镜像（免 GitHub API 403 限流）
# 如需 Mini 或 DS920+，将 buildroot-rr- 改 mini-rr- 或 sa6400 改 ds920p；若已手动上传到 /root 可跳过前 5 行直接校验
TAG=$(curl -fsSL "https://github.com/sleel/rr-mini-pve/releases.atom" \
  | grep -oE 'releases/tag/buildroot-rr-[^"<]+' | head -n1 | sed 's|releases/tag/||')
[ -n "${TAG}" ] && curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/${TAG}/SHA256SUMS.txt"
FILE=$(awk '/rr-buildroot-sa6400-.*\.qcow2$/{print $2; exit}' SHA256SUMS.txt)
echo "目标 Release: ${TAG} / ${FILE}"
[ -n "${FILE}" ] && curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/${TAG}/${FILE}" \
  && sha256sum -c SHA256SUMS.txt --ignore-missing
```

### 第 2 步：优雅关机并解绑旧引导盘（保留作回滚备份）
```bash
# 若为全新空虚拟机或已关机，可跳过关机与解绑步骤
qm shutdown 200 --timeout 120
# 仅从 sata0 分离旧引导盘（会变为 unused0，新盘验收通过前切勿删除！）
qm set 200 --delete sata0
qm config 200 | grep '^unused'
```

### 第 3 步：免解压直接导入引导盘（自动识别卷名、保留实时进度，及可选挂载 32G `scsi0` 数据盘）并开机
```bash
# 1. 免解压直接导入 .qcow2 引导盘并自动挂为 sata0（未设置 FILE 时自动选取 /root 下最新的 Buildroot SA6400 .qcow2）
IMG="${FILE:+/root/${FILE}}"
IMG="${IMG:-$(ls -t /root/rr-buildroot-sa6400-*.qcow2 2>/dev/null | head -n1)}"
[ -f "${IMG}" ] && BOOT=$(qm importdisk 200 "${IMG}" local-lvm \
  | tee /dev/stderr | awk -F"'" '/successfully imported disk/{vol=$2} END{if(vol!="") print vol}') \
  && [ -n "${BOOT}" ] && qm set 200 --sata0 "${BOOT},discard=on" --boot order=sata0

# 2. （全新装机可选）一键挂载第二块 32G SSD 仿真数据盘（scsi0，LVM-thin 零预占）
# qm set 200 --scsihw virtio-scsi-single --scsi0 local-lvm:32,ssd=1,discard=on

qm start 200
```

### 第 4 步：核对硬盘空间节省情况并清理旧盘（32 GB 小盘宿主重要）
确认新引导盘正常启动进入 DSM 且业务无异常后执行：
```bash
# 查看 LVM-thin 真实物理占用
lvs -o lv_name,lv_size,data_percent pve

# 确认稳定后再删除旧的回滚盘 unused0（也可在 PVE 网页硬件页删除）：
# qm set 200 --delete unused0
```

### 第 5 步：快速回滚流程（如遇任何异常）
```bash
qm stop 200
# 查看第 2 步保留的旧引导盘卷名（通常为 unused0，如 local-lvm:vm-200-disk-0）
qm config 200 | grep '^unused'
# 将 unused0 原子挂回 sata0（原异常盘自动退回 unused，如有多个 unused 盘请按上一步输出手动指定 OLD_BOOT）
OLD_BOOT=$(qm config 200 | awk '/^unused0:/{print $2}')
[ -n "${OLD_BOOT}" ] && qm set 200 --sata0 "${OLD_BOOT},discard=on" --boot order=sata0
qm start 200
```

---

## 三、开机后生产验收检查

### 3.1 验证 PVE 9 内存上报与 `virtio_balloon`（`SA6400 custom`）
在 PVE 宿主机终端执行：
```bash
pvesh get "/nodes/$(hostname)/qemu/200/status/current" --output-format json-pretty
```
**PVE 9 + `SA6400 (custom)` 预期健康状态**：
- `ballooninfo` 中出现有效的 `last_update`（非 0 时间戳）以及 `free_mem`、`total_mem`；
- PVE 面板中的虚拟机内存占用 `mem`（按 `total_mem - free_mem` 计算，含 Linux 文件缓存）从原先的 >100%（回退读取 `memhost`）降至动态波动的 **40%–60%**，摆脱焊死 103% 现象；
- 说明：当虚拟机配置了 PCIe 硬件直通（如 USB xHCI 控制器 `hostpci0`）时，由于 VFIO DMA 内存锁定及 QEMU 进程自身开销，`memhost` 维持在 ~103% 属于正常现象；DSM 资源监控不计文件缓存，因此比 PVE 面板低 15%–25% 属于标准口径差异。

登录 DSM SSH 进一步确认驱动与 Guest Agent 状态：
```bash
ls -ld /sys/bus/virtio/drivers/virtio_balloon
lsmod | grep -i virtio
ps aux | grep -i '[q]emu-ga'
```

### 3.2 推荐 PVE 虚拟机配置基线
- 机型与固件：`machine: q35`、`bios: ovmf`、`cpu: host`
- 网卡：`net0: virtio=...,bridge=vmbr0`
- Guest Agent：`agent: 1`
- 内存气球：`balloon` 保持默认启用即可（不设下限即 Min = Max = `memory`，仅做内存统计上报，不会在开启 PCIe 直通时强制回收锁定内存）
- 可选串口排障：`qm set 200 --serial0 socket`（可在 PVE 宿主机用 `qm terminal 200` 实时查看 GRUB 与内核启动日志）
- **2 GB 内存机器提示（Buildroot 版）**：常规 `Update X` 在 2048 MiB 内存下可正常完成 Buildroot 自动重编；若未来遇到大型 DSM 跨版本升级导致 `/tmp` 内存盘吃紧，可临时将虚拟机内存调至 `4096 MiB` 跑完该次重启，再调回 `2048 MiB`。

---

## 四、应急恢复与 7681 配置菜单

- **Buildroot 单平台版**：
  - 在 DSM SSH 中执行 `sudo /usr/bin/loader-reboot.sh "config"`，下次重启将直接进入 RR 7681 网页配置终端（`Configure loader`）；
  - 若升级遇到内核变更需重编引导，执行 `sudo /usr/bin/loader-reboot.sh "boot"`（或开机 GRUB 2 秒菜单按方向键选 `Boot DSM`）过一次 Buildroot 重打补丁，完成后自动恢复永久直启；
  - 开机 GRUB 2 秒菜单完整保留了 `Boot DSM kernel directly`、`Boot DSM`、`Boot Recovery`、`Force re-install DSM`、`Configure loader` 入口。
- **Mini 纯直启版**：
  - 开机 GRUB 1 秒倒计时期间按 `Esc` 或方向键，可手动选择 `Force re-install DSM (Junior)`（重装）或 `Boot DSM Recovery`（恢复模式）。

---

## 五、CI 构建失败排查指引
- **`SA6400` 的 `virtio_balloon` 质量门禁失败**：说明上游 `rr-cks` 变动或移除了该版本的 `virtio_balloon` 支持。请先查看 `build` 日志确认原因；如确需应急放行，可在手动触发工作流时勾选 `allow_missing_balloon=true`。
- **QEMU OVMF UEFI 启动冒烟测试失败**：流水线会自动阻断发布并上传串口日志包 `smoke-logs-*`（含 `dsm-direct` 与 `rr-buildroot` 两轮完整串口输出），下载即可定位 GRUB、ext4 分区或内核/initramfs 异常。
