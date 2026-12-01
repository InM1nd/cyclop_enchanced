  const tau = Math.PI * 2;
  const shade = ".:';-=+*#%@";
  const clamp = (value, low = 0, high = 1) => Math.min(high, Math.max(low, value));
  const mix = (start, end, amount) => start + (end - start) * amount;

  function hash(x, y) {
    const seed = Math.imul(x + 793, 0x9e3779b1) ^ Math.imul(y + 619, 0x85ebca77);
    return ((seed ^ seed >>> 16) >>> 0) / 4294967296;
  }

  function rgb(hex) {
    return [1, 3, 5].map(offset => parseInt(hex.slice(offset, offset + 2), 16));
  }

  function blend(first, second, amount) {
    return first.map((value, i) => mix(value, second[i], amount));
  }

  function color(rgb) {
    return '#' + rgb.map(value => Math.round(value).toString(16).padStart(2, '0')).join('');
  }

  function gradient(stops, length = 40) {
    const points = stops.map(rgb);
    return Array.from({length: length + 1}, (_, i) => {
      const position = i / length * (points.length - 1);
      const first = Math.min(points.length - 2, Math.floor(position));
      return blend(points[first], points[first + 1], position - first);
    });
  }

  class GlyphField {
    constructor(canvas, draw) {
      this.canvas = canvas;
      this.context = canvas.getContext('2d');
      this.draw = draw;
      this.time = 0;
      new ResizeObserver(() => this.resize()).observe(canvas);
      this.resize();
    }

    resize() {
      const {clientWidth, clientHeight} = this.canvas;
      if (!clientWidth || !clientHeight) return;
      this.width = clientWidth;
      this.height = clientHeight;
      const ratio = Math.min(devicePixelRatio, 2);
      this.canvas.width = Math.round(this.width * ratio);
      this.canvas.height = Math.round(this.height * ratio);
      this.cols = Math.min(220, Math.max(48, Math.floor(this.width / 4.12)));
      this.rows = Math.min(86, Math.max(30, Math.floor(this.height / 6.40)));
      const size = Math.min(this.width / this.cols * 1.52, this.height / this.rows * 1.08);
      this.context.setTransform(ratio, 0, 0, ratio, 0, 0);
      this.context.font = '600 ' + size + 'px Menlo, Consolas, monospace';
      this.context.textBaseline = 'middle';
      this.context.textAlign = 'center';
      this.glyphs = Array(this.cols * this.rows);
      this.colors = Array(this.glyphs.length);
      this.depths = new Float32Array(this.glyphs.length);
      this.render();
    }

    put(x, y, glyph, color, depth = 0) {
      const col = Math.round(x / this.width * (this.cols - 1));
      const row = Math.round(y / this.height * (this.rows - 1));
      if (col < 0 || col >= this.cols || row < 0 || row >= this.rows) return;
      const index = row * this.cols + col;
      if (depth < this.depths[index]) return;
      this.glyphs[index] = glyph;
      this.colors[index] = color;
      this.depths[index] = depth;
    }

    render() {
      if (!this.glyphs) return;
      const ctx = this.context;
      this.glyphs.fill('');
      this.depths.fill(-Infinity);
      this.draw(this, this.time);
      ctx.clearRect(0, 0, this.width, this.height);
      for (let index = 0; index < this.glyphs.length; index++) {
        const glyph = this.glyphs[index];
        if (!glyph) continue;
        ctx.fillStyle = this.colors[index];
        const x = (index % this.cols + .5) * this.width / this.cols;
        const y = (Math.floor(index / this.cols) + .5) * this.height / this.rows;
        ctx.fillText(glyph, x, y);
      }
    }
  }

  const jellyColors = [
    ['#11213f', '#365e97', '#659fdc', '#9cdbfc', '#e8ffff'],
    ['#211638', '#57447c', '#9775ca', '#d3b3fa', '#f9e9ff'],
    ['#102936', '#216579', '#51b0b3', '#9df6dd', '#eaffee'],
  ].map(stops => gradient(stops).map(color));

  const jellyInk = (palette, light) => palette[Math.round(clamp(light) * 40)];
  const jellyPearl = gradient(['#241632', '#6b4d7a', '#b77db3', '#f4bad2', '#fff3f5']).map(color);

  function jellyfish(field, time) {
    const {width, height} = field;
    const scale = Math.min(width * .6, height * .78);
    const pulse = Math.sin(time * 1.62 + .64);
    const cx = width * .50 + scale * .075 * Math.sin(time * .32);
    const cy = height * .378 - scale * .035 * pulse;
    const angle = -.13 + .10 * Math.sin(time * .6);
    const cos = Math.cos(angle), sin = Math.sin(angle);
    const bellWidth = .58 * (1 + pulse * .092);
    const bellHeight = .33 * (1 - pulse * .12);
    const place = (x, y, glyph, color, depth) => {
      field.put(cx + scale * (x * cos - y * sin), cy + scale * (x * sin + y * cos), glyph, color, depth);
    };

    // Broad, faint refractions behind the animal give the water a visible depth.
    for (let ray = 0; ray < 9; ray++) {
      for (let sample = 0; sample < 83; sample++) {
        const distance = sample / 82;
        const spread = ray - 4;
        const x = width * (.27 + spread * .026 + distance * (.30 + spread * .046)
          + .022 * Math.sin(distance * 5 + ray * .44 - time * .24));
        const y = height * (.05 + distance * .84);
        const grain = hash(ray + 47, sample);
        if (grain > .40 * (1 - distance * .85)) continue;
        const shimmer = .5 + .5 * Math.sin(distance * 6 - time * .46 + ray * .5);
        field.put(x, y, grain < .065 ? ':' : '.', shimmer > .65 ? '#283c56' : '#1c2a42', -12);
      }
    }

    for (let index = 0; index < 112; index++) {
      const speed = 3 + hash(index, 54) * 5;
      const x = (hash(index, 81) * width + time * speed) % width;
      const y = (hash(index, 29) * height - time * speed * .42 + height * 1000) % height;
      const flicker = .5 + .5 * Math.sin(time * .62 + index * 2.4);
      field.put(x, y, index % 11 === 0 && flicker > .72 ? '+' : '.', flicker > .71 ? '#527097' : '#263751', -10);
    }

    for (let index = 0; index < 27; index++) {
      const anchor = (index - 13) / 14;
      const length = .39 + hash(index, 23) * .33;
      const palette = jellyColors[index % jellyColors.length];
      for (let step = 0; step < 116; step++) {
        const progress = step / 115;
        const wave = Math.sin(time * 1.32 + index * .57 - progress * 8);
        const ripple = Math.sin(time * .94 + index * .38 - progress * 14);
        const x = anchor * bellWidth * .95 + progress * (.08 + anchor * .10) + wave * (.016 + progress * .08) + ripple * progress * .025;
        const y = .034 + progress * length;
        const signal = .5 + .5 * Math.sin(progress * 20 - time * 3.2 + index * .74);
        const intensity = .13 + (1 - progress) * .30 + signal ** 5 * .42;
        if (progress > .73 && step % 3 !== 0 && signal < .84) continue;
        const glyph = progress > .82 ? '.' : signal > .95 ? '+' : wave > .21 ? '/' : wave < -.21 ? '\\' : ':';
        place(x, y, glyph, jellyInk(palette, intensity), -.69 + index * .022);
      }
    }

    function shell(theta, phi) {
      const radial = Math.sin(theta);
      const meridian = Math.sin(phi);
      const fluted = Math.cos(phi * 16 + theta * 2.8);
      return [
        bellWidth * radial * Math.cos(phi) * (1 + radial ** 8 * fluted * .024),
        -bellHeight * Math.cos(theta) + meridian * radial * .083 + radial ** 8 * fluted * .031,
        radial * meridian,
      ];
    }

    for (let ring = 0; ring <= 51; ring++) {
      const theta = ring / 51 * 1.65;
      for (let spoke = 0; spoke < 172; spoke++) {
        const phi = spoke / 172 * tau + .018 * Math.sin(time * .75);
        const [x, y, depth] = shell(theta, phi);
        const grain = hash(spoke, ring);
        const rib = (.5 + .5 * Math.cos(phi * 16 + theta * 2.8)) ** 4;
        const nested = .5 + .5 * Math.cos(theta * 26 + Math.sin(phi * 5) * 1.6);
        const rim = ring > 47;
        if (!rim && grain > .47 + rib * .27) continue;
        const highlight = Math.max(0, Math.sin(phi + 1.1) * Math.sin(theta * 1.15)) ** 7;
        const light = clamp(.25 + .18 * (1 - theta / 1.65) + rib * .27 + nested * .13 + depth * .13 + highlight * .16 + (rim ? .15 : 0));
        const palette = depth < -.04 || Math.cos(phi) < -.34 ? jellyColors[1] : Math.cos(phi) > .15 ? jellyColors[2] : jellyColors[0];
        place(x, y, shade[Math.floor(light * (shade.length - 1))], jellyInk(palette, light), depth);
      }
    }

    for (let rib = 0; rib < 19; rib++) {
      const meridian = .07 + rib / 18 * (Math.PI - .14);
      const palette = meridian < .8 ? jellyColors[2] : meridian > 1.98 ? jellyColors[1] : jellyColors[0];
      for (let part = 0; part < 60; part++) {
        const progress = part / 59;
        const theta = .26 + progress * 1.33;
        const phi = meridian + .041 * Math.sin(theta * 4 + rib * .7);
        const [x, y, depth] = shell(theta, phi);
        const signal = (.5 + .5 * Math.cos(progress * 13 - time * 2.45 + rib * .35)) ** 6;
        if (part % 4 !== 0 && signal < .50) continue;
        const light = .51 + signal * .43;
        place(x, y, signal > .70 ? '*' : ':', jellyInk(palette, light), depth + .045);
      }
    }

    for (let band = 0; band < 4; band++) {
      const theta = 1.30 + band * .115;
      for (let index = 0; index <= 210; index++) {
        const phi = index / 210 * Math.PI;
        const [x, y, depth] = shell(theta + .022 * Math.sin(phi * 16 + band), phi);
        const flash = (.5 + .5 * Math.cos(phi * 9 - time * 1.9 + band)) ** 5;
        const light = .53 + flash * .32 + band * .03;
        if (band < 3 && index % 3 === 0 && flash < .28) continue;
        const palette = jellyColors[index > 130 ? 1 : 2];
        place(x, y, flash > .82 ? '*' : band === 3 ? '=' : ':', jellyInk(palette, light), depth + .09);
      }
    }

    // Four offset, translucent folds under the bell remain readable through the ribs.
    for (let lobe = 0; lobe < 4; lobe++) {
      const bearing = lobe / 4 * tau + .56 + .065 * Math.sin(time * .92);
      const ox = Math.cos(bearing) * .19 * (1 + pulse * .07);
      const oy = -.080 + Math.sin(bearing) * .042;
      const palette = lobe === 0 || lobe === 1 ? jellyPearl : jellyColors[1];
      for (let band = 0; band < 3; band++) {
        for (let step = 0; step < 102; step++) {
          const phase = step / 102 * tau;
          const flutter = Math.cos(phase * 3 + lobe + time * .72);
          const localX = Math.cos(phase) * (.066 + band * .022) * (1 + .21 * flutter);
          const localY = Math.sin(phase) * (.047 + band * .011);
          const x = ox + localX * Math.cos(bearing) - localY * Math.sin(bearing);
          const y = oy + (localX * Math.sin(bearing) + localY * Math.cos(bearing)) * .90;
          const glint = (.5 + .5 * Math.sin(phase * 2 - time * 1.65 + lobe * .7)) ** 4;
          if (step % 4 === 0 && glint < .26) continue;
          const light = .60 + glint * .37 - band * .06;
          place(x, y, glint > .74 ? '+' : band === 0 ? ':' : '.', jellyInk(palette, light), 1.05 + lobe * .012);
        }
      }
    }

    for (let thread = 0; thread < 7; thread++) {
      for (let step = 0; step < 97; step++) {
        const progress = step / 96;
        const phase = progress * 12 - time * 1.95 + thread * 1.11;
        const x = (thread - 3) * .056 + (.047 + progress * .092) * Math.sin(phase);
        const y = -.018 + progress * (.31 + thread * .041);
        const light = .52 + .38 * Math.cos(phase + .3);
        const palette = jellyColors[thread % 2 + 1];
        place(x, y, light > .81 ? '*' : light > .47 ? ':' : '.', jellyInk(palette, light), .37 - progress * .35);
        if (step % 4 === 0 && light > .52) {
          place(x + Math.sin(phase + 2) * .032, y + .009, '.', jellyInk(palette, light * .69), .36 - progress * .35);
        }
      }
    }
  }

  const ribbons = [
    ['#452348', '#803c6a', '#b45b91', '#ed7ca6', '#ffd0de'],
    ['#492b3f', '#835162', '#be7c70', '#f9a075', '#ffe1a6'],
    ['#23385b', '#405a8c', '#5f84b9', '#8baaf8', '#d4e5ff'],
    ['#33294f', '#5a4386', '#8a61b2', '#b58bef', '#ead6ff'],
  ].map(stops => gradient(stops));

  const knotInk = Array.from({length: 128}, (_, index) => {
    const phase = index / 128 * ribbons.length;
    const band = Math.floor(phase);
    return ribbons[band].map((rgb, tone) => color(blend(rgb, ribbons[(band + 1) % ribbons.length][tone], phase - band)));
  });

  function rotation(ax, ay, az) {
    const sx = Math.sin(ax), cx = Math.cos(ax);
    const sy = Math.sin(ay), cy = Math.cos(ay);
    const sz = Math.sin(az), cz = Math.cos(az);
    return (x, y, z) => {
      const y1 = cx * y - sx * z;
      const z1 = sx * y + cx * z;
      const x2 = cy * x + sy * z1;
      const z2 = -sy * x + cy * z1;
      return [cz * x2 - sz * y1, sz * x2 + cz * y1, z2];
    };
  }

  function spectralKnot(field, time) {
    const {width, height} = field;
    const scale = Math.min(width * .43, height * .39);
    const ax = .29 + Math.sin(time * .32) * .42;
    const ay = -.30 + time * .24;
    const az = -.28 + Math.sin(time * .23) * .15;
    const turn = rotation(ax, ay, az);
    const stripeCount = 297, acrossCount = 37;
    const sample = (u) => {
      const radius = .72 + .26 * Math.cos(3 * u);
      return [radius * Math.cos(2 * u), radius * Math.sin(2 * u), .36 * Math.sin(3 * u)];
    };

    for (let stripe = 0; stripe < stripeCount; stripe++) {
      const u = stripe / stripeCount * tau;
      const [x, y, z] = sample(u);
      const forward = sample(u + .007);
      const backward = sample(u - .007);
      const [tx, ty, tz] = forward.map((value, index) => value - backward[index]);
      const tangentLength = Math.hypot(tx, ty, tz);
      const radialLength = Math.hypot(tx, ty);
      const nx = -ty / radialLength, ny = tx / radialLength;
      const tangentZ = tz / tangentLength;
      const bx = -tangentZ * ny, by = tangentZ * nx, bz = radialLength / tangentLength;
      const band = .5 + .5 * Math.sin(u * 15 - time * 1.7);
      const widthOfRibbon = .144 + .034 * (.5 + .5 * Math.sin(u * 3 + time * .48));
      const twist = u * 1.5 + .4 * Math.sin(time * .43 + u);
      const st = Math.sin(twist), ct = Math.cos(twist);
      const hue = stripe / stripeCount + .11 * Math.sin(u * 3) + time * .035;
      const palette = knotInk[Math.floor(((hue % 1 + 1) % 1) * knotInk.length)];

      for (let across = 0; across < acrossCount; across++) {
        const v = across / acrossCount * tau;
        const sv = Math.sin(v), cv = Math.cos(v);
        const a = ct * cv - st * sv * .71, b = st * cv + ct * sv * .71;
        const rx = nx * a + bx * b;
        const ry = ny * a + by * b;
        const rz = bz * b;
        const [px, py, pz] = turn(x + rx * widthOfRibbon, y + ry * widthOfRibbon, z + rz * widthOfRibbon);
        const na = ct * cv - st * sv / .71, nb = st * cv + ct * sv / .71;
        const normalLength = Math.hypot(na, nb);
        const [lx, ly, lz] = turn((nx * na + bx * nb) / normalLength, (ny * na + by * nb) / normalLength, bz * nb / normalLength);
        if (lz < -.10) continue;
        const perspective = 1 / (1 - pz * .19);
        const diffuse = clamp((.32 * lx - .56 * ly + .76 * lz + .34) / 1.26);
        const glint = Math.max(0, .25 * lx - .46 * ly + .85 * lz) ** 9;
        const engraving = (.5 + .5 * Math.cos(u * 52 + v * 3.4)) ** 4;
        const ridge = Math.abs(Math.cos(v + .24 * Math.sin(u * 6))) ** 18;
        const inlay = Math.abs(Math.sin(v * 2 - u * 7.5)) ** 29;
        const thread = .5 + .5 * Math.sin(u * 23 + v * 2 - time * 2.4);
        const grain = hash(stripe, across) * .08;
        const brightness = clamp(.12 + diffuse * .44 + band * .095 + glint * .30 + ridge * .18 + engraving * .08
          + inlay * (.074 + thread * thread * .24));
        const line = inlay > .78 && brightness > .72;
        const glyph = line ? (thread > .76 ? '*' : ':') : ridge > .82 && brightness > .61 ? '+' : shade[Math.floor(clamp(brightness + grain) * (shade.length - 1))];
        const ink = line && thread > .83 ? '#ffe4d7' : palette[Math.round(brightness * 40)];
        field.put(width * .5 + scale * px * perspective, height * .46 + scale * py * perspective,
          glyph, ink, pz);
      }
    }
  }


  let field;
  let scene;
  let paused = true;
  let previousFrame = 0;
  let pendingFrame = 0;

  function schedule() {
    if (!paused && !pendingFrame) pendingFrame = requestAnimationFrame(animate);
  }

  function animate(now) {
    pendingFrame = 0;
    if (paused) return;
    if (now - previousFrame >= 55) {
      field.time += previousFrame ? Math.min(.09, (now - previousFrame) / 1000) : 0;
      previousFrame = now;
      field.render();
    }
    schedule();
  }

  window.setIdleScreen = ({kind, reduceMotion, accent, defaultAccent}) => {
    const canvas = document.querySelector('canvas');
    if (!field) {
      field = new GlyphField(canvas, kind === 'jelly' ? jellyfish : spectralKnot);
      scene = kind;
    } else if (scene !== kind) {
      field.draw = kind === 'jelly' ? jellyfish : spectralKnot;
      scene = kind;
      field.time = 0;
      field.render();
    }
    document.body.dataset.kind = kind;
    setIdlePalette(canvas, accent, defaultAccent);
    paused = reduceMotion;
    if (paused) previousFrame = 0;
    schedule();
  };
