// Ordo's own HTML carries data-path, data-href, data-tex … and the click and copy code relies on them.
// Raw HTML in a note could contain the same attributes (e.g. a picture whose "Edit" button overwrites another
// file). So Ordo stamps its own ones with a random value; sanitize() removes every one without the stamp.
//
// The stamped attribute is always the first of its tag: an unfinished tag in a note (<img title=' …) swallows the
// HTML after it, and with it a real stamp – but then its own attributes come first.

const fresh = () => Array.from(crypto.getRandomValues(new Uint8Array(16)), b => b.toString(16).padStart(2, '0')).join('') + ':';
let current = fresh();
const OWN = /^data-(?:path|href|target|tag|tex|copy)$/;

/** Marks the attributes in a piece of HTML Ordo generated itself (all values escaped, one such attribute per tag). */
export const own = (html: string) =>
  html.replace(/<([a-z]+)([^<>]*?) (data-(?:path|href|tag|tex|copy))="([^"]*)"/g, (_m, tag, before, name, value) => `<${tag} ${name}="${current}${value}"${before}`);
export const stamp = (value: string) => current + value;
/** After each note: a stamp that got out (inside the address of a web picture) is worthless. */
export const newStamp = () => { current = fresh(); };

/** For the sanitizer: the value without the stamp, null = not from Ordo, undefined = not one of these attributes. */
export function unstamp(el: Element, name: string, value: string): string | null | undefined {
  if (!OWN.test(name)) return undefined;
  return value.startsWith(current) && el.attributes[0]?.name === name ? value.slice(current.length) : null;
}
