const std = @import("std");

/// 嵌入式暗黑玻璃拟态 WebUI 单页应用源码 (零外部 CDN / 零网络依赖)
pub const INDEX_HTML =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="UTF-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
    \\<title>ZLBench Enterprise Performance & Load Shaping Console</title>
    \\<style>
    \\  :root {
    \\    --bg-dark: #080c14;
    \\    --card-bg: rgba(21, 30, 48, 0.7);
    \\    --card-hover: rgba(28, 40, 64, 0.85);
    \\    --border: rgba(255, 255, 255, 0.08);
    \\    --border-glow: rgba(56, 189, 248, 0.4);
    \\    --text: #f1f5f9;
    \\    --text-muted: #94a3b8;
    \\    --cyan: #38bdf8;
    \\    --indigo: #818cf8;
    \\    --emerald: #34d399;
    \\    --rose: #f43f5e;
    \\    --amber: #fbbf24;
    \\  }
    \\  * { box-sizing: border-box; margin: 0; padding: 0; }
    \\  body {
    \\    background: radial-gradient(circle at 50% 0%, #151e33 0%, #080c14 70%);
    \\    background-color: var(--bg-dark);
    \\    color: var(--text);
    \\    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
    \\    min-height: 100vh;
    \\    padding: 1.5rem;
    \\    display: flex;
    \\    flex-direction: column;
    \\  }
    \\  .header {
    \\    display: flex;
    \\    justify-content: space-between;
    \\    align-items: center;
    \\    padding-bottom: 1.25rem;
    \\    border-bottom: 1px solid var(--border);
    \\    margin-bottom: 1.5rem;
    \\  }
    \\  .logo-title {
    \\    font-size: 1.6rem;
    \\    font-weight: 800;
    \\    letter-spacing: -0.025em;
    \\    background: linear-gradient(135deg, #38bdf8, #818cf8, #c084fc);
    \\    -webkit-background-clip: text;
    \\    -webkit-text-fill-color: transparent;
    \\    display: flex;
    \\    align-items: center;
    \\    gap: 0.5rem;
    \\  }
    \\  .node-badge {
    \\    background: rgba(56, 189, 248, 0.12);
    \\    border: 1px solid rgba(56, 189, 248, 0.3);
    \\    color: var(--cyan);
    \\    padding: 0.25rem 0.75rem;
    \\    border-radius: 9999px;
    \\    font-size: 0.8rem;
    \\    font-weight: 600;
    \\  }
    \\  .grid-top {
    \\    display: grid;
    \\    grid-template-columns: 360px 1fr;
    \\    gap: 1.5rem;
    \\    margin-bottom: 1.5rem;
    \\  }
    \\  @media (max-width: 1024px) { .grid-top { grid-template-columns: 1fr; } }
    \\  .card {
    \\    background: var(--card-bg);
    \\    backdrop-filter: blur(20px);
    \\    border: 1px solid var(--border);
    \\    border-radius: 1rem;
    \\    padding: 1.25rem;
    \\    box-shadow: 0 10px 30px -10px rgba(0, 0, 0, 0.6);
    \\    position: relative;
    \\    overflow: hidden;
    \\  }
    \\  .card-title {
    \\    font-size: 1.05rem;
    \\    font-weight: 700;
    \\    margin-bottom: 1rem;
    \\    display: flex;
    \\    justify-content: space-between;
    \\    align-items: center;
    \\  }
    \\  .form-group { margin-bottom: 0.85rem; }
    \\  .form-group label {
    \\    display: block;
    \\    font-size: 0.75rem;
    \\    font-weight: 600;
    \\    color: var(--text-muted);
    \\    margin-bottom: 0.35rem;
    \\    text-transform: uppercase;
    \\  }
    \\  .form-control {
    \\    width: 100%;
    \\    background: rgba(0, 0, 0, 0.35);
    \\    border: 1px solid var(--border);
    \\    border-radius: 0.5rem;
    \\    color: #fff;
    \\    padding: 0.6rem 0.85rem;
    \\    font-size: 0.9rem;
    \\    font-family: inherit;
    \\    transition: all 0.2s ease;
    \\  }
    \\  .form-control:focus {
    \\    outline: none;
    \\    border-color: var(--cyan);
    \\    box-shadow: 0 0 10px rgba(56, 189, 248, 0.3);
    \\  }
    \\  .form-row { display: grid; grid-template-columns: 1fr 1fr; gap: 0.75rem; }
    \\  .form-row-3 { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 0.75rem; }
    \\  .btn-row { display: flex; gap: 0.75rem; margin-top: 1.25rem; }
    \\  .btn {
    \\    flex: 1;
    \\    border: none;
    \\    border-radius: 0.5rem;
    \\    padding: 0.75rem;
    \\    font-size: 0.95rem;
    \\    font-weight: 700;
    \\    cursor: pointer;
    \\    display: flex;
    \\    align-items: center;
    \\    justify-content: center;
    \\    gap: 0.4rem;
    \\    transition: all 0.2s ease;
    \\  }
    \\  .btn-start {
    \\    background: linear-gradient(135deg, #0284c7, #2563eb);
    \\    color: #fff;
    \\    box-shadow: 0 4px 15px rgba(37, 99, 235, 0.4);
    \\  }
    \\  .btn-start:hover { transform: translateY(-2px); box-shadow: 0 6px 20px rgba(37, 99, 235, 0.6); }
    \\  .btn-stop {
    \\    background: linear-gradient(135deg, #e11d48, #be123c);
    \\    color: #fff;
    \\    box-shadow: 0 4px 15px rgba(225, 29, 72, 0.4);
    \\  }
    \\  .btn-stop:hover { transform: translateY(-2px); box-shadow: 0 6px 20px rgba(225, 29, 72, 0.6); }
    \\  .btn:disabled { opacity: 0.5; cursor: not-allowed; transform: none !important; box-shadow: none !important; }
    \\  .kpi-deck {
    \\    display: grid;
    \\    grid-template-columns: repeat(4, 1fr);
    \\    gap: 1rem;
    \\    margin-bottom: 1.25rem;
    \\  }
    \\  @media (max-width: 768px) { .kpi-deck { grid-template-columns: 1fr 1fr; } }
    \\  .kpi-tile {
    \\    background: rgba(0, 0, 0, 0.25);
    \\    border: 1px solid var(--border);
    \\    border-radius: 0.75rem;
    \\    padding: 1rem;
    \\    display: flex;
    \\    flex-direction: column;
    \\  }
    \\  .kpi-label { font-size: 0.75rem; color: var(--text-muted); font-weight: 600; text-transform: uppercase; }
    \\  .kpi-num { font-size: 1.8rem; font-weight: 800; margin: 0.25rem 0; font-family: ui-monospace, monospace; }
    \\  .val-cyan { color: var(--cyan); }
    \\  .val-indigo { color: var(--indigo); }
    \\  .val-emerald { color: var(--emerald); }
    \\  .val-rose { color: var(--rose); }
    \\  .kpi-meta { font-size: 0.75rem; color: var(--text-muted); }
    \\  .chart-container {
    \\    background: rgba(0, 0, 0, 0.35);
    \\    border: 1px solid var(--border);
    \\    border-radius: 0.75rem;
    \\    padding: 1rem;
    \\    height: 250px;
    \\    position: relative;
    \\  }
    \\  canvas { width: 100% !important; height: 100% !important; display: block; }
    \\  .status-pill {
    \\    display: inline-flex;
    \\    align-items: center;
    \\    gap: 0.4rem;
    \\    padding: 0.3rem 0.8rem;
    \\    border-radius: 9999px;
    \\    font-size: 0.8rem;
    \\    font-weight: 700;
    \\  }
    \\  .status-idle { background: rgba(148, 163, 184, 0.15); color: #94a3b8; border: 1px solid rgba(148, 163, 184, 0.3); }
    \\  .status-running { background: rgba(52, 211, 153, 0.15); color: #34d399; border: 1px solid rgba(52, 211, 153, 0.4); box-shadow: 0 0 12px rgba(52, 211, 153, 0.3); animation: pulse 2s infinite; }
    \\  .status-circuit { background: rgba(244, 63, 94, 0.15); color: #f43f5e; border: 1px solid rgba(244, 63, 94, 0.4); }
    \\  @keyframes pulse { 0%, 100% { opacity: 1; } 50% { opacity: 0.6; } }
    \\  .log-console {
    \\    background: #030712;
    \\    border: 1px solid var(--border);
    \\    border-radius: 0.75rem;
    \\    padding: 0.85rem;
    \\    font-family: ui-monospace, Menlo, Monaco, Consolas, monospace;
    \\    font-size: 0.8rem;
    \\    line-height: 1.5;
    \\    height: 160px;
    \\    overflow-y: auto;
    \\    color: #e2e8f0;
    \\  }
    \\  .log-line { margin-bottom: 0.2rem; }
    \\  .log-time { color: var(--text-muted); margin-right: 0.5rem; }
    \\  .log-info { color: var(--cyan); }
    \\  .log-pass { color: var(--emerald); }
    \\  .log-warn { color: var(--amber); }
    \\  .log-err { color: var(--rose); }
    \\  .tabs { display: flex; gap: 0.5rem; margin-bottom: 1rem; border-bottom: 1px solid var(--border); padding-bottom: 0.5rem; }
    \\  .tab-btn {
    \\    background: transparent;
    \\    border: none;
    \\    color: var(--text-muted);
    \\    padding: 0.5rem 0.85rem;
    \\    border-radius: 0.35rem;
    \\    font-weight: 600;
    \\    font-size: 0.85rem;
    \\    cursor: pointer;
    \\  }
    \\  .tab-btn.active { background: rgba(56, 189, 248, 0.15); color: var(--cyan); }
    \\
    \\  /* CI/CD 模块样式 */
    \\  .jobs-table { width: 100%; border-collapse: collapse; margin-top: 0.5rem; font-size: 0.85rem; }
    \\  .jobs-table th { text-align: left; padding: 0.6rem 0.8rem; background: rgba(0, 0, 0, 0.35); color: var(--text-muted); font-size: 0.75rem; text-transform: uppercase; border-bottom: 1px solid var(--border); }
    \\  .jobs-table td { padding: 0.65rem 0.8rem; border-bottom: 1px solid rgba(255, 255, 255, 0.05); }
    \\  .jobs-table tr:hover { background: rgba(255, 255, 255, 0.02); }
    \\  .badge-pass { background: rgba(52, 211, 153, 0.15); color: #34d399; padding: 0.2rem 0.55rem; border-radius: 4px; font-weight: 700; font-size: 0.75rem; border: 1px solid rgba(52, 211, 153, 0.3); }
    \\  .badge-fail { background: rgba(244, 63, 94, 0.15); color: #f43f5e; padding: 0.2rem 0.55rem; border-radius: 4px; font-weight: 700; font-size: 0.75rem; border: 1px solid rgba(244, 63, 94, 0.3); }
    \\  .badge-running { background: rgba(56, 189, 248, 0.15); color: #38bdf8; padding: 0.2rem 0.55rem; border-radius: 4px; font-weight: 700; font-size: 0.75rem; border: 1px solid rgba(56, 189, 248, 0.3); }
    \\  .code-container { position: relative; background: #030712; border: 1px solid var(--border); border-radius: 0.5rem; padding: 1rem; font-family: ui-monospace, Menlo, Monaco, monospace; font-size: 0.8rem; color: #38bdf8; overflow-x: auto; max-height: 280px; line-height: 1.45; }
    \\  .copy-btn { position: absolute; top: 0.5rem; right: 0.5rem; background: rgba(255, 255, 255, 0.1); border: 1px solid var(--border); color: #fff; padding: 0.35rem 0.75rem; border-radius: 0.35rem; font-size: 0.75rem; font-weight: 600; cursor: pointer; transition: all 0.2s; }
    \\  .copy-btn:hover { background: rgba(56, 189, 248, 0.25); color: var(--cyan); }
    \\  .action-link { color: var(--cyan); text-decoration: none; font-size: 0.8rem; margin-right: 0.5rem; }
    \\  .action-link:hover { text-decoration: underline; }
    \\
    \\  footer {
    \\    margin-top: auto;
    \\    padding-top: 1.5rem;
    \\    text-align: center;
    \\    font-size: 0.8rem;
    \\    color: var(--text-muted);
    \\    border-top: 1px solid var(--border);
    \\  }
    \\</style>
    \\</head>
    \\<body>
    \\
    \\<div class="header">
    \\  <div class="logo-title">
    \\    <span>🚀 ZLBench Platform</span>
    \\    <span style="font-size: 0.9rem; font-weight: 500; color: var(--text-muted);">| Enterprise Performance & CI/CD Gate</span>
    \\  </div>
    \\  <div style="display: flex; gap: 0.75rem; align-items: center;">
    \\    <span class="node-badge" id="cluster-badge">1 Controller • 2 Generators (6 IPs)</span>
    \\    <span class="status-pill status-idle" id="global-status">⚪ READY</span>
    \\  </div>
    \\</div>
    \\
    \\<div class="grid-top">
    \\  <!-- 控制面板卡片 -->
    \\  <div class="card">
    \\    <div class="card-title">
    \\      <span>⚙️ Scenario Orchestrator</span>
    \\    </div>
    \\
    \\    <div class="tabs">
    \\      <button class="tab-btn active" onclick="switchScenario('blast', this)">⚡ Blast</button>
    \\      <button class="tab-btn" onclick="switchScenario('adaptive', this)">🎯 Adaptive</button>
    \\      <button class="tab-btn" onclick="switchScenario('ladder', this)">🪜 Ladder</button>
    \\    </div>
    \\
    \\    <div class="form-group">
    \\      <label>Target Service URL</label>
    \\      <input type="text" class="form-control" id="target-url" value="http://192.168.2.148:8080/">
    \\    </div>
    \\
    \\    <div class="form-row">
    \\      <div class="form-group">
    \\        <label>Protocol</label>
    \\        <select class="form-control" id="proto">
    \\          <option value="h1" selected>HTTP/1.1</option>
    \\          <option value="h2">HTTP/2 (h2c/TLS)</option>
    \\          <option value="h3">HTTP/3 (QUIC)</option>
    \\        </select>
    \\      </div>
    \\      <div class="form-group">
    \\        <label>Duration (s)</label>
    \\        <input type="number" class="form-control" id="duration" value="10">
    \\      </div>
    \\    </div>
    \\
    \\    <div class="form-row">
    \\      <div class="form-group">
    \\        <label>Concurrency</label>
    \\        <input type="number" class="form-control" id="concurrency" value="1000">
    \\      </div>
    \\      <div class="form-group">
    \\        <label>SLA P99 Gate (ms)</label>
    \\        <input type="number" class="form-control" id="sla-p99" value="20">
    \\      </div>
    \\    </div>
    \\
    \\    <div class="form-group" style="margin-top: 0.5rem;">
    \\      <label style="display: flex; justify-content: space-between;">
    \\        <span>Distributed 6-IP Mode</span>
    \\        <input type="checkbox" id="distributed" checked>
    \\      </label>
    \\    </div>
    \\
    \\    <div class="btn-row">
    \\      <button class="btn btn-start" id="btn-start" onclick="startBenchmark()">
    \\        <span>▶ Start Test</span>
    \\      </button>
    \\      <button class="btn btn-stop" id="btn-stop" onclick="stopBenchmark()" disabled>
    \\        <span>⏹ Stop</span>
    \\      </button>
    \\    </div>
    \\
    \\    <div style="display: flex; gap: 0.5rem; margin-top: 1rem;">
    \\      <button class="btn" style="background: rgba(255,255,255,0.06); font-size: 0.75rem;" onclick="exportReport('html')">Export HTML</button>
    \\      <button class="btn" style="background: rgba(255,255,255,0.06); font-size: 0.75rem;" onclick="exportReport('prom')">Prometheus</button>
    \\    </div>
    \\  </div>
    \\
    \\  <!-- 实时监控中心 -->
    \\  <div class="card">
    \\    <div class="card-title">
    \\      <span>📈 Real-time Throughput & Latency Dynamics</span>
    \\      <span style="font-size: 0.8rem; color: var(--text-muted);" id="progress-text">Elapsed: 0.0s / 0.0s</span>
    \\    </div>
    \\
    \\    <div class="kpi-deck">
    \\      <div class="kpi-tile">
    \\        <span class="kpi-label">Throughput QPS</span>
    \\        <span class="kpi-num val-cyan" id="kpi-qps">0.0</span>
    \\        <span class="kpi-meta" id="kpi-bandwidth">0.00 MB/s</span>
    \\      </div>
    \\      <div class="kpi-tile">
    \\        <span class="kpi-label">P99 Latency</span>
    \\        <span class="kpi-num val-indigo" id="kpi-p99">0.00 ms</span>
    \\        <span class="kpi-meta" id="kpi-p50">P50: 0.00 ms</span>
    \\      </div>
    \\      <div class="kpi-tile">
    \\        <span class="kpi-label">Active Connections</span>
    \\        <span class="kpi-num val-emerald" id="kpi-conns">0</span>
    \\        <span class="kpi-meta" id="kpi-knee">Optimal Knee: -</span>
    \\      </div>
    \\      <div class="kpi-tile">
    \\        <span class="kpi-label">Error Rate</span>
    \\        <span class="kpi-num val-rose" id="kpi-errors">0.00%</span>
    \\        <span class="kpi-meta" id="kpi-fails">0 failed reqs</span>
    \\      </div>
    \\    </div>
    \\
    \\    <div class="chart-container">
    \\      <canvas id="perfCanvas"></canvas>
    \\    </div>
    \\  </div>
    \\</div>
    \\
    \\<!-- 外部项目 CI/CD 自动化集成控制中心 -->
    \\<div class="card" style="margin-bottom: 1.5rem;">
    \\  <div class="card-title">
    \\    <span>🔄 External Project CI/CD Gate & REST API Orchestrator</span>
    \\    <span style="font-size: 0.8rem; color: var(--text-muted);">Sync Fail-Closed Gate & Async Jobs</span>
    \\  </div>
    \\
    \\  <div class="tabs">
    \\    <button class="tab-btn active" onclick="switchCiTab('generator', this)">⚡ Pipeline & cURL Generator</button>
    \\    <button class="tab-btn" onclick="switchCiTab('history', this)">📜 Project Job History (<span id="job-count-badge">0</span>)</button>
    \\    <button class="tab-btn" onclick="switchCiTab('apidoc', this)">📖 REST API Schema</button>
    \\  </div>
    \\
    \\  <!-- TAB 1: 交互式流水线与 cURL 代码生成器 -->
    \\  <div id="ci-tab-generator">
    \\    <div class="form-row-3">
    \\      <div class="form-group">
    \\        <label>External Project Name</label>
    \\        <input type="text" class="form-control" id="ci-project" value="user-auth-service" oninput="updateCiSnippets()">
    \\      </div>
    \\      <div class="form-group">
    \\        <label>Service Endpoint URL</label>
    \\        <input type="text" class="form-control" id="ci-url" value="http://192.168.2.148:8080/health" oninput="updateCiSnippets()">
    \\      </div>
    \\      <div class="form-group">
    \\        <label>CI Flow Preset</label>
    \\        <select class="form-control" id="ci-type" onchange="updateCiSnippets()">
    \\          <option value="curl" selected>cURL (One-Line Fail-Closed Shell)</option>
    \\          <option value="github">GitHub Actions (.github/workflows/perf-gate.yml)</option>
    \\          <option value="gitlab">GitLab CI (.gitlab-ci.yml)</option>
    \\        </select>
    \\      </div>
    \\    </div>
    \\
    \\    <div class="form-row-3">
    \\      <div class="form-group">
    \\        <label>Concurrency (Connections)</label>
    \\        <input type="number" class="form-control" id="ci-conns" value="2000" oninput="updateCiSnippets()">
    \\      </div>
    \\      <div class="form-group">
    \\        <label>Duration (Seconds)</label>
    \\        <input type="number" class="form-control" id="ci-dur" value="10" oninput="updateCiSnippets()">
    \\      </div>
    \\      <div class="form-group">
    \\        <label>SLA P99 Latency Limit (ms)</label>
    \\        <input type="number" class="form-control" id="ci-p99" value="20" oninput="updateCiSnippets()">
    \\      </div>
    \\    </div>
    \\
    \\    <div class="code-container">
    \\      <button class="copy-btn" onclick="copyCiSnippet()">📋 Copy Code</button>
    \\      <pre id="ci-snippet-code" style="margin: 0; white-space: pre-wrap; word-break: break-all;"></pre>
    \\    </div>
    \\
    \\    <div style="display: flex; gap: 0.75rem; margin-top: 1rem;">
    \\      <button class="btn btn-start" style="max-width: 260px;" onclick="triggerCiTestNow()">
    \\        <span>🚀 Trigger Test via API Now</span>
    \\      </button>
    \\      <span style="align-self: center; font-size: 0.8rem; color: var(--text-muted);">
    \\        * In CI/CD mode, ZLBench returns HTTP 200 on SLA PASS and HTTP 412 on regression, failing the build automatically.
    \\      </span>
    \\    </div>
    \\  </div>
    \\
    \\  <!-- TAB 2: 多项目历史作业与结果列表 -->
    \\  <div id="ci-tab-history" style="display: none; overflow-x: auto;">
    \\    <table class="jobs-table">
    \\      <thead>
    \\        <tr>
    \\          <th>Job ID</th>
    \\          <th>Project</th>
    \\          <th>Target URL</th>
    \\          <th>Conns</th>
    \\          <th>QPS</th>
    \\          <th>P99</th>
    \\          <th>Errors</th>
    \\          <th>SLA Result</th>
    \\          <th>Artifacts & Reports</th>
    \\        </tr>
    \\      </thead>
    \\      <tbody id="jobs-table-body">
    \\        <tr><td colspan="9" style="text-align: center; color: var(--text-muted); padding: 1.5rem;">No CI/CD jobs recorded yet. Trigger one via curl or GitHub Actions!</td></tr>
    \\      </tbody>
    \\    </table>
    \\  </div>
    \\
    \\  <!-- TAB 3: REST API 规范文档 -->
    \\  <div id="ci-tab-apidoc" style="display: none;">
    \\    <div style="font-size: 0.85rem; line-height: 1.6; color: #cbd5e1;">
    \\      <p>ZLBench provides two primary CI/CD REST API paradigms:</p>
    \\      <ul style="margin-left: 1.5rem; margin-top: 0.5rem; margin-bottom: 1rem;">
    \\        <li><strong style="color: var(--cyan);">POST /api/v1/benchmark</strong>: <em>Synchronous Fail-Closed Mode</em>. The HTTP connection remains open until the load test completes. Returns <code>200 OK</code> with JSON metrics if SLA passes, or <code>412 Precondition Failed</code> if SLA is violated (causing <code>curl -f</code> to exit with code 22).</li>
    \\        <li><strong style="color: var(--cyan);">POST /api/v1/jobs</strong>: <em>Asynchronous Polling Mode</em>. Submits a test job and immediately returns <code>201 Created</code> with <code>job_id</code>, polling link, and report URLs.</li>
    \\        <li><strong style="color: var(--cyan);">GET /api/v1/jobs/:id/summary.md</strong>: Returns a formatted Markdown summary table ideal for posting as a PR comment in GitHub / GitLab.</li>
    \\        <li><strong style="color: var(--cyan);">GET /api/v1/jobs/:id/report.html</strong>: Standalone interactive HTML report with self-contained CSS/JS charts.</li>
    \\        <li><strong style="color: var(--cyan);">GET /api/v1/jobs/:id/metrics</strong>: OpenMetrics / Prometheus exposition format.</li>
    \\      </ul>
    \\    </div>
    \\  </div>
    \\</div>
    \\
    \\<!-- 底部实时运行日志 -->
    \\<div class="card">
    \\  <div class="card-title">
    \\    <span>📋 Execution Trace & SLA Verification Logs</span>
    \\    <button style="background:none; border:none; color:var(--text-muted); cursor:pointer; font-size:0.75rem;" onclick="clearLogs()">Clear</button>
    \\  </div>
    \\  <div class="log-console" id="log-box">
    \\    <div class="log-line"><span class="log-time">[14:00:00]</span><span class="log-info">[INIT]</span> ZLBench Enterprise Web Console initialized on port 8091.</div>
    \\    <div class="log-line"><span class="log-time">[14:00:00]</span><span class="log-pass">[READY]</span> Load generators GEN1 (192.168.2.31) and GEN2 (192.168.2.32) online.</div>
    \\  </div>
    \\</div>
    \\
    \\<footer>
    \\  <p>ZLBench™ Enterprise Protocol Benchmark & Autonomous Load Shaping Engine • Zero-Overhead Native Zig Architecture</p>
    \\</footer>
    \\
    \\<script>
    \\  let activeScenario = 'blast';
    \\  let isRunning = false;
    \\  let qpsHistory = [];
    \\  let p99History = [];
    \\  const maxPoints = 50;
    \\
    \\  function switchScenario(sc, btn) {
    \\    activeScenario = sc;
    \\    document.querySelectorAll('.tabs .tab-btn').forEach(b => {
    \\      if (b.parentElement === btn.parentElement) b.classList.remove('active');
    \\    });
    \\    btn.classList.add('active');
    \\    addLog('info', 'Switched mode to ' + sc.toUpperCase());
    \\  }
    \\
    \\  function switchCiTab(tab, btn) {
    \\    document.querySelectorAll('#ci-tab-generator, #ci-tab-history, #ci-tab-apidoc').forEach(el => el.style.display = 'none');
    \\    document.getElementById('ci-tab-' + tab).style.display = 'block';
    \\    btn.parentElement.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
    \\    btn.classList.add('active');
    \\    if (tab === 'history') fetchJobs();
    \\  }
    \\
    \\  function updateCiSnippets() {
    \\    const proj = document.getElementById('ci-project').value || 'my-project';
    \\    const url = document.getElementById('ci-url').value || 'http://127.0.0.1:8080/';
    \\    const conns = document.getElementById('ci-conns').value || '1000';
    \\    const dur = document.getElementById('ci-dur').value || '10';
    \\    const p99 = document.getElementById('ci-p99').value || '20';
    \\    const type = document.getElementById('ci-type').value;
    \\    const host = window.location.host || '127.0.0.1:8091';
    \\
    \\    let code = '';
    \\    if (type === 'curl') {
    \\      code = `# One-Line CI/CD Performance Gate (Fail-Closed)\n` +
    \\             `curl -f -s -X POST http://${host}/api/v1/benchmark \\\n` +
    \\             `  -H "Content-Type: application/json" \\\n` +
    \\             `  -d '{\n` +
    \\             `    "project": "${proj}",\n` +
    \\             `    "url": "${url}",\n` +
    \\             `    "concurrency": ${conns},\n` +
    \\             `    "duration_s": ${dur},\n` +
    \\             `    "sla_p99_ms": ${p99}\n` +
    \\             `  }'`;
    \\    } else if (type === 'github') {
    \\      code = `name: Performance Gate\non: [pull_request]\n\njobs:\n  zlbench-gate:\n    runs-on: ubuntu-latest\n    steps:\n` +
    \\             `      - name: Trigger ZLBench Performance Gate\n` +
    \\             `        run: |\n` +
    \\             `          RESP=$(curl -s -w "\\n%{http_code}" -X POST http://${host}/api/v1/benchmark \\\n` +
    \\             `            -H "Content-Type: application/json" \\\n` +
    \\             `            -d '{"project": "${proj}", "url": "${url}", "concurrency": ${conns}, "duration_s": ${dur}, "sla_p99_ms": ${p99}}')\n` +
    \\             `          HTTP_CODE=$(echo "$RESP" | tail -n1)\n` +
    \\             `          BODY=$(echo "$RESP" | sed '$d')\n` +
    \\             `          echo "$BODY"\n` +
    \\             `          if [ "$HTTP_CODE" -ne 200 ]; then\n` +
    \\             `            echo "❌ SLA Gate Failed with HTTP $HTTP_CODE"\n` +
    \\             `            exit 1\n` +
    \\             `          fi\n` +
    \\             `          echo "✅ Performance SLA Passed!"`;
    \\    } else if (type === 'gitlab') {
    \\      code = `performance-gate:\n  stage: test\n  image: curlimages/curl:latest\n  script:\n` +
    \\             `    - |\n` +
    \\             `      curl -f -s -X POST http://${host}/api/v1/benchmark \\\n` +
    \\             `        -H "Content-Type: application/json" \\\n` +
    \\             `        -d '{"project": "${proj}", "url": "${url}", "concurrency": ${conns}, "duration_s": ${dur}, "sla_p99_ms": ${p99}}'`;
    \\    }
    \\    document.getElementById('ci-snippet-code').textContent = code;
    \\  }
    \\
    \\  function copyCiSnippet() {
    \\    const text = document.getElementById('ci-snippet-code').textContent;
    \\    navigator.clipboard.writeText(text).then(() => {
    \\      const btn = document.querySelector('.copy-btn');
    \\      btn.textContent = '✅ Copied!';
    \\      setTimeout(() => btn.textContent = '📋 Copy Code', 2000);
    \\    });
    \\  }
    \\
    \\  async function triggerCiTestNow() {
    \\    const payload = {
    \\      project: document.getElementById('ci-project').value || 'manual-ci',
    \\      url: document.getElementById('ci-url').value,
    \\      proto: 'h1',
    \\      connections: parseInt(document.getElementById('ci-conns').value),
    \\      duration_s: parseFloat(document.getElementById('ci-dur').value),
    \\      sla_p99_ms: parseFloat(document.getElementById('ci-p99').value),
    \\      distributed: true
    \\    };
    \\    addLog('info', `Triggering CI Job for project '${payload.project}'...`);
    \\    try {
    \\      const resp = await fetch('/api/v1/jobs', {
    \\        method: 'POST',
    \\        headers: { 'Content-Type': 'application/json' },
    \\        body: JSON.stringify(payload)
    \\      });
    \\      const data = await resp.json();
    \\      addLog('pass', `CI Job queued successfully: Job ID ${data.job_id}`);
    \\      fetchJobs();
    \\    } catch (e) {
    \\      addLog('err', 'Failed to trigger CI job: ' + e.message);
    \\    }
    \\  }
    \\
    \\  async function fetchJobs() {
    \\    try {
    \\      const resp = await fetch('/api/v1/jobs');
    \\      const jobs = await resp.json();
    \\      document.getElementById('job-count-badge').textContent = jobs.length;
    \\      const tbody = document.getElementById('jobs-table-body');
    \\      if (jobs.length === 0) {
    \\        tbody.innerHTML = '<tr><td colspan="9" style="text-align: center; color: var(--text-muted); padding: 1.5rem;">No CI/CD jobs recorded yet.</td></tr>';
    \\        return;
    \\      }
    \\      tbody.innerHTML = jobs.map(j => {
    \\        let badge = '<span class="badge-running">RUNNING</span>';
    \\        if (j.status === 'finished') {
    \\          badge = j.sla_pass ? '<span class="badge-pass">PASS</span>' : '<span class="badge-fail">FAIL</span>';
    \\        } else if (j.status === 'failed') {
    \\          badge = '<span class="badge-fail">ERROR</span>';
    \\        }
    \\        return `<tr>
    \\          <td style="font-family: monospace; color: var(--cyan);">${j.job_id}</td>
    \\          <td><strong>${j.project}</strong></td>
    \\          <td style="color: var(--text-muted);">${j.target_url}</td>
    \\          <td>${j.concurrency}</td>
    \\          <td style="color: var(--cyan); font-weight: 700;">${j.qps.toFixed(1)}</td>
    \\          <td style="color: var(--indigo);">${j.p99_ms.toFixed(2)} ms</td>
    \\          <td style="color: ${j.errors > 0 ? 'var(--rose)' : 'var(--text-muted)'};">${j.errors}</td>
    \\          <td>${badge}</td>
    \\          <td>
    \\            <a class="action-link" href="/api/v1/jobs/${j.job_id}/summary.md" target="_blank">Markdown</a>
    \\            <a class="action-link" href="/api/v1/jobs/${j.job_id}/report.html" target="_blank">HTML</a>
    \\            <a class="action-link" href="/api/v1/jobs/${j.job_id}/metrics" target="_blank">Metrics</a>
    \\          </td>
    \\        </tr>`;
    \\      }).join('');
    \\    } catch (e) {}
    \\  }
    \\
    \\  function addLog(level, msg) {
    \\    const box = document.getElementById('log-box');
    \\    const now = new Date().toTimeString().split(' ')[0];
    \\    const line = document.createElement('div');
    \\    line.className = 'log-line';
    \\    let badge = 'log-info';
    \\    if (level === 'pass') badge = 'log-pass';
    \\    if (level === 'warn') badge = 'log-warn';
    \\    if (level === 'err') badge = 'log-err';
    \\    line.innerHTML = `<span class="log-time">[${now}]</span><span class="${badge}">[${level.toUpperCase()}]</span> ${msg}`;
    \\    box.appendChild(line);
    \\    box.scrollTop = box.scrollHeight;
    \\  }
    \\  function clearLogs() { document.getElementById('log-box').innerHTML = ''; }
    \\
    \\  // 简易高性能纯 Canvas 曲线绘制
    \\  const canvas = document.getElementById('perfCanvas');
    \\  const ctx = canvas.getContext('2d');
    \\  function resizeCanvas() {
    \\    canvas.width = canvas.parentElement.clientWidth;
    \\    canvas.height = canvas.parentElement.clientHeight;
    \\  }
    \\  window.addEventListener('resize', resizeCanvas);
    \\  resizeCanvas();
    \\
    \\  function drawChart() {
    \\    const w = canvas.width;
    \\    const h = canvas.height;
    \\    ctx.clearRect(0, 0, w, h);
    \\
    \\    ctx.strokeStyle = 'rgba(255, 255, 255, 0.05)';
    \\    ctx.lineWidth = 1;
    \\    for (let y = 30; y < h; y += 40) {
    \\      ctx.beginPath();
    \\      ctx.moveTo(0, y);
    \\      ctx.lineTo(w, y);
    \\      ctx.stroke();
    \\    }
    \\
    \\    if (qpsHistory.length < 2) return;
    \\
    \\    const maxQps = Math.max(...qpsHistory, 1000);
    \\    const stepX = w / (maxPoints - 1);
    \\
    \\    ctx.beginPath();
    \\    ctx.moveTo(0, h);
    \\    qpsHistory.forEach((q, idx) => {
    \\      const x = idx * stepX;
    \\      const y = h - (q / maxQps) * (h - 40) - 10;
    \\      ctx.lineTo(x, y);
    \\    });
    \\    ctx.lineTo((qpsHistory.length - 1) * stepX, h);
    \\    ctx.fillStyle = 'rgba(56, 189, 248, 0.15)';
    \\    ctx.fill();
    \\
    \\    ctx.beginPath();
    \\    qpsHistory.forEach((q, idx) => {
    \\      const x = idx * stepX;
    \\      const y = h - (q / maxQps) * (h - 40) - 10;
    \\      if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    \\    });
    \\    ctx.strokeStyle = '#38bdf8';
    \\    ctx.lineWidth = 2.5;
    \\    ctx.stroke();
    \\  }
    \\
    \\  async function startBenchmark() {
    \\    const payload = {
    \\      scenario: activeScenario,
    \\      url: document.getElementById('target-url').value,
    \\      proto: document.getElementById('proto').value,
    \\      duration_s: parseFloat(document.getElementById('duration').value),
    \\      connections: parseInt(document.getElementById('concurrency').value),
    \\      sla_p99_ms: parseFloat(document.getElementById('sla-p99').value),
    \\      distributed: document.getElementById('distributed').checked
    \\    };
    \\
    \\    try {
    \\      const resp = await fetch('/api/start', {
    \\        method: 'POST',
    \\        headers: { 'Content-Type': 'application/json' },
    \\        body: JSON.stringify(payload)
    \\      });
    \\      const data = await resp.json();
    \\      if (data.status === 'ok') {
    \\        isRunning = true;
    \\        document.getElementById('btn-start').disabled = true;
    \\        document.getElementById('btn-stop').disabled = false;
    \\        document.getElementById('global-status').className = 'status-pill status-running';
    \\        document.getElementById('global-status').textContent = '🟢 RUNNING';
    \\        addLog('pass', `Benchmark dispatched: ${payload.connections} conns to ${payload.url}`);
    \\        fetchJobs();
    \\      }
    \\    } catch (e) {
    \\      addLog('err', 'Failed to dispatch: ' + e.message);
    \\    }
    \\  }
    \\
    \\  async function stopBenchmark() {
    \\    try {
    \\      await fetch('/api/stop', { method: 'POST' });
    \\      addLog('warn', 'Stop signal requested by operator.');
    \\    } catch (e) {}
    \\  }
    \\
    \\  // 周期轮询状态
    \\  setInterval(async () => {
    \\    try {
    \\      const resp = await fetch('/api/status');
    \\      const d = await resp.json();
    \\      isRunning = d.running;
    \\      document.getElementById('btn-start').disabled = isRunning;
    \\      document.getElementById('btn-stop').disabled = !isRunning;
    \\      if (isRunning) {
    \\        document.getElementById('global-status').className = 'status-pill status-running';
    \\        document.getElementById('global-status').textContent = '🟢 RUNNING';
    \\      } else {
    \\        document.getElementById('global-status').className = 'status-pill status-idle';
    \\        document.getElementById('global-status').textContent = '⚪ READY';
    \\      }
    \\
    \\      document.getElementById('kpi-qps').textContent = d.qps.toFixed(1);
    \\      document.getElementById('kpi-bandwidth').textContent = d.mb_s.toFixed(2) + ' MB/s';
    \\      document.getElementById('kpi-p99').textContent = d.p99_ms.toFixed(2) + ' ms';
    \\      document.getElementById('kpi-p50').textContent = 'P50: ' + d.p50_ms.toFixed(2) + ' ms';
    \\      document.getElementById('kpi-conns').textContent = d.concurrency;
    \\      document.getElementById('kpi-knee').textContent = d.knee_conns > 0 ? `Optimal Knee: ${d.knee_conns} conns` : 'Optimal Knee: -';
    \\      document.getElementById('kpi-errors').textContent = d.error_rate.toFixed(2) + '%';
    \\      document.getElementById('kpi-fails').textContent = `${d.errors} failed reqs`;
    \\      document.getElementById('progress-text').textContent = `Elapsed: ${d.elapsed_s.toFixed(1)}s / ${d.total_duration_s.toFixed(1)}s`;
    \\
    \\      if (d.running || qpsHistory.length === 0) {
    \\        qpsHistory.push(d.qps);
    \\        if (qpsHistory.length > maxPoints) qpsHistory.shift();
    \\        drawChart();
    \\      }
    \\    } catch (e) {}
    \\  }, 1000);
    \\
    \\  // 周期轮询 CI 作业列表
    \\  setInterval(fetchJobs, 3000);
    \\
    \\  function exportReport(fmt) {
    \\    window.open(`/api/export?format=${fmt}`, '_blank');
    \\  }
    \\
    \\  // 初始化生成器代码
    \\  updateCiSnippets();
    \\  fetchJobs();
    \\</script>
    \\</body>
    \\</html>
    \\
;
