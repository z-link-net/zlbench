import { addLog, apiFetch, escapeHtml, metric, writeApi } from './core.js';
import { fetchJobEvidence, renderEndpointTable, summarizeJobEvidence, terminalEndpoints } from './endpoints.js';
import { onLanguageChange, t } from './i18n.js';
import { state } from './state.js';

const historyPageSize = 12;
let historyPage = 0;
const pairs = [];

export async function fetchJobs() {
  if (state.historyLoading) return;
  state.historyLoading = true;
  try {
    const resp = await apiFetch('/api/v1/jobs', { signal: AbortSignal.timeout(3000) });
    if (!resp.ok) throw new Error(resp.status);
    const body = await resp.text();
    if (!state.historyFailed && body === state.historyResponse) return;
    const snapshot = JSON.parse(body);
    if (!Array.isArray(snapshot)) throw new Error('Invalid history response');
    state.historyResponse = body;
    state.historyJobs = snapshot;
    state.historyFailed = false;
    renderHistory();
  } catch {
    state.historyFailed = true;
    document.getElementById('history-feedback').textContent = t('history_fetch_failed');
  } finally {
    state.historyLoading = false;
  }
}

function historyResult(job) {
  if (job.status === 'COMPLETED' && job.soak_verdict === 'INCOMPLETE') return 'INCOMPLETE';
  return job.status === 'COMPLETED' ? (job.sla_pass ? 'PASS' : 'FAIL') : job.status;
}

function endpointIds(job) {
  const spec = job.run_config?.spec;
  return spec ? (spec.distributed ? spec.nodes : ['local']) : (job.legacy_endpoint_ids || []);
}

function updateHistoryNodes() {
  const select = document.getElementById('history-node');
  const selected = select.value;
  const ids = Array.from(new Set(state.historyJobs.flatMap(endpointIds))).sort();
  const options = [new Option(t('history_any'), ''), ...ids.map(id => new Option(
    id === 'local' ? t('local_node') : id.replace(/^endpoint:/, ''), id))];
  if (select.options.length !== options.length || options.some((option, index) =>
    select.options[index].value !== option.value || select.options[index].text !== option.text)) {
    select.replaceChildren(...options);
    if (ids.includes(selected)) select.value = selected;
  }
  return select.value;
}

