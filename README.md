# rktop-lite

`rktop-lite` is a lightweight Bash monitor for Rockchip RK3588/RK3588S boards such as Orange Pi 5/5B and Radxa ROCK 5. It is designed for headless SSH workflows: no GUI, no compilation, and no heavy runtime dependencies.

The tool reads Linux `procfs`, `sysfs`, and Rockchip `debugfs` interfaces to show CPU, RAM, disk, GPU, NPU, RGA, temperature, and governor/performance-mode status. It can also record CSV logs while you benchmark your own code.

## Features

- Terminal dashboard similar to a minimal `top`
- One-shot summary output for scripts
- Watch mode for compact live monitoring
- JSON snapshot output
- CSV logging for benchmark records
- Optional command wrapper: record metrics while a command runs
- CPU, GPU, NPU, and RGA load/frequency display
- RAM, Swap, root filesystem usage, and disk read/write throughput
- Thermal readings from `/sys/class/thermal`
- Governor display for CPU/GPU/NPU
- `boost on/off` mode to switch to performance/max-frequency settings and restore them later

## Requirements

- Linux on a Rockchip board, tested target: RK3588/RK3588S
- Bash 4+
- Standard userland tools: `awk`, `grep`, `tr`, `df`, `date`, `sleep`, `tput`
- Root access for full Rockchip debugfs readings and boost mode

Optional:

- RKNN runtime and `.rknn` models if you want to create real NPU load
- Rockchip/RGA-enabled FFmpeg or `librga` demos if you want to create real RGA load

## Install

Clone the repository on your board:

```bash
git clone https://github.com/chenweihan02/rktop-lite.git
cd rktop-lite
chmod +x rktop-lite.sh
```

Run a quick path check:

```bash
sudo ./rktop-lite.sh check
```

## Usage

Default full-screen terminal dashboard:

```bash
sudo ./rktop-lite.sh top
```

Change refresh interval:

```bash
sudo ./rktop-lite.sh top -n 0.5
sudo ./rktop-lite.sh top -n 0.2
```

One-shot summary:

```bash
sudo ./rktop-lite.sh once
```

Compact watch mode:

```bash
sudo ./rktop-lite.sh watch -n 1
```

JSON snapshot:

```bash
sudo ./rktop-lite.sh json
```

CSV logging:

```bash
sudo ./rktop-lite.sh log -n 1 -o perf.csv
```

Stop logging with `Ctrl+C`.

Record while running a benchmark command:

```bash
sudo ./rktop-lite.sh log -n 0.5 -o bench.csv -- python3 your_benchmark.py
```

When the script is started with `sudo`, the wrapped command is run as the original login user when possible, so your benchmark does not accidentally become a root process. For Conda/venv-heavy projects, the safest workflow is often to run `rktop-lite` in one SSH session and run the benchmark in another.

## Output Modes

### `top`

Shows a colored terminal dashboard with:

- CPU per-core load and current frequency
- CPU/GPU/NPU governor state
- RAM, Swap, and root filesystem usage
- Disk read/write throughput
- NPU core loads and frequency
- GPU load and frequency
- RGA scheduler loads and frequency
- SoC, CPU cluster, GPU, and NPU temperatures

### `once`

Prints one compact line and exits. Useful for quick checks:

```text
14:18:38 CPU 3% | RAM 3% 454/15954MB | DISK 65% r=0.00 w=0.00MB/s | GPU 0%@1.00GHz | NPU [0,0,0]@1.00GHz | RGA rga3_0=0% rga3_1=0% rga2_2=0% | TEMP soc=38.8C gpu=37.9C npu=37.9C | GOV cpu=schedutil gpu=simple_ondemand npu=performance
```

### `watch`

Repeats the `once` output every interval.

### `json`

Prints one machine-readable JSON snapshot.

### `log`

Writes CSV rows with timestamped metrics. The CSV includes:

- CPU average load and governors
- RAM and Swap usage
- Disk usage and read/write throughput
- GPU load/frequency/temperature
- NPU per-core load/frequency/temperature
- RGA scheduler load/frequency
- SoC temperature
- Optional wrapped command text

## Performance / Boost Mode

Show current CPU/GPU/NPU governors and frequency ranges:

```bash
sudo ./rktop-lite.sh boost status
```

Switch to performance mode and raise min frequencies to max where supported:

```bash
sudo ./rktop-lite.sh boost on
```

Restore the previous governor/min-frequency state:

```bash
sudo ./rktop-lite.sh boost off
```

`boost on` saves the previous state to:

```text
/tmp/rktop-lite-boost.state
```

This is not a permanent system configuration. Rebooting the board will usually return to the distribution defaults. Use boost mode carefully: full-frequency operation increases power consumption and heat. Watch the temperature panel during long benchmarks.

## Rockchip Interfaces Used

Common paths used by the script:

```text
/proc/stat
/proc/meminfo
/proc/diskstats
/sys/class/thermal
/sys/devices/system/cpu/cpu*/cpufreq/
/sys/class/devfreq/fb000000.gpu/
/sys/class/devfreq/fdab0000.npu/
/sys/kernel/debug/rknpu/load
/sys/kernel/debug/rkrga/load
/sys/kernel/debug/clk/clk_summary
/sys/kernel/debug/mali0/dvfs_utilization
```

Some debugfs paths are only visible as root. If `check` shows `[SUDO]`, run:

```bash
sudo ./rktop-lite.sh check
```

## Testing NPU/RGA Load

NPU load only changes when an RKNN model is actually running. Check for existing RKNN demos or models:

```bash
find / -type f -name '*.rknn' 2>/dev/null | head -20
find / -type f \( -name 'rknn_benchmark' -o -name '*rknn*demo*' -o -name '*yolo*demo*' \) -perm -111 2>/dev/null | head -20
```

RGA load only changes when the workload uses RGA explicitly. Check for RGA-enabled FFmpeg filters:

```bash
ffmpeg -hide_banner -filters 2>/dev/null | grep -Ei 'rga|rkrga'
```

If the workload uses CPU/GPU/NPU paths but not RGA, the RGA panel can correctly remain at `0%`.

## Troubleshooting

### Debugfs paths are missing without sudo

Run:

```bash
sudo ./rktop-lite.sh check
```

Rockchip debugfs paths are often hidden or unreadable for normal users.

### RGA is always 0%

This is normal unless a workload uses RGA. Ordinary SSH, Python code, CPU OpenCV, GPU workloads, or NPU inference will not automatically use RGA.

### NPU is always 0%

Run an actual RKNN model. Importing the RKNN runtime library is not enough to create NPU load.

### Temperatures look identical

Some RK3588 kernels expose multiple thermal zones with very similar readings or shared sensor sources. Identical values at idle are usually normal.

## License

MIT. See [LICENSE](LICENSE).
