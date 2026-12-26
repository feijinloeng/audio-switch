## 变更摘要

<!-- 简要说明本次 PR 的目标与改动内容 -->

## 关联 Issue

<!-- 例如 Closes #12 -->

## 验证方式

<!-- 说明你运行了哪些测试或手动验证步骤 -->

## 提交检查清单

- [ ] 已遵循 [CONTRIBUTING.md](CONTRIBUTING.md) 中的核心不变量（C ABI 107 符号、实时路径零分配/零锁/零 panic）
- [ ] 未引入未经说明的网络请求、多余权限或敏感信息
- [ ] 已在本地通过 `cargo fmt --all --check` 与 `cargo test --workspace`
- [ ] 已在本地通过 `cargo clippy --workspace --all-targets -- -D warnings`
- [ ] 已在本地通过 `swift test` 或 `./scripts/build.sh --app`
- [ ] 如涉及文档或用户可见行为变更，已同步更新 `README.md` / `CHANGELOG.md`