export function renderHistory() {
  const endpoint = updateHistoryNodes();
  const query = document.getElementById('history-search').value.trim().toLowerCase();
  const protocol = document.getElementById('history-protocol').value;
  const result = document.getElementById('history-state').value;
  const since = document.getElementById('history-since').value;
  const sinceMs = since ? new Date(since + 'T00:00:00').getTime() : 0;
  const pinnedOnly = document.getElementById('history-pinned').checked;
  const filtered = state.historyJobs.slice().sort((a, b) =>
    b.created_at_s - a.created_at_s || b.job_id.localeCompare(a.job_id, undefined, { numeric: true })).filter(job =>
    (!pinnedOnly || job.baseline_pinned) &&
    (!query || [job.project, job.job_id, job.target_url].some(v => (v || '').toLowerCase().includes(query))) &&
    (!protocol || job.protocol === protocol) && (!result || historyResult(job) === result) &&
    (!sinceMs || job.created_at_s * 1000 >= sinceMs) && (!endpoint || endpointIds(job).includes(endpoint)));
  const pages = Math.max(1, Math.ceil(filtered.length / historyPageSize));
  historyPage = Math.min(historyPage, pages - 1);
  const jobs = filtered.slice(historyPage * historyPageSize, (historyPage + 1) * historyPageSize);
  document.getElementById('history-page').textContent = t('history_page', { page: historyPage + 1, pages });
  document.getElementById('history-prev').disabled = historyPage === 0;
  document.getElementById('history-next').disabled = historyPage + 1 >= pages;
  document.getElementById('job-count-badge').textContent = state.historyJobs.length;
  document.getElementById('history-feedback').textContent = state.historyFailed ? t('history_fetch_failed') :
    t('history_count', { shown: filtered.length, total: state.historyJobs.length });
  const tbody = document.getElementById('jobs-table-body');
  if (!jobs.length) {
    const message = state.historyJobs.length ? 'history_no_matches' : 'empty_jobs';
    tbody.innerHTML = '<tr><td colspan="12" style="text-align:center;padding:1.5rem">' + escapeHtml(t(message)) + '</td></tr>';
  } else {
    tbody.innerHTML = jobs.map(j => {
      let badge = '<span class="badge-running">RUNNING</span>';
      if (j.status === 'COMPLETED') {
        badge = j.soak_verdict === 'INCOMPLETE' ? '<span class="badge-fail">' + escapeHtml(t('soak_incomplete')) + '</span>' :
          j.sla_pass ? '<span class="badge-pass">PASS</span>' : '<span class="badge-fail">FAIL</span>';
      } else if (j.status === 'FAILED') {
        badge = '<span class="badge-fail">ERROR</span>';
      } else if (j.status === 'CANCELLED') {
        badge = '<span class="badge-fail">' + escapeHtml(t('history_cancelled')) + '</span>';
      }
      const validity = j.sample_valid === null ? 'PENDING' : (j.sample_valid ? 'VALID' : `INVALID: ${escapeHtml(j.validity_reason || 'unknown')}`);
      const safeId = encodeURIComponent(j.job_id);
      return `<tr>
      <td style="font-family: monospace; color: var(--cyan);">${escapeHtml(j.job_id)}
        ${j.baseline_pinned ? '<br><small>' + escapeHtml(t('history_baseline_saved')) + '</small>' : ''}</td>
      <td>${escapeHtml(j.created_at_s > 0 ? new Date(j.created_at_s * 1000).toLocaleString() : '—')}</td>
      <td><strong>${escapeHtml(j.project)}</strong></td>
      <td style="color: var(--text-muted);">${escapeHtml(j.target_url)}</td>
      <td>${escapeHtml(j.protocol || '-')}</td>
      <td>${j.concurrency}</td>
      <td style="color: var(--cyan); font-weight: 700;">${j.qps.toFixed(1)}</td>
      <td style="color: var(--indigo);">${j.p99_ms.toFixed(2)} ms</td>
      <td style="color: ${j.errors > 0 ? 'var(--rose)' : 'var(--text-muted)'};">${j.errors}</td>
      <td>${badge}</td>
      <td>${validity}</td>
      <td>
        <div class="row-actions">
          ${j.baseline_pinned || (j.status === 'COMPLETED' && j.sample_valid === true)
            ? `<button type="button" class="action-link" data-action="baseline-pin" data-job-id="${escapeHtml(j.job_id)}">${escapeHtml(t(j.baseline_pinned ? 'history_unpin' : 'history_pin'))}</button>` : ''}
          <a class="action-link" href="/api/v1/jobs/${safeId}/summary.md" target="_blank" rel="noopener" title="Markdown">${escapeHtml(t('row_markdown'))}</a>
          <a class="action-link" href="/api/v1/jobs/${safeId}/report.html" target="_blank" rel="noopener" title="HTML">${escapeHtml(t('row_html'))}</a>
          <a class="action-link" href="/api/v1/jobs/${safeId}/metrics" target="_blank" rel="noopener" title="Metrics">${escapeHtml(t('row_metrics'))}</a>
          <a class="action-link" href="/api/v1/jobs/${safeId}/endpoints" target="_blank" rel="noopener" title="Endpoints JSON">${escapeHtml(t('row_json'))}</a>
          <button type="button" class="action-link" data-action="review-endpoints" data-job-id="${escapeHtml(j.job_id)}" title="${escapeHtml(t('endpoints_title'))}">${escapeHtml(t('row_endpoints'))}</button>
          ${j.scenario === 'soak' ? `<button type="button" class="action-link" data-action="review-soak" data-job-id="${escapeHtml(j.job_id)}" title="${escapeHtml(t('soak_report'))}">${escapeHtml(t('row_stability'))}</button>` : ''}
          <button type="button" class="action-link" data-action="review-run" data-job-id="${escapeHtml(j.job_id)}" title="${escapeHtml(t(j.run_config ? 'history_rerun' : 'history_rerun_legacy'))}" ${j.run_config ? '' : 'disabled'}>${escapeHtml(t(j.run_config ? 'row_rerun' : 'row_unavailable'))}</button>
        </div>
      </td>
    </tr>`;
    }).join('');
  }
  updateHistoryComparisonOptions();
  renderHistoryComparison();
  void renderPairs();
}

