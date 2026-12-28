# Offline tests of the actions of the troubleshooter (README Step 87), the clusters simulated: python3 test_actions.py
import sys,os,json,time,tempfile,threading,urllib.request,urllib.error,io,contextlib
T=tempfile.mkdtemp(); open(T+'/tok','w').write('x'); os.environ.update(ACTIONS_TOKEN_FILE=T+'/tok',OPENAI_BASE_URL='http://127.0.0.1:1/v1',PORT='18099')
sys.dont_write_bytecode=True; sys.path.insert(0,os.path.join(os.path.dirname(os.path.abspath(__file__)),'app')); import app
app.time.sleep=lambda s:None
def pod(ns,n,uid,kind='ReplicaSet',phase='Running',rs='web-abc'):
    return {"metadata":{"namespace":ns,"name":n,"uid":uid,"creationTimestamp":"2026-12-26T10:00:00Z","ownerReferences":[{"kind":kind,"name":rs,"uid":"rs1","controller":True}] if kind else []},"spec":{},"status":{"phase":phase,"conditions":[{"type":"Ready","status":"True" if phase=="Running" else "False"}]}}
W={}; writes=[]
def reset():
    W.clear(); writes.clear(); W.update({"a":pod("t","web-abc-1","u1"),"b":pod("t","web-abc-2","u2",phase="Failed"),"c":pod("openshift-etcd","e","u3"),"d":pod("t","bare","u4",kind=None),"j":pod("t","job","u5",kind="Job")})
def kget(path,params=None,**k):
    if '/deployments' in path: return {"items":[{"metadata":{"name":"web"},"spec":{"replicas":1},"status":{"readyReplicas":1}}]}
    if path.endswith('/pods'):
        return {"items":[p for p in W.values() if '/namespaces/' not in path or f"/namespaces/{p['metadata']['namespace']}/" in path]}
    for p in W.values():
        if path==f"/api/v1/namespaces/{p['metadata']['namespace']}/pods/{p['metadata']['name']}": return p
    raise urllib.error.HTTPError(path,404,'nf',{},io.BytesIO(b''))
def kwrite(m,path,body=None,ctype='',timeout=0):
    writes.append((m,path,app.target())); uid=body["preconditions"]["uid"]
    k=next(k for k,v in W.items() if v["metadata"]["uid"]==uid); v=W.pop(k)
    if v["status"]["phase"]!="Failed": W["new"]=pod("t","web-abc-9","u9")
app.kget,app.kwrite=kget,kwrite
n=0
def check(name,c):
    global n; n+=1; print(('ok  ' if c else 'FAIL'),name); c or sys.exit(1)
def refused(*a):
    try: app.prepare(*a); return False
    except app.Refused: return True
def refused_exact():
    try: app.check_restart('t','web'); return False
    except app.Refused: return True
reset()
check('protected namespace',refused('restart_pod','','openshift-etcd','e'))
check('bare pod',refused('restart_pod','','t','bare')); check('job pod',refused('restart_pod','','t','job'))
check('missing pod',refused('restart_pod','','t','nope')); check('path injection',refused('restart_pod','','t','../../secrets/x'))
check('unknown action',refused('scale','','t','x'))
def go(pid,user):
    ev=[]
    with contextlib.redirect_stdout(io.StringIO()) as o: app.run_action(pid,user,ev.append)
    return ev,o.getvalue()
def denied(pid,u):
    try: go(pid,u); return False
    except app.Refused: return True
