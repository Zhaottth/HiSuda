# 无帧落盘。每次输入核对当前像素、代次与单调序号。
import ctypes as c,os,sys,json,base64,hashlib,struct,time,zlib,socket,select

ROW_STRIDE=1+1920*3
DEFAULT_LOCAL_HALF=48
DEFAULT_MAX_LOCAL_PCT=5
DEFAULT_MAX_GLOBAL_PCT=15

def region_stable_py(a,b,cx,cy,half=DEFAULT_LOCAL_HALF,max_local_pct=DEFAULT_MAX_LOCAL_PCT,max_global_pct=DEFAULT_MAX_GLOBAL_PCT):
 if len(a)!=len(b) or len(a)!=1080*ROW_STRIDE:return False
 x0=y0=x1=y1=0
 local_total=local_diff=global_diff=0
 if cx>=0 and cy>=0 and half>0:
  x0=max(0,cx-half);x1=min(1920,cx+half)
  y0=max(0,cy-half);y1=min(1080,cy+half)
  if x1>x0 and y1>y0:local_total=(x1-x0)*(y1-y0)
 mv_a=memoryview(a);mv_b=memoryview(b)
 for y in range(1080):
  base=y*ROW_STRIDE+1
  row_a=mv_a[base:base+1920*3]
  row_b=mv_b[base:base+1920*3]
  if row_a==row_b:continue
  in_y=local_total>0 and y0<=y<y1
  for x in range(1920):
   o=x*3
   dr=abs(row_a[o]-row_b[o])+abs(row_a[o+1]-row_b[o+1])+abs(row_a[o+2]-row_b[o+2])
   if dr>24:
    global_diff+=1
    if in_y and x0<=x<x1:local_diff+=1
 if global_diff*100>1920*1080*max_global_pct:return False
 if local_total>0 and local_diff*100>local_total*max_local_pct:return False
 return True

def is_frame_fresh(action,last_sha,cur_sha,last_pixels,cur_pixels,last_focus,cur_focus,region_checker=None,unobscured_checker=None,caret_checker=None):
 if not last_sha or action.get('frame')!=last_sha:return False
 if cur_sha==last_sha:return True
 if not last_pixels or not cur_pixels or not last_focus or not last_focus[0] or last_focus!=cur_focus:
  return False
 checker=region_checker or region_stable_py
 k=action.get('kind','')
 if k in ('click','double','drag','move','up','down'):
  cx,cy=action.get('x',-1),action.get('y',-1)
  if not (0<=cx<1920 and 0<=cy<1080):return False
  if unobscured_checker and not unobscured_checker(cx,cy):return False
  if k=='drag':
   tx,ty=action.get('to_x',-1),action.get('to_y',-1)
   if not (0<=tx<1920 and 0<=ty<1080):return False
   if unobscured_checker and not unobscured_checker(tx,ty):return False
   if not checker(last_pixels,cur_pixels,tx,ty,DEFAULT_LOCAL_HALF,DEFAULT_MAX_LOCAL_PCT,DEFAULT_MAX_GLOBAL_PCT):
    return False
  return bool(checker(last_pixels,cur_pixels,cx,cy,DEFAULT_LOCAL_HALF,DEFAULT_MAX_LOCAL_PCT,DEFAULT_MAX_GLOBAL_PCT))
 if k in ('type','key'):
  if caret_checker and caret_checker(last_pixels,cur_pixels):return True
  return bool(checker(last_pixels,cur_pixels,-1,-1,0,0,DEFAULT_MAX_GLOBAL_PCT))
 return False

