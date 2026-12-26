# 贡献指南（Contributing）

感谢你关注并为 **音频切换（AudioSwitch）** 做出贡献！无论是反馈 Bug、提出功能建议、完善文档，还是提交代码修复，都非常欢迎。

## 开发环境准备

- macOS 15.0 或更高版本（Apple Silicon `arm64`）
- 完整版 **Xcode**（运行 `swift test` 需要 SwiftUI 宏插件）
- **XcodeGen**：`brew install xcodegen`
- **Rust 1.100.1**（需包含 `rustfmt` 与 `clippy`；`rust/rust-toolchain.toml` 已指定版本）

## 核心不变量（提交前必读）

修改代码时请务必遵守以下约束：

1. **C ABI 契约冻结**：`include/` 目录下的头文件为权威副本，不得随意破坏 `rt-ffi` 导出的 **107 个 `ypq_*` 符号**签名与数量（`./scripts/build.sh` 会自动断言）。
2. **实时回调安全**：音频采集/渲染回调与 `rt-core` / `rt-ffi` 实时路径中，禁止堆分配、锁、日志输出、阻塞 I/O 与 `panic`。
3. **Rust Lint 硬约束**：不得绕过 `rust/Cargo.toml` 中的 `deny` 规则（如 `unwrap_used`、`expect_used`、`indexing_slicing`、`panic`、`arithmetic_side_effects`、`cast_possible_truncation`、`unsafe_op_in_unsafe_fn`）。
4. **隐私底线**：不得引入未经明确讨论的网络请求、统计/遥测 SDK 或不必要的权限/entitlements。
5. **配置安全**：涉及持久化逻辑时须保持原子写入、`0600` 权限与高版本 schema 只读保护。
6. **避免提交生成物与隐私信息**：请勿提交 `out/`、`dist/`、`rust/target/`、`.build/`、`音频切换.xcodeproj/`、`*.dmg` 或任何本机证书/密钥/个人路径。

## 本地验证流程

在提交 Pull Request 前，请确保以下命令全部通过（与 GitHub Actions CI 对齐）：

```sh
# Rust 实时核检查与测试
(cd rust && cargo fmt --all --check)
(cd rust && cargo test --workspace)
(cd rust && cargo clippy --workspace --all-targets -- -D warnings)
(cd rust && cargo clippy -p rt-ffi --all-targets --features test-support -- -D warnings)
(cd rust && cargo test -p rt-core --features loom)

# 符号契约与构建验证
./scripts/build.sh
./scripts/build.sh --release
./scripts/build.sh --app --release

# Swift 单元测试
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test -c release
```

## 提交规范

- **Issue**：请使用对应的 Bug 报告或功能建议模板，尽量提供 macOS 版本、音频设备型号与复现步骤。
- **Commit / PR**：保持改动聚焦、说明改动动机与验证结果；若修改 UI 或交互行为，建议附带截图说明。
- **代码风格**：Rust 代码使用 `cargo fmt` 格式化；Swift 代码遵循仓库现有命名与注释风格（核心说明与界面文案使用中文）。
- **许可证**：向本项目提交的贡献默认遵循 [MIT License](LICENSE)。
