import { state } from './state.js';

const canvas = document.getElementById('perfCanvas');
const ctx = canvas.getContext('2d');

function resizeCanvas() {
  canvas.width = canvas.parentElement.clientWidth;
  canvas.height = canvas.parentElement.clientHeight;
}

export function drawChart() {
  const w = canvas.width;
  const h = canvas.height;
  ctx.clearRect(0, 0, w, h);

  ctx.strokeStyle = 'rgba(255, 255, 255, 0.05)';
  ctx.lineWidth = 1;
  for (let y = 30; y < h; y += 40) {
    ctx.beginPath();
    ctx.moveTo(0, y);
    ctx.lineTo(w, y);
    ctx.stroke();
  }

  const history = state.qpsHistory;
  if (history.length < 2) return;

  const maxQps = Math.max(...history, 1000);
  const stepX = w / (state.maxPoints - 1);

  ctx.beginPath();
  ctx.moveTo(0, h);
  history.forEach((q, idx) => {
    const x = idx * stepX;
    const y = h - (q / maxQps) * (h - 40) - 10;
    ctx.lineTo(x, y);
  });
  ctx.lineTo((history.length - 1) * stepX, h);
  ctx.fillStyle = 'rgba(56, 189, 248, 0.15)';
  ctx.fill();

  ctx.beginPath();
  history.forEach((q, idx) => {
    const x = idx * stepX;
    const y = h - (q / maxQps) * (h - 40) - 10;
    if (idx === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  });
  ctx.strokeStyle = '#38bdf8';
  ctx.lineWidth = 2.5;
  ctx.stroke();
}

export function resetChart() {
  state.qpsHistory.length = 0;
  drawChart();
}

export function initChart() {
  window.addEventListener('resize', resizeCanvas);
  resizeCanvas();
}
