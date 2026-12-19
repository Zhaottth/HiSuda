#!/bin/bash
# 仅在本机开发目录组装一次性 Guest 文件。依赖取 Ubuntu 24.04 已验包，绝不打入仓库。
set -euo pipefail
umask 077
wd=$HOME/hs218
mkdir -p "$wd/root"
src=$PWD/internal/host/desktop
cd "$wd"
if [[ ! -x root/usr/bin/jwm ]]; then
 apt-get download tigervnc-standalone-server jwm libpangoxft-1.0-0 libx11-dev libxext-dev libxtst-dev libxi-dev x11proto-dev
 for i in ./*.deb; do dpkg-deb -x "$i" root; done
fi
# 应用依赖只在构建机获取，Guest 不联网、不调用包管理器。
apps="$wd/apps"
mkdir -p "$apps"
if [[ ! -e $apps/ready || ! -e $apps/root/usr/share/locale/zh_CN/LC_MESSAGES/xfe.mo ]]; then
 (
  cd "$apps"
  apt-get download xterm xfe fonts-wqy-microhei libfox-1.6-0 libglu1-mesa libopengl0 libxcb-util1 xfe-themes xfe-i18n
  for pkg in ./*.deb; do dpkg-deb -x "$pkg" root; done
  test -x root/usr/bin/xterm && test -x root/usr/bin/xfe
  touch ready
 )
fi
tmp=$(mktemp -d)
# 官方 stable 签名仓库固定版本和摘要。只在构建机解包，不安装系统服务或特权助手。
(
 unset LD_LIBRARY_PATH
 pkg=google-chrome-stable_159.0.8154.112-1_amd64.deb
 digest=41145cd1d7b45a1e6138cb5dd57af3ceadd500693c011638c9befc8be8cede84
 mkdir -p "$wd/chrome"
 cd "$wd/chrome"
 if [[ ! -f "$pkg" ]]; then
  download=$(mktemp)
  curl -fsSL --proto '=https' --proto-redir '=https' --max-time 240 "https://dl.google.com/linux/chrome/deb/pool/main/g/google-chrome-stable/$pkg" -o "$download"
  echo "$digest  $download" | sha256sum -c -
  install -m 600 "$download" "$pkg"
 fi
 echo "$digest  $pkg" | sha256sum -c -
 payload=$(mktemp -d)
 dpkg-deb -x "$pkg" "$payload"
 cd "$payload/opt/google/chrome"
 ./chrome --version | grep -F 'Google Chrome 159.0.8154.112'
 # X11 桥、GTK 和 NSS 有动态加载项。Chrome 子进程使用 Guest 自带的 glibc。
 dst="$tmp/google"
 mkdir -p "$dst"/{lib,locales}
 cp chrome chrome_crashpad_handler CHROME_VERSION_EXTRA *.pak icudtl.dat v8_context_snapshot.bin product_logo_*.png "$dst/"
 cp locales/{zh-CN,zh-TW,en-US}.pak "$dst/locales/"
 lib=/usr/lib/x86_64-linux-gnu
 cp -L "$lib"/{libX11-xcb.so.1,libgtk-3.so.0,libgdk-3.so.0,libsoftokn3.so,libfreeblpriv3.so,libnssckbi.so,libnssdbm3.so} "$dst/lib/"
 cp /usr/share/glib-2.0/schemas/gschemas.compiled "$dst/"
 ldd ./chrome ./chrome_crashpad_handler "$dst"/lib/*.so* | awk '/not found/{exit 1} /=> \// {print $3}' | sort -u | grep -Ev '/lib(c|m|dl|rt|pthread|resolv|util|anl)\.so\.' | xargs -r cp -L -t "$dst/lib"
)
export LD_LIBRARY_PATH=$apps/root/usr/lib/x86_64-linux-gnu:$PWD/root/usr/lib/x86_64-linux-gnu
cp "$apps"/root/usr/bin/{xterm,xfe} "$tmp/"
cp "$apps/root/usr/share/fonts/truetype/wqy/wqy-microhei.ttc" "$tmp/"
# 默认图标大量链接至相邻主题。解析到真实文件，避免 Guest 内悬空。
cp -rL "$apps/root/usr/share/xfe/icons/default-theme" "$tmp/icons"
for language in zh_CN zh_TW; do
 mkdir -p "$tmp/locale/$language/LC_MESSAGES" "$tmp/lang"
 cp "$apps/root/usr/share/locale/$language/LC_MESSAGES/xfe.mo" "$tmp/locale/$language/LC_MESSAGES/"
 localedef --no-archive -i "$language" -f UTF-8 "$tmp/lang/$language.utf8"
done
# 仅重定向临时 Xfe 副本的翻译目录，保持字节长度和原包不变。
python3 - "$tmp/xfe" <<'PY'
import pathlib,sys
path=pathlib.Path(sys.argv[1])
data=path.read_bytes()
old=b'/usr/share/locale\0'
assert data.count(old)==1
path.write_bytes(data.replace(old,b'/tmp/h18/locale\0'.ljust(len(old),b'\0')))
PY
sed 's|/usr/share/xfe/icons/default-theme|/tmp/h18/icons|g' "$apps/root/etc/xfe/xferc" > "$tmp/xferc"
mkdir -p "$tmp/info/x"
cp /usr/share/terminfo/x/{xterm,xterm-256color} "$tmp/info/x/"
cp root/usr/bin/{Xtigervnc,jwm} "$tmp"
cp /usr/bin/xkbcomp "$tmp/compiler"
cp -r /usr/share/X11/xkb "$tmp/"
cp /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf "$tmp/"
# 私有路径的键盘编译器，避免在 Guest 装包或改系统路径。
python3 - "$tmp/Xtigervnc" <<'PY'
import sys,pathlib
p=pathlib.Path(sys.argv[1])
s=p.read_bytes()
assert s.count(b"/usr/bin\0")==1
p.write_bytes(s.replace(b"/usr/bin\0",b"/tmp/h18\0"))
PY
printf '%s\n' '#!/bin/sh' 'exec /tmp/h18/ld --library-path /tmp/h18 /tmp/h18/compiler "$@"' > "$tmp/xkbcomp"
chmod +x "$tmp/xkbcomp"
cp -L /lib64/ld-linux-x86-64.so.2 "$tmp/ld"
gcc -O2 -shared -fPIC -Iroot/usr/include -o "$tmp/x.so" "$src/x.c" -l:libX11.so.6 -l:libXtst.so.6 -l:libXdamage.so.1
ldd "$tmp"/{Xtigervnc,jwm,compiler,x.so,xterm,xfe} | awk '/not found/{exit 1} /=> \// {print $3}' | sort -u | xargs -r cp -L -t "$tmp"
cp "$tmp/x.so" "$tmp/y.so"
cp "$src"/{agent.py,run.py,desktop.svg,browser.py,batch.py} "$tmp/"
# 仅隔离验收包带离线网页。普通构建没有验收页面或干预程序。
if [[ ${HISUDA_TEST_CHECKLIST:-} == 1 ]]; then
 if [[ ${HISUDA_TEST_STOP:-} == 3 ]]; then
  cp "$src/../../../tests/e2e/sky_stop.py" "$tmp/"
  sed -i '/^x.wait()/i subprocess.Popen([sys.executable,"-I","-u","sky_stop.py"])' "$tmp/run.py"
 fi
 cp "$src/../../../tests/e2e/skydive.html" "$tmp/reading.html"
 sed -i 's|chrome://newtab/|file:///tmp/h18/reading.html|' "$tmp/run.py"
fi
if [[ ! -x "$wd/ffmpeg" ]]; then
 # 只取固定包中单个文件，先校验再执行。
 curl -fsSL 'https://registry.npmjs.org/@ffmpeg-installer/linux-x64/-/linux-x64-4.1.0.tgz' | tar -xzO package/ffmpeg > "$tmp/encoder"
 echo "6d0c625dbd3f604ed2618981ba6fee7e29678855ab741d654cfc9effb0226624  $tmp/encoder" | sha256sum -c -
 install -m 700 "$tmp/encoder" "$wd/ffmpeg"
fi
if test -e "$wd/ffmpeg"; then
 echo "6d0c625dbd3f604ed2618981ba6fee7e29678855ab741d654cfc9effb0226624  $wd/ffmpeg" | sha256sum -c -
 cp "$wd/ffmpeg" "$tmp/"
fi
out=${HISUDA_DESKTOP_OUT:-"$wd/desktop.tgz"}
tar -C "$tmp" -czf "$tmp.tgz" .
test "$(stat -c%s "$tmp.tgz")" -le $((256*1024*1024))
install -m 600 "$tmp.tgz" "$out"
du -h "$out"
sha256sum "$out"
