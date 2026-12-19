# 受控模板的非特权入口，VNC 禁止输入、剪贴板和外部监听。
import os,subprocess,time,sys
root='/tmp/h18'
os.chdir(root)
# 只给图形应用一个临时家目录和明确的环境，绝不继承外部凭据。
home=root+'/home'
os.makedirs(home+'/.config/xfe',mode=0o700)
os.environ.clear()
os.environ.update(DISPLAY=':18',FONTCONFIG_FILE=root+'/fonts.conf',HOME=home,
 PATH='/usr/local/bin:/usr/bin:/bin',LANG='C.UTF-8',TERMINFO=root+'/info',SHELL='/bin/sh')
open('fonts.conf','w').write('<fontconfig><dir>/tmp/h18</dir><cachedir>/tmp/h18/cache</cachedir></fontconfig>')
os.rename('xferc',home+'/.config/xfe/xferc')
# 固定启动项和全局快捷键。只响应原来受控的 X11 用户输入。
# 开机时固定当前显示语言，不接收任意配置或启动命令。
language=sys.argv[1] if len(sys.argv)>1 else ''
browser,terminal,files,offline={
 'zh-CN':('浏览器','终端','文件管理','离线桌面'),
 'zh-TW':('瀏覽器','終端機','檔案管理','離線桌面'),
 'en':('Browser','Terminal','Files','Offline'),
}[language or 'zh-CN']
if language!='en':
 locale='zh_TW' if language=='zh-TW' else 'zh_CN'
 os.environ.update(LOCPATH=root+'/lang',LANG=locale+'.utf8',LANGUAGE=locale)
# Chrome 以普通用户和独立配置运行，保留原生沙箱。Guest 断网策略由模板实施。
chrome_lang=language if language and language!='en' else 'en-US'
chrome=f"""export LD_LIBRARY_PATH=/tmp/h18/google/lib
export GSETTINGS_SCHEMA_DIR=/tmp/h18/google
export XKB_CONFIG_ROOT=/tmp/h18/xkb
export XDG_CONFIG_HOME="$HOME/.config"
exec /usr/local/bin/python3 -I -u /tmp/h18/browser.py /tmp/h18/google/chrome --gtk-version=3 --lang={chrome_lang} --user-data-dir="$HOME/chrome" --ozone-platform=x11 --disable-gpu --disable-dev-shm-usage --disable-background-networking --disable-sync --no-first-run --no-default-browser-check --window-size=1500,870 --window-position=140,50 chrome://newtab/"""
apps=[
 ('F6',browser,'google/product_logo_32.png',chrome),
 ('F7',terminal,'icons/shell_32x32.png',f'xterm -title "{terminal}" -geometry 76x24 -fa monospace -fs 17 -bg "#102336" -fg "#f0f7ff" -e /bin/sh'),
 ('F8',files,'icons/bigfolder.png','xfe '+home),
]
keys=buttons=menu=''
for key,label,icon,command in apps:
 path=root+'/launch-'+key
 with open(path,'w') as f:
  if key!='F6':command='exec /tmp/h18/ld --library-path /tmp/h18 /tmp/h18/'+command
  f.write('#!/bin/sh\ncd "$HOME" || exit 1\n'+command+'\n')
 os.chmod(path,0o700)
 keys+=f'<Key key="{key}">exec:{path}</Key>'
 buttons+=f'<TrayButton width="212" label=" {label}  {key} " icon="{root}/{icon}">exec:{path}</TrayButton>'
 menu+=f'<Program label="{label}">{path}</Program>'
open('.jwmrc','w').write(f"""<JWM>
 <Desktops width="1" height="1"><Background type="image">/tmp/h18/desktop.svg</Background></Desktops>
 <RootMenu onroot="123">{menu}</RootMenu>
 <WindowStyle decorations="flat"><Font>Sans-15</Font><Height>43</Height><Foreground>#23394A</Foreground><Background>#E8F0F7</Background></WindowStyle>
 <TrayStyle decorations="flat"><Font>Sans-19</Font><Background>#102132</Background><Foreground>#E8F3FC</Foreground></TrayStyle>
 <TrayButtonStyle><Font>Sans-19</Font><Foreground>#FFFFFF</Foreground><Background>#102132</Background>
  <Active><Foreground>#FFFFFF</Foreground><Background>#265774</Background></Active></TrayButtonStyle>
 <TaskListStyle><Font>Sans-15</Font><Foreground>#FFFFFF</Foreground><Background>#193348</Background></TaskListStyle>
 <MenuStyle><Font>Sans-17</Font></MenuStyle>
 <Tray x="0" y="-1" height="72">
  <TrayButton label="  HiSuda  ">root:1</TrayButton>{buttons}
  <TaskList maxwidth="340"/><TrayButton label=" {offline}  ">showdesktop</TrayButton>
 </Tray>
 <Key mask="A" key="Tab">nextstacked</Key>
 <Key mask="A" key="F4">close</Key>{keys}
</JWM>""")
def launch(*cmd):
 return subprocess.Popen(['./ld','--library-path',root,*cmd],stdout=sys.stderr)
x=launch('./Xtigervnc',':18','-geometry','1920x1080','-depth','24','-xkbdir',root+'/xkb','-nolisten','tcp','-localhost','-rfbport','5918','-SecurityTypes','None','-AcceptKeyEvents=0','-AcceptPointerEvents=0','-AcceptCutText=0','-SendCutText=0','-AlwaysShared','-noreset')
for _ in range(150):
 if x.poll()!=None: sys.exit(1)
 if os.path.exists('/tmp/.X11-unix/X18'):break
 time.sleep(.02)
time.sleep(.2)
wm=launch('./jwm','-f',root+'/.jwmrc')
time.sleep(.15)
if wm.poll()!=None or x.poll()!=None:sys.exit(2)
print('X11_READY',flush=True)
x.wait()
