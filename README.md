# 用户态 CPU 温控墙 v0.4.5

开发者：Deepseek V4.1Flash, humanquark
许可证：GPL-3.0（见 `LICENSE`）

通过用户态读取 CPU 结温、写入各集群 `scaling_max_freq` 来控制温度。模块 id 仍为
`thermal_wall_95`，可直接从旧版覆盖升级。不修改内核 trip、冷却设备、governor、
`scaling_min_freq` 或 vendor 文件。

## 功能

- 自动发现 1–4 个 `cpufreq` 集群和 CPU 结温区；当前实测机型为一加 Ace 6（SM8750）。
- PID + AIMD 控制，目标默认为温度墙 − 1℃，硬墙仍按 `WALL_C`。可切换 `legacy`
  线性算法。
- 顶部状态徽章开关本模块温控墙。关闭后本模块释放自己的 max 请求并停止调节，
  状态显示“已关闭”；系统自身温控继续生效。
- 高性能模式把本模块对各集群的最大频率请求抬到硬件上限，温度墙仍继续工作。
- 距墙 8℃ 内或任一集群实际频率达到硬件上限 80% 时，采样间隔切到 100ms；
  其他情况使用 `INTERVAL`（默认 1s）。
- 内置烤机自检、看门狗、亮/暗主题、诊断数据和组件信息。

## 控制

- 读 CPU 结温区，不读电池、壳温或 GPU。
- PID 基准：目标下 1℃ 以下请求满频；目标下 1℃ 到目标从 100% 降到 60%；目标到
  硬墙从 60% 降到 0%；达到硬墙时立即降到最低，并对正积分做 7/8 回退。
- P、D、I 使用 0..1000 千分比例，积分限制在 `[-300, 400]`；低于目标时积分增加
  更快，温度比目标低 0.3℃ 以上时清除旧的负积分。
- 每个集群按自己的 `[min, max/ceiling]` 映射，并对齐可用频率表。
- 系统 `cpufreq` cooling、`msm_performance`、`cpu-cluster` 等是独立请求，内核取
  最严格值；本模块不会覆盖它们，系统释放后会回到本模块请求。

## 烤机自检

- 需守护运行、温控墙开启并存在可用集群/温度区。
- 满载加热最多 15s，整体最多 30s，可手动停止；**不因温度自动停载**。
- 结果区分控制响应和温度回墙：
  - `pass`：峰值未越墙且距墙不超过 5℃，或越墙后 500ms 内所有集群有效 max 降到
    min，且带载 500ms 内回墙；
  - `warn`：控制 ≤500ms，但带载或停载后回墙较慢，或结束时仍未回墙；
  - `fail`：越墙后 500ms 内没有把全部集群压到最低，或守护退出；
  - `inconclusive`：负载不足；`error`/`cancelled`：前置条件不满足或用户停止。
- 结果写入 `test.json`，实时状态写入 `test.status`。

## WebUI

- 顶部状态徽章：开关本模块温控墙。
- 集群卡片：显示各集群当前频率、有效上限和请求上限；有效上限低于请求时给出提示。
- 高性能模式、PID/旧版线性切换、70–105℃ 温度墙滑块。
- 烤机自检：开始/停止、实时温度、结果和复制报告。
- “CPU 温区”“温控组件与参数”“诊断数据”按需展开。
- 右上角切换亮/暗主题。

## 系统限制与冲突

- 本模块只维护自己的 max 请求。系统 `cpufreq-cpu*`、`cpu-cluster*` cooling、
  `msm_performance`、`perfservice` 的请求会让有效上限低于本模块请求；这是系统
  QoS/min，不是写入失败。高性能模式也不能绕过这些限制。
- `perfservice` 抬高 `scaling_min_freq` 时，max 会被内核夹到 min；本模块不会把
  夹取后的值写回。
- 模块不触碰系统 105℃ 安全墙。
- 第三方调校程序如果直接写同一个 `scaling_max_freq` 节点，会与本模块争用。此前
  发现 10 个 `cpu-*` 温区 trip0 被改为 92℃/hyst55（不是本模块写入）；建议只保留
  一个温控/调校类模块。
