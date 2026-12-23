// Own bundle (mermaid.js): loaded by diagrams.ts only when "Mermaid-Diagramme" is on
// and a note has a ```mermaid block – the app starts without it.
// Strict mode: no click handlers, no HTML labels; notes cannot change the look or the security
// settings with %%{init: …}%% (everything that could reach the app's CSS or the sanitizer is `secure`).

import mermaid from 'mermaid';

const FONT = '-apple-system, BlinkMacSystemFont, "Helvetica Neue", Helvetica, Arial, sans-serif';
let theme = '';
let queue: Promise<unknown> = Promise.resolve();
let n = 0;

function setup(dark: boolean) {
  const next = dark ? 'dark' : 'neutral';   // plain grey, like the function graphs
  if (theme === next) return;
  theme = next;
  mermaid.initialize({
    startOnLoad: false,
    securityLevel: 'strict',
    theme: next,
    fontFamily: FONT,
    htmlLabels: false,
    flowchart: { htmlLabels: false },
    suppressErrorRendering: true,
    maxTextSize: 50_000,
    maxEdges: 500,
    secure: ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges', 'suppressErrorRendering',
      'theme', 'themeVariables', 'themeCSS', 'darkMode', 'fontFamily', 'altFontFamily', 'htmlLabels', 'flowchart',
      'dompurifyConfig', 'look', 'layout', 'elk'],
  });
}

/** Flowcharts drop a ">" inside a label ("Saldo > 0?" became "Saldo 0?"): written as #gt; there.
 *  Only inside […] {…} (…) "…" and |edge labels| – arrows like --> stay as they are. */
export function fixFlowchartLabels(src: string): string {
  const lines = src.split('\n');
  const first = lines.find(l => l.trim() && !l.trim().startsWith('%%'))?.trim() ?? '';
  if (!/^(flowchart|graph)\b/.test(first)) return src;
  return lines.map(line => {
    if (line.trim().startsWith('%%')) return line;
    let out = '', depth = 0, quote = false, pipe = false;
    for (const c of line) {
      if (c === '"') quote = !quote;
      else if (!quote && '[{('.includes(c)) depth++;
      else if (!quote && ']})'.includes(c)) depth = Math.max(0, depth - 1);
      else if (!quote && depth === 0 && c === '|') pipe = !pipe;
      out += c === '>' && (depth > 0 || quote || pipe) ? '#gt;' : c;
    }
    return out;
  }).join('\n');
}

/** SVG text of one diagram (still to be sanitized by the caller), or the first line of the error. */
function render(src: string, dark: boolean): Promise<{ svg?: string; error?: string }> {
  // one at a time: mermaid keeps global state while it lays out a diagram
  const job = queue.then(async () => {
    setup(dark);
    try {
      const { svg } = await mermaid.render('ordo-mermaid-' + (++n), fixFlowchartLabels(src));
      return { svg };
    } catch (e) {
      return { error: String((e as Error)?.message ?? e).split('\n')[0].slice(0, 300) };
    }
  });
  queue = job.catch(() => {});
  return job;
}

(window as any).ordoMermaid = { render };
