# 音频切换（AudioSwitch）

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)
![Architecture arm64](https://img.shields.io/badge/arch-Apple%20Silicon%20(arm64)-0A84FF)
![Swift](https://img.shields.io/badge/Swift-5%20%2F%206-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-1.100.1-DEA584?logo=rust&logoColor=white)
![License MIT](https://img.shields.io/badge/License-MIT-green.svg)

轻量、原生、注重隐私的 **macOS 15+ 菜单栏应用**：按单个应用独立切换音频输出设备，支持**多设备全景同时播放**（含手动延迟补偿）、蓝牙防暂停（AVRCP 守卫）、设备自定义别名、置顶与忽略应用，并采用 **纯 Rust 编写的实时 DSP 核心**（零分配、零锁、零 panic）。

---

## 目录

- [功能特性](#功能特性)
- [系统架构](#系统架构)
- [环境要求与限制](#环境要求与限制)
- [安装与首次打开](#安装与首次打开)
- [权限说明](#权限说明)
- [使用指南](#使用指南)
- [从源码构建与测试](#从源码构建与测试)
- [打包 DMG](#打包-dmg)
- [隐私与安全](#隐私与安全)
- [目录结构与模块索引](#目录结构与模块索引)
- [常见问题](#常见问题)
- [贡献与许可证](#贡献与许可证)

---

## 功能特性

### 1. 按应用独立路由
- 基于 macOS 原生 **Core Audio Process Tap** 与 **AUHAL** 输出会话，为每个正在发声的应用单独指定输出设备（如内置扬声器、USB 声卡、AirPods、蓝牙音箱等）。
- 切换采用事务化控制面（准备 → 提交 → 回滚），切换失败时保持原输出不断流。
- 菜单栏原生弹窗，自动根据内容调整尺寸，支持直接调节当前输出设备的系统音量与静音状态。

### 2. 全景播放（多设备同时输出）
- 点击应用设备栏右侧的**全景**按钮，可将同一应用的音频同时输出到 **2–4 个物理设备**。
- 内置 **48 kHz 立体声**时钟域桥与自适应异步重采样（Adaptive ASRC），处理多物理设备之间的时钟漂移。
- 全景模式下支持对每个输出设备**独立调节音量、独立静音**，并提供 **0–1000 ms** 的手动延迟补偿，便于对齐不同音箱或蓝牙设备的声音。
- 支持断连回退：当全景设备全部断开时，可保留先前确认的单设备恢复目标。

### 3. 蓝牙体验优化
- **蓝牙首切预热**：展开设备选择器时自动预热蓝牙输出链路，降低首次切换延迟与卡顿。
- **蓝牙防暂停（AVRCP 守卫）**：使用系统公开的 `MediaPlayer`（`MPNowPlayingInfoCenter` / `MPRemoteCommandCenter`）状态接口，避免其他应用暂停播放时触发系统对蓝牙音箱的静音/暂停行为；可在设置中随时关闭。

### 4. 应用与设备管理
- **置顶 / 忽略应用**：在应用行上右键即可置顶常用应用（未发声时也保持显示）或忽略不需要管理的应用。
- **设备自定义名称**：在输出设备芯片上右键可自定义别名（最多 32 个字符），留空恢复默认名称。
- **内置输出置顶排序**：设备列表始终将 Mac 内置输出固定在首位，其余外设按发现顺序排列。
- **设备断开通知**（可选）与 **开机自启动**（基于 `SMAppService` 登录项）。

### 5. 隐私优先与健壮持久化
- **100% 本地运行**：开启 App Sandbox，**未申请网络权限**，代码不包含任何网络请求、遥测、统计或云同步逻辑。
- **安全原子写入**：设置文件采用 `O_NOFOLLOW` / `O_NONBLOCK` 常规文件读取与 `0600` 权限原子写入，损坏文件自动隔离备份；检测到更高版本 schema 时自动以**只读模式**打开，防止降级覆盖数据。

### 6. 纯 Rust 实时 DSP 核心
- 实时音频回调路径完全由 Rust（`rt-core` / `rt-ffi`）实现，通过 **107 个稳定 `ypq_*` C ABI 导出符号**与 Swift 控制面交互。
- 全局启用严格的编译期约束：禁止 `unwrap` / `expect` / `panic` / 越界索引 / 算术溢出 / 截断转换；回调路径零堆分配、零互斥锁、零日志、零阻塞。
- 即使在 Debug 构建中，`rt-core` 与 `rt-ffi` 也以 `opt-level = 3` 编译，防止蓝牙多流下发生 Core Audio overload 音爆。

---

## 系统架构

```mermaid
flowchart TD
    UI["SwiftUI 菜单栏界面<br/>Views/"] --> Engine["唯一 UI 音频控制器<br/>App/TopologyPAudioEngine"]
    Engine --> Routing["路由控制面与事务执行<br/>Routing/ & Domain/"]
    Engine --> Settings["设置与原子持久化<br/>Settings/"]
    Routing --> CoreAudio["Core Audio HAL 与进程归属<br/>CoreAudio/"]
    Routing --> TopologyP["Process Tap 采集与 AUHAL 输出<br/>TopologyP/"]
    TopologyP --> CABI["C ABI 边界（107 个 ypq_* 符号）<br/>include/"]
    CABI --> RustFFI["rt-ffi 导出层<br/>rust/crates/rt-ffi"]
    RustFFI --> RustCore["rt-core 实时 DSP 核心<br/>ASRC / SPSC Ring / Mixer / Limiter / Fanout"]
```

---

## 环境要求与限制

| 项目 | 要求 / 说明 |
| --- | --- |
| 操作系统 | macOS 15.0（Sequoia）或更高版本 |
| 芯片架构 | Apple Silicon（`arm64`） |
| 全景设备数量上限 | 单组 **2–4** 路输出设备 |
| 蓝牙输出并发上限 | 单台 Mac 最多同时使用 **3** 个蓝牙 A2DP 音箱（受 Mac 蓝牙射频物理带宽限制；若同时连接较多蓝牙外设仍可能受干扰） |
| 权限 | 「屏幕与系统音频录制」权限（用于 Process Tap 采集系统音频）；可选通知权限 |

---

## 安装与首次打开

### 方式一：下载 DMG 安装包（推荐）

1. 前往本仓库的 [Releases 页面](https://github.com/feijinloeng/audio-switch/releases)，下载最新版本的 `AudioSwitch-v1.0.0-arm64.dmg`。
2. （可选）校验文件完整性：
   ```sh
   shasum -a 256 AudioSwitch-v1.0.0-arm64.dmg
   ```
   与 Release 中附带的 `.sha256` 文件比对。
3. 双击打开 DMG，将 **音频切换.app** 拖入 **Applications（应用程序）** 文件夹。
4. 从「应用程序」或 Spotlight 启动 **音频切换**，应用图标将出现在屏幕顶部菜单栏。

> [!TIP]
> **已通过 Apple 公证（Notarized Developer ID）**
>
> GitHub Releases 提供的官方 `AudioSwitch-v1.0.0-arm64.dmg` 已使用 Developer ID 证书签名并完成 **Apple 公证与票据装订（Staple）**，支持直接拖拽安装并打开，无需手动绕过 Gatekeeper。
>
> 若你更倾向于自行审计代码并本地编译，请参见下文[从源码构建与测试](#从源码构建与测试)。

### 方式二：从源码构建

见 [从源码构建与测试](#从源码构建与测试)。

---

## 权限说明

- **屏幕与系统音频录制（必需）**
  macOS 没有单独的“仅按应用音频输出路由”权限，使用 Core Audio Process Tap 识别并重定向应用声音必须授予此权限。首次路由时系统会弹窗提示，也可手动在 **系统设置 → 隐私与安全性 → 屏幕与系统音频录制** 中开启 **音频切换**。本应用**不会**读取、录制或上传任何屏幕画面。
- **通知权限（可选）**
  仅在开启「设备断开通知」时用于提示音频设备断开。
- **开机自启动（可选）**
  使用 macOS `SMAppService` 登录项 API，关闭后立即取消注册。

详情请参阅 [PRIVACY.md](PRIVACY.md)。

---

## 使用指南

1. **查看播放中的应用**：点击菜单栏图标展开弹窗；应用播放声音后会自动出现在列表中。
2. **切换输出设备**：点击某一行左侧的应用名称展开设备栏，单击目标设备即可切换；右键设备芯片可**自定义名称**或恢复默认名称。
3. **调节音量与静音**：使用应用行右侧滑块与静音按钮调节当前物理输出设备的系统音量（单设备模式下）。
4. **开启全景播放**：在设备栏右侧点击 **全景** 按钮，勾选 2–4 个已连接设备，点击 **开始**。展开后可针对每个设备单独调整音量、静音及 **0–1000 ms** 手动延迟补偿。
5. **置顶与忽略应用**：右键任意应用行，选择 **置顶应用** 或 **忽略此应用**。
6. **打开设置**：点击弹窗左上角齿轮图标，可配置：
   - **开机自启动**
   - **设备断开通知**
   - **蓝牙防暂停**（AVRCP 守卫）
   - **隐私政策**（打开本仓库 `PRIVACY.md`）

---

## 从源码构建与测试

### 依赖工具

- macOS 15+（Apple Silicon）
- 完整版 **Xcode**（`swift test` 依赖 SwiftUI 宏插件，仅安装 Command Line Tools 无法编译测试）
- **XcodeGen**：`brew install xcodegen`
- **Rust 1.100.1**（包含 `rustfmt`、`clippy` 组件，仓库内 `rust/rust-toolchain.toml` 已锁定版本）

### 常用命令

```sh
# 1. 仅构建 Rust 实时核（Debug）并运行 107 个 ypq_ 符号链接探针校验
./scripts/build.sh

# 2. 构建 Rust 实时核 + 生成 Xcode 工程 + 构建 App（Debug，无代码签名）
./scripts/build.sh --app

# 3. Release 配置构建 Rust 实时核 + App
./scripts/build.sh --app --release

# 4. 运行 Swift 单元测试
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# 5. 运行 Rust 工作区测试与检查（与 CI 一致）
cd rust
cargo fmt --all --check
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
cargo clippy -p rt-ffi --all-targets --features test-support -- -D warnings
cargo test -p rt-core --features loom
```

> 说明：`Package.swift` 会根据 Debug / Release 自动选择 `rust/target/debug` 或 `rust/target/release` 中的 `librt_ffi.a`，因此运行 `swift test` 前请先构建对应配置的 Rust 静态库。`scripts/build.sh --app` 用于本机开发构建并关闭代码签名，不验证签名沙盒下的 TCC 或真实设备交互。

---

## 打包 DMG

仓库提供开箱即用的 Release 打包脚本（默认使用 ad-hoc 签名并通过 `hdiutil` 生成包含 `/Applications` 快捷方式的压缩 DMG 与 SHA-256 校验文件）：

```sh
./scripts/package-dmg.sh
```

若本机已安装 `Developer ID Application` 证书并配置 `notarytool` 钥匙串凭据，可通过环境变量直接完成签名、Apple 公证、票据装订与 Gatekeeper 验收：

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="audio-switch-notary" \
./scripts/package-dmg.sh
```

默认输出位置：
- `dist/AudioSwitch-v1.0.0-arm64.dmg`
- `dist/AudioSwitch-v1.0.0-arm64.dmg.sha256`

可通过环境变量覆盖版本号或输出目录，例如：

```sh
VERSION=1.0.0 OUTPUT_DIR=./dist ./scripts/package-dmg.sh
```

---

## 隐私与安全

- **不联网、不收集、不上传**：应用开启 App Sandbox，无网络客户端权限，所有音频流与设置数据仅在本地处理和保存。
- **实时与内存安全**：Rust 核心禁止 `panic` / `unwrap` / 越界索引，并提供 Loom 并发模型测试、零分配测试、回收测试与浸泡测试。
- **安全存储**：配置文件保存于应用沙盒内的 `Application Support/音频切换/` 目录（`perapp.json` 与 `panorama-group.json`），写入权限限制为 `0600`。
- 完整政策请见 [PRIVACY.md](PRIVACY.md) 与 [SECURITY.md](SECURITY.md)。

---

## 目录结构与模块索引

### 顶层目录

| 类别 | 位置 | 职责 |
| --- | --- | --- |
| 应用入口与编排 | `App/` | `@main` 入口、应用委托、唯一音频控制器、蓝牙播放守卫 |
| 领域层 | `Domain/` | 纯值类型与策略，不持有 Core Audio 资源 |
| 数据模型 | `Models/` | 界面使用的 App / 设备模型 |
| 路由控制面 | `Routing/` | 路由协调、事务执行、对账、拓扑编排 |
| Core Audio 接入 | `CoreAudio/` | HAL 封装、设备发现、进程归属 |
| 采集与输出后端 | `TopologyP/` | Process Tap 采集、AUHAL 输出、格式协商、通道映射 |
| 设置与持久化 | `Settings/` | 设置模型、原子 JSON 持久化、登录项、全景组配置 |
| 基础设施 | `Support/` | 权限状态管理、日志级别 |
| 界面 | `Views/` | 菜单栏弹窗、设置窗口、通用组件、设计系统 |
| C ABI 头文件 | `include/` | Rust 实时核对 Swift 暴露的 C 接口（权威副本） |
| 实时核（Rust） | `rust/` | `rt-core` 算法、`rt-ffi` C 导出层 |
| 配置与资源 | `Configuration/`、`Resources/` | Info.plist、entitlements、AppIcon 与 Assets |
| 脚本 | `scripts/` | `build.sh`、`package-dmg.sh`、`link-probe.c` |
| 测试 | `Tests/` | Swift 测试目标 `AudioSwitchHarnessTests` |
| 工程定义 | `Package.swift`、`project.yml` | SPM 测试包与 XcodeGen 工程定义 |

### 关键模块清单

<details>
<summary>展开查看完整文件索引</summary>

#### `App/`
| 文件 | 说明 |
| --- | --- |
| `App/AppEntry.swift` | `@main` 入口 |
| `App/音频切换App.swift` | SwiftUI App 结构、主菜单、通知代理与生命周期 |
| `App/TopologyPAudioEngine.swift` | 唯一面向 UI 的音频控制器，管理 Process Tap / AUHAL 生命周期 |
| `App/BluetoothAVRCPPlaybackGuard.swift` | 蓝牙 AVRCP 播放状态守卫 |

#### `Domain/`
| 文件 | 说明 |
| --- | --- |
| `Domain/AppIdentity.swift` | 跨实例稳定的 App 身份（bundle id 为主键） |
| `Domain/DesiredRoute.swift` | 期望路由的唯一 JSON 线格式 |
| `Domain/PanoramaTopologyPlanner.swift` | 全景拓扑规划、端点 ID 与并发上限校验 |
| `Domain/RouteState.swift` | 路由状态、绑定淡入/静音控制、操作枚举 |

#### `Models/`
| 文件 | 说明 |
| --- | --- |
| `Models/AudioApp.swift` | 音频 App 模型 |
| `Models/AudioDevice.swift` | 输出设备模型、内置优先连接顺序、音量设备解析 |
| `Models/DisplayableApp.swift` | 可展示 App 与固定 App 信息 |

#### `Routing/`
| 文件 | 说明 |
| --- | --- |
| `Routing/AppIdentityRouteSession.swift` | 进程内身份与请求上下文 |
| `Routing/AudioRouteTransactionExecutor.swift` | 活跃路由之间的交接：准备、提交、回滚 |
| `Routing/DecoupledClockBridgedBackend.swift` | 硬件无关缓冲配置、解耦时钟桥后端 |
| `Routing/ManagedRouteReconciliation.swift` | Core Audio 快照变化后决定哪些托管路由需重建 |
| `Routing/PanoramaMacTopologyComposer.swift` | 全景拓扑请求组装为 Mac 输出设备路由 |
| `Routing/RouteCoordinator.swift` | 唯一路由控制面状态机 |
| `Routing/RoutingPolicy.swift` | 默认输出 UID 解析 |

#### `CoreAudio/`
| 文件 | 说明 |
| --- | --- |
| `CoreAudio/Discovery/CoreAudioProcessCatalog.swift` | 进程分组（纯逻辑） |
| `CoreAudio/Discovery/ProcessOwnerResolver.swift` | 工作区事实 → 进程归属 |
| `CoreAudio/Extensions/AudioDeviceID+Info.swift` | 设备信息与传输类型 |
| `CoreAudio/Extensions/AudioDeviceID+Volume.swift` | 设备音量与静音读写 |
| `CoreAudio/Extensions/AudioObjectID+Properties.swift` | AudioObject 属性读取封装 |
| `CoreAudio/HAL/CoreAudioHAL.swift` | HAL 快照、事件、进程对象引用 |
| `CoreAudio/HAL/SystemCoreAudioHAL.swift` | 系统 HAL 快照与监听者 |

#### `TopologyP/`
| 文件 | 说明 |
| --- | --- |
| `TopologyP/TopologyPBackend.swift` | 拓扑 P 后端、预卷策略、输出声明绑定 |
| `TopologyP/AUHALOutputSession.swift` | 单物理输出设备的 AUHAL 渲染会话与蓝牙预热 |
| `TopologyP/TapOnlyCaptureSession.swift` | Process Tap 采集会话与事件合并 |
| `TopologyP/CaptureFormatAdapter.swift` | Tap ASBD 边界适配（零拷贝或预建 `AudioConverter`） |
| `TopologyP/PreparedCaptureAdapter.swift` | 固定格式 `AudioConverterRef` 及其缓冲 |
| `TopologyP/DeviceFormatNegotiator.swift` | 选择 AUHAL 客户端格式 |
| `TopologyP/ChannelMapper.swift` | 预确定的 PCM 通道映射，实时路径无分配 |
| `TopologyP/AudioSignalActivityMeter.swift` | 无锁无分配的信号活动检测 |

#### `Settings/` & `Support/`
| 文件 | 说明 |
| --- | --- |
| `Settings/AppSettings.swift` | 全局设置模型 |
| `Settings/AtomicJSONFile.swift` | 安全常规文件读取、原子 JSON 写入、`0600` 权限与损坏文件隔离 |
| `Settings/SettingsManager.swift` | 按 App 持久化（单 JSON 原子写入、版本迁移与只读降级保护） |
| `Settings/PanoramaGroupConfigurationStore.swift` | 全景组配置存储 |
| `Settings/StartupLaunchManager.swift` | 基于 `SMAppService` 的登录项开机自启 |
| `Support/AudioPermissionManager.swift` | 系统音频录制权限探测与引导 |
| `Support/LogLevel.swift` | 运行时可配置日志级别 |

#### `Views/`
| 文件 | 说明 |
| --- | --- |
| `Views/MenuBar/MenuBarManager.swift` | 状态栏图标与弹窗定位/关闭策略 |
| `Views/MenuBar/MenuBarPopupView.swift` | 菜单栏弹窗主视图与动态尺寸策略 |
| `Views/Settings/SettingsRootView.swift` | 设置视图与自适应布局 |
| `Views/Settings/SettingsWindowMetricsReader.swift` | 设置窗口尺寸读取 |
| `Views/Components/AppRowView.swift` | 应用行：音量 / 静音 / 路由展开 / 右键菜单 |
| `Views/Components/DevicePickerBar.swift` | 横向设备选择条、别名编辑、全景展开入口 |
| `Views/Components/MuteButton.swift` | 静音按钮 |
| `Views/Components/VolumeSlider.swift` | 原生音量滑条 |
| `Views/Components/PanoramaInlineControlsView.swift` | 全景配置与逐设备音量/静音/延迟控件 |
| `Views/DesignSystem/DesignTokens.swift` | 颜色、间距与动效 token |
| `Views/DesignSystem/PressableButtonStyle.swift` | 按压与悬停按钮样式 |

#### `include/`（C ABI 权威头文件）
`module.modulemap`、`RealtimeCore.h`、`AdaptiveASRC.h`、`RouteBinding.h`、`DeviceRenderSession.h`、`ClockDomainBridge.h`、`CaptureFanout.h`、`RealtimeMixer.h`、`RealtimeRingBuffer.h`、`RealtimeBusLimiter.h`、`RealtimeCallbackGate.h`

#### `rust/`
- `crates/rt-core`：`asrc`（自适应 ASRC 与系数表）、`binding`、`clock`、`clock_trait`、`fanout`、`gate`、`limit`、`mix`、`ring`、`session`、`sync`、`util`、`watermark`、`libm_compat`、`tests/asrc_quality.rs`
- `crates/rt-ffi`：`src/lib.rs`（107 个稳定 `ypq_*` 导出函数，另有仅 `test-support` 编译的测试辅助函数）、`tests/abi.rs`、`tests/realtime_alloc.rs`、`tests/reclamation.rs`、`tests/soak.rs`

#### `Tests/AudioSwitchHarnessTests/`
| 文件 | 说明 |
| --- | --- |
| `AppPoliciesAndGuardTests.swift` | 应用筛选、内部设备过滤、信号检测、音量边界、蓝牙守卫测试 |
| `AudioRouteTransactionExecutorTests.swift` | 路由事务执行器（准备/提交/回滚）测试 |
| `PanoramaMacTopologyComposerTests.swift` | 全景拓扑组装测试 |
| `PanoramaTopologyPlannerTests.swift` | 全景拓扑规划与约束校验测试 |
| `PermissionAndSettingsTests.swift` | 权限与设置持久化/隔离/只读保护测试 |
| `RouteReconciliationTests.swift` | 托管路由对账测试 |
| `TopologyPolicyTests.swift` | 拓扑策略测试 |
| `TestSupport.swift` | 测试夹具与假后端 |

</details>

---

## 常见问题

**Q：打开应用后列表是空的？**
A：只有在播放声音的应用才会自动出现。请先在音乐/视频/浏览器中播放音频；如果仍未出现，请检查 **系统设置 → 隐私与安全性 → 屏幕与系统音频录制** 中是否已授权 **音频切换**，然后重新播放。

**Q：为什么全景模式最多只支持 3 个蓝牙音箱？**
A：这是 Mac 单块蓝牙射频的物理带宽上限。再增加第 4 个蓝牙 A2DP 音频设备（或同时有高吞吐蓝牙外设）会导致音频中断，因此应用在界面与规划器两层均做了显式限制。

**Q：全景模式下不同音箱声音不同步怎么办？**
A：展开全景设备列表后，可以为延迟较小的设备调整 **0–1000 ms** 手动延迟补偿，使多台设备听感对齐。

**Q：为什么暂不提供 Intel（x86_64）版本？**
A：当前构建脚本、工程配置与验证环境均面向 Apple Silicon（`arm64`）与 macOS 15+。

**Q：如果遇到 Xcode 本身没有出现在列表中？**
A：应用默认排除了自身与 `com.apple.dt.Xcode` 等不应被重定向的宿主进程。

---

## 贡献与许可证

- 欢迎提交 Issue 与 Pull Request，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。
- 发现安全漏洞请不要直接开公开 Issue，请参阅 [SECURITY.md](SECURITY.md)。
- 版本变更记录见 [CHANGELOG.md](CHANGELOG.md)。
- 本项目基于 [MIT License](LICENSE) 开源；其中 ASRC 实时重采样算法移植自 libsamplerate（BSD-2-Clause），详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
