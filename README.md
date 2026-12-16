# HyperOS Google Passkey Router for SukiSU

让 HyperOS 优先使用 Google 密码管理工具创建和使用通行密钥。模块通过 root 调整凭据和自动填充设置，不读取密码或通行密钥，无常驻进程。

[**v1.1.0**](https://github.com/Frame-lix/HyperGPM_Router_SukiSU/releases/tag/v1.1.0) 修复了 mksh 解析卡死和凭据设置入口问题，减少重复查询，并按用户保护手动选择。[更新记录](CHANGELOG.md) · [完整指南](https://github.com/Frame-lix/HyperGPM_Router_SukiSU/blob/v1.1.0/README.md) · [MIT 许可](LICENSE)

## 安装与升级

默认仅在 **HyperOS 3（Android API 36）** 上自动应用。其他系统默认仅观察。检测到冲突或无法完成冲突检查时暂停自动写入，已锁定的资料会跳过。

1. 启用 Google Play 服务，确认 Google 密码管理工具可用。
2. [下载 v1.1.0 模块 ZIP](https://github.com/Frame-lix/HyperGPM_Router_SukiSU/releases/download/v1.1.0/HyperGPM_Router_SukiSU_v1.1.0.zip)，用 SukiSU Ultra 或 KernelSU 安装。1.0 用户可直接覆盖升级，原备份保留。
3. 重启并解锁设备和工作资料，点击模块 **Action**，在系统设置中确认首选凭据服务。

## 查看 Action 结果

| 摘要中的 `route` | 下一步 |
| --- | --- |
| `applied` / `stable` | 已应用或设置已符合预期，可尝试创建通行密钥 |
| `observed` / `skipped` | 运行 `plan` 查看原因，核对已有选择和模块冲突 |
| `deferred` / `mixed` | 解锁相关资料，运行 `status` 分用户检查 |
| `paused` | 恢复后已暂停自动应用 |
| `failed` | 检查 `plan` 和 `log`，必要时恢复 |

若显示 `open=partial`，请手动打开未启动的凭据设置或 Google 通行密钥页面。

## 诊断与恢复

在终端查看当前状态和设置计划。

```sh
su
ctl=/data/adb/modules/hypergpm-router/bin/hypergpmctl.sh
sh "$ctl" status
sh "$ctl" plan
```

- **生成报告**　`sh "$ctl" report public` 在本地生成摘要。分享前请检查内容，避免公开 `private` 报告和原始日志。
- **安全恢复**　解锁所有资料后执行 `sh "$ctl" restore`，只恢复仍与模块记录一致的设置，保留后续手动选择。卸载时也会尝试安全恢复。
- **恢复管理**　先用 `sh "$ctl" plan conservative` 预览，确认后执行 `sh "$ctl" apply conservative`。显式应用可覆盖默认兼容和冲突保护，`force` 还可能覆盖第三方选择。

已通过主机模拟回归和升级恢复测试。尚未在真机验证通行密钥创建或耗电，系统限制仍可能影响使用。
