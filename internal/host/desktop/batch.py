# 后台只保留一张完整候选。独立 X 连接不会阻塞输入连接。
import threading
def focus():
 r=(c.c_int*4)()
 w=x.focus_window(r)
 return (w,*r)
def pointer():
 pos=(c.c_int*2)()
 assert x.pointer_state(pos)
 return tuple(pos)
def controls():
 w,left,top,width,height=focus()
 assert w
 with socket.socket(socket.AF_UNIX) as s:
  s.settimeout(.16);s.connect('/tmp/h18/dom.sock')
  data=json.loads(s.makefile('rb').read(65536))
 assert data and abs(width-data['w'])<=30 and 0<=height-data['h']<240
 out={}
 for item in data['controls']:
  item['x']+=left+(width-data['w'])//2
  item['y']+=top+height-data['h']-(width-data['w'])//2
  out[item['id']]=item
 assert 0<len(out)<=128
 return (w,data['page'],left,top,width,height),out
class Latest:
 def __init__(self):
  self.signal=threading.Event()
  self.inflight=threading.Event()
  self.ready=threading.Event()
  self.lock=threading.Lock();self.stamp=0;self.buf=c.create_string_buffer(len(buf));self.dropped=0;self.captures=0
  self.epoch=epoch
  self.until=time.monotonic()+3
  self.thread=threading.Thread(target=self.run,daemon=True)
  self.thread.start()
 def live(self):
  return not self.signal.is_set() and self.epoch==epoch and permitted() and time.monotonic()<self.until
 def run(self):
  probe=c.CDLL('./y.so')
  assert probe.attach(18)
  try:
   assert probe.damage_start() and probe.capture(self.buf)
   self.captures=1;self.stamp=time.monotonic_ns()
   self.ready.set()
   while self.live():
    with self.lock:
     code=probe.refresh(self.buf)
     assert code>=0
     if code:
      self.captures+=1
      if code==2:self.dropped+=1
      else:self.stamp=time.monotonic_ns()
    self.inflight.set()
    self.signal.wait(.033)
  finally:
   self.signal.set()
   probe.detach()
 def close(self):
  self.signal.set()
  self.thread.join()
  self.buf=None
watcher=None
proof=None
def stop_watch():
 global watcher,proof
 if watcher:watcher.close()
 watcher=proof=None
def observe(a):
 global watcher,proof,last
 if watcher and not watcher.live():stop_watch()
 if not watcher:watcher=Latest()
 # 短租约由核权后的健康信号续期。
 watcher.until=time.monotonic()+2
 assert watcher.ready.wait(.8)
 # DOM 回执可能先于 Chrome 合成。等采集线程追到最后一次绘制，静止后只编码最新图。
 if a.get('frame'):
  start=time.monotonic_ns()
  end=time.monotonic()+.45
  ready=False
  while watcher.live() and time.monotonic()<end:
   watcher.inflight.clear()
   if not watcher.inflight.wait(.11):continue
   with watcher.lock:
    if time.monotonic_ns()-max(start,watcher.stamp)>65000000:
     ready=True;break
  assert ready
 try:identity,items=controls()
 except Exception:identity,items=None,{}
 with watcher.lock:stamp,raw=watcher.stamp,watcher.buf.raw
 sha,image=encode_frame(raw)
 last=sha
 proof=(identity,items,pointer(),epoch,sha)
 public=[{k:v[k] for k in ('id','x','y','role','checked','focus')} for v in items.values()]
 return dict(frame=sha,png=image if a.get('frame')!=sha else '',at=stamp,ack=seq,width=1920,height=1080,scale=1,rotation=0,surface='X11:18',targets=public,captures=watcher.captures,dropped=watcher.dropped)
