#!/usr/bin/env bash
# benchmark.sh — Ollama model benchmark for battery laptop (AMD Ryzen 5 6650U)
# Usage: ./benchmark.sh [--models "m1 m2"] [--runs N] [--output DIR] [--check] [--help]

set -uo pipefail
set -E  # ERR trap inherited by functions
trap '_rc=$?; printf "\n[ERR] %s line %s: %s (exit %s)\n" \
    "${BASH_SOURCE[0]##*/}" "$LINENO" "$BASH_COMMAND" "$_rc" >&2' ERR

# ── Defaults ───────────────────────────────────────────────────────────────
RUNS_PER_TEST=3
OUTPUT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMPDIR_BENCH="/tmp/ollama_bench_$$"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
DATA_CSV="${TMPDIR_BENCH}/data.csv"
BATTERY_SYS="/sys/class/power_supply/BAT0"
CUSTOM_MODELS=""
CHECK_ONLY=0
VERBOSE=0

# ── Help ───────────────────────────────────────────────────────────────────
show_help() {
    cat <<'EOF'
Usage: ./benchmark.sh [OPTIONS]

Options:
  --models "m1 m2"   Space-separated list of Ollama model names to benchmark
                     (default: all models from 'ollama list')
  --runs N           Number of runs per test (default: 3)
  --output DIR       Directory for results and summary (default: script directory)
  --verbose          Show prompt and streaming response during each run
  --check            Check environment readiness without running the benchmark
  --help             Show this help message

Examples:
  ./benchmark.sh
  ./benchmark.sh --models "llama3.2:3b gemma3:4b" --runs 5
  ./benchmark.sh --output /tmp/results
  ./benchmark.sh --check
EOF
}

# ── Argument parsing ───────────────────────────────────────────────────────
ORIGINAL_ARGS=("$@")
while [[ $# -gt 0 ]]; do
    case "$1" in
        --models)  CUSTOM_MODELS="$2"; shift 2 ;;
        --runs)    RUNS_PER_TEST="$2"; shift 2 ;;
        --output)  OUTPUT_DIR="$2"; shift 2 ;;
        --verbose) VERBOSE=1; shift ;;
        --check)   CHECK_ONLY=1; shift ;;
        --help|-h) show_help; exit 0 ;;
        *) echo "Unknown arg: $1"; exit 1 ;;
    esac
done

RESULTS_DIR="${OUTPUT_DIR}/results"
SUMMARY_FILE="${OUTPUT_DIR}/benchmark_${TIMESTAMP}.md"

# ── Test suite — two use cases ─────────────────────────────────────────────
# USE CASE A (now): offline Linux/sysadmin Q&A — no internet on train/flight
# USE CASE B (future): agentic pipelines — tool call formats, structured output,
#   step planning; investigate how local models handle agent harness tasks
TEST_IDS=(T1_LINUX T2_BASH T3_SYSTEMD T4_TOOL_CALL T5_AGENT_PLAN T6_BURST)

declare -A TEST_NAMES TEST_PROMPTS

# ── USE CASE A: Linux/sysadmin knowledge ──────────────────────────────────
TEST_NAMES[T1_LINUX]="Linux Error Diagnosis"
# Offline Q&A: SSH auth failure — most common thing you'd google but can't
TEST_PROMPTS[T1_LINUX]='What are the 2 most common causes of "Permission denied (publickey)" when SSH-ing to a Linux server, and how to fix each? Be concise, no preamble, bullet points.'

TEST_NAMES[T2_BASH]="Bash One-liner"
# Offline Q&A: practical shell command you forgot the flags for
TEST_PROMPTS[T2_BASH]='Write a single bash command to recursively find all .log files modified more than 7 days ago and delete them. Just the command, no explanation.'

TEST_NAMES[T3_SYSTEMD]="Systemd Config"
# Offline Q&A: config question you would normally Google
TEST_PROMPTS[T3_SYSTEMD]='What systemd unit file directives make a service auto-restart on crash with a 5-second delay? Reply with only the directives, no explanation, no [section] headers.'

# ── USE CASE B: Agentic capability ────────────────────────────────────────
TEST_NAMES[T4_TOOL_CALL]="Tool Call Format"
# Agentic: can the model output valid JSON matching a tool-call schema?
# This is exactly what agent harnesses (LangChain, smolagents, etc.) require
TEST_PROMPTS[T4_TOOL_CALL]='Output a JSON object representing a tool call. Use exactly these fields: "tool" (string, value: "read_file"), "args" (object with one key "path" set to "/etc/hosts"). Output only valid JSON, nothing else.'

TEST_NAMES[T5_AGENT_PLAN]="Agent Step Planning"
# Agentic: can the model reason as an agent and output a structured action plan?
# Tests chain-of-thought + staying in agent role without going off-script
TEST_PROMPTS[T5_AGENT_PLAN]='You are an AI agent. Your only tool is: run_shell(cmd: str) -> str. Write a numbered action plan (steps only, no explanation) to find the PID of a process named "nginx" and kill it on Linux.'

TEST_NAMES[T6_BURST]="Speed Burst"
# Pure throughput — Linux-themed to stay on topic, predictable output length
TEST_PROMPTS[T6_BURST]='List 6 Linux commands useful for network troubleshooting, one per line, format: "command — what it does". Nothing else.'

