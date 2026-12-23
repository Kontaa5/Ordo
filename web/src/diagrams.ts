// ```mermaid blocks: markdown.ts renders them as a normal code block inside <div class="ordo-mermaid">;
// renderDiagrams() then swaps in the drawing – only if the setting is on (otherwise nothing is loaded).
// Used by the editor, the reading view, the page view and the PDF export.

import DOMPurify from 'dompurify';

type Api = { render(src: string, dark: boolean): Promise<{ svg?: string; error?: string }> };

let enabled: () => boolean = () => false;
/** Where the setting comes from (the vault settings in the app, the export options in the PDF page). */
export function useDiagrams(fn: () => boolean) { enabled = fn; }
export function diagramsOn() { return enabled(); }

let api: Promise<Api> | null = null;
function load(): Promise<Api> {
  return api ??= new Promise<Api>((resolve, reject) => {
    const s = document.createElement('script');
    s.src = 'mermaid.js';   // next to app.js / export.js – the CSP allows scripts only from ordo://local/app/
    s.onload = () => { const a = (window as any).ordoMermaid as Api | undefined; a ? resolve(a) : reject(new Error('mermaid')); };
    s.onerror = () => { api = null; reject(new Error('mermaid.js')); };
    document.head.appendChild(s);
  });
}

// the drawing never runs code and never covers the app: no links, no HTML, no pictures from outside
function clean(svg: string): string {
  // a node with `click` sits in an <a> that carries its position: keep it as a plain group, without the link
  svg = svg.replace(/<a\b/g, '<g').replace(/<\/a>/g, '</g>');
  return DOMPurify.sanitize(svg, {
    USE_PROFILES: { svg: true, svgFilters: true },
    ADD_TAGS: ['style'],
    FORBID_TAGS: ['foreignObject', 'a', 'image', 'use', 'script', 'animate', 'set', 'animateMotion', 'animateTransform'],
  });
}

const cache = new Map<string, { svg?: string; error?: string }>();
async function draw(src: string, dark: boolean) {
  const key = (dark ? 'd' : 'l') + src;
  let r = cache.get(key);
  if (!r) {
    const out = await (await load()).render(src, dark);
    r = out.svg ? { svg: clean(out.svg) } : { error: out.error || 'Mermaid' };
    cache.set(key, r);
    if (cache.size > 60) cache.delete(cache.keys().next().value!);
  }
  return r;
}

/** True if `root` has ```mermaid blocks that are drawn now. */
export function hasDiagrams(root: ParentNode) {
  return enabled() && !!root.querySelector('.ordo-mermaid:not([data-rendered])');
}

/** Draws every ```mermaid block in `root`. Resolves when all are done (the PDF waits for it before paginating). */
export async function renderDiagrams(root: ParentNode, dark = false): Promise<void> {
  if (!hasDiagrams(root)) return;
  for (const el of Array.from(root.querySelectorAll<HTMLElement>('.ordo-mermaid:not([data-rendered])'))) {
    const src = el.querySelector('code')?.textContent ?? '';
    el.dataset.rendered = '1';
    if (!src.trim()) continue;
    let r: { svg?: string; error?: string };
    try { r = await draw(src, dark); } catch { r = { error: 'mermaid.js' }; }
    if (r.svg) {
      const box = document.createElement('div');
      box.className = 'ordo-mermaid-svg';
      box.innerHTML = r.svg;   // sanitized in clean()
      el.replaceChildren(box);
    } else {
      const err = document.createElement('div');
      err.className = 'ordo-mermaid-error';
      err.textContent = r.error ?? '';
      el.appendChild(err);   // the code stays visible above the message
    }
  }
}

export const isDark = () => document.body.classList.contains('theme-dark');
