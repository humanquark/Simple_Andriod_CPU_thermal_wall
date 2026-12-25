<img width="224" height="493" alt="1246714" src="https://github.com/user-attachments/assets/cab9251d-57dc-4f33-90fa-de75e641d788" />
<img width="224" height="493" alt="1246715" src="https://github.com/user-attachments/assets/23bc16d1-386c-4d61-bafd-aeb64864dcd8" />

# 用户态安卓温控墙（Userspace_Android_Thermal_Wall）

[English README](README_EN.md) | [简体中文](README.md)

用 CPU 温度来决定手机跑多快：温度上来时自动降一点频，减轻发热和掉帧；温度回落再恢复性能，不需要刷内核。

适合想给手机加一道温和温度限制、又不想改系统文件和底层的用户。安装后在 KernelSU / SukiSU 的 WebUI 里就能开关和调整；默认不会碰系统原始温控和 105℃ 安全墙，不放心可以随时关闭。

模块 ID：`thermal_wall_95` · 开发者：Deepseek V4.1Flash, humanquark · 许可证：GPL-3.0（见 `LICENSE`）

## 功能

- 自动发现 1–4 个 `cpufreq` 集群和 CPU 结温区，适配 OnePlus/OPPO/realme 骁龙平台与 Redmi Note 12 Turbo。
- 默认 PID + AIMD：硬墙减 6℃ 为目标温度，目标再减 6℃ 为满频阈值；支持切换到 `legacy` 线性算法和 0.5℃ 回差。
- 顶部状态徽章可开关本模块温控墙；关闭后释放自己的 max 请求，系统自身温控继续生效。
- 高性能模式只提高本模块请求上限，温度墙继续生效；近墙时采样间隔自动提速到 100ms。
- 烤机固定 15 秒，可中途停止并保留采样；曲线显示温度、频率、模块墙、内核 trip 和预测值。
- 开机预检覆盖已知红米温区和 cooling；未知温区或限频组件进入安全模式。
- 支持 `disable` / `remove` 即时停止、旧版本残留清理、`powersave` governor 检测和自动修复（`no_auto_gov` 可关闭）。
- `cpu_therm` 等虚拟温区仅作为 vendor 回退，不覆盖物理 CPU 温区。

## 控制

- 读 CPU 结温区，不读电池、壳温或 GPU。
- PID 基准：满频温度以下请求满频；满频温度到目标从 100% 降到可调的“目标处基准”
  （默认 70%）；目标到硬墙再降到 0%；达到硬墙时立即降到最低，并对正积分做
  7/8 回退。满频温度与目标温度间隔均可调。
- P/D/I 使用 0–1000 千分比例，积分限制为 `[-300, 400]`，默认 90/30/40。
- 降频强度默认 35，降频时间默认 250ms；每个集群按 `[min, max/ceiling]` 映射并对齐可用频率。
- `scaling_max_freq` 被重置为只读时临时 `chmod 644` 重试一次，正常写入不反复改权限。
- 系统 `cpufreq` cooling、`msm_performance`、`cpu-cluster` 等是独立请求，内核取
  最严格值；本模块不会覆盖它们，系统释放后会回到本模块请求。

## 烤机自检

- 需守护运行、温控墙开启并存在可用集群/温度区；固定满载观察 15 秒，可随时停止，不因温度自动停载。
- 测试期间不调用 PID：越墙压到 min，回墙释放；三次提速采样失败且温度低于满频阈值时，测试墙临时降到 70℃。
- 全部 governor 为 `powersave` 时标记 governor 锁死，不降测试墙；结果区分 `pass`、`warn`、`fail`、`inconclusive`、`incomplete` 和 `error/cancelled`。
- 结果写入 `test.json`，实时状态写入 `test.status`，包含采样序列和墙/频率/中断字段。

## WebUI

- 顶部状态徽章开关温控墙；手动关闭与安全模式关闭分别记录。
- 预检提示显示 `preflight.json` 原因；红字区列出未知温区、组件和限频逻辑。
- 集群卡片显示当前频率、有效上限和请求上限；提供高性能模式、PID/线性切换、70–105℃ 墙滑块和 50–2000ms 查询频率。
- “精细调节”展开目标、满频温度和恢复默认；“高级设置”调整 P/I/D、目标基准、降频强度和时间。
- 提供烤机开始/停止、15 秒结果和可复制报告；曲线随墙、目标、增益、强度和时间联动。
- “CPU 温区”“温控组件与参数”“诊断数据”可展开；诊断包含预检、状态、CPU trips、cooling、cpufreq、属性、负载和最近守护日志。
- 诊断标题按检测到的设备族显示；右上角切换亮/暗主题。

