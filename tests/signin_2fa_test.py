# usage: signin_2fa_test.py <folder with app/ (website copy, server on port 8931) and data/>
import sys,os,pty,time,select,subprocess,json,hmac,hashlib,struct,base64,urllib.request
D=sys.argv[1]; U='http://localhost:8931'; F=0
SEC='JBSWY3DPEHPK3PXP'
def code(d=0):
    h=hmac.new(base64.b32decode(SEC),struct.pack('>Q',int(time.time())//30+d),hashlib.sha1).digest(); o=h[-1]&15; return '%06d'%((struct.unpack('>I',h[o:o+4])[0]&0x7fffffff)%1000000)
js=lambda s: subprocess.run(['node','-e',s],cwd=D+'/app',capture_output=True,text=True)
def reset(): r=js("const D=require('better-sqlite3'),d=new D('%s');d.prepare('UPDATE users SET totp_step=0').run()"%DB); assert not r.stderr,r.stderr
DB=next(os.path.join(D,'data',f) for f in os.listdir(D+'/data') if f.endswith('.db'))
r=js("""const D=require('better-sqlite3'),d=new D('%s'),A=require('./auth.js');(async()=>{const h=await A.hashPw('secret12');const bk=require('crypto').createHash('sha256').update('abcde12345').digest('hex');
for(const [n,r,on] of [['plain','user',0],['two','user',1],['boss','admin',1]]){d.prepare("INSERT INTO users (username,email,pass_hash,role,created_at,totp_on,totp_secret,totp_backup) VALUES (?,?,?,?,?,?,?,?)").run(n,n+'@x.t',h,r,Date.now(),on,on?'%s':'',JSON.stringify(on?[bk]:[]))}process.exit()})()"""%(DB,SEC)); print(r.stderr[:300])
def post(p,b,ip='1.1.1.1'):
    q=urllib.request.Request(U+p,json.dumps(b).encode(),{'content-type':'application/json','x-forwarded-for':ip,'cf-connecting-ip':ip})
    try: r=urllib.request.urlopen(q); return r.status,json.load(r)
    except urllib.error.HTTPError as e: return e.code,json.load(e)
def ok(n,c):
    global F; print(('ok   ' if c else 'FAIL ')+n); F|=not c
P={'password':'secret12'}
for p in('/api/login','/api/device/login'):
    k='token' if p=='/api/login' else 'device_token'
    s,b=post(p,{'username':'plain',**P}); ok(p+' without 2FA: as before',s==200 and k in b)
    s,b=post(p,{'username':'two',**P}); ok(p+' with 2FA, no code: refused',s==401 and b.get('need_otp') and k not in b)
    s,b=post(p,{'username':'two',**P,'otp':'000000'}); ok(p+' wrong code: refused',s==401 and k not in b)
    reset(); s,b=post(p,{'username':'two',**P,'otp':code()}); ok(p+' right code: in',s==200 and k in b)
    s,b=post(p,{'username':'two','password':'bad'}); ok(p+' wrong password: nothing about 2FA',s==401 and 'need_otp' not in b)
for i in range(11): s,b=post('/api/device/login',{'username':'boss','password':'x'},'2.2.2.%d'%i)
ok('admin: 11th wrong try refused, also from other addresses',s==429); s,_=post('/api/login',{'username':'boss','password':'x'},'3.3.3.3'); ok('and on the other route',s==429)
# the real Termux script, typed
src=open(os.path.join(os.path.dirname(os.path.abspath(__file__)),'../deng-launch.sh')).read(); fn=src[src.index('login(){'):src.index('gate(){')]
def term(lines):
    open(D+'/l.sh','w').write("set -u; say(){ printf '%%s\\n' \"$*\"; }; tty_fix(){ :; }; TOKEN=''; AUTH=%s/auth; SERVER=%s\n%s\nlogin; echo RC=$?\n"%(D,U,fn))
    if os.path.exists(D+'/auth'): os.remove(D+'/auth')
    pid,fd=pty.fork()
    if pid==0: os.execvp('bash',['bash',D+'/l.sh'])
    out=''; t=time.time(); todo=list(lines)
    while time.time()-t<25:
        if select.select([fd],[],[],.3)[0]:
            try: c=os.read(fd,4096).decode()
            except OSError: break
            if not c: break
            out+=c
        elif todo and out.rstrip().endswith(':'): x=todo.pop(0); os.write(fd,((x() if callable(x) else x)+'\n').encode()); out+='<'
        elif not todo and 'RC=' in out: break
    try: os.kill(pid,9)
    except Exception: pass
    os.waitpid(pid,0); return out,os.path.exists(D+'/auth')
o,a=term(['plain','secret12']); ok('Termux without 2FA: no extra question',a and '2FA' not in o and 'RC=0' in o)
reset(); o,a=term(['two','secret12',code]); ok('Termux with 2FA: asks, then in',a and '2FA code' in o and 'RC=0' in o)
reset(); o,a=term(['two','secret12','111111',code]); ok('wrong code: says so, asks again',a and 'not right' in o); print('    ',repr(o[-170:]))
reset(); o,a=term(['two','secret12','','plain','secret12']); ok('empty code: starts over',a and o.count('Username')==2)
o,a=term(['two','secret12','abcde-12345']); ok('backup code works',a)
for i in range(7): rs=post('/api/login',{'username':'two',**P,'otp':'%06d'%i})
ok('7 wrong codes: locked',rs[0]==429)
ok('no strict-mode error','unbound' not in o); sys.exit(F)
