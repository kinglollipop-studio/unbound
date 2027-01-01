"""Checks reactions both ways on a stock OpenCode with a scripted model.

Usage: reactions_check.py OPENCODE_BINARY [full]   (full turns on OpenCode's full code mode)
"""
import base64,json,os,socket,subprocess,sys,tempfile,threading,time,urllib.error,urllib.request
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from uuid import uuid4
BIN=sys.argv[1];FULL="full" in sys.argv;O=[]
def txt(m):
    c=m.get("content") or "";return c if isinstance(c,str) else "\n".join(p.get("text","") or "" for p in c)
class H(BaseHTTPRequestHandler):
    protocol_version="HTTP/1.1"
    def log_message(s,*a):pass
    def do_GET(s):s.send_response(200);s.send_header("content-length","2");s.end_headers();s.wfile.write(b"{}")
    def do_POST(s):
        b=json.loads(s.rfile.read(int(s.headers.get("content-length",0))) or b"{}");ms=b["messages"];tools=[t["function"]["name"] for t in b.get("tools",[])]
        d={"content":"Title"};full=10
        if tools:
            O.append(b);last=ms[-1];u=[txt(m) for m in ms if m["role"]=="user"][-1]
            call=lambda n,a:{"index":0,"id":"call_"+uuid4().hex[:8],"type":"function","function":{"name":n,"arguments":json.dumps(a)}}
            if "summary that will be given to another agent" in txt(last) or "Update the existing checkpoint" in txt(last): d={"content":"## Objective\n- Test"}
            elif last["role"]=="tool": d={"content":"" if "ONLYREACT" in u else "Done working."}
            elif "ONLYREACT" in u or "BOTH" in u:
                c=[call("react",{"emoji":"❤️" if "ONLYREACT" in u else "👀"})]
                if "BOTH" in u: c.append({**(call("execute",{"code":"return 1"}) if FULL else call("shell",{"command":"sleep 3","description":"wait"})),"index":1})
                d={"tool_calls":c}
            elif "FILLER" in u: d={"content":"filler "*9000}
            else: d={"content":"Shall I publish it?"}
            if txt(last)=="FULL": full=97000
        o="".join("data: "+json.dumps({"id":"x","object":"chat.completion.chunk","model":"m",**c})+"\n\n" for c in ({"choices":[{"index":0,"delta":{"role":"assistant",**d},"finish_reason":None}]},{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls" if "tool_calls" in d else "stop"}],"usage":{"prompt_tokens":full,"completion_tokens":5,"total_tokens":full+5}}))+"data: [DONE]\n\n"
        o=o.encode();s.send_response(200);s.send_header("content-type","text/event-stream");s.send_header("content-length",str(len(o)));s.end_headers();s.wfile.write(o)
srv=ThreadingHTTPServer(("127.0.0.1",0),H);srv.daemon_threads=True;threading.Thread(target=srv.serve_forever,daemon=True).start()
R=Path(tempfile.mkdtemp(prefix="react-"));home=R/"home";(home/".config/opencode").mkdir(parents=True);w=R/"p";w.mkdir();subprocess.run("git init -q .",shell=True,cwd=w)
(home/".config/opencode/opencode.json").write_text(json.dumps({"share":"disabled","autoupdate":False,"model":"fixture/m","permissions":[{"action":"*","resource":"*","effect":"allow"}],**({"experimental":{"full_codemode":True}} if FULL else {}),
 "providers":{"fixture":{"package":"@opencode/ai/providers/openai-compatible","settings":{"baseURL":f"http://127.0.0.1:{srv.server_port}/v1","apiKey":"f"},"models":{"m":{"name":"m","capabilities":{"tools":True},"limit":{"context":100000,"output":4000}}}}},
 "plugins":[{"package":Path(__file__).resolve().parent.as_uri(),"options":{"reactions":True}}]}))
with socket.socket() as p:p.bind(("127.0.0.1",0));port=p.getsockname()[1]
log=open(R/"log","w")
P=subprocess.Popen([BIN,"serve","--hostname","127.0.0.1","--port",str(port)],cwd=w,env={"PATH":os.environ["PATH"],"HOME":str(home),"OPENCODE_SERVER_PASSWORD":"f","OPENCODE_PASSWORD":"f","NO_PROXY":"127.0.0.1","OPENCODE_DISABLE_MODELS_FETCH":"1","OPENCODE_DISABLE_AUTOUPDATE":"1"},stdout=log,stderr=log)
def call(m,path,b=None):
    r=urllib.request.Request(f"http://127.0.0.1:{port}{path}",method=m,data=None if b is None else json.dumps(b).encode(),headers={"authorization":"Basic "+base64.b64encode(b"opencode:f").decode(),"content-type":"application/json"})
    try:
        with urllib.request.urlopen(r,timeout=60) as x:raw=x.read()
    except urllib.error.HTTPError as e:raise RuntimeError(f"{m} {path} {e.code} {e.read()[:400]}")
    return json.loads(raw) if raw else {}
def say(s,t,wait=True):
    i="msg_"+uuid4().hex;call("POST",f"/api/session/{s}/prompt",{"text":t,"id":i,"metadata":{"unbound.owner":True}})
    if wait:call("POST",f"/api/experimental/session/{s}/wait")
    return i
rows=lambda s:sorted(call("GET",f"/api/session/{s}/message?limit=200")["data"],key=lambda m:m["time"]["created"])
def note(s,e,mid,resume,removed=False):
    i="msg_"+uuid4().hex
    call("POST",f"/api/session/{s}/synthetic",{"id":i,"text":f"The owner reacted {e} to your message:\n> Shall I publish it?","metadata":{"source":"unbound-reaction","unbound.reaction":{"messageID":mid,"emoji":e}},"resume":resume});return i
inbox=lambda s:[(x["type"],x["payload"].get("metadata")) for x in call("GET",f"/api/session/{s}/inbox")["data"]]
bad=[]
def check(name,ok,seen=""):
    print("ok  " if ok else "FAIL",name,"" if ok else str(seen)[:600])
    if not ok:bad.append(name)
idle=lambda s:call("POST",f"/api/experimental/session/{s}/wait")
tool=lambda s:[p for m in rows(s) if m["type"]=="assistant" for p in m["content"] if p["type"]=="tool" and p["name"]=="react"]
try:
    for _ in range(150):
        try:call("GET","/api/info");break
        except (OSError,RuntimeError):time.sleep(.2)
    s=call("POST","/api/session",{"title":"t","location":{"directory":str(w)}})["data"]["id"]
    m=say(s,"BOTH please fix");got=tool(s)[-1]["state"]
    check("the agent's reaction is stored with the owner's message",got.get("metadata",{}).get("unbound.reaction")=={"emoji":"\U0001F440","messageID":m},got)
    check("it costs no extra request beside other work",len(O)==2,len(O))
    say(s,"hello");a=[x for x in rows(s) if x["type"]=="assistant"][-1]["id"];n=len(O)
    i=note(s,"\u2764\ufe0f",a,False);time.sleep(2);check("the owner's reaction starts nothing",len(O)==n and len(inbox(s))==1,inbox(s))
    call("DELETE",f"/api/session/{s}/inbox/{i}");check("it can be taken back unread",not inbox(s))
    note(s,"\u2764\ufe0f",a,False);say(s,"next");check("the next turn reads it",any("reacted \u2764" in txt(x) for x in O[-1]["messages"]))
    if not FULL:
        n=len(O);say(s,"BOTH again",False);time.sleep(1.5);note(s,"\U0001F389",a,False);idle(s)
        check("a running agent reads it at its next step",len(O)-n==2 and any("\U0001F389" in txt(x) for x in O[-1]["messages"]))
    n=len(O);note(s,"\U0001F44D",a,True);time.sleep(1);idle(s);check("an answer starts the agent once",len(O)-n==1,len(O)-n)
    for turn in range(2):
        call("POST",f"/api/session/{s}/compact",{});time.sleep(1);idle(s);say(s,"after")
        seen=[txt(x) for x in O[-1]["messages"]];count=sum(x.count("reacted \U0001F44D") for x in seen)
        label=any("[Synthetic context]: The owner reacted \U0001F44D" in x for x in seen)
        check(f"after compaction {turn+1} the answer is there once ({'in the recent text' if label else 'beside the summary'})",count==1 and any(x.startswith("<conversation-checkpoint>") for x in seen) and label==(turn==0),(count,[m for m in rows(s) if m["type"]=="compaction"],[x[:300] for x in seen[1:]]))
        if turn==0:
            for _ in range(2):say(s,"FILLER")
    # The next request after a full window compacts first, with the answer that started it.
    s=call("POST","/api/session",{"title":"t","location":{"directory":str(w)}})["data"]["id"]
    say(s,"FILLER");say(s,"FULL");a=[x for x in rows(s) if x["type"]=="assistant"][-1]["id"]
    note(s,"\U0001F44D",a,True);time.sleep(1);idle(s)
    done=lambda:sum(m["type"]=="compaction" for m in rows(s));check("an answer can start a compaction",done()==1,[m["type"] for m in rows(s)])
    for _ in range(2):say(s,"FILLER")
    call("POST",f"/api/session/{s}/compact",{});time.sleep(1);idle(s);say(s,"after")
    seen=[txt(x) for x in O[-1]["messages"]];count=sum(x.count("reacted \U0001F44D") for x in seen)
    check("the answer is still there after the next compaction",done()==2 and count==1,(done(),count,[x[:1500] for x in seen[1:]]))
finally:
    P.terminate();P.wait(10)
sys.exit(bool(bad))