d=app.register(app.prepare('restart_pod','','t','web-abc-1','r'),'alice')
check('proposal writes nothing',not writes); check('other user',denied(d['id'],'bob') and not writes)
ev,log=go(d['id'],'alice'); check('approved restart verified',ev[-1]['ok'] and len(writes)==1); check('audit has user','"user": "alice"' in log and 'verified' in log)
check('single use',denied(d['id'],'alice') and len(writes)==1)
reset(); d=app.register(app.prepare('restart_pod','','t','web-abc-1'),'alice'); W["a"]["metadata"]["uid"]="other"
ev,_=go(d['id'],'alice'); check('replaced pod not deleted',not ev[-1]['ok'] and not writes)
reset(); d=app.register(app.prepare('clean_leftover_pods','sp1'),'alice'); check('only the leftover',[t['uid'] for t in d['targets']]==['u2'])
ev,_=go(d['id'],'alice'); check('leftover deleted on its cluster',ev[-1]['ok'] and writes[0][2]=='sp1' and 'a' in W)
reset(); d=app.register(app.prepare('restart_pod','','t','web-abc-1'),'alice'); app.PROPOSALS[d['id']]['expires']=0; check('expired',denied(d['id'],'alice'))
app.CTX.user,app.CTX.offers,app.CTX.emit='alice',[],lambda e:None
f=lambda **a: app.run_tool('find_pods',a)
check('find by part of the name','pod=web-abc-1:' in f(name='web-abc') and f(name='web').index('web-abc-1')<f(name='web').index('web-abc-2'))
check('find by words','pod=web-abc-1:' in f(name='the web pod 1')); check('find in another namespace','other namespaces' in f(name='web-abc-1',namespace='x'))
check('find nothing',f(name='zzz').startswith('No pod matches') and f(name='').startswith('No pod matches'))
check('details and logs suggest',all('pod=web-abc-1:' in app.run_tool(n,{"namespace":"t","pod":"web"}) for n in ('pod_details','pod_logs')))
d=app.prepare('restart_pod','','t','web'); check('restart finds the one running pod',(d['name'],d['targets'][0]['uid'],d['commands'])==('web-abc-1','u1',['oc -n t delete pod web-abc-1']))
d=app.prepare('restart_pod','','','web'); check('restart finds the namespace',d['namespace']=='t' and 't/web-abc-1' in d['title'])
W["b2"]=pod("t","web-abc-3","u6"); r=app.run_tool('propose_action',{"action":"restart_pod","namespace":"t","name":"web","reason":"x"})
check('restart of several refused, listed','web-abc-1' in r and 'web-abc-3' in r and 'Nothing was proposed' in r and not app.CTX.offers); del W["b2"]
check('part of a protected pod refused',refused('restart_pod','','openshift-etcd','e') and refused('restart_pod','','','e')); check('other namespace refused',refused('restart_pod','','x','web'))
check('execution takes exact names only',refused_exact())
r=app.run_tool('propose_action',{"action":"restart_pod","namespace":"t","name":"web-abc-1","reason":"x"}); check('model only proposes','NOT done yet' in r and not writes)
srv=app.Server(('127.0.0.1',18099),app.Handler); threading.Thread(target=srv.serve_forever,daemon=True).start()
pid=app.CTX.offers[0]
def post(h,path='/api/action'):
    try:
        with contextlib.redirect_stdout(io.StringIO()): r=urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:18099'+path,data=json.dumps({"id":pid}).encode(),headers=h)); return r.status,r.read().decode()
    except urllib.error.HTTPError as e: return e.code,''
U={"X-Forwarded-User":"alice"}; X={"X-Troubleshooter":"1"}
check('http no header',post(U)[0]==403); check('http no user',post(X)[0]==403)
check('http other origin',post({**U,**X,"Origin":"https://evil.test"})[0]==403 and not writes)
s,b=post({**U,**X,"Origin":"http://127.0.0.1:18099"}); check('http approved',s==200 and '"ok": true' in b and len(writes)==1)
os.remove(T+'/tok'); check('read only without token',post({**U,**X})[0]==403 and app.run_tool('propose_action',{}).startswith('Unknown') and 'cannot change anything' in app.system_prompt())
# the model claims a proposal: reminded one time, then the code tells the truth
real=app.llm_stream; asked=[]; forces=[]
def script(*turns,q="Restart the pod web in t"):
    turns=list(turns); asked.clear(); forces.clear()
    def stream(messages,tools=None,force=""): asked.append(messages[-1]["content"]); forces.append(force); yield {"choices":[{"delta":turns.pop(0)}]}
    app.llm_stream=stream; ev=[]; reset(); app.actions_enabled=lambda: True
    app.run({"mode":"ask","question":q},ev.append,"alice"); return "".join(e["text"] for e in ev if e["type"]=="token"),[e for e in ev if e["type"]=="action"]