if __name__=='__main__':
 if sys.argv[-1]=='view':
  s=socket.create_connection(('127.0.0.1',5918),1)
  print('ready',flush=True)
  while True:
   for f in select.select([0,s],[],[],10)[0]:
    data=os.read(f if f==0 else s.fileno(),16384)
    if not data:sys.exit()
    if f==0:s.sendall(data)
    else:sys.stdout.buffer.write(data)
 os.chdir('/tmp/h18')
 if sys.argv[-1]=='interrupt':
  high=0
  print('ready',flush=True)
  for line in sys.stdin:
   high=max(high,int(line))
   with open('barrier.next','w') as out:out.write(str(high))
   os.replace('barrier.next','barrier')
  sys.exit()
 def permitted():
  try:
   with open('barrier') as f:return int(f.read())<=epoch
  except FileNotFoundError:return True
 x=c.CDLL('./x.so')
 practice=sys.argv[-1]=='practice'
 assert x.init(18) if practice else x.attach(18)
 x.challenge.restype=c.c_long
 damage_ready=bool(x.damage_start())
 buf=c.create_string_buffer(1080*(1+1920*3))
 def chunk(t,b):
  return struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b))
 def frame():
  assert x.capture(buf)
  return encode_frame(buf.raw)
 def encode_frame(raw):
  image=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',1920,1080,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw,1))+chunk(b'IEND',b'')
  return hashlib.sha256(image).hexdigest(),base64.b64encode(image).decode()
 epoch=0
 seq=0
 print('ready',flush=True)
 movie=[]
 last=None
 last_pixels=last_focus=None
 exec(compile(open('batch.py','rb').read(),'batch.py','exec'))
 def lines():
  global movie
  while True:
   if movie and not select.select([sys.stdin],[],[],max(0,limit-time.monotonic()))[0]:
    movie=[]
   line=sys.stdin.readline()
   if not line:return
   yield line
 for line in lines():
  try:
   op=''
   a=json.loads(line)
   assert a['epoch']>=epoch
   if a['epoch']>epoch:
    stop_watch();seq=0;epoch=a['epoch'];last=last_pixels=last_focus=None;movie=[]
   op=a['action']
   assert op=='fence' or permitted()
   if op=='sky_end':
    stop_watch();print('{}',flush=True);continue
   if op=='sky_frame':
    print(json.dumps(observe(a)),flush=True);continue
   if op=='sky_lease':
    assert watcher and watcher.live()
    watcher.until=time.monotonic()+2
    print('{"ok":true}',flush=True);continue
   if op=='action_batch':
    print(json.dumps(execute_action_batch(a)),flush=True);continue
   if op=='clock':
    print(json.dumps(dict(at=time.monotonic_ns())),flush=True);continue
   if op=='settle':
    max_ms=max(50,min(1200,int(a.get('max_ms',1200))))
    quiet_ms=max(50,min(400,int(a.get('quiet_ms',150))))
    start_t=time.monotonic()
    deadline_t=start_t+max_ms/1000.0
    if not damage_ready:
     damage_ready=bool(x.damage_start())
    saw_change=False
    last_change=start_t
    while permitted() and time.monotonic()<deadline_t:
     if damage_ready:
      hit=x.damage_pending()
      if hit>0:
       saw_change=True
       last_change=time.monotonic()
      elif saw_change and (time.monotonic()-last_change)*1000.0>=quiet_ms:
       break
     else:
      if (time.monotonic()-start_t)*1000.0>=min(max_ms,350):break
     left=deadline_t-time.monotonic()
     if left<=0:break
     time.sleep(min(.025,left))
    elapsed=int((time.monotonic()-start_t)*1000)
    print(json.dumps(dict(settled=True,changed=saw_change,elapsed_ms=elapsed)),flush=True);continue
   if op=='trial':
    assert practice
    kind=a['kind']
    now=time.monotonic_ns
    start=now()
    def valid():
     return permitted() and time.monotonic_ns()//1000000<a['until_ms'] and now()-start<600000000
    assert valid()
    traces=[]
    def press(lib,i,move=False,other=None):
     assert valid()
     p=(c.c_long*3)()
     stamp=now()
     try:
      assert lib.touch(i,1,p)
      if other:press(other,0)
      if move:assert lib.dragTile(i)
     finally:
      ok=lib.touch(i,0,p)
     assert ok and p[1]>p[0]>=stamp and not p[2]
     traces.append([stamp,*p])
    if kind=='single':
     x.layout(1)
     press(x,0)
    elif kind=='grid':
     idx=a['seq']
     if idx==0:x.layout(24);next_tile=0
     assert idx==next_tile
     for j in range(idx,idx+8):
      press(x,j);next_tile+=1
    elif kind=='overlap':
     if not globals().get('y'):
      import subprocess
      aux=subprocess.Popen(['./ld','--library-path','/tmp/h18','./Xtigervnc',':19','-geometry','1920x1080','-depth','24','-xkbdir','/tmp/h18/xkb','-nolisten','tcp','-localhost','-rfbport','5919','-SecurityTypes','None','-AcceptKeyEvents=0','-AcceptPointerEvents=0','-AcceptCutText=0','-SendCutText=0','-noreset'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
      for _ in range(50):
       if os.path.exists('/tmp/.X11-unix/X19'):break
       time.sleep(.004)
      y=c.CDLL('./y.so')
      assert y.init(19)
     x.layout(1);y.layout(1)
     press(x,0,True,y)
     assert traces[1][1]<traces[0][1]<traces[0][2]<traces[1][2]
    elif kind=='interrupt':
     phase=a['key']
     x.layout(1)
     p=(c.c_long*3)()
     first=now()
     if phase==0:
      xy=(c.c_int*2)()
      assert x.locate(0,xy)
      x.motion(*xy)
     try:
      if phase in (1,2,4):
       assert valid() and x.touch(0,1,p)
       if phase==2:assert x.dragTile(0)
      if phase==3:press(x,0)
      while valid():
       if phase==0:x.motion(xy[0]+(now()%10),xy[1])
       time.sleep(.001)
      detected=now()
      assert not permitted()
     finally:
      if phase in (1,2,4):assert x.touch(0,0,p)
     assert x.idle()
     traces.append([detected,now(),p[1],p[2]])
    elif kind=='challenge':
     presented=x.challenge()
     if not globals().get('window'):window=presented+60000000000
     traces.append([start,presented,now(),0])
    elif kind=='prediction':
     assert a['frame']==last==frame()[0] and valid()
     assert presented>0
     if now()>=window:
      print(json.dumps(dict(ok=True,at=start,done=now(),events=[[presented,0,0,1]])),flush=True)
      continue
     st=(c.c_long*3)()
     x.score(st)
     old=st[2]
     x.motion(a['x'],a['y'])
     assert valid()
     try:x.button(1,1)
     finally:x.button(1,0)
     x.score(st)
     assert st[1]>st[0]>presented and x.idle()
     traces.append([presented,st[0],st[1],int(st[2]!=old+1)])
     presented=0
    else:raise ValueError()
    last=None
    print(json.dumps(dict(ok=True,at=start,done=now(),events=traces)),flush=True)
    continue
   if op=='record':
    assert not globals().get('movie')
    movie=[frame()[1]]
    limit=time.monotonic()+30
    print('{"frames":1}',flush=True);continue
   if op=='discard':
    movie=[]
    print('{}',flush=True);continue
   if op=='preview':
    import subprocess
    assert movie and time.monotonic()<limit
    raw=b''.join(base64.b64decode(f) for f in movie)
    def run(params,b):
     return subprocess.run(['./ffmpeg','-loglevel','error','-threads','1',*params],input=b,capture_output=True,timeout=2,check=True).stdout
    # 只接受本进程采集的帧，不暴露任意文件或参数。
    video=run(['-f','image2pipe','-vcodec','png','-framerate','3','-i','-','-vf','scale=960:540','-pix_fmt','yuv420p','-c:v','libx264','-preset','ultrafast','-movflags','frag_keyframe+empty_moov','-f','mp4','-'],raw)
    key=run(['-i','-','-frames:v','1','-f','image2pipe','-vcodec','png','-'],video)
    assert len(video)<65536
    print(json.dumps(dict(frames=len(movie),video=base64.b64encode(video).decode(),keyframe=base64.b64encode(key).decode())),flush=True)
    movie=[]
    continue
   if op in ('input','private'):
    assert a['seq']>seq
    if op!='private':
     cur_sha=frame()[0]
     cur_focus=focus()
     fresh=is_frame_fresh(
      a,last,cur_sha,last_pixels,buf,last_focus,cur_focus,
      region_checker=lambda lp,cp,cx,cy,h,ml,mg:bool(x.region_stable(lp,cp,cx,cy,h,ml,mg)),
      unobscured_checker=lambda cx,cy:bool(x.unobscured(cx,cy)),
      caret_checker=lambda lp,cp:bool(x.caret_only(lp,cp)),
     )
     if not fresh:
      print('{"rejected":true,"stale":true}',flush=True);continue
    seq=a['seq']
    assert permitted() and time.monotonic_ns()//1000000<a['until_ms']
    if damage_ready:x.damage_pending()
    k=a['kind']
    def check_input():
     assert permitted() and time.monotonic_ns()//1000000<a['until_ms']
    def pause_input(sec):
     end_t=time.monotonic()+sec
     while True:
      check_input()
      left=end_t-time.monotonic()
      if left<=0:break
      time.sleep(min(.015,left))
    def chord(keys):
     held=[]
     try:
      for key in keys:
       check_input()
       assert x.key(key,1)
       held.append(key)
     finally:
      for key in reversed(held):x.key(key,0)
    if k=='key':
     keys=a.get('keys',[a['key']])
     assert 1<=len(keys)<=4 and all(32<=key<=65535 for key in keys)
     chord(keys)
    elif k=='type':
     text=a['text']
     assert 1<=len(text)<=256 and text.isprintable()
     # 按真实键位键入。非 ASCII 只在本 X11 会话短暂持有选区，不接通宿主剪贴板。
     if text.isascii():
      shifted='~!@#$%^&*()_+{}|:"<>?'
      for ch in text:
       chord(([65505] if ch.isupper() or ch in shifted else [])+[ord(ch.lower())])
     else:
      assert x.own_text()
      try:
       chord([65507,118])
       data=text.encode()
       while True:
        check_input()
        if x.supply_text(data,len(data)):break
        time.sleep(.003)
      finally:x.drop_text()
    else:
     assert k in ('move','up','down','double','drag','click') and 0<=a['x']<1920 and 0<=a['y']<1080
     assert k!='drag' or (0<=a['to_x']<1920 and 0<=a['to_y']<1080)
     x.motion(a['x'],a['y'])
     # 点击前短暂停留让光标在 VNC 帧中清晰可见，同时保持急停可随时中断。
     if k!='move':pause_input(.055)
     b=4 if k=='up' else 5 if k=='down' else 1
     if k!='move':
      for i in range(2 if k=='double' else 1):
       check_input()
       x.button(b,1)
       try:
        pause_input(.070)
        if k=='drag':
         sx,sy,ex,ey=a['x'],a['y'],a['to_x'],a['to_y']
         for step in range(1,5):
          check_input()
          x.motion(sx+(ex-sx)*step//4,sy+(ey-sy)*step//4)
          pause_input(.020)
       finally:x.button(b,0)
       if k=='double' and i==0:pause_input(.050)
   elif op=='fence':
    stop_watch();last=last_pixels=last_focus=None
    movie=[]
    assert x.idle()
    print('{"released":true}',flush=True);continue
   else:assert op=='frame'
   if op=='private':
    print(json.dumps(dict(ack=seq)),flush=True);continue
   stamp=time.monotonic_ns()
   sha,data=frame()
   last=sha
   last_pixels=buf.raw if op=='frame' and a['kind']=='keyframe' else None
   last_focus=focus() if last_pixels else None
   if op=='input' and globals().get('movie') and len(movie)<24 and time.monotonic()<limit:movie.append(data)
   st=(c.c_long*12)()
   if practice and a['kind']!='keyframe':x.state(st)
   print(json.dumps(dict(frame=sha,png=data,at=stamp,ack=seq,width=1920,height=1080,scale=1,rotation=0,surface='X11:18',events=list(st))),flush=True)
  except Exception:print('{"rejected":true}',flush=True)
