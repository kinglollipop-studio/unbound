import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync } from "node:fs"
import { createServer } from "node:http"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { setTimeout as sleep } from "node:timers/promises"

const root=mkdtempSync("/tmp/opencode/hide-rewrite.")
console.log(root)
const home=join(root,"home"), project=join(root,"project"), plugin=join(root,"plugin"), config=join(home,".config/opencode")
for(const p of [project,plugin,config]) mkdirSync(p,{recursive:true})

const shared="quartz-duplicate-marker"
const toolMarker = "fixture-tool-secret-start"
const toolText = `${toolMarker} ${"🟥".repeat(1400)} fixture-tool-secret-end`
writeFileSync(join(plugin,"package.json"),JSON.stringify({name:"test-hide-rewrite",version:"0.0.1",main:"index.mjs",type:"module"}))
writeFileSync(join(plugin,"index.mjs"),`
import {readFileSync,appendFileSync} from "node:fs"
export default {id:"test.hide-rewrite", async setup(ctx){
  await ctx.tool.transform(tools=>tools.add({name:"fixture_result", description:"Read a synthetic fixture", options:{codemode:false},
    input:{type:"object",properties:{},additionalProperties:false},execute:async()=>({content:[{type:"text",text:${JSON.stringify(toolText)}}]})}))
}}`)

