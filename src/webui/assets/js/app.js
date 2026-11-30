import { initChart } from './chart.js';
import { initCi, updateCiSnippets } from './ci.js';
import { initCore } from './core.js';
import { initEndpoints } from './endpoints.js';
import { fetchJobs, initHistory } from './history.js';
import { currentLanguage, setLang, toggleLang } from './i18n.js';
import { fetchClusterNodes, initNodes } from './nodes.js';
import { initRunner, pollStatus } from './runner.js';

// 先挂事件与语言回调，再渲染首屏，最后启动轮询。
initCore();
initChart();
initEndpoints();
initNodes();
initHistory();
initCi();
initRunner();
document.getElementById('lang-toggle').addEventListener('click', toggleLang);

updateCiSnippets();
fetchClusterNodes();
setLang(currentLanguage());
pollStatus();

function refreshVisible() {
  if (document.hidden) return;
  void pollStatus();
  if (document.getElementById('history-tab').classList.contains('active')) void fetchJobs();
}

setInterval(() => { if (!document.hidden) void pollStatus(); }, 1000);
setInterval(() => {
  if (!document.hidden && document.getElementById('history-tab').classList.contains('active')) void fetchJobs();
}, 15000);
document.addEventListener('visibilitychange', refreshVisible);
