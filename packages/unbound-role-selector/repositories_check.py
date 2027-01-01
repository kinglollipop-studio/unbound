"""Checks repository RPCs and adding a repository from the chat on stock OpenCode with a scripted model and stand-ins for gh and git.

Usage: repositories_check.py OPENCODE_BINARY [full]   (full turns on OpenCode's full code mode)
Set ROLE_SELECTOR_PACKAGE to test an extracted release package instead of the working directory.
"""
import base64,json,os,socket,subprocess,sys,tempfile,threading,time,urllib.error,urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlencode
from uuid import uuid4
BIN=sys.argv[1];FULL="full" in sys.argv;O=[]
PACKAGE=Path(os.environ.get("ROLE_SELECTOR_PACKAGE",Path(__file__).parent)).resolve()
def txt(m):
    c=m.get("content") or "";return c if isinstance(c,str) else "\n".join(p.get("text","") or "" for p in c)
class H(BaseHTTPRequestHandler):
    protocol_version="HTTP/1.1"
    def log_message(s,*a):pass
    def do_GET(s):s.send_response(200);s.send_header("content-length","2");s.end_headers();s.wfile.write(b"{}")
    def do_POST(s):
        b=json.loads(s.rfile.read(int(s.headers.get("content-length",0))) or b"{}");ms=b["messages"];d={"content":"Title"}
        if b.get("tools"):
            O.append(b);u=[txt(m) for m in ms if m["role"]=="user"][-1];d={"content":"Done."}
            if ms[-1]["role"]!="tool" and "ADD " in u:
                d={"tool_calls":[{"index":0,"id":"call_"+uuid4().hex[:8],"type":"function","function":{"name":"repository_add","arguments":json.dumps({"repository":u.split("ADD ")[1].split("\n")[0]})}}]}
        o="".join("data: "+json.dumps({"id":"x","object":"chat.completion.chunk","model":"m",**c})+"\n\n" for c in ({"choices":[{"index":0,"delta":{"role":"assistant",**d},"finish_reason":None}]},{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls" if "tool_calls" in d else "stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}))+"data: [DONE]\n\n"
        o=o.encode();s.send_response(200);s.send_header("content-type","text/event-stream");s.send_header("content-length",str(len(o)));s.end_headers();s.wfile.write(o)
srv=ThreadingHTTPServer(("127.0.0.1",0),H);srv.daemon_threads=True;threading.Thread(target=srv.serve_forever,daemon=True).start()
R=Path(tempfile.mkdtemp(prefix="repo-"));home=R/"home";(home/".config/opencode").mkdir(parents=True);stand=R/"bin";stand.mkdir()
clone_log=R/"clones"
real=subprocess.check_output(["which","git"],text=True).strip()
(stand/"gh").write_text("""#!/bin/sh
case "$2" in
  --paginate) printf '%s\\n' me/painted-garden-design me/painted-garden-site me/orchard me/unbound me/unbound-lab;;
  repos/me/*) echo "{\\"full_name\\":\\"${2#repos/}\\",\\"default_branch\\":\\"main\\"}";;
  *) echo "Not Found" >&2; exit 1;;
esac
""")
(stand/"git").write_text(f"""#!/bin/sh
[ "$1" = clone ] || exec {real} "$@"
printf '%s\\n' "$3" >> '{clone_log}'
{real} init -q "$4" && echo "PINEAPPLE" > "$4/README.md"
""")
for f in stand.iterdir():f.chmod(0o755)
(home/".config/opencode/opencode.json").write_text(json.dumps({"share":"disabled","autoupdate":False,"model":"fixture/m",**({"experimental":{"full_codemode":True}} if FULL else {}),
 "providers":{"fixture":{"package":"@opencode/ai/providers/openai-compatible","settings":{"baseURL":f"http://127.0.0.1:{srv.server_port}/v1","apiKey":"f"},"models":{"m":{"name":"m","capabilities":{"tools":True},"limit":{"context":100000,"output":4000}}}}},
 "plugins":[{"package":PACKAGE.as_uri()}]}))
