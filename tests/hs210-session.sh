#!/usr/bin/env bash
# 只适用于 Terry 已装配的本机 hs210 隔离节点。无外部账户、无持久授权。
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin
case ${1:-} in
  env)
    [[ $EUID != 0 && $(id -un) == zhaoterry ]]
    test -r /run/hs210-review/management
    test -r /run/hs210-review/bootstrap
    cat <<'EOF'
export HISUDA_TEST_CUBE_GATEWAY=127.0.0.1:34430 HISUDA_TEST_CUBE_CA=/opt/hisuda-v210/gateway.crt
export HISUDA_TEST_CUBE_MGMT_GATEWAY=127.0.0.1:34431 HISUDA_TEST_CUBE_DATA_GATEWAY=127.0.0.1:34432 HISUDA_TEST_CUBE_KEY_FILE=/run/hs210-review/management HISUDA_TEST_CUBE_INIT_FILE=/run/hs210-review/bootstrap HISUDA_TEST_CUBE_TEMPLATE=hisuda-headless-4141e08
EOF
    exit 0 ;;
  start|stop) [[ $EUID == 0 ]] ;;
  *) echo 'Usage: bash tests/hs210-session.sh start|env|stop' >&2; exit 2 ;;
esac
cd /
[[ -x /opt/hisuda-v210/check-inventory && -f /opt/hisuda-v210/gateway.conf ]]
if [[ $1 == stop ]]; then
  test -f /run/systemd/system/hs210-tls.service.d/verify.conf
  # 未确认空清单就保留凭据和节点，避免失去回收通道。
  /opt/hisuda-v210/check-inventory
  systemctl stop hs210-node.service
  systemctl stop data-cubelet.mount hisuda-cube-bpf.service
  test ! -e /run/netns/hs210
  ! mountpoint -q /data/cubelet || exit 1
  [[ -z "$(ss -H -lnt 'sport = :34430 or sport = :34431 or sport = :34432')" ]]
  rm -- /run/systemd/system/hs210-tls.service.d/verify.conf
  systemctl daemon-reload
  rm -- /run/hs210-review/gateway.conf /run/hs210-review/management /run/hs210-review/bootstrap
  rmdir /run/hs210-review
  echo 'hs210 stopped'
  exit 0
fi
[[ $(systemctl is-active hs210-node.service || true) == inactive ]]
# 通过 /run 临时覆盖 TLS 网关。管理和初始化分别生成本次随机身份。
test ! -e /run/hs210-review
test ! -e /run/systemd/system/hs210-tls.service.d/verify.conf
install -d -m711 /run/hs210-review
cd /run/hs210-review
python3 -I - <<'PY'
from pathlib import Path
import secrets,os,shutil
s=Path('/opt/hisuda-v210/gateway.conf').read_text()
assert s.count('  include /var/lib/hisuda-v210/verify-key.conf;')==1
key=secrets.token_hex(32)
init=secrets.token_hex(32)
for name,data in [('management',key),('bootstrap',init)]:
 Path(name).write_text(data)
 shutil.chown(name,user='zhaoterry')
 os.chmod(name,0o400)
s=s.replace('  include /var/lib/hisuda-v210/verify-key.conf;', '  map $http_x_api_key $hs210_auth_ok { default 0; "'+key+'" 1; }\n  map "$uri:$http_x_hisuda_init" $init_denied { default 0; "~^/box/[^/]+/init:'+init+'$" 0; "~^/box/[^/]+/init:" 1; }')
# 只为本轮隔离节点打开生命周期路由，无模板删除权限。
s=s.replace('^(/v2)?/sandboxes(/[A-Za-z0-9_-]+)?$', '^((/v2)?/sandboxes(/[A-Za-z0-9_-]+(/(pause|resume|snapshots))?)?|/snapshots)$')
s=s.replace('location = /cube/sandbox/info {','location = /cube/sandbox/info {\n      if ($hs210_auth_ok != 1) { return 403; }\n      proxy_set_header X-API-Key "";')
s=s.replace('proxy_pass http://$1:49983/$2;', 'if ($init_denied = 1) { return 403; }\n      proxy_set_header X-Hisuda-Init "";\n      proxy_pass http://$1:49983/$2;')
s=s.replace('^/box/(10','^/box/(?<guestip>10').replace('/(health|init|probe|','/(?<guestop>health|init|probe|').replace('$1:49983/$2','$guestip:49983/$guestop')
assert s.count('?<guestip>')==1 and s.count('if ($init_denied')==1 and s.count('if ($hs210_auth_ok != 1)')>=1
Path('gateway.conf').write_text(s)
shutil.chown('gateway.conf',user='hs210tls')
os.chmod('gateway.conf',0o400)
PY
install -d -m755 /run/systemd/system/hs210-tls.service.d
cat >/run/systemd/system/hs210-tls.service.d/verify.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/opt/hisuda-v210/nginx -p /run/hs210tls/ -c /run/hs210-review/gateway.conf
EOF
chmod 644 /run/systemd/system/hs210-tls.service.d/verify.conf
systemctl daemon-reload
systemctl start hs210.target
/opt/hisuda-v210/check-inventory
ip netns exec hs210 /usr/local/services/cubetoolbox/CubeMaster/bin/cubemastercli -a 127.0.0.1 template list |
  awk '$1=="tpl-1b6d12cfeca84f47a721af92" && $2=="hisuda-headless-4141e08" && $3=="READY" {ok=1; print $1,$2,$3} END{exit !ok}'