call={"tool_calls":[{"index":0,"id":"1","function":{"name":"propose_action","arguments":'{"action":"restart_pod","namespace":"t","name":"web","reason":"asked"}'}}]}
txt,cards=script({"content":"[Action proposed] Restarting web"},call); check('false claim, then a real card',forces==['','propose_action'] and len(cards)==1 and len(asked)==2 and 'Nothing has changed yet' in txt and not writes)
txt,cards=script({"content":"I will propose the restart."},{"content":"[Action proposed]"}); check('false claim twice, corrected',not cards and len(asked)==2 and txt.endswith('No action was proposed and nothing has changed.**'))
txt,cards=script({"content":"No action can be proposed for etcd."}); check('a refusal is left alone',len(asked)==1 and not cards)
look={"tool_calls":[{"index":0,"id":"0","function":{"name":"find_pods","arguments":'{"name":"web","namespace":"t"}'}}]}
txt,cards=script(look,{"content":"It is healthy, no need to restart it."},call); check('restart of a healthy pod is the choice of the operator',len(cards)==1 and len(asked)==3)
check('restart request or question',all(app.RESTART_RE.search(q) for q in ('Restart the pod x','Can you restart x?','Redémarre x')) and not any(app.RESTART_RE.search(q) for q in ('Why did the pod restart?','Which pods restarted today?')))
check('claims seen',all(app.CLAIM_RE.search(q) for q in ('**Action Proposal**','[proposed action] x','I will now propose x')) and not app.CLAIM_RE.search('no action can be proposed'))
txt,cards=script({"content":"There is one problem. To identify it, I will check the list of problem pods."},look,{"content":"It is t/web-abc-2."},q="What is wrong?"); check('a check only announced is done',txt.endswith('web-abc-2.') and len(asked)==3)
txt,cards=script({"content":"I will check the pods."},{"content":"I will check the pods."},q="What is wrong?"); check('pushed one time only',len(asked)==2)
check('promise or not',not any(app.PROMISE_RE.search(q) for q in ('All is healthy.','Do you want me to check the logs?','I will check it if you want?','I checked the pods: none.')))
check('problem pods are named','t/web-abc-2 (Failed)' in app.named([W["b"]]) and app.named([])=='0')
app.llm_stream=real
# two models: the first one, then the backup, only while nothing was received
calls=[]
def models(first,after=0):
    app.DOWN.clear(); calls.clear()
    app.BACKENDS=[{"url":"http://a/v1","model":"big","where":"sp4","extra":{},"timeout":1,"ctx":None,"key":lambda:"k"},{"url":"http://b/v1","model":"small","where":"the hub","extra":{},"timeout":1,"ctx":None,"key":lambda:"k"}]
    def pr(b,timeout=4):
        if first=="off": raise urllib.error.URLError("no route")
        return [b["model"]]
    def call(b,*a):
        calls.append(b["model"])
        if b["model"]=="big":
            if first in (503,400): raise urllib.error.HTTPError("u",first,"x",{},io.BytesIO(b""))
            yield {"n":"big"}
            if first=="cut": raise TimeoutError("cut")
        else: yield {"n":"small"}
    app.probe,app.llm_call=pr,call; ev=[]; app.CTX.emit=ev.append; app.CTX.models=[]; return ev
def ask():
    with contextlib.redirect_stdout(io.StringIO()): return [c["n"] for c in app.llm_stream([])]
def fails(k):
    try: ask(); return False
    except k: return True
