import { apiFetch, escapeHtml, writeApi } from './core.js';
import { onLanguageChange, t } from './i18n.js';
import { state } from './state.js';

export async function fetchClusterNodes() {
  try {
    const resp = await apiFetch('/api/cluster/nodes');
    if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
    const data = await resp.json();
    state.clusterNodes = data.nodes || [];
    const ids = new Set(state.clusterNodes.map(node => node.id));
    state.selectedNodeIds = new Set([...state.selectedNodeIds].filter(id => ids.has(id)));
    renderNodeList();
  } catch (e) {
    document.getElementById('node-list').textContent = `${t('no_nodes')}: ${e.message}`;
  }
}

export function renderNodeList() {
  const container = document.getElementById('node-list');
  const groups = new Map();
  for (const node of state.clusterNodes) {
    if (!groups.has(node.ssh_host)) groups.set(node.ssh_host, []);
    groups.get(node.ssh_host).push(node);
  }
  const hosts = Array.from(groups.values());
  document.getElementById('cluster-badge').textContent = hosts.length
    ? t('node_totals', { hosts: hosts.length, endpoints: state.clusterNodes.length })
    : t('no_nodes');
  container.innerHTML = hosts.map(nodes => {
    const groupLabel = nodes[0].local ? t('local_node') : nodes[0].ssh_host;
    const groupToggle = nodes.length > 1
      ? `<label class="host-toggle"><input type="checkbox" data-host-group> <span>${escapeHtml(t('select_host'))}</span></label>`
      : '';
    const endpoints = nodes.map(node => `<label class="node-endpoint">
      <input type="checkbox" data-endpoint value="${escapeHtml(node.id)}"
        ${state.selectedNodeIds.has(node.id) ? 'checked' : ''}>
      <span>${escapeHtml(node.local || !node.bind_ip ? t('automatic_source') : node.bind_ip)}</span>
    </label>`).join('');
    return `<fieldset class="node-group">
      <legend>${escapeHtml(groupLabel)}</legend>${groupToggle}${endpoints}
    </fieldset>`;
  }).join('');
  if (!hosts.length) container.textContent = t('no_nodes');
  updateHostSelections();
}

export function renderPreflightItems(items) {
  document.getElementById('preflight-result').textContent = items.map(node => {
    const probe = node.probe;
    const label = `${node.host}${node.bind_ip ? ' · ' + node.bind_ip : ''}`;
    const nodeState = t('probe_' + node.state);
    const slots = probe.free_slots == null ? '' : ` · slots ${probe.free_slots}/${node.required_slots}`;
    return `${label} · ${node.conns} connections · ${nodeState}${slots}${node.reason ? ' · ' + node.reason : ''}`;
  }).join('\n');
}

export async function preflightEndpoints() {
  const button = document.getElementById('preflight-button');
  const panel = document.getElementById('preflight-result');
  const url = document.getElementById('target-url').value;
  const connections = document.getElementById('concurrency').valueAsNumber;
  const nodes = getSelectedNodes();
  if (!url || !Number.isSafeInteger(connections) || connections < nodes.length || !nodes.length) {
    panel.textContent = t('invalid_form');
    return;
  }
  const selection = JSON.stringify([url, connections, nodes]);
  button.disabled = true;
  panel.textContent = t('probing');
  try {
    const resp = await writeApi('/api/cluster/preflight', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ url, connections, nodes, distributed: true }),
    });
    const detail = await resp.json();
    if (!resp.ok) throw new Error(detail.message || `HTTP ${resp.status}`);
    const current = JSON.stringify([document.getElementById('target-url').value,
      document.getElementById('concurrency').valueAsNumber, getSelectedNodes()]);
    if (selection !== current) return;
    renderPreflightItems(detail);
  } catch (e) {
    panel.textContent = e.message;
  } finally {
    if (panel.textContent === t('probing')) panel.textContent = '';
    button.disabled = false;
  }
}