const requests=[]
let rejectNextTurn=false;
let rejectNextCompact=false
let started, finish;
const waiting = new Promise(resolve=>{started=resolve});
let duplicateCalls=0
const fixture=createServer(async(req,res)=>{
  try{
    let data="";
    for await(const chunk of req)data+=chunk
    const payload=JSON.parse(data), text=JSON.stringify(payload.messages)
    const compact=text.includes("## Objective")&&text.includes("## Requirements")
    const entry={kind:compact?"compaction":"other",messages:payload.messages,rejected:false}
    requests.push(entry)
    if (!compact && rejectNextTurn && text.includes("force-primary-context-overflow")) {
      rejectNextTurn=false;
      entry.rejected=true;
      res.writeHead(400,{"content-type":"application/json"});
      return res.end(JSON.stringify({error:{type:"invalid_request_error",code:"context_length_exceeded",message:"maximum context length exceeded"}}));
    }
    if(compact&&rejectNextCompact){
      rejectNextCompact=false
      entry.rejected=true
      res.writeHead(413,{"content-type":"application/json"})
      return res.end(JSON.stringify({error:{type:"request_too_large",message:"request body too large",code:"request_too_large"}}))
    }
    const last=payload.messages.findLastIndex(m=>m.role==="user")
    if (payload.messages[last]?.content === "hold for busy check") {
      await new Promise(resolve=>{finish=resolve; started();});
    }
    const callTool=!compact&&payload.tools?.some(t=>t.function?.name==="fixture_result")&&
      payload.messages[last]?.content===shared&&!payload.messages.slice(last+1).some(m=>m.role==="tool") && ++duplicateCalls===2
    const answer=compact ? (text.includes(shared) ? `## Objective\nOne ${shared} was in the input.` : "## Objective\nNothing about that marker.") : "A fixture reply."
    if(!payload.stream){
      res.setHeader("content-type","application/json")
      return res.end(JSON.stringify({id:"a",object:"chat.completion",model:"m",choices:[{index:0,message:{role:"assistant",content:answer},finish_reason:"stop"}],usage:{prompt_tokens:20,completion_tokens:5,total_tokens:25}}))
    }
    const delta=callTool?{tool_calls:[{index:0,id:`call_${crypto.randomUUID().slice(0,8)}`,type:"function",function:{name:"fixture_result",arguments:"{}"}}]}:{content:answer}
    res.setHeader("content-type","text/event-stream")
    for(const choice of [{delta:{role:"assistant",...delta},finish_reason:null},{delta:{},finish_reason:callTool?"tool_calls":"stop"}])
      res.write(`data: ${JSON.stringify({id:"a",object:"chat.completion.chunk",model:"m",choices:[{index:0,...choice}]})}\n\n`)
    res.end("data: [DONE]\n\n")
  }catch(error){res.writeHead(500).end(error.message)}
})
const listen=(server)=>new Promise(resolve=>server.listen(0,"127.0.0.1",resolve))
await listen(fixture)
const reserved=createServer()
await listen(reserved)
const port=reserved.address().port
await new Promise(resolve=>reserved.close(resolve))
writeFileSync(join(config,"opencode.json"),JSON.stringify({
  share:"disabled",autoupdate:false,model:"fixture/m",permissions:[{action:"*",resource:"*",effect:"allow"}],
  providers:{fixture:{package:"@opencode/ai/providers/openai-compatible",settings:{baseURL:`http://127.0.0.1:${fixture.address().port}/v1`,apiKey:"fixture"},models:{m:{name:"m",capabilities:{tools:true},limit:{context:100000,output:4000}}}}},
  plugins:[{package:plugin},{package:fileURLToPath(new URL("./",import.meta.url)),options:{origin:`http://127.0.0.1:${port}`}}]
}))
const secret=crypto.randomUUID();
let output="";
function launch() {
  const child=spawn(process.argv[2] ?? "/usr/local/bin/opencode",["serve","--hostname","127.0.0.1","--port",`${port}`],{
  cwd:project,env:{PATH:process.env.PATH,HOME:home,OPENCODE_SERVER_PASSWORD:secret,OPENCODE_PASSWORD:secret,NO_PROXY:"127.0.0.1",OPENCODE_DISABLE_MODELS_FETCH:"1",TMPDIR:root,PYTHONDONTWRITEBYTECODE:"1",OPENCODE_LOG_LEVEL:"DEBUG"},stdio:["ignore","pipe","pipe"]
})
  for(const stream of [child.stdout,child.stderr])stream.on("data",c=>output+=c);
  return child;
}
let child=launch();
async function stop() {
  if(child.exitCode!==null||child.signalCode!==null) return;
  await new Promise(resolve=>{child.once("exit",resolve);child.kill("SIGTERM");});
}
const http=async(method,path,data)=>{
  const r=await fetch(`http://127.0.0.1:${port}${path}`,{method,headers:{authorization:`Basic ${Buffer.from(`opencode:${secret}`).toString("base64")}`,"content-type":"application/json"},body:data===undefined?undefined:JSON.stringify(data),signal:AbortSignal.timeout(12000)})
  const text=await r.text()
  assert.ok(r.ok,`${method} ${path}: ${r.status} ${text.slice(0,300)}`)
  return text?JSON.parse(text):undefined
}
const snap=(start)=>JSON.stringify(requests.slice(start))
const msg=()=>`msg_${crypto.randomUUID().replaceAll("-","")}`
const toRecent=(m)=>{
  if(m.type==="user")return `[User]: ${m.text}`
  if(m.type!=="assistant")return ""
  return m.content.flatMap(p=>{
    if(p.type==="text")return [`[Assistant]: ${p.text}`]
    if(p.type!=="tool")return []
    const line=`[Assistant tool call]: ${p.name}(${typeof p.state.input==="string"?p.state.input:JSON.stringify(p.state.input)})`
    if(p.state.status==="error")return [line,`[Tool error]: ${p.state.error.message}`]
    if(p.state.status!=="completed")return [line]
    const original=p.state.content.map(x=>x.type==="text"?x.text:`[Attached ${x.mime}${x.name===undefined?"":`: ${x.name}`}]`).join("\n")
    const short=[...original].slice(0,1250).join("")
    return [line,`[Tool result]: ${short===original?original:`${short}\n[truncated]`}`]
  }).join("\n")
}
const block=(start)=>requests.slice(start).flatMap(r=>r.messages).find(m=>typeof m.content==="string"&&m.content.startsWith("<conversation-checkpoint>"))?.content
const matches=(value,term)=>value.split(term).length-1
async function ready() {
  for(let i=0;;i++){try{const info=await http("GET","/api/info"); assert.equal(info.version,"2.6.7"); assert.equal(info.pid,child.pid);break}catch(e){if(i===60||child.exitCode!==null)throw e;await sleep(100)}}
}
try{
  await ready();
  const session=(await http("POST","/api/session",{title:"Synthetic fixture",location:{directory:project}})).data.id
  const base=`/api/session/${session}`
  const wait=()=>http("POST",`/api/experimental/session/${session}/wait`)
  const say=async(text,mid=msg())=>{await http("POST",`${base}/prompt`,{text,id:mid,files:[]});await wait();return mid}
  const rows=async()=>(await http("GET",`${base}/message?limit=200&order=asc`)).data
  const compact=async()=>{await http("POST",`${base}/compact`,{});await wait();const c=(await rows()).findLast(m=>m.type==="compaction");assert.equal(c.status,"completed");return c}
  const rpc=(method,input,directory=project)=>http("POST",`/api/rpc/unbound.message-delete/${method}?${new URLSearchParams({"location[directory]":directory})}`,{input:{sessionID:session,...input}}).then(r=>r.data?.output ?? r.output);
  const list=()=>rpc("list");
  const change=async(method,messageID)=>(await rpc(method,{messageID,revision:(await list()).revision}));
  const initial=await say("original-unique-marker "+ "a🟧".repeat(1500));
  assert.deepEqual(await list(),{available:true,revision:0,removedIDs:[],rootIDs:[]});
  const inventory=await http("GET",`/api/plugin?${new URLSearchParams({"location[directory]":project})}`);
  assert.equal(inventory.data.find(p=>p.id==="unbound.message-delete")?.features.rpc,true);
  await say("abcdefg ".repeat(17000));
  const before=await say("delete-before-compaction-marker");
  const first=await say(shared);
  const second=await say(shared);
  const history=await rows();
  const at=history.findIndex(m=>m.id===second);
  const hidden=[second,...history.slice(at+1).filter(m=>m.type==="assistant").map(m=>m.id)];
  const preHidden=[before,...history.slice(history.findIndex(m=>m.id===before)+1,history.findIndex(m=>m.id===first)).filter(m=>m.type==="assistant").map(m=>m.id)];
  assert.ok(history.slice(at+1).some(m=>m.type==="assistant"&&m.content.some(p=>p.type==="tool"&&p.state.status==="completed")));
  assert.equal((await change("delete",before)).status,"ok");
  assert.deepEqual((await list()).removedIDs,preHidden);
  assert.equal((await rpc("delete",{messageID:before,revision:0})).status,"unchanged");
  assert.equal((await rpc("delete",{messageID:second,revision:0})).status,"conflict");
  let start=requests.length;
  const firstCompact=await compact();
  assert.doesNotMatch(snap(start),/delete-before-compaction-marker/);
  assert.match(firstCompact.summary,/quartz-duplicate-marker/);
  const all=await rows(), kept=all.slice(all.findIndex(m=>m.id===firstCompact.metadata.keepID),all.findIndex(m=>m.id===firstCompact.id));
  const projectRecent=(hidden)=>kept.filter(m=>!hidden.includes(m.id)).map(toRecent).filter(Boolean).join("\n\n");
  const original=projectRecent([]), beforeHidden=projectRecent(preHidden), after=projectRecent([...hidden,...preHidden]);
  assert.equal(matches(original,`[User]: ${shared}`),2);
  assert.equal(matches(after,`[User]: ${shared}`),1);
  assert.match(original,/fixture-tool-secret-start[^]*\[truncated\]/);
  start=requests.length;
  await say("establish before and after bytes");
  const raw=block(start);
  assert.ok(raw.includes(`\n\n<recent-context>\n${beforeHidden}\n</recent-context>`),"Delete before compaction must be missing from recent replay");
  const expected=raw.replace(`\n\n<recent-context>\n${beforeHidden}\n</recent-context>`,`\n\n<recent-context>\n${after}\n</recent-context>`);
  assert.equal((await change("delete",second)).status,"ok");
  start=requests.length;
  await say("new prompt after deletion");
  assert.equal(block(start),expected);
  assert.doesNotMatch(block(start),/fixture-tool-secret|delete-before-compaction-marker/);
  start=requests.length;
  await say("more input");
  assert.equal(block(start),expected);
  start=requests.length;
  await http("POST",`${base}/generate`,{prompt:"side call",files:[]});
  assert.equal(block(start),expected);
  console.log("PASS duplicate IDs, truncated result, Delete before and after compaction, exact stable replay");
  assert.match(JSON.stringify(await rows()),/fixture-tool-secret-start/);
  assert.equal((await change("restore",second)).status,"ok");
  start=requests.length;
  await say("undo");
  assert.equal(block(start),raw);
  console.log("PASS Undo restores the exact original bytes for the restored ID and leaves the other ID hidden");
  assert.equal((await change("delete",initial)).status,"ok");
  start=requests.length;
  await http("PATCH",base,{title:""});
  assert.doesNotMatch(snap(start),/original-unique-marker/);
  console.log("PASS retitle omits a deleted first user message");
  const form=(await http("POST",`${base}/form`,{title:"fixture form",fields:[{key:"q",type:"string",title:"question",required:true}]})).data;
  assert.ok(form.id);
  assert.equal((await change("delete",first)).status,"busy");
  console.log("PASS pending form prevents Delete");
  await http("DELETE",`${base}/form/${form.id}`);
  await http("POST",`${base}/prompt`,{text:"hold for busy check",id:msg(),files:[]});
  await waiting;
  try { assert.equal((await change("delete",first)).status,"busy"); }
  finally { finish(); }
  await wait();
  console.log("PASS a running turn prevents Delete");
  const queued=(await http("POST",`${base}/prompt`,{text:"pending request",id:msg(),files:[],resume:false})).data;
  const beforeQueue=await list();
  assert.equal((await change("delete",first)).status,"busy");
  assert.deepEqual(await list(),beforeQueue);
  await http("DELETE",`${base}/inbox/${queued.id}`);
  console.log("PASS an inbox item blocks Delete even when the agent is not running");

  const other=join(root,"other");
  mkdirSync(other);
  const foreign=(await http("POST","/api/session",{title:"Other location",location:{directory:other}})).data.id;
  assert.equal((await rpc("list",{sessionID:foreign})).available,false);
  assert.equal((await rpc("delete",{sessionID:foreign,messageID:first,revision:0})).status,"unavailable");
  console.log("PASS RPC cannot act on a session through a different location");

  const snapshot=(await http("GET",`/api/experimental/session/${session}/export`)).data;
  const originalUser=snapshot.messages.find(row=>row.type==="user");
  for(const native of [false,true]) {
    const copy={...snapshot.info,id:`ses_${crypto.randomUUID().replaceAll("-","")}`};
    const user={...originalUser,id:msg()+".external",text:"opaque-fixture-marker"};
    const cp={...firstCompact,id:msg(),metadata:native?{}:{recent:"[User]: opaque-fixture-marker"},
      ...(native?{native:{messages:[{role:"user",content:[{type:"text",text:user.text}]}]}}:{})};
    const imported=(await http("POST","/api/experimental/session/import",{info:copy,messages:[user,cp]})).data;
    const deleteEarly=await rpc("delete",{sessionID:imported.id,messageID:user.id,revision:0});
    assert.equal(deleteEarly.status,"unsupported");
    assert.deepEqual(deleteEarly.removedIDs,[]);
    // Native imported message IDs are strings prefixed by msg_, not limited to generated alphanumerics.
    if(!native){
      const later=msg()+".external";
      await http("POST",`/api/session/${imported.id}/prompt`,{text:"Settled after checkpoint",id:later,files:[]});
      await http("POST",`/api/experimental/session/${imported.id}/wait`);
      assert.equal((await rpc("delete",{sessionID:imported.id,messageID:later,revision:0})).status,"ok");
    }
  }
  console.log("PASS legacy and opaque earlier history reject a misleading Delete while later stock IDs remain selectable");

  const saved=await list();
  await stop();
  child=launch();
  await ready();
  start=requests.length;
  await say("first prompt after restarting the fixture server");
  assert.deepEqual(await list(),saved);
  assert.doesNotMatch(snap(start),/delete-before-compaction-marker/);
  console.log("PASS removal, revision and model filtering persist across a stock server restart");
  if (process.argv.includes("--primary-overflow")) {
    // Same native fallback as --known-limit, entered directly after the ordinary request overflows.
    rejectNextTurn=true;
    start=requests.length;
    await say("force-primary-context-overflow");
    const attempt=requests.slice(start);
    const firstTurn=attempt.find(r=>r.kind==="other");
    assert.equal(firstTurn.rejected,true);
    assert.doesNotMatch(JSON.stringify(firstTurn),/delete-before-compaction-marker/);
    const firstCompaction=attempt.find(r=>r.kind==="compaction");
    assert.ok(firstCompaction&&!firstCompaction.rejected);
    assert.match(JSON.stringify(firstCompaction),/delete-before-compaction-marker/);
    console.log("EXPECTED LIMIT: compaction after a primary context overflow used previous raw recent text");
  } else if(process.argv.includes("--known-limit")){
    // Expected failure of the no-leak guarantee on stock 2.6.7. Default runs skip this provider-error branch.
    // The return to raw storage happens after the compaction hook in flattenAndDropOldest().
    rejectNextCompact=true;
    start=requests.length;
    await compact();
    const calls=requests.slice(start).filter(r=>r.kind==="compaction");
    assert.ok(calls[0].rejected && calls.length>=2);
    assert.doesNotMatch(JSON.stringify(calls[0]),/delete-before-compaction-marker/);
    assert.match(JSON.stringify(calls[1]),/delete-before-compaction-marker/);
    console.log("EXPECTED LIMIT: stock overflow retry used previous raw recent text");
  }
}finally{
  writeFileSync(join(root,"server.log"),output)
  writeFileSync(join(root,"requests.json"),JSON.stringify(requests,null,2))
  await stop()
  fixture.close()
}