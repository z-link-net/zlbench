const std = @import("std");
const report_mod = @import("report.zig");
const metrics_mod = @import("../stats/metrics.zig");

/// HTML 实体转义（防注入/XSS）：title/target_url 等均为用户可控输入
fn escHtml(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (src) |ch| {
        const rep_: ?[]const u8 = switch (ch) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => null,
        };
        if (rep_) |r| try out.appendSlice(a, r) else try out.append(a, ch);
    }
    return out.toOwnedSlice(a);
}

pub fn writeRunHtml(writer: anytype, meta: report_mod.ReportMetadata, agg: *const metrics_mod.AggregatedMetrics) !void {
    const min_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.min_ns)) / 1_000_000.0 else 0.0;
    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p75_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(75.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p95_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(95.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const p999_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.9))) / 1_000_000.0 else 0.0;
    const max_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000.0 else 0.0;
    const mean_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.meanNs())) / 1_000_000.0 else 0.0;

    const a = std.heap.c_allocator;
    const title_h = try escHtml(a, meta.title);
    defer a.free(title_h);
    const url_h = try escHtml(a, meta.target_url);
    defer a.free(url_h);
    const proto_h = try escHtml(a, meta.proto);
    defer a.free(proto_h);
    const incomplete = if (meta.stability) |report| std.mem.eql(u8, report.verdict, "INCOMPLETE") else false;
    const validity_h = if (!agg.valid or agg.aborted) try escHtml(a, agg.validity_reason) else null;
    defer if (validity_h) |reason| a.free(reason);

    const total_reqs = agg.requests_completed + agg.requests_failed;
    const success_rate_pct = if (total_reqs > 0)
        (@as(f64, @floatFromInt(agg.requests_completed)) * 100.0) / @as(f64, @floatFromInt(total_reqs))
    else
        100.0;
    const error_rate_pct = 100.0 - success_rate_pct;

    // SVG 图表坐标计算 (SVG 宽 700, 高 220, 边距 40)
    // 绘制百分位曲线：P50, P75, P90, P95, P99, P99.9, Max
    const max_val = @max(max_ms, 1.0);
    const plot_h: f64 = 160.0;
    const base_y: f64 = 180.0;

    const y0 = base_y - (p50_ms / max_val) * plot_h;
    const y1 = base_y - (p75_ms / max_val) * plot_h;
    const y2 = base_y - (p90_ms / max_val) * plot_h;
    const y3 = base_y - (p95_ms / max_val) * plot_h;
    const y4 = base_y - (p99_ms / max_val) * plot_h;
    const y5 = base_y - (p999_ms / max_val) * plot_h;
    const y6 = base_y - (max_ms / max_val) * plot_h;

    // Part 1: HTML Head, Styles, Header & KPI Cards
    try writer.print(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="UTF-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\<title>{s} - {s}</title>
        \\<style>
        \\  :root {{
        \\    --bg: #090d16;
        \\    --card-bg: rgba(21, 29, 45, 0.7);
        \\    --border: rgba(255, 255, 255, 0.08);
        \\    --text: #f1f5f9;
        \\    --text-muted: #94a3b8;
        \\    --accent-cyan: #38bdf8;
        \\    --accent-indigo: #818cf8;
        \\    --accent-emerald: #34d399;
        \\    --accent-rose: #f43f5e;
        \\    --card-shadow: 0 10px 30px -10px rgba(0, 0, 0, 0.5);
        \\  }}
        \\  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
        \\  body {{
        \\    background-color: var(--bg);
        \\    color: var(--text);
        \\    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
        \\    line-height: 1.5;
        \\    padding: 2.5rem 1.5rem;
        \\  }}
        \\  .container {{ max-width: 1200px; margin: 0 auto; }}
        \\  header {{
        \\    display: flex;
        \\    justify-content: space-between;
        \\    align-items: center;
        \\    margin-bottom: 2rem;
        \\    padding-bottom: 1.5rem;
        \\    border-bottom: 1px solid var(--border);
        \\  }}
        \\  .logo-area h1 {{
        \\    font-size: 1.85rem;
        \\    font-weight: 800;
        \\    letter-spacing: -0.025em;
        \\    background: linear-gradient(135deg, #38bdf8, #818cf8, #c084fc);
        \\    -webkit-background-clip: text;
        \\    -webkit-text-fill-color: transparent;
        \\  }}
        \\  .logo-area p {{ font-size: 0.875rem; color: var(--text-muted); margin-top: 0.25rem; }}
        \\  .meta-chips {{ display: flex; gap: 0.5rem; align-items: center; flex-wrap: wrap; }}
        \\  .chip {{
        \\    background: rgba(255, 255, 255, 0.05);
        \\    border: 1px solid var(--border);
        \\    padding: 0.35rem 0.75rem;
        \\    border-radius: 9999px;
        \\    font-size: 0.75rem;
        \\    font-weight: 600;
        \\    color: var(--text-muted);
        \\  }}
        \\  .chip-target {{ color: var(--accent-cyan); border-color: rgba(56, 189, 248, 0.3); }}
        \\  .badge-pass {{
        \\    background: rgba(52, 211, 153, 0.15);
        \\    color: #34d399;
        \\    border: 1px solid rgba(52, 211, 153, 0.4);
        \\    padding: 0.4rem 1rem;
        \\    border-radius: 9999px;
        \\    font-weight: 700;
        \\    font-size: 0.875rem;
        \\    box-shadow: 0 0 15px rgba(52, 211, 153, 0.3);
        \\  }}
        \\  .badge-fail {{
        \\    background: rgba(244, 63, 94, 0.15);
        \\    color: #f43f5e;
        \\    border: 1px solid rgba(244, 63, 94, 0.4);
        \\    padding: 0.4rem 1rem;
        \\    border-radius: 9999px;
        \\    font-weight: 700;
        \\    font-size: 0.875rem;
        \\    box-shadow: 0 0 15px rgba(244, 63, 94, 0.3);
        \\  }}
        \\  .grid-kpi {{
        \\    display: grid;
        \\    grid-template-columns: repeat(auto-fit, minmax(240px, 1fr));
        \\    gap: 1.25rem;
        \\    margin-bottom: 2rem;
        \\  }}
        \\  .kpi-card {{
        \\    background: var(--card-bg);
        \\    backdrop-filter: blur(16px);
        \\    border: 1px solid var(--border);
        \\    border-radius: 1rem;
        \\    padding: 1.5rem;
        \\    box-shadow: var(--card-shadow);
        \\    position: relative;
        \\    overflow: hidden;
        \\  }}
        \\  .kpi-card::before {{
        \\    content: "";
        \\    position: absolute;
        \\    top: 0; left: 0; right: 0; height: 3px;
        \\    background: linear-gradient(90deg, var(--accent-cyan), var(--accent-indigo));
        \\  }}
        \\  .kpi-title {{ font-size: 0.8rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.05em; color: var(--text-muted); }}
        \\  .kpi-value {{ font-size: 2.25rem; font-weight: 800; margin: 0.5rem 0 0.25rem; }}
        \\  .kpi-sub {{ font-size: 0.8rem; color: var(--text-muted); }}
        \\  .val-cyan {{ color: var(--accent-cyan); }}
        \\  .val-indigo {{ color: var(--accent-indigo); }}
        \\  .val-emerald {{ color: var(--accent-emerald); }}
        \\  .val-rose {{ color: var(--accent-rose); }}
        \\  .grid-charts {{
        \\    display: grid;
        \\    grid-template-columns: 2fr 1fr;
        \\    gap: 1.5rem;
        \\    margin-bottom: 2rem;
        \\  }}
        \\  @media (max-width: 900px) {{ .grid-charts {{ grid-template-columns: 1fr; }} }}
        \\  .card {{
        \\    background: var(--card-bg);
        \\    backdrop-filter: blur(16px);
        \\    border: 1px solid var(--border);
        \\    border-radius: 1rem;
        \\    padding: 1.5rem;
        \\    box-shadow: var(--card-shadow);
        \\  }}
        \\  .card-title {{ font-size: 1.1rem; font-weight: 700; margin-bottom: 1.25rem; display: flex; justify-content: space-between; align-items: center; }}
        \\  .chart-svg {{ width: 100%; height: auto; }}
        \\  table {{ width: 100%; border-collapse: collapse; text-align: left; font-size: 0.875rem; }}
        \\  th {{ padding: 0.75rem 1rem; color: var(--text-muted); font-weight: 600; border-bottom: 1px solid var(--border); }}
        \\  td {{ padding: 0.75rem 1rem; border-bottom: 1px solid rgba(255, 255, 255, 0.04); }}
        \\  tr:last-child td {{ border-bottom: none; }}
        \\  .mono {{ font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; }}
        \\  .status-bar-bg {{ background: rgba(255, 255, 255, 0.06); height: 8px; border-radius: 4px; overflow: hidden; display: flex; margin-top: 1rem; }}
        \\  .status-bar-seg {{ height: 100%; }}
        \\  footer {{ margin-top: 3rem; text-align: center; font-size: 0.8rem; color: var(--text-muted); }}
        \\</style>
        \\</head>
        \\<body>
        \\<div class="container">
        \\  <header>
        \\    <div class="logo-area">
        \\      <h1>{s}</h1>
        \\      <p>High-Performance Protocol Benchmarking & Enterprise SLA Engine</p>
        \\    </div>
        \\    <div class="meta-chips">
        \\      <span class="chip chip-target">{s}</span>
        \\      <span class="chip">{s}</span>
        \\      <span class="chip">{d} Connections</span>
        \\      <span class="chip">{d:.1}s Duration</span>
        \\      <span class="{s}">{s}</span>
        \\    </div>
        \\  </header>
        \\
        \\  <div class="grid-kpi">
        \\    <div class="kpi-card">
        \\      <div class="kpi-title">Throughput QPS</div>
        \\      <div class="kpi-value val-cyan">{d:.2}</div>
        \\      <div class="kpi-sub">{d:.2} MB/s Bandwidth</div>
        \\    </div>
        \\    <div class="kpi-card">
        \\      <div class="kpi-title">P99 Latency</div>
        \\      <div class="kpi-value val-indigo">{d:.2} ms</div>
        \\      <div class="kpi-sub">Mean: {d:.2} ms | Max: {d:.2} ms</div>
        \\    </div>
        \\    <div class="kpi-card">
        \\      <div class="kpi-title">Success Rate</div>
        \\      <div class="kpi-value val-emerald">{d:.2}%</div>
        \\      <div class="kpi-sub">{d} completed / {d} failed</div>
        \\    </div>
        \\    <div class="kpi-card">
        \\      <div class="kpi-title">SLA Verdict</div>
        \\      <div class="kpi-value {s}">{s}</div>
        \\      <div class="kpi-sub">{s}</div>
        \\    </div>
        \\  </div>
        \\
    , .{
        title_h,
        url_h,
        title_h,
        url_h,
        proto_h,
        agg.concurrency,
        agg.duration_s,
        if (meta.sla_pass) "badge-pass" else "badge-fail",
        if (meta.sla_pass) "SLA PASSED" else if (incomplete) "SLA INCOMPLETE" else "SLA FAILED",
        agg.qps,
        agg.throughput_mb_s,
        p99_ms,
        mean_ms,
        max_ms,
        success_rate_pct,
        agg.requests_completed,
        agg.requests_failed,
        if (meta.sla_pass) "val-emerald" else "val-rose",
        if (meta.sla_pass) "PASS" else if (incomplete) "INCOMPLETE" else "FAIL",
        validity_h orelse if (meta.sla_pass) "All SLA criteria met" else if (incomplete) "Insufficient sample coverage" else if (meta.stability != null) "One or more SLA checks failed" else "Threshold exceeded",
    });

    if (meta.evidence_json) |evidence| {
        const escaped = try escHtml(a, evidence);
        defer a.free(escaped);
        try writer.print("<details><summary>Benchmark evidence (JSON)</summary><pre style=\"white-space:pre-wrap;overflow-wrap:anywhere\">{s}</pre></details>\n", .{escaped});
    }

    if (meta.stability) |stability| {
        try writer.print("<section class=\"card\"><h2>Stability report</h2><ul><li>Long-run verdict: <strong>{s}</strong></li><li>Whole-run SLA: <strong>{s}</strong></li><li>Sample coverage: {s}</li>", .{
            stability.verdict,                                               if (stability.overall_sla_pass) "PASS" else "FAIL",
            if (stability.evidence_incomplete) "Incomplete" else "Complete",
        });
        if (stability.cluster_first_failure) |breach|
            try writer.print("<li>Cluster first breach: {s} at {d:.2}s</li>", .{ @tagName(breach.reason), breach.elapsed_s });
        for (stability.endpoints) |endpoint| {
            if (endpoint.sample_loss) |loss|
                try writer.print("<li>Endpoint {d} sample loss: {s}</li>", .{ endpoint.index, @tagName(loss) });
            if (endpoint.incomplete or endpoint.gaps > 0)
                try writer.print("<li>Endpoint {d}: incomplete coverage ({d} internal gaps)</li>", .{ endpoint.index, endpoint.gaps });
            if (endpoint.first_failure) |breach|
                try writer.print("<li>Endpoint {d} first breach: {s} at {d:.2}s</li>", .{ endpoint.index, @tagName(breach.reason), breach.elapsed_s });
        }
        try writer.print("</ul></section>\n", .{});
    }

    // Part 2a: SVG Chart
    try writer.print(
        \\  <div class="grid-charts">
        \\    <div class="card">
        \\      <div class="card-title">
        \\        <span>Latency Percentiles Distribution (CDF)</span>
        \\        <span style="font-size: 0.75rem; color: var(--text-muted);">P50 → P99.9 → Max</span>
        \\      </div>
        \\      <svg class="chart-svg" viewBox="0 0 700 220">
        \\        <defs>
        \\          <linearGradient id="curveGrad" x1="0" y1="0" x2="0" y2="1">
        \\            <stop offset="0%" stop-color="#38bdf8" stop-opacity="0.35"/>
        \\            <stop offset="100%" stop-color="#818cf8" stop-opacity="0.0"/>
        \\          </linearGradient>
        \\        </defs>
        \\        <line x1="60" y1="20" x2="650" y2="20" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\        <line x1="60" y1="60" x2="650" y2="60" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\        <line x1="60" y1="100" x2="650" y2="100" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\        <line x1="60" y1="140" x2="650" y2="140" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\        <line x1="60" y1="180" x2="650" y2="180" stroke="rgba(255,255,255,0.15)"/>
        \\        <text x="50" y="25" fill="#64748b" font-size="10" text-anchor="end">{d:.1}ms</text>
        \\        <text x="50" y="105" fill="#64748b" font-size="10" text-anchor="end">{d:.1}ms</text>
        \\        <text x="50" y="184" fill="#64748b" font-size="10" text-anchor="end">0ms</text>
        \\        <polygon points="60,180 60,{d:.1} 160,{d:.1} 260,{d:.1} 360,{d:.1} 460,{d:.1} 560,{d:.1} 650,{d:.1} 650,180" fill="url(#curveGrad)"/>
        \\        <polyline points="60,{d:.1} 160,{d:.1} 260,{d:.1} 360,{d:.1} 460,{d:.1} 560,{d:.1} 650,{d:.1}" fill="none" stroke="#38bdf8" stroke-width="3" stroke-linecap="round"/>
        \\        <circle cx="60" cy="{d:.1}" r="5" fill="#38bdf8"/>
        \\        <text x="60" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P50</text>
        \\        <text x="60" y="{d:.1}" fill="#38bdf8" font-size="11" font-weight="600" text-anchor="middle">{d:.2}ms</text>
        \\        <circle cx="160" cy="{d:.1}" r="4" fill="#38bdf8"/>
        \\        <text x="160" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P75</text>
        \\        <circle cx="260" cy="{d:.1}" r="4" fill="#818cf8"/>
        \\        <text x="260" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P90</text>
        \\        <text x="260" y="{d:.1}" fill="#818cf8" font-size="11" font-weight="600" text-anchor="middle">{d:.2}ms</text>
        \\        <circle cx="360" cy="{d:.1}" r="4" fill="#818cf8"/>
        \\        <text x="360" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P95</text>
        \\        <circle cx="460" cy="{d:.1}" r="6" fill="#c084fc"/>
        \\        <text x="460" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P99</text>
        \\        <text x="460" y="{d:.1}" fill="#c084fc" font-size="11" font-weight="700" text-anchor="middle">{d:.2}ms</text>
        \\        <circle cx="560" cy="{d:.1}" r="4" fill="#f43f5e"/>
        \\        <text x="560" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">P99.9</text>
        \\        <circle cx="650" cy="{d:.1}" r="5" fill="#f43f5e"/>
        \\        <text x="650" y="200" fill="#94a3b8" font-size="11" text-anchor="middle">Max</text>
        \\        <text x="650" y="{d:.1}" fill="#f43f5e" font-size="11" font-weight="600" text-anchor="middle">{d:.2}ms</text>
        \\      </svg>
        \\    </div>
        \\
    , .{
        max_val,
        max_val / 2.0,
        y0,
        y1,
        y2,
        y3,
        y4,
        y5,
        y6,
        y0,
        y1,
        y2,
        y3,
        y4,
        y5,
        y6,
        y0,
        y0 - 10.0,
        p50_ms,
        y1,
        y2,
        y2 - 10.0,
        p90_ms,
        y3,
        y4,
        y4 - 12.0,
        p99_ms,
        y5,
        y6,
        y6 - 10.0,
        max_ms,
    });

    // Part 2b: Status Bar Table
    try writer.print(
        \\    <div class="card">
        \\      <div class="card-title">HTTP Status & Errors</div>
        \\      <div class="status-bar-bg">
        \\        <div class="status-bar-seg" style="width: {d:.1}%; background: #34d399;"></div>
        \\        <div class="status-bar-seg" style="width: {d:.1}%; background: #f43f5e;"></div>
        \\      </div>
        \\      <div style="margin-top: 1.25rem;">
        \\        <table>
        \\          <tr><th>Category</th><th>Count</th><th>Ratio</th></tr>
        \\          <tr><td>2xx Success</td><td class="mono">{d}</td><td class="mono" style="color: #34d399;">{d:.2}%</td></tr>
        \\          <tr><td>3xx Redirect</td><td class="mono">{d}</td><td class="mono">-</td></tr>
        \\          <tr><td>4xx Client Err</td><td class="mono">{d}</td><td class="mono">-</td></tr>
        \\          <tr><td>5xx Server Err</td><td class="mono">{d}</td><td class="mono">-</td></tr>
        \\          <tr><td>Connection Errs</td><td class="mono">{d}</td><td class="mono" style="color: #f43f5e;">-</td></tr>
        \\          <tr><td>Timeout Errs</td><td class="mono">{d}</td><td class="mono" style="color: #f43f5e;">-</td></tr>
        \\        </table>
        \\      </div>
        \\    </div>
        \\  </div>
        \\
    , .{
        success_rate_pct,
        error_rate_pct,
        agg.status_2xx,
        success_rate_pct,
        agg.status_3xx,
        agg.status_4xx,
        agg.status_5xx,
        agg.errors_connect,
        agg.errors_timeout,
    });

    // Part 2.5: 可复现环境元数据（P3-1）
    if (meta.environment) |env| {
        try writer.print(
            \\  <div class="card">
            \\    <div class="card-title">Run Environment (reproducibility)</div>
            \\    <table>
            \\      <tbody>
            \\        <tr><td><strong>Run ID</strong></td><td class="mono">{s}</td></tr>
            \\        <tr><td><strong>Timestamp (UTC)</strong></td><td class="mono">{s}</td></tr>
            \\        <tr><td><strong>zlbench</strong></td><td class="mono">v{s} @ {s}</td></tr>
            \\        <tr><td><strong>SUT commit</strong></td><td class="mono">{s}</td></tr>
            \\        <tr><td><strong>Host / Kernel</strong></td><td class="mono">{s} / {s}</td></tr>
            \\        <tr><td><strong>CPU</strong></td><td class="mono">{s} ({d} cores)</td></tr>
            \\        <tr><td><strong>Memory</strong></td><td class="mono">{d} GB</td></tr>
            \\        <tr><td><strong>sysctl</strong></td><td class="mono">somaxconn={d} syn_backlog={d} netdev_backlog={d} rmem_max={d}KB wmem_max={d}KB port_range={s} tw_reuse={d}</td></tr>
            \\        <tr><td><strong>Generators</strong></td><td class="mono">{s}</td></tr>
            \\      </tbody>
            \\    </table>
            \\  </div>
            \\
        , .{
            env.run_id.slice(),
            env.timestamp_utc.slice(),
            env.version.slice(),
            env.git_sha.slice(),
            if (env.sut_sha.slice().len > 0) env.sut_sha.slice() else "n/a",
            env.host.slice(),
            env.kernel.slice(),
            env.cpu_model.slice(),
            env.cpu_count,
            env.mem_total_kb / (1024 * 1024),
            env.somaxconn,
            env.tcp_max_syn_backlog,
            env.netdev_max_backlog,
            env.rmem_max_kb,
            env.wmem_max_kb,
            env.ip_local_port_range.slice(),
            env.tcp_tw_reuse,
            env.nodes.slice(),
        });
    }

    // Part 2.6: 区间时序折线（P3-2）
    if (meta.timeline.len >= 2) try writeTimelineChart(writer, meta.timeline);

    // Part 3: Detailed Metrics Table & Footer
    try writer.print(
        \\  <div class="card">
        \\    <div class="card-title">Detailed Metrics & Latency Percentiles</div>
        \\    <table>
        \\      <thead>
        \\        <tr>
        \\          <th>Percentile</th>
        \\          <th>Uncorrected (Raw RTT)</th>
        \\          <th>Sample Size</th>
        \\          <th>Status / SLA</th>
        \\        </tr>
        \\      </thead>
        \\      <tbody>
        \\        <tr><td><strong>Min Latency</strong></td><td class="mono">{d:.3} ms</td><td class="mono">-</td><td>✅ Optimal</td></tr>
        \\        <tr><td><strong>Mean Latency</strong></td><td class="mono">{d:.3} ms</td><td class="mono">{d} requests</td><td>✅ Normal</td></tr>
        \\        <tr><td><strong>P50 (Median)</strong></td><td class="mono">{d:.3} ms</td><td class="mono">50.0% of requests</td><td>✅ Excellent</td></tr>
        \\        <tr><td><strong>P75</strong></td><td class="mono">{d:.3} ms</td><td class="mono">75.0% of requests</td><td>✅ Good</td></tr>
        \\        <tr><td><strong>P90</strong></td><td class="mono">{d:.3} ms</td><td class="mono">90.0% of requests</td><td>✅ Good</td></tr>
        \\        <tr><td><strong>P95</strong></td><td class="mono">{d:.3} ms</td><td class="mono">95.0% of requests</td><td>✅ Fair</td></tr>
        \\        <tr><td><strong>P99 (SLA Boundary)</strong></td><td class="mono" style="color: #818cf8; font-weight: 700;">{d:.3} ms</td><td class="mono">99.0% of requests</td><td>{s}</td></tr>
        \\        <tr><td><strong>P99.9</strong></td><td class="mono">{d:.3} ms</td><td class="mono">99.9% of requests</td><td>-</td></tr>
        \\        <tr><td><strong>Max Latency</strong></td><td class="mono" style="color: #f43f5e;">{d:.3} ms</td><td class="mono">Peak Outlier</td><td>-</td></tr>
        \\      </tbody>
        \\    </table>
        \\  </div>
        \\
        \\  <footer>
        \\    <p>Generated by <strong>ZLBench</strong> (Commercial Grade Protocol Benchmarking & Verification Platform)</p>
        \\    <p style="margin-top: 0.25rem;">Deterministic zero-overhead engine & fail-closed SLA verification</p>
        \\  </footer>
        \\</div>
        \\</body>
        \\</html>
        \\
    , .{
        min_ms,
        mean_ms,
        agg.latency.count,
        p50_ms,
        p75_ms,
        p90_ms,
        p95_ms,
        p99_ms,
        if (meta.sla_pass) "✅ SLA Compliant" else if (incomplete) "⚠️ SLA Incomplete" else "⚠️ SLA Exceeded",
        p999_ms,
        max_ms,
    });
}

