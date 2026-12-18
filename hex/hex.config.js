import { defineHexConfig } from "@hex/commands"

function tidy(input, context = {}) {
  if (context.source === "typed-text" || /terminal|iterm|powershell|wezterm|alacritty|ghostty/i.test(context.application || "")) return input
  // Leave code, shell commands and existing structured text alone.
  if (/[\x60{}"]|(?:\w+@\w+|[A-Z]:\\|\/(?:usr|etc|home|Users)\/|--[a-z]|=>|[“”])|https?:\/\/|^\s*(?:[-*#>$]|\d+[.)]\s)|(?:^|\n)(?:git|npm|sudo|python3?|ssh|curl|brew|docker|pnpm|bun|node)\s/im.test(input)) return input
  const day = "(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)"
  const correction = new RegExp("\\b"+day+"[,;]?[ \\t]+(?:no,? actually|actually|sorry,? I mean|I mean|sorry,? make that)[, ]+("+day+")\\b","gi")
  const time = "(?:1[0-2]|[1-9])(?::[0-5]\\d)?[ \\t]*(?:a\\.?m|p\\.?m)"
  const revisedTime = new RegExp("\\b"+time+",?[ \\t]+(?:no,? actually|actually|sorry,? I mean|I mean|sorry,? make that)[, ]+("+time+")(?=\\s|$|[,!.?])","gi")
  const text = input.replace(correction,(_,d)=>d).replace(revisedTime,(_,t)=>t)
    .replace(/\b(I (?:want to|need to|think|would like to)|can you|could you|we should|let's|please)[, ]+\1\b/gi,"$1")
    .replace(/(^|[.!?]\s+)(?:um|uh|erm),?[ \t]+([a-z])/gi,(_,s,c)=>s+c.toUpperCase())
  function format(p) {
    // Only split a sequence of three or more explicit, consecutive items.
    if (/\b(?:six|sixth|[6-9])[.:,)]\s/i.test(p)) return p
    const marker = /(?:^|[.!?;:,]\s+)(?:number\s+)?(first|second|third|fourth|fifth|one|two|three|four|five|[1-5])[.:,)]\s+(?=\S)/gi
    const hits = Array.from(p.matchAll(marker))
    const words = ["first","second","third","fourth","fifth","one","two","three","four","five"]
    if (hits.length>=3 && hits.every((m,i)=>(Number(m[1]) || words.indexOf(m[1].toLowerCase())%5+1)===i+1)) {
      const title=p.slice(0,hits[0].index).trim()
      const items=hits.map((m,i)=>p.slice((m.index||0)+m[0].length,hits[i+1] ? hits[i+1].index + (/^[.!?]/.test(hits[i+1][0]) ? 1 : 0) : undefined).trim())
      return (title ? title+":\n\n":"")+items.map((v,i)=>(i+1)+". "+v).join("\n")
    }
    if (p.length<220 || /\b(?:Dr|Mr|Mrs|Ms|Prof|St|etc|[A-Z])\./.test(p)) return p
    const parts=p.split(/([.!?]\s+)(?=[A-Z])/)
    let out="", size=0
    for(let i=0;i<parts.length;i+=2) {
      if(size>=290 || (size>=105 && /^(?:Also|Another|Next|Finally|Separately|However|The other|On the other|One more|The next|Moving on|One last|As for|In addition)\b/.test(parts[i]))) {
        out=out.trimEnd()+"\n\n";size=0
      }
      const chunk=parts[i]+(parts[i+1]||"")
      out+=chunk;size+=chunk.length
    }
    return out
  }
  return text.split("\n").map(format).join("\n")
}
export default defineHexConfig({
  transformations: {
    "clear-dictation": {
      name:"Clear dictation",description:"Correct explicit weekday and time revisions, trim repeated starts, group long prose and format enumerated lists.",transform:tidy
    }
  }
})
