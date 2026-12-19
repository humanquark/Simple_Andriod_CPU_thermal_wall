#!/system/bin/sh
# thermal_lib.sh v0.5.0-pre6 — daemon / ctl / self-test 共用的硬件发现代码
#
# 目标：不再写死 cpu0/cpu6 与两簇。按内核实际暴露的 cpufreq policy 发现
# 1..4 个 CPU 集群（欧加真常见 2/3/4 簇），按实际 thermal_zone 类型发现
# CPU 结温区。无法发现时仍保留旧机型的 cpu-*/cpu0..N 回退。
#
# 依赖：调用前必须设置 SYS（默认 /sys）。调用方负责 PATH。

TW_MAX_CLUSTERS=4

tw_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

tw_norm() {
    OUT_NUM=$1
    while :; do
        _nn=${OUT_NUM#0}
        [ "$_nn" = "$OUT_NUM" ] && break
        OUT_NUM=$_nn
    done
    [ -z "$OUT_NUM" ] && OUT_NUM=0
}

# 将 sysfs 的 cpulist（如 "0 1 2 3"、"0-3,6"）展开成空格分隔的 CPU 列表。
tw_expand_cpulist() {
    local _input=$1 _oldifs _part _tok _a _b _i _out=""
    _oldifs=$IFS
    IFS=','
    for _part in $_input; do
        IFS=' '
        for _tok in $_part; do
            case "$_tok" in
                *-*)
                    _a=${_tok%-*}
                    _b=${_tok#*-}
                    if tw_is_uint "$_a" && tw_is_uint "$_b" && [ "$_a" -le "$_b" ] && [ $(( _b - _a )) -le 255 ]; then
                        _i=$_a
                        while [ "$_i" -le "$_b" ]; do
                            _out="$_out $_i"
                            _i=$(( _i + 1 ))
                        done
                    fi
                    ;;
                *)
                    if tw_is_uint "$_tok"; then _out="$_out $_tok"; fi
                    ;;
            esac
        done
        IFS=','
    done
    IFS=$_oldifs
    if [ -n "$_out" ]; then OUT_CPUS=${_out# }; else OUT_CPUS=""; fi
}

# 毫摄氏度字符串 -> OUT_MC；负温度按向下取整。坏值/未连接传感器返回 1。
tw_to_mc() {
    local sg nu
    OUT_MC=0
    case "$1" in
        ''|-) return 1 ;;
        -*) sg=-1; nu=${1#-} ;;
        *)  sg=1;  nu=$1 ;;
    esac
    case "$nu" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$sg" = -1 ]; then OUT_MC=$(( -nu )); else OUT_MC=$nu; fi
    # 未连接的传感器常报 -273，视为无效
    [ "$OUT_MC" -le -100000 ] && return 1
    return 0
}

