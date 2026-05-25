# small-models-ollama-benchmark

A shell script that benchmarks all your local [Ollama](https://ollama.com) models and produces Markdown reports so you can pick the best one for your use case.

Designed for **battery-powered laptops** running small/medium models locally — the kind you'd reach for when offline or when a task isn't worth an API call.

## What it measures

Two real use cases drive the test suite:

**Use case A — offline Linux/sysadmin Q&A** (no internet on a train or flight):

| Test | What the model must do |
|------|------------------------|
| T1: Linux Error Diagnosis | Explain the 2 causes of SSH `Permission denied (publickey)` with fixes — concise, no preamble |
| T2: Bash One-liner | Write a working `find` command to delete old `.log` files |
| T3: Systemd Config | Output only the unit-file directives for auto-restart with delay (`Restart=`, `RestartSec=`) |

**Use case B — agentic pipelines** (evaluating local models for agent harness work):

| Test | What the model must do |
|------|------------------------|
| T4: Tool Call Format | Output valid JSON matching an agent tool-call schema — what LangChain, smolagents, etc. parse |
| T5: Agent Step Planning | Write a numbered action plan using only `run_shell()`, correct Linux tools (`pgrep`, `kill`) |
| T6: Speed Burst | List 6 network troubleshooting commands — pure throughput baseline |

Each test runs **3 times per model**. Scores are automated (grep/python3 checks) and shown alongside response samples so you can verify them manually.

## What it reports

For each model:

- **Tokens/second** (generation speed — the primary battery metric)
- **Cold-start load time** (first run, model loaded from disk)
- **Energy per token** in µWh — read from `/sys/class/power_supply/BAT0/energy_now` (battery only; shows `N/A` on AC)
- **Quality score** — automated 0–3 pts per test, 0–54 total
- **Sample responses** — so you can read what the model actually produced

The summary report includes full system context (CPU model, governor, clock speeds, RAM, GPU, Ollama version, active power management tools, power source at benchmark time) so results are interpretable later or by an LLM.

## Output

```
benchmark_YYYYMMDD_HHMMSS.md   ← summary: rankings, speed matrix, quality table, battery impact, recommendation
results/
  llama3.2_3b.md               ← per-model: run tables, sample responses, raw metrics
  qwen3_1.7b.md
  ...
```

## Requirements

- Linux (uses `/sys/class/power_supply/` and `/proc/cpuinfo`)
- [Ollama](https://ollama.com) with at least one model pulled
- bash 4+, awk, python3, GNU grep (standard on any modern distro)

## Usage

```bash
git clone git@github.com:TheMisterPanek/small-models-ollama-benchmark.git
cd small-models-ollama-benchmark
chmod +x benchmark.sh

# Benchmark all installed models (auto-detected via `ollama list`)
./benchmark.sh

# Benchmark specific models only
./benchmark.sh --models "qwen3:1.7b llama3.2:3b"

# Change number of runs per test (default: 3)
./benchmark.sh --runs 5

# Write output to a custom directory
./benchmark.sh --output ~/my-results
```

Results land next to the script (or in `--output` dir). Estimated runtime: ~3 min per model.

## Battery vs. AC power

Running on AC is fine — quality scores and relative rankings are accurate either way. The tokens/sec numbers just reflect plugged-in performance. On a typical AMD Ryzen U-series laptop, battery performance is roughly **half** of AC due to CPU/GPU power throttling.

If you run on battery, the energy-per-token column gives you real consumption data.

## Scoring details

Each test awards 0–3 points per run (automated, no human review needed):

| Test | Full marks (3 pts) | Partial marks |
|------|--------------------|---------------|
| T1 Linux | Mentions `authorized_keys` + file permissions + no fluff opener | Partial keyword matches |
| T2 Bash | `find` + `.log` + mtime/`+7` all present | Missing one flag |
| T3 Systemd | `Restart=` + `RestartSec=` + ≤20 words output | Missing one directive |
| T4 Tool Call | `json.load()` succeeds **and** correct `tool`/`path` values | Valid JSON but wrong values |
| T5 Agent Plan | Numbered steps + process-finding command + kill command | Partially structured |
| T6 Burst | ≥5 output lines + known network tool + ≥30 tokens generated | Partial |

T4 is pass/fail critical for agentic work: a model scoring under 3 on tool-call format will break most agent harnesses in practice.

## Adapting the prompts

The test prompts are declared as bash associative arrays at the top of `benchmark.sh`. Edit them to match your own use case:

```bash
TEST_PROMPTS[T1_LINUX]='your prompt here'
```

Scoring logic is in the `score_response()` function — one `case` branch per test ID.

## License

MIT
