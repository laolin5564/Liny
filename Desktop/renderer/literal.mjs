let graphemes;

export function previewMatch(text, at, length) {
  let start = Math.max(0, at - 28), end = Math.min(text.length, at + Math.min(length + 48, 176));
  if (start || end < text.length) {
    // Segment only the preview and a little context, even for a multi-MB answer.
    graphemes ??= new Intl.Segmenter('zh', {granularity:'grapheme'});
    const base = Math.max(0, start - 64);
    const segments = graphemes.segment(text.slice(base, end + 64));
    start = base + segments.containing(start - base).index;
    const last = segments.containing(end - 1 - base);
    end = base + last.index + last.segment.length;
  }
  // Keep the original match offsets through truncation and whitespace folding.
  // Searching the shortened preview can match the wrong text or nothing at all.
  const flatten = value => value.replace(/[\r\n\t]+/g, ' ');
  const stop = Math.min(end, at + length);
  const prefix = flatten(text.slice(start, at));
  const preview = prefix + text.slice(at, stop) + flatten(text.slice(stop, end));
  const left = start ? '…' : '';
  const trimmed = preview.trim();
  const offset = prefix.length - (preview.length - preview.trimStart().length);
  return {
    snippet: left + trimmed + (end < text.length ? '…' : ''),
    from: left.length + Math.max(0, offset),
    to: left.length + Math.min(trimmed.length, Math.max(0, offset + stop - at)),
  };
}

export function snippet(text, at, length) {
  return previewMatch(text, at, length).snippet;
}

// Long literals exceed V8's regexp size limit. Fold one code point at a time
// outside the ASCII fast path so final sigma and long s match like /iu, but
// dotted/dotless I and full case expansions never change UTF-16 offsets.
function fold(value) {
  if (!/[\p{Cased}--\p{ASCII}]/v.test(value)) return value.toLowerCase();
  return value.replace(/[A-Z]+|[\p{Cased}--\p{ASCII}]/gv, part => {
    if (part.charCodeAt(0) < 128) return part.toLowerCase();
    if (part === 'İ' || part === 'ı') return part;
    const upper = part.toUpperCase();
    return (upper.length === part.length ? upper : part).toLowerCase();
  });
}

export function matcher(query) {
  if (!/\p{Cased}/u.test(query)) return text => text.indexOf(query);
  if (query.length > 2048) {
    const target = fold(query);
    return text => fold(text).indexOf(target);
  }
  const pattern = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'iu');
  return text => text.search(pattern);
}
