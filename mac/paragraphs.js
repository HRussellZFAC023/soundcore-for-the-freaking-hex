import { execFile } from "node:child_process"

async function withParagraphs(input, context = {}) {
  const base = tidy(input, context)
  if (context.source === "typed-text" || /terminal|iterm|powershell|wezterm|alacritty|ghostty/i.test(context.application || "")) return base
  if (base.length < 340 || base.length > 5000 || /[\r\n\x60{}"“”]|https?:|@|--|[\\\/]|^\s*[-#*$>]|^\s*\d+[.)] |(?:^|\s)(?:sudo|git|curl|ssh|node|npm|brew|docker|python3?)\s/i.test(input)) return base
  if (/\b(?:Dr|Mr|Mrs|Ms|Prof|St|etc|[A-Z])\./.test(input) || /(?:^|\n)\d+[.)] /.test(base)) return base
  const flat = base.replace(/\n\n/g, " ")
  const sentences = flat.split(/(?<=[.!?]) +(?=[A-Z])/)
  if (sentences.length < 4 || sentences.length > 55) return base
  try {
    const stdout = await new Promise((resolve, reject) => {
      execFile("./soundcore-paragraphs", [], {input:flat, timeout:5000, maxBuffer:32768},
        (error, output) => error ? reject(error) : resolve(output))
    })
    if (!stdout.includes("\n\n") || stdout.replace(/\n\n/g," ") !== flat) return base
    // Reconstruct from original sentences. Prefer explicit topic cues to guesses.
    const proposed = new Set(stdout.split("\n\n").slice(1).map(p=>p.split(/(?<=[.!?]) +(?=[A-Z])/)[0]))
    const cue = /^(?:The next|Moving on|Separately|Finally|Another thing|The other|One more|As for|One last)\b/
    let out = sentences[0], last = 0
    for (let i=1;i<sentences.length;i++) {
      const newTopic = cue.test(sentences[i])
      const nearCue = sentences.slice(i+1,i+3).some(s=>cue.test(s))
      const split = i-last>=2 && i<sentences.length-1 &&
        (newTopic || (!nearCue && (proposed.has(sentences[i]) || i-last>=5)))
      if (split) last=i
      out += (split ? "\n\n" : " ") + sentences[i]
    }
    if (out.includes("\n\n") && out.replace(/\n\n/g," ")===flat) return out
  } catch { /* Denied, timed out or unavailable. Keep the local pass. */ }
  return base
}
