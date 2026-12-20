import { drawChart, resetChart } from './chart.js';
import { addLog, apiFetch, metric, renderConnectionStatus, writeApi } from './core.js';
import { renderEndpointTable, showEndpointResults, showLiveEndpoints } from './endpoints.js';
import { fetchJobs } from './history.js';
import { t } from './i18n.js';
import { getSelectedNodes, renderPreflightItems, updateEndpointPreview } from './nodes.js';
import { state } from './state.js';

export async function loadSoakPreset() {
  const feedback = document.getElementById('scenario-feedback');
  try {
    const response = await apiFetch('/api/scenarios', { signal: AbortSignal.timeout(3000) });
    if (!response.ok) throw new Error(response.status);
    const { soak } = await response.json();
    if (document.getElementById('scenario').value !== 'soak') return;
    document.getElementById('duration').value = soak.duration_s;
    document.getElementById('concurrency').value = soak.concurrency;
    document.getElementById('min-qps').value = soak.min_qps;
    document.getElementById('sla-p99').value = soak.max_p99_ms;
    document.getElementById('max-error-rate').value = soak.max_error_rate;
    updateEndpointPreview();
    feedback.textContent = t('scenario_loaded');
  } catch {
    feedback.textContent = t('scenario_failed');
  }
}

export async function startBenchmark() {
  const isDistributed = document.getElementById('distributed').checked;
  const selectedNodes = getSelectedNodes();
  const field = id => {
    const input = document.getElementById(id);
    return input.value === '' ? null : input.valueAsNumber;
  };
  const payload = {
    scenario: document.getElementById('scenario').value,
    url: document.getElementById('target-url').value,
    sut_id: document.getElementById('sut-id').value.trim() || null,
    proto: document.getElementById('proto').value,
    duration_s: parseFloat(document.getElementById('duration').value),
    connections: field('concurrency'),
    warmup_s: field('warmup'),
    streams: field('streams'),
    thread_count: field('threads'),
    cpu_offset: field('cpu-offset'),
    rate_limit: field('rate'),
    global_rate_limit: field('global-rate'),
    sla_p99_ms: parseFloat(document.getElementById('sla-p99').value),
    max_error_rate: parseFloat(document.getElementById('max-error-rate').value),
    min_qps: parseFloat(document.getElementById('min-qps').value),
    verify_tls: document.getElementById('verify-tls').checked,
    ca_file: document.getElementById('ca-file').value.trim(),
    allow_mldsa: document.getElementById('allow-mldsa').checked,
    crl_file: document.getElementById('crl-file').value.trim(),
    prefer_ipv6: document.getElementById('prefer-ipv6').checked,
    dns_resolver: document.getElementById('dns-resolver').value,
    distributed: isDistributed,
    nodes: isDistributed ? selectedNodes : [],
  };

  const numericValues = [payload.duration_s, payload.connections, payload.sla_p99_ms, payload.max_error_rate, payload.min_qps];
  const invalidInteger = (value, min, max = Number.MAX_SAFE_INTEGER) =>
    !Number.isSafeInteger(value) || value < min || value > max;
  const invalidOptions = invalidInteger(payload.connections, 1) || invalidInteger(payload.streams, 1) ||
    invalidInteger(payload.cpu_offset, 0) ||
    (payload.thread_count !== null && invalidInteger(payload.thread_count, 1, payload.connections)) ||
    (payload.warmup_s !== null && (!Number.isFinite(payload.warmup_s) || payload.warmup_s < 0)) ||
    (payload.rate_limit !== null && invalidInteger(payload.rate_limit, 0, 0xffffffff)) ||
    (payload.global_rate_limit !== null && (
      invalidInteger(payload.global_rate_limit, Math.max(1, selectedNodes.length), 0xffffffff) ||
      payload.rate_limit !== null || !isDistributed || payload.scenario !== 'blast' ||
      !['h1', 'h2', 'h3'].includes(payload.proto)));
  if (invalidOptions || !payload.url || numericValues.some(v => !Number.isFinite(v)) || payload.duration_s <= 0 || payload.connections < 1 || payload.sla_p99_ms < 0 || payload.max_error_rate < 0 || payload.max_error_rate > 100 || payload.min_qps < 0 || (isDistributed && selectedNodes.length === 0)) {
    addLog('err', t('invalid_form'));
    return;
  }

  if (state.submissionPending || state.isRunning) return;
  state.submissionPending = true;
  document.getElementById('btn-start').disabled = true;
  try {
    const resp = await writeApi('/api/start', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    const data = await resp.json();
    if (!resp.ok) {
      if (Array.isArray(data.endpoints)) renderPreflightItems(data.endpoints);
      throw new Error(data.message || `HTTP ${resp.status}`);
    }
    if (data.status === 'ok') {
      state.isRunning = true;
      state.activeJobId = data.job_id;
      document.getElementById('btn-start').disabled = true;
      document.getElementById('btn-stop').disabled = false;
      document.getElementById('global-status').className = 'status-pill status-running';
      document.getElementById('global-status').textContent = t('status_running');
      const nodeInfo = isDistributed && selectedNodes.length > 0 ? ` via ${selectedNodes.length} nodes` : '';
      addLog('pass', t('msg_dispatched', { conn: payload.connections, url: payload.url }) + nodeInfo);
      fetchJobs();
    } else throw new Error(data.message || data.error || 'Request rejected');
  } catch (e) {
    addLog('err', t('msg_failed', { err: e.message }));
  } finally {
    state.submissionPending = false;
    document.getElementById('btn-start').disabled = state.isRunning || state.submissionPending;
  }
}

export async function stopBenchmark() {
  try {
    const resp = await writeApi('/api/stop?job_id=' + encodeURIComponent(state.activeJobId), { method: 'POST' });
    if (!resp.ok) throw new Error((await resp.json()).message);
    addLog('warn', t('msg_stop'));
  } catch (e) {
    addLog('err', t('msg_failed', { err: e.message }));
  }
}

export async function pollStatus() {
  if (state.statusLoading) return;
  state.statusLoading = true;
  try {
    const resp = await fetch('/api/status', { signal: AbortSignal.timeout(3000) });
    if (!resp.ok) throw new Error(resp.status);
    const d = await resp.json();
    if (typeof d?.running !== 'boolean') throw new Error('Invalid status response');
    state.authRequired = d.auth_required === true;
    document.getElementById('api-auth').hidden = !state.authRequired;
    if (state.displayedJob !== (d.latest_job_id || '')) {
      state.displayedJob = d.latest_job_id || '';
      state.displayedResults = '';
      resetChart();
      document.getElementById('endpoint-results').textContent = '';
      renderEndpointTable('endpoint-table', []);
    }
    if (d.running) showLiveEndpoints(d.live_endpoints, d.clock_ns, d.live_clock_out_of_budget);
    if (!d.running && state.displayedJob) void showEndpointResults(state.displayedJob);
    const wasRunning = state.isRunning;
    state.isRunning = d.running;
    if (wasRunning && !d.running) void fetchJobs();
    state.activeJobId = d.job_id || '';
    document.getElementById('btn-start').disabled = state.isRunning || state.submissionPending;
    document.getElementById('btn-stop').disabled = !state.isRunning || d.stopping;
    if (state.isRunning) {
      document.getElementById('global-status').className = 'status-pill status-running';
      document.getElementById('global-status').textContent = d.stopping ? t('node_stopping') : d.phase ? t('node_' + d.phase) : t('status_running');
    } else {
      document.getElementById('global-status').className = 'status-pill status-idle';
      document.getElementById('global-status').textContent = t('status_ready');
    }

    document.getElementById('kpi-qps').textContent = metric(d.qps, 1);
    document.getElementById('kpi-bandwidth').textContent = metric(d.mb_s, 2, ' MiB/s');
    document.getElementById('kpi-p99').textContent = metric(d.p99_ms, 2, ' ms');
    document.getElementById('kpi-p50').textContent = 'P50: ' + metric(d.p50_ms, 2, ' ms');
    document.getElementById('kpi-conns').textContent = d.concurrency;
    document.getElementById('kpi-knee').textContent = d.knee_conns > 0 ? `Optimal Knee: ${d.knee_conns} conns` : 'Optimal Knee: -';
    document.getElementById('kpi-errors').textContent = metric(d.error_rate, 2, '%') + (d.error_rate_basis === 'interval_terminal' ? ' · ' + t('interval_error_rate') : '');
    document.getElementById('kpi-fails').textContent = d.errors != null ? `${d.errors} failed reqs` : d.transport_errors != null ? `${d.transport_errors} transport errors` : '—';
    const clusterWindow = d.live_cluster;
    document.getElementById('progress-text').textContent = d.live_clock_out_of_budget
      ? t('cluster_clock_blocked') : clusterWindow
        ? t('cluster_window', { count: clusterWindow.endpoint_count, skew: metric(clusterWindow.max_window_skew_ms, 1) }) + ' · ' + (clusterWindow.latency_sample_count == null ? t('latency_pending') : t('latency_samples', { count: clusterWindow.latency_sample_count }))
        : d.running && d.live_endpoints?.length ? t('cluster_wait')
          : `Elapsed: ${metric(d.elapsed_s, 1)}s / ${d.total_duration_s.toFixed(1)}s`;
    const verdict = document.getElementById('sample-verdict');
    if (d.sample_valid === true && d.soak_verdict === 'INCOMPLETE') {
      verdict.textContent = t('soak_incomplete');
      verdict.style.color = 'var(--rose)';
    } else if (d.sample_valid === true) {
      verdict.textContent = t('sample_valid');
      verdict.style.color = 'var(--emerald)';
    } else if (d.sample_valid === false) {
      verdict.textContent = t('sample_invalid', { reason: d.validity_reason || 'unknown' });
      verdict.style.color = 'var(--rose)';
    } else {
      verdict.textContent = t('sample_pending');
      verdict.style.color = 'var(--text-muted)';
    }

    if (Number.isFinite(d.qps) && (d.running || state.qpsHistory.length === 0)) {
      state.qpsHistory.push(d.qps);
      if (state.qpsHistory.length > state.maxPoints) state.qpsHistory.shift();
      drawChart();
    }
    state.lastStatusUpdate = new Date();
    if (state.statusDisconnected) {
      state.statusDisconnected = false;
      renderConnectionStatus();
      fetchJobs();
    }
  } catch {
    state.statusDisconnected = true;
    renderConnectionStatus();
  } finally {
    state.statusLoading = false;
  }
}

export function exportReport(fmt) {
  const id = state.displayedJob;
  if (!id) return;
  const file = fmt === 'prom' ? 'metrics' : 'report.html';
  window.open('/api/v1/jobs/' + encodeURIComponent(id) + '/' + file, '_blank', 'noopener');
}

export function initRunner() {
  document.getElementById('scenario').addEventListener('change', event => {
    document.getElementById('scenario-config').hidden = event.target.value !== 'soak';
  });
  document.getElementById('scenario-preset').addEventListener('click', loadSoakPreset);
  document.getElementById('btn-start').addEventListener('click', startBenchmark);
  document.getElementById('btn-stop').addEventListener('click', stopBenchmark);
  document.getElementById('btn-export-html').addEventListener('click', () => exportReport('html'));
  document.getElementById('btn-export-prom').addEventListener('click', () => exportReport('prom'));
}
