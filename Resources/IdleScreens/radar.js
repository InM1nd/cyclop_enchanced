(() => {
  const tau = 2 * Math.PI;
  const ramp = ".:-=+*#%@";
  const sparks = "▁▂▃▄▅▆▇█";
  const clamp = (value) => Math.min(1, Math.max(0, value));
  const mix = (from, to, amount) => from + (to - from) * amount;
  const turn = (angle) => ((angle % tau) + tau) % tau;
  const pad = (value, size = 2) => String(value).padStart(size, '0');
  const escape = (text) => String(text).replace(/[&<>"]/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;'})[c]);
  const bearing = (angle) => Math.round(turn(angle + Math.PI / 2) * 180 / Math.PI) % 360;

  // Screen angles (y grows down): each provider owns one quadrant of the scope.
  const agents = [
    {name: 'CLAUDE', code: 'CLD', angle: -2.36, color: '#ffb48a', corner: 'tl'},
    {name: 'CODEX', code: 'CDX', angle: -0.79, color: '#7ff0d4', corner: 'tr'},
    {name: 'CURSOR', code: 'CSR', angle: 2.36, color: '#93b8ff', corner: 'bl'},
    {name: 'GEMINI', code: 'GEM', angle: 0.79, color: '#d8a6ff', corner: 'br'},
  ];
  const accent = '#5ee6ff';
  const hot = '#d8fbff';
  const deep = '#1f7f92';
  const muted = '#3f6670';
  const digits = {
    0: ['███', '█ █', '█ █', '█ █', '███'], 1: [' █ ', '██ ', ' █ ', ' █ ', '███'],
    2: ['███', '  █', '███', '█  ', '███'], 3: ['███', '  █', ' ██', '  █', '███'],
    4: ['█ █', '█ █', '███', '  █', '  █'], 5: ['███', '█  ', '███', '  █', '███'],
    6: ['███', '█  ', '███', '█ █', '███'], 7: ['███', '  █', ' █ ', ' █ ', ' █ '],
    8: ['███', '█ █', '███', '█ █', '███'], 9: ['███', '█ █', '███', '  █', '███'],
  };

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
  function makePanel(corner, tint) {
    const panel = document.createElement('pre');
    panel.className = 'panel';
    panel.dataset.corner = corner;
    panel.style.setProperty('--tint', tint);
    panel.setAttribute('aria-hidden', 'true');
    sceneElement.append(panel);
    return panel;
  }
  const panels = agents.map(agent => makePanel(agent.corner, agent.color));
  const logPanel = makePanel('ml', accent);
  const totalPanel = makePanel('mr', accent);

  let width = 0, height = 0, cols = 0, rows = 0, cw = 1, ch = 1;
  let glyphs = [], colors = [], depths = new Float32Array(0), bright = new Uint8Array(0);
  let time = 0;
  let paused = true;
  let configured = false;
  let counts = [0, 0, 0, 0];
  let labels = ['', '', '', ''];
  let closedLabel = '';
  const activity = [0, 0, 0, 0];
  const since = [null, null, null, null];
  const signal = agents.map(() => Array(18).fill(0));
  const events = [];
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
    cols = Math.max(80, Math.min(270, Math.floor(width / 5.3)));
    rows = Math.max(40, Math.min(112, Math.floor(height / 9)));
    cw = width / cols;
    ch = height / rows;
    glyphs = Array(cols * rows);
    colors = Array(cols * rows);
    depths = new Float32Array(cols * rows);
    bright = new Uint8Array(cols * rows);
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.font = '600 ' + Math.min(cw * 1.62, ch * 1.02) + 'px Menlo, Consolas, monospace';
    context.textAlign = 'center';
    context.textBaseline = 'middle';
    draw();
  }

  /// `glow` marks the few glyphs drawn a second time with a bloom.
  function put(col, row, glyph, color, depth, glow = 0) {
    if (col < 0 || col >= cols || row < 0 || row >= rows) return;
    const index = row * cols + col;
    if (depth < depths[index]) return;
    depths[index] = depth;
    glyphs[index] = glyph;
    colors[index] = color;
    bright[index] = glow;
  }
  const putAt = (x, y, glyph, color, depth, glow) => put(Math.floor(x / cw), Math.floor(y / ch), glyph, color, depth, glow);
  function text(col, row, string, color, depth, glow) {
    for (let i = 0; i < string.length; i++) put(col + i, row, string[i] === ' ' ? '' : string[i], color, depth, glow);
  }
  function centered(x, y, string, color, depth, glow) {
    text(Math.round(x / cw - string.length / 2), Math.floor(y / ch), string, color, depth, glow);
  }

  /// The tangent's slope picks the glyph, so rings read as drawn lines.
  function edge(angle) {
    const s = Math.sin(angle), c = Math.cos(angle);
    if (Math.abs(s) > .92) return '-';
    if (Math.abs(c) > .92) return '|';
    return s * c > 0 ? '/' : '\\';
  }

  function background(cx, cy, radius) {
    const drift = Math.floor(time * 3);
    for (let row = 0; row < rows; row++) {
      for (let col = 0; col < cols; col++) {
        const x = (col + .5) * cw - cx, y = (row + .5) * ch - cy;
        if (Math.hypot(x, y) < radius * 1.27) continue;
        if (col % 10 === 0 && row % 5 === 0) put(col, row, '+', shade(accent, .1), 0);
        else if (col % 10 === 0 && hash(col, row) > .55) put(col, row, '·', shade(accent, .045), 0);
        else if (hash(col + drift * 17, row) > .9965) put(col, row, '.', shade(accent, .12), 0);
      }
    }
  }

  function scope(cx, cy, radius, boot, glow) {
    const trail = 1.4;
    const span = 1.24;
    const c0 = Math.max(0, Math.floor((cx - radius * span) / cw));
    const c1 = Math.min(cols - 1, Math.ceil((cx + radius * span) / cw));
    const r0 = Math.max(0, Math.floor((cy - radius * span) / ch));
    const r1 = Math.min(rows - 1, Math.ceil((cy + radius * span) / ch));
    const flicker = Math.floor(time * 7);
    const spin = time * .07;
    for (let row = r0; row <= r1; row++) {
      for (let col = c0; col <= c1; col++) {
        const x = (col + .5) * cw - cx;
        const y = (row + .5) * ch - cy;
        const pixel = Math.hypot(x, y);
        const d = pixel / radius;
        if (d > span || d > boot * span) continue;
        const angle = Math.atan2(y, x);
        const behind = turn(sweep - angle);
        // Half a cell measured along the radius, so a ring is one glyph thick
        // whichever way it runs even though cells are taller than wide.
        const half = .5 * (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch);

        // Outer targeting ring: dashed segments turning slowly against the sweep.
        if (Math.abs(pixel - radius * 1.19) < half) {
          const phase = turn(angle + spin) / tau * 16;
          const inSegment = phase - Math.floor(phase) < .62;
          if (inSegment) put(col, row, edge(angle), shade(accent, Math.floor(phase) % 4 === 0 ? .55 : .26), 3);
          continue;
        }
        // Bezel: solid ring, tinted by the quadrant's provider while it runs.
        if (Math.abs(pixel - radius) < half) {
          let tint = accent, alpha = .7, lit = 0;
          agents.forEach((agent, i) => {
            const off = Math.abs(Math.atan2(Math.sin(angle - agent.angle), Math.cos(angle - agent.angle)));
            if (activity[i] > .05 && off < .66) { tint = agent.color; alpha = .6 + .4 * activity[i]; lit = 1; }
          });
          put(col, row, edge(angle), shade(tint, alpha), 4, lit);
          continue;
        }
        // Degree ticks outside the bezel, every 5°, longer every 30°.
        if (d > 1 && d < 1.1) {
          const degree = turn(angle) * 180 / Math.PI;
          const off = Math.abs(degree - Math.round(degree / 5) * 5);
          const major = Math.round(degree) % 30 === 0;
          if (off < 1 && (d < 1.04 || (major && d < 1.08))) put(col, row, major ? '|' : '\'', shade(accent, major ? .5 : .3), 3);
          continue;
        }
        if (d > 1) continue;
        let glyph = '', alpha = 0, depth = 0, color = accent;
        // Range rings, the middle one solid.
        const ring = d * 4;
        const nearest = Math.round(ring);
        if (nearest >= 1 && Math.abs(ring - nearest) * radius / 4 < half) {
          glyph = nearest === 2 ? edge(angle) : (col + row) % 2 ? '·' : '.';
          alpha = nearest === 2 ? .22 : .32;
          depth = 2;
        } else if (Math.abs(x) < cw * .5) {
          glyph = row % 2 ? '¦' : '';
          alpha = .2;
          depth = 1;
        } else if (Math.abs(y) < ch * .5) {
          glyph = col % 2 ? '-' : '';
          alpha = .2;
          depth = 1;
        } else if (Math.abs(Math.abs(x) - Math.abs(y)) < cw * .5 && d > .1) {
          glyph = (col + row) % 4 ? '' : '.';
          alpha = .14;
        } else if (hash(col, row + flicker * 131) > .993) {
          glyph = '.';
          alpha = .2;
        }
        // Sweep: a thin radial leading edge, then a dithered phosphor trail
        // cooling from white-cyan to deep teal.
        const lead = (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch) / Math.max(pixel, 1) * .6;
        if (behind < Math.max(.012, lead) && d < .985) {
          glyph = edge(angle + Math.PI / 2);
          alpha = 1;
          depth = 3;
          color = hot;
          put(col, row, glyph, shade(color, alpha), depth, 1);
          continue;
        } else if (behind < trail) {
          const k = (1 - behind / trail) ** 2.4;
          const v = k * (.55 + .25 * glow);
          if (hash(col * 7 + flicker, row * 3) < v * .72) {
            glyph = ramp[Math.min(6, Math.floor(v * 8.5))];
            alpha = .22 + v * .75;
            color = k > .72 ? hot : k > .25 ? accent : deep;
            depth = Math.max(depth, 1);
          } else if (glyph) {
            alpha = Math.min(1, alpha + v * .8);
          }
        }
        if (glyph) put(col, row, glyph, shade(color, alpha), depth);
      }
    }
    if (boot < 1) return;
    // Azimuth markers outside the ticks, and range labels on the 12 o'clock line.
    [['000', -Math.PI / 2], ['090', 0], ['180', Math.PI / 2], ['270', Math.PI]].forEach(([label, a]) => {
      centered(cx + Math.cos(a) * radius * 1.12, cy + Math.sin(a) * radius * 1.1, label, shade(accent, .7), 6, 0);
    });
    for (let k = 1; k <= 3; k++) {
      text(Math.floor(cx / cw) + 2, Math.floor((cy - radius * k / 4) / ch), `${k * 25}`, shade(accent, .5), 5);
    }
    // Reticle: a small cross with an orbiting pip.
    const col = Math.floor(cx / cw), row = Math.floor(cy / ch);
    put(col, row, '+', shade(hot, 1), 6, 1);
    put(col - 2, row, '-', shade(accent, .8), 6);
    put(col + 2, row, '-', shade(accent, .8), 6);
    put(col, row - 1, '|', shade(accent, .8), 6);
    put(col, row + 1, '|', shade(accent, .8), 6);
    putAt(cx + Math.cos(-time * 1.6) * cw * 4, cy + Math.sin(-time * 1.6) * ch * 2, '•', shade(accent, .7), 6);
  }

  function contacts(cx, cy, radius, boot) {
    agents.forEach((agent, i) => {
      const live = counts[i] > 0;
      // Sector label just outside the targeting ring.
      const lx = cx + Math.cos(agent.angle) * radius * 1.34;
      const ly = cy + Math.sin(agent.angle) * radius * 1.3;
      const tag = live ? `◢ ${agent.name} · ${pad(counts[i])} ◣` : `◢ ${agent.name} · -- ◣`;
      if (boot >= 1) centered(lx, ly, tag, live ? shade(agent.color, .95) : shade(muted, .9), 20, live ? 1 : 0);

      const shown = Math.min(counts[i], 9);
      for (let j = 0; j < shown; j++) {
        const h1 = hash(i * 31 + j, 7), h2 = hash(i * 17 + j, 13);
        const drift = .07 * (1 + h2);
        const at = (t) => agent.angle + (h1 - .5) * 1.15 + Math.sin(t * drift + j) * .1;
        const angle = at(time);
        const reach = (.26 + .6 * h2) * radius;
        if (reach > boot * radius) continue;
        const bx = cx + Math.cos(angle) * reach;
        const by = cy + Math.sin(angle) * reach;
        const passed = turn(sweep - angle);
        // Phosphor persistence: bright as the beam crosses, cooling until the next pass.
        const flare = Math.exp(-passed * .95) * clamp(activity[i]);
        const col = Math.floor(bx / cw), row = Math.floor(by / ch);
        // Wake: where the contact sat on earlier passes.
        for (let k = 1; k <= 4; k++) {
          const a = at(time - k * 2.2);
          putAt(cx + Math.cos(a) * reach, cy + Math.sin(a) * reach, '·', shade(agent.color, (.5 - k * .1) * (.4 + flare)), 7);
        }
        // Ping: a ring expanding out of the contact after the beam crosses it.
        if (passed < 1.9) {
          const r = 1.3 * cw + passed * radius * .11;
          const steps = Math.max(10, Math.floor(tau * r / cw));
          for (let s = 0; s < steps; s++) {
            const a = s / steps * tau;
            putAt(bx + Math.cos(a) * r, by + Math.sin(a) * r * .92, passed < .55 ? 'o' : '.', shade(agent.color, (1 - passed / 1.9) * .75), 8);
          }
        }
        put(col, row, '@', shade(passed < .4 ? hot : agent.color, .3 + .7 * flare), 12, flare > .3 ? 1 : 0);
        if (flare > .3) {
          const a = shade(agent.color, flare);
          put(col - 2, row - 1, '┌', a, 11); put(col + 2, row - 1, '┐', a, 11);
          put(col - 2, row + 1, '└', a, 11); put(col + 2, row + 1, '┘', a, 11);
        }
        text(col + 4, row - 1, `${agent.code}-${pad(j + 1)}`, shade(agent.color, .35 + .6 * flare), 10);
        text(col + 4, row, `${pad(bearing(angle), 3)}°·${pad(Math.round(reach / radius * 100))}`, shade(agent.color, .2 + .45 * flare), 10);
        // Lock line from the centre while the contact is lit.
        if (flare > .45) {
          const n = Math.floor(reach / (cw * 2.2));
          for (let s = 3; s < n - 1; s += 2) putAt(cx + Math.cos(angle) * s * cw * 2.2, cy + Math.sin(angle) * s * cw * 2.2, '.', shade(agent.color, flare * .5), 7);
        }
      }
    });
  }

  function box(title, right, lines, inner, tint) {
    const head = `─ ${title} `;
    const tail = right ? ` ${right} ─` : '─';
    const top = '┌' + head + '─'.repeat(Math.max(1, inner - head.length - tail.length)) + tail + '┐';
    const body = lines.map(([content, plainLength]) =>
      `<span class="frame">│</span> ${content}${' '.repeat(Math.max(0, inner - 1 - plainLength))}<span class="frame">│</span>`);
    return [`<span class="frame">${top}</span>`, ...body, `<span class="frame">└${'─'.repeat(inner)}┘</span>`].join('\n');
  }
  const line = (html) => [html, html.replace(/<[^>]+>/g, '').replace(/&[a-z]+;/g, '_').length];

  function agentPanel(i) {
    const n = counts[i];
    const live = n > 0;
    const up = live && since[i] !== null ? time - since[i] : 0;
    const uptime = live ? `${pad(Math.floor(up / 3600))}:${pad(Math.floor(up / 60) % 60)}:${pad(Math.floor(up) % 60)}` : '--:--:--';
    const wave = signal[i].map(v => live ? sparks[Math.min(sparks.length - 1, Math.floor(v * sparks.length))] : '─').join('');
    const link = live ? Math.round(86 + 13 * signal[i][signal[i].length - 1]) : 0;
    const bar = live ? '█'.repeat(Math.round(link / 10)).padEnd(10, '░') : '░'.repeat(10);
    const status = live ? `<span class="on">▮ ONLINE</span>  ${escape(labels[i])}` : `<span class="dim">▯ STANDBY</span> ${escape(closedLabel)}`;
    return box(agents[i].name, live ? pad(n) : '--', [
      line(status),
      line(`<span class="dim">UPTIME</span>  ${uptime}`),
      line(`<span class="dim">SIGNAL</span>  ${live ? `<span class="on">${wave}</span>` : wave}`),
      line(`<span class="dim">LINK</span>    ${bar} ${live ? pad(link, 3) + '%' : ' --%'}`),
    ], 28);
  }

  function logPanelHTML() {
    const shown = events.slice(-6);
    const lines = shown.map(({stamp, text: what, tint}) =>
      line(`<span class="dim">${stamp}</span> ${tint === null ? what : `<span class="t${tint}">${what}</span>`}`));
    while (lines.length < 6) lines.unshift(line('<span class="dim">·</span>'));
    return box('EVENT LOG', null, lines, 28);
  }

  function totalPanelHTML() {
    const total = Math.min(99, counts.reduce((a, b) => a + b, 0));
    const [tens, ones] = [Math.floor(total / 10), total % 10];
    const big = digits[tens].map((r, k) => `${r}  ${digits[ones][k]}`);
    const lines = big.map(r => line(`    <span class="big">${r}</span>`));
    lines.push(line(''));
    agents.forEach((agent, i) => {
      const n = counts[i];
      const cells = '▮'.repeat(Math.min(8, n)).padEnd(8, '·');
      lines.push(line(`<span class="t${i}">${agent.code}</span> <span class="${n ? `t${i}` : 'dim'}">${cells}</span> ${n ? pad(n) : '--'}`));
    });
    return box('CONTACTS', null, lines, 18);
  }

  function hud() {
    const total = Math.floor(time);
    clock.textContent = `T+${pad(Math.floor(total / 3600))}:${pad(Math.floor(total / 60) % 60)}:${pad(total % 60)}`;
    const azimuth = String(bearing(sweep)).padStart(3, '0');
    readout.textContent = `AZM ${azimuth}°  RNG 100  SWEEP ${(1 / mix(4.6, 3.2, clamp(activity.reduce((a, b) => a + b, 0) / 4))).toFixed(2)}Hz  CONTACTS ${pad(counts.reduce((a, b) => a + b, 0))}`;
    const update = (panel, html) => { if (panel.innerHTML !== html) panel.innerHTML = html; };
    panels.forEach((panel, i) => {
      panel.dataset.count = String(counts[i]);
      update(panel, agentPanel(i));
    });
    update(logPanel, logPanelHTML());
    update(totalPanel, totalPanelHTML());
  }

  function log(what, tint = null) {
    const now = new Date();
    events.push({stamp: `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}`, text: what, tint});
    if (events.length > 30) events.shift();
  }

  function tick() {
    const words = ['SYNC', 'ACK', 'HSK', 'TX', 'RX', 'PING', 'LOCK', 'SCAN', 'ECHO', 'IFF'];
    let next = '';
    for (let i = 0; i < 3; i++) {
      const r = Math.random();
      const k = Math.floor(Math.random() * 4);
      next += r < .5 ? `0x${Math.floor(Math.random() * 65536).toString(16).toUpperCase().padStart(4, '0')}  `
        : r < .78 ? `${words[Math.floor(Math.random() * words.length)]}  `
        : `${agents[k].code}:${pad(counts[k])}  `;
    }
    tickerText = (next + tickerText).slice(0, 460);
    ticker.textContent = tickerText;
  }

  function draw() {
    if (!cols) return;
    glyphs.fill('');
    depths.fill(-Infinity);
    bright.fill(0);
    const glow = clamp(activity.reduce((sum, value) => sum + value, 0) / 4);
    const boot = paused ? 1 : clamp(time / 1.3) ** .6;
    const cx = width / 2, cy = height * .53;
    const radius = Math.min(width * .24, height * .34);
    background(cx, cy, radius);
    scope(cx, cy, radius, boot, glow);
    contacts(cx, cy, radius, boot);
    context.clearRect(0, 0, width, height);
    context.shadowBlur = 0;
    for (let i = 0; i < glyphs.length; i++) {
      if (!glyphs[i]) continue;
      context.fillStyle = colors[i];
      context.fillText(glyphs[i], (i % cols + .5) * cw, (Math.floor(i / cols) + .5) * ch);
    }
    // Bloom: only the hot glyphs, drawn again with a soft shadow of their own colour.
    context.shadowBlur = 7;
    for (let i = 0; i < glyphs.length; i++) {
      if (!bright[i] || !glyphs[i]) continue;
      context.fillStyle = colors[i];
      context.shadowColor = colors[i];
      context.fillText(glyphs[i], (i % cols + .5) * cw, (Math.floor(i / cols) + .5) * ch);
    }
    context.shadowBlur = 0;
    hud();
  }

  function schedule() {
    if (!paused && !frameID) frameID = requestAnimationFrame(animate);
  }

  function animate(now) {
    frameID = 0;
    if (paused) return;
    const elapsed = now - previousFrame;
    if (elapsed >= 45) {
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

  window.setIdleScreen = ({counts: next, reduceMotion, accent: tint, defaultAccent, black, closed, zero, totalLabel, countLabels}) => {
    const first = !configured;
    configured = true;
    setIdlePalette(sceneElement, tint, defaultAccent);
    sceneElement.toggleAttribute('data-black', Boolean(black));
    if (first) {
      log('SYSTEM ONLINE');
      log('SWEEP ACTIVE · RNG 100');
    }
    next.forEach((count, i) => {
      const before = first ? 0 : counts[i];
      for (let j = before; j < count; j++) log(`${agents[i].code}-${pad(j + 1)} ACQUIRED`, i);
      for (let j = before; j > count; j--) log(`${agents[i].code}-${pad(j)} LOST`, i);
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
      for (let i = 0; i < 14; i++) tick();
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
