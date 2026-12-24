// ```functionplot blocks (same format as the Obsidian plugin "Functionplot"):
//   ---
//   title: …   xLabel: …   yLabel: …   bounds: [minX, maxX, minY, maxY]   grid: true
//   ---
//   f(x)=x^2
// Drawn as a small, plain SVG. Formulas are parsed by our own parser into closures –
// never eval / new Function – and every text in the SVG is escaped.

type Fn = (x: number) => number;
interface Plot { title: string; xLabel: string; yLabel: string; bounds: [number, number, number, number]; grid: boolean; fns: { name: string; f: Fn }[]; errors: string[] }

function esc(s: string) { return s.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!)); }

// ---------- formula parser ----------

const FUNCS: Record<string, (...a: number[]) => number> = {
  sin: Math.sin, cos: Math.cos, tan: Math.tan, asin: Math.asin, acos: Math.acos, atan: Math.atan,
  sinh: Math.sinh, cosh: Math.cosh, tanh: Math.tanh,
  sqrt: Math.sqrt, cbrt: Math.cbrt, abs: Math.abs, exp: Math.exp, floor: Math.floor, ceil: Math.ceil, round: Math.round, sign: Math.sign,
  log: Math.log, ln: Math.log, lg: Math.log10, log10: Math.log10, log2: Math.log2,
  cot: (x: number) => 1 / Math.tan(x), sec: (x: number) => 1 / Math.cos(x), csc: (x: number) => 1 / Math.sin(x),
  min: Math.min, max: Math.max, pow: Math.pow, nthRoot: (x: number, n: number) => x < 0 && n % 2 === 1 ? -Math.pow(-x, 1 / n) : Math.pow(x, 1 / n),
};
const CONSTS: Record<string, number> = { pi: Math.PI, PI: Math.PI, e: Math.E, E: Math.E };

/** Parses "x^2 + 2x - sin(x)/3" into a function of x. Throws a readable message on errors. */
export function parseExpr(src: string, variable = 'x'): Fn {
  const toks = src.match(/\d*\.?\d+(?:[eE][-+]?\d+)?|[a-zA-Z_][a-zA-Z_0-9]*|\*\*|[-+*/^(),!]|\S/g) ?? [];
  let i = 0;
  const peek = () => toks[i], next = () => toks[i++];
  const expect = (t: string) => { if (next() !== t) throw new Error(`„${t}“ fehlt`); };
  const isAtomStart = (t?: string) => t != null && (t === '(' || /^[\d.a-zA-Z_]/.test(t));

  // sum := term (('+'|'-') term)*
  function sum(): Fn {
    let a = term();
    while (peek() === '+' || peek() === '-') {
      const op = next(), l = a, r = term();
      a = op === '+' ? x => l(x) + r(x) : x => l(x) - r(x);
    }
    return a;
  }
  // term := unary (('*'|'/'|implicit) unary)*   – "2x", "3(x+1)", "x sin(x)"
  function term(): Fn {
    let a = unary();
    for (;;) {
      const t = peek();
      if (t === '*' || t === '/') {
        next();
        const l = a, r = unary();
        a = t === '*' ? x => l(x) * r(x) : x => l(x) / r(x);
      } else if (isAtomStart(t)) {
        const l = a, r = power();
        a = x => l(x) * r(x);
      } else return a;
    }
  }
  function unary(): Fn {
    if (peek() === '-') { next(); const a = unary(); return x => -a(x); }
    if (peek() === '+') { next(); return unary(); }
    return power();
  }
  // power := postfix ('^' unary)?   – right-associative, -x^2 = -(x^2)
  function power(): Fn {
    const b = postfix();
    if (peek() === '^' || peek() === '**') {
      next();
      const e = unary();
      return x => Math.pow(b(x), e(x));
    }
    return b;
  }
  function postfix(): Fn {
    let a = atom();
    while (peek() === '!') { next(); const l = a; a = x => gamma(l(x) + 1); }
    return a;
  }
  function atom(): Fn {
    const t = next();
    if (t == null) throw new Error('Formel endet zu früh');
    if (t === '(') { const a = sum(); expect(')'); return a; }
    if (/^[\d.]/.test(t)) { const v = parseFloat(t); if (!isFinite(v)) throw new Error(`„${t}“ ist keine Zahl`); return () => v; }
    if (/^[a-zA-Z_]/.test(t)) {
      if (t === variable) return x => x;
      if (Object.prototype.hasOwnProperty.call(CONSTS, t)) { const v = CONSTS[t]; return () => v; }
      if (Object.prototype.hasOwnProperty.call(FUNCS, t)) {
        const f = FUNCS[t];
        if (peek() !== '(') { const a = power(); return x => f(a(x)); }   // "sin x"
        next();
        const args = [sum()];
        while (peek() === ',') { next(); args.push(sum()); }
        expect(')');
        return args.length === 1 ? (a => x => f(a(x)))(args[0]) : x => f(...args.map(a => a(x)));
      }
      throw new Error(`„${t}“ kenne ich nicht`);
    }
    throw new Error(`„${t}“ an dieser Stelle verstehe ich nicht`);
  }

  if (!toks.length) throw new Error('leere Formel');
  const f = sum();
  if (i < toks.length) throw new Error(`„${toks[i]}“ an dieser Stelle verstehe ich nicht`);
  return f;
}

