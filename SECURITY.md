# Security & Supply-Chain Policy

## Build Integrity & Provenance
- **Least-Privilege Workflows**: Default workflow permissions are `permissions: {}` (deny all). Only the final `release` job requests `contents: write`.
- **Injection Prevention**: All GitHub Actions inputs and cross-job outputs are passed strictly via `env:` variables and validated against strict allowlist regular expressions before execution.
- **Immutable Provenance**: Every GitHub Release publishes:
  - `SHA256SUMS.txt` and per-artifact `.sha256` files for offline verification before importing into Proxmox VE.
  - `build-manifest.json` recording the upstream `RROrg/rr` release tag, `rr-*.img.zip` SHA-256, immutable container `RepoDigest` (`wjz304/rr@sha256:...`), Synology PAT URL/MD5, kernel mode, `virtio_balloon` verification result, and UEFI boot smoke-test result.
- **No Secrets or White-Wash Credentials**: This repository never stores or accepts private Synology SN/MAC credentials.

## Verification Before Deployment
Always verify downloaded Release artifacts before importing into Proxmox VE:

```bash
sha256sum -c SHA256SUMS.txt --ignore-missing
```

## Reporting Issues
If you discover a build pipeline security issue or supply-chain anomaly, open a private security advisory in your repository rather than posting sensitive host details publicly.
