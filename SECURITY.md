# 安全政策（Security Policy）

## 支持的版本

| 版本 | 是否接收安全修复 |
| --- | --- |
| `1.0.x` | 是 |

## 报告安全漏洞

如果你发现了本项目的安全漏洞、权限越界、内存安全问题或隐私风险，**请勿直接提交公开 Issue**，以免在修复前被恶意利用。

请通过以下方式私密报告：
- **推荐**：在 GitHub 仓库的 **Security → Advisories → Report a vulnerability** 页面提交私密漏洞报告（若已启用）。
- 报告时请尽量包含：
  - 受影响的版本号与 commit SHA
  - macOS 版本与芯片型号
  - 最小复现步骤或 PoC
  - 预期影响评估

## 安全设计概述

- **沙盒与加固运行时**：启用 App Sandbox（`com.apple.security.app-sandbox`）与 Hardened Runtime；除 `com.apple.security.device.audio-input` 外不申请多余权限，未申请网络权限。
- **Rust 实时核硬约束**：`rust/Cargo.toml` 全局禁用 `unsafe_op_in_unsafe_fn`、`unused_must_use`、`unwrap_used`、`expect_used`、`indexing_slicing`、`panic`、`arithmetic_side_effects` 与 `cast_possible_truncation`，并配套 Loom 并发测试、零分配测试与浸泡测试。
- **安全文件读写**：持久化模块（`Settings/AtomicJSONFile.swift`）使用 `O_NOFOLLOW | O_NONBLOCK` 阻止符号链接跟随与特殊文件阻塞，限制最大读取体积（默认 4 MB），并以 `0600` 权限原子写入。
- **签名与公证验证**：GitHub Releases 提供的官方 `.dmg` 已使用 Developer ID Application 证书签名（开启 Hardened Runtime 与安全时间戳），并通过 **Apple 公证（Notarization）与票据装订（Staple）**，附带 SHA-256 校验值；用户可通过 `spctl -a -vvv -t open --context context:primary-signature AudioSwitch-v1.0.0-arm64.dmg` 验证，也可随时对比源码自行编译。
