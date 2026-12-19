# 仅限离线 Chrome。私有管道不监听调试端口，不接受调用方提供的表达式或浏览器指令。
import os,sys,json,socket,select,time
path='/tmp/h18/dom.sock'
r,w=os.pipe()
a,b=os.pipe()
child=os.fork()
if not child:
 os.dup2(r,3,inheritable=True);os.dup2(b,4,inheritable=True)
 os.set_inheritable(3,True);os.set_inheritable(4,True)
 os.execv(sys.argv[1],[sys.argv[1],'--remote-debugging-pipe',*sys.argv[2:]])
os.close(r);os.close(b)
if os.path.exists(path):
 # 已有实例时 Chrome 自行把新标签交给原进程，禁止替换活动桥。
 try:
  probe=socket.socket(socket.AF_UNIX);probe.connect(path);probe.close()
  os.waitpid(child,0);sys.exit()
 except OSError:os.unlink(path)
srv=socket.socket(socket.AF_UNIX);srv.bind(path);os.chmod(path,0o600);srv.listen(2)
seq=0;buf=b'';sid=''
def call(method,params={},session=''):
 global seq,buf
 seq+=1
 m=dict(id=seq,method=method,params=params)
 if session:m['sessionId']=session
 os.write(w,json.dumps(m).encode()+b'\0')
 until=time.monotonic()+.35
 while time.monotonic()<until:
  while b'\0' not in buf:
   assert select.select([a],[],[],.25)[0]
   data=os.read(a,65536)
   assert data and len(buf)<1048576
   buf+=data
  msg,buf=buf.split(b'\0',1)
  result=json.loads(msg)
  if result.get('id')==seq:return result['result']
 raise TimeoutError()
# 被动、独立的本地控件。禁提交、导航、表单、活动内容和不可信输入域。
read=r"""(()=>{
 if(document.visibilityState!=='visible'||!document.hasFocus()||devicePixelRatio!==1||location.protocol!=='file:'||document.readyState!=='complete')return null;
 const elements=[...document.querySelectorAll('*')];
 if(elements.length>256||elements.some(e=>!['HTML','HEAD','META','TITLE','STYLE','BODY','MAIN','H1','H2','DIV','P','LABEL','SPAN','INPUT','BR'].includes(e.tagName)||[...e.attributes].some(a=>!['class','id','type','charset','for','lang','autocomplete','style'].includes(a.name))))return null;
 if(/提交|同意|登录|授[权權]|[发發]送|支付|付款|[删刪]除|密码|密碼|验证码|口令|submit|consent|authoriz|pay|password|credential|code|delete|send|login|purchase|confirm|upload/i.test(document.body.innerText))return null;
 let controls=[],i=0;
 for(let e of document.querySelectorAll('input,p,div')){
  let role=e.type==='checkbox'?'checkbox':e.type==='text'&&e.autocomplete==='off'?'note':e.tagName==='P'&&!e.childElementCount?'selectword':e.tagName==='DIV'&&e.scrollHeight>e.clientHeight&&getComputedStyle(e).overflowY==='auto'?'list':null;
  i++;if(!role||e.disabled||e.form)continue;
  let r=e.getBoundingClientRect(),x=Math.floor(r.x+r.width/2),y=Math.floor(r.y+r.height/2);
  if(r.width<12||r.height<12||r.x<0||r.y<0||r.right>innerWidth||r.bottom>innerHeight||document.elementFromPoint(x,y)!==e||!e.checkVisibility({opacityProperty:true,visibilityProperty:true}))continue;
  controls.push({id:i,role,x,y,checked:!!e.checked,focus:e===document.activeElement,scroll:e.scrollTop,len:e.value?.length||0,selected:getSelection().anchorNode?.parentNode===e&&!getSelection().isCollapsed});
 }
 return {page:performance.timeOrigin,w:innerWidth,h:innerHeight,controls};
})()"""
def snapshot():
 global sid,world
 if not sid:
  pages=[t for t in call('Target.getTargets')['targetInfos'] if t['type']=='page' and t['url'].startswith('file:///')]
  assert len(pages)==1
  sid=call('Target.attachToTarget',dict(targetId=pages[0]['targetId'],flatten=True))['sessionId']
 # 在隔离世界读取原生属性，页面脚本不能替换只读探针。
 frame=call('Page.getFrameTree',{},sid)['frameTree']['frame']
 url=frame['url']
 assert url.startswith('file:///tmp/h18/') and '..' not in url and '%' not in url
 # 独立 HTML 文件不含脚本、表单、外链或事件属性。
 if not world or world[0]!=frame['loaderId']:
  import re
  with open(url[7:],'rb') as doc:source=doc.read(65537).decode('utf8').lower()
  assert len(source)<65536 and not re.search(r'<(?!/?(?:html|head|title|style|body|main|label|input|p|div|span|br|h1|h2|meta)\b|!doctype html>)|\bon\w+\s*=|url\s*\(|@import|http-equiv',source)
 if not world or world[0]!=frame['loaderId']:
  world=(frame['loaderId'],call('Page.createIsolatedWorld',dict(frameId=frame['id'],worldName='observer'),sid)['executionContextId'])
 return call('Runtime.evaluate',dict(expression=read,contextId=world[1],returnByValue=True),sid)['result'].get('value')
world=None
while os.waitpid(child,os.WNOHANG)[0]==0:
 if not select.select([srv],[],[],.5)[0]:continue
 conn,_=srv.accept()
 with conn:
  try:res=snapshot()
  except Exception:sid='';world=None;res=None
  try:conn.sendall(json.dumps(res).encode())
  except OSError:pass