# 发现 CPU 集群。输出（每个集群 i，0..CL_COUNT-1）：
#   CL_CPU_i   代表 CPU 号
#   CL_CPUS_i  related_cpus 列表（如 "0 1 2 3 4 5"）
#   CL_NODE_i  cpufreq 节点目录
#   CL_MAX_i   cpuinfo_max_freq（失败时用 scaling_max_freq）
#   CL_MIN_i   cpuinfo_min_freq（失败时用 scaling_min_freq）
#   CL_TBL_i   可用频率表（空格分隔）
tw_discover_clusters() {
    local _pd _rel _cpu _cd _v _n _seen _c _first _tok
    CL_COUNT=0
    _seen=" "

    # 首选现代内核统一的 policy 目录
    for _pd in "$SYS"/devices/system/cpu/cpufreq/policy*; do
        [ -d "$_pd" ] || continue
        _rel=""
        IFS= read -r _rel < "$_pd/related_cpus" 2>/dev/null
        if [ -z "$_rel" ]; then
            IFS= read -r _rel < "$_pd/affected_cpus" 2>/dev/null
        fi
        if [ -n "$_rel" ]; then tw_expand_cpulist "$_rel"; _rel=$OUT_CPUS; fi
        _cpu=""
        for _tok in $_rel; do
            if tw_is_uint "$_tok" && [ -e "$SYS/devices/system/cpu/cpu$_tok/cpufreq/scaling_max_freq" ]; then
                _cpu=$_tok
                break
            fi
        done
        if [ -z "$_cpu" ]; then
            _cpu=${_pd##*/policy}
            tw_is_uint "$_cpu" || continue
        fi
        _cd="$SYS/devices/system/cpu/cpu$_cpu/cpufreq"
        [ -e "$_cd/scaling_max_freq" ] || _cd=$_pd
        [ -e "$_cd/scaling_max_freq" ] || continue
        _n=$CL_COUNT
        [ "$_n" -ge "$TW_MAX_CLUSTERS" ] && break

        _v=""
        IFS= read -r _v < "$_cd/cpuinfo_max_freq" 2>/dev/null
        if ! tw_is_uint "$_v"; then
            IFS= read -r _v < "$_cd/scaling_max_freq" 2>/dev/null
        fi
        tw_is_uint "$_v" || _v=""
        _n=$CL_COUNT
        eval "CL_CPU_$_n=\$_cpu"
        eval "CL_CPUS_$_n=\$_rel"
        eval "CL_NODE_$_n=\$_cd"
        eval "CL_MAX_$_n=\$_v"

        _v=""
        IFS= read -r _v < "$_cd/cpuinfo_min_freq" 2>/dev/null
        if ! tw_is_uint "$_v"; then
            IFS= read -r _v < "$_cd/scaling_min_freq" 2>/dev/null
        fi
        tw_is_uint "$_v" || _v=""
        eval "CL_MIN_$_n=\$_v"

        _v=""
        IFS= read -r _v < "$_cd/scaling_available_frequencies" 2>/dev/null
        if [ -z "$_v" ] && [ "$_cd" != "$_pd" ]; then
            IFS= read -r _v < "$_pd/scaling_available_frequencies" 2>/dev/null
        fi
        if [ -z "$_v" ] && [ -r "$_cd/stats/time_in_state" ]; then
            while read -r _c _tok; do
                tw_is_uint "$_c" || continue
                _v="$_v $_c"
            done < "$_cd/stats/time_in_state"
        fi
        eval "CL_TBL_$_n=\$_v"
        CL_COUNT=$(( CL_COUNT + 1 ))
    done

    # 老内核没有 cpufreq/policy* 时，按 cpuN/cpufreq 去重发现
    if [ "$CL_COUNT" -eq 0 ]; then
        for _cd in "$SYS"/devices/system/cpu/cpu*/cpufreq; do
            [ -d "$_cd" ] || continue
            _rel=""
            IFS= read -r _rel < "$_cd/related_cpus" 2>/dev/null
            if [ -z "$_rel" ]; then
                IFS= read -r _rel < "$_cd/affected_cpus" 2>/dev/null
            fi
            if [ -n "$_rel" ]; then tw_expand_cpulist "$_rel"; _rel=$OUT_CPUS; fi
            _first=""
            for _tok in $_rel; do
                if tw_is_uint "$_tok" && [ -e "$SYS/devices/system/cpu/cpu$_tok/cpufreq/scaling_max_freq" ]; then
                    _first=$_tok
                    break
                fi
            done
            if [ -z "$_first" ]; then
                _first=${_cd%/cpufreq}
                _first=${_first##*/cpu}
            fi
            tw_is_uint "$_first" || continue
            case "$_seen" in
                *" $_first "*) continue ;;
            esac
            _seen="$_seen$_first "
            _n=$CL_COUNT
            [ "$_n" -ge "$TW_MAX_CLUSTERS" ] && break

            _v=""
            IFS= read -r _v < "$_cd/cpuinfo_max_freq" 2>/dev/null
            if ! tw_is_uint "$_v"; then
                IFS= read -r _v < "$_cd/scaling_max_freq" 2>/dev/null
            fi
            tw_is_uint "$_v" || _v=""
            eval "CL_CPU_$_n=\$_first"
            eval "CL_CPUS_$_n=\$_rel"
            eval "CL_NODE_$_n=\$_cd"
            eval "CL_MAX_$_n=\$_v"

            _v=""
            IFS= read -r _v < "$_cd/cpuinfo_min_freq" 2>/dev/null
            if ! tw_is_uint "$_v"; then
                IFS= read -r _v < "$_cd/scaling_min_freq" 2>/dev/null
            fi
            tw_is_uint "$_v" || _v=""
            eval "CL_MIN_$_n=\$_v"

            _v=""
            IFS= read -r _v < "$_cd/scaling_available_frequencies" 2>/dev/null
            if [ -z "$_v" ] && [ -r "$_cd/stats/time_in_state" ]; then
                while read -r _c _tok; do
                    tw_is_uint "$_c" || continue
                    _v="$_v $_c"
                done < "$_cd/stats/time_in_state"
            fi
            eval "CL_TBL_$_n=\$_v"
            CL_COUNT=$(( CL_COUNT + 1 ))
        done
    fi
}

# 去掉发现失败（节点不存在/没有有效最大频率）的集群，并压缩索引。
tw_validate_clusters() {
    local _i=0 _n=0 _max _min _node _cpu _cpus _tbl
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_max=\$CL_MAX_$_i"
        eval "_min=\$CL_MIN_$_i"
        eval "_node=\$CL_NODE_$_i"
        eval "_cpu=\$CL_CPU_$_i"
        eval "_cpus=\$CL_CPUS_$_i"
        eval "_tbl=\$CL_TBL_$_i"
        if tw_is_uint "$_max" && [ "$_max" -gt 0 ] && [ -e "$_node/scaling_max_freq" ]; then
            tw_is_uint "$_min" || _min=0
            [ "$_min" -gt "$_max" ] && _min=$_max
            eval "CL_CPU_$_n=\$_cpu"
            eval "CL_CPUS_$_n=\$_cpus"
            eval "CL_NODE_$_n=\$_node"
            eval "CL_MAX_$_n=\$_max"
            eval "CL_MIN_$_n=\$_min"
            eval "CL_TBL_$_n=\$_tbl"
            _n=$(( _n + 1 ))
        fi
        _i=$(( _i + 1 ))
    done
    CL_COUNT=$_n
}

# 读取 ceilings 文件：支持 v0.4.2 的 SILVER_CEIL/PRIME_CEIL 和新的 CLUSTERn_CEIL。
# 输出 CL_CEIL_i（配置值，未升级覆盖；缺失/非法/越界时取集群最大值）。
tw_load_ceilings() {
    local _file=$1 _k _v _c0 _c1 _c2 _c3 _i _max _cfg _x
    _c0=""; _c1=""; _c2=""; _c3=""
    if [ -f "$_file" ]; then
        while IFS='=' read -r _k _v; do
            case "$_k" in
                SILVER_CEIL|CLUSTER0_CEIL) tw_is_uint "$_v" && { tw_norm "$_v"; _c0=$OUT_NUM; } ;;
                PRIME_CEIL|CLUSTER1_CEIL)  tw_is_uint "$_v" && { tw_norm "$_v"; _c1=$OUT_NUM; } ;;
                CLUSTER2_CEIL)             tw_is_uint "$_v" && { tw_norm "$_v"; _c2=$OUT_NUM; } ;;
                CLUSTER3_CEIL)             tw_is_uint "$_v" && { tw_norm "$_v"; _c3=$OUT_NUM; } ;;
            esac
        done < "$_file"
    fi
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_cfg=\$_c$_i"
        eval "_max=\$CL_MAX_$_i"
        tw_is_uint "$_max" || _max=0
        if ! tw_is_uint "$_cfg" || [ "$_cfg" -le 0 ]; then _cfg=$_max; fi
        if [ "$_max" -gt 0 ] && [ "$_cfg" -gt "$_max" ]; then _cfg=$_max; fi
        eval "_x=\$CL_MIN_$_i"
        tw_is_uint "$_x" || _x=0
        if [ "$_cfg" -lt "$_x" ]; then _cfg=$_x; fi
        eval "CL_CEIL_$_i=\$_cfg"
        _i=$(( _i + 1 ))
    done
}

