// Blocks that Obsidian's live preview shows rendered until the cursor enters
// them: properties (frontmatter), callouts, tables, $$ math, note embeds.

import { syntaxTree } from '@codemirror/language';
import type { SyntaxNode } from '@lezer/common';
import { EditorState, Range, StateEffect, StateField } from '@codemirror/state';
import { Decoration, DecorationSet, EditorView, ViewPlugin, WidgetType } from '@codemirror/view';
import { render, toggleCallout } from '../../markdown';
import { renderMath, mathOpenAlign } from '../../math';
import { editorHost } from './host';
import { inCode } from './livePreview';
import { ICONS } from '../icons';

import { t } from '../i18n';
import { COL_START, COL_END } from '../../columns';
import { diagramsOn, renderDiagrams, isDark } from '../../diagrams';

/** Draw the blocks again (Mermaid switched on / off). */
export const refreshBlocks = StateEffect.define<null>();
export interface RenderedBlock { from: number; to: number; kind: 'properties' | 'callout' | 'table' | 'math' | 'plot' | 'diagram'; text: string; align?: string }

function touchesSel(state: EditorState, from: number, to: number) {
  for (const r of state.selection.ranges) if (r.from <= to && r.to >= from) return true;
  return false;
}

/** All blocks that can be shown rendered, regardless of the cursor. Cached per document + parse tree. */
let cache: { doc: unknown; tree: unknown; diagrams: boolean; blocks: RenderedBlock[] } | null = null;
function candidateBlocks(state: EditorState): RenderedBlock[] {
  const doc = state.doc, tree = syntaxTree(state), diagrams = diagramsOn();
  if (cache && cache.doc === doc && cache.tree === tree && cache.diagrams === diagrams) return cache.blocks;
  const out: RenderedBlock[] = [];
  // frontmatter
  if (doc.lines > 1 && doc.line(1).text.trim() === '---') {
    for (let i = 2; i <= Math.min(doc.lines, 300); i++) {
      if (/^(---|\.\.\.)\s*$/.test(doc.line(i).text)) {
        const to = doc.line(i).to;
        out.push({ from: 0, to, kind: 'properties', text: doc.sliceString(doc.line(1).to + 1, doc.line(i).from) });
        break;
      }
    }
  }
  // callouts and tables: walk block nodes only – top level and inside list items – never inline nodes
  const scan = (parent: SyntaxNode) => {
    for (let n = parent.firstChild; n; n = n.nextSibling) {
      if (n.name === 'Blockquote') {
        const first = doc.lineAt(n.from), last = doc.lineAt(n.to);
        if (/^\s*(?:[-*+]\s+|\d+[.)]\s+)?>\s*\[!/.test(first.text)) out.push({ from: first.from, to: last.to, kind: 'callout', text: doc.sliceString(first.from, last.to) });
      } else if (n.name === 'Table') {
        const first = doc.lineAt(n.from), last = doc.lineAt(n.to);
        out.push({ from: first.from, to: last.to, kind: 'table', text: doc.sliceString(first.from, last.to) });
      } else if (n.name === 'FencedCode' && /^functionplot\b/.test(doc.sliceString(n.getChild('CodeInfo')?.from ?? n.from, n.getChild('CodeInfo')?.to ?? n.from))) {
        const first = doc.lineAt(n.from), last = doc.lineAt(n.to);
        if (last.number > first.number) out.push({ from: first.from, to: last.to, kind: 'plot', text: doc.sliceString(first.from, last.to) });
      } else if (diagrams && n.name === 'FencedCode' && /^mermaid\b/.test(doc.sliceString(n.getChild('CodeInfo')?.from ?? n.from, n.getChild('CodeInfo')?.to ?? n.from))) {
        const first = doc.lineAt(n.from), last = doc.lineAt(n.to);
        if (last.number > first.number) out.push({ from: first.from, to: last.to, kind: 'diagram', text: doc.sliceString(first.from, last.to) });
      } else if (n.name === 'BulletList' || n.name === 'OrderedList' || n.name === 'ListItem') {
        scan(n);
      }
    }
  };
  scan(tree.topNode);
  // $$ … $$ display math
  for (let i = 1; i <= doc.lines; i++) {
    const line = doc.line(i);
    const align = mathOpenAlign(line.text);   // "$$" or "$$ %left" / "$$ %right"
    if (align == null) continue;
    let j = i + 1;
    while (j <= doc.lines && !doc.line(j).text.trim().endsWith('$$')) j++;
    if (j > doc.lines) break;
    const end = doc.line(j);
    out.push({ from: line.from, to: end.to, kind: 'math', text: doc.sliceString(line.to + 1, end.to).replace(/\$\$\s*$/, '').trim(), align });
    i = j;
  }
  // %%columns%% … %%/columns%%: one rendered block; whatever was found inside it is part of it
  for (let i = 1; i <= doc.lines; i++) {
    if (!COL_START.test(doc.line(i).text)) continue;
    let j = i + 1;
    while (j <= doc.lines && !COL_END.test(doc.line(j).text)) j++;
    if (j > doc.lines) break;
    const from = doc.line(i).from, to = doc.line(j).to;
    for (let k = out.length - 1; k >= 0; k--) if (out[k].from >= from && out[k].to <= to) out.splice(k, 1);
    out.push({ from, to, kind: 'callout', text: doc.sliceString(from, to) });
    i = j;
  }
  out.sort((a, b) => a.from - b.from);
  cache = { doc, tree, diagrams, blocks: out };
  return out;
}