ev=models("ok"); check('first model answers',ask()==["big"] and not ev and app.CTX.models==["big on the GPU of sp4"])
ev=models("off"); check('first model off: backup, said in the page',ask()==["small"] and ev[0]["type"]=="note" and calls==["small"])
check('not asked again for a while',ask()==["small"] and "http://a/v1" in app.DOWN); app.DOWN["http://a/v1"]=(0,""); app.probe=lambda b,timeout=4:["big"]; check('asked again later',ask()==["big"] and not app.DOWN)
models(503); check('503: backup',ask()==["small"] and calls==["big","small"]); models(400); check('400: no second try',fails(urllib.error.HTTPError) and calls==["big"])
models("cut"); check('cut in the middle: no mix of two answers',fails(TimeoutError) and calls==["big"])
# Insights: a report, an old one, none, a cluster that does not answer
now=lambda h: (app.datetime.datetime.now(app.datetime.timezone.utc)-app.datetime.timedelta(hours=h)).strftime('%Y-%m-%dT%H:%M:%SZ')
H=lambda r,s="Enabled",d="x": {"description":d,"totalRisk":r,"state":s,"advisorURI":"https://a/"+d}
REP={"hub-cluster":{"downloadedAt":now(1),"healthChecks":[H(2,d="mod"),H(4,d="crit"),H(3,"Disabled","off")]},"clean":{"downloadedAt":now(1)},"old":{"downloadedAt":now(30)},"new":None}
def ins(path,params=None,**k):
    c=app.target() or "hub-cluster"
    if path.endswith("managedclusters"): return {"items":[{"metadata":{"name":n,"labels":{"local-cluster":"true"} if n=="local-cluster" else {}}} for n in ("local-cluster","clean","old","new","dead")]}
    if c=="dead": raise urllib.error.HTTPError(path,403,"x",{},io.BytesIO(b""))
    if path.endswith("datagathers"): return {"items":[{"metadata":{"creationTimestamp":now(1)},"status":{"conditions":[{"type":"Progressing","status":"False","reason":"GatheringFailed"}]}}]}
    return {"status":{"insightsReport":REP[c]}}
