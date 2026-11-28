import { addLog, writeApi } from './core.js';
import { fetchJobs } from './history.js';
import { t } from './i18n.js';
import { getSelectedNodes, renderPreflightItems } from './nodes.js';

export function updateCiSnippets() {
  const proj = document.getElementById('ci-project').value || 'my-project';
  const url = document.getElementById('ci-url').value || 'http://127.0.0.1:8080/';
  const conns = document.getElementById('ci-conns').value || '1000';
  const dur = document.getElementById('ci-dur').value || '10';
  const p99 = document.getElementById('ci-p99').value || '20';
  const type = document.getElementById('ci-type').value;
  const host = window.location.host || '127.0.0.1:8091';

  let code = '';
  if (type === 'curl') {
    code = `# One-Line CI/CD Performance Gate (Fail-Closed)\n` +
      `curl -f -s -X POST http://${host}/api/v1/benchmark \\\n` +
      `  -H "Content-Type: application/json" \\\n` +
      `  -d '{\n` +
      `    "project": "${proj}",\n` +
      `    "url": "${url}",\n` +
      `    "concurrency": ${conns},\n` +
      `    "duration_s": ${dur},\n` +
      `    "sla_p99_ms": ${p99}\n` +
      `  }'`;
  } else if (type === 'github') {
    code = `name: Performance Gate\non: [pull_request]\n\njobs:\n  zlbench-gate:\n    runs-on: ubuntu-latest\n    steps:\n` +
      `      - name: Trigger ZLBench Performance Gate\n` +
      `        run: |\n` +
      `          RESP=$(curl -s -w "\\n%{http_code}" -X POST http://${host}/api/v1/benchmark \\\n` +
      `            -H "Content-Type: application/json" \\\n` +
      `            -d '{"project": "${proj}", "url": "${url}", "concurrency": ${conns}, "duration_s": ${dur}, "sla_p99_ms": ${p99}}')\n` +
      `          HTTP_CODE=$(echo "$RESP" | tail -n1)\n` +
      `          BODY=$(echo "$RESP" | sed '$d')\n` +
      `          echo "$BODY"\n` +
      `          if [ "$HTTP_CODE" -ne 200 ]; then\n` +
      `            echo "❌ SLA Gate Failed with HTTP $HTTP_CODE"\n` +
      `            exit 1\n` +
      `          fi\n` +
      `          echo "✅ Performance SLA Passed!"`;
  } else if (type === 'gitlab') {
    code = `performance-gate:\n  stage: test\n  image: curlimages/curl:latest\n  script:\n` +
      `    - |\n` +
      `      curl -f -s -X POST http://${host}/api/v1/benchmark \\\n` +
      `        -H "Content-Type: application/json" \\\n` +
      `        -d '{"project": "${proj}", "url": "${url}", "concurrency": ${conns}, "duration_s": ${dur}, "sla_p99_ms": ${p99}}'`;
  }
  document.getElementById('ci-snippet-code').textContent = code;
}

export function copyCiSnippet() {
  const text = document.getElementById('ci-snippet-code').textContent;
  navigator.clipboard.writeText(text).then(() => {
    const btn = document.getElementById('ci-copy');
    btn.textContent = t('msg_copied');
    setTimeout(() => { btn.textContent = t('btn_copy'); }, 2000);
  });
}

export async function triggerCiTestNow() {
  const distributed = document.getElementById('distributed').checked;
  const nodes = distributed ? getSelectedNodes() : [];
  if (distributed && nodes.length === 0) {
    addLog('err', t('invalid_form'));
    return;
  }
  const payload = {
    project: document.getElementById('ci-project').value || 'manual-ci',
    url: document.getElementById('ci-url').value,
    proto: 'h1',
    connections: parseInt(document.getElementById('ci-conns').value),
    duration_s: parseFloat(document.getElementById('ci-dur').value),
    sla_p99_ms: parseFloat(document.getElementById('ci-p99').value),
    distributed,
    nodes,
  };
  addLog('info', `Triggering CI Job for project '${payload.project}'...`);
  try {
    const resp = await writeApi('/api/v1/jobs', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    const data = await resp.json();
    if (!resp.ok) {
      if (Array.isArray(data.endpoints)) renderPreflightItems(data.endpoints);
      throw new Error(data.message || `HTTP ${resp.status}`);
    }
    addLog('pass', t('msg_job_queued', { id: data.job_id }));
    fetchJobs();
  } catch (e) {
    addLog('err', t('msg_job_failed', { err: e.message }));
  }
}

export function switchCiTab(tab, btn) {
  document.querySelectorAll('#ci-tab-generator, #ci-tab-history, #ci-tab-apidoc').forEach(el => { el.style.display = 'none'; });
  document.getElementById('ci-tab-' + tab).style.display = 'block';
  btn.parentElement.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  if (tab === 'history') fetchJobs();
}

export function initCi() {
  document.querySelectorAll('.tab-btn[data-tab]').forEach(button => {
    button.addEventListener('click', () => switchCiTab(button.dataset.tab, button));
  });
  document.getElementById('nav-history').addEventListener('click', () => {
    switchCiTab('history', document.getElementById('history-tab'));
  });
  for (const id of ['ci-project', 'ci-url', 'ci-conns', 'ci-dur', 'ci-p99']) {
    document.getElementById(id).addEventListener('input', updateCiSnippets);
  }
  document.getElementById('ci-type').addEventListener('change', updateCiSnippets);
  document.getElementById('ci-copy').addEventListener('click', copyCiSnippet);
  document.getElementById('ci-trigger').addEventListener('click', triggerCiTestNow);
}
