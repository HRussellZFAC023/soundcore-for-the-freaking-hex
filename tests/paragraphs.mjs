import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"
import assert from "node:assert/strict"
const read = path=>readFileSync(new URL(path,import.meta.url),"utf8")
const base=read("../hex/hex.config.js").split("export default")[0].replace(/^import .*$/gm,"")
const extra=read("../mac/paragraphs.js").split("async function")[1]
const sample="Please move the meeting to Friday. Can you ask the team whether they can attend? Also please bring the agenda. We should make sure the client has the revised copy before noon. The next thing I wanted to cover is the software release. It must not go out until the tests pass. Can you double check the results and tell the team when it is ready? Finally please update the user guide. Send a copy to the support team."
const local=runInNewContext(base+"\ntidy")(sample)
let calls=0
for (const result of [null,"Bad output","Wrong\n\ntext",sample.replace("The next","\n\nThe next"),sample.replace(" The next","\n\nThe next")]) {
  const execFile=(exe,args,opts,callback)=>{
    calls++
    assert.equal(exe,"./soundcore-paragraphs")
    assert.equal(args.length,0)
    assert.equal(opts.input,sample)
    if(result===null) return callback(Error("denied"))
    callback(null,result)
  }
  const fn=runInNewContext(base+"\nasync function"+extra+"\nwithParagraphs",{execFile})
  assert.equal(await fn(sample,{source:"typed-text"}),sample)
  assert.equal(await fn(sample,{application:"Terminal"}),sample)
  assert.equal(await fn("Short."),"Short.")
  const answer=await fn(sample)
  if(result?.replace(/\n\n/g," ")===sample) assert.ok(answer.includes("\n\nThe next"))
  else assert.equal(answer,local)
  assert.equal(answer.replace(/\n\n/g," "),sample)
}
assert.equal(calls,5)
console.log("PASS helper isolation, refusal, changed output and valid paragraph decisions")
