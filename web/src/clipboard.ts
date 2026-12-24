// Smart paste & copy: keep Markdown exactly as copied, turn rich text from web
// pages into clean Markdown (code blocks with language), never touch code.

import TurndownService from 'turndown';
// @ts-ignore – no types shipped
import { gfm } from 'turndown-plugin-gfm';
import { syntaxTree } from '@codemirror/language';
import type { EditorState } from '@codemirror/state';

const td = new TurndownService({
  headingStyle: 'atx',
  codeBlockStyle: 'fenced',
  bulletListMarker: '-',
  emDelimiter: '*',
  strongDelimiter: '**',
  hr: '---',
});
td.use(gfm);

function langOf(el: Element | null): string {
  for (let n: Element | null = el; n; n = n.parentElement) {
    const cls = n.getAttribute?.('class') ?? '';
    const m = /(?:^|\s)(?:language|lang|highlight-source|hljs-language)-([\w+#-]+)/.exec(cls)
      ?? /(?:^|\s)hljs\s+([\w+#-]+)/.exec(cls);
    if (m) return m[1];
    const data = n.getAttribute?.('data-language') ?? n.getAttribute?.('data-lang');
    if (data) return data;
    if (n.tagName === 'PRE') break;
  }
  return '';
}

const BLOCK_TAGS = new Set(['DIV', 'P', 'LI', 'TR', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6']);

/** Text of a code block with its line breaks: code viewers (Expressive Code, GitHub, Shiki …)
 *  often put each line into its own <div> or end it with <br> instead of a newline character. */
export function codeText(el: Node): string {
  let out = '';
  const walk = (n: Node) => {
    if (n.nodeType === Node.TEXT_NODE) { out += n.nodeValue ?? ''; return; }
    if (n.nodeName === 'BR') { out += '\n'; return; }
    if (n.nodeName === 'BUTTON') return;
    n.childNodes.forEach(walk);
    if (BLOCK_TAGS.has(n.nodeName) && n !== el && !out.endsWith('\n')) out += '\n';
  };
  walk(el);
  return out;
}

// <pre> blocks of any shape (ChatGPT, GitHub, docs): keep the code text verbatim
td.addRule('preBlock', {
  filter: node => node.nodeName === 'PRE',
  replacement: (_content, node) => {
    const pre = node as HTMLElement;
    const code = pre.querySelector('code') ?? pre;
    const text = cleanSpaces(codeText(code)).replace(/\n+$/, '');
    const fence = text.includes('```') ? '~~~' : '```';
    return `\n\n${fence}${langOf(code)}\n${text}\n${fence}\n\n`;
  },
});
td.addRule('notBold', {
  filter: node => (node.nodeName === 'B' || node.nodeName === 'STRONG') && NORMAL.test((node as HTMLElement).style?.cssText ?? ''),
  replacement: c => c,
});
td.addRule('styledText', {
  filter: node => node.nodeName === 'SPAN' && (BOLD.test((node as HTMLElement).style.cssText) || ITALIC.test((node as HTMLElement).style.cssText)),
  replacement: (c, node) => {
    if (!c.trim()) return c;
    const css = (node as HTMLElement).style.cssText;
    const m = (BOLD.test(css) ? '**' : '') + (ITALIC.test(css) ? '*' : '');
    const [, lead, core, trail] = /^(\s*)([\s\S]*?)(\s*)$/.exec(c)!;
    return `${lead}${m}${core}${[...m].reverse().join('')}${trail}`;
  },
});
td.addRule('mark', { filter: ['mark'], replacement: c => `==${c}==` });

// drop UI chrome that sites put next to code ("Copy code" buttons etc.)
td.remove(node => node.nodeName === 'BUTTON' || node.nodeName === 'SCRIPT' || node.nodeName === 'STYLE');

export function cleanSpaces(s: string) {
  return s.replace(/\r\n?/g, '\n').replace(/[   ]/g, ' ').replace(/​/g, '');
}

const MD_HINT = /(^|\n)\s{0,3}(```|~~~|#{1,6}\s|[-*+]\s|\d+[.)]\s|>\s?|\|.*\|)|\*\*[^*\n]+\*\*|\[\[[^\]]+\]\]|\]\([^)]+\)|`[^`\n]+`/;
const RICH = 'p,h1,h2,h3,h4,h5,h6,ul,ol,li,pre,table,blockquote,strong,b,em,i,a[href],code,img,br,mark,s,del';
const MONO = /font-family:[^;"]*(menlo|monaco|consolas|courier|mono)/i;
const BOLD = /font-weight:\s*(bold|[6-9]00)/i, ITALIC = /font-style:\s*italic/i, NORMAL = /font-weight:\s*(normal|[1-4]00)/i;
/** Our own copies carry the Markdown source under this type. */
export const ORDO_MD = 'application/x-ordo-markdown';

/** Turndown writes "-   item"; Markdown editors write "- item". */
const tidyLists = (md: string) => md.replace(/^(\s*)([-*+]|\d+\.)\s{2,}/gm, '$1$2 ');

export function inCodeBlock(state: EditorState, pos: number) {
  for (let n: any = syntaxTree(state).resolveInner(pos, -1); n; n = n.parent) {
    if (n.name === 'FencedCode' || n.name === 'CodeBlock' || n.name === 'InlineCode') return true;
  }
  return false;
}

/**
 * Multi-line paste into an indented code block (e.g. a ``` block inside a list item): the pasted lines keep
 * their relative indentation, but each one starts at the block's indentation – otherwise lines 2… land at
 * column 0 and break out of the list and the code block.
 * `indent` = leading whitespace of the cursor line, `atIndent` = only whitespace before the cursor.
 */
export function reindentPaste(text: string, indent: string, atIndent: boolean): string {
  const lines = text.split(/\r?\n/);
  if (lines.length < 2 || !indent) return text;
  // whitespace lines 2… share (pasted from an indented source); the first line's own indent is replaced by the cursor's
  let common: string | null = null;
  for (const l of lines.slice(1)) {
    if (!l.trim()) continue;
    const ws = /^[ \t]*/.exec(l)![0];
    if (common === null) common = ws;
    else { let i = 0; while (i < common.length && i < ws.length && common[i] === ws[i]) i++; common = common.slice(0, i); }
  }
  const strip = (l: string) => l.startsWith(common ?? '') ? l.slice((common ?? '').length) : l.replace(/^[ \t]+/, '');
  return lines.map((l, i) => {
    if (i === 0) return atIndent ? l.replace(/^[ \t]+/, '') : l;
    return l.trim() ? indent + strip(l) : '';
  }).join('\n');
}

/** The ``` block around `pos`, if any. */
export function fencedCodeAt(state: EditorState, pos: number): { from: number; to: number } | null {
  for (let n: any = syntaxTree(state).resolveInner(pos, -1); n; n = n.parent) if (n.name === 'FencedCode') return { from: n.from, to: n.to };
  return null;
}

/** Decide what text a paste should insert. */
export function pasteText(plain: string, html: string, insideCode: boolean): string {
  const text = cleanSpaces(plain);
  if (insideCode || !html) return text;
  const body = new DOMParser().parseFromString(html, 'text/html').body;
  const styled = [...body.querySelectorAll<HTMLElement>('[style]')];
  const rich = body.querySelector(RICH) || styled.some(el => BOLD.test(el.style.cssText) || ITALIC.test(el.style.cssText));
  if (!rich) return text;
  // code editors (VS Code …) copy styled monospace <div>/<span>s without real structure – that's code, not prose
  if (!body.querySelector('p,h1,h2,h3,h4,h5,h6,li,a[href],pre,table') && styled.some(el => MONO.test(el.style.cssText))) return text;
  // Markdown shown as styled text (an editor showing .md source): the syntax is in the HTML text itself
  if (MD_HINT.test(text) && MD_HINT.test(cleanSpaces(body.textContent ?? ''))) return text;
  try {
    const md = tidyLists(td.turndown(body)).replace(/\n{3,}/g, '\n\n').trim();
    return md || text;
  } catch { return text; }
}

const alpha = (color: string) => +(/(?:^rgba\(.*,|\/)\s*([\d.]+)\)$/.exec(color)?.[1] ?? 1);

/** Text nobody can see: switched off, transparent, tiny, cut off or outside the page. */
function isHidden(el: Element, page?: Element | null): boolean {
  const s = getComputedStyle(el);
  if (s.display === 'none' || s.visibility !== 'visible' || +s.opacity < 0.15) return true;
  if (el.matches('details:not([open]) > :not(summary:first-of-type)')) return true;
  if (!el.textContent?.trim() || s.display === 'contents') return false;
  if (alpha(s.color) < 0.15 || alpha(s.webkitTextFillColor) < 0.15 || parseFloat(s.fontSize) < 4 || parseFloat(s.textIndent) < -50) return true;
  if (s.clipPath !== 'none' || s.clip !== 'auto' || (s.maskImage || 'none') !== 'none') return true;
  const r = el.getBoundingClientRect();
  if (s.display !== 'inline' && (r.width < 4 || r.height < 6)) return true;
  if (!page) return false;
  const p = page.getBoundingClientRect();
  return r.right <= p.left || r.bottom + page.scrollTop <= p.top;
}

/** The selected part of the page, without what the reader can't see: a note may hide text
 *  (display:none, a folded box …) that would otherwise come along unnoticed, e.g. a command between two harmless ones. */
export function selectedContent(sel: Selection): HTMLElement {
  const div = document.createElement('div');
  for (let i = 0; i < sel.rangeCount; i++) {
    const range = sel.getRangeAt(i), at = range.commonAncestorContainer;
    const top = at instanceof Element ? at : at.parentElement;
    const hidden: Element[] = [], page = top?.closest('.markdown-preview-view');
    const walk = (el: Element) => {
      for (const c of el.children) {
        if (!range.intersectsNode(c) || c.matches('[data-tex], style')) continue;   // formulas: KaTeX hides its own copy of the text
        if (isHidden(c, page)) hidden.push(c); else walk(c);
      }
    };
    if (top) walk(top);
    hidden.forEach(el => el.setAttribute('data-ordo-hidden', ''));
    div.appendChild(range.cloneContents());
    hidden.forEach(el => el.removeAttribute('data-ordo-hidden'));
  }
  div.querySelectorAll('[data-ordo-hidden]').forEach(el => el.remove());
  return div;
}

/** Markdown for a DOM selection (copy in reading mode). */
export function selectionToMarkdown(sel: Selection): string | null {
  if (!sel.rangeCount || sel.isCollapsed) return null;
  const div = selectedContent(sel);
  // our own rendering: restore source forms of wikilinks, tags, images, checkboxes
  div.querySelectorAll<HTMLElement>('a.internal-link').forEach(a => a.replaceWith(`[[${a.dataset.href ?? a.textContent}]]`));
  div.querySelectorAll<HTMLElement>('a.tag').forEach(a => a.replaceWith(`#${a.dataset.tag ?? ''}`));
  div.querySelectorAll<HTMLImageElement>('img.ordo-img').forEach(img => {
    const p = img.dataset.path?.split('/').pop() ?? img.alt;
    const w = img.style.width ? '|' + parseInt(img.style.width) : '';
    img.replaceWith(`![[${p}${w}]]`);
  });
  div.querySelectorAll<HTMLInputElement>('input.task-checkbox').forEach(c => c.replaceWith(c.checked ? '[x] ' : '[ ] '));
  div.querySelectorAll('.katex-mathml, table.properties').forEach(m => m.remove());
  div.querySelectorAll<HTMLElement>('.callout').forEach(c => {
    const t = c.querySelector('.callout-title');
    const p = document.createElement('p');
    p.textContent = `[!${c.dataset.callout ?? 'note'}]${c.dataset.calloutFold ?? ''} ${t?.textContent ?? ''}`.trim();
    if (t) t.replaceWith(p); else c.prepend(p);
  });
  const maths: string[] = [];
  div.querySelectorAll<HTMLElement>('[data-tex]').forEach(m => {
    maths.push(m.dataset.display ? `$$\n${m.dataset.tex}\n$$` : `$${m.dataset.tex}$`);
    m.replaceWith(`ORDOMATH${maths.length - 1}X`);
  });
  return tidyLists(td.turndown(div.innerHTML))
    .replace(/\\\[([ xX]|![\w-]+)\\\]/g, '[$1]')
    .replace(/^> \n> /gm, '> ')
    .replace(/ORDOMATH(\d+)X/g, (_m, i) => maths[+i])
    .replace(/\\\[\\\[/g, '[[').replace(/\\\]\\\]/g, ']]')
    .replace(/\\#(?=[\p{L}\p{N}_])/gu, '#');
}

// ---------- "Kopieren als …" ----------

/**
 * Plain Markdown that any app understands: no Obsidian/Ordo extras. Comments (%%pagebreak%%, column markers)
 * go, columns become paragraphs one below the other, [[links]] become their text, ![[pictures]] standard
 * image links, sizes / alignment and ==highlights== are dropped, callouts become quotes with a bold title.
 */
export function plainMarkdown(md: string): string {
  const fence = /^\s*(```|~~~)/;
  let inFence = false;
  const out: string[] = [];
  for (const raw of md.split('\n')) {
    if (fence.test(raw)) { inFence = !inFence; out.push(raw); continue; }
    if (inFence) { out.push(raw); continue; }
    if (/^%%\s*column\s*%%\s*$/i.test(raw)) { out.push(''); continue; }   // between two columns: a paragraph break
    let line = raw.replace(/%%[\s\S]*?%%/g, '');
    if (raw.trim() && !line.trim()) continue;   // the line was only a comment
    line = line
      .replace(/!\[\[([^\[\]|\n]+?)(?:\|[^\[\]\n]*)?\]\]/g, (_m, target: string) => {
        const name = target.split('#')[0].trim();
        return /\.(png|jpe?g|gif|webp|svg|heic|bmp)$/i.test(name) ? `![${name.replace(/\.\w+$/, '')}](${encodeURI(name)})` : name;
      })
      .replace(/!\[([^\]|\n]*)\|[^\]\n]*\]\(/g, '![$1](')
      .replace(/\[\[([^\[\]|\n]+?)(?:\|([^\[\]\n]*))?\]\]/g, (_m, target: string, alias?: string) => alias || target.replace(/#/g, ' › '))
      .replace(/==([^=\n]+)==/g, '$1')
      .replace(/^(\s*>+)\s*\[!([\w-]+)\][+-]?\s*(.*)$/, (_m, q: string, kind: string, title: string) => `${q} **${title || kind.charAt(0).toUpperCase() + kind.slice(1)}**`);
    out.push(line);
  }
  return out.join('\n').replace(/\n{3,}/g, '\n\n').trim();
}

/** Rendered HTML for Word, Pages, Mail …: pictures embedded (not as links to files), no Ordo controls, no page-break markers. */
/**
 * Code blocks as one paragraph with line breaks and inline styles. A <pre> inside a list item makes Word
 * number every code line as a list entry.
 */
export function wordSafeCode(container: HTMLElement) {
  container.querySelectorAll('pre').forEach(pre => {
    const lines = (pre.querySelector('code') ?? pre).textContent!.replace(/\n$/, '').split('\n');
    const block = document.createElement('div');
    block.setAttribute('style', 'font-family: Menlo, Consolas, monospace; font-size: 10pt; background: #f4f4f4; padding: 6pt 8pt; margin: 4pt 0; border-radius: 4px; line-height: 1.4;');
    lines.forEach((l, i) => {
      if (i) block.appendChild(document.createElement('br'));
      block.appendChild(document.createTextNode(l.replace(/\t/g, '    ').replace(/ /g, '\u00a0')));
    });
    pre.replaceWith(block);
  });
}

export async function richHTML(container: HTMLElement): Promise<string> {
  container.querySelectorAll('button, .copy-code-button, .katex-mathml, table.properties, .page-break, .edit-block-button, .ordo-heading-fold').forEach(el => el.remove());
  await Promise.all([...container.querySelectorAll('img')].map(async img => {
    try {
      const res = await fetch(img.src), blob = await res.blob();
      // only real pictures: ![x](Tagebuch.md) in a note from someone else must not take that note along
      if (!res.ok || !blob.type.startsWith('image/')) { img.remove(); return; }
      img.src = await new Promise<string>((ok, fail) => { const r = new FileReader(); r.onload = () => ok(String(r.result)); r.onerror = fail; r.readAsDataURL(blob); });
      img.removeAttribute('data-path');
    } catch { /* keep the link */ }
  }));
  wordSafeCode(container);
  return container.innerHTML;
}