async function toggleBaseline(button) {
  const job = state.historyJobs.find(row => row.job_id === button.dataset.jobId);
  if (!job) return;
  if (job.archived_only && !window.confirm(t('history_unpin_confirm'))) return;
  const path = '/api/v1/jobs/' + encodeURIComponent(job.job_id) + (job.baseline_pinned ? '/unpin' : '/pin');
  button.disabled = true;
  try {
    const resp = await writeApi(path, { method: 'POST', signal: AbortSignal.timeout(5000) });
    const result = await resp.json();
    if (!resp.ok) throw new Error(result.message || String(resp.status));
    await fetchJobs();
  } catch (error) {
    document.getElementById('history-feedback').textContent = error.message;
  } finally {
    button.disabled = false;
  }
}

export async function reviewEndpoints(jobId) {
  state.historyReportId = jobId;
  const panel = document.getElementById('history-endpoints');
  const status = document.getElementById('history-endpoint-status');
  panel.hidden = false;
  status.textContent = jobId + ' · ' + t('history_endpoint_loading');
  const summary = document.getElementById('history-job-evidence');
  summary.textContent = '';
  renderEndpointTable('history-endpoint-table', []);
  panel.scrollIntoView({ block: 'nearest' });
  try {
    const { evidence, nodes } = await fetchJobEvidence(jobId);
    if (state.historyReportId !== jobId) return;
    status.textContent = jobId + ' · ' + t(nodes?.length ? 'endpoints_title' : 'history_endpoint_empty');
    summary.textContent = summarizeJobEvidence(evidence);
    renderEndpointTable('history-endpoint-table', terminalEndpoints(nodes));
  } catch {
    if (state.historyReportId === jobId) status.textContent = jobId + ' · ' + t('history_endpoint_failed');
  }
}

let soakReportId = '';

