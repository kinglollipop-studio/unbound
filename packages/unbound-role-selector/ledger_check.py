"""Checks the ledger on a stock OpenCode with a scripted model, in under a minute.

Usage: ledger_check.py OPENCODE_BINARY
"""
import base64,json,os,signal,socket,subprocess,sys,tempfile,threading,time,urllib.error,urllib.request
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from uuid import uuid4
BIN=sys.argv[1];O=[]
def txt(m):
    c=m.get("content") or "";return c if isinstance(c,str) else "\n".join(p.get("text","") or "" for p in c)
class H(BaseHTTPRequestHandler):
    protocol_version="HTTP/1.1"
    def log_message(s,*a):pass
    def do_GET(s):s.send_response(200);s.send_header("content-length","2");s.end_headers();s.wfile.write(b"{}")
    def do_POST(s):
        b=json.loads(s.rfile.read(int(s.headers.get("content-length",0))) or b"{}");ms=b["messages"];tools=[t["function"]["name"] for t in b.get("tools",[])]
        d={"content":"Title"}
        if tools:
            O.append(b);last=ms[-1];u=[txt(m) for m in ms if m["role"]=="user" and not txt(m).startswith(("<ledger-note>","<ledger-check>"))][-1]
            if "summary that will be given to another agent" in txt(last) or "Update the existing checkpoint" in txt(last): d={"content":"## Objective\n- Test"}
            elif last["role"]=="tool": d={"content":"Noted."}
            # CALL <base64> makes the model send exactly that to the tool, without the words standing in the conversation.
            elif u.startswith(("CALL ","EDIT ")): d={"tool_calls":[{"index":0,"id":"call_"+uuid4().hex[:8],"type":"function","function":{"name":"ledger" if u[0]=="C" else "update_message","arguments":base64.b64decode(u.split()[1]).decode()}}]}
            elif u.startswith("HAND ") and txt(last).startswith("<ledger-check>"): d={"content":"<quiet>Kept.</quiet>"}
            elif u.startswith("HAND "): d={"tool_calls":[{"index":0,"id":"call_"+uuid4().hex[:8],"type":"function","function":{"name":"subagent","arguments":json.dumps({"agent":"general","description":"Shed prices","prompt":"Get the prices"})}}]}
            elif u.startswith("FILLER"): d={"content":"filler "*9000}
            else: d={"content":"Hello."}
        o="".join("data: "+json.dumps({"id":"x","object":"chat.completion.chunk","model":"m",**c})+"\n\n" for c in ({"choices":[{"index":0,"delta":{"role":"assistant",**d},"finish_reason":None}]},{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls" if "tool_calls" in d else "stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}))+"data: [DONE]\n\n"
        o=o.encode();s.send_response(200);s.send_header("content-type","text/event-stream");s.send_header("content-length",str(len(o)));s.end_headers();s.wfile.write(o)
srv=ThreadingHTTPServer(("127.0.0.1",0),H);srv.daemon_threads=True;threading.Thread(target=srv.serve_forever,daemon=True).start()
R=Path(tempfile.mkdtemp(prefix="ledger-"));home=R/"home";(home/".config/opencode").mkdir(parents=True)
# Two folders without Git, which OpenCode counts as one project.
garden,kitchen=R/"garden",R/"kitchen";garden.mkdir();kitchen.mkdir()
(home/".config/opencode/opencode.json").write_text(json.dumps({"share":"disabled","autoupdate":False,"model":"fixture/m","permissions":[{"action":"*","resource":"*","effect":"allow"}],
 "providers":{"fixture":{"package":"@opencode/ai/providers/openai-compatible","settings":{"baseURL":f"http://127.0.0.1:{srv.server_port}/v1","apiKey":"f"},"models":{"m":{"name":"m","capabilities":{"tools":True},"limit":{"context":100000,"output":4000}}}}},
 "plugins":[{"package":Path(__file__).resolve().parent.as_uri(),"options":{"quietLines":True,"messageUpdates":True}}]}))
log=open(R/"log","a")
def start():
    global P,port
    with socket.socket() as p:p.bind(("127.0.0.1",0));port=p.getsockname()[1]
    P=subprocess.Popen([BIN,"serve","--hostname","127.0.0.1","--port",str(port)],cwd=garden,env={"PATH":os.environ["PATH"],"HOME":str(home),"OPENCODE_SERVER_PASSWORD":"f","OPENCODE_PASSWORD":"f","NO_PROXY":"127.0.0.1","OPENCODE_DISABLE_MODELS_FETCH":"1","OPENCODE_DISABLE_AUTOUPDATE":"1"},stdout=log,stderr=log)
    for _ in range(150):
        try:call("GET","/api/info");break
        except (OSError,RuntimeError):time.sleep(.2)
