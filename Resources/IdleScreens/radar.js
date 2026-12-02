(() => {
  const tau = 2 * Math.PI;
  const ramp = ".:-=+*#%@";
  const sparks = "▁▂▃▄▅▆▇█";
  const clamp = (value) => Math.min(1, Math.max(0, value));
  const mix = (from, to, amount) => from + (to - from) * amount;
  const turn = (angle) => ((angle % tau) + tau) % tau;
  const pad = (value, size = 2) => String(value).padStart(size, '0');
  const escape = (text) => String(text).replace(/[&<>"]/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;'})[c]);

  // Screen angles (y grows down): each provider owns one quadrant of the scope.
  const agents = [
    {name: 'CLAUDE', code: 'CLD', angle: -2.36, color: '#ffb48a', corner: 'tl'},
    {name: 'CODEX', code: 'CDX', angle: -0.79, color: '#7ff0d4', corner: 'tr'},
    {name: 'CURSOR', code: 'CSR', angle: 2.36, color: '#93b8ff', corner: 'bl'},
    {name: 'GEMINI', code: 'GEM', angle: 0.79, color: '#d8a6ff', corner: 'br'},
  ];
  const accent = '#5ee6ff';
  const shades = new Map();
  function shade(hex, alpha) {
    const a = Math.round(clamp(alpha) * 20) / 20;
    const key = hex + a;
    let value = shades.get(key);
    if (!value) {
      const [r, g, b] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16));
      value = `rgba(${r},${g},${b},${a})`;
      shades.set(key, value);
    }
    return value;
  }
  function hash(x, y) {
    const seed = Math.imul(x + 793, 0x9e3779b1) ^ Math.imul(y + 619, 0x85ebca77);
    return ((seed ^ seed >>> 16) >>> 0) / 4294967296;
  }

  const sceneElement = document.querySelector('.scene');
  const canvas = sceneElement.querySelector('canvas');
  const context = canvas.getContext('2d');
  const summary = sceneElement.querySelector('.summary');
  const clock = sceneElement.querySelector('.clock');
  const readout = sceneElement.querySelector('.readout');
  const ticker = sceneElement.querySelector('.ticker');
  const panels = agents.map(agent => {
    const panel = document.createElement('pre');
    panel.className = 'panel';
    panel.dataset.corner = agent.corner;
    panel.style.setProperty('--tint', agent.color);
    panel.setAttribute('aria-hidden', 'true');
    sceneElement.append(panel);
    return panel;
  });

  let width = 0, height = 0, cols = 0, rows = 0, cw = 1, ch = 1;
  let glyphs = [], colors = [], depths = new Float32Array(0);
  let time = 0;
  let paused = true;
  let configured = false;
  let counts = [0, 0, 0, 0];
  let labels = ['', '', '', ''];
  let closedLabel = '';
  const activity = [0, 0, 0, 0];
  const since = [null, null, null, null];
  const signal = agents.map(() => Array(18).fill(0));
  let sweep = -Math.PI / 2;
  let nextSample = 0;
  let tickerText = '';
  let nextTick = 0;
  let frameID = 0;
  let previousFrame = 0;

  function resize() {
    width = canvas.clientWidth;
    height = canvas.clientHeight;
    if (!width || !height) return;
    const ratio = Math.min(devicePixelRatio, 2);
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
    cols = Math.max(80, Math.min(260, Math.floor(width / 5.4)));
    rows = Math.max(40, Math.min(110, Math.floor(height / 9.2)));
    cw = width / cols;
    ch = height / rows;
    glyphs = Array(cols * rows);
    colors = Array(cols * rows);
    depths = new Float32Array(cols * rows);
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.font = '600 ' + Math.min(cw * 1.62, ch * 1.02) + 'px Menlo, Consolas, monospace';
    context.textAlign = 'center';
    context.textBaseline = 'middle';
    draw();
  }

  function put(col, row, glyph, color, depth) {
    if (col < 0 || col >= cols || row < 0 || row >= rows) return;
    const index = row * cols + col;
    if (depth < depths[index]) return;
    depths[index] = depth;
    glyphs[index] = glyph;
    colors[index] = color;
  }
  const putAt = (x, y, glyph, color, depth) => put(Math.floor(x / cw), Math.floor(y / ch), glyph, color, depth);
  function text(col, row, string, color, depth) {
    for (let i = 0; i < string.length; i++) put(col + i, row, string[i] === ' ' ? '' : string[i], color, depth);
  }
  function centered(x, y, string, color, depth) {
    text(Math.round(x / cw - string.length / 2), Math.floor(y / ch), string, color, depth);
  }

  /// The tangent's slope picks the glyph, so rings read as drawn lines.
  function edge(angle) {
    const s = Math.sin(angle), c = Math.cos(angle);
    if (Math.abs(s) > .92) return '-';
    if (Math.abs(c) > .92) return '|';
    return s * c > 0 ? '/' : '\\';
  }

  function scope(cx, cy, radius, boot, glow) {
    const trail = 1.25;
    const c0 = Math.max(0, Math.floor((cx - radius * 1.1) / cw));
    const c1 = Math.min(cols - 1, Math.ceil((cx + radius * 1.1) / cw));
    const r0 = Math.max(0, Math.floor((cy - radius * 1.1) / ch));
    const r1 = Math.min(rows - 1, Math.ceil((cy + radius * 1.1) / ch));
    const flicker = Math.floor(time * 7);
    for (let row = r0; row <= r1; row++) {
      for (let col = c0; col <= c1; col++) {
        const x = (col + .5) * cw - cx;
        const y = (row + .5) * ch - cy;
        const d = Math.hypot(x, y) / radius;
        if (d > 1.09 || d > boot * 1.09) continue;
        const angle = Math.atan2(y, x);
        const behind = turn(sweep - angle);
        const pixel = Math.hypot(x, y);
        // Half a cell measured along the radius, so a ring is one glyph thick
        // whichever way it runs even though cells are taller than wide.
        const half = .5 * (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch);

        // Bezel: solid outer ring, tinted by the quadrant's provider while it runs.
        if (Math.abs(pixel - radius) < half) {
          let tint = accent, alpha = .62;
          agents.forEach((agent, i) => {
            const off = Math.abs(Math.atan2(Math.sin(angle - agent.angle), Math.cos(angle - agent.angle)));
            if (activity[i] > .05 && off < .62) { tint = agent.color; alpha = .55 + .4 * activity[i]; }
          });
          put(col, row, edge(angle), shade(tint, alpha), 4);
          continue;
        }
        // Degree ticks just outside the bezel, every 10°, longer every 30°.
        if (d > 1 && d < 1.09) {
          const degree = turn(angle) * 180 / Math.PI;
          const off = Math.abs(degree - Math.round(degree / 10) * 10);
          if (off < 1.4 && (d < 1.05 || Math.round(degree) % 30 === 0)) put(col, row, '\'', shade(accent, .42), 3);
          continue;
        }
        let glyph = '', alpha = 0, depth = 0;
        // Range rings.
        const ring = d * 4;
        if (Math.abs(ring - Math.round(ring)) * radius / 4 < half && Math.round(ring) >= 1) {
          glyph = (col + row) % 2 ? '·' : '.';
          alpha = .32;
          depth = 2;
        } else if (Math.abs(x) < cw * .5) {
          glyph = row % 2 ? '¦' : '';
          alpha = .2;
          depth = 1;
        } else if (Math.abs(y) < ch * .5) {
          glyph = col % 2 ? '-' : '';
          alpha = .2;
          depth = 1;
        } else if (hash(col, row + flicker * 131) > .992) {
          glyph = '.';
          alpha = .18;
        }
        // Sweep: a thin radial leading edge, then a sparse phosphor trail
        // that decays — dithered, so the wedge reads as afterglow, not paint.
        const lead = (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch) / Math.max(pixel, 1) * .6;
        if (behind < Math.max(.012, lead) && d < .985) {
          glyph = edge(angle + Math.PI / 2);
          alpha = .95;
          depth = 3;
        } else if (behind < trail) {
          const k = (1 - behind / trail) ** 2.6;
          const v = k * (.5 + .25 * glow);
          if (hash(col * 7 + flicker, row * 3) < v * 1.1) {
            glyph = ramp[Math.min(5, Math.floor(v * 8))];
            alpha = .2 + v * .7;
            depth = Math.max(depth, 1);
          } else if (glyph) {
            alpha = Math.min(1, alpha + v * .7);
          }
        }
        if (glyph) put(col, row, glyph, shade(accent, alpha), depth);
      }
    }
    // Range labels along the 12 o'clock line.
    for (let k = 1; k <= 3; k++) {
      text(Math.floor(cx / cw) + 2, Math.floor((cy - radius * k / 4) / ch), `${k * 25}`, shade(accent, .45), 5);
    }
    put(Math.floor(cx / cw), Math.floor(cy / ch), '+', shade(accent, .95), 6);
  }

  function contacts(cx, cy, radius, boot) {
    agents.forEach((agent, i) => {
      const live = counts[i] > 0;
      // Sector label just outside the bezel.
      const lx = cx + Math.cos(agent.angle) * radius * 1.2;
      const ly = cy + Math.sin(agent.angle) * radius * 1.17;
      const tag = live ? `[ ${agent.name} · ${pad(counts[i])} ]` : `[ ${agent.name} · -- ]`;
      if (boot > .9) centered(lx, ly, tag, live ? shade(agent.color, .9) : shade('#4d6a70', .8), 20);

      const shown = Math.min(counts[i], 9);
      for (let j = 0; j < shown; j++) {
        const h1 = hash(i * 31 + j, 7), h2 = hash(i * 17 + j, 13);
        const angle = agent.angle + (h1 - .5) * 1.15 + Math.sin(time * .07 * (1 + h2) + j) * .09;
        const reach = (.26 + .6 * h2) * radius;
        if (reach > boot * radius) continue;
        const bx = cx + Math.cos(angle) * reach;
        const by = cy + Math.sin(angle) * reach;
        const passed = turn(sweep - angle);
        const flare = Math.exp(-passed * 1.9) * clamp(activity[i]);
        const col = Math.floor(bx / cw), row = Math.floor(by / ch);
        // Ping: a ring expanding out of the contact after the beam crosses it.
        if (passed < 1.8) {
          const r = 1.2 * cw + passed * radius * .1;
          const steps = Math.max(10, Math.floor(tau * r / cw));
          for (let s = 0; s < steps; s++) {
            const a = s / steps * tau;
            putAt(bx + Math.cos(a) * r, by + Math.sin(a) * r * .92, passed < .6 ? 'o' : '.', shade(agent.color, (1 - passed / 1.8) * .7), 8);
          }
        }
        put(col, row, '@', shade(agent.color, .65 + .35 * flare), 12);
        if (flare > .25) {
          put(col - 1, row, '[', shade(agent.color, flare), 11);
          put(col + 1, row, ']', shade(agent.color, flare), 11);
        }
        text(col + 3, row - 1, `${agent.code}-${pad(j + 1)}`, shade(agent.color, .4 + .5 * flare), 10);
        // Faint lock line from the centre while the contact is lit.
        if (flare > .4) {
          const n = Math.floor(reach / (cw * 2.2));
          for (let s = 3; s < n - 1; s += 2) putAt(cx + Math.cos(angle) * s * cw * 2.2, cy + Math.sin(angle) * s * cw * 2.2, '.', shade(agent.color, flare * .45), 7);
        }
      }
    });
  }

  function panelHTML(i) {
    const agent = agents[i];
    const n = counts[i];
    const live = n > 0;
    const inner = 28;
    const head = `─ ${agent.name} `;
    const tail = ` ${live ? pad(n) : '--'} ─`;
    const top = '┌' + head + '─'.repeat(Math.max(1, inner - head.length - tail.length)) + tail + '┐';
    const row = (content, on) => {
      const plain = content.replace(/<[^>]+>/g, '');
      const fill = ' '.repeat(Math.max(0, inner - 1 - plain.length));
      return `<span class="frame">│</span> ${on ? `<span class="on">${content}</span>` : content}${fill}<span class="frame">│</span>`;
    };
    const up = live && since[i] !== null ? time - since[i] : 0;
    const uptime = live ? `${pad(Math.floor(up / 3600))}:${pad(Math.floor(up / 60) % 60)}:${pad(Math.floor(up) % 60)}` : '--:--:--';
    const line = signal[i].map(v => live ? sparks[Math.min(sparks.length - 1, Math.floor(v * sparks.length))] : '─').join('');
    const link = live ? Math.round(86 + 13 * signal[i][signal[i].length - 1]) : 0;
    const bar = live ? '█'.repeat(Math.round(link / 10)).padEnd(10, '░') : '░'.repeat(10);
    return [
      `<span class="frame">${top}</span>`,
      row(live ? `▮ ONLINE  ${escape(labels[i])}` : `▯ STANDBY ${escape(closedLabel)}`, live),
      row(`UPTIME  ${uptime}`, false),
      row(`SIGNAL  ${line}`, live),
      row(`LINK    ${bar} ${live ? pad(link, 3) + '%' : ' --%'}`, false),
      `<span class="frame">└${'─'.repeat(inner)}┘</span>`,
    ].join('\n');
  }

  function hud() {
    const total = Math.floor(time);
    clock.textContent = `T+${pad(Math.floor(total / 3600))}:${pad(Math.floor(total / 60) % 60)}:${pad(total % 60)}`;
    const azimuth = (turn(sweep + Math.PI / 2) * 180 / Math.PI).toFixed(1).padStart(5, '0');
    readout.textContent = `AZM ${azimuth}°  RNG 100  CONTACTS ${pad(counts.reduce((a, b) => a + b, 0))}`;
    panels.forEach((panel, i) => {
      panel.dataset.count = String(counts[i]);
      const html = panelHTML(i);
      if (panel.innerHTML !== html) panel.innerHTML = html;
    });
  }

  function tick() {
    const words = ['SYNC', 'ACK', 'HSK', 'TX', 'RX', 'PING', 'LOCK', 'SCAN'];
    let next = '';
    for (let i = 0; i < 3; i++) {
      const r = Math.random();
      next += r < .55 ? `0x${Math.floor(Math.random() * 65536).toString(16).toUpperCase().padStart(4, '0')}  `
        : r < .8 ? `${words[Math.floor(Math.random() * words.length)]}  `
        : `${agents[Math.floor(Math.random() * 4)].code}:${pad(counts[Math.floor(Math.random() * 4)])}  `;
    }
    tickerText = (next + tickerText).slice(0, 420);
    ticker.textContent = tickerText;
  }

  function draw() {
    if (!cols) return;
    glyphs.fill('');
    depths.fill(-Infinity);
    const glow = clamp(activity.reduce((sum, value) => sum + value, 0) / 4);
    const boot = paused ? 1 : clamp(time / 1.3) ** .6;
    const cx = width / 2, cy = height * .52;
    const radius = Math.min(width * .27, height * .36);
    scope(cx, cy, radius, boot, glow);
    contacts(cx, cy, radius, boot);
    context.clearRect(0, 0, width, height);
    for (let i = 0; i < glyphs.length; i++) {
      if (!glyphs[i]) continue;
      context.fillStyle = colors[i];
      context.fillText(glyphs[i], (i % cols + .5) * cw, (Math.floor(i / cols) + .5) * ch);
    }
    hud();
  }

  function schedule() {
    if (!paused && !frameID) frameID = requestAnimationFrame(animate);
  }

  function animate(now) {
    frameID = 0;
    if (paused) return;
    const elapsed = now - previousFrame;
    if (elapsed >= 48) {
      const step = Math.min(elapsed / 1000, .09);
      time += step;
      const glow = clamp(activity.reduce((sum, value) => sum + value, 0) / 4);
      sweep = turn(sweep + step * tau / mix(4.6, 3.2, glow));
      for (let i = 0; i < activity.length; i++) {
        const next = mix(activity[i], clamp(counts[i]), 1 - Math.exp(-step * 4));
        activity[i] = Math.abs(next - clamp(counts[i])) < .02 ? clamp(counts[i]) : next;
      }
      if (time >= nextSample) {
        nextSample = time + .22;
        signal.forEach((history, i) => {
          history.shift();
          const base = .25 + .45 * Math.abs(Math.sin(time * (1.3 + i * .4)));
          history.push(counts[i] ? clamp(base + .3 * Math.random()) : 0);
        });
      }
      if (time >= nextTick) {
        nextTick = time + .14;
        tick();
      }
      draw();
      previousFrame = now;
    }
    schedule();
  }

  window.setIdleScreen = ({counts: next, reduceMotion, accent: tint, defaultAccent, closed, zero, totalLabel, countLabels}) => {
    const first = !configured;
    configured = true;
    setIdlePalette(sceneElement, tint, defaultAccent);
    next.forEach((count, i) => {
      if (count > 0 && since[i] === null) since[i] = time;
      if (count === 0) since[i] = null;
    });
    counts = next;
    labels = countLabels;
    closedLabel = closed;
    paused = reduceMotion;
    if (paused || first) counts.forEach((count, i) => { activity[i] = clamp(count); });
    if (paused) previousFrame = 0;
    const total = counts.reduce((sum, count) => sum + count, 0);
    summary.textContent = total === 0 ? zero : totalLabel;
    if (first) {
      for (let i = 0; i < 12; i++) tick();
      signal.forEach(history => history.forEach((_, k) => { history[k] = .25 + .55 * Math.random(); }));
      resize();
    }
    draw();
    schedule();
  };

  new ResizeObserver(() => {
    if (configured) resize();
  }).observe(canvas);
})();
