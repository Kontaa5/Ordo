// Ordo's own HTML carries data-path, data-href, data-tex … and the click and copy code relies on them.
// Raw HTML in a note could contain the same attributes (e.g. a picture whose "Edit" button overwrites another
// file). So Ordo stamps its own ones with a random value; sanitize() removes every one without the stamp.

const STAMP = Array.from(crypto.getRandomValues(new Uint8Array(16)), b => b.toString(16).padStart(2, '0')).join('') + ':';
const OWN = /^data-(?:path|href|tag|tex|copy)$/;

/** Marks the attributes in a piece of HTML Ordo generated itself (all values escaped). */
export const own = (html: string) => html.replace(/ data-(path|href|tag|tex|copy)="/g, (m) => m + STAMP);
export const stamp = (value: string) => STAMP + value;

/** For the sanitizer: the value without the stamp, null = not from Ordo, undefined = not one of these attributes. */
export function unstamp(name: string, value: string): string | null | undefined {
  if (!OWN.test(name)) return undefined;
  return value.startsWith(STAMP) ? value.slice(STAMP.length) : null;
}
