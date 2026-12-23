// Sample a folded sheet on a character grid. No animation loop while idle.
(() => {
  const hero = document.querySelector(".intro");
  const canvas = hero.querySelector("canvas");
  const ctx = canvas.getContext("2d");
  if (!ctx) return;

  const motion = matchMedia("(prefers-reduced-motion: no-preference) and (hover: hover)");
  const glyphs = "   .::-=+*!x#%@M";
  let pointer;
  let frame;
  let textBottom;

  function draw() {
    frame = null;
    const w = canvas.clientWidth;
    const h = canvas.clientHeight;
    const compact = w <= 840;
    const scale = Math.min(devicePixelRatio, 2);
    if (canvas.width !== w * scale || canvas.height !== h * scale) {
      canvas.width = w * scale;
      canvas.height = h * scale;
      ctx.setTransform(scale, 0, 0, scale, 0, 0);
    }
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = "#232320";
    ctx.font = "10px Menlo, monospace";

    for (let x = 0; x < w; x += 6) {
      const side = x < w / 2 ? 1 : -1;
      const edge = Math.min(x, w - x);
      const t = edge / (w * .5);
      const bend = Math.sin(t * 9 + side * .5);
      const crest = h * (compact ? .61 + t * .36 : .27 + Math.sin(t * 2.45) * .62 - bend * .115);
      for (let y = 0; y < h; y += 10) {
        const distance = pointer ? Math.hypot(x - pointer.x, y - pointer.y) : Infinity;
        const offset = 36 * Math.exp(-distance / 90);
        const v = (y - crest + offset) / (compact ? 90 : 156);
        const fold = Math.sin(11 * t - 2.5 * v + side);
        const density = Math.exp(-2.1 * (v + .36 * fold) ** 2);
        const ripple = .63 + .37 * Math.cos(15 * v + 4 * bend + 3 * fold);
        const symbol = glyphs[Math.floor((glyphs.length - 1) * density * ripple)];
        if (symbol === " ") continue;
        const dx = (x - w / 2) / Math.min(325, w * .52);
        const dy = (y - h * .35) / (h * .38);
        const fade = (Math.hypot(dx, dy) - 1) * 2.6;
        const clearance = w <= 560 ? (y - textBottom) / 32 : fade;
        if (clearance <= 0) continue;
        ctx.globalAlpha = Math.min(.86, clearance, (h - y) / 100);
        ctx.fillText(symbol, x, y);
      }
    }
  }

  function schedule() {
    if (!frame) frame = requestAnimationFrame(draw);
  }

  hero.addEventListener("pointermove", event => {
    if (!motion.matches) return;
    const rect = canvas.getBoundingClientRect();
    pointer = { x: event.clientX - rect.left, y: event.clientY - rect.top };
    schedule();
  });
  hero.addEventListener("pointerleave", () => { pointer = null; schedule(); });
  new ResizeObserver(() => {
    textBottom = hero.querySelector("small").getBoundingClientRect().bottom - hero.getBoundingClientRect().top;
    schedule();
  }).observe(canvas);
})();