- `thermal_restore_16` 会覆盖 vendor 文件并导致卡第二屏，已废弃；请卸载，Download
  里的旧 zip 不要安装。`uperf`/`encore` 也建议只保留一个。

## 安装与升级

1. 从旧版本直接覆盖安装 0.4.5（模块 id 未变），然后重启。
2. 打开 KernelSU/SukiSU 管理器中的 WebUI。
3. 确认顶部状态和集群卡片；需要时运行烤机自检。
4. 首次启动会把旧 `unlock` 转为 `boost`，并把旧默认 `MARGIN_C=2` 迁移为 1
   （仅迁移一次，之后不再自动修改）。

## 文件

| 文件 | 说明 |
|---|---|
| `config` | `WALL_C`（默认 95，70–105）、`RELEASE_C`（默认 85）、`INTERVAL`（默认 1，1–10）、`MARGIN_C`（默认 1，1–10） |
| `algo` | `pid` 或 `legacy` |
| `boost` | 存在即高性能模式 |
| `unlock` | 兼容旧版，启动时迁移为 `boost` |
| `wall_off` | 存在即本模块温控墙关闭 |
| `ceilings` | `SILVER_CEIL`/`PRIME_CEIL`，更多集群用 `CLUSTER2_CEIL`… |
| `device.info` | SoC 和机型 |
| `zones.list`、`zones.kind` | CPU 温区缓存 |
| `state.json` | 最近一次状态快照 |
| `daemon.log`、`test.log` | 守护/看门狗日志、烤机日志 |
| `test.json`、`test.status` | 上次/当前烤机结果 |

## 兼容性

`thermal_lib.sh` 会按 `cpufreq/policy*` 发现集群，按 `cpu-*`、`cpu_*`、`cpuN*`、
`mtktscpu*` 等发现 CPU 温区；没有 CPU 专区时会尝试 `cpuss/soc/apc` 回退，并在
诊断中标记 `sensor_kind=fallback`。WebUI、烤机、卸载都按发现的集群工作。

真机验证目前仅覆盖 Ace 6 / SM8750；其他欧加真机型需要根据诊断补充发现规则。

## 验证记录

- 所有 shell 脚本通过 `/system/bin/sh -n`，WebUI 内联脚本通过 `node --check`。
- mksh R59 假 sysfs 验证了 1/2/3 集群发现、关闭墙、重新开启、高性能模式、旧配置
  迁移和卸载恢复。
- WebUI 通过 jsdom 模拟 KernelSU 桥验证顶部“已释放 → 已关闭 → 重新开启”。
- 烤机自检在假 sysfs 下控制响应 110ms、停载后回墙约 1.5s，结果 `warn`，不触发
  温度自动停载。
- 0.4.5 尚未在真机安装；当前设备仍运行旧版，真实 WebView 和持续满载温升需安装后
  确认。

## GitHub

远程：`origin https://github.com/humanquark/Simple_Andriod_CPU_thermal_wall.git`
本地 `main` 跟踪 `origin/main`。标签按 0.x 方案：
`v0.4.1`、`v0.4.2`、`v0.4.5`。

更新后运行 `./push-github.sh` 会推送 `main` 和所有标签。脚本不在仓库内，token 在
`/root/workspace/.github-token`（`chmod 600`）。

## 卸载

运行 `uninstall.sh`。会停止看门狗、守护、自检和满载进程；恢复所有集群的
`scaling_max_freq` 到 `cpuinfo_max_freq`，权限恢复 0444，并清理状态、日志、测试、
boost、wall_off、算法、设备信息和温区缓存。

## 已知限制

- 真机验证仅 Ace 6 / SM8750；其他机型可能存在不同的传感器命名、cooling 行为或
  vendor 干预。
- 温度读数是 CPU 结温，不是电池/壳温。
- 高性能模式不能覆盖系统 cooling/msm_performance，也不能绕过系统安全墙。
- 控制目标是墙下一档，高温稳定时 PID 会把频率压到刚好维持目标的水平。