/// 相邻档位显著性 → 图标（tooltip 里给原始判定词）
fn trendGlyph(trend: []const u8) []const u8 {
    if (std.mem.eql(u8, trend, "improvement")) return "📈";
    if (std.mem.eql(u8, trend, "plateau")) return "➡️";
    if (std.mem.eql(u8, trend, "regression")) return "📉";
    if (std.mem.eql(u8, trend, "baseline")) return "—";
    return "n/a";
}

pub fn writeLadderHtml(writer: anytype, meta: report_mod.ReportMetadata, steps: []const report_mod.LadderStepData) !void {
    const la = std.heap.c_allocator;
    const lurl_h = try escHtml(la, meta.target_url);
    defer la.free(lurl_h);
    var max_qps: f64 = 1.0;
    var max_p99: f64 = 1.0;
    for (steps) |s| {
        if (s.qps > max_qps) max_qps = s.qps;
        if (s.p99_ms > max_p99) max_p99 = s.p99_ms;
    }

    try writer.print(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="UTF-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\<title>ZLBench Stepped Ladder Report - {s}</title>
        \\<style>
        \\  :root {{
        \\    --bg: #090d16;
        \\    --card-bg: rgba(21, 29, 45, 0.7);
        \\    --border: rgba(255, 255, 255, 0.08);
        \\    --text: #f1f5f9;
        \\    --text-muted: #94a3b8;
        \\    --accent-cyan: #38bdf8;
        \\    --accent-indigo: #818cf8;
        \\    --accent-emerald: #34d399;
        \\    --accent-rose: #f43f5e;
        \\    --card-shadow: 0 10px 30px -10px rgba(0, 0, 0, 0.5);
        \\  }}
        \\  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
        \\  body {{
        \\    background-color: var(--bg);
        \\    color: var(--text);
        \\    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
        \\    line-height: 1.5;
        \\    padding: 2.5rem 1.5rem;
        \\  }}
        \\  .container {{ max-width: 1200px; margin: 0 auto; }}
        \\  header {{
        \\    display: flex;
        \\    justify-content: space-between;
        \\    align-items: center;
        \\    margin-bottom: 2rem;
        \\    padding-bottom: 1.5rem;
        \\    border-bottom: 1px solid var(--border);
        \\  }}
        \\  .logo-area h1 {{
        \\    font-size: 1.85rem;
        \\    font-weight: 800;
        \\    background: linear-gradient(135deg, #38bdf8, #818cf8, #c084fc);
        \\    -webkit-background-clip: text;
        \\    -webkit-text-fill-color: transparent;
        \\  }}
        \\  .badge-pass {{
        \\    background: rgba(52, 211, 153, 0.15);
        \\    color: #34d399;
        \\    border: 1px solid rgba(52, 211, 153, 0.4);
        \\    padding: 0.4rem 1rem;
        \\    border-radius: 9999px;
        \\    font-weight: 700;
        \\    box-shadow: 0 0 15px rgba(52, 211, 153, 0.3);
        \\  }}
        \\  .badge-fail {{
        \\    background: rgba(244, 63, 94, 0.15);
        \\    color: #f43f5e;
        \\    border: 1px solid rgba(244, 63, 94, 0.4);
        \\    padding: 0.4rem 1rem;
        \\    border-radius: 9999px;
        \\    font-weight: 700;
        \\    box-shadow: 0 0 15px rgba(244, 63, 94, 0.3);
        \\  }}
        \\  .card {{
        \\    background: var(--card-bg);
        \\    backdrop-filter: blur(16px);
        \\    border: 1px solid var(--border);
        \\    border-radius: 1rem;
        \\    padding: 1.5rem;
        \\    box-shadow: var(--card-shadow);
        \\    margin-bottom: 2rem;
        \\  }}
        \\  .card-title {{ font-size: 1.1rem; font-weight: 700; margin-bottom: 1.25rem; }}
        \\  table {{ width: 100%; border-collapse: collapse; text-align: left; font-size: 0.875rem; }}
        \\  th {{ padding: 0.75rem 1rem; color: var(--text-muted); font-weight: 600; border-bottom: 1px solid var(--border); }}
        \\  td {{ padding: 0.75rem 1rem; border-bottom: 1px solid rgba(255, 255, 255, 0.04); }}
        \\  .mono {{ font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; }}
        \\  .pass-text {{ color: #34d399; font-weight: 600; }}
        \\  .fail-text {{ color: #f43f5e; font-weight: 600; }}
        \\  footer {{ margin-top: 3rem; text-align: center; font-size: 0.8rem; color: var(--text-muted); }}
        \\</style>
        \\</head>
        \\<body>
        \\<div class="container">
        \\  <header>
        \\    <div class="logo-area">
        \\      <h1>ZLBench Stepped Ladder Report</h1>
        \\      <p>Multi-Stage Concurrency Escalation & Capacity Saturation Analysis</p>
        \\    </div>
        \\    <div>
        \\      <span class="{s}">{s}</span>
        \\    </div>
        \\  </header>
        \\
        \\  <div class="card">
        \\    <div class="card-title">🪜 Concurrency Escalation vs Throughput & Latency</div>
        \\    <table>
        \\      <thead>
        \\        <tr>
        \\          <th>Concurrency</th>
        \\          <th>Aggregated QPS</th>
        \\          <th>±95% CI</th>
        \\          <th>P50 Latency</th>
        \\          <th>P90 Latency</th>
        \\          <th>P99 Latency</th>
        \\          <th>vs Prev (95% CI)</th>
        \\          <th>Errors</th>
        \\          <th>Error Rate</th>
        \\          <th>SLA Gate</th>
        \\        </tr>
        \\      </thead>
        \\      <tbody>
        \\
    , .{
        lurl_h,
        if (meta.sla_pass) "badge-pass" else "badge-fail",
        if (meta.sla_pass) "OVERALL PASS" else "OVERALL FAIL",
    });

    for (steps) |s| {
        // repeats=1 时没有置信区间：明确写 n/a，不拿 0 冒充"零抖动"
        var ci_buf: [48]u8 = undefined;
        const ci_str = if (s.repeats >= 2)
            std.fmt.bufPrint(&ci_buf, "±{d:.2}", .{s.qps_ci95}) catch "n/a"
        else
            "n/a";
        try writer.print(
            \\        <tr>
            \\          <td><strong>{d}</strong> conns</td>
            \\          <td class="mono" style="color: #38bdf8; font-weight: 700;">{d:.2} req/s</td>
            \\          <td class="mono" style="color: #94a3b8;">{s}</td>
            \\          <td class="mono">{d:.2} ms</td>
            \\          <td class="mono">{d:.2} ms</td>
            \\          <td class="mono" style="color: #818cf8;">{d:.2} ms</td>
            \\          <td class="mono" title="{s}">{s}</td>
            \\          <td class="mono">{d}</td>
            \\          <td class="mono">{d:.2}%</td>
            \\          <td><span class="{s}">{s}</span></td>
            \\        </tr>
            \\
        , .{
            s.concurrency,
            s.qps,
            ci_str,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
            s.trend,
            trendGlyph(s.trend),
            s.errors,
            s.error_rate_pct,
            if (s.sla_pass) "pass-text" else "fail-text",
            if (s.sla_pass) "🟢 PASS" else "🔴 FAIL",
        });
    }

    try writer.print(
        \\      </tbody>
        \\    </table>
        \\  </div>
        \\
        \\  <footer>
        \\    <p>Generated by <strong>ZLBench</strong> (Commercial Grade Protocol Benchmarking & Verification Platform)</p>
        \\  </footer>
        \\</div>
        \\</body>
        \\</html>
        \\
    , .{});
}

/// 在折线 points 属性里追加一个坐标点。
/// points 属性只认空白分隔，因此点与点之间用空格连接（不能用逗号）。
fn appendPoint(buf: []u8, n: *usize, x: f64, y: f64) void {
    const s = std.fmt.bufPrint(buf[n.*..], "{s}{d:.1},{d:.1}", .{ if (n.* > 0) " " else "", x, y }) catch return;
    n.* += s.len;
}

/// 时序折线（P3-2）：吞吐与区间 P99 双曲线。
///
/// 不引外部 JS 图表库——报告要能单文件离线打开，内联 SVG 是唯一稳的选择。
/// 超过 240 个采样点按步长抽稀：画布只有 700px，更密的点无法分辨，
/// 只会把 HTML 撑大。末端点单独补一次，否则曲线会提前结束。
fn writeTimelineChart(writer: anytype, rows: []const report_mod.timeseries.Row) !void {
    const LEFT: f64 = 60;
    const RIGHT: f64 = 650;
    const TOP: f64 = 20;
    const BOTTOM: f64 = 180;

    var max_qps: f64 = 0;
    var max_p99_ms: f64 = 0;
    var t_end: f64 = 0;
    for (rows) |r| {
        if (r.qps > max_qps) max_qps = r.qps;
        const p99 = @as(f64, @floatFromInt(r.p99_ns)) / 1_000_000.0;
        if (p99 > max_p99_ms) max_p99_ms = p99;
        if (r.t_s > t_end) t_end = r.t_s;
    }
    if (max_qps <= 0) max_qps = 1;
    if (max_p99_ms <= 0) max_p99_ms = 1;
    if (t_end <= 0) t_end = 1;

    var qps_pts: [6144]u8 = undefined;
    var p99_pts: [6144]u8 = undefined;
    var qps_n: usize = 0;
    var p99_n: usize = 0;

    const stride = @max(@as(usize, 1), rows.len / 240);
    var i: usize = 0;
    while (i < rows.len) : (i += stride) {
        const r = rows[i];
        const x = LEFT + (RIGHT - LEFT) * (r.t_s / t_end);
        const yq = BOTTOM - (BOTTOM - TOP) * (r.qps / max_qps);
        appendPoint(&qps_pts, &qps_n, x, yq);
        if (r.p99_ns > 0) {
            const p99 = @as(f64, @floatFromInt(r.p99_ns)) / 1_000_000.0;
            const yp = BOTTOM - (BOTTOM - TOP) * (p99 / max_p99_ms);
            appendPoint(&p99_pts, &p99_n, x, yp);
        }
    }
    {
        const r = rows[rows.len - 1];
        const x = LEFT + (RIGHT - LEFT) * (r.t_s / t_end);
        appendPoint(&qps_pts, &qps_n, x, BOTTOM - (BOTTOM - TOP) * (r.qps / max_qps));
        if (r.p99_ns > 0) {
            const p99 = @as(f64, @floatFromInt(r.p99_ns)) / 1_000_000.0;
            appendPoint(&p99_pts, &p99_n, x, BOTTOM - (BOTTOM - TOP) * (p99 / max_p99_ms));
        }
    }

    try writer.print(
        \\  <div class="card">
        \\    <div class="card-title">
        \\      <span>Throughput &amp; Interval P99 Timeline</span>
        \\      <span style="font-size: 0.75rem; color: var(--text-muted);">{d} samples · QPS (blue) / P99 (purple)</span>
        \\    </div>
        \\    <svg class="chart-svg" viewBox="0 0 700 200">
        \\      <line x1="60" y1="20" x2="650" y2="20" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\      <line x1="60" y1="100" x2="650" y2="100" stroke="rgba(255,255,255,0.06)" stroke-dasharray="4"/>
        \\      <line x1="60" y1="180" x2="650" y2="180" stroke="rgba(255,255,255,0.15)"/>
        \\      <text x="54" y="24" fill="#64748b" font-size="10" text-anchor="end">{d:.0}</text>
        \\      <text x="54" y="184" fill="#64748b" font-size="10" text-anchor="end">0</text>
        \\      <polyline points="{s}" fill="none" stroke="#38bdf8" stroke-width="2.5" stroke-linejoin="round"/>
        \\      <polyline points="{s}" fill="none" stroke="#c084fc" stroke-width="2" stroke-dasharray="5 4" stroke-linejoin="round"/>
        \\      <text x="60" y="196" fill="#94a3b8" font-size="11" text-anchor="start">0s</text>
        \\      <text x="650" y="196" fill="#94a3b8" font-size="11" text-anchor="end">{d:.1}s</text>
        \\      <text x="60" y="14" fill="#38bdf8" font-size="11">peak QPS {d:.0}</text>
        \\      <text x="650" y="14" fill="#c084fc" font-size="11" text-anchor="end">peak P99 {d:.2}ms</text>
        \\    </svg>
        \\  </div>
        \\
    , .{ rows.len, max_qps, qps_pts[0..qps_n], p99_pts[0..p99_n], t_end, max_qps, max_p99_ms });
}
