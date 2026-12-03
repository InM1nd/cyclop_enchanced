(() => {
  // btop-style vitals for this Mac and each remote host. Cyclop samples the
  // numbers and calls setIdleScreen every couple of seconds; the page keeps
  // the history for the graphs.
  const scene = document.querySelector('.scene');
  const hostsElement = scene.querySelector('.hosts');
  const agentsElement = scene.querySelector('.agents');
  const clock = scene.querySelector('.clock');
  const agentNames = ['claude', 'codex', 'cursor', 'gemini'];
  const historyLength = 400;
  const history = new Map();
  let hosts = [];
  let lastPayload = '';

  const pad = (value) => String(value).padStart(2, '0');
  const level = (value) => value < .7 ? 'var(--accent)' : value < .9 ? 'var(--warm)' : 'var(--hot)';

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function colored(text, color) {
    const span = el('span', '', text);
    span.style.color = color;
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

  // Braille graph, newest sample on the right; two samples per character,
  // four dot rows per text row. `down` hangs the bars from the top.
  const rising = [[0x40, 0x04, 0x02, 0x01], [0x80, 0x20, 0x10, 0x08]];
  const hanging = [[0x01, 0x02, 0x04, 0x40], [0x08, 0x10, 0x20, 0x80]];
  function braille(values, cols, rows, scale, down = false) {
    const samples = values.slice(-cols * 2);
    const offset = cols * 2 - samples.length;
    const levels = samples.map(v => v <= 0 ? 0 : Math.max(1, Math.round(Math.min(1, v / scale) * rows * 4)));
    const dots = down ? hanging : rising;
    const lines = [];
    for (let row = 0; row < rows; row++) {
      const base = (down ? row : rows - 1 - row) * 4;
      let line = '';
      for (let col = 0; col < cols; col++) {
        let code = 0x2800;
        for (let side = 0; side < 2; side++) {
          const i = col * 2 + side - offset;
          const fill = i < 0 ? 0 : Math.min(4, Math.max(0, levels[i] - base));
          for (let k = 0; k < fill; k++) code |= dots[side][k];
        }
        line += String.fromCharCode(code);
      }
      lines.push(line);
    }
    return lines;
  }

  function meter(container, value, color) {
    const width = Math.max(4, Math.floor(container.clientWidth / container.closest('fieldset')._charWidth));
    const filled = Math.round(Math.min(1, Math.max(0, value)) * width);
    container.replaceChildren(colored('■'.repeat(filled), color), colored('■'.repeat(width - filled), 'var(--line)'));
  }

  function row(label, value) {
    const line = el('div', 'row');
    line.append(el('span', 'label', label));
    const bar = el('span', 'meter');
    line.append(bar);
    if (value !== undefined) line.append(el('span', 'value', value));
    return [line, bar];
  }

  function panel(host) {
    const box = el('fieldset');
    const legend = el('legend', '', host.name.toUpperCase().slice(0, 28));
    box.append(legend);
    const ruler = el('span', 'ruler', 'M'.repeat(20));
    box.append(ruler);
    hostsElement.append(box);
    box._charWidth = ruler.getBoundingClientRect().width / 20 || 8;
    const lineHeight = ruler.getBoundingClientRect().height || 14;

    const past = history.get(host.name);
    if (!host.online) {
      box.toggleAttribute('data-off', true);
      legend.append(el('i', '', past ? 'OFFLINE' : 'CONNECTING'));
      box.append(el('div', 'off', past ? 'NO ANSWER OVER SSH' : 'WAITING FOR SSH…'));
      return;
    }
    legend.append(el('i', '', 'UP ' + uptime(host.uptime)));

    const cpu = host.cores.length ? host.cores.reduce((a, b) => a + b, 0) / host.cores.length : 0;
    const [cpuRow, cpuBar] = row('CPU', `${Math.round(cpu * 100)}%`.padStart(4));
    box.append(cpuRow);
    const load = el('div', 'row sub', 'load ' + host.load.map(v => v.toFixed(2)).join('  ') + `   ·   ${host.cores.length} cores`);
    box.append(load);

    const graph = el('pre', 'graph');
    box.append(graph);

    const cores = el('div', 'cores');
    box.append(cores);

    const memory = host.memTotal ? host.memUsed / host.memTotal : 0;
    const [memRow, memBar] = row('MEM', `${bytes(host.memUsed)} / ${bytes(host.memTotal)}`);
    box.append(memRow);
    let swapBar = null;
    if (host.swapTotal) {
      const [swapRow, bar] = row('SWAP', `${bytes(host.swapUsed)} / ${bytes(host.swapTotal)}`);
      box.append(swapRow);
      swapBar = bar;
    }
    const disk = host.diskTotal ? host.diskUsed / host.diskTotal : 0;
    const [diskRow, diskBar] = row('DISK', `${bytes(host.diskUsed)} / ${bytes(host.diskTotal)}`);
    box.append(diskRow);

    const netRow = el('div', 'row');
    netRow.append(el('span', 'label', 'NET'));
    netRow.append(colored('↓ ' + bytes(host.netIn) + '/s', 'var(--accent)'));
    netRow.append(colored('↑ ' + bytes(host.netOut) + '/s', 'var(--warm)'));
    box.append(netRow);
    const net = el('pre', 'net');
    box.append(net);

    const procs = el('div', 'procs');
    for (const head of ['PROCESS', 'CPU', 'MEM']) procs.append(el('span', 'head', head));
    for (const proc of host.procs) {
      procs.append(el('span', '', proc.name));
      procs.append(colored(proc.cpu.toFixed(1) + '%', level(proc.cpu / 100)));
      procs.append(el('span', 'sub', bytes(proc.mem)));
    }
    box.append(procs);

    // Sizes are known only once the panel is in the page.
    meter(cpuBar, cpu, level(cpu));
    meter(memBar, memory, level(memory));
    if (swapBar) meter(swapBar, host.swapUsed / host.swapTotal, level(host.swapUsed / host.swapTotal));
    meter(diskBar, disk, level(disk));

    const cols = Math.max(8, Math.floor(graph.clientWidth / box._charWidth));
    const rows = Math.max(2, Math.floor(graph.clientHeight / (lineHeight * 1.05 / 1.25)));
    const series = past || {cpu: [], netIn: [], netOut: []};
    graph.replaceChildren(...braille(series.cpu, cols, rows, 1).map((line, i) => {
      const height = 1 - (i + .5) / rows;
      return colored(line + '\n', height > .75 ? 'var(--hot)' : height > .5 ? 'var(--warm)' : 'var(--accent)');
    }));

    // One small column per core.
    cores.replaceChildren(...host.cores.map(value => {
      const column = el('span', 'core');
      const fill = el('i');
      fill.style.height = `${Math.max(4, Math.round(value * 100))}%`;
      fill.style.background = level(value);
      column.append(fill);
      return column;
    }));

    const netCols = Math.max(8, Math.floor(net.clientWidth / box._charWidth));
    const scale = Math.max(65536, ...series.netIn.slice(-netCols * 2), ...series.netOut.slice(-netCols * 2));
    net.replaceChildren(
      ...braille(series.netIn, netCols, 2, scale).map(line => colored(line + '\n', 'var(--accent)')),
      ...braille(series.netOut, netCols, 2, scale, true).map((line, i) => colored(line + (i ? '' : '\n'), 'var(--warm)')),
    );
  }

  function render() {
    hostsElement.style.setProperty('--n', Math.max(1, Math.min(3, hosts.length)));
    hostsElement.replaceChildren();
    hosts.slice(0, 3).forEach(panel);
  }

  function record(next) {
    for (const host of next) {
      if (!host.online || !host.cores.length) continue;
      const series = history.get(host.name) || {cpu: [], netIn: [], netOut: []};
      series.cpu.push(host.cores.reduce((a, b) => a + b, 0) / host.cores.length);
      series.netIn.push(host.netIn);
      series.netOut.push(host.netOut);
      for (const key of ['cpu', 'netIn', 'netOut']) if (series[key].length > historyLength) series[key].shift();
      history.set(host.name, series);
    }
  }

  function tickClock() {
    const now = new Date();
    clock.textContent = `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`;
  }

  window.setIdleScreen = ({counts, hosts: next = [], accent, defaultAccent}) => {
    setIdlePalette(scene, accent, defaultAccent);
    agentsElement.replaceChildren(...agentNames.map((name, i) => {
      const span = el('span', '', `${name} ${counts[i] || 0}`);
      span.toggleAttribute('data-on', counts[i] > 0);
      return span;
    }));
    // Agent counts also call in; only a new sample extends the graphs.
    const payload = JSON.stringify(next);
    if (payload !== lastPayload) {
      lastPayload = payload;
      record(next);
    }
    hosts = next;
    render();
  };

  tickClock();
  setInterval(tickClock, 1000);
  new ResizeObserver(() => { if (hosts.length) render(); }).observe(hostsElement);
})();
