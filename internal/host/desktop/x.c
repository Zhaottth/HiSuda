// 仅运行于 Guest。XTest 输入和应用确认来自不同连接。
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
static Display *d, *app;
static Window win;
static int down, up, keys, scroll, held, drags, hits;
static int tx, ty, left, top;
static long ns(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1000000000L+t.tv_nsec;}
static long pressed,released;
static void paint(void){
 GC pen=DefaultGC(app,0);
 XSetForeground(app,pen,0xf6f7fa);
 XFillRectangle(app,win,pen,0,0,900,600);
 XSetForeground(app,pen,0x356cda);
 XFillRectangle(app,win,pen,tx,ty,100,72);
 XSetForeground(app,pen,0x13314b);
 XFillRectangle(app,win,pen,20,10,20+(keys+scroll+drags+up)%700,10);
 XSync(app,0);
}
int attach(int display){
 const char *name=display==19?":19":":18";
 d=XOpenDisplay(name);return d!=NULL;
}
int init(int display){
 if(!attach(display))return 0;
 app=XOpenDisplay(display==19?":19":":18");if(!app)return 0;
 win=XCreateSimpleWindow(app,DefaultRootWindow(app),200,150,900,600,0,0,0xf6f7fa);
 XStoreName(app,win,"HiSuda | Practice");
 XSelectInput(app,win,ExposureMask|ButtonPressMask|ButtonReleaseMask|KeyPressMask|ButtonMotionMask|StructureNotifyMask);
 XMapRaised(app,win);XSync(app,0);usleep(90000);
 XSetInputFocus(app,win,RevertToParent,CurrentTime);
 tx=60;ty=75;paint();return 1;
}
static void events(void){
 XSync(d,0);
 if(!app)return;
 XSync(app,0);
 int redraw=0;
 while(XPending(app)){
  XEvent e;XNextEvent(app,&e);
  int ok=e.xbutton.x>=tx&&e.xbutton.x<tx+100&&e.xbutton.y>=ty&&e.xbutton.y<ty+72;
  switch(e.type){
   case ButtonPress: down++;held=ok; pressed=ns(); if(e.xbutton.button>=4)scroll++;break;
   case MotionNotify:if(held)drags++;break;
   case ButtonRelease: up++;released=ns();if(ok&&held)hits++;held=0;break;
   case KeyPress:keys++;break;
  }
  redraw=1;
 }
 if(redraw)paint();
 Window child;XTranslateCoordinates(d,win,DefaultRootWindow(d),0,0,&left,&top,&child);
}
void state(long *s){
 events();long a[]={left+tx+50,top+ty+36,down,up,keys,scroll,drags,hits,pressed,released,left,top};
 memcpy(s,a,sizeof(a));
}
void motion(int x,int y){XTestFakeMotionEvent(d,0,x,y,0);XSync(d,0);}
void button(int b,int on){XTestFakeButtonEvent(d,b,on,0);events();}
int key(int sym,int on){
 KeyCode code=XKeysymToKeycode(d,sym);
 if(!code)return 0;
 XTestFakeKeyEvent(d,code,on,0);events();return 1;
}
int capture(unsigned char *buf){
 events();
 if(DisplayWidth(d,0)!=1920||DisplayHeight(d,0)!=1080)return 0;
 XImage *im=XGetImage(d,DefaultRootWindow(d),0,0,1920,1080,AllPlanes,ZPixmap);
 if(!im||im->bits_per_pixel!=32)return 0;
 for(int y=0;y<1080;y++){
  *buf++=0;unsigned char *p=(unsigned char*)im->data+y*im->bytes_per_line;
  for(int x=0;x<1920;x++,p+=4){*buf++=p[2];*buf++=p[1];*buf++=p[0];}
 }
 XDestroyImage(im);return 1;
}


