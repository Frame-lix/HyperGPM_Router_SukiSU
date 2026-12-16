# HyperOS Google Passkey Router for SukiSU

**v1.1.0** · 模块 ID `hypergpm-router` · `versionCode=110` · 作者 **framelix** · [更新记录](CHANGELOG.md)

在支持 Android Credential Manager 的 HyperOS 设备上，优先使用 Google 密码管理工具创建和使用通行密钥。模块通过 root 权限调整当前用户的服务选择，不读取通行密钥、密码或账号内容，不修改系统框架，不安装常驻服务。

## 安装和升级

1. 确认 Google Play 服务已启用，Google 密码管理工具可用。
2. 用 SukiSU Ultra 或 KernelSU 风格的模块管理器安装 `HyperGPM_Router_SukiSU_v1.1.0.zip`。从 1.0 升级时直接覆盖安装，保留模块数据目录和备份。
3. 重启并解锁设备。工作资料使用独立锁时也要解锁。
4. 在模块页点一次 **Action**，查看末尾的 `route` 结果，再到系统的密码、通行密钥和自动填充设置中确认首选服务。

安装包的根目录应直接包含 `module.prop`。GitHub 自动生成的源码压缩包带有外层目录，不能直接刷入。

## 1.1 的变化

- **修复配置解析卡住的问题。** 在 mksh 中正确处理兼容配置的分隔符，避免开机路由和 Action 反复读取同一字段。
- **解锁判断更可靠。** 优先使用 [Android 的用户运行状态](https://github.com/aosp-mirror/platform_frameworks_base/blob/android16-release/services/core/java/com/android/server/am/ActivityManagerShellCommand.java#L2623-L2634)，在部分厂商系统上兼容旧查询。锁定、解锁中或状态不明的资料不会被写入。系统[明确报告不支持凭据功能](https://github.com/aosp-mirror/platform_frameworks_base/blob/android16-release/services/core/java/com/android/server/pm/PackageManagerShellCommand.java#L3513-L3527)时，强制模式也不会应用路由。
- **减少重复查询。** 一轮状态检查中只读取一次平台配置，每个解锁用户只读一次三项设置。服务名称、包名、启用状态和绑定权限从同一份服务详情核对。稳定的 `apply` 只返回简要结果，完整详情由 `status` 提供。
- **减少设置争抢。** 写入前再次核对原值。若其他程序改了设置，或写入后发现系统回写，停止覆盖并按事务记录处理。保留第三方凭据服务，避免因类名含 Xiaomi 而误删。列表超限时保留原配置。
- **工作资料独立处理。** 开机时只补查需要等待的用户。一个资料的未完成事务或手动改选不会阻塞其他用户。诊断只标记实际检测到设置变化的资料。首次接管自动填充时备份当时的选择。
- **修复凭据设置入口。** 按 [Android 的接口要求](https://developer.android.com/reference/android/provider/Settings#ACTION_CREDENTIAL_PROVIDER)传入 Google Play 服务的包名。若系统拒绝该请求，再尝试厂商兼容入口。Chrome 不可用时尝试默认浏览器。
- **精简公开报告。** `public` 只输出状态、分类、计数和耗时等摘要，省略设备型号、Android 用户编号、第三方组件名以及 logcat 和 dumpsys 原文。报告在处理成功后才保存为可分享文件。

## 看懂 Action 结果

Action 依次检查当前状态、尝试应用、在本地生成公开报告，再打开系统凭据设置和 Google 通行密钥页面。四步分别限时，前一步失败时仍尝试后续步骤。`apply=ok` 表示命令正常结束，实际路由结果见 `route`。

`credential_settings` 和 `google_passkeys` 分别记录两个页面的启动结果。若只有一个启动成功，摘要会显示 `open=partial`。启动成功只表示系统接受了请求，页面加载和通行密钥创建仍需在设备上确认。

| `route` | 含义 | 建议 |
| --- | --- | --- |
| `applied` | 已执行对应的设置计划并检查写入结果 | 到系统设置确认首选服务 |
| `stable` | 现有设置与已验证的服务一致，未写入 | 无需重复操作 |
| `observed` | 平台保护、配置或模块冲突使本次仅观察 | 运行 `plan` 查看 `reason` |
| `paused` | 执行过恢复，自动应用已暂停 | 要恢复管理时运行 `apply conservative` |
| `deferred` | 资料仍被锁定 | 解锁后再点 Action |
| `skipped` | 检测到选择变化或无法确认用户状态 | 先核对现有选择 |
| `mixed` | 部分用户已处理，其他用户跳过或等待解锁 | 分用户查看 `status` |
| `failed` | 某一步未能完成，部分独立设置可能已成功 | 先查看 `plan` 和 `log` |

## 默认兼容策略

| 系统 | Android API | 默认模式 |
| --- | --- | --- |
| HyperOS 3 | 36 | `conservative` |
| HyperOS 3 | 37 | `observe-only` |
| HyperOS 4 | 36 或 37 | `observe-only` |
| 其他或无法识别的组合 | 任意 | `observe-only` |

由 `compat-profiles.conf` 按系统版本、API 和构建状态匹配，机型名称不参与决策。默认模式下发现同类设置写入、GMS 管理、相关框架挂钩或无法完成冲突检查时暂停自动写入。模块不会执行、禁用或修改其他模块。扫描属于有限范围的文本检查，无法识别所有动态行为。

## 手动操作

在具备 root 权限的终端中执行以下命令。`status` 读取当前状态，`plan` 预览本次计划，两者都不会改动 Android 设置。

```sh
su
ctl=/data/adb/modules/hypergpm-router/bin/hypergpmctl.sh
sh "$ctl" status
sh "$ctl" plan
```

需要时单独选择一条命令。保守和强制模式的显式请求可以覆盖平台默认策略与冲突提示，建议先查看计划。

| 命令 | 用途 |
| --- | --- |
| `sh "$ctl" apply` | 按默认策略或本地配置应用 |
| `sh "$ctl" plan conservative` | 预览显式保守模式 |
| `sh "$ctl" apply conservative` | 应用保守模式，保留第三方自动填充和已检测到的手动改选 |
| `sh "$ctl" apply force` | 主动接管，可能覆盖第三方自动填充和后续选择，可按可读键部分应用 |
| `sh "$ctl" report public` | 生成公开摘要，也是 `report` 的默认模式 |
| `sh "$ctl" report private` | 生成含组件、模块标识及部分日志的本地详细报告 |
| `sh "$ctl" open` | 打开凭据设置和 Google 通行密钥页面 |
| `sh "$ctl" log` | 查看模块运行日志 |
| `sh "$ctl" restore` | 安全恢复仍由模块管理的设置 |
| `sh "$ctl" restore force` | 强制恢复有备份的受管键，可能覆盖后续手动改选 |

### 可选配置

配置文件位于 `/data/adb/hypergpm-router/conf/policy.conf`。不创建文件时使用上表的默认策略。以下配置会固定使用保守模式。

```ini
mode=conservative
manage_autofill=auto
```

- `mode` 支持 `observe-only`、`conservative` 和 `force`。只想检查而不修改设置时使用 `observe-only`。
- `manage_autofill=auto` 在保守模式下只处理空值、已选 Google 或识别到的小米服务。`false` 禁止更改自动填充，`true` 明确允许接管第三方服务。
- 重复键或无效值回退到默认策略。配置文件仅按数据读取。

### 恢复和卸载

模块按用户分别管理 `credential_service`、`credential_service_primary` 和 `autofill_service`。首次修改每个键前，将原值写入 `/data/adb/hypergpm-router/backup/`。升级沿用原备份，旧版快速检查缓存会自动重建。

`restore` 只恢复当前仍与模块最后记录一致的受管键。恢复后暂停自动应用，直到显式执行 `apply conservative` 或 `apply force` 并成功完成。若资料仍锁定，先解锁再执行恢复。卸载脚本也会尝试安全恢复，建议卸载前确认所有受管资料均已解锁。

## 性能与隐私

在同一台主机上，以相同的模拟 Android 命令交替运行 1.0.0 和 1.1.0。表中为每版每个场景五次运行的中位耗时，服务查询次数包含普通查询和指定组件查询。测试运行真实脚本，排除环境准备与预设等待时间。结果仅用于比较脚本开销。

| 场景 | 1.0.0 | 1.1.0 | 服务查询次数变化 |
| --- | ---: | ---: | ---: |
| 完整 Action | 3.99 秒 | 1.23 秒 | 36 → 11 |
| 稳定后再次执行 `apply` | 1.37 秒 | 0.22 秒 | 12 → 2 |
| 查看状态 | 0.91 秒 | 0.32 秒 | 10 → 5 |
| 生成公开报告 | 0.99 秒 | 0.32 秒 | 10 → 3 |
| 首次开机路由 | 1.03 秒 | 0.56 秒 | 6 → 3 |
| 三个用户执行 `apply` | 4.70 秒 | 1.84 秒 | 48 → 24 |

完整 Action 的 CPU 时间中位数由 4.14 秒降至 1.21 秒。单个子进程峰值内存的中位数由 3296 KiB 增至 3376 KiB。这项指标不包含同一时刻所有进程的合计内存。

单用户稳定场景下，1.1.0 读取三项设置、核验两个服务，未写入设置，未调用 `dumpsys` 或 `logcat`。

开机早期脚本立即退出。KernelSU / SukiSU 使用 `boot-completed.sh`，其他管理器的兼容入口最多等待开机 120 秒。路由、有限重试与延迟复核共用 90 秒窗口。开机流程不主动联网，不执行完整包转储或读取 logcat。任务结束后没有常驻轮询。

报告在 `/data/adb/hypergpm-router/logs/` 本地保存，最多保留五份，模块不会上传。单次报告的采集预算为 30 秒。`private` 报告和终端输出可能含设备、应用、模块及日志信息。分享前请自行检查，优先使用 `public`。

## 使用边界

模块只调整 Android 设置。系统若在更深层限制凭据服务，处于 `applied` 或 `stable` 也不能证明某个网站能成功创建通行密钥。若出现 `deep_oem_hybrid_restriction`，请保留诊断摘要并检查 ROM 限制。`no_create_options` 表示未发现可用的创建选项，仍需检查应用、账号与 Google 服务状态。出现异常时可先安全恢复。

本版本在主机上使用 sh、dash、BusyBox ash 和 mksh 测试，并检查了跨进程中断恢复、旧版升级与安装包内容。尚未在 Android 真机上验证通行密钥创建或测量耗电。

## 参考与许可

- [KernelSU 模块指南](https://kernelsu.org/guide/module.html)
- [Android 凭据服务接口](https://developer.android.com/reference/android/service/credentials/CredentialProviderService)
- [Android Credential Manager 排障](https://developer.android.com/identity/sign-in/credential-manager-troubleshooting-guide)
- [Android 16 的 Credential Manager 服务](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/android16-release/services/credentials/java/com/android/server/credentials/CredentialManagerService.java)
- [Android 17 平台源码](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r1/)
- [相关项目 HyperPasskey](https://github.com/Howard20181/HyperPasskey)

本项目采用 [MIT 许可](LICENSE)。