def call(m,path,b=None):
    r=urllib.request.Request(f"http://127.0.0.1:{port}{path}",method=m,data=None if b is None else json.dumps(b).encode(),headers={"authorization":"Basic "+base64.b64encode(b"opencode:f").decode(),"content-type":"application/json"})
    try:
        with urllib.request.urlopen(r,timeout=60) as x:raw=x.read()
    except urllib.error.HTTPError as e:raise RuntimeError(f"{m} {path} {e.code} {e.read()[:400]}")
    return json.loads(raw) if raw else {}
new=lambda folder,**k:call("POST","/api/session",{"title":"t","location":{"directory":str(folder)},**k})["data"]["id"]
idle=lambda s:call("POST",f"/api/experimental/session/{s}/wait")
def say(s,t):
    i="msg_"+uuid4().hex;call("POST",f"/api/session/{s}/prompt",{"text":t,"id":i,"metadata":{"unbound.owner":True}});idle(s);return i
keep=lambda s,**what:say(s,"CALL "+base64.b64encode(json.dumps(what).encode()).decode())
events=[]
def listen():
    r=urllib.request.Request(f"http://127.0.0.1:{port}/api/event",headers={"authorization":"Basic "+base64.b64encode(b"opencode:f").decode()})
    try:
        for l in urllib.request.urlopen(r):
            if b"ledgerChanged" in l:events.append(json.loads(l.decode().split("data:",1)[1]))
    except OSError:pass
def rpc(name,body={}):
    # Plugins load on a folder's first use.
    for n in range(50):
        try:return call("POST",f"/api/rpc/unbound.role-selector/{name}?location[directory]={garden}",{"input":body})["output"]
        except RuntimeError as e:
            if n==49 or "rpc.unavailable" not in str(e):raise
            time.sleep(.2)
listed=lambda:rpc("getOpenRequests")
notes=lambda b,tag="<ledger-note>":[txt(m) for m in b["messages"] if txt(m).startswith(tag)]
whole=lambda b:json.dumps(b["messages"])
bad=[]
def check(name,ok,seen=""):
    print("ok  " if ok else "FAIL",name,"" if ok else str(seen)[-1500:],flush=True)
    if not ok:bad.append(name)