// 靶场独立子窗口。位置每次由应用重新生成，执行时通过 X11 查询真实几何和遮挡。
#include <sys/random.h>
static Window tiles[24];
static int count, selected[24], active=-1;
static long hitAt[24],downAt[24];
static int errors;
static unsigned random16(void){unsigned short r=0;if(getrandom(&r,sizeof(r),0)!=sizeof(r))abort();return r;}
void layout(int n){
 tx=-200;paint();
 for(int i=0;i<count;i++)XDestroyWindow(app,tiles[i]);
 errors=0;count=n;active=-1;
 for(int i=0;i<n;i++){
  int xx=n==1?random16()%800:150*(i%6)+random16()%60;
  int yy=n==1?random16()%500:140*(i/6)+random16()%50+30;
  tiles[i]=XCreateSimpleWindow(app,win,xx,yy,80,60,1,0x284483,0x356cda);
  selected[i]=0;hitAt[i]=downAt[i]=0;
  XSelectInput(app,tiles[i],ButtonPressMask|ButtonReleaseMask|ButtonMotionMask);
  XMapRaised(app,tiles[i]);
 }
 XSync(app,0);
}
static void confirm(void){
 XSync(d,0); XSync(app,0);
 while(XPending(app)){
  XEvent e;XNextEvent(app,&e);
  if(e.type==MotionNotify && active>=0)drags++;
  if(e.type!=ButtonPress&&e.type!=ButtonRelease)continue;
  int i=0;while(i<count&&tiles[i]!=e.xbutton.window)i++;
  if(i==count||selected[i]||e.xbutton.x<0||e.xbutton.x>79||e.xbutton.y<0||e.xbutton.y>59){errors++;continue;}
  if(e.type==ButtonPress){active=i;downAt[i]=ns();}
  else if(i==active){
   hitAt[i]=ns();active=-1;selected[i]=1;
   XSetWindowBackground(app,tiles[i],0x2a936a);XClearWindow(app,tiles[i]);
  } else errors++;
 }
 XSync(app,0);
}
int locate(int i,int *xy){
 if(i<0||i>=count||selected[i])return 0;
 XWindowAttributes attrs;
 Window sub;
 if(!XGetWindowAttributes(d,tiles[i],&attrs)||attrs.map_state!=IsViewable||attrs.width!=80||attrs.height!=60)return 0;
 return XTranslateCoordinates(d,tiles[i],DefaultRootWindow(d),40,30,xy,xy+1,&sub);
}
int touch(int i,int on,long *out){

 int xy[2];
 if(on){
  if(!locate(i,xy))return 0;
  motion(xy[0],xy[1]);
  Window sub,root;unsigned mask;int a,b,h,v;
  if(!XQueryPointer(d,win,&root,&sub,&a,&b,&h,&v,&mask)||sub!=tiles[i])return 0;
  if(!locate(i,xy)||xy[0]!=a||xy[1]!=b)return 0;
 }
 XTestFakeButtonEvent(d,1,on,0);
 // XTest 队列与应用连接异步。只等确认，绝不重发按下。
 long deadline=ns()+15000000L;
 do{
  confirm();
  if(errors||(on?active==i:selected[i]))break;
  usleep(100);
 }while(ns()<deadline);
 out[0]=downAt[i];out[1]=hitAt[i];out[2]=errors;
 if(!on&&selected[i]){
  XImage *pixel=XGetImage(app,tiles[i],2,2,1,1,AllPlanes,ZPixmap);
  if(!pixel)return 0;
  unsigned long value=XGetPixel(pixel,0,0);
  XDestroyImage(pixel);
  if(value!=0x2a936a)errors++;
 }
 return !errors&&(on?active==i:selected[i]);
}

// 新靶只由应用生成。不得在采集和预测之间读取位置。
long challenge(void){
 int x,y,old_x=tx,old_y=ty;
 layout(0);
 do{x=25+random16()%735;y=30+random16()%460;}while(abs(x-old_x)<100&&abs(y-old_y)<72);
 tx=x;ty=y;paint();return ns();
}
int dragTile(int i){
 int xy[2],before=drags;
 if(!locate(i,xy))return 0;
 motion(xy[0]+20,xy[1]+15);
 confirm();return drags>before&&active==i;
}