export function updateEndpointPreview() {
  const selected = state.clusterNodes.filter(node => state.selectedNodeIds.has(node.id));
  const connections = document.getElementById('concurrency').valueAsNumber;
  const preview = document.getElementById('endpoint-preview');
  document.getElementById('preflight-result').textContent = '';
  preview.textContent = '';
  if (!selected.length || !Number.isSafeInteger(connections)) return;
  const totalRate = document.getElementById('global-rate').valueAsNumber;
  const endpointRate = document.getElementById('rate').valueAsNumber;
  if (connections < selected.length || (Number.isFinite(totalRate) &&
      (!Number.isSafeInteger(totalRate) || totalRate < selected.length || Number.isFinite(endpointRate)))) {
    preview.textContent = t('invalid_form');
    return;
  }
  const base = Math.floor(connections / selected.length);
  const remainder = connections % selected.length;
  preview.textContent = selected.map((node, index) =>
    {
      const rate = Number.isFinite(totalRate)
        ? Math.floor(totalRate / selected.length) + Number(index < totalRate % selected.length)
        : endpointRate;
      const suffix = Number.isFinite(rate) && rate > 0 ? ` · ${rate} QPS` : '';
      return `${node.ssh_host}${node.local || !node.bind_ip ? '' : ' · ' + node.bind_ip}: ${base + (index < remainder ? 1 : 0)}${suffix}`;
    }).join('  /  ');
}

export function updateHostSelections() {
  updateEndpointPreview();
  document.querySelectorAll('#node-list [data-host-group]').forEach(group => {
    const endpoints = Array.from(group.closest('fieldset').querySelectorAll('[data-endpoint]'));
    const selected = endpoints.filter(cb => cb.checked).length;
    group.checked = selected === endpoints.length;
    group.indeterminate = selected > 0 && !group.checked;
  });
}

export function onNodeSelectionChange(checkbox) {
  if (checkbox.checked) state.selectedNodeIds.add(checkbox.value);
  else state.selectedNodeIds.delete(checkbox.value);
  updateHostSelections();
}

export function selectHostEndpoints(checkbox) {
  const checked = checkbox.checked;
  checkbox.closest('fieldset').querySelectorAll('[data-endpoint]').forEach(endpoint => {
    endpoint.checked = checked;
    if (checked) state.selectedNodeIds.add(endpoint.value);
    else state.selectedNodeIds.delete(endpoint.value);
  });
  updateHostSelections();
}

export function onDistributedToggle() {
  const isDistributed = document.getElementById('distributed').checked;
  document.getElementById('node-selector').style.display = isDistributed ? 'block' : 'none';
}

export function selectAllNodes(checked) {
  const checkboxes = document.querySelectorAll('#node-list [data-endpoint]');
  checkboxes.forEach(cb => { cb.checked = checked; });
  state.selectedNodeIds = new Set(Array.from(checkboxes).filter(cb => cb.checked).map(cb => cb.value));
  updateHostSelections();
}

export function getSelectedNodes() {
  const checkboxes = document.querySelectorAll('#node-list [data-endpoint]:checked');
  return Array.from(checkboxes).map(cb => cb.value);
}

export function initNodes() {
  document.getElementById('target-url').addEventListener('input', updateEndpointPreview);
  for (const id of ['concurrency', 'rate', 'global-rate']) {
    document.getElementById(id).addEventListener('input', updateEndpointPreview);
  }
  document.getElementById('distributed').addEventListener('change', onDistributedToggle);
  document.getElementById('btn-select-all').addEventListener('click', () => selectAllNodes(true));
  document.getElementById('btn-deselect-all').addEventListener('click', () => selectAllNodes(false));
  document.getElementById('btn-refresh-nodes').addEventListener('click', fetchClusterNodes);
  document.getElementById('preflight-button').addEventListener('click', preflightEndpoints);
  document.getElementById('node-list').addEventListener('change', event => {
    const target = event.target;
    if (target.matches('[data-endpoint]')) onNodeSelectionChange(target);
    else if (target.matches('[data-host-group]')) selectHostEndpoints(target);
  });
  onLanguageChange(() => {
    if (state.clusterNodes.length) renderNodeList();
  });
}
