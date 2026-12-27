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
print(n,'checks')
