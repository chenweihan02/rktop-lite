#!/usr/bin/env bash
set -u

VERSION="0.1.0"
INTERVAL="1"
MODE="top"
NO_COLOR="${NO_COLOR:-0}"
AUTO_SUDO="${AUTO_SUDO:-1}"
NEED_ROOT=0
LOG_FILE=""
LOG_HEADER=1
COMMAND=()
BOOST_ACTION="status"
BOOST_STATE_FILE="${RKTOP_BOOST_STATE_FILE:-/tmp/rktop-lite-boost.state}"

NPU_LOAD_FILE="/sys/kernel/debug/rknpu/load"
NPU_FREQ_FILE="/sys/class/devfreq/fdab0000.npu/cur_freq"
GPU_LOAD_FILE="/sys/class/devfreq/fb000000.gpu/load"
GPU_FREQ_FILE="/sys/class/devfreq/fb000000.gpu/cur_freq"
GPU_MALI_UTIL_FILE="/sys/kernel/debug/mali0/dvfs_utilization"
RGA_LOAD_FILE="/sys/kernel/debug/rkrga/load"
CLK_SUMMARY_FILE="/sys/kernel/debug/clk/clk_summary"
PROC_STAT_FILE="/proc/stat"
CPU_FREQ_BASE="/sys/devices/system/cpu"
THERMAL_BASE="/sys/class/thermal"

CPU_FIRST_RUN=1
DISK_FIRST_RUN=1
declare -a CPU_PREV_TOTAL
declare -a CPU_PREV_IDLE
declare -a CPU_LOADS
declare -a CPU_FREQS
CPU_CORE_COUNT=0
DISK_PREV_READ_SECTORS=0
DISK_PREV_WRITE_SECTORS=0
DISK_PREV_TIME=0