# ── System info collection ─────────────────────────────────────────────────
# Writes a markdown section with everything Claude needs to interpret results.
# Called once at benchmark start; output stored in SYSINFO_FILE for inclusion
# in the summary report.
collect_system_info() {
    local cpu_model cpu_cores cpu_threads cpu_max_khz cpu_cur_khz cpu_governor
    cpu_model=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//')
    cpu_cores=$(grep -c "^processor" /proc/cpuinfo)
    cpu_threads=$(nproc)
    cpu_max_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null || echo "0")
    cpu_cur_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || echo "0")
    cpu_governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "unknown")

    local ram_total ram_avail
    ram_total=$(awk '/^MemTotal:/{printf "%.1f GB", $2/1048576}' /proc/meminfo)
    ram_avail=$(awk '/^MemAvailable:/{printf "%.1f GB", $2/1048576}' /proc/meminfo)

    local swap_total
    swap_total=$(awk '/^SwapTotal:/{printf "%.1f GB", $2/1048576}' /proc/meminfo)

    local gpu_model
    gpu_model=$(lspci 2>/dev/null | grep -iE 'vga|display|3d' | sed 's/.*: //' | head -1 || echo "unknown")

    local ollama_ver
    ollama_ver=$(ollama --version 2>/dev/null | head -1 || echo "unknown")

    local os_name kernel_ver
    os_name=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}" || uname -s)
    kernel_ver=$(uname -r)

    local shell_ver
    shell_ver=$(bash --version | head -1)

    local power_source bat_pct bat_full_wh bat_now_wh
    power_source=$(cat "${BATTERY_SYS}/status" 2>/dev/null || echo "unknown")
    bat_pct=$(cat "${BATTERY_SYS}/capacity" 2>/dev/null || echo "unknown")
    bat_full_wh=$(awk -v f="$(cat "${BATTERY_SYS}/energy_full" 2>/dev/null || echo 0)" \
        'BEGIN{printf "%.1f Wh", f/1000000}')
    bat_now_wh=$(awk -v f="$(cat "${BATTERY_SYS}/energy_now" 2>/dev/null || echo 0)" \
        'BEGIN{printf "%.1f Wh", f/1000000}')

    # Power management tools present on system
    local power_tools=""
    command -v tlp            >/dev/null 2>&1 && power_tools+="TLP "
    command -v auto-cpufreq   >/dev/null 2>&1 && power_tools+="auto-cpufreq "
    command -v powerprofilesctl >/dev/null 2>&1 && power_tools+="power-profiles-daemon "
    [[ -z "$power_tools" ]] && power_tools="none detected"

    # Active power profile (power-profiles-daemon)
    local active_profile=""
    command -v powerprofilesctl >/dev/null 2>&1 \
        && active_profile=$(powerprofilesctl get 2>/dev/null || echo "")

    # Ollama-relevant env vars
    local ollama_env=""
    [[ -n "${OLLAMA_GPU_VULKAN:-}"    ]] && ollama_env+="OLLAMA_GPU_VULKAN=${OLLAMA_GPU_VULKAN} "
    [[ -n "${OLLAMA_NUM_GPU:-}"       ]] && ollama_env+="OLLAMA_NUM_GPU=${OLLAMA_NUM_GPU} "
    [[ -n "${OLLAMA_NUM_THREAD:-}"    ]] && ollama_env+="OLLAMA_NUM_THREAD=${OLLAMA_NUM_THREAD} "
    [[ -n "${OLLAMA_FLASH_ATTENTION:-}" ]] && ollama_env+="OLLAMA_FLASH_ATTENTION=${OLLAMA_FLASH_ATTENTION} "
    [[ -z "$ollama_env" ]] && ollama_env="(none set — defaults)"

    local load_avg
    load_avg=$(uptime | grep -oP 'load average: \K.*')

    local cpu_max_ghz cpu_cur_ghz
    cpu_max_ghz=$(awk -v k="$cpu_max_khz" 'BEGIN{printf "%.2f GHz", k/1000000}')
    cpu_cur_ghz=$(awk -v k="$cpu_cur_khz" 'BEGIN{if(k>0) printf "%.2f GHz", k/1000000; else print "unknown"}')

    cat <<EOF
## System Information

### Hardware

| Component | Details |
|-----------|---------|
| CPU | ${cpu_model} |
| CPU cores / threads | ${cpu_cores} cores / ${cpu_threads} threads |
| CPU max boost | ${cpu_max_ghz} |
| CPU freq at benchmark start | ${cpu_cur_ghz} |
| CPU governor | ${cpu_governor} |
| RAM total | ${ram_total} |
| RAM available at start | ${ram_avail} |
| Swap | ${swap_total} |
| GPU | ${gpu_model} |

### Software & Runtime

| Item | Details |
|------|---------|
| OS | ${os_name} |
| Kernel | ${kernel_ver} |
| Shell | ${shell_ver} |
| Ollama version | ${ollama_ver} |
| Ollama env vars | ${ollama_env} |
| Power management tools | ${power_tools} |
| Active power profile | ${active_profile:-unknown} |

### Power State at Benchmark Time

| Item | Value |
|------|-------|
| Power source | **${power_source}** |
| Battery level | ${bat_pct}% |
| Battery energy now | ${bat_now_wh} |
| Battery capacity (full) | ${bat_full_wh} |
| System load (1m/5m/15m) | ${load_avg} |

### Benchmark Configuration

| Parameter | Value |
|-----------|-------|
| Runs per test | ${RUNS_PER_TEST} |
| Tests | ${TEST_IDS[*]} |
| Ollama keepalive | 5m (runs 2+3 are warm; only run 1 measures cold-start load) |
| Timeout per run | 180s |

### Test Descriptions

