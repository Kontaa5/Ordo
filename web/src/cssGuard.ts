// Themes and snippets come from strangers (or with a shared vault). CSS can't run code, but it can send data
// away: [data-path*="Bewerbung"] { background: url(https://…/hit) } tells a server which notes exist.
// So web addresses in them are switched off; pictures inside the CSS (data:) and all other rules keep working.

const HEX: Record<string, string> = { h: '[46]8', t: '[57]4', p: '[57]0', s: '[57]3', ':': '3a' };
// what may stand between two characters and still give the same address: escaped line break / tab (also as \9, \a, \d)
const GAP = String.raw`(?:\\(?:\r\n|[\n\r\f])|\\0{0,5}[9ad](?![0-9a-f])\s?|\t)*`;
// a character as itself, as \h or as \68
const ch = (c: string) => `(?:\\\\?${c}|\\\\0{0,4}${HEX[c]}(?![0-9a-f])\\s?|\\\\0{0,4}${HEX[c]}\\s)`;
const WEB = new RegExp(['h', 't', 't', 'p'].map(ch).join(GAP) + GAP + `(?:${ch('s')})?` + GAP + ch(':') + String.raw`(?!//www\.w3\.org/)`, 'gi');

export const withoutWebAddresses = (css: string) => css.replace(WEB, 'blocked:');