async function reviewSoak(jobId) {
  soakReportId = jobId;
  const panel = document.getElementById('history-soak');
  const feedback = document.getElementById('history-soak-feedback');
  const content = document.getElementById('history-soak-data');
  panel.hidden = false;
  feedback.textContent = jobId + ' · ' + t('soak_report_loading');
  content.replaceChildren();
  panel.scrollIntoView({block: 'nearest'});
  try {
    const path = '/api/v1/jobs/' + encodeURIComponent(jobId) + '/soak';
    const response = await apiFetch(path, {signal: AbortSignal.timeout(3000)});
    if (!response.ok) throw new Error(response.status);
    const report = await response.json();
    if (soakReportId !== jobId) return;
    if (!Array.isArray(report?.endpoints) || !Array.isArray(report.trend)) {
      feedback.textContent = jobId + ' · ' + t('soak_report_empty');
      return;
    }
    const cells = values => values.map(value => '<td>' + escapeHtml(value) + '</td>').join('');
    const table = (headings, rows) => '<table class="jobs-table"><thead><tr>' + headings.map(text =>
      '<th scope="col">' + escapeHtml(text) + '</th>').join('') + '</tr></thead><tbody>' + rows.map(row =>
      '<tr>' + cells(row) + '</tr>').join('') + '</tbody></table>';
    const displayNode = node => [node.host, node.source].filter(Boolean).join(' · ');
    const rss = value => metric(value == null ? null : value / 1024, 1);
    const fds = value => value == null ? '—' : value;
    const summary = report.endpoints.map(node => {
      const breach = node.first_failure;
      return [displayNode(node), node.intervals,
        [node.first_rss_kb, node.peak_rss_kb, node.last_rss_kb].map(rss).join(' / '),
        [node.first_fds, node.peak_fds, node.last_fds].map(fds).join(' / '),
        breach ? metric(breach.elapsed_s, 1, ' s') + ' · ' + t('soak_' + breach.reason) : '—',
        node.sample_loss ? t('soak_' + node.sample_loss) : node.incomplete ? t('soak_incomplete') : '—'];
    });
    const endpoints = new Map(report.endpoints.map(node => [node.index, displayNode(node)]));
    const trend = report.trend.map(point =>
      [endpoints.get(point.endpoint) || '—', metric(point.elapsed_s, 1, ' s'),
       metric(point.qps, 1), metric(point.error_rate_pct, 2, '%'), rss(point.rss_kb), fds(point.fds),
       point.evaluated ? t('soak_observed_windows') : t('soak_observed_only')]);
    const settings = report.settings;
    const label = [jobId, t('soak_interval') + ' ' + metric(settings.interval_s, 1, ' s')];
    if (report.verdict) label.push(report.verdict === 'INCOMPLETE' ? t('soak_incomplete') : report.verdict);
    const job = state.historyJobs.find(entry => entry.job_id === jobId);
    if (typeof job?.overall_sla_pass === 'boolean') label.push(t('soak_overall_sla') + ' ' + (job.overall_sla_pass ? 'PASS' : 'FAIL'));
    if (report.cluster_first_failure) {
      const breach = report.cluster_first_failure;
      label.push(t('soak_cluster_breach') + ' ' + metric(breach.elapsed_s, 1, ' s') + ' · ' + t('soak_' + breach.reason));
    }
    if (settings.max_rss_growth_pct > 0) label.push(t('soak_rss_limit') + ' ' + settings.max_rss_growth_pct + '%');
    if (report.incomplete) label.push(t('soak_report_partial'));
    if (report.trend_truncated) label.push(t('soak_report_recent'));
    feedback.textContent = label.join(' · ');
    const overview = report.trend_truncated ? report.endpoints.flatMap(node => (node.full_trend || []).map(bucket =>
      [displayNode(node), metric(bucket.first_s, 1, ' s') + ' – ' + metric(bucket.last_s, 1, ' s'),
       metric(bucket.min_qps, 1), rss(bucket.peak_rss_kb), fds(bucket.peak_fds), bucket.window_count])) : [];
    content.innerHTML = table([t('history_node'), t('soak_observed_windows'),
      t('soak_rss') + ' · ' + t('soak_resource_range'), t('soak_fds') + ' · ' + t('soak_resource_range'),
      t('soak_first_failure'), t('soak_evidence')], summary) +
      (overview.length ? '<details><summary>' + escapeHtml(t('soak_full_trend')) + '</summary>' +
        table([t('history_node'), t('soak_elapsed'), t('label_min_qps'), t('soak_rss'), t('soak_fds'), t('soak_observed_windows')], overview) + '</details>' : '') +
      '<div style="max-height:24rem;overflow:auto">' +
      table([t('history_node'), t('soak_elapsed'), 'QPS', t('history_error_rate'), t('soak_rss'), t('soak_fds'), t('soak_window_status')], trend) +
      '</div><a class="action-link" href="' + escapeHtml(path) + '" target="_blank" rel="noopener">JSON</a>';
  } catch {
    if (soakReportId === jobId) feedback.textContent = jobId + ' · ' + t('soak_report_failed');
  }
}

export function reviewRun(jobId) {
  const run = state.historyJobs.find(job => job.job_id === jobId)?.run_config;
  if (!run) return;
  const spec = run.spec;
  const dialog = document.getElementById('history-rerun');
  dialog.dataset.jobId = jobId;
  document.getElementById('history-rerun-feedback').textContent = '';
  document.getElementById('history-rerun-details').textContent = [
    jobId + ' · ' + spec.project,
    t('th_target_url') + ' · ' + spec.target_url,
    spec.scenario + ' · ' + spec.protocol + ' · ' + t('th_conns') + ' ' + spec.concurrency + ' · ' + spec.duration_s + ' s',
    t('history_threads') + ' ' + (spec.thread_count ?? '—') + ' · ' + t('label_streams') + ' ' + (spec.streams ?? 1),
    t('label_warmup') + ' ' + (spec.warmup_s ?? 'auto') + ' · ' + t('label_cpu_offset') + ' ' + (spec.cpu_offset ?? 0),
    t('label_rate') + ' ' + (spec.rate_limit ?? '—') + ' · ' + t('label_global_rate') + ' ' + (spec.global_rate_limit ?? '—'),
    t('label_sut_id') + ' · ' + (spec.sut_id || '—'),
    'DNS ' + spec.dns_resolver + ' · TLS ' + spec.verify_tls + ' · IPv6 ' + spec.prefer_ipv6,
    t('history_transport') + ' · ' + run.transport + (run.agent_port ? ':' + run.agent_port : '') + (run.ssh_bind_ip ? ' · ' + run.ssh_bind_ip : ''),
    t('history_node') + ' · ' + (spec.nodes.length ? spec.nodes.join(', ') : t('local_node')),
    t('history_sla') + ' · QPS ≥ ' + spec.min_qps + ' · P99 ≤ ' + spec.max_p99_ms + ' ms · ' + t('history_error_rate') + ' ≤ ' + spec.max_error_rate + '%',
  ].join('\n');
  dialog.showModal();
}