app.kget=ins; t=app.run_tool("insights",{}); L={l.split(":")[0]:l for l in t.splitlines() if not l.startswith(" ")}
check('insights: each cluster once, the hub too',list(L)==["hub-cluster","clean","old","new","dead"])
check('worst first, disabled left out',t.index("Critical: crit")<t.index("Moderate: mod") and "https://a/crit" in t and "off" not in t.replace("disabled","") and "1 disabled" in t)
check('clean, old, none, unreadable are told apart',"no known problem" in L["clean"] and "OLD" in L["old"] and "NO REPORT" in L["new"] and "GatheringFailed" in L["new"] and "no known problem" not in L["new"] and "UNKNOWN" in L["dead"])
check('always every cluster, nothing to run without a report',app.run_tool("insights",{"cluster":"new"})==t and "no command to run" in L["new"])
# the panel shows the GPU of the model that answers
A,B=app.BACKENDS; A["thanos"],B["thanos"]="https://thanos.a","https://thanos.b"; app.DOWN.clear()
app.LIVE={b["url"]:app.collections.deque() for b in (A,B)}; app.LIVE_STATE={b["url"]:{"error":"","kv_tokens":None} for b in (A,B)}
check('GPU in use: the first model',app.in_use() is A and app.live_data()["where"]=="sp4")
app.LIVE_STATE[A["url"]]["error"]="timeout"; check('its metrics fail: the backup',app.in_use() is B); app.LIVE_STATE[A["url"]]["error"]=""
app.DOWN[A["url"]]=(time.time()+30,"x"); check('the model has just failed: the backup',app.live_data()["where"]=="the hub"); app.DOWN.clear()
seen=[]
class R(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self,*a): pass
def opened(req,context=None,timeout=0): seen.append((req.full_url,req.get_header("Authorization"))); return R(b'{"data":{"result":[{"metric":{"modelName":"G"},"value":[1,"2"],"values":[[1,"2"]]}]}}')
o,app.urllib.request.urlopen=app.urllib.request.urlopen,opened; app.spoke_token=lambda c,fresh=False:"tok-"+c; app.HUB_TOKEN_FILE=T+'/hub'; open(T+'/hub','w').write('tok-hub')
g=app.gpu_data(); check('its own cluster, its own token',g["where"]=="sp4" and not g["backup"] and all(u.startswith("https://thanos.a/") and t=="Bearer tok-sp4" for u,t in seen))
seen.clear(); g=app.gpu_data(15,B); check('the hub with the token of the hub',g["backup"] and all(u.startswith("https://thanos.b/") and t=="Bearer tok-hub" for u,t in seen))
t=app.gpu_metrics(); check('the tool gives both, the one in use first',t.index("GPU of sp4")<t.index("GPU of the hub") and t.count("your own answers run on it")==1)
app.urllib.request.urlopen=o
app.kget=lambda path,params=None,raw=False,**k: "line "+params["container"] if raw else {"spec":{"containers":[{"name":"main"}],"initContainers":[{"name":"init"}]}}
r=app.pod_logs("t","p","guess"); check('wrong container name: the names and the log',"the containers are: main, init" in r and "line main" in r); check('init container allowed',"line init" in app.pod_logs("t","p","init"))
# a single cluster, no ACM: another process, the mode is read at the start
import subprocess
T1=r"""
import os,sys,re,json; sys.dont_write_bytecode=True; sys.path.insert(0,sys.argv[1]); import app
def P(n,ready,ns="t",**l): return {"metadata":{"name":n,"namespace":ns,"labels":l},"spec":{"nodeName":"x-node0"},"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True" if ready else "False"}],"containerStatuses":[{"name":"c","ready":ready,"state":{"running":{"startedAt":"2026-12-01T00:00:00Z"}}}]}}
asked=[]
def kget(path,params=None,**k):
    asked.append(path)
    if path.endswith('/cephclusters'): return {"items":[{"metadata":{"name":"c","namespace":"openshift-storage"},"status":{"phase":"Ready","ceph":{"health":app.H,"details":{"OSD_DOWN":{"severity":"HEALTH_WARN","message":"1 osds down"}},"capacity":{"bytesUsed":1,"bytesTotal":4}}}}]}
    if path.endswith('/persistentvolumeclaims'): return {"items":[{"metadata":{"name":"v","namespace":"t"},"status":{"phase":"Pending"}}]}
    if 'noobaa' in str(params): return {"items":[P("c0",app.S3),P("c1",False)]}
    if path.endswith('openshift-storage/pods'): return {"items":[{"metadata":{},"spec":{"nodeName":"n1"},"status":{"phase":"Pending"}}]}
    return {"items":[]} if not path.endswith('/cluster') else {"status":{}}
app.kget=kget; names=[t["function"]["name"] for t in app.TOOLS]; everything=json.dumps(app.TOOLS+app.ACTION_TOOLS)+app.system_prompt()+app.CHECK_PROMPT+app.PAGE
assert 'storage_status' in names and not {'fleet','acm_status'}&set(names)|{'fleet','acm_status'}&set(app.FUNCS), 'tools'
assert not re.search(r'spoke|fleet|managed cluster|the hub', everything), re.search(r'.{60}(spoke|fleet|managed cluster|the hub).{40}', everything)
assert all('cluster' not in t["function"]["parameters"]["properties"] for t in app.TOOLS+app.ACTION_TOOLS), 'cluster argument'
app.S3=False; app.H='HEALTH_WARN'; t=app.run_tool('storage_status',{}); assert 'OSD_DOWN' in t and 'PROBLEM' in t and 'n1 NOT READY' in t and 't/v Pending' in t and '0 of 2 serves  <-- PROBLEM' in t, t
app.S3=True
app.H='HEALTH_OK'; t=app.run_tool('storage_status',{}); assert 'PROBLEM' not in t and 'muted' in t, t
E=lambda n:{"type":"Warning","reason":"Unhealthy","lastTimestamp":app.datetime.datetime.now(app.datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),"involvedObject":{"kind":"Pod","namespace":"t","name":n},"message":"probe"}
def ev(path,params=None,**k): return {"items":[E("ok"),E("ko"),E("gone")] if path.endswith("events") else [P("ok",True),P("ko",False)]}
def ev2(path,params=None,**k):
    if '/nodes/' in path: return {"status":{"conditions":[{"type":"Ready","status":"True"}]}}
    old=dict(E("h")); old["involvedObject"]={"kind":"HorizontalPodAutoscaler","namespace":"t","name":"old"}; old["lastTimestamp"]=(app.datetime.datetime.now(app.datetime.timezone.utc)-app.datetime.timedelta(minutes=9)).strftime('%Y-%m-%dT%H:%M:%SZ')
    new=dict(E("h")); new["involvedObject"]={"kind":"HorizontalPodAutoscaler","namespace":"t","name":"new"}; nd=dict(E("n")); nd["involvedObject"]={"kind":"Node","name":"n"}
    return {"items":[nd,new,old] if path.endswith("events") else []}
app.kget=ev2; t=app.warning_events(current_only=True); assert '/new ' in t and '/old ' not in t and 'Node/n ' not in t and '2 older' in t, t
app.kget=ev; t=app.warning_events(); assert '[now: works]' in t and '[now: gone]' in t and '[now: PROBLEM' in t, t
t=app.warning_events(current_only=True); assert 't/Pod/ko' in t and 't/Pod/ok' not in t and '2 older' in t, t
assert app.pod_problem(P("noobaa-core-1",False,"openshift-storage")) is None and app.pod_problem(P("noobaa-core-1",False))
def nodes(ceph,ready=3):
    N=[{"metadata":{"name":f"x-node{i}"},"status":{"conditions":[{"type":"Ready","status":"True" if i<ready else "False"}]}} for i in range(3)]
    def g(path,params=None,**k):
        if path.endswith('/nodes'): return {"items":N}
        if path.endswith('openshift-etcd/pods'): return {"items":[P(f"etcd{i}",True) for i in range(3)]}
        if path.endswith('cephclusters'): return {"items":[{"status":{"ceph":{"health":ceph}}}]}
        if path.endswith('/pods'): return {"items":[P("m",True,**{"serving.kserve.io/inferenceservice":"m1"})] if "node0" in params["fieldSelector"] else []}
        return {"items":[]}
    app.kget=g; return app.run_tool("node_stop_check",{"node":"node 0"})
t=nodes("HEALTH_OK"); assert t.startswith("YES") and "x-node0: models m1" in t and "node1" not in t, t
assert nodes("HEALTH_WARN").startswith("NO") and nodes("HEALTH_OK",2).startswith("NO")
app.kget=kget; app.insights(); app.find_fixes(); assert not any('open-cluster-management' in a for a in asked), 'ACM asked'
b={"model":"m1"}; q=[app.of_model(x,b) for x in list(app.GPU_NOW.values())]
assert all(('exported_pod=~"m1-predictor-.*"' in x) != ('job="m1-metrics"' in x) for x in q), q
assert app.run_tool('fleet',{}).startswith('Unknown') and [x for x,_ in app.HEALTH_CHECK].count('storage_status')==1
"""
r=subprocess.run([sys.executable,'-c',T1,os.path.dirname(os.path.abspath(app.__file__))],env=dict(os.environ,SINGLE_CLUSTER='true',HUB_NAME='one'),capture_output=True,text=True)
check('single cluster: no ACM, no spoke, storage, one GPU per model '+r.stderr[-600:],r.returncode==0)
print(n,'checks')