def execute_action_batch(a):
 global proof,seq,last
 assert watcher and watcher.live() and proof and a['seq']>seq
 identity,items,pos,ep,sha=proof
 batch=a['batch'];actions=batch['actions']
 gap,limit={'fast':(60,600),'balanced':(160,1600),'demo':(400,4000)}[batch['speed']]
 assert identity and ep==epoch and a['frame']==last==sha and 1<=len(actions)<=8
 assert len(set(i['target'] for i in actions))==len(actions)
 for i,v in enumerate(actions):
  t=items[v['target']];k=v['kind'];text=v.get('value','')
  assert (k=='click' and t['role']=='checkbox' and not text or
   k=='double' and t['role']=='selectword' and not text or
   k=='key' and not i and t['focus'] and t['role']=='checkbox' and text=='Space' or
   k=='type' and not i and t['focus'] and t['role']=='note' and 0<len(text)<=96 and text.isascii() and text.replace(' ','a').isalpha() or
   k=='scroll' and i==len(actions)-1 and t['role']=='list' and text in ('up','down'))
 seq=a['seq'];proof=None;last=None
 now=time.monotonic_ns
 deadline=a['until_ms']*1000000
 watcher.until=deadline/1e9
 def valid():
  return now()<deadline and ep==epoch and watcher.live()
 def inspect(v):
  ident,current=controls()
  t=items[v['target']];u=current[v['target']]
  assert ident==identity and all(t[key]==u[key] for key in ['x','y','role']) and x.unobscured(t['x'],t['y'])
  return u
 # 先整批检查原始控件、窗口和原始像素，后续允许已核验的自身变化。
 out=[dict(target=v['target'],status='aborted',down=0,up=0,verified=0) for v in actions]
 prev=0;reason=''
 try:
  assert valid()
  assert frame()[0]==sha
  assert controls()==(identity,items)
  assert pointer()==pos
  for v in actions:
   t=items[v['target']]
   assert x.unobscured(t['x'],t['y'])
  for v,r in zip(actions,out):
   k=v['kind'];text=v.get('value','')
   while now()<prev+gap*1000000:
    assert valid() and pointer()==pos
    time.sleep(min(.007,max(0,(prev+gap*1000000-now())/1e9)))
   u=inspect(v)
   assert valid() and pointer()==pos
   if u['role']=='checkbox' and u['checked']:
    r.update(status='skipped',verified=now());continue
   if k in ('type','key'):assert u['focus'] and (k=='key' or not u['len'])
   else:
    pos=(u['x'],u['y']);x.motion(*pos)
    time.sleep(.004)
   assert valid() and pointer()==pos
   if not prev:deadline=min(deadline,now()+limit*1000000)
   r['status']='unverified'
   if k in ('type','key'):
    for ch in (' ' if k=='key' else text):
     assert valid() and pointer()==pos and focus()[0]==identity[0]
     held=[]
     try:
      for key in ([65505] if ch.isupper() else [])+[ord(ch.lower())]:
       assert valid()
       if not r['down']:r['down']=now()
       assert x.key(key,1);held.append(key)
     finally:
      for key in reversed(held):x.key(key,0)
   else:
    button=(4 if text=='up' else 5) if k=='scroll' else 1
    for j in range(2 if k=='double' else 1):
     assert valid()
     if not j:r['down']=now()
     try:
      x.button(button,1)
      time.sleep(.006)
     finally:x.button(button,0)
   r['up']=now();prev=r['down']
   # 只按真实控件状态确认，输入送达本身不算成功。
   while valid():
    assert pointer()==pos
    state=inspect(v)
    if (k in ('click','key') and state['checked'] or k=='double' and state['selected'] or
        k=='type' and state['focus'] and state['len']==len(text) or k=='scroll' and (state['scroll']-u['scroll'])*(1 if text=='down' else -1)>0):
     assert valid()
     r.update(verified=now(),status='confirmed')
     break
    time.sleep(.003)
   if r['status']!='confirmed':break
 except Exception as err:
  tb=err.__traceback__
  while tb.tb_next:tb=tb.tb_next
  reason=type(err).__name__+'@'+str(tb.tb_lineno)
 if not valid():reason='expired_or_revoked'
 watcher.until=time.monotonic()+2
 return dict(reason=reason,items=out,ack=seq,released=bool(x.idle()),captures=watcher.captures,dropped=watcher.dropped)
