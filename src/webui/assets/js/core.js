import { onLanguageChange, t } from './i18n.js';
import { state } from './state.js';

export function escapeHtml(value) {
  return String(value ?? '').replace(/[&<>"']/g, ch => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[ch]));
}

export function metric(value, digits, suffix = '') {
  return Number.isFinite(value) ? value.toFixed(digits) + suffix : '—';
}

export function apiFetch(path, options = {}) {
  const headers = new Headers(options.headers);
  const token = document.getElementById('api-token').value.trim();
  if (token) headers.set('Authorization', 'Bearer ' + token);
  return fetch(path, { ...options, headers, redirect: 'error' });
}

export function writeApi(path, options) {
  const headers = new Headers(options.headers);
  const token = document.getElementById('api-token').value.trim();
  if (state.authRequired && !token) throw new Error(t('auth_needed'));
  if (token) headers.set('Authorization', 'Bearer ' + token);
  return fetch(path, { ...options, headers, redirect: 'error' });
}

export function addLog(level, msg) {
  const box = document.getElementById('log-box');
  const now = new Date().toTimeString().split(' ')[0];
  const line = document.createElement('div');
  line.className = 'log-line';
  let badge = 'log-info';
  if (level === 'pass') badge = 'log-pass';
  if (level === 'warn') badge = 'log-warn';
  if (level === 'err') badge = 'log-err';
  line.innerHTML = `<span class="log-time">[${now}]</span><span class="${badge}">[${level.toUpperCase()}]</span> ${escapeHtml(msg)}`;
  box.appendChild(line);
  box.scrollTop = box.scrollHeight;
}

export function clearLogs() {
  document.getElementById('log-box').innerHTML = '';
}

export function renderConnectionStatus() {
  const notice = document.getElementById('status-connection');
  notice.hidden = !state.statusDisconnected;
  notice.textContent = !state.statusDisconnected ? '' : state.lastStatusUpdate
    ? t('status_disconnected', { time: state.lastStatusUpdate.toLocaleTimeString() })
    : t('status_never_updated');
}

export function initCore() {
  document.getElementById('btn-clear-logs').addEventListener('click', clearLogs);
  onLanguageChange(renderConnectionStatus);
}
