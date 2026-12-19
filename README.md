# OnePlus Ace 6 CPU 温控墙 95℃ — v4.1.1

> ⚠️ 旧路线 `thermal_restore_16`（覆盖 ColorOS 16 vendor 文件）已废弃，装它会导致开机卡第二屏。
> 若仍装有请先卸载并重启；本模块不包含任何 vendor / 内核文件覆盖。

## 这版修了什么（相对 4.1.0）

**真实 bug**
1. **频率表取整导致的假“写失败”**：内核写 `scaling_max_freq` 会向下对齐到
   `scaling_available_frequencies`（实测写 `3000000` 读回 `2918400` / `2841600`）。
   4.1.0 用“读回值 != 目标值”判断失败，进入线性区间后会每秒误报失败。
   4.1.1 先把目标频率对齐到频率表，再判读回。
2. **正确理解 `scaling_max_freq` 的 QoS 聚合**：它写入的是 cpufreq policy 的一个 max
   请求；系统 cooling、`msm_performance`、min 频都是**独立请求**，内核取最严格值。
   4.1.1 只维护自己的请求，**不把读回的聚合值当成上限**；系统限制保留，释放后有效 max
   自动回到我们的目标，不会卡在旧值。
3. **传感器读失败会被当成“已降温”**：4.1.0 读不到 `cpu-*` 温度时 `maxt=0`，会立刻释放到
   最高频。4.1.1 无有效读数时**本轮不做任何频率写操作**，并在状态里标记 `sensor:0`。
4. **配置被当 shell 执行**：4.1.0 用 `. config` 加载配置，且 `095` 会被 `$(( ))` 当八进制。
   4.1.1 只解析 `WALL_C / RELEASE_C / INTERVAL` 三个数字键，做范围夹取并去掉前导 0。
5. **守护死了没人知道**：新增 `thermal_watchdog.sh`，每 5s 检查，守护退出/被杀后重启
   （看门狗自身也有 PID 校验）。
6. **PID 复用误判**：状态/启动/卸载都校验 `/proc/<pid>/cmdline`，不再只靠 `kill -0`。
7. **旧 4.0.0 的 web_server 进程残留**：`service.sh` 会在开机时按完整路径清理并删除
   `web_server.sh` / `status.json` 等旧文件。
8. **state.json 每秒写闪存**：改为事件驱动快照（状态/目标/有效上限变化，最多 10s 一次）。
9. **日志无限增长**：写入错误做 30s 限速，日志超过 128KB 自动截断。
10. **卸载不严谨**：先停看门狗/守护并等待退出，再恢复 ceiling，最后把 sysfs 权限恢复为 0444。

**WebUI**
- 修复温区类型用 `innerHTML` 拼接的转义问题（现在全部转义）。
- 修复“复制”在浏览器拒绝剪贴板时仍提示成功；先 `execCommand`，失败再异步 clipboard。
- 轮询改为 3s 且页面不可见时暂停；温区列表只在展开时渲染，减少无谓刷新。
- 温度墙范围统一为 **70~105℃**；UI 滑块上限与后端 `set` 校验一致。
- 新增：版本号显示、看门狗状态、系统 cooling 限频提示、守护日志与 state.json 诊断。
- 状态读取失败 3 次后显示错误提示，不再静默。

## 原理（userspace，可逆）

- 内核 DT 的 CPU trip 是 105/118/120/125/135℃（ColorOS 16/17 相同），「95℃ 墙」在用户态。
- 守护每 1s 读 `cpu-*` 结温的最高值：
  - ≤ `release`（默认 85℃）：恢复到 ceiling（默认 `cpuinfo_max_freq`）
  - 两者之间：线性降频
  - ≥ `wall`（默认 95℃）：压到该簇最低可用频率
- 只写 `cpu0` / `cpu6` 的 `scaling_max_freq`（同簇 policy 共享）；不写 `scaling_min_freq`，
  所以系统/游戏的 min 频提升仍由 perfservice 等控制。
- **QoS 聚合**：`scaling_max_freq` 是 policy 的一个 max 请求；`cpufreq_cooling`、
  `cpu-cluster`、`msm_performance` 等各自也有独立请求，内核取最严格值。本模块只维护自己的
  请求，写高写低都不会撤销系统请求；系统请求释放后有效 max 自动回到本模块目标。
- 若有效 max 被系统独立请求压低，本模块不把它当成自己的上限；每 30s 重写一次自己的请求，
  只用于防止同一 `scaling_max_freq` 节点的直接写入者把请求改掉。
- 写前 `chmod 644`（OPPO 部分服务会把节点改回 0444）；不碰内核 WALT、governor、trip 或冷却设备。
- 频率目标先对齐可用频率表；例如大核表 `384000 ... 3532800`，超大核
  `1017600 ... 4320000`。

