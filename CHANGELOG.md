# 更新日志（Changelog）

本项目遵循 [语义化版本（Semantic Versioning）](https://semver.org/lang/zh-CN/)。

## [1.0.0] - 2026-12-26

首个公开开源版本。

### 核心功能
- 基于 Core Audio Process Tap 与 AUHAL 的 macOS 15+ 菜单栏应用，支持按单个应用独立切换音频输出设备。
- 事务化路由控制面（准备 → 提交 → 回滚），切换失败时保持原输出不断流。
- 全景播放模式：支持同时向 2–4 个物理设备（最多 3 个蓝牙 A2DP 输出）输出音频，提供独立音量、独立静音及 0–1000 ms 手动延迟补偿，并支持全部断连后的单设备恢复目标。
- 纯 Rust 实时 DSP 核心（`rt-core` / `rt-ffi`）：包含自适应异步重采样（Adaptive ASRC）、时钟域桥、无锁 SPSC 环形缓冲、混音器、母线限幅器与采集扇出，导出 107 个稳定 `ypq_*` C ABI 符号。
- 蓝牙优化：展开设备栏自动预热蓝牙输出链路，减少首次切换卡顿；提供可开关的蓝牙防暂停（AVRCP 守卫）。
- 体验与管理：内置输出固定首位、设备自定义别名（最多 32 字）、置顶与忽略应用、可选设备断开通知、基于 `SMAppService` 的开机自启动。

### 隐私与安全
- 100% 本地运行，启用 App Sandbox 与 Hardened Runtime，未申请网络权限，不含任何遥测、分析或云同步逻辑。
- 设置文件采用 `O_NOFOLLOW | O_NONBLOCK` 常规文件读取与 `0600` 权限原子写入，损坏文件自动隔离，高版本 schema 自动只读保护。
- 开源许可证统一为 MIT License；Bundle ID 迁移为 `io.github.feijinloeng.audioswitch`；隐私政策链接指向仓库内 `PRIVACY.md`。
- 新增 `scripts/package-dmg.sh` 打包脚本，支持 Release（arm64）DMG 打包、Developer ID 签名、Apple 公证与票据装订（Staple）及 SHA-256 校验文件生成。
- 官方 `v1.0.0` Release 安装包已完成 Developer ID 签名、Apple 公证与票据装订，支持双击即用。
