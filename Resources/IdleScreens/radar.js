(() => {
  const tau = 2 * Math.PI;
  const ramp = ".:-=+*";
  const clamp = (value) => Math.min(1, Math.max(0, value));
  const mix = (from, to, amount) => from + (to - from) * amount;
  const turn = (angle) => ((angle % tau) + tau) % tau;
  const pad = (value) => String(value).padStart(2, '0');

  // Screen angles (y grows down): each provider owns one quadrant of the scope.
  const agents = [
    {name: 'CLAUDE', code: 'CLD', angle: -2.36, color: '#ffb48a'},
    {name: 'CODEX', code: 'CDX', angle: -0.79, color: '#7ff0d4'},
    {name: 'CURSOR', code: 'CSR', angle: 2.36, color: '#93b8ff'},
    {name: 'GEMINI', code: 'GEM', angle: 0.79, color: '#d8a6ff'},
  ];
  const accent = '#5ee6ff';
  const hot = '#d8fbff';
  const muted = '#3a5d65';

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
  const legend = sceneElement.querySelector('.legend');
  const legendItems = agents.map(agent => {
    const item = document.createElement('span');
    item.style.setProperty('--tint', agent.color);
    legend.append(item);
    return item;
  });

  let width = 0, height = 0, cols = 0, rows = 0, cw = 1, ch = 1;
  let glyphs = [], colors = [], depths = new Float32Array(0), bright = new Uint8Array(0);
  let time = 0;
  let paused = true;
  let configured = false;
  let counts = [0, 0, 0, 0];
  const activity = [0, 0, 0, 0];
  const since = [null, null, null, null];
  let sweep = -Math.PI / 2;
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
    bright = new Uint8Array(cols * rows);
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.font = '600 ' + Math.min(cw * 1.62, ch * 1.02) + 'px Menlo, Consolas, monospace';
    context.textAlign = 'center';
    context.textBaseline = 'middle';
    draw();
  }

  /// `glow` marks the few glyphs drawn a second time with a soft bloom.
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

  function scope(cx, cy, radius, boot, glow) {
    const trail = 1.1;
    const span = 1.06;
    const c0 = Math.max(0, Math.floor((cx - radius * span) / cw));
    const c1 = Math.min(cols - 1, Math.ceil((cx + radius * span) / cw));
    const r0 = Math.max(0, Math.floor((cy - radius * span) / ch));
    const r1 = Math.min(rows - 1, Math.ceil((cy + radius * span) / ch));
    const flicker = Math.floor(time * 6);
    for (let row = r0; row <= r1; row++) {
      for (let col = c0; col <= c1; col++) {
        const x = (col + .5) * cw - cx;
        const y = (row + .5) * ch - cy;
        const pixel = Math.hypot(x, y);
        const d = pixel / radius;
        if (d > span || d > boot * span) continue;
        const angle = Math.atan2(y, x);
        // Half a cell measured along the radius: rings stay one glyph thick.
        const half = .5 * (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch);

        // Bezel, tinted by a quadrant's provider while it runs.
        if (Math.abs(pixel - radius) < half) {
          let tint = accent, alpha = .5, lit = 0;
          agents.forEach((agent, i) => {
            const off = Math.abs(Math.atan2(Math.sin(angle - agent.angle), Math.cos(angle - agent.angle)));
            if (activity[i] > .05 && off < .6) { tint = agent.color; alpha = .45 + .45 * activity[i]; lit = 1; }
          });
          put(col, row, edge(angle), shade(tint, alpha), 4, lit);
          continue;
        }
        // Twelve short ticks outside the bezel.
        if (d > 1) {
          const degree = turn(angle) * 180 / Math.PI;
          if (d < 1.05 && Math.abs(degree - Math.round(degree / 30) * 30) < 1.1) put(col, row, '\'', shade(accent, .35), 3);
          continue;
        }
        let glyph = '', alpha = 0, color = accent;
        const ring = d * 3;
        const nearest = Math.round(ring);
        if (nearest >= 1 && Math.abs(ring - nearest) * radius / 3 < half) {
          glyph = (col + row) % 2 ? '·' : '';
          alpha = .26;
        } else if (Math.abs(x) < cw * .5 || Math.abs(y) < ch * .5) {
          glyph = (col + row) % 3 ? '' : '·';
          alpha = .18;
        }
        // Sweep: a thin leading edge and a sparse trail that fades out.
        const behind = turn(sweep - angle);
        const lead = (Math.abs(Math.cos(angle)) * cw + Math.abs(Math.sin(angle)) * ch) / Math.max(pixel, 1) * .55;
        if (behind < Math.max(.012, lead) && d < .985) {
          put(col, row, edge(angle + Math.PI / 2), shade(hot, .9), 3, 1);
          continue;
        } else if (behind < trail) {
          const k = (1 - behind / trail) ** 2.6;
          const v = k * (.5 + .2 * glow);
          if (hash(col * 7 + flicker, row * 3) < v * .55) {
            glyph = ramp[Math.min(ramp.length - 1, Math.floor(v * 7))];
            alpha = .15 + v * .6;
            color = k > .7 ? hot : accent;
          } else if (glyph) {
            alpha = Math.min(1, alpha + v * .6);
          }
        }
        if (glyph) put(col, row, glyph, shade(color, alpha), 1);
      }
    }
    put(Math.floor(cx / cw), Math.floor(cy / ch), '+', shade(accent, .8), 6);
  }

  function contacts(cx, cy, radius, boot) {
    agents.forEach((agent, i) => {
      const live = counts[i] > 0;
      if (boot >= 1) {
        const lx = cx + Math.cos(agent.angle) * radius * 1.2;
        const ly = cy + Math.sin(agent.angle) * radius * 1.16;
        centered(lx, ly, live ? `${agent.name} ${pad(counts[i])}` : agent.name, live ? shade(agent.color, .9) : shade(muted, .9), 20);
      }
      const shown = Math.min(counts[i], 9);
      for (let j = 0; j < shown; j++) {
        const h1 = hash(i * 31 + j, 7), h2 = hash(i * 17 + j, 13);
        const angle = agent.angle + (h1 - .5) * 1.1 + Math.sin(time * .07 * (1 + h2) + j) * .08;
        const reach = (.28 + .58 * h2) * radius;
        if (reach > boot * radius) continue;
        const bx = cx + Math.cos(angle) * reach;
        const by = cy + Math.sin(angle) * reach;
        const passed = turn(sweep - angle);
        // Bright as the beam crosses, cooling until the next pass.
        const flare = Math.exp(-passed * 1.1) * clamp(activity[i]);
        if (passed < 1.4) {
          const r = 1.2 * cw + passed * radius * .09;
          const steps = Math.max(10, Math.floor(tau * r / cw));
          for (let s = 0; s < steps; s++) {
            const a = s / steps * tau;
            putAt(bx + Math.cos(a) * r, by + Math.sin(a) * r * .92, '·', shade(agent.color, (1 - passed / 1.4) * .6), 8);
          }
        }
        const col = Math.floor(bx / cw), row = Math.floor(by / ch);
        put(col, row, '●', shade(agent.color, .35 + .65 * flare), 12, flare > .35 ? 1 : 0);
        text(col + 2, row, `${agent.code}-${pad(j + 1)}`, shade(agent.color, .25 + .5 * flare), 10);
      }
    });
  }

  function hud() {
    legendItems.forEach((item, i) => {
      const n = counts[i];
      const up = n > 0 && since[i] !== null ? Math.floor(time - since[i]) : 0;
      const uptime = `${pad(Math.floor(up / 3600))}:${pad(Math.floor(up / 60) % 60)}:${pad(up % 60)}`;
      const html = n > 0
        ? `● <b>${agents[i].name}</b> ${pad(n)} <i>${uptime}</i>`
        : `○ ${agents[i].name} <i>--</i>`;
      item.toggleAttribute('data-on', n > 0);
      if (item.innerHTML !== html) item.innerHTML = html;
    });
  }

  function draw() {
    if (!cols) return;
    glyphs.fill('');
    depths.fill(-Infinity);
    bright.fill(0);
    const glow = clamp(activity.reduce((sum, value) => sum + value, 0) / 4);
    const boot = paused ? 1 : clamp(time / 1.2) ** .6;
    const cx = width / 2, cy = height * .5;
    const radius = Math.min(width * .26, height * .34);
    scope(cx, cy, radius, boot, glow);
    contacts(cx, cy, radius, boot);
    context.clearRect(0, 0, width, height);
    context.shadowBlur = 0;
    for (let i = 0; i < glyphs.length; i++) {
      if (!glyphs[i]) continue;
      context.fillStyle = colors[i];
      context.fillText(glyphs[i], (i % cols + .5) * cw, (Math.floor(i / cols) + .5) * ch);
    }
    context.shadowBlur = 8;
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
      sweep = turn(sweep + step * tau / mix(5, 3.6, glow));
      for (let i = 0; i < activity.length; i++) {
        const next = mix(activity[i], clamp(counts[i]), 1 - Math.exp(-step * 4));
        activity[i] = Math.abs(next - clamp(counts[i])) < .02 ? clamp(counts[i]) : next;
      }
      draw();
      previousFrame = now;
    }
    schedule();
  }

  window.setIdleScreen = ({counts: next, reduceMotion, accent: tint, defaultAccent}) => {
    const first = !configured;
    configured = true;
    setIdlePalette(sceneElement, tint, defaultAccent);
    next.forEach((count, i) => {
      if (count > 0 && since[i] === null) since[i] = time;
      if (count === 0) since[i] = null;
    });
    counts = next;
    paused = reduceMotion;
    if (paused || first) counts.forEach((count, i) => { activity[i] = clamp(count); });
    if (paused) previousFrame = 0;
    const total = counts.reduce((sum, count) => sum + count, 0);
    // English like the rest of the HUD, whatever the app's language.
    summary.textContent = total === 0 ? 'NO ACTIVE AGENTS' : `${total} ${total === 1 ? 'PROCESS' : 'PROCESSES'}`;
    if (first) resize();
    draw();
    schedule();
  };

  new ResizeObserver(() => {
    if (configured) resize();
  }).observe(canvas);
})();
