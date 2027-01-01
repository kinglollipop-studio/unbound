import base64,http.server,json,os,signal,socket,socketserver,subprocess,sys,tempfile,threading,time,urllib.request,urllib.error
from pathlib import Path
BIN,PLUG=sys.argv[1:3]; SEEN=[]; MODE={"v":"ok"}
class M(http.server.BaseHTTPRequestHandler):
    def log_message(s,*_):pass
    def do_POST(s):
        b=json.loads(s.rfile.read(int(s.headers["Content-Length"])))
        t=lambda m:m["content"] if isinstance(m.get("content"),str) else json.dumps(m.get("content"))
        us=[t(m) for m in b["messages"] if m["role"]!="system"]; last=us[-1]
        rem="<task-updates>" in last
        if b.get("tools") and rem: SEEN.append((round(time.time()-T0,1),MODE["v"],last.count("lost"),last.split("- ",1)[1][:110]))
        if b.get("tools") and rem and MODE["v"]=="fail":
            s.send_response(400); s.end_headers(); s.wfile.write(b'{"error":{"message":"bad"}}'); return
        if b.get("tools") and rem and MODE["v"]=="hang": time.sleep(30)
        s.send_response(200); s.send_header("Content-Type","text/event-stream"); s.end_headers()
        out="Harbor check is finished." if rem else "Report." if "worker job" in last else "Hello."
        for d,f in [({"role":"assistant","content":out},None),({},"stop")]:
            s.wfile.write(("data: "+json.dumps({"id":"x","object":"chat.completion.chunk","created":1,"model":"m","choices":[{"index":0,"delta":d,"finish_reason":f}]})+"\n\n").encode())
        s.wfile.write(b"data: [DONE]\n\n")
class Srv(socketserver.ThreadingTCPServer): daemon_threads=True
srv=Srv(("127.0.0.1",0),M); threading.Thread(target=srv.serve_forever,daemon=True).start(); T0=time.time()
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
    home=Path(raw)/"home"; cfg=home/".config/opencode"; cfg.mkdir(parents=True); w=home/"w"; w.mkdir()
    (cfg/"opencode.json").write_text(json.dumps({"permissions":[{"action":"generate_video","resource":"*","effect":"ask"}],"model":"p/m","plugins":[{"package":PLUG,"options":{"updates":{"graceSeconds":{"needs_you":3,"failed":3,"stalled":1,"result":3}}}}],"providers":{"p":{"name":"p","package":"aisdk:@ai-sdk/openai-compatible","settings":{"baseURL":f"http://127.0.0.1:{srv.server_address[1]}/v1","apiKey":"x"},"models":{"m":{"name":"m","limit":{"context":100000,"output":1000}}}}}}))
    def start():
        global port,p
        with socket.socket() as k: k.bind(("127.0.0.1",0)); port=k.getsockname()[1]
        p=subprocess.Popen([BIN,"serve","--hostname","127.0.0.1","--port",str(port)],cwd=w,stdout=open(Path(raw)/"out","a"),stderr=subprocess.STDOUT,env={"PATH":os.environ["PATH"],"HOME":str(home),"OPENCODE_PASSWORD":"pw","OPENCODE_DISABLE_AUTOUPDATE":"1","OPENCODE_DISABLE_MODELS_FETCH":"1"})
        for _ in range(80):
            try: call("GET","/api/session?limit=1"); break
            except (urllib.error.URLError,ConnectionError): time.sleep(.25)
        for _ in range(80):
            if call("GET",f"/api/agent?location[directory]={w}")["data"]: break
            time.sleep(.25)
        time.sleep(1.5)
    def call(m,path,body=None):
        r=urllib.request.Request(f"http://127.0.0.1:{port}{path}",method=m,data=None if body is None else json.dumps(body).encode(),headers={"Authorization":"Basic "+base64.b64encode(b"opencode:pw").decode(),"Content-Type":"application/json"})
        try: x=urllib.request.urlopen(r,timeout=60).read()
        except urllib.error.HTTPError as e: print(path,e.code,e.read()[:300]); raise
        return json.loads(x) if x else None
    new=lambda **k:call("POST","/api/session",{"location":{"directory":str(w)},"model":{"providerID":"p","id":"m"},**k})["data"]["id"]
    say=lambda s,t:call("POST",f"/api/session/{s}/prompt",{"text":t})
    left=lambda:[(i["kind"],i["told"]) for i in call("POST",f"/api/rpc/unbound.role-selector/getOpenUpdates?location[directory]={w}",{"input":{}})["output"]["items"]]
    def until(f,n=25):
        e=time.time()+n
        while time.time()<e and not f(): time.sleep(.2)
        return f()
    try:
        start(); MODE["v"]="fail"
        a=new(title="Main"); say(a,"hi"); time.sleep(2); c=new(parentID=a,title="Harbor check",agent="general"); say(c,"worker job")
        until(lambda:SEEN); print("reminder in a failing turn:",SEEN); MODE["v"]="ok"
        print("came back and was told:",until(lambda:len([x for x in SEEN if x[1]=="ok"])>0),SEEN[-1:]); time.sleep(2); print("left",left())
        SEEN.clear(); MODE["v"]="hang"; c=new(parentID=a,title="Harbor check",agent="general"); say(c,"worker job"); until(lambda:SEEN); print("hanging:",SEEN)
        p.send_signal(signal.SIGKILL); p.wait(); MODE["v"]="ok"; start()
        print("after restart:",until(lambda:len([x for x in SEEN if x[1]=="ok"])>0),SEEN); time.sleep(3); print("left",left())
        SEEN.clear(); c=new(parentID=a,title="Harbor check",agent="general")
        print("card",call("POST",f"/api/session/{c}/permission",{"action":"generate_video","resources":["x"],"save":["*"]})["data"]["effect"]); time.sleep(.5); print("left",left())
        p.send_signal(signal.SIGKILL); p.wait(); start(); until(lambda:SEEN); print("card gone:",SEEN); time.sleep(2); print("left",left())
    finally:
        p.kill(); print([l for l in open(Path(raw)/"out").read().splitlines() if "unbound" in l][-8:])
