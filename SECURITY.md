# 安全与供应链治理规范

## 一、构建完整性与供应链溯源
- **最小权限原则**：所有 GitHub Actions 工作流默认声明 `permissions: {}`（拒绝一切权限）；构建流水线内仅最终发布阶段 `release-buildroot` / `release-mini` Job 持有 `contents: write`。
- **防脚本注入**：所有工作流输入与跨 Job 输出均通过 `env:` 环境变量传递，并在执行前经严格正则白名单校验，杜绝在 `run:` 块中直接插值 `${{ }}`。
- **上游与工具链校验**：
  - 下载上游 `RROrg/rr` 发行包时自动比对上游 `sha256sum`（精确文件名匹配）；
  - CI 校验工具 `actionlint` 通过 `gh release download` 下载官方发行包并先过 `checksums.txt` SHA-256 校验，不执行远端可变安装脚本。
- **可追溯构建清单**：每次正式 Release 均自动随附：
  - `SHA256SUMS.txt` 与单镜像 `.sha256` 校验文件，供导入 Proxmox VE 前离线验签；
  - `build-manifest.json`，完整记录上游 `RROrg/rr` 版本标签、`rr-*.img.zip` 的 SHA-256、不可变构建容器摘要（`wjz304/rr@sha256:...`）、群晖 PAT 地址与 MD5、内核模式、`virtio_balloon` 门禁结果及 UEFI 冒烟测试状态。
- **零私密凭证留存**：本仓库不存储、也不接收任何个人白群 SN/MAC 洗白参数或私钥。

## 二、部署前完整性校验
在导入 Proxmox VE 之前，建议始终先在宿主机核对校验和：

```bash
sha256sum -c SHA256SUMS.txt --ignore-missing
```

## 三、安全问题上报
如发现构建流水线安全隐患或供应链异常，请优先通过仓库的 **Security → Advisories** 提交私密安全通告，避免在公开 Issue 中暴露敏感宿主机或网络信息。