export async function rerunJob() {
  if (state.submissionPending) return;
  const dialog = document.getElementById('history-rerun');
  const button = document.getElementById('history-rerun-start');
  const feedback = document.getElementById('history-rerun-feedback');
  state.submissionPending = true;
  button.disabled = true;
  try {
    const response = await writeApi('/api/v1/jobs/' + encodeURIComponent(dialog.dataset.jobId) + '/rerun', { method: 'POST' });
    const result = await response.json();
    if (!response.ok) {
      const reasons = (result.endpoints || []).filter(node => node.reason).map(node => node.host + ' · ' + node.reason);
      throw new Error([result.message || response.status, ...reasons].join(' / '));
    }
    state.isRunning = true;
    state.activeJobId = result.job_id;
    addLog('pass', t('history_rerun_started', { job: result.job_id }));
    dialog.close();
    fetchJobs();
    const { pollStatus } = await import('./runner.js');
    void pollStatus();
  } catch (error) {
    feedback.textContent = error.message;
  } finally {
    button.disabled = false;
    state.submissionPending = false;
  }
}

function updateHistoryComparisonOptions() {
  const completed = state.historyJobs.filter(job => job.status === 'COMPLETED').sort((a, b) =>
    Number(b.baseline_pinned) - Number(a.baseline_pinned) || b.created_at_s - a.created_at_s);
  for (const id of ['history-baseline', 'history-candidate']) {
    const select = document.getElementById(id);
    const selected = select.value;
    const options = [new Option(t('history_choose'), '')];
    for (const job of completed) options.push(new Option(`${job.baseline_pinned ? "★ " : ""}${job.job_id} · ${job.project}`, job.job_id));
    if (select.options.length === options.length && options.every((option, i) =>
      option.value === select.options[i].value && option.text === select.options[i].text)) continue;
    select.replaceChildren(...options);
    if (completed.some(job => job.job_id === selected)) select.value = selected;
  }
}

function comparisonConfiguration() {
  return [
    [t('scenario_label'), job => job.run_config?.spec.scenario ?? job.scenario],
    [t('history_requested_proto'), job => job.run_config?.spec.protocol],
    [t('history_threads'), job => job.run_config?.spec.thread_count],
    [t('label_warmup'), job => job.run_config?.spec.warmup_s],
    [t('label_streams'), job => job.run_config?.spec.streams],
    [t('label_cpu_offset'), job => job.run_config?.spec.cpu_offset],
    [t('label_rate'), job => job.run_config?.spec.rate_limit],
    [t('label_global_rate'), job => job.run_config?.spec.global_rate_limit],
    [t('label_dns_resolver'), job => job.run_config?.spec.dns_resolver],
    [t('label_verify_tls'), job => job.run_config?.spec.verify_tls],
    [t('label_ipv6'), job => job.run_config?.spec.prefer_ipv6],
    [t('history_transport'), job => job.run_config?.transport],
    ['Agent port', job => job.run_config?.agent_port],
    [t('history_source') + ' (SSH)', job => job.run_config?.ssh_bind_ip],
    [t('history_node'), job => job.run_config?.spec.nodes?.join(', ') || (job.run_config?.spec ? t('local_node') : null)],
    [t('label_min_qps'), job => job.run_config?.spec.min_qps],
    [t('label_sla_p99'), job => job.run_config?.spec.max_p99_ms],
    [t('label_max_errors'), job => job.run_config?.spec.max_error_rate],
    [t('soak_interval'), job => job.run_config?.spec.soak_settings?.interval_s],
    [t('soak_endpoint_qps'), job => job.run_config?.spec.soak_settings?.endpoint_min_qps],
    [t('soak_rss_limit'), job => job.run_config?.spec.soak_settings?.max_rss_growth_pct],
  ];
}