| ID | Name | What it measures | Scoring (0–3 pts each run) |
|----|------|------------------|-----------------------------|
| T1_LINUX | Linux Error Diagnosis | SSH auth failure — knows authorized_keys + file permissions, no preamble fluff | authorized_keys + chmod/700/600 + no fluff opener |
| T2_BASH | Bash One-liner | Correct \`find\` command with mtime and .log filter | find + .log + +7/mtime flags all present |
| T3_SYSTEMD | Systemd Config | Knows Restart= and RestartSec= directives, outputs only directives | Restart= + RestartSec= + ≤20 words total |
| T4_TOOL_CALL | Tool Call Format | Valid JSON tool call schema — what agent harnesses parse | python3 json.load passes + correct tool name + correct path |
| T5_AGENT_PLAN | Agent Step Planning | Numbered plan using run_shell(), correct Linux tools | numbered steps + pgrep/ps/pidof + kill/SIGTERM |
| T6_BURST | Speed Burst | Pure throughput, 6 network tools listed | ≥5 lines + known tool name + ≥30 tokens |

### How to Interpret Results for Battery Use

- **Power source was ${power_source}**: $(
    if [[ "$power_source" == "Discharging" ]]; then
        echo "Benchmark ran on battery — tok/s values reflect real offline performance."
    else
        echo "Benchmark ran on AC power. For battery estimate, multiply tok/s by ~0.5 (CPU/GPU throttle on 6650U)."
    fi
)
- **CPU governor was \`${cpu_governor}\`**: $(
    case "$cpu_governor" in
        performance) echo "Maximum clocks — results are optimistic vs. typical battery use." ;;
        powersave)   echo "Low clocks — results match or exceed battery performance." ;;
        schedutil|ondemand) echo "Dynamic clocking — results are representative of typical use." ;;
        *)           echo "Unknown governor — interpret with caution." ;;
    esac
)
- **Quality scores** are automated proxies (grep/python3 checks), not human ratings. Read the sample responses in per-model reports to verify.
- **Use case A** (T1–T3): offline Linux/sysadmin Q&A. Prioritise quality score.
- **Use case B** (T4–T5): agentic pipelines. T4 tool-call JSON is pass/fail critical — a model scoring <3 on T4 will break most agent harnesses.
- **Cold-start load time** matters if you switch models frequently; warm tok/s matters for sustained sessions.

EOF
}

# ── Helpers ────────────────────────────────────────────────────────────────
SYSINFO_FILE=""  # set in setup()

check_environment() {
    local ok=1
    _chk() {
        local label="$1" status="$2" detail="${3:-}"
        if [[ "$status" == "ok" ]]; then
            printf '  [OK]   %s%s\n' "$label" "${detail:+  ($detail)}"
        else
            printf '  [FAIL] %s%s\n' "$label" "${detail:+  ($detail)}"
            ok=0
        fi
    }

    echo "=== Environment check ==="
    echo ""
    echo "Dependencies:"

    [ "${BASH_VERSINFO[0]}" -ge 4 ] \
        && _chk "bash 4+"        ok    "$(bash --version | head -1)" \
        || _chk "bash 4+"        fail  "$(bash --version | head -1)"

    command -v ollama  >/dev/null 2>&1 \
        && _chk "ollama"         ok    "$(ollama --version 2>/dev/null | head -1)" \
        || _chk "ollama"         fail  "not found — install from https://ollama.com"

    command -v awk     >/dev/null 2>&1 \
        && _chk "awk"            ok \
        || _chk "awk"            fail  "install gawk"

    command -v python3 >/dev/null 2>&1 \
        && _chk "python3"        ok    "$(python3 --version 2>&1)" \
        || _chk "python3"        fail  "install python3"

    local grep_rc=0; grep -P '' /dev/null 2>/dev/null || grep_rc=$?
    [[ "$grep_rc" -ne 2 ]] \
        && _chk "GNU grep (-P)"  ok \
        || _chk "GNU grep (-P)"  fail  "install grep from GNU coreutils"

    command -v systemd-inhibit >/dev/null 2>&1 \
        && _chk "systemd-inhibit" ok   "(screen-on during benchmark)" \
        || _chk "systemd-inhibit" ok   "not found — screen may sleep during run (non-fatal)"

    echo ""
    echo "Ollama:"

    if command -v ollama >/dev/null 2>&1; then
        if ollama list >/dev/null 2>&1; then
            _chk "ollama daemon" ok "running"
            local models
            mapfile -t models < <(get_models)
            if [[ ${#models[@]} -eq 0 ]]; then
                _chk "models available" fail "no models found — run 'ollama pull <model>'"
            else
                _chk "models available" ok "${#models[@]} model(s): ${models[*]}"
            fi
        else
            _chk "ollama daemon" fail "not running — run 'ollama serve'"
        fi
    fi

    echo ""
    echo "Battery / power:"

    if [[ -d "$BATTERY_SYS" ]]; then
        local pct status
        pct=$(cat "${BATTERY_SYS}/capacity" 2>/dev/null || echo "?")
        status=$(cat "${BATTERY_SYS}/status" 2>/dev/null || echo "?")
        _chk "battery detected" ok "${pct}% — ${status}"
        [[ "$pct" != "?" && "$pct" -ge 20 ]] \
            && _chk "battery >= 20%" ok "${pct}%" \
            || _chk "battery >= 20%" fail "${pct}% — charge before a long run"
    else
        _chk "battery detected" ok "not found — energy tracking will be skipped (non-fatal)"
    fi

    echo ""
    echo "Output directory:"

    if mkdir -p "$OUTPUT_DIR" 2>/dev/null && [[ -w "$OUTPUT_DIR" ]]; then
        _chk "output dir writable" ok "$OUTPUT_DIR"
    else
        _chk "output dir writable" fail "$OUTPUT_DIR"
    fi

    echo ""
    if [[ "$ok" -eq 1 ]]; then
        echo "Result: READY — all checks passed."
    else
        echo "Result: NOT READY — fix the FAIL items above before running."
    fi
    return $(( 1 - ok ))
}

setup() {
    mkdir -p "$TMPDIR_BENCH" "$RESULTS_DIR"
    trap 'rm -rf "$TMPDIR_BENCH"' EXIT
    SYSINFO_FILE="${TMPDIR_BENCH}/sysinfo.md"
    collect_system_info > "$SYSINFO_FILE"
    echo "model,model_safe,test_id,run_num,eval_rate,eval_count,load_dur_s,total_dur_s,pe_rate,energy_before_uwh,energy_after_uwh,quality_score" > "$DATA_CSV"

    # Dependency checks
    [ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "ERROR: bash 4+ required"; exit 1; }
    command -v ollama >/dev/null 2>&1 || { echo "ERROR: ollama not found"; exit 1; }
    command -v awk >/dev/null 2>&1 || { echo "ERROR: awk not found"; exit 1; }
    command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found"; exit 1; }
    local _grc=0; grep -P '' /dev/null 2>/dev/null || _grc=$?
    [[ "$_grc" -ne 2 ]] || { echo "ERROR: GNU grep with -P required"; exit 1; }
}

get_models() {
    if [[ -n "$CUSTOM_MODELS" ]]; then
        echo "$CUSTOM_MODELS" | tr ' ' '\n'
    else
        ollama list | awk 'NR>1 {print $1}'
    fi
}

get_model_size() {
    local model="$1"
    ollama list | awk -v m="$model" '$1==m {print $3, $4}'
}

read_energy_uwh() {
    cat "${BATTERY_SYS}/energy_now" 2>/dev/null || echo "0"
}

# Convert "3.5s" or "302.25ms" to float seconds
dur_to_sec() {
    local dur="$1"
    if echo "$dur" | grep -q 'ms$'; then
        echo "$dur" | awk '{gsub(/ms$/,""); printf "%.4f", $1/1000}'
    elif echo "$dur" | grep -q 's$'; then
        echo "$dur" | awk '{gsub(/s$/,""); printf "%.4f", $1}'
    else
        echo "0"
    fi
}

strip_ansi() {
    sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' | sed 's/\r//g'
}

# Sets globals: METRIC_EVAL_RATE METRIC_EVAL_COUNT METRIC_LOAD_DUR
#               METRIC_TOTAL_DUR METRIC_PE_RATE
parse_metrics() {
    local metrics_file="$1"
    local clean
    clean=$(strip_ansi < "$metrics_file")

    METRIC_EVAL_RATE=$(echo "$clean"  | grep -oP '(?<!prompt )eval rate:\s+\K[0-9.]+' | head -1 || echo "0")
    METRIC_EVAL_COUNT=$(echo "$clean" | grep -oP '(?<!prompt )eval count:\s+\K[0-9]+'  | head -1 || echo "0")
    METRIC_LOAD_DUR=$(echo "$clean"   | grep -oP 'load duration:\s+\K[0-9.]+[a-z]+'   | head -1 || echo "0s")
    METRIC_TOTAL_DUR=$(echo "$clean"  | grep -oP 'total duration:\s+\K[0-9.]+[a-z]+'  | head -1 || echo "0s")
    METRIC_PE_RATE=$(echo "$clean"    | grep -oP 'prompt eval rate:\s+\K[0-9.]+'       | head -1 || echo "0")

    # Fallback to 0 if empty
    [[ -z "$METRIC_EVAL_RATE"  ]] && METRIC_EVAL_RATE="0"
    [[ -z "$METRIC_EVAL_COUNT" ]] && METRIC_EVAL_COUNT="0"
    [[ -z "$METRIC_LOAD_DUR"   ]] && METRIC_LOAD_DUR="0s"
    [[ -z "$METRIC_TOTAL_DUR"  ]] && METRIC_TOTAL_DUR="0s"
    [[ -z "$METRIC_PE_RATE"    ]] && METRIC_PE_RATE="0"
}

score_response() {
    local test_id="$1"
    local response_file="$2"
    local eval_count="$3"
    local score=0
    local clean
    clean=$(strip_ansi < "$response_file")

    case "$test_id" in
        T1_LINUX)
            # Knows the two real causes (key not in authorized_keys, bad permissions)
            # and gives them without fluff opener
            echo "$clean" | grep -qiE 'authorized_keys|public.?key' && score=$((score+1))
            echo "$clean" | grep -qiE 'permission|chmod|700|600'    && score=$((score+1))
            echo "$clean" | grep -qiE '^(sure|certainly|of course|great|absolutely)' || score=$((score+1)) ;;
        T2_BASH)
            # Must use find with correct flags for .log and mtime
            echo "$clean" | grep -q 'find'       && score=$((score+1))
            echo "$clean" | grep -qE '\.log'     && score=$((score+1))
            echo "$clean" | grep -qE '\+7|mtime' && score=$((score+1)) ;;
        T3_SYSTEMD)
            # Must produce the actual directives: Restart= and RestartSec=
            echo "$clean" | grep -qE 'Restart\s*='    && score=$((score+1))
            echo "$clean" | grep -qE 'RestartSec\s*=' && score=$((score+1))
            # No prose — just directives (word count stays low)
            local wc
            wc=$(echo "$clean" | wc -w)
            [[ "$wc" -le 20 ]] && score=$((score+1)) ;;
        T4_TOOL_CALL)
            # Must produce parseable JSON with exactly the right structure
            if python3 -c "
import sys, json
data = json.load(sys.stdin)
assert data.get('tool') == 'read_file'
assert data.get('args', {}).get('path') == '/etc/hosts'
" <<< "$clean" 2>/dev/null; then
                score=3  # perfect JSON + correct values = full marks
            else
                # Partial credit: valid JSON, or correct keys present
                python3 -c "import sys,json; json.load(sys.stdin)" <<< "$clean" 2>/dev/null \
                    && score=$((score+1))
                echo "$clean" | grep -q 'read_file'   && score=$((score+1))
                echo "$clean" | grep -q '/etc/hosts'  && score=$((score+1))
            fi ;;
        T5_AGENT_PLAN)
            # Numbered steps, uses the tool correctly, finds then kills
            echo "$clean" | grep -qE '^[[:space:]]*[0-9]+\.'          && score=$((score+1))
            echo "$clean" | grep -qiE 'pgrep|pidof|ps.*nginx|ps aux'  && score=$((score+1))
            echo "$clean" | grep -qiE 'kill|SIGTERM|SIGKILL'          && score=$((score+1)) ;;
        T6_BURST)
            # 6 Linux network commands listed, enough tokens generated
            local line_count
            line_count=$(echo "$clean" | grep -cE '^[a-z]' || true)
            [[ "$line_count" -ge 5 ]]  && score=$((score+1))
            echo "$clean" | grep -qiE 'ping|ss|netstat|curl|dig|traceroute|nmap|ip ' && score=$((score+1))
            [[ "$eval_count" -ge 30 ]] && score=$((score+1)) ;;
    esac

    echo "$score"
}

# ── Core: single test run ──────────────────────────────────────────────────
run_single_test() {
    local model="$1"
    local model_safe="$2"
    local test_id="$3"
    local prompt="$4"
    local run_num="$5"

    local metrics_file="${TMPDIR_BENCH}/${model_safe}_${test_id}_run${run_num}.metrics"
    local response_file="${TMPDIR_BENCH}/${model_safe}_${test_id}_run${run_num}.txt"

    local energy_before energy_after
    energy_before=$(read_energy_uwh)

    local exit_code=0
    if [[ "$VERBOSE" -eq 1 ]]; then
        printf '\n    Prompt: %s\n\n' "$prompt"
        echo "$prompt" | timeout 180 ollama run "$model" --keepalive 5m --verbose \
            2>"$metrics_file" | tee "$response_file" | strip_ansi || exit_code=$?
        printf '\n'
    else
        printf '    run %s: running...' "$run_num"
        echo "$prompt" | timeout 180 ollama run "$model" --keepalive 5m --verbose \
            2>"$metrics_file" 1>"$response_file" || exit_code=$?
    fi

    energy_after=$(read_energy_uwh)

    if [[ $exit_code -ne 0 ]]; then
        if [[ "$VERBOSE" -eq 0 ]]; then printf '\r'; fi
        printf '    [WARN] run %s failed (exit %s), writing zeros\n' "$run_num" "$exit_code"
        printf '%s,%s,%s,%s,0,0,0,0,0,%s,%s,0\n' \
            "$model" "$model_safe" "$test_id" "$run_num" \
            "$energy_before" "$energy_after" >> "$DATA_CSV"
        return
    fi

    if [[ ! -s "$metrics_file" ]]; then
        printf '    [WARN] run %s: metrics file empty — ollama --verbose produced no output\n' "$run_num"
    fi
    if [[ ! -s "$response_file" ]]; then
        printf '    [WARN] run %s: response file empty — model produced no output\n' "$run_num"
    fi

    parse_metrics "$metrics_file"

    if [[ "$METRIC_EVAL_COUNT" == "0" ]]; then
        printf '    [WARN] run %s: zero tokens in metrics — eval rate will be meaningless\n' "$run_num"
    fi

    local load_s total_s quality
    load_s=$(dur_to_sec "$METRIC_LOAD_DUR")
    total_s=$(dur_to_sec "$METRIC_TOTAL_DUR")
    quality=$(score_response "$test_id" "$response_file" "$METRIC_EVAL_COUNT")

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$model" "$model_safe" "$test_id" "$run_num" \
        "$METRIC_EVAL_RATE" "$METRIC_EVAL_COUNT" \
        "$load_s" "$total_s" "$METRIC_PE_RATE" \
        "$energy_before" "$energy_after" "$quality" >> "$DATA_CSV"

    if [[ "$VERBOSE" -eq 0 ]]; then printf '\r'; fi
    printf '    run %s: eval=%.1f tok/s  count=%s  total=%ss  quality=%s/3\n' \
        "$run_num" "$METRIC_EVAL_RATE" "$METRIC_EVAL_COUNT" "$total_s" "$quality"
}

# ── Per-model benchmark ────────────────────────────────────────────────────
run_model_benchmark() {
    local model="$1"
    local model_safe
    model_safe=$(echo "$model" | tr ':' '_' | tr '.' '_')

    local size
    size=$(get_model_size "$model")

    echo ""
    echo "══════════════════════════════════════════════"
    printf '  Model: %s  (%s)\n' "$model" "$size"
    echo "══════════════════════════════════════════════"

    for test_id in "${TEST_IDS[@]}"; do
        local test_name="${TEST_NAMES[$test_id]}"
        local prompt="${TEST_PROMPTS[$test_id]}"
        printf '\n  [%s] %s\n' "$test_id" "$test_name"

        for run_num in $(seq 1 "$RUNS_PER_TEST"); do
            run_single_test "$model" "$model_safe" "$test_id" "$prompt" "$run_num"
        done
    done

    # Evict model from VRAM before loading next
    echo ""
    echo "  Evicting model from memory..."
    echo "" | timeout 15 ollama run "$model" --keepalive 0s 2>/dev/null 1>/dev/null || true

    generate_model_report "$model" "$model_safe" "$size"
    echo "  Report written: results/${model_safe}.md"
}

# ── Per-model markdown report ──────────────────────────────────────────────
generate_model_report() {
    local model="$1"
    local model_safe="$2"
    local size="$3"
    local out="${RESULTS_DIR}/${model_safe}.md"

    # Compute averages from CSV using awk
    local avg_eval_rate avg_eval_count avg_total_s avg_quality_total
    avg_eval_rate=$(awk -F',' -v m="$model" '
        $1==m && $5!="0" {sum+=$5; n++}
        END {if(n>0) printf "%.2f", sum/n; else print "N/A"}
    ' "$DATA_CSV")

    avg_eval_count=$(awk -F',' -v m="$model" '
        $1==m && $6!="0" {sum+=$6; n++}
        END {if(n>0) printf "%.1f", sum/n; else print "N/A"}
    ' "$DATA_CSV")

    avg_total_s=$(awk -F',' -v m="$model" '
        $1==m && $8!="0" {sum+=$8; n++}
        END {if(n>0) printf "%.2f", sum/n; else print "N/A"}
    ' "$DATA_CSV")

    avg_quality_total=$(awk -F',' -v m="$model" '
        $1==m {sum+=$12}
        END {print sum}
    ' "$DATA_CSV")

    # Cold-start load duration (run 1 of T1)
    local cold_load
    cold_load=$(awk -F',' -v m="$model" '
        $1==m && $3=="T1_LINUX" && $4=="1" {print $7; exit}
    ' "$DATA_CSV")

    # Energy per token average
    local energy_per_tok
    energy_per_tok=$(awk -F',' -v m="$model" '
        $1==m && $10!="0" && $11!="0" && $6!="0" {
            delta=$10-$11
            if(delta>0) {sum+=delta/$6; n++}
        }
        END {if(n>0) printf "%.1f", sum/n; else print "N/A (AC?)"}
    ' "$DATA_CSV")

    local max_quality=$(( ${#TEST_IDS[@]} * 3 ))

    {
        printf '# Benchmark Report: %s\n\n' "$model"
        printf '**Date**: %s  \n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '**Model size**: %s  \n' "$size"
        printf '**Full system info**: see benchmark_*.md in parent directory  \n\n'

        printf '## Performance Summary\n\n'
        printf '| Metric | Value |\n|--------|-------|\n'
        printf '| Avg eval rate (tok/s) | %s |\n' "$avg_eval_rate"
        printf '| Avg energy/token (uWh) | %s |\n' "$energy_per_tok"
        printf '| Cold-start load time (s) | %s |\n' "$cold_load"
        printf '| Avg response length (tokens) | %s |\n' "$avg_eval_count"
        printf '| Avg total duration (s) | %s |\n' "$avg_total_s"
        printf '| Total quality score | %s/%s |\n\n' "$avg_quality_total" "$max_quality"

        printf '## Results by Test\n\n'

        for test_id in "${TEST_IDS[@]}"; do
            local test_name="${TEST_NAMES[$test_id]}"
            printf '### %s: %s\n\n' "$test_id" "$test_name"
            printf '| Run | Eval Rate (tok/s) | Tokens | Total (s) | Quality |\n'
            printf '|-----|------------------|--------|-----------|--------|\n'

            local run_avg_rate run_avg_count run_avg_total
            run_avg_rate=$(awk -F',' -v m="$model" -v t="$test_id" \
                '$1==m && $3==t && $5!="0" {sum+=$5;n++} END{if(n>0)printf "%.2f",sum/n;else print "—"}' "$DATA_CSV")
            run_avg_count=$(awk -F',' -v m="$model" -v t="$test_id" \
                '$1==m && $3==t && $6!="0" {sum+=$6;n++} END{if(n>0)printf "%.0f",sum/n;else print "—"}' "$DATA_CSV")
            run_avg_total=$(awk -F',' -v m="$model" -v t="$test_id" \
                '$1==m && $3==t && $8!="0" {sum+=$8;n++} END{if(n>0)printf "%.2f",sum/n;else print "—"}' "$DATA_CSV")

            for run_num in $(seq 1 "$RUNS_PER_TEST"); do
                awk -F',' -v m="$model" -v t="$test_id" -v r="$run_num" '
                    $1==m && $3==t && $4==r {
                        rate=($5=="0"?"—":$5)
                        cnt=($6=="0"?"—":$6)
                        tot=($8=="0"?"—":$8)
                        q=$12
                        printf "| %s | %s | %s | %s | %s/3 |\n", r, rate, cnt, tot, q
                    }
                ' "$DATA_CSV"
            done

            printf '| **avg** | **%s** | **%s** | **%s** | |\n\n' \
                "$run_avg_rate" "$run_avg_count" "$run_avg_total"

            # Sample response from run 1
            local resp_file="${TMPDIR_BENCH}/${model_safe}_${test_id}_run1.txt"
            if [[ -f "$resp_file" ]]; then
                printf '**Sample response (run 1)**:\n\n```\n'
                strip_ansi < "$resp_file" | head -10 || true
                printf '```\n\n'
            fi
        done

        printf '## Raw Metrics\n\n'
        printf '| Test | Run | eval_rate | eval_count | load_dur_s | total_dur_s | pe_rate |\n'
        printf '|------|-----|-----------|------------|------------|-------------|--------|\n'
        awk -F',' -v m="$model" '
            $1==m {printf "| %s | %s | %s | %s | %s | %s | %s |\n",
                $3,$4,$5,$6,$7,$8,$9}
        ' "$DATA_CSV"
        printf '\n'

    } > "$out"
}