function gamma(z: number): number {   // for n! (Lanczos)
  if (z < 0.5) return Math.PI / (Math.sin(Math.PI * z) * gamma(1 - z));
  const g = 7, c = [0.99999999999980993, 676.5203681218851, -1259.1392167224028, 771.32342877765313, -176.61502916214059, 12.507343278686905, -0.13857109526572012, 9.9843695780195716e-6, 1.5056327351493116e-7];
  z -= 1;
  let a = c[0];
  const t = z + g + 0.5;
  for (let i = 1; i < g + 2; i++) a += c[i] / (z + i);
  return Math.sqrt(2 * Math.PI) * Math.pow(t, z + 0.5) * Math.exp(-t) * a;
}

// ---------- block format ----------

const MAX_FNS = 20;

export function parsePlot(src: string): Plot {
  const p: Plot = { title: '', xLabel: '', yLabel: '', bounds: [-10, 10, -10, 10], grid: false, fns: [], errors: [] };
  let lines = src.split('\n');
  if (lines[0]?.trim() === '---') {
    const end = lines.findIndex((l, i) => i > 0 && l.trim() === '---');
    if (end > 0) {
      for (const l of lines.slice(1, end)) {
        const m = /^\s*([A-Za-z]+)\s*:\s*(.*?)\s*$/.exec(l);
        if (!m) continue;
        const key = m[1].toLowerCase(), val = m[2].replace(/^["']|["']$/g, '');
        if (key === 'title') p.title = val;
        else if (key === 'xlabel') p.xLabel = val;
        else if (key === 'ylabel') p.yLabel = val;
        else if (key === 'grid') p.grid = /^(true|1|yes|ja)$/i.test(val);
        else if (key === 'bounds') {
          const n = val.replace(/[[\]]/g, '').split(',').map(v => { try { return parseExpr(v)(0); } catch { return NaN; } });
          // far out numbers with a tiny range (1e16 … 1e16+4) can't be counted through any more
          const wide = (a: number, b: number) => b - a > 1e-6 * Math.max(Math.abs(a), Math.abs(b)) && b - a > 1e-12 && b - a < 1e15;
          if (n.length === 4 && n.every(isFinite) && wide(n[0], n[1]) && wide(n[2], n[3])) p.bounds = n as Plot['bounds'];
          else p.errors.push('bounds: [min x, max x, min y, max y]');
        }
      }
      lines = lines.slice(end + 1);
    }
  }
  for (const raw of lines) {
    const l = raw.trim();
    if (!l || l.startsWith('%') || l.startsWith('//')) continue;
    const m = /^([A-Za-z_][A-Za-z_0-9]*'*)\s*\(\s*([A-Za-z_])\s*\)\s*=(.*)$/.exec(l) ?? /^(y)\s*=(.*)$/.exec(l);
    if (p.fns.length >= MAX_FNS) { p.errors.push(`Höchstens ${MAX_FNS} Funktionen`); break; }
    if (p.errors.length >= 20) break;
    if (l.length > 500) { p.errors.push(l.slice(0, 40) + ' …: zu lang'); continue; }
    const name = m ? m[1] : '', v = m && m.length === 4 ? m[2] : 'x', expr = m ? m[m.length - 1] : l;
    try { p.fns.push({ name, f: parseExpr(expr, v) }); }
    catch (e) { p.errors.push(`${l}: ${(e as Error).message}`); }
  }
  return p;
}

// ---------- drawing ----------

const W = 600, H = 400, PAD = 6;

/** 1, 2, 5 × 10^n: about `target` steps over `range`. */
function niceStep(range: number, target: number) {
  const raw = range / target, mag = Math.pow(10, Math.floor(Math.log10(raw))), n = raw / mag;
  return (n < 1.5 ? 1 : n < 3.5 ? 2 : n < 7.5 ? 5 : 10) * mag;
}
const fmt = (v: number, step: number) => {
  const d = Math.max(0, -Math.floor(Math.log10(step) + 1e-9));
  return (Math.abs(v) < step / 1e6 ? 0 : v).toFixed(d).replace('-', '−');
};
/** Multiples of `step` from a to b – counted with whole numbers and limited, so it always ends. */
function ticks(a: number, b: number, step: number): number[] {
  const first = Math.ceil(a / step), out: number[] = [];
  for (let i = 0; i < 60 && (first + i) * step <= b + step * 1e-6; i++) out.push((first + i) * step);
  return out;
}
const r1 = (v: number) => Math.round(v * 10) / 10;

export function renderPlot(src: string): string {
  const p = parsePlot(src);
  const [x0, x1, y0, y1] = p.bounds;
  const sx = (x: number) => PAD + (x - x0) / (x1 - x0) * (W - 2 * PAD);
  const sy = (y: number) => H - PAD - (y - y0) / (y1 - y0) * (H - 2 * PAD);
  const out: string[] = [];
  const xs = niceStep(x1 - x0, 10), ys = niceStep(y1 - y0, 8);
  const ax = Math.min(Math.max(sy(0), PAD), H - PAD), ay = Math.min(Math.max(sx(0), PAD), W - PAD);   // axes stay at the edge when 0 is outside

  if (p.grid) {
    const g: string[] = [];
    for (const v of ticks(x0, x1, xs)) if (sx(v) > PAD + 2 && sx(v) < W - PAD - 2) g.push(`M${r1(sx(v))} ${PAD}V${H - PAD}`);   // none on the edge: no frame
    for (const v of ticks(y0, y1, ys)) if (sy(v) > PAD + 2 && sy(v) < H - PAD - 2) g.push(`M${PAD} ${r1(sy(v))}H${W - PAD}`);
    out.push(`<path class="ordo-plot-grid" d="${g.join('')}"/>`);
  }
  out.push(`<path class="ordo-plot-axis" d="M${PAD} ${r1(ax)}H${W - PAD}M${r1(ay)} ${PAD}V${H - PAD}"/>`);

  // tick labels: small, quiet, next to the axes; the 0 only once
  const labels: string[] = [];
  const below = ax < H - 24;
  for (const v of ticks(x0, x1, xs)) {
    const x = sx(v);
    if (Math.abs(v) < xs / 2 || x < 14 || x > W - 14) continue;
    labels.push(`<text x="${r1(x)}" y="${r1(below ? ax + 15 : ax - 6)}" text-anchor="middle">${fmt(v, xs)}</text>`);
    if (!p.grid) out.push(`<path class="ordo-plot-tick" d="M${r1(x)} ${r1(ax - 3)}v6"/>`);
  }
  const left = ay > 30;
  for (const v of ticks(y0, y1, ys)) {
    const y = sy(v);
    if (Math.abs(v) < ys / 2 || y < 10 || y > H - 10) continue;
    labels.push(`<text x="${r1(left ? ay - 6 : ay + 6)}" y="${r1(y + 4)}" text-anchor="${left ? 'end' : 'start'}">${fmt(v, ys)}</text>`);
    if (!p.grid) out.push(`<path class="ordo-plot-tick" d="M${r1(ay - 3)} ${r1(y)}h6"/>`);
  }
  if (sx(0) >= PAD && sx(0) <= W - PAD && sy(0) >= PAD && sy(0) <= H - PAD) labels.push(`<text x="${r1(sx(0) - 6)}" y="${r1(sy(0) + 15)}" text-anchor="end">0</text>`);
  if (p.xLabel) labels.push(`<text class="ordo-plot-name" x="${W - PAD}" y="${r1(below ? ax - 8 : ax + 18)}" text-anchor="end">${esc(p.xLabel)}</text>`);
  if (p.yLabel) labels.push(`<text class="ordo-plot-name" x="${r1(left ? ay + 8 : ay - 8)}" y="${PAD + 12}" text-anchor="${left ? 'start' : 'end'}">${esc(p.yLabel)}</text>`);

  // curves: sampled densely, broken at gaps and poles (1/x, tan x)
  const N = 800, span = y1 - y0, placed: [number, number][] = [];
  p.fns.forEach((fn, k) => {
    let d = '', prev: number | null = null, last: [number, number] | null = null;
    for (let i = 0; i <= N; i++) {
      const x = x0 + (x1 - x0) * i / N;
      let y: number;
      try { y = fn.f(x); } catch { y = NaN; }
      if (!isFinite(y)) { prev = null; continue; }
      const jump = prev != null && Math.abs(y - prev) > span * 2 && ((y > y1 && prev < y0) || (y < y0 && prev > y1));
      const cy = Math.min(Math.max(y, y0 - span), y1 + span);   // far outside the view: clamp, the SVG edge cuts it off
      d += (prev == null || jump ? 'M' : 'L') + r1(sx(x)) + ' ' + r1(sy(cy));
      if (y >= y0 && y <= y1) last = [sx(x), sy(y)];
      prev = y;
    }
    if (!d) return;
    out.push(`<path class="ordo-plot-curve ordo-plot-c${k % 6}" d="${d}"/>`);
    if (fn.name && last) {
      const lx = last[0];
      let ly = last[1];
      for (let i = 0; i < MAX_FNS && placed.some(([px, py]) => Math.abs(px - lx) < 24 && Math.abs(py - ly) < 16); i++) ly += 16;   // names must not sit on each other
      placed.push([lx, ly]);
      out.push(`<text class="ordo-plot-fname ordo-plot-c${k % 6}" x="${r1(Math.min(lx + 6, W - PAD - 2))}" y="${r1(Math.min(Math.max(ly - 6, 14), H - 8))}" text-anchor="${lx > W - 40 ? 'end' : 'start'}">${esc(fn.name)}</text>`);
    }
  });

  out.push(`<g class="ordo-plot-labels">${labels.join('')}</g>`);   // numbers on top of the curves, readable thanks to the halo

  const title = p.title ? `<div class="ordo-plot-title">${esc(p.title)}</div>` : '';
  const errors = p.errors.length ? `<div class="ordo-plot-error">${p.errors.map(esc).join('<br>')}</div>` : '';
  return `<div class="ordo-plot">${title}<svg viewBox="0 0 ${W} ${H}" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${esc(p.title || 'Funktionsgraph')}">`
    + out.join('') + `</svg>${errors}</div>`;
}
