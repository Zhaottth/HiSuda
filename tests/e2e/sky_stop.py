# 独立观察者只看 Chrome 原生勾选状态。达到第三项后走与 Host 相同的 Guest 急停入口。
import json, socket, subprocess, sys, time
control = subprocess.Popen([sys.executable, '-I', '-u', 'agent.py', 'interrupt'],
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE)
assert control.stdout.readline().strip() == b'ready'
while True:
    time.sleep(.014)
    try:
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(.25)
            conn.connect('/tmp/h18/dom.sock')
            state = json.loads(conn.makefile('rb').read(65536))
        if state and sum(item['checked'] for item in state['controls']) == 3:
            time.sleep(.01)
            control.stdin.write(b'5\n')
            control.stdin.flush()
            break
    except (OSError, ValueError):
        continue
