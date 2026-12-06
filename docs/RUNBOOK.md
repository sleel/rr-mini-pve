# Proxmox VE 生产环境部署、验收与回滚运维手册

## 一、两个版本如何选择与升级策略

| 版本 | Release 标签前缀 | PVE `local-lvm` 实际落盘占用 | DSM `Update X` / 小版本更新策略 |
|---|---|---|---|
| **Buildroot 单平台版**（推荐日常长期使用，适合常跟进安全补丁） | `buildroot-rr-*` | 约 **490–530 MiB** | **支持在 DSM 控制面板直接在线更新**：首次开机凭预置 `next_entry=direct` 直进 DSM；安装 `Update X` 或小版本更新后，下次重启会自动进一次 RR Buildroot 重新修补 `zImage-dsm` / `initrd-dsm`，完成后自动恢复直启，并完整保留 7681 网页配置菜单。 |
| **Mini 纯直启版**（Jun 风格极致省空间） | `mini-rr-*` | 约 **100–120 MiB** | 纯用户态 `Update X` 补丁通常可直接更新（更新前务必先打 PVE 快照）；**切勿**在 DSM 控制面板直接跨大版本或更新内核，升级前需先替换为对应新版 Release 引导盘。 |

---

## 二、标准部署与引导盘无损切换流程（零风险回滚）

以下示例假设虚拟机 ID 为 `200`，存储池为 `local-lvm`，当前引导盘挂载在 `sata0`：

### 第 1 步：在 PVE 宿主机 `/root` 下载或上传并校验完整性
```bash
cd /root
# 示例以 Buildroot SA6400 为例（如手动上传到 /root，可跳过两条 curl 直接核对校验和）
TAG="buildroot-rr-26.9.0-dsm-7.4.1-90080"
FILE="rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2"
curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/${TAG}/SHA256SUMS.txt"
curl -fSLO "https://github.com/sleel/rr-mini-pve/releases/download/${TAG}/${FILE}"
sha256sum -c SHA256SUMS.txt --ignore-missing
```

### 第 2 步：优雅关机并解绑旧引导盘（保留作回滚备份）
```bash
# 若为全新空虚拟机或已关机，可跳过关机与解绑步骤
qm shutdown 200 --timeout 120
# 仅从 sata0 分离旧引导盘（会变为 unused0，新盘验收通过前切勿删除！）
qm set 200 --delete sata0
qm config 200 | grep '^unused'
```

### 第 3 步：免解压直接导入引导盘（自动识别卷名，及可选挂载 32G `scsi0` 数据盘）并开机
```bash
# 1. 免解压直接导入 .qcow2 引导盘并自动挂为 sata0（未设置 FILE 时默认使用 Buildroot SA6400）
FILE="${FILE:-rr-buildroot-sa6400-dsm7.4-90080-custom-rr26.9.0.qcow2}"
BOOT=$(qm importdisk 200 "/root/${FILE}" local-lvm \
  | awk -F"'" '/successfully imported disk/{print $2; exit}') \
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
- PVE 面板中的虚拟机内存占用 `mem` 从原先的 >100%（回退读取 `memhost`）降至与 DSM 资源监控一致的约 **20%–30%**；
- 说明：当虚拟机配置了 PCIe 硬件直通（如 USB xHCI 控制器 `hostpci0`）时，由于 VFIO DMA 内存锁定及 QEMU 进程自身开销，`memhost` 维持在 ~102% 属于正常现象。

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
  - 开机 GRUB 菜单也完整保留了 `Boot DSM`、`Boot Recovery`、`Force re-install DSM`、`Configure loader` 入口。
- **Mini 纯直启版**：
  - 开机 GRUB 1 秒倒计时期间按 `Esc` 或方向键，可手动选择 `Force re-install DSM (Junior)`（重装）或 `Boot DSM Recovery`（恢复模式）。

---

## 五、CI 构建失败排查指引
- **`SA6400` 的 `virtio_balloon` 质量门禁失败**：说明上游 `rr-cks` 变动或移除了该版本的 `virtio_balloon` 支持。请先查看 `build` 日志确认原因；如确需应急放行，可在手动触发工作流时勾选 `allow_missing_balloon=true`。
- **QEMU OVMF UEFI 启动冒烟测试失败**：流水线会自动阻断发布并上传串口日志包 `smoke-logs-*`（含 `dsm-direct` 与 `rr-buildroot` 两轮完整串口输出），下载即可定位 GRUB、ext4 分区或内核/initramfs 异常。