try:
    start();a=new(garden);threading.Thread(target=listen,daemon=True).start();time.sleep(.5)
    first=say(a,"Please build a shed, and paint it blue.");n=len(O)
    say(a,"Please also order three garden chairs.");say(a,"Thanks!");check("a message costs no note and no extra step",len(O)==n+2 and not notes(O[-1]),notes(O[-1]))
    m=keep(a,goals=[{"text":"Garden open in May","horizon":"long"}],ledgers=[{"text":"Shed","goals":[1],"steps":[{"text":"Prices"},{"text":"Order it","needs":[1]},{"text":"Shed stands","milestone":True,"due":time.strftime("%Y-%m-%d",time.localtime(time.time()+86400))}]}],
        requests=[{"text":"Build a shed","words":"build a shed","ledger":"Shed"},{"text":"Paint colour","state":"waiting","ask":"Pick a blue"},{"text":"Greenhouse","state":"parked"}])
    got=listed();items={x["request"]:x for x in got["items"]};shed=got["ledgers"][0]
    check("goals, a ledger and three lines are saved, linked to each other and to the right messages",len(items)==3 and items["Build a shed"]["requestID"]==first and items["Build a shed"]["ledger"]==shed["id"] and items["Paint colour"]["requestID"]==m and shed["steps"]==3,got)
    reply=[x for x in call("GET",f"/api/session/{a}/message?limit=200")["data"] if x["type"]=="assistant" and any(p["type"]=="text" and p["text"]=="Noted." for p in x["content"])]
    paint=items["Paint colour"];check("the waiting one knows the reply that asked, and since when",paint["messageID"]==reply[0]["id"] and paint["text"]=="Pick a blue" and paint["at"]>1e12,paint)
    time.sleep(.3);seen=rpc("getLedgers",{"directory":str(garden)});check("the app can read it and hears of the change",[e["type"] for e in events]==["rpc.unbound.role-selector.ledgerChanged"] and events[0]["data"]["directory"]==str(garden) and seen["ledgers"][0]["milestones"][0]["title"]=="Shed stands" and {r["state"] for r in seen["requests"]}=={"owner","parked"},(events,seen))
    look=rpc("getLookAhead")["items"];check("a look ahead sees the date",len(look)==1 and look[0]["sessionID"]==a and "Still open before it" in look[0]["text"],look)
    rpc("markLookAhead",{k:look[0][k] for k in ("directory","keys")});check("and finds it once",rpc("getLookAhead")["items"]==[],rpc("getLookAhead"))
    say(a,"Sky blue, please.");check("the owner's answer brings up what waits",any("Needs: Pick a blue" in x for x in notes(O[-1])[-1:]),notes(O[-1]))
    keep(a,ledgers=[{"id":shed["id"],"steps":[{"step":2,"state":"running"}]}]);check("a step can't start before what it needs","needs 1 (Prices) first" in whole(O[-1]),whole(O[-1]))
    keep(a,requests=[{"id":items["Build a shed"]["id"],"state":"done","proof":"PR 12 is still a draft"}]);check("an unfinished one can't be closed",len(listed()["items"])==3 and "isn't done yet" in whole(O[-1]),listed())
    keep(a,ledgers=[{"text":"Fence","steps":[{"text":"Paint it"}]}]);fence=next(x for x in listed()["ledgers"] if x["text"]=="Fence")
    keep(a,ledgers=[{"id":fence["id"],"state":"done","outcome":"The fence is blue","steps":[{"step":1,"state":"done","checked":"Looked at the fence"}]}],requests=[{"id":"Rgone","state":"done","proof":"Seen"}])
    check("one sentence closes a plan, also beside a wrong entry",len(listed()["ledgers"])==1 and "The fence is blue" in whole(O[-1]) and "There is no request Rgone" in whole(O[-1]),whole(O[-1])[-900:])
    for name,task in (("a task that doesn't exist","ses_"+"0"*26),("a main conversation",new(garden))):
        keep(a,requests=[{"id":items["Build a shed"]["id"],"task":task}]);check(name+" can't be named as the worker",f"There is no task {task}" in whole(O[-1]),whole(O[-1]))
    h=new(garden);say(h,"HAND it over");time.sleep(1);idle(h);seen=[x for b in O for x in notes(b,"<ledger-check>") if "Shed prices" in x]
    check("work handed out without a line is caught as the turn ends",seen and "ses_" in seen[0],[whole(b)[-600:] for b in O[-3:]])
    asked=[x for x in call("GET",f"/api/session/{h}/message?limit=200")["data"] if (x.get("metadata") or {}).get("check")];check("once, without a loop",len(asked)==1,asked)
    print("     counts",rpc("getLedgerCounts"))
    k=new(kitchen);say(k,"Hello");check("another folder without Git has its own ledger","Build a shed" not in whole(O[-1]))
    c=new(garden,parentID=a);say(c,"Hello");names=[t["function"]["name"] for t in O[-1]["tools"]];check("a task doesn't get the tool or the ledger","ledger" not in names and "Build a shed" not in whole(O[-1]),names)
    b=new(garden);ts=[threading.Thread(target=keep,args=(s,),kwargs={"requests":[{"text":f"Bed {i}"}]}) for i,s in enumerate((a,b))];[t.start() for t in ts];[t.join() for t in ts]
    check("nothing is lost when two conversations write at once",{"Bed 0","Bed 1"}<={x["request"] for x in listed()["items"]},listed())
    before=len(O);say(a,"One");say(a,"Two");one,two=[json.dumps(x["messages"])[:-1] for x in O[before:before+2]]
    check("an unchanged ledger keeps the prompt cache",two.startswith(one))
    keep(a,requests=[{"text":"Bench"}]);i=len(O)-1;say(a,"Three");x,y=json.dumps(O[i]["messages"])[:-1],json.dumps(O[-1]["messages"])
    check("a changed one keeps it too",y.startswith(x))
    P.send_signal(signal.SIGKILL);P.wait();start();got=listed();check("a killed server has it all",len(got["items"])==6 and len(got["ledgers"])==1,got)
    d=new(garden);say(d,"Hello");seen=whole(O[-1]);check("a new conversation sees it in its first turn",all(x in seen for x in ("Garden open in May","Build a shed","Greenhouse","Next milestone: Shed stands")),seen)
    say(a,"EDIT "+base64.b64encode(json.dumps({"words":"Hello","now":"Goodbye"}).encode()).decode())
    marks=[p["state"]["metadata"]["unbound.update"][0] for x in call("GET",f"/api/session/{a}/message?limit=200")["data"] if x["type"]=="assistant" for p in x["content"] if p.get("name")=="update_message"]
    check("the instructions name the tool","correct it where it stands with `update_message`" in whole(O[-1]))
    check("an earlier reply can be marked as updated",[m["now"] for m in marks]==["Goodbye"] and marks[0]["messageID"].startswith("msg_"),marks)
    for _ in range(2):say(a,"FILLER")
    call("POST",f"/api/session/{a}/compact",{});time.sleep(1);idle(a);say(a,"After");seen=[txt(x) for x in O[-1]["messages"]]
    point=[x for x in seen if x.startswith("<conversation-checkpoint>")];check("a compaction puts it beside the summary",point and "<ledger>" in point[0] and "Greenhouse" in point[0],[x[:300] for x in seen])
    say(a,"Again");got=[x for x in notes(O[-1]) if "summarized" in x]
    check("after it, a request without a line comes up once",len(got)==1 and '- "Please also order three garden chairs."' in got[0] and "build a shed" not in got[0],notes(O[-1]))
finally:
    P.kill();P.wait(10)
    for l in open(R/"log").read().splitlines():
        if "unbound" in l and ("rror" in l or "unbound ledger" in l):print("LOG",l[:300])
sys.exit(bool(bad))
