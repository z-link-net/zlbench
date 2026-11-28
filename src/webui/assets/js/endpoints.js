import { escapeHtml, metric } from './core.js';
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

export function terminalEndpoints(nodes) {
  return (nodes || []).map(node => {
    const errors = node.requests_failed + Math.max(0, node.requests_completed - node.status_2xx) +
      (node.requests_aborted_at_stop || 0) + (node.requests_drained_failed || 0) + (node.requests_drained_non_2xx || 0);
    return {
      host: node.host, source: node.bind_ip, conns: node.conns, state: node.success ? 'OK' : 'FAILED',
      qps: node.qps, p99: node.p99_ms, rate: node.requests_sent > 0 ? 100 * errors / node.requests_sent : null,
      notes: node.error_msg || '',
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
  const body = sorted.map(row => `<tr><td>${escapeHtml(row.host)}</td><td>${escapeHtml(row.source || t('automatic_source'))}</td>
    <td>${escapeHtml(row.state)}${row.notes ? '<br><small>' + escapeHtml(row.notes) + '</small>' : ''}</td>
    <td>${row.conns}</td><td>${metric(row.qps, 1)}</td><td>${metric(row.p99, 2, ' ms')}</td><td>${metric(row.rate, 2, '%')}</td></tr>`).join('');
  const markup = `<table class="jobs-table"><thead><tr>${header}</tr></thead><tbody>${body}</tbody></table>`;
  const selectedField = container.contains(document.activeElement) ? document.activeElement.dataset.field : null;
  container.innerHTML = markup;
  if (selectedField) container.querySelector('button[data-field="' + selectedField + '"]')?.focus({ preventScroll: true });
}

export async function showEndpointResults(jobId) {
  if (state.endpointLoading || state.displayedResults === jobId) return;
  state.endpointLoading = true;
  const panel = document.getElementById('endpoint-results');
  try {
    const resp = await fetch('/api/v1/jobs/' + encodeURIComponent(jobId) + '/endpoints',
      { signal: AbortSignal.timeout(3000) });
    if (!resp.ok) throw new Error(resp.status);
    const nodes = await resp.json();
    if (nodes !== null && !Array.isArray(nodes)) throw new Error('Invalid endpoint report');
    if (state.displayedJob !== jobId) return;
    panel.textContent = nodes?.length ? t('endpoints_title') : '';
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
