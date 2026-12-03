(() => {
  // btop-style vitals for this Mac and each remote host. Cyclop samples the
  // numbers, keeps the recent history, and calls setIdleScreen every couple
  // of seconds. Every panel has the same rows in the same places, so the
  // columns line up and nothing moves when a value appears or goes away.
  const scene = document.querySelector('.scene');
  const hostsElement = scene.querySelector('.hosts');
  const agentsElement = scene.querySelector('.agents');
  const clock = scene.querySelector('.clock');
  const agentNames = ['claude', 'codex', 'cursor', 'gemini'];
  const processRows = 5;
  const color = {accent: '#7df0b0', warm: '#ffd27a', hot: '#ff7a6b', line: 'rgba(60, 110, 90, .28)', dim: '#3f6b55'};
  let hosts = [];

  const pad = (value) => String(value).padStart(2, '0');
  const level = (value) => value < .7 ? color.accent : value < .9 ? color.warm : color.hot;

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function colored(text, tint) {
    const span = el('span', '', text);
    span.style.color = tint;
    return span;
  }

  function bytes(value) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    let unit = 0;
    while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
    return (value >= 100 || unit === 0 ? value.toFixed(0) : value.toFixed(1)) + ' ' + units[unit];
  }

  function uptime(seconds) {
    const days = Math.floor(seconds / 86400), hours = Math.floor(seconds % 86400 / 3600), minutes = Math.floor(seconds % 3600 / 60);
    return days ? `${days}d ${pad(hours)}h` : hours ? `${hours}h ${pad(minutes)}m` : `${minutes}m`;
  }

  // History stretches across the whole graph however short it still is, so
  // the graph is never an empty field waiting for samples.
  function sampleAt(values, fraction) {
    if (values.length < 2) return values[0] || 0;
    const x = fraction * (values.length - 1), i = Math.floor(x), t = x - i;
    return values[i] * (1 - t) + values[Math.min(i + 1, values.length - 1)] * t;
  }

  function prepare(canvas) {
    const ratio = Math.min(devicePixelRatio || 1, 2);
    const width = canvas.clientWidth, height = canvas.clientHeight;
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
    const context = canvas.getContext('2d');
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    return [context, width, height];
  }

  const rgba = (hex, alpha) => {
    const [r, g, b] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16));
    return `rgba(${r},${g},${b},${alpha})`;
  };

  // CPU history as a glowing line over a soft fill, on a quiet grid whose
  // lines are labelled in percent. The time axis is real time: the window
  // grows to ten minutes and then scrolls, redrawn every frame so the line
  // glides instead of stepping each time a sample lands. The scale follows
  // the recent peak and eases between steps.
  const windowSeconds = 600, minimumWindow = 60;
  let graphs = [];
  const scales = new Map();
  let motion = true;

  // Triangle-weighted average over ±15 seconds: takes the sampling jitter
  // out of the line whatever the sampling rate, keeps the minute-scale shape.
  function smooth(times, values, seconds = 15) {
    return values.map((_, i) => {
      let sum = 0, weights = 0;
      for (let j = i; j >= 0 && times[i] - times[j] < seconds; j--) {
        const w = 1 - (times[i] - times[j]) / seconds; sum += values[j] * w; weights += w;
      }
      for (let j = i + 1; j < values.length && times[j] - times[i] < seconds; j++) {
        const w = 1 - (times[j] - times[i]) / seconds; sum += values[j] * w; weights += w;
      }
      return sum / weights;
    });
  }

  function addGraph(wrap, canvas, name, times, values) {
    const [context, width, height] = prepare(canvas);
    graphs.push({context, width, height, name, times, values: smooth(times, values)});
  }

  function drawGraph(graph, now, step) {
    const {context, width, height, name, times, values} = graph;
    context.clearRect(0, 0, width, height);
    const top = 20, bottom = height - 2, left = 0, right = width - 8;
    const span = times.length ? Math.min(windowSeconds, Math.max(minimumWindow, now - times[0])) : minimumWindow;
    const x = (t) => right - (now - t) / span * (right - left);

    let first = times.findIndex(t => now - t <= span);
    if (first < 0) first = times.length;
    first = Math.max(0, first - 1);
    const peak = Math.max(0, ...values.slice(first));
    const target = [.05, .1, .25, .5, 1].find(s => s >= peak * 1.15) || 1;
    let scale = scales.get(name) || target;
    // Grow at once so the line never clips; shrink gently.
    scale = step === null || target > scale ? target : scale + (target - scale) * (1 - Math.exp(-step * 1.5));
    scales.set(name, scale);
    const y = (value) => bottom - Math.min(1, value / scale) * (bottom - top);

    context.save();
    context.beginPath(); context.rect(0, 0, width, height); context.clip();
    context.font = '500 11px "SF Mono", Menlo, monospace';
    context.textBaseline = 'bottom';
    context.textAlign = 'left';
    context.lineWidth = 1;
    for (let i = 1; i <= 4; i++) {
      const lineY = Math.round(y(target * i / 4)) + .5;
      if (lineY < top - 6) continue;
      context.strokeStyle = rgba(color.accent, .07);
      context.setLineDash([2, 4]);
      context.beginPath(); context.moveTo(left, lineY); context.lineTo(right, lineY); context.stroke();
      if (i % 2 === 0) {
        context.fillStyle = color.dim;
        context.fillText(`${+(target * i / 4 * 100).toFixed(1)}%`, left + 2, lineY - 3);
      }
    }
    context.setLineDash([]);
    context.strokeStyle = rgba(color.accent, .18);
    context.beginPath(); context.moveTo(left, bottom + .5); context.lineTo(right, bottom + .5); context.stroke();

    const points = [];
    for (let i = first; i < times.length; i++) points.push([Math.max(left - 20, x(times[i])), y(values[i])]);
    if (points.length === 0) { context.restore(); return; }
    if (points.length === 1) points.unshift([left, points[0][1]]);
    const trace = () => {
      context.moveTo(points[0][0], points[0][1]);
      for (let i = 1; i < points.length - 1; i++) {
        const [px, py] = points[i], [nx, ny] = points[i + 1];
        context.quadraticCurveTo(px, py, (px + nx) / 2, (py + ny) / 2);
      }
      context.lineTo(...points[points.length - 1]);
    };

    const tint = level(values[values.length - 1]);
    const [lastX, lastY] = points[points.length - 1];
    const fill = context.createLinearGradient(0, top, 0, bottom);
    fill.addColorStop(0, rgba(tint, .3));
    fill.addColorStop(1, rgba(tint, 0));
    context.beginPath(); trace();
    context.lineTo(lastX, bottom); context.lineTo(points[0][0], bottom); context.closePath();
    context.fillStyle = fill;
    context.fill();

    context.beginPath(); trace();
    context.strokeStyle = tint;
    context.lineWidth = 1.6;
    context.lineJoin = 'round';
    context.lineCap = 'round';
    context.shadowColor = rgba(tint, .7);
    context.shadowBlur = 10;
    context.stroke();
    context.shadowBlur = 0;

    // Live point with a slow ping.
    const phase = motion ? (now % 2) / 2 : 1;
    if (motion) {
      context.strokeStyle = rgba(tint, .6 * (1 - phase));
      context.beginPath(); context.arc(lastX, lastY, 3.5 + phase * 9, 0, Math.PI * 2); context.stroke();
    }
    context.fillStyle = tint;
    context.beginPath(); context.arc(lastX, lastY, 3.2, 0, Math.PI * 2); context.fill();
    context.restore();
  }

  let frame = 0, previous = 0;
  function animate(timestamp) {
    frame = 0;
    if (!motion || !graphs.length) return;
    if (timestamp - previous >= 33) {
      const step = previous ? Math.min(.1, (timestamp - previous) / 1000) : null;
      previous = timestamp;
      const now = Date.now() / 1000;
      for (const graph of graphs) drawGraph(graph, now, step);
    }
    frame = requestAnimationFrame(animate);
  }

  // Network as a row of slim bars, one per sample, newest on the right,
  // in the same slots-and-fill style as the meters. Both directions share
  // the recent peak so their bars compare honestly.
  function drawRate(canvas, values, scale, tint) {
    const [context, width, height] = prepare(canvas);
    const slot = 5, bar = 3;
    const slots = Math.floor(width / slot);
    const recent = values.slice(-slots);
    const offset = slots - recent.length;
    for (let i = 0; i < slots; i++) {
      const value = i < offset ? 0 : recent[i - offset];
      const x = i * slot;
      context.fillStyle = 'rgba(60, 110, 90, .28)';
      context.fillRect(x, 0, bar, height);
      if (value <= 0) continue;
      const h = Math.max(2, Math.round(Math.min(1, value / scale) * height));
      context.fillStyle = i === slots - 1 ? tint : rgba(tint, .8);
      context.fillRect(x, height - h, bar, h);
    }
  }

  function meter(container, value, tint) {
    // The meter's tighter letter spacing makes each square narrower than
    // the panel's measured character.
    const size = parseFloat(getComputedStyle(container).fontSize) || 12;
    const width = Math.max(4, Math.floor(container.clientWidth / (container.closest('.panel')._charWidth - .05 * size)));
    const filled = Math.round(Math.min(1, Math.max(0, value)) * width);
    container.replaceChildren(colored('■'.repeat(filled), tint), colored('■'.repeat(width - filled), 'var(--line)'));
  }

  function row(box, name, value) {
    const line = el('div', 'row');
    line.append(el('span', 'label', name));
    const bar = el('span', 'meter');
    line.append(bar, el('span', 'value', value));
    box.append(line);
    return bar;
  }

  function panel(host) {
    const box = el('section', 'panel');
    const title = el('header', 'title');
    title.append(el('b', '', host.name.toUpperCase().slice(0, 28)));
    box.append(title);
    const ruler = el('span', 'ruler', 'M'.repeat(20));
    box.append(ruler);
    hostsElement.append(box);
    box._charWidth = ruler.getBoundingClientRect().width / 20 || 8;

    if (!host.online) {
      box.toggleAttribute('data-off', true);
      const seen = (host.cpuHistory || []).length > 0;
      title.append(el('i', '', seen ? 'OFFLINE' : 'CONNECTING'));
      box.append(el('div', 'off', seen ? 'NO ANSWER OVER SSH' : 'WAITING FOR SSH…'));
      return;
    }
    title.append(el('i', '', 'UP ' + uptime(host.uptime)));

    const cpu = host.cores.length ? host.cores.reduce((a, b) => a + b, 0) / host.cores.length : 0;
    const cpuBar = row(box, 'CPU', `${Math.round(cpu * 100)}%`);
    box.append(el('div', 'row sub', `load ${host.load.map(v => v.toFixed(2)).join('  ')}   ·   ${host.cores.length} cores`));

    const graphWrap = el('div', 'graph');
    const graph = el('canvas');
    graphWrap.append(graph);
    box.append(graphWrap);

    const cores = el('div', 'cores');
    cores.replaceChildren(...host.cores.map(value => {
      const column = el('span', 'core');
      const fill = el('i');
      fill.style.height = `${Math.max(4, Math.round(value * 100))}%`;
      fill.style.background = level(value);
      column.append(fill);
      return column;
    }));
    box.append(cores);

    const memory = host.memTotal ? host.memUsed / host.memTotal : 0;
    const memBar = row(box, 'MEM', `${bytes(host.memUsed)} / ${bytes(host.memTotal)}`);
    const swap = host.swapTotal ? host.swapUsed / host.swapTotal : 0;
    const swapBar = row(box, 'SWAP', host.swapTotal ? `${bytes(host.swapUsed)} / ${bytes(host.swapTotal)}` : 'off');
    const disk = host.diskTotal ? host.diskUsed / host.diskTotal : 0;
    const diskBar = row(box, 'DISK', `${bytes(host.diskUsed)} / ${bytes(host.diskTotal)}`);

    const rates = [['IN', '↓', host.netIn, host.netInHistory || [], color.accent], ['OUT', '↑', host.netOut, host.netOutHistory || [], color.warm]]
      .map(([name, arrow, now, history, tint]) => {
        const line = el('div', 'row rate');
        line.append(el('span', 'label', name));
        const canvas = el('canvas');
        line.append(canvas);
        const value = el('span', 'value');
        value.append(colored(arrow + ' ', tint), document.createTextNode(bytes(now) + '/s'));
        line.append(value);
        box.append(line);
        return [canvas, history, tint];
      });

    const procs = el('div', 'procs');
    for (const head of ['PROCESS', 'CPU', 'MEM']) procs.append(el('span', 'head', head));
    for (let i = 0; i < processRows; i++) {
      const proc = host.procs[i];
      procs.append(el('span', '', proc ? proc.name : ' '));
      procs.append(proc ? colored(proc.cpu.toFixed(1) + '%', level(proc.cpu / 100)) : el('span', '', ''));
      procs.append(el('span', 'sub', proc ? bytes(proc.mem) : ''));
    }
    box.append(procs);

    // Sizes are known only once the panel is in the page.
    meter(cpuBar, cpu, level(cpu));
    meter(memBar, memory, level(memory));
    meter(swapBar, swap, level(swap));
    meter(diskBar, disk, level(disk));
    addGraph(graphWrap, graph, host.name, host.historyTimes || [], host.cpuHistory || []);
    const netScale = Math.max(1024, ...rates.flatMap(([, history]) => history.slice(-120))) * 1.1;
    for (const [canvas, history, tint] of rates) drawRate(canvas, history, netScale, tint);
  }

  function render() {
    hostsElement.style.setProperty('--n', Math.max(1, Math.min(3, hosts.length)));
    hostsElement.replaceChildren();
    graphs = [];
    hosts.slice(0, 3).forEach(panel);
    const now = Date.now() / 1000;
    // Keep an eased scale across data updates; only a new host starts at its target.
    for (const graph of graphs) drawGraph(graph, now, motion && scales.has(graph.name) ? 0 : null);
    if (motion && !frame) frame = requestAnimationFrame(animate);
  }

  function tickClock() {
    const now = new Date();
    clock.textContent = `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`;
  }

  window.setIdleScreen = ({counts, hosts: next = [], accent, defaultAccent, reduceMotion}) => {
    motion = !reduceMotion;
    setIdlePalette(scene, accent, defaultAccent);
    agentsElement.replaceChildren(...agentNames.map((name, i) => {
      const span = el('span', '', `${name} ${counts[i] || 0}`);
      span.toggleAttribute('data-on', counts[i] > 0);
      return span;
    }));
    hosts = next;
    render();
  };

  tickClock();
  setInterval(tickClock, 1000);
  new ResizeObserver(() => { if (hosts.length) render(); }).observe(hostsElement);
})();
