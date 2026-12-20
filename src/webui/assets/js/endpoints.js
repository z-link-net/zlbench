import { apiFetch, escapeHtml, metric } from './core.js';
import { t } from './i18n.js';
import { state } from './state.js';

export function showLiveEndpoints(endpoints, clock, clockBlocked) {
  document.getElementById('endpoint-results').textContent = '';
  renderEndpointTable('endpoint-table', (endpoints || []).map(node => {
    const sample = node.sample;
    const fresh = node.state === 'measuring' && sample && (clock - node.sample_received_ns) <= 3e9;
    const outcomes = fresh ? sample.outcomes : null;
    const errors = outcomes ? outcomes.non_2xx + outcomes.failed : null;
    const total = outcomes ? outcomes.success + errors : 0;
    return {
      host: node.host, source: node.bind_ip, conns: node.conns,
      state: t('node_' + node.state), qps: fresh ? sample.qps : null,
      p99: fresh && sample.p99_ms > 0 ? sample.p99_ms : null,
      rate: total > 0 ? 100 * errors / total : null,
      notes: [
        fresh ? `${sample.errors} ${t('transport_errors')}${outcomes ? ` · ${outcomes.non_2xx} non-2xx / ${outcomes.failed} ${t('request_failed')}` : ''}`
          : node.state === 'measuring' && sample ? t('sample_stale') : '',
        node.clock_status === 'verified' ? t('node_clock_verified') : node.clock_status === 'unverified' ? t('node_clock_unverified') :
          node.clock_check?.out_of_budget ? t('node_clock_out') : '',
        (clockBlocked || node.clock_status === 'unverified') && node.clock_check ? t('node_clock_bounds', {
          min: metric(node.clock_check.min_offset_ns / 1e6, 1), max: metric(node.clock_check.max_offset_ns / 1e6, 1),
        }) : '',
      ].filter(Boolean).join(' · '),
    };
  }));
}

const evidenceRequests = new Map();

export function fetchJobEvidence(jobId) {
  if (evidenceRequests.has(jobId)) return evidenceRequests.get(jobId);
  const path = '/api/v1/jobs/' + encodeURIComponent(jobId) + '/evidence';
  const request = apiFetch(path, { signal: AbortSignal.timeout(3000) }).then(response => {
    if (!response.ok) throw new Error(response.status);
    return response.json();
  }).then(({ evidence, nodes, run_config }) => {
    if (nodes !== null && !Array.isArray(nodes)) throw new Error('Invalid endpoint report');
    if (evidence.status === 'RUNNING' || evidence.status === 'QUEUED') evidenceRequests.delete(jobId);
    return { evidence, nodes, run_config };
  }).catch(error => {
    evidenceRequests.delete(jobId);
    throw error;
  });
  evidenceRequests.set(jobId, request);
  if (evidenceRequests.size > 32) evidenceRequests.delete(evidenceRequests.keys().next().value);
  return request;
}

export function summarizeJobEvidence(evidence) {
  const validity = evidence.sample_valid === true ? t('sample_valid') :
    evidence.sample_valid === false ? t('sample_invalid', { reason: evidence.validity_reason || '—' }) : t('sample_pending');
  const sla = evidence.sla_pass == null ? '—' : evidence.sla_pass ? 'PASS' : 'FAIL';
  const report = evidence.report;
  return [evidence.status, validity, `SLA ${sla}`,
    evidence.soak_verdict ? t('soak_report') + ' ' + evidence.soak_verdict : '',
    report ? t('job_accounting', {
      sent: report.requests_sent, completed: report.requests_completed, failed: report.requests_failed,
      drained: report.requests_drained_completed, drainFailed: report.requests_drained_failed,
      aborted: report.requests_aborted_at_stop, inflight: report.requests_inflight,
    }) : t('job_evidence_missing'),
    report?.client_samples ? t('job_softnet', { count: report.client_softnet_drops }) : '',
  ].filter(Boolean).join(' · ');
}

function describeEndpoint(node) {
  const g = node.generator;
  const failures = g?.h3_drain_failures;
  const counts = g?.h3_udp_batches;
  const receive = counts?.recv_batch_sizes;
  const send = counts?.send_batch_sizes;
  const batches = values => values.map((n, i) => n ? `${i + 1}:${n}` : '').filter(Boolean).join(' ');
  return [
    node.duration_s > 0 ? t('job_offered', {
      actual: metric(node.requests_sent / node.duration_s, 1), target: node.target_rate_qps || '—',
    }) : '',
    node.worker_cpu_ids?.length ? t('job_affinity', { cpus: node.worker_cpu_ids.map(cpu => cpu ?? '—').join(', ') }) : '',
    g?.cpu_sampled_workers ? t('job_worker_cpu', { cpu: metric(g.worker_cpu_max_pct, 1) }) : '',
    node.client_softnet_drops != null ? t('job_softnet', { count: node.client_softnet_drops }) : '',
    g?.binary_sha256 ? 'SHA-256 ' + g.binary_sha256 : '',
    node.requests_drained_failed || node.requests_aborted_at_stop ? t('job_drain', {
      failed: node.requests_drained_failed || 0, aborted: node.requests_aborted_at_stop || 0,
    }) : '',
    failures && node.requests_drained_failed ? t('job_h3_failures', {
      timeout: failures.timeout, connection: failures.connection_closed, stream: failures.stream_closed,
      response: failures.response_protocol, quic: failures.quic_protocol,
      waiting: failures.awaiting_response, started: failures.response_started,
    }) : '',
    counts?.send_calls || counts?.recv_calls ? t('job_udp_calls', {
      tx: metric(g.h3_udp_datagrams_sent / counts.send_calls, 2), rx: metric(counts.recv_datagrams / counts.recv_calls, 2),
      retry: counts.send_retry_calls, send: counts.send_eagain_calls, recv: counts.recv_eagain_calls,
    }) : '',
    send?.some(Boolean) || receive?.some(Boolean) ? t('job_udp_histogram', {
      tx: send ? batches(send) : '—', rx: receive ? batches(receive) : '—',
    }) : '',
  ].filter(Boolean);
}