with socket.socket() as p:p.bind(("127.0.0.1",0));port=p.getsockname()[1]
log=open(R/"log","w")
P=subprocess.Popen([BIN,"serve","--hostname","127.0.0.1","--port",str(port)],cwd=home,env={"PATH":f"{stand}:{os.environ['PATH']}","HOME":str(home),**{f"XDG_{var}_HOME":str(home/f".{name}") for var,name in (("CONFIG","config"),("DATA","data"),("CACHE","cache"),("STATE","state"))},"OPENCODE_SERVER_PASSWORD":"f","OPENCODE_PASSWORD":"f","NO_PROXY":"127.0.0.1","OPENCODE_DISABLE_MODELS_FETCH":"1","OPENCODE_DISABLE_AUTOUPDATE":"1"},stdout=log,stderr=log)
def call(m,path,b=None):
    r=urllib.request.Request(f"http://127.0.0.1:{port}{path}",method=m,data=None if b is None else json.dumps(b).encode(),headers={"authorization":"Basic "+base64.b64encode(b"opencode:f").decode(),"content-type":"application/json"})
    try:
        with urllib.request.urlopen(r,timeout=60) as x:raw=x.read()
    except urllib.error.HTTPError as e:raise RuntimeError(f"{m} {path} {e.code} {e.read()[:400]}")
    return json.loads(raw) if raw else {}
say=lambda s,t:call("POST",f"/api/session/{s}/prompt",{"text":t,"id":"msg_"+uuid4().hex,"metadata":{"unbound.owner":True}})
idle=lambda s:call("POST",f"/api/experimental/session/{s}/wait")
forms=lambda s:call("GET",f"/api/session/{s}/form")["data"]
asks=lambda s:call("GET",f"/api/session/{s}/permission")["data"]
def tool(s):
    parts=[p for m in sorted(call("GET",f"/api/session/{s}/message?limit=200")["data"],key=lambda m:m["time"]["created"]) if m["type"]=="assistant" for p in m["content"] if p["type"]=="tool"]
    return parts[-1]["state"] if parts else {}
def card(s):
    for _ in range(60):
        if forms(s):return forms(s)[0]
        time.sleep(.25)
    raise RuntimeError(f"no card: {tool(s)} {asks(s)}")
def answer(s,value):
    f=card(s);call("POST",f"/api/session/{s}/form/{f['id']}/reply",{"answer":{"q0":value}});idle(s);return f
def chat(name,project,file=None):
    w=home/"Projects"/name;w.mkdir(parents=True);subprocess.run([real,"init","-q","."],cwd=w)
    if file:(w/"opencode.jsonc").write_text(file)
    return w,call("POST","/api/session",{"title":name,"location":{"directory":str(w)},"metadata":{"unbound.sidebar":{"project":project}}})["data"]["id"]
bad=[]
def check(name,ok,seen=""):
    print("ok  " if ok else "FAIL",name,"" if ok else str(seen)[:900])
    if not ok:bad.append(name)