## 系统组件冲突（实测/代码层面）

- `thermal-engine-v2`、`android.hardware.thermal-service.qti`、`perfservice`、
  `vendor.qti.hardware.perf2-hal-service`、`vendor-oplus-hardware-performance-V1-service`
  以及 `msm_performance` 都可能调 `scaling_max_freq` / min 频。这里要区分：
  - 通过 cooling 设备或 `msm_performance` 的 max QoS 请求限频：与我们的请求独立，内核取最小，
    本模块**不会也不能覆盖**；系统释放后自动恢复到本模块目标。
  - 直接写同一个 `scaling_max_freq` 节点的程序：和本模块共用同一个请求，会互相覆盖；
    本模块每 30s 重写一次自己的请求。发现 `io.washy.sm8750.tuner` 正在运行，建议先停用它
    再判断温度墙效果（见下）。
- 系统 `cpufreq-cpu0` / `cpufreq-cpu6` 以及 `cpu-cluster0/1` cooling 设备处于激活状态
  （cur_state>0）时，WebUI 会提示“系统 cpufreq cooling 正在限频”。这是内核的独立限制，
  本模块不会去抬高它。
- `perfservice` / `msm_performance` 会临时抬高 `scaling_min_freq`。若目标频率低于 min，
  内核会把 max 夹到 min；本模块不会把这种夹取值写回成自己的请求，min 回落后会自动回到
  本模块目标。
- 当前 `uperf`、`encore` 模块都是禁用（`disable`）状态，不冲突；若以后启用，它们可能和本模块
  直接写同一个 `scaling_max_freq`，建议只留一个温控类模块。
- **动态 trip 观察**：检查时发现 16 个 `cpu-*` 温区里有 10 个的 `trip_point_0_temp` 被改成
  `92℃`（原 DT 是 135℃，hyst 也被改成 55℃），而且是在运行中变化的。这**不是本模块写的**
  （本模块不写 trip）。可能是第三方调校程序（现场运行着 `io.washy.sm8750.tuner`）或早先
  实验残留；重启后会恢复成 DT 值。重启后如果又出现，请先停用该调校 App 再对比。
  4.1.1 的“温控组件与参数”会列出 trip，并在 trip0 低于温度墙时给出 [!] 提示。
- 安全模式/三键开机：模块不加载，恢复系统默认；卸载脚本会恢复 ceiling。

## 安装 / WebUI

1. 管理器里直接升级安装 4.1.1（从 4.0.0 或 4.1.0 均可，不用先卸载）；如果装过 `thermal_restore_16` 先卸载它。
2. 重启。
3. 管理器 → 模块 → CPU 温控墙 95℃ → **WebUI**。
4. 页面：
   - 当前 cpu-* 最高结温、两簇 max、状态徽章
   - 滑块调整温度墙（70~105℃，释放阈值自动 = 墙值 − 10）
   - 温区温度（默认折叠，展开才刷新）
   - 温控组件与参数（冷却设备/CPU trip/cpufreq/相关进程/告警）
   - 诊断数据：status + components + 最近 60 行守护日志 + state.json，可复制

## 文件

| 文件 | 说明 |
|---|---|
| `thermal_daemon.sh` | 温控守护（1s 采样、频率表对齐、只维护自己的 max 请求） |
| `thermal_watchdog.sh` | 看护守护并自动重启（新增） |
| `thermal_ctl.sh` | WebUI 调用：`status` / `set <wall>` / `components` / `log` |
| `webroot/index.html` | KSU WebUI 页面 |
| `service.sh` | 开机启动看门狗，清理旧进程/旧文件 |
| `uninstall.sh` | 停全部进程、恢复 ceiling、恢复权限、清理状态 |

## 配置

- `config`：`WALL_C`（默认 95，范围 70~105）、`RELEASE_C`（默认 85，>=40 且 < 墙）、
  `INTERVAL`（默认 1，范围 1~10）。WebUI 滑块会原子更新该文件，守护下一轮生效。
- `ceilings`：`SILVER_CEIL` / `PRIME_CEIL`（默认取 `cpuinfo_max_freq`，可手工修改；
  解析时会夹到 `[cpuinfo_min, cpuinfo_max]`）。
- 日志：`daemon.log`；`state.json` 是事件快照（不代表实时温度，实时数据请看 WebUI）。
- 95℃ 对应的是 `cpu-*` 结温，不是电池/壳温；如果和你用 Scene 等看到的温度不一致，
  是传感器口径不同。

## 卸载 / 还原

管理器卸载，或运行 `uninstall.sh`：停看门狗/守护 → 恢复 max 到 ceiling → 把
`scaling_max_freq` 权限恢复为 0444 → 清理 pid/state/log。若卸载时系统正在主动限频，
建议再重启一次让系统重新接管。