function workloadKey(job) {
  return JSON.stringify([job.target_url, job.protocol, job.concurrency, job.scenario,
    job.run_config?.spec.duration_s ?? job.duration_s,
    ...comparisonConfiguration().map(([, value]) => value(job))]);
}

function renderHistoryComparison() {
  const baseline = state.historyJobs.find(job => job.job_id === document.getElementById('history-baseline').value);
  const candidate = state.historyJobs.find(job => job.job_id === document.getElementById('history-candidate').value);
  const panel = document.getElementById('history-comparison');
  panel.hidden = !baseline || !candidate;
  if (panel.hidden) return;
  if (baseline === candidate) {
    panel.textContent = t('history_choose_distinct');
    return;
  }

  const haveSavedConfigs = Boolean(baseline.run_config?.spec && candidate.run_config?.spec);
  const configurationFields = comparisonConfiguration();
  const fields = [
    [t('th_target_url'), job => job.target_url],
    [t('th_protocol'), job => job.protocol],
    [t('th_conns'), job => job.concurrency],
    [t('label_duration'), job => (job.run_config?.spec.duration_s ?? job.duration_s) + ' s'],
    ...configurationFields,
    [t('label_sut_id'), job => job.run_config?.spec.sut_id],
    [t('th_sample_valid'), job => job.sample_valid === true ? historyResult(job) : job.validity_reason || '—'],
    ['QPS', job => metric(job.qps, 1)],
    ['P99', job => metric(job.p99_ms, 2, ' ms')],
    [t('kpi_errors'), job => metric(job.error_rate_pct, 2, '%')],
  ];
  const rows = fields.map(([name, value]) =>
    `<tr><th scope="row">${escapeHtml(name)}</th><td>${escapeHtml(value(baseline) ?? '—')}</td><td>${escapeHtml(value(candidate) ?? '—')}</td></tr>`).join('');
  const differs = haveSavedConfigs && workloadKey(baseline) !== workloadKey(candidate);
  panel.innerHTML = `<p>${escapeHtml(t(differs ? 'history_different' : haveSavedConfigs ? 'history_saved_match' : 'history_raw'))}</p>
    <table class="jobs-table"><thead><tr><th></th>
      <th scope="col">${escapeHtml(baseline.job_id)}</th><th scope="col">${escapeHtml(candidate.job_id)}</th>
    </tr></thead><tbody>${rows}</tbody></table>`;
  const verdict = panel.querySelector('p');
  if (differs || !haveSavedConfigs) return;
  if (baseline.sample_valid !== true || candidate.sample_valid !== true) {
    verdict.textContent = t('compare_invalid');
    return;
  }
  verdict.textContent = t('compare_loading');
  const mode = document.getElementById("history-compare-mode").value;
  void Promise.all([fetchJobEvidence(baseline.job_id), fetchJobEvidence(candidate.job_id)])
    .then(([a, b]) => {
      if (!verdict.isConnected) return;
      const reason = compareEvidence(a, b, mode);
      if (reason) {
        verdict.textContent = t(reason);
        return;
      }
      const change = (reference, value) => reference > 0 ? metric(100 * (value / reference - 1), 2, '%') : '—';
      verdict.textContent = t('compare_delta', {
        qps: change(baseline.qps, candidate.qps), p99: change(baseline.p99_ms, candidate.p99_ms),
        baseCpu: metric(workerCpu(a), 2), candidateCpu: metric(workerCpu(b), 2),
      });
    }).catch(() => { if (verdict.isConnected) verdict.textContent = t('compare_missing'); });
}

const workerCpu = sample => sample.evidence.report.generator.worker_cpu_sum_ns /
    sample.evidence.report.requests_completed / 1000;
const affinity = nodes => nodes.map(node => [node.host, node.bind_ip, node.worker_cpu_ids]);
const builds = nodes => nodes.map(node => node.generator?.binary_sha256);

