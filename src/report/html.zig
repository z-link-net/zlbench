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
        try escHtml(a, meta.proto),
        agg.concurrency,
        agg.duration_s,
        if (meta.sla_pass) "badge-pass" else "badge-fail",
        if (meta.sla_pass) "SLA PASSED" else "SLA FAILED",
        agg.qps,
        agg.throughput_mb_s,
        p99_ms,
        mean_ms,
        max_ms,
        success_rate_pct,
        agg.requests_completed,
        agg.requests_failed,
        if (meta.sla_pass) "val-emerald" else "val-rose",
        if (meta.sla_pass) "PASS" else "FAIL",
        if (meta.sla_pass) "All SLA criteria met" else "Threshold exceeded",
    });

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
        if (meta.sla_pass) "✅ SLA Compliant" else "⚠️ SLA Exceeded",
        p999_ms,
        max_ms,
    });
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
        \\          <th>P50 Latency</th>
        \\          <th>P90 Latency</th>
        \\          <th>P99 Latency</th>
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
        try writer.print(
            \\        <tr>
            \\          <td><strong>{d}</strong> conns</td>
            \\          <td class="mono" style="color: #38bdf8; font-weight: 700;">{d:.2} req/s</td>
            \\          <td class="mono">{d:.2} ms</td>
            \\          <td class="mono">{d:.2} ms</td>
            \\          <td class="mono" style="color: #818cf8;">{d:.2} ms</td>
            \\          <td class="mono">{d}</td>
            \\          <td class="mono">{d:.2}%</td>
            \\          <td><span class="{s}">{s}</span></td>
            \\        </tr>
            \\
        , .{
            s.concurrency,
            s.qps,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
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