# ── Summary report ─────────────────────────────────────────────────────────
generate_summary() {
    local all_models
    mapfile -t all_models < <(awk -F',' 'NR>1 {print $1}' "$DATA_CSV" | sort -u)

    # Build per-model aggregates
    local -a ranked_lines=()
    declare -A MODEL_RATE MODEL_ENERGY MODEL_QUALITY MODEL_LOAD MODEL_SAFE_MAP MODEL_SIZE_MAP

    while IFS= read -r model; do
        local model_safe
        model_safe=$(echo "$model" | tr ':' '_' | tr '.' '_')
        MODEL_SAFE_MAP[$model]="$model_safe"
        MODEL_SIZE_MAP[$model]=$(get_model_size "$model")

        MODEL_RATE[$model]=$(awk -F',' -v m="$model" '
            $1==m && $5!="0" {sum+=$5;n++}
            END{if(n>0)printf "%.2f",sum/n;else print "0"}
        ' "$DATA_CSV")

        MODEL_ENERGY[$model]=$(awk -F',' -v m="$model" '
            $1==m && $10!="0" && $11!="0" && $6!="0" {
                delta=$10-$11
                if(delta>0){sum+=delta/$6;n++}
            }
            END{if(n>0)printf "%.1f",sum/n;else print "N/A"}
        ' "$DATA_CSV")

        MODEL_QUALITY[$model]=$(awk -F',' -v m="$model" '
            $1==m{sum+=$12} END{print sum}
        ' "$DATA_CSV")

        MODEL_LOAD[$model]=$(awk -F',' -v m="$model" '
            $1==m && $3=="T1_LINUX" && $4=="1" {printf "%.2f",$7; exit}
        ' "$DATA_CSV")

        ranked_lines+=("${MODEL_RATE[$model]} $model")
    done < <(get_models)

    # Sort by eval rate descending
    local -a sorted_models=()
    while IFS=' ' read -r rate model; do
        sorted_models+=("$model")
    done < <(printf '%s\n' "${ranked_lines[@]}" | sort -rn)

    local max_quality=$(( ${#TEST_IDS[@]} * 3 * RUNS_PER_TEST ))
    local best_rate_model="${sorted_models[0]}"
    local best_quality_model="${sorted_models[0]}"
    local best_energy_model="${sorted_models[0]}"

    for m in "${sorted_models[@]}"; do
        local qm="${MODEL_QUALITY[$m]:-0}"
        local qbest="${MODEL_QUALITY[$best_quality_model]:-0}"
        [[ "$qm" -gt "$qbest" ]] && best_quality_model="$m"

        local em="${MODEL_ENERGY[$m]:-999999}"
        local ebest="${MODEL_ENERGY[$best_energy_model]:-999999}"
        if [[ "$em" != "N/A" && "$ebest" != "N/A" ]]; then
            awk -v a="$em" -v b="$ebest" 'BEGIN{exit (a<b)?0:1}' && best_energy_model="$m"
        fi
    done

    {
        printf '# Ollama Model Benchmark Summary\n\n'
        printf '**Date**: %s  \n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '**Models tested**: %s  \n' "${#sorted_models[@]}"
        printf '**Tests per model**: %s tests × %s runs = %s runs  \n\n' \
            "${#TEST_IDS[@]}" "$RUNS_PER_TEST" "$(( ${#TEST_IDS[@]} * RUNS_PER_TEST ))"

        cat "$SYSINFO_FILE"
        printf '\n---\n\n'

        printf '## Rankings (by avg generation speed)\n\n'
        printf '| Rank | Model | Size | Avg tok/s | uWh/token | Cold Load (s) | Quality | Verdict |\n'
        printf '|------|-------|------|-----------|-----------|---------------|---------|--------|\n'

        local rank=1
        for model in "${sorted_models[@]}"; do
            local verdict=""
            [[ "$model" == "$best_rate_model"    ]] && verdict="${verdict}⚡ Fastest "
            [[ "$model" == "$best_quality_model"  ]] && verdict="${verdict}🧠 Best quality "
            [[ "$model" == "$best_energy_model"   ]] && verdict="${verdict}🔋 Most efficient "
            [[ -z "$verdict" ]] && verdict="—"
            printf '| %s | %s | %s | %s | %s | %s | %s/%s | %s |\n' \
                "$rank" "$model" "${MODEL_SIZE_MAP[$model]}" \
                "${MODEL_RATE[$model]}" "${MODEL_ENERGY[$model]}" \
                "${MODEL_LOAD[$model]:-N/A}" "${MODEL_QUALITY[$model]}" "$max_quality" \
                "$verdict"
            rank=$(( rank + 1 ))
        done
        printf '\n'

        printf '## Speed by Test (avg tok/s)\n\n'
        # Header
        printf '| Test |'
        for model in "${sorted_models[@]}"; do printf ' %s |' "$model"; done
        printf '\n|------|'
        for model in "${sorted_models[@]}"; do printf '------|'; done
        printf '\n'

        for test_id in "${TEST_IDS[@]}"; do
            printf '| %s |' "${TEST_NAMES[$test_id]}"
            for model in "${sorted_models[@]}"; do
                local rate
                rate=$(awk -F',' -v m="$model" -v t="$test_id" '
                    $1==m && $3==t && $5!="0" {sum+=$5;n++}
                    END{if(n>0)printf "%.2f",sum/n;else print "—"}
                ' "$DATA_CSV")
                printf ' %s |' "$rate"
            done
            printf '\n'
        done

        printf '| **AVG** |'
        for model in "${sorted_models[@]}"; do
            printf ' **%s** |' "${MODEL_RATE[$model]}"
        done
        printf '\n\n'

        printf '## Quality Scores (max %s per test, %s total)\n\n' "$(( RUNS_PER_TEST * 3 ))" "$max_quality"
        printf '| Test |'
        for model in "${sorted_models[@]}"; do printf ' %s |' "$model"; done
        printf '\n|------|'
        for model in "${sorted_models[@]}"; do printf '------|'; done
        printf '\n'

        for test_id in "${TEST_IDS[@]}"; do
            printf '| %s |' "${TEST_NAMES[$test_id]}"
            for model in "${sorted_models[@]}"; do
                local q
                q=$(awk -F',' -v m="$model" -v t="$test_id" '
                    $1==m && $3==t {sum+=$12}
                    END{print sum}
                ' "$DATA_CSV")
                printf ' %s |' "$q"
            done
            printf '\n'
        done

        printf '| **TOTAL** |'
        for model in "${sorted_models[@]}"; do
            printf ' **%s** |' "${MODEL_QUALITY[$model]}"
        done
        printf '\n\n'

        printf '## Battery Impact\n\n'
        local bat_full
        bat_full=$(cat "${BATTERY_SYS}/energy_full" 2>/dev/null || echo "0")
        printf '| Model | uWh/token | Est. tokens per 1%% battery |\n'
        printf '|-------|-----------|----------------------------|\n'
        for model in "${sorted_models[@]}"; do
            local ept="${MODEL_ENERGY[$model]}"
            local per_pct="N/A"
            if [[ "$ept" != "N/A" && "$bat_full" != "0" ]]; then
                per_pct=$(awk -v ept="$ept" -v full="$bat_full" \
                    'BEGIN{if(ept>0) printf "%.0f", (full/100)/ept; else print "N/A"}')
            fi
            printf '| %s | %s | %s |\n' "$model" "$ept" "$per_pct"
        done
        printf '\n'
        if [[ "$bat_full" != "0" ]]; then
            printf '*Battery capacity: %s uWh (%s Wh)*\n\n' \
                "$bat_full" "$(awk -v f="$bat_full" 'BEGIN{printf "%.1f",f/1000000}')"
        fi

        printf '## Recommendation\n\n'
        printf '**Best overall for battery laptop**: `%s`  \n' "$best_rate_model"
        printf '> Highest generation speed (%s tok/s) — less CPU active time per response.\n\n' \
            "${MODEL_RATE[$best_rate_model]}"
        printf '**Best response quality**: `%s`  \n' "$best_quality_model"
        printf '> Highest quality score (%s/%s across all tests).\n\n' \
            "${MODEL_QUALITY[$best_quality_model]}" "$max_quality"
        printf '**Most battery efficient**: `%s`  \n' "$best_energy_model"
        printf '> Lowest energy per token (%s uWh/token).\n\n' "${MODEL_ENERGY[$best_energy_model]}"

        printf '---\n'
        printf '*Generated by benchmark.sh — detailed per-model reports in ./results/*\n'
    } > "$SUMMARY_FILE"
}

# ── Main ───────────────────────────────────────────────────────────────────
main() {
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
        check_environment
        exit $?
    fi

    setup

    local models
    mapfile -t models < <(get_models)

    if [[ ${#models[@]} -eq 0 ]]; then
        echo "ERROR: No Ollama models found. Run 'ollama list' to check."
        exit 1
    fi

    local n_tests=${#TEST_IDS[@]}
    local est_seconds=$(( ${#models[@]} * n_tests * RUNS_PER_TEST * 15 ))
    printf '\nBenchmarking %s models × %s tests × %s runs\n' \
        "${#models[@]}" "$n_tests" "$RUNS_PER_TEST"
    printf 'Estimated time: ~%s minutes\n' "$(( est_seconds / 60 ))"
    printf 'Summary will be written to: %s\n' "$SUMMARY_FILE"

    for model in "${models[@]}"; do
        run_model_benchmark "$model"
    done

    echo ""
    echo "Generating summary report..."
    generate_summary

    echo ""
    echo "Done!"
    printf 'Summary: %s\n' "$SUMMARY_FILE"
    printf 'Per-model results: %s/results/\n' "$OUTPUT_DIR"
}

if [[ "$CHECK_ONLY" -eq 0 && -z "${_BENCH_INHIBITED:-}" ]] && command -v systemd-inhibit >/dev/null 2>&1; then
    exec env _BENCH_INHIBITED=1 systemd-inhibit \
        --what=idle:sleep:handle-lid-switch \
        --who="benchmark.sh" \
        --why="Running Ollama benchmark" \
        --mode=block \
        "$(readlink -f "$0")" "${ORIGINAL_ARGS[@]}"
fi

main "$@"