try:
    for _ in range(150):
        try:call("GET","/api/info");break
        except (OSError,RuntimeError):time.sleep(.2)
    print("OpenCode", call("GET", "/api/info").get("version"), "package", PACKAGE)
    one, first=chat("Bridge One",True)
    two, second=chat("Bridge Two",True)
    locations={s:urlencode({"location[directory]":str(w)}) for w,s in ((one,first),(two,second))}
    version=json.loads((PACKAGE/"package.json").read_text())["version"]
    for query in locations.values():
        for _ in range(50):
            if any(plugin["id"]=="unbound-role-selector" and plugin["state"]["status"]=="active"
                   for plugin in call("GET",f"/api/plugin?{query}")["data"]):break
            time.sleep(.1)
        else:raise RuntimeError(f"unbound-role-selector did not activate at {query}")
        loaded=call("POST",f"/api/rpc/unbound.role-selector/getInstructions?{query}",{"input":{}})["output"]["version"]
        assert loaded==version,(loaded,version)
    def rpc(s,method,**fields):
        return call("POST",f"/api/rpc/unbound.repositories/{method}?{locations[s]}",{"input":{"sessionID":s,**fields}})["output"]
    with ThreadPoolExecutor() as clients:
        requests=[(first,"me/bridge-shared"),(first,"me/bridge-other"),(first,"me/bridge-shared"),(second,"me/bridge-shared")]
        receipts=list(clients.map(lambda task: rpc(task[0],"attach",repository=task[1]),requests))
    check("two attaches at once are both retained",
          {row["alias"] for row in rpc(first,"listAttached")["repositories"]}=={"bridge-shared","bridge-other"},receipts)
    check("repeated attach never adds a second reference",
          sum(not receipts[n]["alreadyAttached"] for n in (0,2))==1 and
          rpc(first,"attach",repository="me/bridge-shared")["alreadyAttached"],receipts)
    shared=Path(receipts[0]["path"])/"README.md"
    for _ in range(80):
        if all(row["copyStatus"]=="ready" for row in rpc(first,"listAttached")["repositories"]):break
        time.sleep(.05)
    check("only one clone for a repository attached to two projects",
          shared.read_text().strip()=="PINEAPPLE" and clone_log.read_text().splitlines().count("https://github.com/me/bridge-shared.git")==1,
          clone_log.read_text())
    check("RPC attach did not ask for another approval",not forms(first) and not forms(second))
    check("detach is idempotent and only removes the selected reference",
          rpc(first,"detach",alias="bridge-shared")=={"alias":"bridge-shared","removed":True} and
          rpc(first,"detach",alias="bridge-shared")=={"alias":"bridge-shared","removed":False} and
          [row["alias"] for row in rpc(first,"listAttached")["repositories"]]==["bridge-other"])
    check("the other project and the shared checkout survive detach",
          shared.exists() and [(row["alias"],row["copyStatus"]) for row in rpc(second,"listAttached")["repositories"]]==[("bridge-shared","ready")])
    legacy=one/"opencode.json"
    legacy.write_text(json.dumps({"references":{"bridge-other":{"path":str(home/"other"),"description":"GitHub repository me/older. New work starts from origin/main. "}}}))
    def ambiguous():
        try:rpc(first,"detach",alias="bridge-other")
        except RuntimeError as error:return "ambiguous_alias" in str(error)
        return False
    check("detaching an ambiguous alias reports an error without deleting either definition",
          ambiguous() and ambiguous() and "bridge-other" in legacy.read_text() and "bridge-other" in (one/"opencode.jsonc").read_text())
    for kind,name in ((True,"project"),(False,"channel")):
        w,s=chat(name,kind,'{\n  // keep me\n  "model": "fixture/m",\n}\n')
        say(s,"hello");idle(s);check(f"{name}: the tool is offered directly",any(t["function"]["name"]=="repository_add" for t in O[-1]["tools"]),[t["function"]["name"] for t in O[-1]["tools"]])
        say(s,"ADD Painted Garden Design");f=card(s)
        check(f"{name}: the card names it",f["title"]==f"Add me/painted-garden-design to this {name}?" and not asks(s),(f,asks(s)))
        check(f"{name}: nothing is added while it waits","references" not in (w/"opencode.jsonc").read_text())
        answer(s,"me/painted-garden-design");got=tool(s);file=(w/"opencode.jsonc").read_text()
        check(f"{name}: added after the tap",got["status"]=="completed" and "Attached me/painted-garden-design" in json.dumps(got) and "// keep me" in file,(got,file))
        copy=home/"Repositories/github.com/me/painted-garden-design/README.md";check(f"{name}: the copy is there",copy.exists())
        time.sleep(2);call("GET","/api/info");listed=call("GET","/api/reference?location[directory]="+str(w))["data"]
        check(f"{name}: OpenCode lists it without a restart",any(r["name"]=="painted-garden-design" for r in listed) and P.poll() is None,listed)
        say(s,"hello again");idle(s);seen=json.dumps(O[-1]["messages"])
        check(f"{name}: the same chat is told about it","New work starts from origin/main" in seen and "painted-garden-design" in seen.replace("ADD King",""),seen[-1500:])
        child=call("POST","/api/session",{"title":"later","location":{"directory":str(w)}})["data"]["id"];say(child,"hi");idle(child)
        check(f"{name}: a new chat there is told too","New work starts from origin/main" in json.dumps(O[-1]["messages"]),json.dumps(O[-1]["messages"])[:1500])
        before=(w/"opencode.jsonc").read_text()
        say(s,"ADD painted garden design");idle(s);check(f"{name}: already attached asks nothing","already attached" in json.dumps(tool(s)) and not forms(s),tool(s))
        say(s,"ADD orchard");answer(s,"none");check(f"{name}: declined changes nothing","Nothing was added" in json.dumps(tool(s)) and (w/"opencode.jsonc").read_text()==before,tool(s))
        say(s,"ADD weather station");idle(s);check(f"{name}: no match gives the closest names","closest names" in json.dumps(tool(s)),tool(s))
        say(s,"ADD the painted garden repo");f=answer(s,"me/painted-garden-site")
        check(f"{name}: several matches are choices",sorted(o["value"] for o in f["fields"][0]["options"])==["me/painted-garden-design","me/painted-garden-site","none"] and "Attached me/painted-garden-site" in json.dumps(tool(s)),(f,tool(s)))
        say(s,"ADD orchard");card(s);call("POST",f"/api/session/{s}/interrupt",{});time.sleep(2)
        check(f"{name}: stopping takes the card away",not forms(s) and "orchard" not in (w/"opencode.jsonc").read_text(),(forms(s),tool(s)))
finally:
    P.terminate();P.wait(10)
print("log",R/"log")
sys.exit(bool(bad))
