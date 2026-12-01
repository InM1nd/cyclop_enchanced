  const tau = 2 * Math.PI;
  const ramp = ".:';-=+*#%@";
  const clamp = (value) => Math.min(1, Math.max(0, value));
  const mix = (from, to, amount) => from + (to - from) * amount;
  const wrap = (value) => value - Math.floor(value);
  const rotate = (x, y, angle) => [Math.cos(angle) * x - Math.sin(angle) * y, Math.sin(angle) * x + Math.cos(angle) * y];
  const agents = [
    {name: 'Claude', x: .17, y: .26, bend: -.19, diskAngle: 3.40, colors: ['#412232', '#784255', '#c47675', '#ffc29d', '#fff1cf']},
    {name: 'Codex', x: .83, y: .24, bend: -.27, diskAngle: -.33, colors: ['#13323c', '#266465', '#48a19a', '#8eeed7', '#ddfff2']},
    {name: 'Cursor', x: .17, y: .74, bend: .23, diskAngle: 2.58, colors: ['#202c4c', '#385989', '#638cf0', '#99c4ff', '#e1eaff']},
    {name: 'Gemini', x: .83, y: .76, bend: .18, diskAngle: .50, colors: ['#322342', '#694275', '#a765c6', '#dea2ff', '#f9e3ff']},
  ];
  const warm = ['#372033', '#75404d', '#bb625c', '#ffa379', '#ffe8b6'];
  const faint = ['#161622', '#201b2d', '#39283e', '#5a3d56', '#805970'];

  const sceneElement = document.querySelector('.scene');
  const canvas = sceneElement.querySelector('canvas');
  const nodes = agents.map(agent => {
    const node = document.createElement('div');
    node.className = 'node';
    node.style.setProperty('--x', agent.x * 100 + '%');
    node.style.setProperty('--y', agent.y * 100 + '%');
    node.style.setProperty('--tint', agent.colors[3]);

    const avatar = document.createElement('pre');
    avatar.className = 'avatar';
    avatar.setAttribute('aria-hidden', 'true');
    const identity = document.createElement('div');
    identity.className = 'identity';
    const name = document.createElement('strong');
    name.textContent = agent.name;
    const status = document.createElement('span');
    status.className = 'status';
    identity.append(name, status);
    node.append(avatar, identity);
    sceneElement.append(node);
    return {node, status, avatar};
  });
  const scene = {element: sceneElement, canvas, nodes, context: canvas.getContext('2d')};

  function hash(x, y) {
    const seed = Math.imul(x + 793, 0x9e3779b1) ^ Math.imul(y + 619, 0x85ebca77);
    return ((seed ^ seed >>> 16) >>> 0) / 4294967296;
  }

  let width, height, cols, rows, glyphs, colors, depths, cx, cy, radius;
  let time = .65;
  let paused = true;
  let counts = [0, 0, 0, 0];
  const activity = counts.slice();
  const modelTimes = agents.map((_, index) => .32 + index * .31);
  let modelFrames = [];
  let frameID = 0;
  let previousFrame = 0;
  const tilt = -.21;

  function ellipse(x, y, rx, ry) {
    return (x / rx) ** 2 + (y / ry) ** 2;
  }

  function moth(x, y, time) {
    const flap = .80 + .16 * Math.cos(time * 2.8);
    const w = Math.abs(x) / flap;
    const upperWing = ellipse(w - .53, y + .24 + (w - .52) * .43, .56, .34);
    const lowerWing = ellipse(w - .40, y - .12 - (w - .36) * .32, .39, .29);
    const fit = Math.min(upperWing, lowerWing);
    const abdomen = ellipse(x, y - .055, .125, .58);
    const antenna = y < -.39 && Math.abs(w - (.13 + (-y - .39) * .71 - .023 * Math.sin(y * 22))) < .06;
    if (antenna) return [y < -.67 ? .86 : .52, y < -.67 ? '+' : x < 0 ? '/' : '\\'];
    if (abdomen < .9) {
      const joint = Math.cos(y * 66);
      return [.76 + .2 * Math.cos(y * 16), y < -.23 ? '@' : joint < -.45 && y > .04 ? '=' : y > .32 ? '|' : '#'];
    }
    if (fit > 1 || w < .12) return null;

    const angle = Math.atan2(y + .05, w);
    const veins = Math.abs(Math.sin(angle * 10 + w * 9));
    const crossVeins = Math.cos(w * 31 + y * 22) > .67;
    const eye = ellipse(w - .66, y + .20, .17, .12);
    const lowerEye = ellipse(w - .48, y - .17, .11, .069);
    const crescent = .5 + .5 * Math.sin(w * 24 + y * 11 + time * .9);
    const fringe = fit > .77;
    const tessellation = Math.sin(w * 38 - y * 17) > .67 && Math.cos(y * 41 + w * 9) > .23;
    if (eye < .45) return [.38, 'o'];
    if (eye < 1.2) return [.94, '*'];
    if (lowerEye < 1) return [lowerEye < .43 ? .42 : .81, lowerEye < .43 ? '.' : '+'];
    if (veins > .87 && crossVeins) return [.85, y < .07 ? (x < 0 ? '/' : '\\') : '+'];
    if (fringe && tessellation) return [.97, '*'];
    if (tessellation && veins > .55) return [.65 + crescent * .21, ':'];
    return [fringe ? .84 : .35 + .26 * veins + .21 * crescent, fringe && y > .1 ? ':' : null];
  }

  function sentinel(x, y, time) {
    const lean = .085 * Math.sin(time * 1.16);
    const dx = x - lean * (1 - y);
    const side = Math.abs(dx);
    const crest = y < -.40 && y > -.69 && side < .25 + (y + .69) * .38;
    if (crest) {
      const beacon = .5 + .5 * Math.sin(time * 2.4);
      if (side < .072 && y < -.625) return [.64 + beacon * .33, '*'];
      return [side < .08 ? .89 : .49, y < -.61 ? '+' : '|'];
    }

    const helmet = side * .76 + Math.abs(y + .15) * 1.16;
    const jaw = y > .13 && y < .46 && side < .62 - y * .50;
    const shoulders = y > .31 && y < .59 && side < 1.02 - y * .41 && side > .38;
    if (shoulders) {
      const bearing = ellipse(side - .56, y - .445, .13, .095);
      if (bearing < 1.1) return [bearing < .39 ? .42 : .87, bearing < .39 ? 'o' : ':'];
      return [.37 + .21 * Math.sin(side * 33) ** 2, y > .51 ? '=' : '#'];
    }
    if (helmet > .66 && !jaw) {
      if (side > .63 && side < .80 && y > -.29 && y < .20) return [.57, y > .08 ? '+' : ']'];
      return null;
    }
    const visor = y > -.23 && y < .14 && side < .58 - Math.max(0, y) * .61;
    if (visor) {
      const blink = wrap(time / 4.7) > .947;
      const eyes = side > .11 && side < .43 && Math.abs(y + .08 + side * .12) < (blink ? .043 : .115);
      const glint = .24 + .09 * Math.sin(time * .82);
      if (eyes && !blink && Math.abs(side - glint) < .043) return [.99, '@'];
      if (eyes) return [.95, blink ? '-' : Math.abs(y + .145) < .05 ? 'O' : '='];
      return [.38, y > -.02 && side < .12 ? ':' : '.'];
    }
    if (jaw && y > .30) return [.63, side < .21 ? '=' : '+'];
    if (jaw && side > .31 && side < .40 && Math.cos(y * 56) > .09) return [.78, side < .35 ? ':' : '/'];
    if (y < -.22 && Math.abs(helmet - .49) < .035) return [.87, dx > 0 ? '\\' : '/'];
    return [helmet > .51 ? .87 : .50 + .15 * Math.cos(y * 15 + side * 4), helmet > .58 ? '%' : null];
  }

  function manta(x, y, time) {
    const banking = -.18 + .17 * Math.sin(time * 1.58);
    const [u, v] = rotate(x, y, banking);
    const w = Math.abs(u);
    const swell = .05 * Math.sin(time * 2.6 + w * 5);
    const bow = -.58 + w ** .87 * .69 + swell;
    const stern = .34 - w * .17 + swell;
    const track = u - Math.sin(v * 7 - time * 2) * .18;
    const tail = Math.abs(track) < .075;
    if (v > .52 && v < .76 && Math.abs(Math.abs(track) - (v - .49) * .64) < .027) return [.47, track > 0 ? '\\' : '/'];
    if (v > .27 && v < .81 && tail) return [.73 - v * .32, v > .66 ? '.' : v > .42 ? ':' : '+'];
    if (v < bow || v > stern || w > 1.11) return null;

    const edge = Math.min(v - bow, stern - v);
    const ribs = Math.sin(v * 28 - w * 16 + time * .7);
    const keel = w < .16 + Math.max(.22 - v, 0) * .095;
    const eyes = w > .14 && w < .34 && Math.abs(v + .22 + w * .14) < .11;
    if (eyes) return [.96, 'o'];
    const stripe = Math.abs(v - (.02 - Math.sin(w * 7) * .17)) < .044;
    if (stripe && !keel) return [w < .57 ? .84 : .72, ':'];
    const counterStripe = v > .02 && Math.abs(v - .13 - Math.cos(w * 6) * .055) < .026 && w > .30;
    if (counterStripe) return [.70, '.'];
    if (edge < .10) return [v < .1 ? .84 : .57, w > .8 ? '-' : x < 0 ? '/' : '\\'];
    return [keel ? .82 - v * .26 : .40 + .23 * Math.abs(ribs), keel ? '#' : null];
  }

  function twins(x, y, time) {
    const drift = .17 * Math.sin(time * 1.64);
    const sway = .06 * Math.cos(time * 1.36);
    const left = ellipse(x + .52 - sway, y + drift, .34, .41);
    const right = ellipse(x - .52 - sway, y - drift, .34, .41);
    const side = left < right ? -1 : 1;
    const localX = x - side * .52 - sway;
    const localY = y - side * drift;
    const body = Math.min(left, right);
    if (body < 1) {
      const gaze = ellipse(localX + side * .09, localY + .065, .135, .12);
      const stripe = Math.cos(localY * 26 + side * time * 1.9);
      if (gaze < 1) return [gaze < .36 ? .98 : .82, gaze < .36 ? '@' : 'o'];
      if (body > .68) return [side > 0 ? .82 : .95, localY < 0 ? '*' : '+'];
      if (Math.abs(localY - .15 - Math.cos(localX * 14) * .08) < .047) return [.78, '~'];
      return [.42 + stripe * .22 + (side > 0 ? .05 : .11), null];
    }
    const bridge = Math.abs(y - (x * drift / .52 + .1 * Math.sin(x * 13 + time * 2.0)));
    if (Math.abs(x) < .48 && bridge < .08) return [.65 + .22 * Math.cos(x * 17 - time * 2.4), '+'];
    const halo = ellipse(localX, localY, .43, .49);
    const phase = Math.atan2(localY, localX);
    if (halo > .92 && halo < 1.13 && Math.sin(phase * 2 + time * 1.3 + side * 1.5) > .18) return [.55, ':'];
    const trail = Math.abs(localX - Math.sin(localY * 9 + time * 1.85) * localY * .30);
    if (trail < .12 && localY > .30 && localY < .62) return [.67 - localY * .31, localY < .43 ? ':' : '.'];
    return null;
  }

  const creatureShapes = [moth, sentinel, manta, twins];

  function creatureFrame(index) {
    const shape = creatureShapes[index];
    const brightness = clamp(activity[index]);
    const sleeping = ['#2d2939', '#413b52', '#544c64', '#686072', '#81768a'];
    const palette = brightness > .04 ? agents[index].colors : sleeping;
    const escaped = {'&': '&amp;', '<': '&lt;', '>': '&gt;'};
    const result = [];
    const sway = Math.sin(modelTimes[index] * 1.74) * .035 * brightness;
    for (let row = 0; row < 19; row++) {
      let run = '', lastTone = -1;
      const commit = () => {
        if (run) result.push(lastTone < 0 ? run : '<span style="color:' + palette[lastTone] + '">' + run + '</span>');
        run = '';
      };
      for (let col = 0; col < 37; col++) {
        const x = (col - 18) * .066;
        const y = (row - 9) * .088;
        const pixel = shape(x, y - sway, modelTimes[index]);
        let tone = -1;
        let glyph = ' ';
        if (pixel) {
          const value = clamp(pixel[0]);
          tone = Math.floor(clamp(value * mix(.75, 1.12, brightness)) * 4);
          glyph = pixel[1] || ramp[Math.floor(value * (ramp.length - 1))];
          if (brightness < .03 && tone < 2) glyph = value > .46 ? ':' : '.';
        } else if (brightness > .1 && hash(row + index * 971, col * 15) > .976) {
          const spark = wrap(modelTimes[index] * .38 + hash(row, col));
          tone = spark < .33 ? 2 : 0;
          glyph = spark < .39 ? '+' : '.';
        }
        if (tone !== lastTone) {
          commit();
          lastTone = tone;
        }
        run += escaped[glyph] || glyph;
      }
      commit();
      result.push('\n');
    }
    return result.join('');
  }

  function resize(scene) {
    const {canvas, context} = scene;
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    if (!width || !height) return;
    const ratio = Math.min(devicePixelRatio, 2);
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
    const cols = Math.max(56, Math.min(235, Math.floor(width / 4.63)));
    const rows = Math.max(37, Math.min(84, Math.floor(height / 6.85)));
    scene.grid = {width, height, cols, rows, glyphs: Array(cols * rows), colors: Array(cols * rows), depths: new Float32Array(cols * rows)};
    const size = Math.min(width / cols * 1.48, height / rows * 1.06);
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.font = '600 ' + size + 'px Menlo, Consolas, monospace';
    context.textAlign = 'center';
    context.textBaseline = 'middle';
    drawScene(scene);
  }

  function put(x, y, glyph, color, depth) {
    const col = Math.round(x / width * (cols - 1));
    const row = Math.round(y / height * (rows - 1));
    if (col < 0 || col >= cols || row < 0 || row >= rows) return;
    const index = row * cols + col;
    if (depth < depths[index]) return;
    depths[index] = depth;
    glyphs[index] = glyph;
    colors[index] = color;
  }

  function diskPoint(r, angle, heightOffset = 0) {
    const front = Math.sin(angle);
    const [x, y] = rotate(Math.cos(angle) * r, front * r * .19 + Math.max(front, 0) * radius * .27 + heightOffset, tilt);
    return [cx + x, cy + y];
  }

  function silhouette(x, y) {
    return Math.hypot((x - cx) * .99, (y - cy) * 1.04) / radius;
  }

  function light(x, y, amount, colors, level, noise) {
    const value = clamp(amount);
    if (value < .04) return;
    const glyph = ramp[Math.floor(clamp(value + noise * .12) * (ramp.length - 1))];
    put(x, y, glyph, colors[Math.floor(value * (colors.length - 1))], level + value * .07);
  }

  function diskColor(angle, r) {
    const i = Math.floor(wrap(angle / tau + r * .0009 + .05) * agents.length);
    const glow = clamp(activity[i]);
    return [glow, glow > .09 ? agents[i].colors : faint];
  }

  function grain(glow) {
    for (let i = 0; i < 215; i++) {
      const x = hash(i, 22) * width;
      const y = (.13 + hash(i, 13) * .72) * height;
      if (silhouette(x, y) < .83) continue;
      const opacity = hash(i, 7) + .09 * Math.sin(i + time * .58);
      if (opacity < .30) continue;
      put(x, y, i % 28 === 0 ? '+' : '.', opacity > .87 && glow > .05 ? '#4b425c' : '#27243a', -2);
    }
  }

  function disk(front, glow) {
    const arcSteps = 343;
    for (let band = 0; band < 43; band++) {
      const fraction = band / 42;
      const r = radius * mix(.83, 2.67, fraction);
      const shear = .44 * time / Math.sqrt(fraction + .42);
      const thermal = .5 + .5 * Math.cos(fraction * 91 + shear);
      for (let step = 0; step < arcSteps; step++) {
        const angle = step / (arcSteps - 1) * Math.PI + (front ? 0 : Math.PI);
        const noise = hash(step, band);
        const strand = Math.sin(fraction * 66 + angle * 9 - shear * 2);
        const filaments = .5 + .5 * Math.sin(angle * 16 + fraction * 26 - shear * 5);
        const energy = 1 - fraction * .83;
        const skip = fraction > .81 ? .66 : .31;
        if (noise < skip + strand * .18) continue;
        const [x, y] = diskPoint(r, angle, radius * fraction * .05 * Math.sin(angle * 5 + time * .27));
        if (silhouette(x, y) < .76 && (!front || y < cy + radius * .30)) continue;
        const [sector, color] = diskColor(angle, r);
        const warmEdge = front && fraction < .29;
        const palette = glow < .03 ? faint : warmEdge && noise > .36 ? warm : color;
        const directional = .57 + .43 * Math.cos(angle - 1.93);
        const value = (.075 + .35 * glow + .16 * sector) * energy * (.41 + filaments * .59)
          + directional * (.13 + .20 * glow) * energy + (warmEdge ? (.15 + .095 * thermal) * glow : 0);
        const edge = strand < .28 ? value : value * .58;
        light(x, y, edge, palette, front ? 3 : .5, noise);
      }
    }
  }

  function lens(glow) {
    // Layered arcs leave the event horizon dark. The nearest disk passes in front.
    for (let band = 0; band < 24; band++) {
      const fraction = band / 23;
      const r = radius * mix(.80, 1.27, fraction);
      for (let index = 0; index < 342; index++) {
        const angle = index / 342 * tau;
        const direction = Math.sin(angle);
        const noise = hash(index, band + 51);
        const stripe = .5 + .5 * Math.sin(angle * 10 + fraction * 12 - time * 1.4);
        const upper = direction < 0;
        if (noise < .20 + fraction * .33 || (!upper && noise < .46)) continue;
        const [dx, dy] = rotate(Math.cos(angle) * r * (1 + fraction * .13),
          direction * r * (upper ? 1.02 : .86) - radius * .075 * fraction, tilt * .38);
        const x = cx + dx, y = cy + dy;
        if (silhouette(x, y) < .76) continue;
        const [sector, color] = diskColor(angle, r);
        const ridge = Math.exp(-((fraction - .19) ** 2) / .017);
        const arcLight = .62 + .38 * Math.cos(angle + .78);
        const amount = (.15 + ridge * (.17 + glow * .33) + stripe * (.04 + glow * .28) + sector * .08) * arcLight;
        const palette = glow < .03 ? faint : fraction < .37 && noise > .32 ? warm : color;
        light(x, y, amount, palette, 2.2, noise);
      }
    }

    // Fine inner arcs have a different sweep than the broad lens above them.
    for (let arc = 0; arc < 3; arc++) {
      for (let index = 0; index <= 300; index++) {
        const progress = index / 300;
        const angle = Math.PI + progress * Math.PI * 1.16;
        const r = radius * (.795 + arc * .047 + .011 * Math.cos(angle * 5 + arc));
        const [dx, dy] = rotate(Math.cos(angle) * r, Math.sin(angle) * r * 1.04, tilt * .4);
        const x = cx + dx, y = cy + dy;
        if (silhouette(x, y) < .76 || hash(index, arc) < .18) continue;
        const flare = (.5 + .5 * Math.cos(progress * 19 - time * 1.14 + arc)) ** 4;
        const energy = glow < .04 ? .19 : .48 + flare * .34 + (2 - arc) * .039;
        light(x, y, energy, glow < .04 ? faint : arc === 2 ? agents[3].colors : warm, 2.65 + flare * .2, hash(index, arc + 8));
      }
    }

    // The thin echo of the disk is stretched above and below the shadow.
    for (let copy = 0; copy < 2; copy++) {
      const side = copy === 0 ? -1 : 1;
      for (let track = 0; track < 5; track++) {
        for (let index = 0; index < 205; index++) {
          const progress = index / 204;
          const angle = .18 + progress * (Math.PI - .36);
          const detail = hash(index + copy * 53, track + 63);
          if (detail < .28 + (track / 4) * .20) continue;
          const stretch = .99 + track * .064;
          const [dx, dy] = rotate(Math.cos(angle) * radius * stretch * 1.23,
            side * Math.sin(angle) * radius * (.94 + track * .061) - radius * .031, tilt * .9);
          const flare = (.5 + .5 * Math.cos(progress * 25 - time * .8 + track * .61)) ** 6;
          const value = .13 + glow * (.19 + flare * .28) * Math.sin(angle) * (1 - track * .075);
          light(cx + dx, cy + dy, value, glow > .04 ? agents[copy + 2].colors : faint, .98 + flare * .06, detail);
        }
      }
    }
  }

  function bezier(a, b, c, d, t) {
    const k = 1 - t;
    return k ** 3 * a + 3 * k ** 2 * t * b + 3 * k * t ** 2 * c + t ** 3 * d;
  }

  function filaments() {
    agents.forEach((agent, index) => {
      const amount = activity[index];
      const side = agent.x < .5 ? -1 : 1;
      const ax = agent.x * width;
      const ay = agent.y * height;
      const count = counts[index];
      const strands = Math.max(2, Math.ceil(amount) + 1);
      for (let lane = 0; lane < strands; lane++) {
        const spread = lane - (strands - 1) / 2;
        const [endX, endY] = diskPoint(radius * (1.78 + lane * .11), agent.diskAngle + spread * .084);
        const drift = Math.sin(time * .57 + index) * 8;
        const phase = wrap(time * (.25 + index * .026) + lane * .23 + index * .11);
        const laneActive = clamp(amount - lane);
        for (let n = 0; n <= 120; n++) {
          const u = n / 120;
          const tremor = Math.sin(u * 15 - time * .76 + lane) * Math.sin(u * Math.PI) * laneActive;
          const x = bezier(ax, ax + side * width * .135, endX + side * radius * .35, endX, u);
          const y = bezier(ay, ay + height * agent.bend + spread * 9 + drift, endY - height * agent.bend * .63 + spread * 7, endY, u) + tremor * 6;
          if (silhouette(x, y) < .76) continue;
          const tail = wrap(phase - u);
          const head = laneActive > .05 && tail < .055;
          const moving = laneActive > .05 && tail < .255;
          const staticGlow = amount > .05 ? .21 : .08;
          const value = moving ? staticGlow + (1 - tail / .27) * laneActive * .75 : staticGlow;
          const mark = head ? '@' : moving ? (n % 7 === 0 ? '+' : ':') : n % 17 === 0 ? '+' : '.';
          if (n % 3 !== 0 && !moving) continue;
          const palette = amount > .05 ? agent.colors : faint;
          put(x, y, mark, palette[Math.floor(clamp(value) * 4)], head ? 4.7 : moving ? 4.1 : -.3 + value);
        }
      }

      if (!count && amount < .05) return;
      for (let lane = 0; lane < Math.ceil(amount); lane++) {
        const progress = wrap(time * (.21 + index * .028) - lane * .37 + index * .24);
        for (let trail = 0; trail < 24; trail++) {
          const p = progress - trail / 132;
          if (p < 0) continue;
          const angle = agent.diskAngle + p * (tau * .89);
          const [x, y] = diskPoint(radius * mix(2.40 - lane * .095, .89, p), angle);
          if (silhouette(x, y) < .76 && (Math.sin(angle) < 0 || y < cy + radius * .30)) continue;
          const intensity = clamp((1 - trail / 29) * clamp(amount - lane));
          put(x, y, trail === 0 ? '@' : trail < 7 ? '*' : ':', agent.colors[Math.floor(intensity * 4)],
            (Math.sin(angle) < 0 ? 1.2 : 4.35) + .1 * intensity);
        }
      }
    });
  }

  function dendrites(glow) {
    const scale = Math.min(width * .29, height * .48);
    const pulse = .5 + .5 * Math.sin(time * 2.2);
    const dormant = ['#242037', '#322a47', '#4b3b64', '#716180', '#9d8caf'];
    const soma = ['#392644', '#603e64', '#9b6891', '#daa4c6', '#ffe4d7'];

    function fiber(point, palette, energy, phase, fine = false) {
      const steps = fine ? 32 : 92;
      for (let i = 0; i <= steps; i++) {
        const u = i / steps;
        const [x, y] = point(u);
        const [ex, ey] = point(u + .012);
        const dx = ex - x, dy = ey - y;
        const edge = Math.abs(dx) > Math.abs(dy) * 2 ? '-' : Math.abs(dy) > Math.abs(dx) * 2 ? '|' : dx * dy > 0 ? '\\' : '/';
        const tail = wrap(phase - u);
        const flash = energy > .025 ? Math.exp(-((tail * 9) ** 2)) * energy : 0;
        const ink = clamp((fine ? .21 : .44) + flash * .57);
        const glyph = flash > .82 ? '@' : flash > .43 ? '*' : fine && i % 4 !== 0 ? '.' : edge;
        if (fine && i % 3 !== 0 && flash < .22) continue;
        put(x, y, glyph, palette[Math.floor(ink * 4)], (fine ? .2 : .8) + flash);
      }
    }

    for (let i = 0; i < 145; i++) {
      const x = hash(i, 61) * width;
      const y = (.14 + hash(i, 43) * .70) * height;
      if (hash(i, 57) > .27) put(x, y, i % 19 === 0 ? ':' : '.', '#2d233b', -1);
    }

    agents.forEach((agent, index) => {
      const side = agent.x < .5 ? -1 : 1;
      const up = agent.y < .5 ? -1 : 1;
      const amount = activity[index];
      const palette = amount > .025 ? agent.colors : dormant;
      const ax = agent.x * width, ay = agent.y * height;
      const phase = wrap(time * (.36 + index * .033) + index * .29);
      const bend = .38 + hash(index, 43) * .30;
      const point = (t) => [
        bezier(ax, ax + side * scale * .15, cx + side * scale * .96, cx + side * scale * .15, t),
        bezier(ay, ay + up * scale * bend, cy + up * scale * .07, cy + up * scale * .11, t),
      ];

      for (let i = 0; i < 9; i++) {
        const at = .18 + i * .075;
        const [startX, startY] = point(at);
        for (const direction of [-1, 1]) {
          const number = hash(i + direction * 12, index * 6);
          const length = scale * (.09 + .24 * number) * (1.1 - at * .49);
          const azimuth = direction * (.60 + number * .88) + (side < 0 ? 0 : Math.PI);
          const dx = Math.cos(azimuth) * length, dy = Math.sin(azimuth) * length;
          const branch = (t) => [startX + dx * t, startY + dy * t + Math.sin(t * Math.PI) * dx * .28];
          fiber(branch, palette, clamp(amount) * .74, wrap(phase * 1.38 - at * .86), true);
          const [sx, sy] = branch(.63);
          const twig = (t) => [sx + (dx - dy * .66) * .56 * t, sy + (dy + dx * .77) * .56 * t];
          fiber(twig, palette, clamp(amount) * .47, wrap(phase * 1.41 - at), true);
        }
      }

      for (let lane = 0; lane < 3; lane++) {
        const stem = (t) => {
          const [x, y] = point(t);
          const width = Math.sin(Math.PI * t) * scale * .018;
          return [x, y + (lane - 1) * width * 2.2];
        };
        const energy = lane === 2 ? 0 : clamp(amount - lane);
        fiber(stem, palette, energy, wrap(phase + lane * .21));
      }
    });

    for (let ring = 0; ring < 31; ring++) {
      const r = ring / 30;
      for (let sample = 0; sample < 154; sample++) {
        const angle = sample / 154 * tau;
        const grain = hash(sample, ring * 3);
        const membrane = .5 + .5 * Math.cos(angle * 7 + r * 9);
        const shell = .62 + .38 * Math.sin(angle * 5 + r * 24 - time * 1.1);
        const envelope = r * (.93 + .14 * Math.sin(angle * 5 + .3));
        if (grain > .28 + membrane * .37) continue;
        const x = cx + Math.cos(angle) * scale * .33 * envelope;
        const y = cy + Math.sin(angle) * scale * .30 * envelope;
        const kernels = Math.exp(-((r - .22) ** 2) * 28) + Math.exp(-((r - .83) ** 2) * 47) * .66;
        const chambers = (.5 + .5 * Math.cos(7 * angle + r * 19 + Math.sin(angle * 5))) ** 5;
        const energy = .17 + glow * (.16 + kernels * (.19 + pulse * .18) + shell * .25 + chambers * .18);
        light(x, y, energy, glow > .05 ? soma : dormant, 2.4, grain);
      }
    }

    for (let lobe = 0; lobe < 13; lobe++) {
      const direction = lobe / 13 * tau + .14 * Math.sin(lobe * 5);
      const curl = .44 + hash(lobe, 53) * .80;
      for (let branch = 0; branch < 3; branch++) {
        const radius = scale * (.32 + hash(lobe, branch) * .18);
        const phase = wrap(time * .35 + lobe * .10 + branch * .24);
        for (let step = 0; step < 39; step++) {
          const progress = step / 38;
          const angle = direction + (branch - 1) * .13 + progress * progress * curl;
          const r = radius * (.58 + progress * .72);
          const x = cx + r * Math.cos(angle), y = cy + r * Math.sin(angle) * .89;
          const wave = clamp(1 - wrap(phase - progress) * 5);
          if (step % 4 !== 0 && wave < .52) continue;
          const light = .12 + glow * (.16 + wave * .39) * (1 - progress * .58);
          put(x, y, wave > .81 && glow > .07 ? '*' : step % 5 === 0 ? ':' : '.',
            (glow > .05 ? soma : dormant)[Math.floor(light * 4)], .59 + wave * .29);
        }
      }
    }

    for (let strand = 0; strand < 4; strand++) {
      for (let segment = 0; segment < 137; segment++) {
        const phase = segment / 137 * tau;
        const sweep = .33 + strand * 1.55 + time * .12;
        const wobble = 1 + .21 * Math.sin(phase * 3 + strand * .8);
        const [dx, dy] = rotate(Math.cos(phase) * scale * .24 * wobble,
          Math.sin(phase) * scale * (.046 + strand * .011), sweep);
        const lead = (.5 + .5 * Math.sin(phase * 2 - time * 2.12 + strand * .71)) ** 5;
        if (segment % 4 === 0 && lead < .34) continue;
        const intensity = .19 + glow * (.32 + .44 * lead);
        light(cx + dx, cy + dy, intensity, glow > .05 ? soma : dormant, 2.75 + lead * .08, hash(segment, strand));
      }
    }
  }

  function circuitBoard(glow) {
    const scale = Math.min(width * .30, height * .51);
    const substrate = ['#20332b', '#38564a', '#597567', '#8ca590', '#bfd6b6'];
    const copper = ['#343b29', '#625538', '#938351', '#c4ae79', '#eddaa3'];
    const chip = ['#27382f', '#4a7056', '#73a77d', '#a6d9a1', '#e5f7bc'];
    const phase = time * .24;
    const iso = (u, v, z = 0) => [cx + (u - v) * scale * .74, cy + (u + v) * scale * .36 - z * scale * .86];

    function trace(points, palette, energy = 0, progress = 0, depth = 1) {
      const lengths = points.slice(1).map(([x, y], i) => Math.hypot(x - points[i][0], y - points[i][1]));
      const total = lengths.reduce((sum, length) => sum + length, 0);
      let walked = 0;
      for (let i = 1; i < points.length; i++) {
        const [sx, sy] = points[i - 1];
        const [ex, ey] = points[i];
        const length = lengths[i - 1];
        const dx = ex - sx, dy = ey - sy;
        const direction = Math.abs(dx) < 1 ? '|' : Math.abs(dy) < 1 ? '-' : dx * dy < 0 ? '/' : '\\';
        const steps = Math.max(2, Math.ceil(length / 3));
        for (let j = 0; j <= steps; j++) {
          const u = j / steps;
          const t = (walked + length * u) / (total || 1);
          const offset = wrap(progress - t);
          const signal = offset < .34 ? (1 - offset / .34) * energy : 0;
          const glyph = signal > .86 ? '@' : signal > .39 ? '+' : j === 0 || j === steps ? '+' : direction;
          put(sx + dx * u, sy + dy * u, glyph, palette[Math.min(4, Math.floor(.76 + signal * 4))], depth + signal);
        }
        walked += length;
      }
    }

    function square(edge, z, ink, depth) {
      trace([iso(-edge, -edge, z), iso(edge, -edge, z), iso(edge, edge, z), iso(-edge, edge, z), iso(-edge, -edge, z)], ink, 0, 0, depth);
    }

    for (let i = 0; i < 160; i++) {
      const x = hash(i, 24) * width;
      const y = (.14 + hash(i, 94) * .72) * height;
      if (hash(i, 78) > .39) put(x, y, '.', '#233a31', -2);
    }

    for (let i = 0; i < 5; i++) square(1.02 + i * .086, -.13 - i * .019, substrate, -.8 - i * .04);

    for (let index = 0; index < 28; index++) {
      const group = index % 4;
      const side = group < 2 ? -1 : 1;
      const along = mix(-.83, .83, Math.floor(index / 4) / 6);
      const gap = side * (.88 + hash(index, 71) * .21);
      const cell = group % 2 === 0 ? (u, v) => iso(along + u, gap + v, -.09) : (u, v) => iso(gap + u, along + v, -.09);
      trace([cell(-.092, -.034), cell(.092, -.034), cell(.092, .034), cell(-.092, .034), cell(-.092, -.034)], substrate, 0, 0, -.2);
      const [x, y] = cell(0, 0);
      put(x, y, index % 4 === 3 ? '=' : 'o', copper[index % 3 === 0 ? 2 : 1], .05);
    }

    agents.forEach((agent, index) => {
      const side = agent.x < .5 ? -1 : 1;
      const up = agent.y < .5 ? -1 : 1;
      const amount = activity[index];
      const colors = amount > .025 ? agent.colors : substrate;
      const ax = agent.x * width, ay = agent.y * height;

      for (let pin = 0; pin < 8; pin++) {
        const shift = -.53 + pin * .15;
        const normal = (extend, z) => index === 0 ? iso(-extend, shift, z) : index === 1 ? iso(shift, -extend, z) : index === 2 ? iso(shift, extend, z) : iso(extend, shift, z);
        const [x, y] = normal(.90, .0);
        const elbow = pin * scale * .044;
        const approach = ax - side * (scale * .26 + elbow);
        const along = ay + up * (scale * .12 + elbow);
        const lane = clamp(amount - pin);
        const route = [
          [ax + side * scale * .13, ay + up * (pin - 3.5) * scale * .024],
          [ax + side * scale * .13, along], [approach, along], [approach, y], [x, y], normal(.69, .12), normal(.64, .19),
        ];
        trace(route, pin < 2 ? colors : substrate, lane, wrap(phase + index * .22 + pin * .17), .4);
        put(x, y, 'o', lane > .05 ? colors[2] : substrate[1], 1.6);
      }
    });

    for (let depth = 0; depth < 9; depth++) {
      const z = depth * .026;
      const e = .67 - depth * .004;
      square(e, z, depth % 3 === 0 ? copper : substrate, 2.3 + z);
      for (let i = 0; i < 51; i++) {
        const q = mix(-e, e, i / 50);
        const [x1, y1] = iso(e, q, z);
        const [x2, y2] = iso(q, e, z);
        const mark = depth % 3 === 0 ? '=' : i % 4 === 0 ? ':' : '.';
        put(x1, y1, mark, copper[depth % 3 === 0 ? 2 : 1], 3.2 + z);
        put(x2, y2, mark, substrate[depth % 3 === 0 ? 3 : 1], 3.2 + z);
      }
    }

    for (let rail = 0; rail < 4; rail++) {
      const side = rail < 2 ? -1 : 1;
      for (let pin = 0; pin < 13; pin++) {
        const row = -.52 + pin * .087;
        const socket = (along, z) => rail % 2 === 0 ? iso(side * along, row, z) : iso(row, side * along, z);
        const intensity = clamp(activity[rail]) * (.45 + .40 * Math.sin(time * 2.35 + pin * .51));
        trace([socket(.62, .225), socket(.705, .19), socket(.726, .085), socket(.80, .048)],
          copper, intensity, wrap(phase + pin * .083), 4.35);
        const [x, y] = socket(.793, .051);
        put(x, y, '+', copper[Math.floor(1 + intensity * 3)], 4.5);
      }
    }

    for (let row = 0; row <= 49; row++) {
      for (let col = 0; col <= 49; col++) {
        const u = mix(-.61, .61, row / 49), v = mix(-.61, .61, col / 49);
        const inside = Math.max(Math.abs(u), Math.abs(v));
        const buried = inside > .40;
        const [x, y] = iso(u, v, buried ? .23 : .29);
        const grain = hash(col, row);
        if (inside < .34 && grain < .24) continue;
        const scan = .5 + .5 * Math.cos((u - v) * 10 - time * 2.2);
        const ripple = .5 + .5 * Math.cos(Math.hypot(u, v) * 24 - time * 3.3);
        const etched = row % 5 === 0 || col % 7 === 0;
        const value = buried ? .18 + ripple * .13 + glow * scan * .29 : .32 + glow * (.20 * ripple + .35 * scan + (etched ? .11 : 0));
        light(x, y, value, buried ? substrate : chip, buried ? 3.6 : 4.2, grain);
      }
    }
    square(.41, .30, copper.map((color, i) => copper[Math.min(4, i + 2)]), 4.5);
    square(.34, .31, chip.map((color, i) => chip[Math.min(4, i + (glow > .1 ? 2 : 1))]), 4.6);

    for (let index = 0; index < 9; index++) {
      const offset = (index - 4) * .067;
      const pulse = wrap(time * .31 + index * .15);
      const power = .20 + glow * .51;
      trace([iso(-.275, offset, .314), iso(-.14, offset, .314), iso(-.07, offset + .015, .314), iso(.01, offset + .015, .314)],
        chip, power * glow, pulse, 4.8);
      trace([iso(.275, -offset, .314), iso(.14, -offset, .314), iso(.07, -offset - .015, .314), iso(.015, -offset - .015, .314)],
        copper, power * glow * .87, wrap(pulse + .44), 4.8);
      const [x, y] = iso(.004, offset + .015, .318);
      const surge = glow * (.5 + .5 * Math.sin(time * 2.25 + index * .59));
      put(x, y, surge > .72 ? '*' : 'o', chip[Math.floor(1 + surge * 3)], 5);
    }
  }

  function drawScene(scene) {
    if (!scene.grid) return;
    ({width, height, cols, rows, glyphs, colors, depths} = scene.grid);
    cx = width * .50;
    cy = height * .50;
    radius = Math.min(width * .157, height * .216);
    glyphs.fill('');
    depths.fill(-Infinity);
    const glow = clamp(activity.reduce((sum, value) => sum + value, 0) / 4.4);
    switch (scene.element.dataset.kind) {
      case 'dendrite': dendrites(glow); break;
      case 'board': circuitBoard(glow); break;
      case 'blackhole':
        grain(glow);
        disk(false, glow);
        lens(glow);
        disk(true, glow);
        filaments();
        break;
    }
    const {context} = scene;
    context.clearRect(0, 0, width, height);
    for (let i = 0; i < glyphs.length; i++) {
      if (!glyphs[i]) continue;
      context.fillStyle = colors[i];
      context.fillText(glyphs[i], (i % cols + .5) * width / cols, (Math.floor(i / cols) + .5) * height / rows);
    }
    scene.nodes.forEach(({avatar}, index) => {
      if (avatar.innerHTML !== modelFrames[index]) avatar.innerHTML = modelFrames[index];
    });
  }

  function draw() {
    modelFrames = agents.map((_, index) => creatureFrame(index));
    drawScene(scene);
  }

  function isChanging() {
    return counts.some(Boolean) || activity.some(value => value > .01);
  }

  function schedule() {
    if (!paused && !frameID && isChanging()) frameID = requestAnimationFrame(animate);
  }

  function animate(now) {
    frameID = 0;
    if (paused) return;
    const elapsed = now - previousFrame;
    if (elapsed >= 52) {
      const step = Math.min(elapsed / 1000, .09);
      time += step;
      for (let i = 0; i < activity.length; i++) {
        const next = mix(activity[i], counts[i], 1 - Math.exp(-step * 4.1));
        activity[i] = Math.abs(next - counts[i]) < .02 ? counts[i] : next;
        modelTimes[i] += step * clamp(activity[i]);
      }
      draw();
      previousFrame = now;
    }
    schedule();
  }


  let configured = false;
  window.setIdleScreen = ({kind, counts: next, reduceMotion, accent, defaultAccent, closed, zero, totalLabel, countLabels}) => {
    const first = !configured;
    configured = true;
    sceneElement.dataset.kind = kind;
    setIdlePalette(sceneElement, accent, defaultAccent);
    counts = next;
    paused = reduceMotion;
    if (paused || first) counts.forEach((count, i) => { activity[i] = count; });
    if (paused) previousFrame = 0;

    const total = counts.reduce((sum, count) => sum + count, 0);
    sceneElement.querySelector('.summary').textContent = total === 0 ? zero : totalLabel;
    nodes.forEach(({node, status}, i) => {
      const count = counts[i];
      node.dataset.count = String(count);
      const marker = document.createElement('span');
      marker.className = 'signal';
      marker.textContent = count ? '[+]' : '[.]';
      status.replaceChildren(marker, ' ' + (count ? countLabels[i] : closed));
    });
    if (first) resize(scene);
    draw();
    schedule();
  };

  new ResizeObserver(() => {
    if (configured) resize(scene);
  }).observe(canvas);