function compareEvidence(a, b, mode) {
  const reports = [a.evidence.report, b.evidence.report];
  if (reports.some(report => !report || !report.requests_completed || !report.generator?.cpu_sampled_workers ||
      !report.client_samples) || !a.nodes?.length || !b.nodes?.length) return 'compare_missing';
  if (reports.some(report => report.requests_inflight || report.requests_aborted_at_stop ||
      report.requests_drained_failed || report.client_softnet_drops || report.client_saturation === 'critical')) return 'compare_invalid';
  const validAffinity = nodes => nodes.every(node => node.worker_cpu_ids?.length && node.worker_cpu_ids.every(Number.isInteger));
  if (!validAffinity(a.nodes) || !validAffinity(b.nodes)) return 'compare_missing';
  if (JSON.stringify(affinity(a.nodes)) !== JSON.stringify(affinity(b.nodes))) return 'compare_affinity';
  const paced = [...a.nodes, ...b.nodes].filter(node => node.target_rate_qps > 0);
  if (paced.some(node => !(node.duration_s > 0) ||
      Math.abs(node.requests_sent / node.duration_s / node.target_rate_qps - 1) > 0.02)) return 'compare_rate';
  const aBuilds = builds(a.nodes);
  const bBuilds = builds(b.nodes);
  if ([...aBuilds, ...bBuilds].some(hash => typeof hash !== 'string' || !/^[a-f0-9]{64}$/.test(hash))) return 'compare_build_missing';
  const sameBuild = JSON.stringify(aBuilds) === JSON.stringify(bBuilds);
  const aSut = a.run_config?.spec.sut_id || '';
  const bSut = b.run_config?.spec.sut_id || '';
  if (mode !== 'repeat' && (!aSut || !bSut)) return 'compare_sut_missing';
  if (mode === 'generator' ? aSut !== bSut || sameBuild :
      !sameBuild || (mode === 'sut' ? aSut === bSut : aSut !== bSut)) return 'compare_factor';
  if ([...a.nodes, ...b.nodes].some(node => node.client_softnet_drops == null || !node.client_samples)) return 'compare_missing';
  return '';
}

function addPair() {
  const a = document.getElementById('history-baseline').value;
  const b = document.getElementById('history-candidate').value;
  const panel = document.getElementById('history-pairs');
  if (!a || !b || a === b || pairs.some(pair => pair.includes(a) || pair.includes(b)) || pairs.length >= 16) {
    panel.hidden = false;
    panel.textContent = t('compare_pair_error');
    return;
  }
  pairs.push([a, b]);
  void renderPairs();
}

let pairsRevision = 0;
async function renderPairs() {
  const revision = ++pairsRevision;
  const panel = document.getElementById('history-pairs');
  panel.hidden = pairs.length === 0;
  if (panel.hidden) return;
  panel.textContent = t('compare_loading');
  const mode = document.getElementById('history-compare-mode').value;
  const rows = await Promise.all(pairs.map(async ([a, b]) => {
    const left = state.historyJobs.find(job => job.job_id === a);
    const right = state.historyJobs.find(job => job.job_id === b);
    const row = { label: `${a} → ${b}` };
    if (!left?.run_config || !right?.run_config) return { ...row, reason: 'compare_missing' };
    if (left.sample_valid !== true || right.sample_valid !== true) return { ...row, reason: 'compare_invalid' };
    if (workloadKey(left) !== workloadKey(right)) return { ...row, reason: 'history_different' };
    try {
      const [before, after] = await Promise.all([fetchJobEvidence(a), fetchJobEvidence(b)]);
      const reason = compareEvidence(before, after, mode);
      if (reason) return { ...row, reason };
      const key = JSON.stringify([workloadKey(left), affinity(before.nodes), builds(before.nodes), builds(after.nodes),
        before.run_config.spec.sut_id, after.run_config.spec.sut_id]);
      return { ...row, key, before: [left.qps, left.p99_ms, workerCpu(before)],
        after: [right.qps, right.p99_ms, workerCpu(after)] };
    } catch {
      return { ...row, reason: 'compare_missing' };
    }
  }));
  if (revision !== pairsRevision) return;
  const group = rows.find(row => row.key)?.key;
  const valid = rows.filter(row => row.key && row.key === group);
  const range = values => {
    values.sort((a, b) => a - b);
    const center = (values[Math.floor((values.length - 1) / 2)] + values[Math.floor(values.length / 2)]) / 2;
    return `${metric(center, 2)} (${metric(values[0], 2)}–${metric(values.at(-1), 2)})`;
  };
  const table = valid.length >= 3 ? `<table class="jobs-table">
    <thead><tr><th>${escapeHtml(t('compare_median_range'))}</th><th>${escapeHtml(t('history_baseline'))}</th>
      <th>${escapeHtml(t('history_candidate'))}</th></tr></thead><tbody>
    ${['QPS', 'p99 (ms)', 'CPU (µs/req)'].map((label, i) => `<tr><th>${escapeHtml(label)}</th>
      <td>${range(valid.map(row => row.before[i]))}</td><td>${range(valid.map(row => row.after[i]))}</td></tr>`).join('')}
    </tbody></table>` : '';
  panel.innerHTML = `<p>${escapeHtml(t(valid.length >= 3 ? 'compare_group' : 'compare_group_pending', { count: valid.length }))}</p>
    <ul>${rows.map(row => `<li>${escapeHtml(row.label)} · ${escapeHtml(t(row.reason ||
      (row.key === group ? 'compare_pair_valid' : 'compare_group_mismatch')))}</li>`).join('')}</ul>${table}`;
}