usage() {
    cat <<'EOF'
rktop-lite: lightweight Rockchip RK3588/RK3588S monitor

Usage:
  rktop-lite.sh [top] [-n SEC]
  rktop-lite.sh once
  rktop-lite.sh watch [-n SEC]
  rktop-lite.sh json
  rktop-lite.sh log [-n SEC] [-o FILE] [-- command args...]
  rktop-lite.sh boost [status|on|off]
  rktop-lite.sh check

Modes:
  top      Clear-screen terminal dashboard, default.
  once     Print one compact human-readable snapshot.
  watch    Print one compact line every interval.
  json     Print one JSON snapshot.
  log      Append CSV snapshots until Ctrl+C, or until command exits.
  boost    Show/set/restore CPU/GPU/NPU performance mode.
  check    Show detected kernel interface paths.

Options:
  -n SEC, --interval SEC   Refresh interval, default 1.
  -o FILE, --output FILE    CSV output path for log mode.
  --no-header              Do not write CSV header in log mode.
  --no-color               Disable ANSI color.
  --no-sudo                Do not re-run through sudo automatically.
  -h, --help               Show this help.

Examples:
  sudo ./rktop-lite.sh top
  sudo ./rktop-lite.sh log -n 1 -o perf.csv
  sudo ./rktop-lite.sh log -n 0.5 -o perf.csv -- python3 bench.py
  sudo ./rktop-lite.sh boost status
  sudo ./rktop-lite.sh boost on
  sudo ./rktop-lite.sh boost off
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            top|once|watch|json|check)
                MODE="$1"
                shift
                ;;
            log)
                MODE="$1"
                shift
                ;;
            boost)
                MODE="$1"
                if [[ $# -ge 2 && "$2" != -* && "$2" != "--" ]]; then
                    BOOST_ACTION="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            -n|--interval)
                if [[ $# -lt 2 ]]; then
                    echo "Missing value for $1" >&2
                    exit 2
                fi
                INTERVAL="${2:-}"
                shift 2
                ;;
            -o|--output)
                if [[ $# -lt 2 ]]; then
                    echo "Missing value for $1" >&2
                    exit 2
                fi
                LOG_FILE="${2:-}"
                shift 2
                ;;
            --no-header)
                LOG_HEADER=0
                shift
                ;;
            --no-color)
                NO_COLOR=1
                shift
                ;;
            --no-sudo)
                AUTO_SUDO=0
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --version)
                echo "rktop-lite $VERSION"
                exit 0
                ;;
            --)
                shift
                COMMAND=("$@")
                break
                ;;
            *)
                echo "Unknown argument: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
    done

    if ! [[ "$INTERVAL" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        echo "Invalid interval: $INTERVAL" >&2
        exit 2
    fi

    if [[ ${#COMMAND[@]} -gt 0 && "$MODE" != "log" ]]; then
        echo "Command wrapping is only supported in log mode." >&2
        exit 2
    fi

    if [[ "$MODE" == "boost" ]] && ! [[ "$BOOST_ACTION" =~ ^(status|on|off)$ ]]; then
        echo "Invalid boost action: $BOOST_ACTION" >&2
        exit 2
    fi
}

is_root() {
    [[ "$(id -u)" -eq 0 ]]
}

read_trim() {
    local path="$1"
    [[ -r "$path" ]] && tr -d '\n' < "$path" 2>/dev/null || true
}

hz_to_ghz() {
    awk -v hz="${1:-0}" 'BEGIN { if (hz > 0) printf "%.2f", hz / 1000000000; else printf "N/A" }'
}

maybe_reexec_sudo() {
    if is_root || [[ "$AUTO_SUDO" != "1" || "$MODE" == "check" ]]; then
        return
    fi

    if [[ "$MODE" == "boost" ]]; then
        if command -v sudo >/dev/null 2>&1; then
            echo "Need root to change performance governors. Re-running with sudo..."
            exec sudo -E bash "${BASH_SOURCE[0]}" "$@"
        fi
        return
    fi

    local path
    for path in "$NPU_LOAD_FILE" "$RGA_LOAD_FILE" "$CLK_SUMMARY_FILE" "$GPU_MALI_UTIL_FILE"; do
        if [[ -e "$path" && ! -r "$path" ]]; then
            if command -v sudo >/dev/null 2>&1; then
                echo "Need root to read Rockchip debugfs files. Re-running with sudo..."
                exec sudo -E bash "${BASH_SOURCE[0]}" "$@"
            fi
            break
        fi
    done
}

khz_to_ghz() {
    awk -v khz="${1:-0}" 'BEGIN { if (khz > 0) printf "%.3f", khz / 1000000; else printf "N/A" }'
}

json_escape() {
    local s="${1//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/ }"
    printf '%s' "$s"
}

color() {
    local code="$1"
    if [[ "$NO_COLOR" == "1" ]]; then
        return
    fi
    printf '\033[%sm' "$code"
}

bar() {
    local pct="${1:-0}"
    local width="${2:-24}"
    [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100

    local filled=$((pct * width / 100))
    if (( pct > 0 && filled == 0 )); then
        filled=1
    fi
    local empty=$((width - filled))
    local color_code=32
    (( pct > 80 )) && color_code=31
    (( pct > 50 && pct <= 80 )) && color_code=33

    color 36
    printf '['
    color "$color_code"
    printf '%*s' "$filled" '' | tr ' ' '|'
    printf '%*s' "$empty" ''
    color 36
    printf ']'
    color 0
}

query_cpu() {
    CPU_CORE_COUNT=0
    local idx=0
    local line

    while read -r line; do
        [[ "$line" =~ ^cpu[0-9]+[[:space:]] ]] || continue

        local cpu user nice system idle iowait irq softirq steal rest
        read -r cpu user nice system idle iowait irq softirq steal rest <<< "$line"

        local total=$((user + nice + system + idle + iowait + irq + softirq + steal))
        local idle_all=$((idle + iowait))

        if [[ "$CPU_FIRST_RUN" == "1" ]]; then
            CPU_LOADS[$idx]=0
        else
            local prev_total=${CPU_PREV_TOTAL[$idx]:-$total}
            local prev_idle=${CPU_PREV_IDLE[$idx]:-$idle_all}
            local diff_total=$((total - prev_total))
            local diff_idle=$((idle_all - prev_idle))
            if (( diff_total > 0 )); then
                CPU_LOADS[$idx]=$(((diff_total - diff_idle) * 100 / diff_total))
            else
                CPU_LOADS[$idx]=0
            fi
        fi

        CPU_PREV_TOTAL[$idx]=$total
        CPU_PREV_IDLE[$idx]=$idle_all

        local freq_file="$CPU_FREQ_BASE/cpu${idx}/cpufreq/scaling_cur_freq"
        if [[ -r "$freq_file" ]]; then
            CPU_FREQS[$idx]=$(khz_to_ghz "$(cat "$freq_file" 2>/dev/null)")
        else
            CPU_FREQS[$idx]="N/A"
        fi

        idx=$((idx + 1))
    done < "$PROC_STAT_FILE"

    CPU_CORE_COUNT=$idx
    CPU_FIRST_RUN=0
}

avg_cpu_load() {
    if (( CPU_CORE_COUNT == 0 )); then
        echo 0
        return
    fi
    local sum=0
    local i
    for ((i=0; i<CPU_CORE_COUNT; i++)); do
        sum=$((sum + ${CPU_LOADS[$i]:-0}))
    done
    echo $((sum / CPU_CORE_COUNT))
}

query_memory() {
    local values
    values=$(awk '
        /^MemTotal:/ { mt=$2 }
        /^MemAvailable:/ { ma=$2 }
        /^SwapTotal:/ { st=$2 }
        /^SwapFree:/ { sf=$2 }
        END {
            if (mt <= 0) {
                printf "0 0 0 0 0 0 0"
                exit
            }
            mu = mt - ma
            mp = mu * 100 / mt
            su = st - sf
            sp = st > 0 ? su * 100 / st : 0
            printf "%.0f %.0f %.0f %.0f %.0f %.0f %.0f", mt/1024, mu/1024, ma/1024, mp, st/1024, su/1024, sp
        }
    ' /proc/meminfo 2>/dev/null)

    read -r MEM_TOTAL_MB MEM_USED_MB MEM_AVAILABLE_MB MEM_USED_PCT SWAP_TOTAL_MB SWAP_USED_MB SWAP_USED_PCT <<< "${values:-0 0 0 0 0 0 0}"
}

query_governors() {
    CPU_GOVERNOR=$(
        for f in "$CPU_FREQ_BASE"/cpu*/cpufreq/scaling_governor; do
            [[ -r "$f" ]] && cat "$f" 2>/dev/null
        done | sort -u | paste -sd '/' -
    )
    [[ -n "$CPU_GOVERNOR" ]] || CPU_GOVERNOR="N/A"

    GPU_GOVERNOR=$(read_trim "/sys/class/devfreq/fb000000.gpu/governor")
    [[ -n "$GPU_GOVERNOR" ]] || GPU_GOVERNOR="N/A"

    NPU_GOVERNOR=$(read_trim "/sys/class/devfreq/fdab0000.npu/governor")
    [[ -n "$NPU_GOVERNOR" ]] || NPU_GOVERNOR="N/A"
}

basename_device() {
    local source="$1"
    source="${source#/dev/}"
    printf '%s' "$source"
}

query_disk_space() {
    local line total used pct mount
    line=$(df -P -B1 / 2>/dev/null | awk 'NR==2 {print $1, $2, $3, $5, $6}')
    if [[ -z "$line" ]]; then
        DISK_SOURCE="N/A"
        DISK_DEV=""
        DISK_TOTAL_GB="N/A"
        DISK_USED_GB="N/A"
        DISK_USED_PCT=0
        return
    fi

    read -r DISK_SOURCE total used pct mount <<< "$line"
    DISK_DEV=$(basename_device "$DISK_SOURCE")
    DISK_TOTAL_GB=$(awk -v b="$total" 'BEGIN { printf "%.1f", b / 1073741824 }')
    DISK_USED_GB=$(awk -v b="$used" 'BEGIN { printf "%.1f", b / 1073741824 }')
    DISK_USED_PCT="${pct%\%}"
    [[ "$DISK_USED_PCT" =~ ^[0-9]+$ ]] || DISK_USED_PCT=0
}

diskstats_for_device() {
    local dev="$1"
    [[ -n "$dev" ]] || return
    awk -v dev="$dev" '$3 == dev { print $6, $10; exit }' /proc/diskstats 2>/dev/null
}

query_disk_io() {
    DISK_READ_MBPS="0.00"
    DISK_WRITE_MBPS="0.00"

    local stats read_sectors write_sectors
    stats=$(diskstats_for_device "$DISK_DEV")
    if [[ -z "$stats" ]]; then
        return
    fi

    read -r read_sectors write_sectors <<< "$stats"
    [[ "$read_sectors" =~ ^[0-9]+$ && "$write_sectors" =~ ^[0-9]+$ ]] || return

    local now
    now="${EPOCHREALTIME:-$(date +%s)}"

    if [[ "$DISK_FIRST_RUN" == "1" ]]; then
        DISK_PREV_READ_SECTORS="$read_sectors"
        DISK_PREV_WRITE_SECTORS="$write_sectors"
        DISK_PREV_TIME="$now"
        DISK_FIRST_RUN=0
        return
    fi

    local dt
    dt=$(awk -v now="$now" -v prev="$DISK_PREV_TIME" 'BEGIN { print now - prev }')
    DISK_READ_MBPS=$(awk -v cur="$read_sectors" -v prev="$DISK_PREV_READ_SECTORS" -v dt="$dt" 'BEGIN { if (dt > 0) printf "%.2f", (cur - prev) * 512 / 1048576 / dt; else printf "0.00" }')
    DISK_WRITE_MBPS=$(awk -v cur="$write_sectors" -v prev="$DISK_PREV_WRITE_SECTORS" -v dt="$dt" 'BEGIN { if (dt > 0) printf "%.2f", (cur - prev) * 512 / 1048576 / dt; else printf "0.00" }')

    DISK_PREV_READ_SECTORS="$read_sectors"
    DISK_PREV_WRITE_SECTORS="$write_sectors"
    DISK_PREV_TIME="$now"
}

query_gpu() {
    GPU_LOAD=0
    GPU_FREQ="N/A"

    if [[ -r "$GPU_LOAD_FILE" ]]; then
        local content load freq
        content=$(cat "$GPU_LOAD_FILE" 2>/dev/null)
        load="${content%@*}"
        freq="${content#*@}"
        freq="${freq%Hz}"
        [[ "$load" =~ ^[0-9]+$ ]] && GPU_LOAD="$load"
        GPU_FREQ=$(hz_to_ghz "$freq")
        return
    fi

    if [[ -r "$GPU_MALI_UTIL_FILE" ]]; then
        local busy idle
        busy=$(awk '{for (i=1;i<=NF;i++) if ($i=="busy_time:") print $(i+1)}' "$GPU_MALI_UTIL_FILE" 2>/dev/null)
        idle=$(awk '{for (i=1;i<=NF;i++) if ($i=="idle_time:") print $(i+1)}' "$GPU_MALI_UTIL_FILE" 2>/dev/null)
        if [[ "$busy" =~ ^[0-9]+$ && "$idle" =~ ^[0-9]+$ ]]; then
            local total=$((busy + idle))
            if (( total > 0 )); then
                GPU_LOAD=$((busy * 100 / total))
            fi
        fi
        if [[ -r "$GPU_FREQ_FILE" ]]; then
            GPU_FREQ=$(hz_to_ghz "$(cat "$GPU_FREQ_FILE" 2>/dev/null)")
        fi
    fi
}

query_npu() {
    NPU_FREQ="N/A"
    NPU_LOADS=()

    if [[ -r "$NPU_LOAD_FILE" ]]; then
        mapfile -t NPU_LOADS < <(
            grep -oE 'Core[0-9]+:[[:space:]]*[0-9]+%' "$NPU_LOAD_FILE" 2>/dev/null |
                awk -F: '{gsub(/[^0-9]/, "", $2); print $2}'
        )
    fi

    if [[ ${#NPU_LOADS[@]} -eq 0 ]]; then
        NPU_LOADS=(0 0 0)
    fi

    if [[ -r "$NPU_FREQ_FILE" ]]; then
        NPU_FREQ=$(hz_to_ghz "$(cat "$NPU_FREQ_FILE" 2>/dev/null)")
    fi
}

query_rga() {
    RGA_NAMES=()
    RGA_LOADS=()
    RGA_FREQS=()

    if [[ -r "$RGA_LOAD_FILE" ]]; then
        local current_name=""
        local line
        while IFS= read -r line; do
            if [[ "$line" =~ scheduler\[([0-9]+)\]:[[:space:]]*([^[:space:]]+) ]]; then
                current_name="${BASH_REMATCH[2]}_${BASH_REMATCH[1]}"
            elif [[ "$line" =~ load[[:space:]]*=[[:space:]]*([0-9]+)% && -n "$current_name" ]]; then
                RGA_NAMES+=("$current_name")
                RGA_LOADS+=("${BASH_REMATCH[1]}")
                current_name=""
            fi
        done < "$RGA_LOAD_FILE"
    fi

    if [[ ${#RGA_NAMES[@]} -eq 0 ]]; then
        RGA_NAMES=("rga3_0" "rga3_1" "rga2_2")
        RGA_LOADS=(0 0 0)
    fi

    local clk_data=""
    [[ -r "$CLK_SUMMARY_FILE" ]] && clk_data=$(grep 'rga' "$CLK_SUMMARY_FILE" 2>/dev/null || true)

    local i name freq
    for ((i=0; i<${#RGA_NAMES[@]}; i++)); do
        name="${RGA_NAMES[$i]}"
        freq=""
        case "$name" in
            rga3_0) freq=$(awk '$1 == "clk_rga3_0_core" {print $5; exit}' <<< "$clk_data") ;;
            rga3_1) freq=$(awk '$1 == "clk_rga3_1_core" {print $5; exit}' <<< "$clk_data") ;;
            rga2_2|rga2) freq=$(awk '$1 == "clk_rga2_core" {print $5; exit}' <<< "$clk_data") ;;
        esac
        RGA_FREQS[$i]=$(hz_to_ghz "${freq:-0}")
    done
}

normalize_thermal_name() {
    local name="$1"
    name="${name//-/_}"
    name="${name%_thermal}"
    printf '%s' "$name"
}

thermal_value_by_name() {
    local wanted="$1"
    local wanted_norm
    wanted_norm=$(normalize_thermal_name "$wanted")
    local zone type type_norm raw
    for zone in "$THERMAL_BASE"/thermal_zone*; do
        [[ -d "$zone" && -r "$zone/type" && -r "$zone/temp" ]] || continue
        type=$(cat "$zone/type" 2>/dev/null)
        type_norm=$(normalize_thermal_name "$type")
        if [[ "$type_norm" == "$wanted_norm" ]]; then
            raw=$(cat "$zone/temp" 2>/dev/null)
            awk -v t="$raw" 'BEGIN { if (t != "") printf "%.1f", t / 1000; else printf "N/A" }'
            return
        fi
    done
    echo "N/A"
}

query_temps() {
    TEMP_SOC=$(thermal_value_by_name "soc")
    TEMP_GPU=$(thermal_value_by_name "gpu")
    TEMP_NPU=$(thermal_value_by_name "npu")
    TEMP_LITTLE=$(thermal_value_by_name "littlecore")
    TEMP_BIG0=$(thermal_value_by_name "bigcore0")
    TEMP_BIG1=$(thermal_value_by_name "bigcore1")
}

sample_all() {
    if [[ "$CPU_FIRST_RUN" == "1" ]]; then
        query_cpu
        query_disk_space
        query_disk_io
        sleep 0.2
    fi
    query_cpu
    query_memory
    query_governors
    query_disk_space
    query_disk_io
    query_gpu
    query_npu
    query_rga
    query_temps
}

compact_line() {
    local cpu
    cpu=$(avg_cpu_load)
    printf '%s CPU %s%% | RAM %s%% %s/%sMB | DISK %s%% r=%s w=%sMB/s | GPU %s%%@%sGHz | NPU [' \
        "$(date '+%H:%M:%S')" "$cpu" "$MEM_USED_PCT" "$MEM_USED_MB" "$MEM_TOTAL_MB" \
        "$DISK_USED_PCT" "$DISK_READ_MBPS" "$DISK_WRITE_MBPS" "$GPU_LOAD" "$GPU_FREQ"
    local i
    for ((i=0; i<${#NPU_LOADS[@]}; i++)); do
        [[ $i -gt 0 ]] && printf ','
        printf '%s' "${NPU_LOADS[$i]}"
    done
    printf ']@%sGHz | RGA ' "$NPU_FREQ"
    for ((i=0; i<${#RGA_NAMES[@]}; i++)); do
        [[ $i -gt 0 ]] && printf ' '
        printf '%s=%s%%' "${RGA_NAMES[$i]}" "${RGA_LOADS[$i]}"
    done
    printf ' | TEMP soc=%sC gpu=%sC npu=%sC | GOV cpu=%s gpu=%s npu=%s\n' \
        "$TEMP_SOC" "$TEMP_GPU" "$TEMP_NPU" "$CPU_GOVERNOR" "$GPU_GOVERNOR" "$NPU_GOVERNOR"
}

json_output() {
    local i
    printf '{'
    printf '"time":"%s",' "$(date -Iseconds)"
    printf '"cpu":{"avg_load":%s,"cores":[' "$(avg_cpu_load)"
    for ((i=0; i<CPU_CORE_COUNT; i++)); do
        [[ $i -gt 0 ]] && printf ','
        printf '{"id":%s,"load":%s,"freq_ghz":"%s"}' "$i" "${CPU_LOADS[$i]:-0}" "$(json_escape "${CPU_FREQS[$i]:-N/A}")"
    done
    printf ']},'
    printf '"memory":{"used_pct":%s,"used_mb":%s,"available_mb":%s,"total_mb":%s,"swap_used_pct":%s,"swap_used_mb":%s,"swap_total_mb":%s},' \
        "$MEM_USED_PCT" "$MEM_USED_MB" "$MEM_AVAILABLE_MB" "$MEM_TOTAL_MB" "$SWAP_USED_PCT" "$SWAP_USED_MB" "$SWAP_TOTAL_MB"
    printf '"governor":{"cpu":"%s","gpu":"%s","npu":"%s"},' \
        "$(json_escape "$CPU_GOVERNOR")" "$(json_escape "$GPU_GOVERNOR")" "$(json_escape "$NPU_GOVERNOR")"
    printf '"disk":{"source":"%s","mount":"/","used_pct":%s,"used_gb":"%s","total_gb":"%s","read_mbps":"%s","write_mbps":"%s"},' \
        "$(json_escape "$DISK_SOURCE")" "$DISK_USED_PCT" "$(json_escape "$DISK_USED_GB")" "$(json_escape "$DISK_TOTAL_GB")" \
        "$(json_escape "$DISK_READ_MBPS")" "$(json_escape "$DISK_WRITE_MBPS")"
    printf '"gpu":{"load":%s,"freq_ghz":"%s","temp_c":"%s"},' "$GPU_LOAD" "$(json_escape "$GPU_FREQ")" "$(json_escape "$TEMP_GPU")"
    printf '"npu":{"freq_ghz":"%s","temp_c":"%s","cores":[' "$(json_escape "$NPU_FREQ")" "$(json_escape "$TEMP_NPU")"
    for ((i=0; i<${#NPU_LOADS[@]}; i++)); do
        [[ $i -gt 0 ]] && printf ','
        printf '{"id":%s,"load":%s}' "$i" "${NPU_LOADS[$i]}"
    done
    printf ']},'
    printf '"rga":['
    for ((i=0; i<${#RGA_NAMES[@]}; i++)); do
        [[ $i -gt 0 ]] && printf ','
        printf '{"name":"%s","load":%s,"freq_ghz":"%s"}' "$(json_escape "${RGA_NAMES[$i]}")" "${RGA_LOADS[$i]}" "$(json_escape "${RGA_FREQS[$i]:-N/A}")"
    done
    printf '],'
    printf '"thermal":{"soc":"%s","littlecore":"%s","bigcore0":"%s","bigcore1":"%s"}' \
        "$(json_escape "$TEMP_SOC")" "$(json_escape "$TEMP_LITTLE")" "$(json_escape "$TEMP_BIG0")" "$(json_escape "$TEMP_BIG1")"
    printf '}\n'
}

check_paths() {
    local paths=(
        "$PROC_STAT_FILE"
        "/proc/meminfo"
        "/proc/diskstats"
        "$NPU_LOAD_FILE"
        "$NPU_FREQ_FILE"
        "$GPU_LOAD_FILE"
        "$GPU_FREQ_FILE"
        "$GPU_MALI_UTIL_FILE"
        "$RGA_LOAD_FILE"
        "$CLK_SUMMARY_FILE"
        "$THERMAL_BASE"
    )

    local path
    for path in "${paths[@]}"; do
        if [[ "$path" == /sys/kernel/debug/* && ! is_root ]]; then
            printf '[SUDO] %s\n' "$path"
            NEED_ROOT=1
            continue
        fi

        if [[ -e "$path" ]]; then
            if [[ -r "$path" ]]; then
                printf '[OK]   %s\n' "$path"
            else
                printf '[NO R] %s\n' "$path"
                NEED_ROOT=1
            fi
        else
            printf '[MISS] %s\n' "$path"
        fi
    done

    if [[ "$NEED_ROOT" == "1" && ! is_root ]]; then
        echo
        echo "Some Rockchip debugfs files need root. Try: sudo $0 check"
    fi
}

write_sysfs() {
    local path="$1"
    local value="$2"
    if [[ -e "$path" ]]; then
        printf '%s\n' "$value" > "$path" 2>/dev/null || echo "WARN: failed to write $path" >&2
    fi
}

save_state_value() {
    local path="$1"
    [[ -e "$path" ]] || return
    printf '%s=%s\n' "$path" "$(read_trim "$path")" >> "$BOOST_STATE_FILE"
}

save_boost_state() {
    : > "$BOOST_STATE_FILE"

    local dir
    for dir in "$CPU_FREQ_BASE"/cpu*/cpufreq; do
        [[ -d "$dir" ]] || continue
        save_state_value "$dir/scaling_governor"
        save_state_value "$dir/scaling_min_freq"
    done

    save_state_value "/sys/class/devfreq/fb000000.gpu/governor"
    save_state_value "/sys/class/devfreq/fb000000.gpu/min_freq"
    save_state_value "/sys/class/devfreq/fdab0000.npu/governor"
    save_state_value "/sys/class/devfreq/fdab0000.npu/min_freq"
}

governor_available() {
    local available_file="$1"
    local governor="$2"
    [[ -r "$available_file" ]] && grep -qw "$governor" "$available_file"
}

set_cpu_boost() {
    local dir max_freq
    for dir in "$CPU_FREQ_BASE"/cpu*/cpufreq; do
        [[ -d "$dir" ]] || continue
        if governor_available "$dir/scaling_available_governors" "performance"; then
            write_sysfs "$dir/scaling_governor" "performance"
        fi
        max_freq=$(read_trim "$dir/scaling_max_freq")
        [[ -n "$max_freq" ]] && write_sysfs "$dir/scaling_min_freq" "$max_freq"
    done
}

set_devfreq_boost() {
    local dir="$1"
    local max_freq
    [[ -d "$dir" ]] || return

    if governor_available "$dir/available_governors" "performance"; then
        write_sysfs "$dir/governor" "performance"
    fi

    max_freq=$(read_trim "$dir/max_freq")
    [[ -n "$max_freq" ]] && write_sysfs "$dir/min_freq" "$max_freq"
}

restore_boost_state() {
    if [[ ! -s "$BOOST_STATE_FILE" ]]; then
        echo "No saved boost state found: $BOOST_STATE_FILE"
        return 1
    fi

    local path value
    while IFS='=' read -r path value; do
        [[ -n "$path" ]] || continue
        write_sysfs "$path" "$value"
    done < "$BOOST_STATE_FILE"
}

boost_status() {
    local dir cpu gov cur min max

    echo "CPU governors/frequencies:"
    for dir in "$CPU_FREQ_BASE"/cpu*/cpufreq; do
        [[ -d "$dir" ]] || continue
        cpu="${dir%/cpufreq}"
        cpu="${cpu##*/cpu}"
        gov=$(read_trim "$dir/scaling_governor")
        cur=$(khz_to_ghz "$(read_trim "$dir/scaling_cur_freq")")
        min=$(khz_to_ghz "$(read_trim "$dir/scaling_min_freq")")
        max=$(khz_to_ghz "$(read_trim "$dir/scaling_max_freq")")
        printf '  CPU%-2s gov=%-12s cur=%sGHz min=%sGHz max=%sGHz\n' "$cpu" "${gov:-N/A}" "$cur" "$min" "$max"
    done

    local gpu_dir="/sys/class/devfreq/fb000000.gpu"
    local npu_dir="/sys/class/devfreq/fdab0000.npu"

    echo "GPU devfreq:"
    printf '  gov=%s cur=%sGHz min=%sGHz max=%sGHz\n' \
        "$(read_trim "$gpu_dir/governor")" \
        "$(hz_to_ghz "$(read_trim "$gpu_dir/cur_freq")")" \
        "$(hz_to_ghz "$(read_trim "$gpu_dir/min_freq")")" \
        "$(hz_to_ghz "$(read_trim "$gpu_dir/max_freq")")"

    echo "NPU devfreq:"
    printf '  gov=%s cur=%sGHz min=%sGHz max=%sGHz\n' \
        "$(read_trim "$npu_dir/governor")" \
        "$(hz_to_ghz "$(read_trim "$npu_dir/cur_freq")")" \
        "$(hz_to_ghz "$(read_trim "$npu_dir/min_freq")")" \
        "$(hz_to_ghz "$(read_trim "$npu_dir/max_freq")")"
}

boost_on() {
    echo "Saving current governor/min_freq state to: $BOOST_STATE_FILE"
    save_boost_state
    echo "Setting CPU/GPU/NPU to performance/max min_freq where supported..."
    set_cpu_boost
    set_devfreq_boost "/sys/class/devfreq/fb000000.gpu"
    set_devfreq_boost "/sys/class/devfreq/fdab0000.npu"
    boost_status
}

boost_off() {
    echo "Restoring governor/min_freq state from: $BOOST_STATE_FILE"
    restore_boost_state || return 1
    boost_status
}

run_boost() {
    case "$BOOST_ACTION" in
        status)
            boost_status
            ;;
        on)
            boost_on
            ;;
        off)
            boost_off
            ;;
    esac
}

csv_quote() {
    local s="$1"
    s="${s//\"/\"\"}"
    printf '"%s"' "$s"
}

csv_header() {
    cat <<'EOF'
timestamp,elapsed_s,cpu_pct,cpu_governor,gpu_governor,npu_governor,mem_pct,mem_used_mb,mem_total_mb,swap_pct,disk_used_pct,disk_used_gb,disk_total_gb,disk_read_mbps,disk_write_mbps,gpu_pct,gpu_freq_ghz,npu0_pct,npu1_pct,npu2_pct,npu_freq_ghz,rga0_name,rga0_pct,rga1_name,rga1_pct,rga2_name,rga2_pct,temp_soc_c,temp_gpu_c,temp_npu_c,command
EOF
}

csv_row() {
    sample_all

    local now elapsed command_text
    now="${EPOCHREALTIME:-$(date +%s)}"
    elapsed=$(awk -v now="$now" -v start="$LOG_START_TIME" 'BEGIN { printf "%.3f", now - start }')
    command_text="${COMMAND[*]:-}"

    printf '%s,%s,%s,' "$(date -Iseconds)" "$elapsed" "$(avg_cpu_load)"
    csv_quote "$CPU_GOVERNOR"
    printf ','
    csv_quote "$GPU_GOVERNOR"
    printf ','
    csv_quote "$NPU_GOVERNOR"
    printf ',%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,' \
        "$MEM_USED_PCT" "$MEM_USED_MB" "$MEM_TOTAL_MB" "$SWAP_USED_PCT" \
        "$DISK_USED_PCT" "$DISK_USED_GB" "$DISK_TOTAL_GB" "$DISK_READ_MBPS" "$DISK_WRITE_MBPS" \
        "$GPU_LOAD" "$GPU_FREQ" \
        "${NPU_LOADS[0]:-0}" "${NPU_LOADS[1]:-0}" "${NPU_LOADS[2]:-0}" "$NPU_FREQ"

    csv_quote "${RGA_NAMES[0]:-}"
    printf ',%s,' "${RGA_LOADS[0]:-0}"
    csv_quote "${RGA_NAMES[1]:-}"
    printf ',%s,' "${RGA_LOADS[1]:-0}"
    csv_quote "${RGA_NAMES[2]:-}"
    printf ',%s,%s,%s,%s,' "${RGA_LOADS[2]:-0}" "$TEMP_SOC" "$TEMP_GPU" "$TEMP_NPU"
    csv_quote "$command_text"
    printf '\n'
}

default_log_file() {
    printf 'rktop-log-%s.csv' "$(date '+%Y%m%d-%H%M%S')"
}

start_logged_command() {
    if is_root && [[ -n "${SUDO_USER:-}" && "${SUDO_USER:-}" != "root" ]] && command -v sudo >/dev/null 2>&1; then
        sudo -u "$SUDO_USER" -- "${COMMAND[@]}" &
    else
        "${COMMAND[@]}" &
    fi
    CMD_PID=$!
}

run_log() {
    if [[ -z "$LOG_FILE" ]]; then
        LOG_FILE=$(default_log_file)
    fi

    if [[ "$LOG_HEADER" == "1" && ! -s "$LOG_FILE" ]]; then
        csv_header > "$LOG_FILE"
    fi

    LOG_START_TIME="${EPOCHREALTIME:-$(date +%s)}"
    echo "Logging CSV to: $LOG_FILE"

    if [[ ${#COMMAND[@]} -gt 0 ]]; then
        echo "Running command: ${COMMAND[*]}"
        start_logged_command

        while kill -0 "$CMD_PID" 2>/dev/null; do
            csv_row >> "$LOG_FILE"
            sleep "$INTERVAL"
        done

        local status=0
        wait "$CMD_PID" || status=$?
        csv_row >> "$LOG_FILE"
        echo "Command exited with status $status"
        echo "Log saved to: $LOG_FILE"
        return "$status"
    fi

    trap 'echo; echo "Log saved to: '"$LOG_FILE"'"; exit 0' INT TERM
    while true; do
        csv_row >> "$LOG_FILE"
        sleep "$INTERVAL"
    done
}

top_screen() {
    local width=24
    local cols
    if cols=$(tput cols 2>/dev/null); then
        width=$(( (cols - 60) / 2 ))
        (( width < 8 )) && width=8
        (( width > 36 )) && width=36
    fi

    tput clear 2>/dev/null || clear
    tput civis 2>/dev/null || true
    trap 'tput cnorm 2>/dev/null || true; exit' INT TERM EXIT

    while true; do
        sample_all
        tput cup 0 0 2>/dev/null || true

        color 36
        printf ' rktop-lite %s  Refresh: %ss  Time: %s\n' "$VERSION" "$INTERVAL" "$(date '+%H:%M:%S')"
        color 0
        printf -- '------------------------------------------------------------\n'
        printf ' Governor: cpu=%s  gpu=%s  npu=%s\n' "$CPU_GOVERNOR" "$GPU_GOVERNOR" "$NPU_GOVERNOR"
        printf -- '------------------------------------------------------------\n'
        color 35
        printf ' CPU Status:\n'
        color 0

        local half=$(((CPU_CORE_COUNT + 1) / 2))
        local i right
        for ((i=0; i<half; i++)); do
            printf '  CPU%-2d: ' "$i"
            bar "${CPU_LOADS[$i]:-0}" "$width"
            printf ' %3s%% @ %s GHz' "${CPU_LOADS[$i]:-0}" "${CPU_FREQS[$i]:-N/A}"
            right=$((i + half))
            if (( right < CPU_CORE_COUNT )); then
                printf '    CPU%-2d: ' "$right"
                bar "${CPU_LOADS[$right]:-0}" "$width"
                printf ' %3s%% @ %s GHz' "${CPU_LOADS[$right]:-0}" "${CPU_FREQS[$right]:-N/A}"
            fi
            printf '\n'
        done
        printf '  Temp: soc=%sC little=%sC big0=%sC big1=%sC\n\n' "$TEMP_SOC" "$TEMP_LITTLE" "$TEMP_BIG0" "$TEMP_BIG1"

        color 35
        printf ' Memory & Disk:\n'
        color 0
        printf '  RAM  : '
        bar "$MEM_USED_PCT" "$width"
        printf ' %3s%%  %s/%s MB used  avail=%s MB\n' "$MEM_USED_PCT" "$MEM_USED_MB" "$MEM_TOTAL_MB" "$MEM_AVAILABLE_MB"
        printf '  Swap : '
        bar "$SWAP_USED_PCT" "$width"
        printf ' %3s%%  %s/%s MB used\n' "$SWAP_USED_PCT" "$SWAP_USED_MB" "$SWAP_TOTAL_MB"
        printf '  Disk : '
        bar "$DISK_USED_PCT" "$width"
        printf ' %3s%%  %s/%s GB used  io=%s/%s MB/s r/w\n\n' \
            "$DISK_USED_PCT" "$DISK_USED_GB" "$DISK_TOTAL_GB" "$DISK_READ_MBPS" "$DISK_WRITE_MBPS"

        color 35
        printf ' NPU Status:\n'
        color 0
        for ((i=0; i<${#NPU_LOADS[@]}; i++)); do
            printf '  Core%-1d: ' "$i"
            bar "${NPU_LOADS[$i]}" "$width"
            printf ' %3s%% @ %s GHz\n' "${NPU_LOADS[$i]}" "$NPU_FREQ"
        done
        printf '  Temp: %sC\n\n' "$TEMP_NPU"

        color 35
        printf ' GPU Status:\n'
        color 0
        printf '  Util : '
        bar "$GPU_LOAD" "$width"
        printf ' %3s%% @ %s GHz\n' "$GPU_LOAD" "$GPU_FREQ"
        printf '  Temp: %sC\n\n' "$TEMP_GPU"

        color 35
        printf ' RGA Status:\n'
        color 0
        for ((i=0; i<${#RGA_NAMES[@]}; i++)); do
            printf '  %-7s: ' "${RGA_NAMES[$i]}"
            bar "${RGA_LOADS[$i]}" "$width"
            printf ' %3s%% @ %s GHz\n' "${RGA_LOADS[$i]}" "${RGA_FREQS[$i]:-N/A}"
        done
        printf -- '------------------------------------------------------------\n'
        printf ' Press Ctrl+C to exit. Modes: once | watch -n SEC | json | check\n'

        sleep "$INTERVAL"
    done
}

run_once() {
    sample_all
    compact_line
}

run_watch() {
    while true; do
        run_once
        sleep "$INTERVAL"
    done
}

main() {
    parse_args "$@"
    maybe_reexec_sudo "$@"

    case "$MODE" in
        check)
            check_paths
            ;;
        json)
            sample_all
            json_output
            ;;
        log)
            run_log
            ;;
        boost)
            run_boost
            ;;
        once)
            run_once
            ;;
        watch)
            run_watch
            ;;
        top)
            top_screen
            ;;
    esac
}

main "$@"
