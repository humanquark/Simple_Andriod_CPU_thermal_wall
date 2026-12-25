# Userspace Android Thermal Wall (Userspace_Android_Thermal_Wall)

English | [简体中文](README.md)

Developer: Deepseek V4.1Flash, humanquark<br>
License: GPL-3.0 (see `LICENSE`)<br>
Module ID: `thermal_wall_95`

Controls CPU temperature from userspace by reading CPU junction temperatures and writing each cluster's `scaling_max_freq`. It does not change kernel thermal trips, cooling devices, governors, `scaling_min_freq`, or vendor files. The only exception is an explicit `powersave` lock repair when every cluster is locked and the option is enabled.

## Features

- Discovers 1–4 `cpufreq` clusters and CPU thermal zones. Supports OnePlus/OPPO/realme Snapdragon platforms and Redmi Note 12 Turbo.
- PID + AIMD by default: `hard wall - 6°C` is the target and a further `6°C` below is the full-frequency threshold. A `legacy` linear controller and 0.5°C hysteresis are available.
- The top status badge turns this module's wall on or off. Disabling releases the module's max requests; system thermal protection remains active.
- High-performance mode raises only this module's requests while the wall remains active. Sampling speeds up to 100ms near the wall.
- The fixed 15-second burn-in can be stopped while retaining samples; the chart shows temperature, frequency, wall, kernel trip, and predicted output.
- Boot preflight recognizes known Redmi zones and cooling; unknown zones or limiters enter safe mode.
- Handles `disable` / `remove` immediately, cleans old residues, and detects and repairs a `powersave` governor lock (`no_auto_gov` disables automatic repair).
- Virtual zones such as `cpu_therm` are vendor fallbacks and never override physical CPU zones.

### 0.5.1-alpha.3 changes

- Diagnostics are one copyable collapsible report. PID advanced settings are on the Performance & Algorithm card.
- Theme changes animate; the header has its own version tag; enabled controls use the theme accent.
- Burn-in uses an independent wall mode; the chart is larger; high-performance mode reasserts the hardware maximum every five seconds.
- Kernel trip diagnostics read only passive trips and skip critical/reset.

## Control

- Reads CPU junction zones only; battery, shell, and GPU temperatures are ignored.
- PID baseline requests full frequency below the full-frequency threshold, falls from 100% to the configurable target baseline (default 70%), then to 0% at the hard wall, with a 7/8 rollback of positive integral. Both spacing values are configurable.
- P/D/I use a 0–1000 millipercent scale, integral is limited to `[-300, 400]`, and defaults are 90/30/40.
- Throttling strength defaults to 35 and ramp time to 250ms; each cluster maps to `[min, max/ceiling]` and aligns to its frequency table.
- If `scaling_max_freq` becomes read-only, it retries once after a temporary `chmod 644`; normal writes do not repeatedly change permissions.
- System `cpufreq` cooling, `msm_performance`, and `cpu-cluster` requests are independent and the kernel applies the strictest request. The module does not overwrite them; its request resumes after the system releases its limit.

## Burn-in self-test

- Requires the daemon, an enabled wall, and usable clusters/zones. It runs a fixed 15-second full-load window and can be stopped manually; temperature never stops the load automatically.
- PID is not used during the test: it applies min over the wall and releases it after recovery. If three ramp checks fail while temperature is below the full-frequency threshold, the test wall temporarily drops to 70°C.
- If every governor is `powersave`, it reports a governor lock and does not lower the test wall. Results are `pass`, `warn`, `fail`, `inconclusive`, `incomplete`, or `error`/`cancelled`.
- Results go to `test.json` and live state to `test.status`, including samples and wall/frequency/interruption fields.

## WebUI