// 从 X Server 复核释放，不把应用侧标志当作真实鼠标状态。
int idle(void){
 Window sub,root;unsigned mask;int a,b,h,v;
 XSync(d,0);
 char pressed_keys[32]; XQueryKeymap(d,pressed_keys); for(int i=0;i<32;i++)if(pressed_keys[i])return 0;
 return XQueryPointer(d,DefaultRootWindow(d),&root,&sub,&a,&b,&h,&v,&mask)&&!(mask&(Button1Mask|Button2Mask|Button3Mask|Button4Mask|Button5Mask));
}

// 挑战评分只输出事件时间与命中计数，禁止读取目标位置。
void score(long *out){
 events();
 out[0]=pressed;out[1]=released;out[2]=hits;
}

// 只对本次粘贴响应 UTF8_STRING。交还控制权前撤销选区。
#include <X11/Xatom.h>
static Window owner;
static Atom clip, targets, utf8;
int own_text(void){
 clip=XInternAtom(d,"CLIPBOARD",False);
 targets=XInternAtom(d,"TARGETS",False);
 utf8=XInternAtom(d,"UTF8_STRING",False);
 if(!owner)owner=XCreateSimpleWindow(d,DefaultRootWindow(d),0,0,1,1,0,0,0);
 XSetSelectionOwner(d,clip,owner,CurrentTime);
 return XGetSelectionOwner(d,clip)==owner;
}
void drop_text(void){
 if(XGetSelectionOwner(d,clip)==owner)XSetSelectionOwner(d,clip,None,CurrentTime);
 XSync(d,False);
}
int supply_text(unsigned char *data,int n){
 XEvent req;
 if(!XCheckTypedWindowEvent(d,owner,SelectionRequest,&req))return 0;
 XSelectionRequestEvent r=req.xselectionrequest;
 XEvent ev={0};
 ev.xselection=(XSelectionEvent){.type=SelectionNotify,.display=d,.requestor=r.requestor,.selection=r.selection,.target=r.target,.time=r.time};
 if(r.selection==clip&&r.property!=None&&(r.target==targets||r.target==utf8)){
   ev.xselection.property=r.property;
   if(r.target==targets)XChangeProperty(d,r.requestor,r.property,XA_ATOM,32,PropModeReplace,(unsigned char*)&utf8,1);
   else XChangeProperty(d,r.requestor,r.property,utf8,8,PropModeReplace,data,n);
 }
 XSendEvent(d,r.requestor,False,0,&ev);XSync(d,False);
 return ev.xselection.property!=None&&r.target==utf8;
}

// 只在当前前台窗口中定位，X11 输入和脏区采集使用不同连接。
long focus_window(int *r){
 Window w,sub;int mode,x,y;XWindowAttributes a;
 XGetInputFocus(d,&w,&mode);
 if(!w||w==PointerRoot||!XGetWindowAttributes(d,w,&a)||a.map_state!=IsViewable)return 0;
 if(!XTranslateCoordinates(d,w,DefaultRootWindow(d),0,0,&x,&y,&sub))return 0;
 r[0]=x;r[1]=y;r[2]=a.width;r[3]=a.height;
 return w;
}
int pointer_state(int *r){
 Window a,b;int u,v;unsigned int m;char keys[32];
 if(!XQueryPointer(d,DefaultRootWindow(d),&a,&b,r,r+1,&u,&v,&m)||m&0x1f00)return 0;
 XQueryKeymap(d,keys);
 for(int i=0;i<32;i++)if(keys[i])return 0;
 return 1;
}
int unobscured(int x,int y){
 Window root=DefaultRootWindow(d),under,par,*kids=NULL,w,child;int mode,txp,typ;unsigned int n;
 XGetInputFocus(d,&w,&mode);
 if(!w||w==PointerRoot||!XTranslateCoordinates(d,root,root,x,y,&txp,&typ,&under))return 0;
 while(w&&w!=root){
  if(w==under)return 1;
  if(!XQueryTree(d,w,&child,&par,&kids,&n))return 0;
  if(kids)XFree(kids);
  w=par;
 }
 return 0;
}
int caret_only(unsigned char *a,unsigned char *b){
 int minx=1920,maxx=-1,miny=1080,maxy=-1;
 for(int y=0;y<1080;y++){
  a++;b++;
  for(int x=0;x<1920;x++,a+=3,b+=3)if(memcmp(a,b,3)){
   if(x<minx)minx=x;if(x>maxx)maxx=x;
   if(y<miny)miny=y;maxy=y;
   if(maxx-minx>1||maxy-miny>38)return 0;
  }
 }
 return maxy-miny>=7;
}
extern unsigned long XDamageCreate(Display*,Drawable,int);
extern void XDamageSubtract(Display*,unsigned long,XID,XID);
extern int XDamageQueryExtension(Display*,int*,int*);
// XDamage 的原始矩形只更新受影响像素，读取方在锁内复制完整图。
typedef struct {int type;unsigned long serial;Bool synthetic;Display* display;Drawable drawable;
 unsigned long damage;int level;Bool more;Time time;XRectangle area,geometry;} DamageEvent;
