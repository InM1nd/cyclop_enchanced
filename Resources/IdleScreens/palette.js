function setIdlePalette(element, accent, defaultAccent) {
  function hsv(hex) {
    const [red, green, blue] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255);
    const high = Math.max(red, green, blue);
    const span = high - Math.min(red, green, blue);
    if (!span) return [0, 0, high];
    const sector = high === red ? (green - blue) / span
      : high === green ? 2 + (blue - red) / span : 4 + (red - green) / span;
    return [sector * 60, span / high, high];
  }

  if (accent === defaultAccent || !/^#[0-9a-f]{6}$/i.test(accent)) {
    element.style.filter = '';
    return;
  }
  const [hue, saturation, brightness] = hsv(accent);
  const [baseHue, baseSaturation, baseBrightness] = hsv(defaultAccent);
  element.style.filter = 'hue-rotate(' + (hue - baseHue) + 'deg) saturate('
    + Math.min(2.2, saturation / Math.max(.18, baseSaturation)) + ') brightness('
    + Math.max(.16, brightness / baseBrightness) + ')';
}
