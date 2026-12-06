# rr-mini-pve

面向 **Proxmox VE (KVM)** 的企业生产级精简群晖引导 CI/CD 构建仓库。  
基于上游 [RROrg/rr](https://github.com/RROrg/rr) 官方容器自动编译，通过**单次编译同步产出 Buildroot 与 Mini 双版本**的统一 GitHub Actions 生产线（支持按需单编机型/单编版本与每周定时检测），便于在 32GB 小硬盘 PVE 宿主机上并行评估并长期稳定使用：

| 产出版本（同轮编译、独立 Release） | Release Tag 前缀 | 虚拟盘 / PVE `local-lvm` 实际落盘 | `.qcow2` (`zstd`) 下载大小 | DSM `Update X` / 小版本在线升级 | 7681 菜单 |
|---|---|---|---|---|---|
| **1. Buildroot 单平台版**（推荐日常长期用） | `buildroot-rr-*` | ~860–910 MiB / **~480–520 MiB** | ~465–510 MiB | **完整支持**（GRUB 永久 2s `direct` 一步直启；纯增量 `Update X` 直接升，动内核走 `loader-reboot.sh "boot"` 或选 `Boot DSM` 自动重编） | 完整保留 |
| **2. Mini 纯直启版**（Jun 风格极致精简） | `mini-rr-*` | ~200–220 MiB / **~90–115 MiB** | ~90–100 MiB | 仅支持纯用户态增量 `Update X`；动内核/版本升级走换盘 | 无（保留 GRUB `Junior`/`Recovery`） |
| *对比：官方全量 RR* | *—* | *3.5–3.6 GB / **~2.0–3.0 GB*** | *~1.2 GB* | *完整支持* | *完整保留* |

两条生产线均并行构建 2 个机型：
- **SA6400**（`epyc7002`，Linux `5.10.55`，强制 `custom` 内核 + `virtio_balloon` 硬门禁，解决 PVE 宿主机与 DSM 内存显示不一致问题）
- **DS920+**（`geminilake`，Linux `4.4.302`，`official` 内核，备用/对比）

---

## 统一单轮编译、双版独立发布架构

```mermaid
flowchart LR
  S["Schedule: Mon 04:00 UTC+8\nor Manual Dispatch\n(edition & target_model)"] --> B["build-loaders.yml\nSingle Docker Build per Model\n(SA6400 custom + DS920+ official)"]
  B --> BR["Repack Buildroot + Dual-Pass QEMU\n+ P1/P2 Zero-Fill + zstd QCOW2"]
  B --> MN["Repack Mini + Single-Pass QEMU\n+ P1/P2 Zero-Fill + zstd QCOW2"]
  BR --> R1["GitHub Release\nbuildroot-rr-*-dsm-*"]
  MN --> R2["GitHub Release\nmini-rr-*-dsm-*"]
```

- **零漂移上游委托设计**：编译、默认插件、平台内核参数生成（直接执行上游 `boot.sh`）以及单平台初步清理（`menu.sh onePlatform`）全部委托给同版本 `wjz304/rr:<tag>` 官方容器原生脚本；本仓库仅注入最小 PVE 优化（`mev=kvm`、`withefi`、缩盘后 `dom_szmax`、`nomodeset video=efifb:off` 保持 PVE 控制台常驻显示 `rr-mini-pve` 信息、Buildroot GRUB 永久 `direct` 2s 一步直启、以及 `vmtools` + 原生 DSM 7.4 `diskcompat`），对 P1/P2 空闲块清零后直接输出 **`zstd` 压缩稀疏 `.qcow2`** 镜像，适配 PVE 8/9 小容量 `/root` 高速免解压直导 `local-lvm`。
- **一轮编译产双版 + Tag 隔离 + 单机型资产保护**：[build-loaders.yml](.github/workflows/build-loaders.yml) 每机型仅拉取一次上游容器和完整 `.pat` 固件包（自动忽略纯增量 `/criticalupdate/` 小升级包），同轮产出 Buildroot 与 Mini 两版并由 [scripts/publish-release.sh](scripts/publish-release.sh) 分别发布到独立的 `buildroot-rr-*` 与 `mini-rr-*` Release；手动单编某一机型时自动保留同 Release 下另一机型的资产与校验条目。
- **单平台极致裁剪（Buildroot 版）**：先执行上游 `menu.sh onePlatform` 并整目录保留 `RR3`（排除 `dl/`），再仅做两项定向瘦身（删未启用的另一套内核树 + 删未启用的非 `system: true` 插件），并预留 ≥ 256 MiB 空余空间满足 RR 重编需求（全零块在 PVE `local-lvm` 不占物理空间）。

---

## 企业生产级质量与安全保障

- **最小权限 & 防注入**：所有工作流顶层 `permissions: {}`，复用流水线内仅 `release` Job 持有 `contents: write`；所有参数经 `env:` 传递 + 正则白名单校验，无 `${{ }}` 脚本插值。
- **原子化发布 & 供应链溯源**：下载上游 RR 镜像时自动核对上游 `sha256sum`（若存在）并带 3 次 `docker pull` 重试；Release 先以 `--draft` 创建、全部资产校验与上传完毕后再原子切为正式发布，同步产出 `SHA256SUMS.txt` 与 `build-manifest.json`（含不可变容器 `RepoDigest`）。
- **`virtio_balloon` 质量门禁**：`SA6400 (custom)` 自动对 `initrd-dsm` 和 `zImage-dsm` 做二进制级检测，未检出直接阻断发布（支持手动 `allow_missing_balloon` 应急覆盖）。
- **真实 QEMU OVMF UEFI 启动冒烟测试**：
  - Mini 版：单轮验证 `OVMF UEFI` → `GRUB` → `RR3` → `zImage-dsm` + `initrd-dsm` + `withefi`/`mev=kvm` 参数移交；
  - Buildroot 版：**双轮验证**——第 1 轮在无 `next_entry` 条件下验证 GRUB 永久默认 `direct` 一步直进 DSM 内核，第 2 轮模拟 `loader-reboot.sh "boot"` 写入 `next_entry=boot` 验证回落启动 `bzImage-rr` + `initrd-rr`（Buildroot 系统本体）正常；任一轮失败自动上传完整串口日志 `smoke-logs-*` 供排障。
- **代码变更门禁**：每次 `push`/`PR` 由 [ci-lint.yml](.github/workflows/ci-lint.yml) 自动执行 CRLF 防护、`bash -n`、`shellcheck`、`yamllint`、`actionlint` 以及覆盖 Mini 与 Buildroot 双打包脚本的离线单元测试。

---

## 快速上线

### 1. 克隆或同步到 GitHub 仓库
```bash
git clone https://github.com/sleel/rr-mini-pve.git
cd rr-mini-pve
```

### 2. 手动触发或等待每周定时构建
打开仓库 **Actions** → **Build PVE DSM Loaders (Buildroot + Mini)**，点击 **Run workflow** 即可按需组合参数：
- `edition`：默认 `all`（一次编译同时产出 `buildroot-rr-*` 与 `mini-rr-*`；也可单选 `buildroot` 或 `mini`）
- `target_model`：默认 `all`（同时编 `SA6400` + `DS920+`；也可单独选 `SA6400` 或 `DS920+`，单编时自动保护同 Release 下另一机型资产不被误删）
- `dsm_version`：默认 `latest`（自动追最新完整 `.pat` 固件版本；可按需填 `7.4` / `7.3` / `7.2`）
- `rr_tag`：默认 `latest`
- `force_build`：手动默认 `true`
- `allow_missing_balloon`：默认 `false`

### 3. PVE 导入、回滚与验收
详细 PVE 部署、零风险回滚、`Update X` 策略及 PVE 9 内存验收 SOP 见：[docs/RUNBOOK.md](docs/RUNBOOK.md)。安全与供应链规范见：[SECURITY.md](SECURITY.md)。

---

## 致谢
- 上游引导核心：[RROrg/rr](https://github.com/RROrg/rr)
- 本仓库架构审查、CI/CD 流水线与脚本由 **sleel** 与 **Google Antigravity** 协作构建。