export function initHistory() {
  document.getElementById('history-import-open').addEventListener('click', () => {
    document.getElementById('history-import-feedback').textContent = '';
    document.getElementById('history-import-dialog').showModal();
  });
  document.getElementById('history-import-file').addEventListener('change', async event => {
    const file = event.target.files?.[0];
    if (!file) return;
    document.getElementById('history-import-text').value = await file.text();
  });
  document.getElementById('history-import-submit').addEventListener('click', async () => {
    const feedback = document.getElementById('history-import-feedback');
    const log = document.getElementById('history-import-text').value.trim();
    const project = document.getElementById('history-import-project').value.trim();
    const target_url = document.getElementById('history-import-target').value.trim();
    try {
      const resp = await writeApi('/api/v1/jobs/import', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ project, target_url, log }),
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) throw new Error(data.message || String(resp.status));
      feedback.textContent = t('history_import_ok', { job: data.job_id });
      addLog('pass', `Imported CLI log as ${data.job_id} (QPS=${data.qps})`);
      await fetchJobs();
      document.getElementById('history-import-dialog').close();
    } catch (err) {
      feedback.textContent = t('history_import_err', { msg: err.message || err });
    }
  });
  document.getElementById('history-search').addEventListener('input', renderHistory);
  document.getElementById('history-since').addEventListener('input', renderHistory);
  for (const id of ['history-protocol', 'history-state', 'history-node', 'history-pinned']) {
    document.getElementById(id).addEventListener('change', () => { historyPage = 0; renderHistory(); });
  }
  for (const id of ['history-baseline', 'history-candidate']) {
    document.getElementById(id).addEventListener('change', renderHistoryComparison);
  }
  document.getElementById('history-compare-mode').addEventListener('change', () => {
    renderHistoryComparison();
    void renderPairs();
  });
  document.getElementById('history-pair-add').addEventListener('click', addPair);
  document.getElementById('history-pair-clear').addEventListener('click', () => { pairs.length = 0; void renderPairs(); });
  for (const [id, delta] of [['history-prev', -1], ['history-next', 1]]) {
    document.getElementById(id).addEventListener('click', () => { historyPage += delta; renderHistory(); });
  }
  document.getElementById('history-rerun-start').addEventListener('click', rerunJob);
  document.getElementById('jobs-table-body').addEventListener('click', event => {
    const button = event.target.closest('[data-action]');
    if (!button) return;
    if (button.dataset.action === 'review-endpoints') reviewEndpoints(button.dataset.jobId);
    else if (button.dataset.action === 'baseline-pin') void toggleBaseline(button);
    else if (button.dataset.action === 'review-run') reviewRun(button.dataset.jobId);
    else if (button.dataset.action === 'review-soak') reviewSoak(button.dataset.jobId);
  });
  onLanguageChange(renderHistory);
}
