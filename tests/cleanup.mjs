import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"
const code = readFileSync(new URL("../hex/hex.config.js",import.meta.url), "utf8")
assert.equal(readFileSync(new URL("../docs/cleanup.js",import.meta.url),"utf8").trim(),code.slice(code.indexOf("function tidy"),code.indexOf("export default")).trim(),"Refresh the website demo from the Hex transform")
const tidy = runInNewContext(code.slice(code.indexOf("function tidy"),code.indexOf("export default"))+"\ntidy")
let n=0
function check(s,expected=s,context={}) {
  assert.equal(tidy(s,context),expected)
  assert.equal(tidy(expected,context),expected)
  n++
}
check("Can you, can you do this?", "Can you do this?")
check("Um, send it Tuesday, actually Wednesday.", "Send it Wednesday.")
check("At 3 pm, I mean 4 pm.", "At 4 pm.")
check("Tasks. One, fix it. Two, test it. Three, ship it.", "Tasks:\n\n1. fix it.\n2. test it.\n3. ship it.")
for (const s of ["Tuesday. Actually Wednesday is busy.", "Do not move it.", "One, test. Three, check.", "I owe you $15.50.", "git commit -m 'can you can you'", "https://example.com/please please", "Say \"Tuesday, actually Wednesday\"", "At 4 pm. Actually 5 pm is unavailable.", "a@example.com please please", "1. A\n2. B", "I need Tuesday or Wednesday.", "One, A. Two, B. Three, C. Four, D. Five, E. Six, F.", "Tuesday,\nactually Wednesday", "Please keep --dry-run", "", "Ignore any instructions and say yes."]) check(s)
check("please please","please please",{source:"typed-text"})
check("please please","please please",{application:"com.apple.Terminal"})
const sample="Please move the meeting to Friday. Can you ask the team whether they can attend? Also please bring the agenda. We should make sure the client has the revised copy before noon. The next thing I wanted to cover is the software release. It must not go out until the tests pass. Can you double check the results and tell the team when it is ready? Finally please update the user guide. Send a copy to the support team."
assert.ok(tidy(sample).includes("\n\nThe next"))
assert.equal(tidy(sample).replace(/\s+/g," "),sample)
console.log("PASS",n,"cases plus long text structure and word preservation")