# 首次生成 ceilings（尽量保留旧文件格式的前两个键，便于回退 v0.4.2）
tw_write_default_ceilings() {
    local _file=$1 _i _k; local _vals=""
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_k=\$CL_MAX_$_i"
        tw_is_uint "$_k" || _k=0
        if [ "$_i" -eq 0 ]; then _vals="${_vals}SILVER_CEIL=$_k\n"
        elif [ "$_i" -eq 1 ]; then _vals="${_vals}PRIME_CEIL=$_k\n"
        else _vals="${_vals}CLUSTER${_i}_CEIL=$_k\n"
        fi
        _i=$(( _i + 1 ))
    done
    printf "$_vals" > "$_file.tmp" 2>/dev/null && mv -f "$_file.tmp" "$_file" 2>/dev/null
}

# 发现 CPU 温度区。存完整 temp 路径到 CPU_ZONES，并设置 CPU_ZONE_KIND。
tw_scan_cpu_zones() {
    local _z _ty _list="" _phys_list="" _vendor_list=""
    for _z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$_z" ] || continue
        _ty=""
        IFS= read -r _ty < "$_z/type" 2>/dev/null
        case "$_ty" in
            # 明确不是 CPU 结温
            cpuss*|gpu*|GPU*|*gpu*|*volt*|*pmic*|*battery*|*vbat*|*charg*|*usb*|*wifi*|*modem*)
                continue
                ;;
            cpu_therm*|cpu-therm*)
                _vendor_list="$_vendor_list $_z/temp"
                ;;
            cpu-*|cpu_*|cpu[0-9]*|cpu|CPU)
                # 带数字的 cpu 温区视作物理/簇温区；cpu_therm、虚拟温区
                # 单独收集，用于没有明确物理温区时的兼容回退/诊断。
                _phys_list="$_phys_list $_z/temp"
                ;;
            mtktscpu*|*cpu*)
                # 小米/红米常见 cpu_therm 是虚拟/厂商加权温区；在没有明确
                # 物理 CPU 温区时才允许作为 vendor 回退。
                case "$_ty" in
                    *cpu_therm*|*cpu-therm*|*cpu_therm_*|*cpu-therm-*)
                        _vendor_list="$_vendor_list $_z/temp"
                        ;;
                    *virtual*|*vts*|*therm*)
                        _vendor_list="$_vendor_list $_z/temp"
                        ;;
                    *)
                        _list="$_list $_z/temp"
                        ;;
                esac
                ;;
        esac
    done
    if [ -n "$_phys_list" ]; then
        _list=$_phys_list
        CPU_ZONE_KIND="cpu"
    elif [ -n "$_vendor_list" ]; then
        _list="$_vendor_list"
        CPU_ZONE_KIND="vendor"
    fi
    if [ -z "$_list" ]; then
        # 部分 MTK/欧加老机型只暴露 SoC 级传感器；没有 CPU 专用区时回退，
        # 并由 UI 显式标出 sensor_kind=fallback，避免把 SoC 温度误认为结温。
        for _z in "$SYS"/class/thermal/thermal_zone*; do
            [ -d "$_z" ] || continue
            _ty=""
            IFS= read -r _ty < "$_z/type" 2>/dev/null
            case "$_ty" in
                cpuss*|soc*|apc*|tscpu*) _list="$_list $_z/temp" ;;
            esac
        done
        if [ -n "$_list" ]; then CPU_ZONE_KIND="fallback"; else CPU_ZONE_KIND="none"; fi
    else
        [ -n "$CPU_ZONE_KIND" ] || CPU_ZONE_KIND="cpu"
    fi
    CPU_ZONES=$_list
}

