import {marked} from 'marked';

// The transcript sanitizer removes inputs and images. Keep their meaning in
// selectable text without making assistant output interactive or fetching URLs.
class TranscriptRenderer extends marked.Renderer {
  checkbox({checked}) {
    return checked ? '【已完成】' : '【未完成】';
  }
  image({text,title}) {
    const description=text.trim() || title?.trim();
    return description ? '【图片】'+this.text({text:description}) : '【图片】';
  }
}
const options={async:false,gfm:true,breaks:true,renderer:new TranscriptRenderer()};
const tags=new Map([['paragraph','P'],['table','TABLE'],['code','PRE']]);
const textLine=/^[\p{L}\p{N}][\p{L}\p{M}\p{N} ，。！？、；：]*$/u;
const textChunk=/^[\p{L}\p{M}\p{N} ，。！？、；：]+$/u;

// Only reuse a complete top-level block after a blank line. The last visible
// node alone is ambiguous: a trailing reference definition may render nothing.
function candidate(source,tokens) {
  const last=tokens.at(-1),tag=tags.get(last?.type);
  if (!tag || !source.endsWith(last.raw) || /[<\r]/.test(source) || Object.keys(tokens.links).length) return null;
  const start=source.length-last.raw.length;
  // A backslash in a reference label can escape the first newline of a
  // seemingly blank separator. Finishing that label can hide both blocks.
  if (start && (tokens.at(-2)?.type!=='space' || !source.startsWith('\n\n',start-2) ||
      source[start-3]==='\\')) return null;
  return {source,start,tag,plain:tag==='P' && textLine.test(last.raw)};
}

// HTML from either path is untrusted. The UI sanitizes it before patching.
export function renderMarkdown(source,previous) {
  if (previous && source.startsWith(previous.source)) {
    const chunk=source.slice(previous.source.length);
    if (previous.plain && textChunk.test(chunk))
      return {append:chunk,next:{...previous,source}};
    if (!/[<\r]/.test(chunk)) {
      const tail=source.slice(previous.start);
      const tokens=marked.lexer(tail,options);
      if (tokens.length===1) {
        const next=candidate(tail,tokens);
        if (next?.tag===previous.tag && next.start===0)
          return {html:marked.parser(tokens,options),partial:true,next:{...next,source,start:previous.start}};
      }
    }
  }
  const tokens=marked.lexer(source,options);
  return {html:marked.parser(tokens,options),partial:false,next:candidate(source,tokens)};
}