/** $$ formulas the cursor is in (shown as source): Markdown rules like *…* must not apply inside them. */
export function editedMath(state: EditorState): RenderedBlock[] {
  return candidateBlocks(state).filter(b => b.kind === 'math' && touchesSel(state, b.from, b.to));
}

/** Ranges (whole lines) that are shown rendered right now: every candidate the cursor is not in. */
export function renderedBlocks(state: EditorState): RenderedBlock[] {
  return candidateBlocks(state).filter(b => !touchesSel(state, b.from, b.to));
}

class BlockWidget extends WidgetType {
  constructor(readonly block: RenderedBlock) { super(); }
  eq(o: BlockWidget) { return o.block.kind === this.block.kind && o.block.text === this.block.text && o.block.align === this.block.align; }
  get estimatedHeight() { return 80; }

  toDOM(view: EditorView) {
    const b = this.block;
    const host = view.state.facet(editorHost);
    const el = document.createElement('div');
    el.className = 'cm-embed-block ordo-rendered-block ordo-rendered-' + b.kind;
    if (b.kind === 'properties') {
      el.classList.add('metadata-container');
      el.innerHTML = propertiesHTML(b.text);
    } else if (b.kind === 'math') {
      el.classList.add('math', 'math-block');
      el.innerHTML = renderMath(b.text, true, b.align);
      if (b.align) el.classList.add('math-' + b.align);
    } else {
      el.classList.add('markdown-rendered');
      el.innerHTML = render(b.text, { path: host?.path() ?? '', showProperties: false });
      if (b.kind === 'table') el.classList.add('cm-table-widget');
      if (b.kind === 'diagram') renderDiagrams(el, isDark()).then(() => view.requestMeasure());
    }
    const edit = document.createElement('div');
    edit.className = 'edit-block-button';
    edit.setAttribute('aria-label', t('Bearbeiten'));
    edit.innerHTML = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" fill="currentColor" width="14" height="14">${ICONS.code}</svg>`;
    el.appendChild(edit);
    el.addEventListener('mousedown', e => {
      const t = e.target as HTMLElement;
      if (t.closest('a.internal-link, a.tag, a.external-link') && !t.closest('.edit-block-button')) return;
      e.preventDefault();
      if (!t.closest('.edit-block-button') && toggleCallout(t)) return;
      const pos = view.posAtDOM(el);
      const line = view.state.doc.lineAt(pos);
      const anchor = b.kind === 'properties' ? Math.min(view.state.doc.line(Math.min(2, view.state.doc.lines)).from, view.state.doc.length) : Math.min(line.to, view.state.doc.length);
      view.dispatch({ selection: { anchor } });
      view.focus();
    });
    el.addEventListener('click', e => {
      const a = (e.target as HTMLElement).closest('a.internal-link, a.tag') as HTMLElement | null;
      if (!a || !host) return;
      e.preventDefault();
      if (a.classList.contains('tag')) host.openTag(a.dataset.tag ?? '');
      else host.openLink(a.dataset.href ?? '', e.metaKey || e.ctrlKey);
    });
    return el;
  }
  ignoreEvent() { return true; }
}