# 读取所有已发现 CPU 区，输出最高结温（毫摄氏度）OUT_MC 与整数 OUT_C。
tw_read_cpu_temp() {
    local _f _t _best=""
    for _f in $CPU_ZONES; do
        _t=""
        IFS= read -r _t < "$_f" 2>/dev/null
        tw_to_mc "$_t" || continue
        if [ -z "$_best" ] || [ "$OUT_MC" -gt "$_best" ]; then
            _best=$OUT_MC
        fi
    done
    [ -n "$_best" ] || return 1
    OUT_MC=$_best
    OUT_C=$(( _best / 1000 ))
    return 0
}

# 读取所有已发现 CPU 温区的最低 trip 温度（整数℃）到 OUT_TRIP_C。
# 这代表内核/系统自己开始参与降频的最早阈值；没有 trip 时 OUT_TRIP_C=0。
tw_read_kernel_trip_c() {
    local _f _z _tf _v _best="" _c
    OUT_TRIP_C=0
    for _f in $CPU_ZONES; do
        _z=${_f%/temp}
        for _tf in "$_z"/trip_point_*_temp; do
            [ -f "$_tf" ] || continue
            _v=""
            IFS= read -r _v < "$_tf" 2>/dev/null
            tw_to_mc "$_v" || continue
            _c=$(( OUT_MC / 1000 ))
            [ "$_c" -gt 0 ] || continue
            [ "$_c" -le 200 ] || continue
            if [ -z "$_best" ] || [ "$_c" -lt "$_best" ]; then
                _best=$_c
            fi
        done
    done
    if [ -n "$_best" ]; then
        OUT_TRIP_C=$_best
        return 0
    fi
    return 1
}
