//! CLI help text for zlbench and its subcommands.
const std = @import("std");

fn writeStderr(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(2, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

pub fn printHelp() void {
    writeStderr(
        \\zlbench - Commercial-Grade Protocol Benchmarking & Gating Tool
        \\
        \\Usage:
        \\  zlbench [options] <url>                  Standard single-run benchmark
        \\  zlbench run [options] [url]              Standard single-run benchmark
        \\  zlbench ladder [options] [url]           Automated concurrency ladder benchmark
        \\  zlbench soak [options] [url]             Long-running stability soak benchmark
        \\  zlbench baseline <check|capture> ...     SLA baseline regression verification gate
        \\  zlbench init [-o zlbench.toml]           Generate configuration template
        \\  zlbench version                          Display version information
        \\  zlbench help [subcommand]                Display detailed help for subcommand
        \\
        \\Scenarios:
        \\  run       Direct performance load test with real-time throughput metrics
        \\  ladder    Stepped gradient test with per-step latency/QPS metrics and SLA gate
        \\  soak      Long-running steady concurrency soak test with periodic sampling
        \\  baseline  Compare test results against historical SLA baseline or capture new
        \\  adaptive  Autonomous closed-loop load shaping & capacity knee-point discovery
        \\  ui        Start embedded real-time web console dashboard (port 8091)
        \\  agent     Start standalone lightweight daemon agent for 500+ node scale (port 9091)
        \\
        \\  cluster   Multi-node cluster topology status, deployment & orchestration
        \\  doctor    System environment & hardware performance health doctor
        \\  capacity  C10k~C100k+ connection capacity and lifecycle scenarios
        \\  chaos     Connection abrupt reset and idle-burst chaos injection
        \\  report    Generate HTML, Prometheus OpenMetrics, Markdown or Grafana JSON
        \\  transaction  [EXPERIMENTAL] Single-request run; multi-step chaining is NOT wired yet
        \\
        \\Common Options:
        \\  -D, --distributed          Orchestrate load run across all cluster nodes & VIPs
        \\      --nodes <id1,id2,...>  Select local, a host, or endpoint:<host>@<source-ip>
        \\  -C, --config <file>        Load TOML configuration file (default: zlbench.toml)
        \\  -c, --connections <int>    Total concurrent connections (default: 100)
        \\  -s, --streams <int>        Concurrent streams per connection (H2 & H3, default: 1)
        \\  -P, --pipeline <int>       Pipelined in-flight requests per conn (H1, default: 1)
        \\  -t, --threads <int>        Number of worker threads (default: CPU cores)
        \\  -d, --duration <time>      Benchmark duration, e.g. 10s, 30s, 2m, 1h (default: 10s)
        \\      --warmup <time>       Warmup duration before timed measurement (default: 0)
        \\      --timeout <time>      Per-connection inactivity timeout (default: 10s)
        \\  -b, --bind <ip>            Source IPv4 address to bind (for multi-IP routing)
        \\      --host <ip>            Control-plane bind address for ui/agent (default: 127.0.0.1; external binds require ZLBENCH_API_TOKEN)
        \\      --max-tasks <int>  [agent] concurrent benchmark tasks per agent process (default: 1, max: 16; env ZLBENCH_AGENT_MAX_TASKS)
        \\      --cpu-offset <int>     Starting CPU core ID for worker affinity (default: 0)
        \\  -H, --header <string>      Custom header (e.g. "Authorization: Bearer ...")
        \\  -X, --method <METHOD>      HTTP method, e.g. GET, POST, PUT (default: GET)
        \\      --data, --body <str>   HTTP request payload body (defaults method to POST)
        \\  -p, --proto <h1|h2|h3|ws|grpc> Explicit protocol (default: auto from scheme/port)
        \\      --h1 / --h2 / --h3 / --ws / --grpc Shorthand for protocol choice
        \\  -6, --ipv6, -4, --ipv4         Force IPv6 or IPv4 address family preference
        \\  -r, --rate <int>           QPS limit per endpoint (0 = unlimited)
        \\      --global-rate <int>    Total QPS limit for distributed H1/H2/H3 run
        \\      --latency              Print detailed percentile latency table
        \\      --tolerate-errors      Keep counting but relax fail-closed gating
        \\      --json                 Output machine-readable JSON metrics report
        \\      --timeseries <path>    Per-interval timeseries export (.csv / .jsonl: qps,p50,p99,rss,fds,cpu)
        \\      --sock-buf <KB>        Socket buffer size in KB (0 = kernel autotune; raise for high-BDP links)
        \\  -h, --help                 Display this help message
        \\  -v, --version              Display version
        \\
        \\Examples:
        \\  zlbench http://192.168.2.148:8080/
        \\  zlbench run -D -c 6000 http://192.168.2.148:8080/
        \\  zlbench ladder -D -g 5000,10000,20000 http://192.168.2.148:8080/
        \\  zlbench cluster status
        \\  zlbench cluster deploy
        \\  zlbench run -d 30s --timeseries run.csv http://127.0.0.1:8080/
        \\  zlbench init -o zlbench.toml
        \\
    );
}

pub fn printLadderHelp() void {
    writeStderr(
        \\zlbench ladder - Automated Concurrency Ladder Benchmark
        \\
        \\Usage:
        \\  zlbench ladder [options] [url]
        \\
        \\Options:
        \\  -D, --distributed          Run stepped ladder across all cluster nodes & VIPs
        \\  -g, --gradients <list>     Concurrency steps (comma-separated, default: 5k,10k,20k,30k,50k)
        \\  -d, --duration <time>      Duration per gradient step (e.g. 10s, 30s)
        \\      --cooldown <time>      Cooldown duration between steps (default: 5s)
        \\  -c, --connections <int>    Single step concurrency (when -g is not passed)
        \\  -t, --threads <int>        Worker threads count (default: CPU cores)
        \\  -s, --streams <int>        Streams per connection (H2 & H3)
        \\  -b, --bind <ip>            Source IPv4 address to bind
        \\  -p, --proto <h1|h2|h3>     Protocol choice (h1, h2, h3, auto)
        \\  -C, --config <file>        Config file path (default: zlbench.toml)
        \\      --latency              Print latency table per step
        \\      --repeat <int>         Repeat each step N times (default 3; min/max/stddev + 95% CI)
        \\      --keep-going           Keep running higher steps after an SLA failure
        \\      --json                 Output complete ladder report in JSON
        \\      --tolerate-errors      Relax fail-closed gating on errors
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printSoakHelp() void {
    writeStderr(
        \\zlbench soak - Long-Running Stability Soak Benchmark
        \\
        \\Usage:
        \\  zlbench soak [options] [url]
        \\
        \\Options:
        \\  -D, --distributed          Run soak stability test across all cluster nodes & VIPs
        \\  -c, --connections <int>    Steady concurrency connections (default: 10000)
        \\  -d, --duration <time>      Total soak duration (e.g. 1h, 24h, 30m)
        \\      --interval <time>      Periodic sample interval (default: 60s)
        \\      --cooldown <time>      Cooldown duration
        \\      --max-steps <int>      Adaptive search step limit (adaptive only)
        \\  -t, --threads <int>        Worker threads count
        \\  -s, --streams <int>        Streams per connection (H2 & H3)
        \\  -b, --bind <ip>            Source IPv4 address to bind
        \\  -p, --proto <h1|h2|h3>     Protocol choice
        \\  -C, --config <file>        Config file path (default: zlbench.toml)
        \\      --json                 Output soak report in JSON
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printBaselineHelp() void {
    writeStderr(
        \\zlbench baseline - SLA Baseline Regression Verification Gate
        \\
        \\Usage:
        \\  zlbench baseline check <result.json> [--baseline <baseline.json>] [-C zlbench.toml]
        \\  zlbench baseline capture <result.json> [-o baseline.json]
        \\
        \\Actions:
        \\  check      Compare current test results against baseline SLA thresholds (fail-closed exit code)
        \\  capture    Save result JSON as new baseline reference file
        \\
        \\Options:
        \\  -b, --baseline <file>      Baseline JSON file path (default: baseline.json)
        \\  -o, --output <file>        Output file path for capture action (default: baseline.json)
        \\  -C, --config <file>        Load custom thresholds from zlbench.toml
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printClusterHelp() void {
    writeStderr(
        \\zlbench cluster - Multi-Node Distributed Cluster Orchestrator
        \\
        \\Usage:
        \\  zlbench cluster status                   Check cluster nodes health, SSH probe latency (not network RTT), version & VIPs
        \\  zlbench cluster deploy [bin_path]        Deploy local zlbench binary to remote nodes via SCP
        \\  zlbench cluster info                     Display cluster topology and configured endpoints
        \\
        \\Options:
        \\  -C, --config <file>        Config file path (default: zlbench.toml)
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printCapacityHelp() void {
    writeStderr(
        \\zlbench capacity - Connection Capacity Scalability Benchmark (C10K -> C100K+)
        \\
        \\Usage:
        \\  zlbench capacity [options] [url]
        \\
        \\Options:
        \\  -s, --scenario <a|b|c|all> Scenario: a (Idle), b (Keep-Alive), c (Saturation), all
        \\  -c, --connections <int>    Target concurrent connections (default: 5000)
        \\  -d, --duration <time>      Holding duration (default: 10s)
        \\      --interval <time>      Heartbeat interval for Scenario B (default: 5s)
        \\  -D, --distributed          Run distributed across all cluster endpoints & VIPs
        \\  -b, --bind <ip>            Source IPv4 address to bind
        \\  -C, --config <file>        Config file path (default: zlbench.toml)
        \\      --json                 Output capacity report in JSON
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printDoctorHelp() void {
    writeStderr(
        \\zlbench doctor - System Environment & Hardware Health Doctor
        \\
        \\Usage:
        \\  zlbench doctor [options]
        \\
        \\Options:
        \\  -i, --iface <name>         Network interface to diagnose (default: from config)
        \\  -D, --distributed          Run distributed health check across all cluster nodes
        \\  -C, --config <file>        Config file path (default: zlbench.toml)
        \\      --json                 Output diagnostic matrix in JSON
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printChaosHelp() void {
    writeStderr(
        \\zlbench chaos - Protocol Stack Fault Injection & Self-Healing Verification
        \\
        \\Usage:
        \\  zlbench chaos [options] [url]
        \\
        \\Options:
        \\      --type <kill|stall>    Chaos type: kill (abrupt RST close) or stall (idle burst)
        \\  -c, --connections <int>    Concurrent connections to inject (default: 500)
        \\  -b, --bind <ip>            Source IPv4 address to bind
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn printReportHelp() void {
    writeStderr(
        \\zlbench report - Reporting, Visualization & Metrics Exporter
        \\
        \\Usage:
        \\  zlbench report [options] [input.json]
        \\
        \\Options:
        \\      --html <file.html>          Generate standalone interactive HTML report
        \\      --export-prometheus <file>  Export Prometheus OpenMetrics text format
        \\      --prom <file.prom>          Alias for --export-prometheus
        \\      --markdown <file.md>        Export GitHub/GitLab PR summary markdown
        \\      --md <file.md>              Alias for --markdown
        \\      --grafana-dashboard         Output pre-configured Grafana Dashboard JSON
        \\  -h, --help                      Show this help message
        \\
    );
}

pub fn printAdaptiveHelp() void {
    writeStderr(
        \\zlbench adaptive - Autonomous Closed-Loop Load Shaping & Knee-Point Engine
        \\
        \\Usage:
        \\  zlbench adaptive [options] [url]
        \\
        \\Options:
        \\      --init-concurrency <int> Starting concurrency (default: 100)
        \\      --max-concurrency <int>  Maximum concurrency search ceiling (default: 20000)
        \\      --step-duration <time>   Probe duration per step (default: 2s)
        \\      --sla-p99 <time/ms>      Maximum permissible P99 latency boundary (default: 50ms)
        \\      --backoff <float>        Multiplicative backoff ratio on degradation (default: 0.75)
        \\      --cooldown <time>        Cooldown duration between probing steps (default: 1s)
        \\  -D, --distributed            Run adaptive load shaping across all cluster nodes & VIPs
        \\  -C, --config <file>          Config file path (default: zlbench.toml)
        \\      --html <file.html>       Export standalone interactive HTML report
        \\      --prom <file.prom>       Export Prometheus OpenMetrics text format
        \\      --md <file.md>           Export CI/CD PR summary markdown
        \\      --json                   Output complete adaptive analysis in JSON
        \\  -h, --help                   Show this help message
        \\
    );
}

pub fn printUiHelp() void {
    writeStderr(
        \\zlbench ui - Embedded Real-Time Interactive Web Console
        \\
        \\Usage:
        \\  zlbench ui [options]
        \\  zlbench web [options]
        \\
        \\Options:
        \\      --port <int>             HTTP listen port (default: 8091)
        \\      --host <ip>              HTTP listen host address (default: 127.0.0.1; external binds require ZLBENCH_API_TOKEN)
        \\  -C, --config <file>          Default config file to load (default: zlbench.toml)
        \\  -h, --help                   Show this help message
        \\
    );
}

pub fn printAgentHelp() void {
    writeStderr(
        \\zlbench agent - Standalone Lightweight Daemon Agent for 500+ Node Cluster Scale
        \\
        \\Usage:
        \\  zlbench agent [options]
        \\
        \\Options:
        \\      --port <int>             Agent RPC listen port (default: 9091)
        \\      --host <ip>              Agent RPC listen host (default: 127.0.0.1; external binds require ZLBENCH_API_TOKEN)
        \\      --max-tasks <int>        Concurrent benchmark tasks this agent accepts (default: 1, max: 16; env ZLBENCH_AGENT_MAX_TASKS; over the limit dispatch gets HTTP 429)
        \\  -h, --help                   Show this help message
        \\
    );
}