function esc(s: string) { return s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!)); }

export function propertiesHTML(yaml: string): string {
  const rows: string[] = [];
  const lines = yaml.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const m = /^([^\s:#][^:]*):\s*(.*)$/.exec(lines[i]);
    if (!m) continue;
    let values: string[] = [];
    const raw = m[2].trim();
    if (!raw) {
      while (i + 1 < lines.length && /^\s*-\s+/.test(lines[i + 1])) values.push(lines[++i].replace(/^\s*-\s+/, ''));
    } else if (/^\[.*\]$/.test(raw)) values = raw.slice(1, -1).split(',').map(v => v.trim()).filter(Boolean);
    else values = [raw];
    values = values.map(v => v.replace(/^["']|["']$/g, ''));
    const key = m[1].trim();
    const isTags = /^(tags?|aliases?|cssclasses)$/i.test(key);
    const val = isTags
      ? values.map(v => `<span class="multi-select-pill"><span class="multi-select-pill-content">${esc(key.startsWith('tag') ? v.replace(/^#/, '') : v)}</span></span>`).join('')
      : `<span class="metadata-input-longtext">${esc(values.join(', '))}</span>`;
    rows.push(`<div class="metadata-property" data-property-key="${esc(key)}"><div class="metadata-property-key"><span class="metadata-property-key-input">${esc(key)}</span></div><div class="metadata-property-value">${val}</div></div>`);
  }
  return `<div class="metadata-properties-heading"><div class="metadata-properties-title">Eigenschaften</div></div><div class="metadata-content"><div class="metadata-properties">${rows.join('') || '<div class="metadata-property-empty">Keine Eigenschaften</div>'}</div></div>`;
}

/** While the cursor is in a formula, the finished formula is shown right below it and updates with every key (like Obsidian). */
class MathPreviewWidget extends WidgetType {
  constructor(readonly tex: string, readonly display: boolean, readonly align = '') { super(); }
  eq(o: MathPreviewWidget) { return o.tex === this.tex && o.display === this.display && o.align === this.align; }
  toDOM() {
    const el = document.createElement('div');
    el.className = 'ordo-math-live';
    el.setAttribute('aria-hidden', 'true');
    el.innerHTML = renderMath(this.tex, this.display, this.align);   // KaTeX output: the TeX is escaped, errors show as red text
    return el;
  }
  ignoreEvent() { return true; }
}

class PlotPreviewWidget extends WidgetType {
  constructor(readonly text: string) { super(); }
  eq(o: PlotPreviewWidget) { return o.text === this.text; }
  toDOM(view: EditorView) {
    const el = document.createElement('div');
    el.className = 'ordo-plot-live markdown-rendered';
    el.setAttribute('aria-hidden', 'true');
    this.fill(el, view);
    return el;
  }
  // Mermaid: the old drawing stays until the new one is ready (no flicker while typing)
  updateDOM(el: HTMLElement, view: EditorView) { this.fill(el, view); return true; }
  private fill(el: HTMLElement, view: EditorView) {
    const html = render(this.text, { path: '', showProperties: false });   // sanitized; the plot escapes its own text
    if (!html.includes('ordo-mermaid')) { el.innerHTML = html; return; }
    const next = document.createElement('div');
    next.innerHTML = html;
    el.dataset.text = this.text;
    renderDiagrams(next, isDark()).then(() => {
      if (el.dataset.text !== this.text) return;   // typed on meanwhile
      el.replaceChildren(...next.childNodes);
      view.requestMeasure();
    });
  }
  ignoreEvent() { return true; }
}

const INLINE_MATH = /\$\$([^$\n]+)\$\$|(?<![\\$])\$(?![\s$])([^$\n]*?[^\s\\$])\$(?![\d$])/g;   // same as the live preview

function mathPreviews(state: EditorState): Range<Decoration>[] {
  const out: Range<Decoration>[] = [];
  const preview = (tex: string, display: boolean, at: number, align = '') =>
    out.push(Decoration.widget({ widget: new MathPreviewWidget(tex, display, align), block: true, side: 1 }).range(at));
  // $$ … $$ over several lines
  for (const b of candidateBlocks(state)) if (b.kind === 'math' && b.text && touchesSel(state, b.from, b.to)) preview(b.text, true, b.to, b.align);
  // ```functionplot being edited: the graph below, updated with every key
  for (const b of candidateBlocks(state)) if ((b.kind === 'plot' || b.kind === 'diagram') && touchesSel(state, b.from, b.to))
    out.push(Decoration.widget({ widget: new PlotPreviewWidget(b.text), block: true, side: 1 }).range(b.to));
  // $…$ and $$…$$ inside a line: below that line
  const seen = new Set<number>();
  for (const r of state.selection.ranges) {
    const line = state.doc.lineAt(r.head);
    if (seen.has(line.number)) continue;
    seen.add(line.number);
    for (const m of line.text.matchAll(INLINE_MATH)) {
      const s = line.from + m.index!, e = s + m[0].length;
      if (!touchesSel(state, s, e) || inCode(state, s)) continue;
      const tex = (m[1] ?? m[2]).trim();
      if (tex) preview(tex, m[1] != null, line.to);
    }
  }
  return out;
}

/** Enter at the end of a line that is only "$$" and opens a formula: the closing "$$" comes right away,
 *  the cursor in between – an open "$$" would otherwise swallow the next formula further down. */
export function closeMathBlock(view: EditorView): boolean {
  const { state } = view;
  const sel = state.selection.main;
  if (!sel.empty || state.selection.ranges.length > 1) return false;
  const line = state.doc.lineAt(sel.head);
  if (sel.head !== line.to || mathOpenAlign(line.text) == null || inCode(state, line.from)) return false;
  let open = false;   // pairs as in candidateBlocks: a "$$" line opens, the next line ending in "$$" closes
  for (let i = 1; i < line.number; i++) {
    const text = state.doc.line(i).text.trim();
    if (!open) open = mathOpenAlign(text) != null;
    else if (text.endsWith('$$')) open = false;
  }
  if (open) return false;   // this "$$" closes a formula
  let below = 0;   // an odd number of "$$" lines further down: one of them closes this formula already
  for (let i = line.number + 1; i <= state.doc.lines; i++) if (mathOpenAlign(state.doc.line(i).text) != null) below++;
  if (below % 2) return false;
  const indent = /^\s*/.exec(line.text)![0];
  view.dispatch({ changes: { from: line.to, insert: `\n${indent}\n${indent}$$` }, selection: { anchor: line.to + 1 + indent.length }, userEvent: 'input', scrollIntoView: true });
  return true;
}

/** Enter after an opening code fence ("```sql"): the closing fence comes right away, the cursor in between –
 *  like a bracket. Only if the fence opens a block that is not closed yet. */
export function closeCodeFence(view: EditorView): boolean {
  const { state } = view;
  const sel = state.selection.main;
  if (!sel.empty || state.selection.ranges.length > 1) return false;
  const line = state.doc.lineAt(sel.head);
  const m = /^([ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)?)(`{3,}|~{3,})([^`\s]*)[ \t]*$/.exec(line.text);
  if (!m || sel.head !== line.to) return false;
  const fence = m[2];
  const isFence = (text: string) => { const f = /^[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)?(`{3,}|~{3,})/.exec(text); return f && f[1][0] === fence[0] ? f[1] : null; };
  let openFence: string | null = null;   // fences above pair up: opener, then a closer at least as long
  for (let i = 1; i < line.number; i++) {
    const f = isFence(state.doc.line(i).text);
    if (!f) continue;
    if (!openFence) openFence = f;
    else if (f.length >= openFence.length && /^[ \t]*[`~]+[ \t]*$/.test(state.doc.line(i).text)) openFence = null;
  }
  if (openFence) return false;   // this line closes a block
  let below = 0;   // fences further down: an odd number means one of them closes this block already
  for (let i = line.number + 1; i <= state.doc.lines; i++) if (isFence(state.doc.line(i).text)) below++;
  if (below % 2) return false;
  const indent = ' '.repeat(m[1].length);   // in a list item the code sits under the text, not under the marker
  view.dispatch({ changes: { from: line.to, insert: `\n${indent}\n${indent}${fence}` }, selection: { anchor: line.to + 1 + indent.length }, userEvent: 'input', scrollIntoView: true });
  return true;
}

function build(state: EditorState): DecorationSet {
  const decos: Range<Decoration>[] = renderedBlocks(state).map(b =>
    Decoration.replace({ widget: new BlockWidget(b), block: true }).range(b.from, b.to));
  decos.push(...mathPreviews(state));
  return Decoration.set(decos, true);
}

export const renderedBlocksField = StateField.define<DecorationSet>({
  create: build,
  update(deco, tr) {
    if (tr.docChanged || tr.selection || tr.effects.some(e => e.is(refreshBlocks))) return build(tr.state);
    return deco;
  },
  provide: f => EditorView.decorations.from(f),
});

/** A click below a rendered block (callout, table …) that ends the note: a new empty line after it, like
 *  Obsidian. Otherwise the click put the cursor at the very end – inside the block, which then opened as source. */
export const clickBelowLastBlock = ViewPlugin.define(view => {
  const onDown = (e: MouseEvent) => {
    if (e.button !== 0 || e.shiftKey || e.metaKey || e.altKey || e.ctrlKey) return;
    const { doc } = view.state, end = doc.length;
    const last = candidateBlocks(view.state).at(-1);
    if (!last || last.to !== end || touchesSel(view.state, last.from, last.to)) return;
    const bottom = view.lineBlockAt(end).bottom + view.documentTop;
    if (e.clientY <= bottom) return;
    e.preventDefault();
    // blank line in between: a line right after a quote would still belong to it (lazy continuation)
    view.dispatch({ changes: { from: end, insert: '\n\n' }, selection: { anchor: end + 2 }, scrollIntoView: true, userEvent: 'input' });
    view.focus();
  };
  view.scrollDOM.addEventListener('mousedown', onDown, true);
  return { destroy: () => view.scrollDOM.removeEventListener('mousedown', onDown, true) };
});

/** ![[Note]] embeds shown inline as the note's rendered content. */
export class NoteEmbedWidget extends WidgetType {
  constructor(readonly target: string) { super(); }
  eq(o: NoteEmbedWidget) { return o.target === this.target; }
  toDOM(view: EditorView) {
    const host = view.state.facet(editorHost);
    const el = document.createElement('div');
    el.className = 'internal-embed markdown-embed inline-embed is-loaded cm-embed-block';
    const title = document.createElement('div');
    title.className = 'markdown-embed-title';
    title.textContent = this.target.split('|')[0];
    const content = document.createElement('div');
    content.className = 'markdown-embed-content markdown-rendered';
    const link = document.createElement('div');
    link.className = 'markdown-embed-link';
    link.textContent = '↗';
    link.addEventListener('mousedown', e => { e.preventDefault(); host?.openLink(this.target.split('|')[0], e.metaKey || e.ctrlKey); });
    el.append(title, link, content);
    host?.readNote(this.target).then(res => {
      if (!res) { el.classList.add('is-unresolved'); content.textContent = t('Notiz nicht gefunden'); return; }
      content.innerHTML = render(res.text, { path: res.path, showProperties: false });
      renderDiagrams(content, isDark()).then(() => view.requestMeasure());
    });
    return el;
  }
  ignoreEvent() { return true; }
}