## 系统限制与冲突

- 只维护本模块自己的 max 请求；系统 `cpufreq-cpu*`、`cpu-cluster*`、`msm_performance`、`perfservice` 可叠加更低上限。
- `perfservice` 抬高 `scaling_min_freq` 时，max 会被内核夹到 min，本模块不写回夹取值。
- 不触碰系统 105℃ 安全墙；同一 `scaling_max_freq` 节点只建议保留一个调校/温控模块。

## 安装

1. 在 KernelSU/SukiSU 管理器中安装模块，然后重启。
2. 打开 KernelSU/SukiSU 管理器中的 WebUI。
3. 若 WebUI 显示“需要手动启用”，先展开诊断并把单条报告发给开发者；确认后点顶部
   状态徽章打开温控墙，再调整设置或运行烤机自检。

## 文件

| 文件 | 说明 |
|---|---|
| `config` | 墙、目标、间隔、PID、强度和降频时间等参数 |
| `algo` | `pid` 或 `legacy` |
| `boost` / `wall_off` | 高性能模式 / 温控墙关闭标记；关闭原因分别记录 |
| `ceilings` | 各集群最大请求上限 |
| `device.info`、`zones.*` | 设备与 CPU 温区缓存 |
| `state.json`、`*.log` | 状态快照与守护/看门狗/烤机日志 |
| `test.json`、`test.status` | 当前或上次烤机结果与采样 |
| `preflight.json` | 开机只读预检快照；`preflight-live.json` 为运行期查看 |
| `wall_manual`、`daemon_recent.log`、`startup_loop` | 手动确认、启动记录和保护标记 |

## 兼容性

支持 OnePlus、OPPO、realme 骁龙 8 Gen1 及以上平台及 Redmi Note 12 Turbo 等红米系设备，按 SoC 自动发现集群和温区。覆盖骁龙 7+ Gen2 至 8 Elite Gen5；平台与常见机型表见 [docs/supported-devices.md](docs/supported-devices.md)。

红米/小米/POCO 的已知物理温区和 cooling 可直接通过预检；已知设备只保留警告，未知温区或 CPU 限频组件仍进入安全模式。集群和温区从 `cpufreq/policy*`、`cpu-*`、`cpu_*`、`cpuN*`、`mtktscpu*` 等名称发现，必要时使用 `cpuss/soc/apc`。真机验证以 OnePlus Ace 6（SM8750）为主，其他平台使用模拟 sysfs 和源码接口验证。

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

## 卸载

运行 `uninstall.sh` 或由管理器卸载。会停止看门狗、守护、自检和满载进程，并把所有 `cpufreq` policy 的 `scaling_max_freq` 恢复到 `cpuinfo_max_freq`、恢复 0444 权限；随后清理状态、日志、测试、boost、wall_off、算法、配置、预检和启动循环记录。旧版 4.0.0 的 `thermal_wall.ko` 及 `post-fs-data.sh`、`kernel/`、`web_server.sh` 等遗留文件也会被清理。

管理器写入 `disable` / `remove` 后，守护和看门狗会立即停止控制、释放 max 并清理临时测试墙；若卸载时所有 governor 都是 `powersave`，会先恢复可用 governor，必要时恢复 `cpuinfo` min/max 范围。

## 已知限制

- 真机验证以 Ace 6 / SM8750 为主；其他机型可能存在不同的传感器命名、cooling
  行为或 vendor 干预。
- 曲线图的“预测”是基于当前烤机采样拟合的简化热模型与 PID 公式估算，不是厂商
  热模型；用于比较参数方向，不代表精确温度。
- 温度读数是 CPU 结温，不是电池/壳温。
- 高性能模式不能覆盖系统 cooling/msm_performance，也不能绕过系统安全墙。
- 控制目标是墙下一档，高温稳定时 PID 会把频率压到刚好维持目标的水平。
