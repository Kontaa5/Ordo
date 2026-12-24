// $inline$ and $$display$$ math via KaTeX (as in Obsidian).

import katex from 'katex';
import type { MarkdownIt } from 'markdown-it';
import { own } from './trust';
import type { StateInline, StateBlock } from 'markdown-it';

function esc(s: string) { return s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!)); }

/** Opening line of a $$ block: "$$", or "$$ %left" / "$$ %right" (a TeX comment, so Obsidian ignores it).
 *  Returns the alignment ('' = centred) or null when the line opens no formula. */
export function mathOpenAlign(line: string): '' | 'left' | 'right' | null {
  const m = /^\s*\$\$\s*(?:%\s*([a-zA-Z]+)\s*)?$/.exec(line);
  if (!m) return null;
  const a = (m[1] ?? '').toLowerCase();
  return a === 'left' || a === 'links' ? 'left' : a === 'right' || a === 'rechts' ? 'right' : '';
}

/** Several lines with \\ but no environment: KaTeX stacks them without spacing, so tall parts (fractions)
 *  overlap. As "gathered" (centred) or "aligned" (left/right) every line gets its full height plus a bit of air. */
export function texForDisplay(tex: string, align = ''): string {
  if (!/\\\\/.test(tex) || /\\begin\s*\{/.test(tex)) return tex;
  const body = tex.replace(/(?:\s*\\\\\s*)+$/, '');   // a trailing \\ would add an empty line
  const parts = body.split(/(\\\\(?:\s*\[[^\]]*\])?)/);   // rows and the \\ between them
  const out = parts.map((p, i) => i % 2
    ? (p.includes('[') ? p : '\\\\[0.8em]')                      // a given spacing stays
    : align === 'left' ? '&' + p : align === 'right' ? p + '&' : p);
  const env = align === 'left' || align === 'right' ? 'aligned' : 'gathered';
  return `\\begin{${env}}` + out.join('') + `\n\\end{${env}}`;   // \n: a % comment in the last line must not hide the end
}

export function renderMath(tex: string, display: boolean, align = ''): string {
  let html: string, body = tex;
  if (display && !align) {   // "%left" / "%right" may also be the first line inside the $$ block
    const m = /^\s*%\s*(left|links|right|rechts)\s*(?:\n|$)/i.exec(tex);
    if (m) { align = /^l/i.test(m[1]) ? 'left' : 'right'; body = tex.slice(m[0].length); }
  }
  // decimal comma as in Austria: 0,3 without the space LaTeX puts after a comma (only between two digits; the note keeps its text)
  const decimal = (t: string) => t.replace(/(\d),(?=\d)/g, '$1{,}');
  try { html = katex.renderToString(display ? texForDisplay(decimal(body), align) : decimal(tex), { displayMode: display, throwOnError: false, output: 'html', strict: 'ignore' }); }
  catch { html = `<code>${esc(body)}</code>`; }
  // primes (f') and | look broken in the sans-serif formula font: these few glyphs stay in KaTeX's own font
  html = html.replace(/[\u2032-\u2037\u2223-\u2225]/g, c => `<span class="ordo-kmain">${c}</span>`);
  return display
    ? `<div class="math math-block${align === 'left' || align === 'right' ? ' math-' + align : ''}" data-tex="${esc(tex)}" data-display="1">${html}</div>`
    : `<span class="math math-inline" data-tex="${esc(tex)}">${html}</span>`;
}

function inlineMath(state: StateInline, silent: boolean) {
  const src = state.src, start = state.pos;
  if (src[start] !== '$' || src[start - 1] === '\\') return false;
  if (src[start + 1] === '$') {
    const end = src.indexOf('$$', start + 2);
    if (end < 0 || end === start + 2) return false;
    if (!silent) state.push('html_inline', '', 0).content = own(renderMath(src.slice(start + 2, end), true));
    state.pos = end + 2;
    return true;
  }
  if (/\s/.test(src[start + 1] ?? ' ')) return false;
  let end = start + 1;
  while ((end = src.indexOf('$', end)) >= 0) {
    if (src[end - 1] !== '\\' && !/\s/.test(src[end - 1]) && !/\d/.test(src[end + 1] ?? '')) break;
    end++;
  }
  if (end < 0 || end === start + 1) return false;
  if (!silent) state.push('html_inline', '', 0).content = own(renderMath(src.slice(start + 1, end), false));
  state.pos = end + 1;
  return true;
}

function blockMath(state: StateBlock, startLine: number, endLine: number, silent: boolean) {
  let pos = state.bMarks[startLine] + state.tShift[startLine];
  let max = state.eMarks[startLine];
  if (state.src.slice(pos, pos + 2) !== '$$') return false;
  let first = state.src.slice(pos + 2, max);
  const align = mathOpenAlign(state.src.slice(pos, max)) ?? '';   // "$$ %left"
  if (align) first = '';
  let tex = '';
  let line = startLine;
  if (first.trim().endsWith('$$') && first.trim().length > 2) {
    tex = first.trim().slice(0, -2);
  } else {
    const lines = [first];
    let found = false;
    while (++line < endLine) {
      pos = state.bMarks[line] + state.tShift[line];
      max = state.eMarks[line];
      const t = state.src.slice(pos, max);
      if (t.trim().endsWith('$$')) { lines.push(t.trim().slice(0, -2)); found = true; break; }
      lines.push(state.src.slice(state.bMarks[line], max));
    }
    if (!found) return false;
    tex = lines.join('\n');
  }
  if (silent) return true;
  const tok = state.push('html_block', '', 0);
  tok.content = own(renderMath(tex.trim(), true, align).replace('<div ', `<div data-line="${startLine}" `)) + '\n';
  tok.map = [startLine, line + 1];
  state.line = line + 1;
  return true;
}

export function mathPlugin(md: MarkdownIt) {
  md.inline.ruler.after('escape', 'math_inline', inlineMath);
  md.block.ruler.before('fence', 'math_block', blockMath, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });
}