export function terminalEndpoints(nodes) {
  return (nodes || []).map(node => {
    const errors = node.requests_failed + Math.max(0, node.requests_completed - node.status_2xx) +
      (node.requests_aborted_at_stop || 0) + (node.requests_drained_failed || 0) + (node.requests_drained_non_2xx || 0);
    return {
      host: node.host, source: node.bind_ip, conns: node.conns, state: node.success ? 'OK' : 'FAILED',
      qps: node.qps, p99: node.p99_ms, rate: node.requests_sent > 0 ? 100 * errors / node.requests_sent : null,
      notes: node.error_msg || '',
      details: describeEndpoint(node),
    };
  });
}

function sortEndpointTable(button) {
  const { table, field } = button.dataset;
  const previous = state.endpointSort.get(table);
  state.endpointSort.set(table, { field, descending: previous?.field === field && !previous.descending });
  renderEndpointTable(table, state.endpointReports.get(table));
  document.querySelector('#' + table + ' button[data-field="' + field + '"]')?.focus();
}

export function renderEndpointTable(id, rows) {
  state.endpointReports.set(id, rows);
  const container = document.getElementById(id);
  if (!rows?.length) {
    container.replaceChildren();
    return;
  }
  const { field, descending } = state.endpointSort.get(id) || { field: 'host', descending: false };
  const sorted = rows.slice().sort((a, b) => {
    if (a[field] == null) return b[field] == null ? 0 : 1;
    if (b[field] == null) return -1;
    const order = typeof a[field] === 'number' ? a[field] - b[field] : a[field].localeCompare(b[field]);
    return descending ? -order : order;
  });
  const headings = [['host', t('history_node')], ['source', t('history_source')], ['state', t('history_state_column')],
    ['conns', t('th_conns')], ['qps', 'QPS'], ['p99', 'P99'], ['rate', t('history_error_rate')]];
  const header = headings.map(([key, label]) =>
    `<th scope="col"${field === key ? ` aria-sort="${descending ? 'descending' : 'ascending'}"` : ''}><button type="button" class="action-link" data-table="${id}" data-field="${key}">${escapeHtml(label)}</button></th>`).join('');
  let table = container.querySelector('table');
  if (!table) {
    container.innerHTML = '<table class="jobs-table"><thead></thead><tbody></tbody></table>';
    table = container.querySelector('table');
  }
  const head = table.tHead;
  if (head.dataset.signature !== header) {
    const selectedField = head.contains(document.activeElement) ? document.activeElement.dataset.field : null;
    head.innerHTML = `<tr>${header}</tr>`;
    head.dataset.signature = header;
    if (selectedField) head.querySelector('button[data-field="' + selectedField + '"]')?.focus({ preventScroll: true });
  }
  const body = table.tBodies[0];
  const existing = new Map(Array.from(body.rows, row => [row.dataset.endpoint, row]));
  sorted.forEach((row, index) => {
    const key = JSON.stringify([row.host, row.source]);
    const item = existing.get(key) || document.createElement('tr');
    item.dataset.endpoint = key;
    existing.delete(key);
    const details = row.details?.length
      ? `<details><summary>${escapeHtml(t('job_diagnostics'))}</summary><ul>${row.details.map(value =>
          `<li>${escapeHtml(value)}</li>`).join('')}</ul></details>` : '';
    const cells = `<td>${escapeHtml(row.host)}</td><td>${escapeHtml(row.source || t('automatic_source'))}</td>
      <td>${escapeHtml(row.state)}${row.notes ? '<br><small>' + escapeHtml(row.notes) + '</small>' : ''}${details}</td>
      <td>${metric(row.conns, 0)}</td><td>${metric(row.qps, 1)}</td><td>${metric(row.p99, 2, ' ms')}</td><td>${metric(row.rate, 2, '%')}</td>`;
    if (item.dataset.signature !== cells) {
      const open = item.querySelector('details')?.open;
      item.innerHTML = cells;
      if (open && item.querySelector('details')) item.querySelector('details').open = true;
      item.dataset.signature = cells;
    }
    if (body.rows[index] !== item) body.insertBefore(item, body.rows[index] || null);
  });
  for (const row of existing.values()) row.remove();
}

export async function showEndpointResults(jobId) {
  if (state.endpointLoading || state.displayedResults === jobId) return;
  state.endpointLoading = true;
  const panel = document.getElementById('endpoint-results');
  try {
    const { evidence, nodes } = await fetchJobEvidence(jobId);
    if (state.displayedJob !== jobId) return;
    panel.textContent = summarizeJobEvidence(evidence);
    renderEndpointTable('endpoint-table', terminalEndpoints(nodes));
    state.displayedResults = jobId;
  } catch {
    if (state.displayedJob === jobId && !state.isRunning) panel.textContent = t('endpoints_retry');
  } finally {
    state.endpointLoading = false;
  }
}

export function initEndpoints() {
  for (const id of ['endpoint-table', 'history-endpoint-table']) {
    document.getElementById(id).addEventListener('click', event => {
      const button = event.target.closest('button[data-field]');
      if (button) sortEndpointTable(button);
    });
  }
}