static int damage_event=-1;
int damage_start(void){
 int err;
 if(!XDamageQueryExtension(d,&damage_event,&err))return 0;
 XDamageCreate(d,DefaultRootWindow(d),0);XSync(d,0);
 return 1;
}
void detach(void){if(d){XCloseDisplay(d);d=NULL;}damage_event=-1;}
int refresh(unsigned char *buf){
 if(damage_event<0)return 0;
 int x=1920,y=1080,r=0,b=0;
 XEvent e;
 while(XPending(d)){
  XNextEvent(d,&e);
  if(e.type!=damage_event)continue;
  DamageEvent ev;memcpy(&ev,&e,sizeof(ev));
  XRectangle a=ev.area;
  if(x>a.x)x=a.x;
  if(y>a.y)y=a.y;
  if(r<a.x+a.width)r=a.x+a.width;
  if(b<a.y+a.height)b=a.y+a.height;
 }
 if(r<=x||b<=y)return 0;
 if(x<0||y<0||r>1920||b>1080)return -1;
 XImage *im=XGetImage(d,DefaultRootWindow(d),x,y,r-x,b-y,AllPlanes,ZPixmap);
 if(!im||im->bits_per_pixel!=32)return -1;
 int diff=0;
 for(int j=y;j<b;j++){
  unsigned char *q=buf+j*5761+1+x*3,*p=(unsigned char*)im->data+(j-y)*im->bytes_per_line;
  for(int i=x;i<r;i++,p+=4,q+=3){
   if(q[0]!=p[2]||q[1]!=p[1]||q[2]!=p[0]){diff=1;q[0]=p[2];q[1]=p[1];q[2]=p[0];}
  }
 }
 XDestroyImage(im);return diff?1:2;
}
int region_stable(unsigned char *a,unsigned char *b,int cx,int cy,int half,int max_local_pct,int max_global_pct){
 int x0=0,y0=0,x1=0,y1=0;
 long long local_total=0,local_diff=0,global_diff=0;
 if(cx>=0&&cy>=0&&half>0){
  x0=cx-half;if(x0<0)x0=0;
  x1=cx+half;if(x1>1920)x1=1920;
  y0=cy-half;if(y0<0)y0=0;
  y1=cy+half;if(y1>1080)y1=1080;
  if(x1>x0&&y1>y0)local_total=(long long)(x1-x0)*(long long)(y1-y0);
 }
 for(int y=0;y<1080;y++){
  unsigned char *p=a+(size_t)y*5761+1;
  unsigned char *q=b+(size_t)y*5761+1;
  int in_y=local_total>0&&y>=y0&&y<y1;
  for(int x=0;x<1920;x++,p+=3,q+=3){
   int dr=abs((int)p[0]-(int)q[0])+abs((int)p[1]-(int)q[1])+abs((int)p[2]-(int)q[2]);
   if(dr>24){
    global_diff++;
    if(in_y&&x>=x0&&x<x1)local_diff++;
   }
  }
 }
 if(global_diff*100LL>(long long)1920*1080*(long long)max_global_pct)return 0;
 if(local_total>0&&local_diff*100LL>local_total*(long long)max_local_pct)return 0;
 return 1;
}
int damage_pending(void){
 if(damage_event<0)return -1;
 int hit=0;
 XEvent e;
 while(XPending(d)){
  XNextEvent(d,&e);
  if(e.type==damage_event)hit=1;
 }
 return hit;
}