- The top status badge controls the wall; manual off and safe-mode off are tracked separately.
- The preflight notice shows the `preflight.json` reason, and a red section lists unknown zones, components, and limiters.
- Cluster cards show current, effective, and requested maximum frequencies. Controls include high-performance mode, PID/linear selection, a 70–105°C wall, and 50–2000ms query rate.
- Fine tuning exposes target and full-frequency temperatures plus restore defaults. Advanced settings adjust P/I/D, target baseline, throttling strength, and ramp time.
- Burn-in supports start/stop, 15-second results, and a copyable report. The chart follows wall, target, gains, strength, and timing.
- CPU zones, thermal components/parameters, and diagnostic data expand on demand. Diagnostics include preflight, state, CPU trips, cooling, cpufreq, properties, load, and recent daemon logs.
- Diagnostic headings follow the detected device family. Light/dark theme is in the top right.

## System limits and conflicts

- The module owns only its max requests. System `cpufreq-cpu*`, `cpu-cluster*`, `msm_performance`, and `perfservice` can impose lower limits.
- When `perfservice` raises `scaling_min_freq`, the kernel clamps max to min; the module does not write that clamped value back.
- It never touches the system 105°C safety wall. Use only one module/app that writes the same `scaling_max_freq` node.

## Installation

1. Install the module in KernelSU/SukiSU and reboot.
2. Open its WebUI from KernelSU/SukiSU.
3. If manual enabling is required, expand diagnostics and send the single copyable report to the developer. After confirming, tap the top status badge, then adjust settings or run the burn-in self-test.

## Files

| File | Description |
|---|---|
| `config` | Wall, target, interval, PID, strength, and ramp parameters |
| `algo` | `pid` or `legacy` |
| `boost` / `wall_off` | High-performance mode / wall-off markers; off reason is recorded separately |
| `ceilings` | Per-cluster maximum request limits |
| `device.info`, `zones.*` | Device and CPU-zone cache |
| `state.json`, `*.log` | State snapshots and daemon/watchdog/burn-in logs |
| `test.json`, `test.status` | Current or previous burn-in results and samples |
| `preflight.json` | Read-only boot preflight snapshot; `preflight-live.json` is for runtime viewing |
| `wall_manual`, `daemon_recent.log`, `startup_loop` | Manual confirmation, boot history, and protection marker |

## Compatibility

Supports OnePlus, OPPO, and realme Snapdragon 8 Gen1 and newer platforms, plus Redmi Note 12 Turbo and other Redmi-family devices, discovering clusters and zones by SoC. Coverage spans Snapdragon 7+ Gen2 through 8 Elite Gen5; see [docs/supported-devices.md](docs/supported-devices.md) for the platform/model table.

Known Xiaomi/Redmi/POCO physical zones and cooling components pass preflight; known devices keep warnings, while unknown zones or CPU limiters enter safe mode. Zones are discovered from `cpufreq/policy*`, `cpu-*`, `cpu_*`, `cpuN*`, `mtktscpu*`, and similar names, with `cpuss/soc/apc` fallback where needed. Real-device validation is mainly OnePlus Ace 6 (SM8750); other platforms use simulated sysfs and source-interface validation.

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

## Uninstall

Run `uninstall.sh` or uninstall from the manager. It stops the watchdog, daemon, self-test, and stress processes, restores every `cpufreq` policy's `scaling_max_freq` to `cpuinfo_max_freq`, restores 0444 permissions, then clears state, logs, tests, boost, wall_off, algorithm, configuration, preflight, and boot-loop records. It also cleans an old 4.0.0 `thermal_wall.ko` and legacy `post-fs-data.sh`, `kernel/`, `web_server.sh`, and similar files.

After the manager writes `disable` / `remove`, the daemon and watchdog stop control, release max requests, and clear temporary test walls immediately. If all governors are `powersave` at uninstall, the uninstall script restores a usable governor and, if needed, the `cpuinfo` min/max range.

## Known limitations

- Real-device validation is mainly Ace 6 / SM8750; other devices may have different sensor names, cooling behavior, or vendor controls.
- Chart prediction is a simplified thermal-model and PID estimate, not a vendor model or exact temperature. Temperature is CPU junction temperature.
- High-performance mode cannot override system cooling/msm_performance or bypass the system safety wall.
