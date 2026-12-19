package live

import (
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/host"
	"testing"
	"time"
)

func deskControl(t *testing.T, l *boxLab, id, op string, ep int, status int) {
	t.Helper()
	l.c.expect(t, "/api/devices/"+id+"/desktop", random(), fmt.Sprintf(`{"version":1,"action":%q,"epoch":%d}`, op, ep), status)
}
func TestT1702(t *testing.T) {
	l := configuredBox(t, true, func(bot string) {
		fixture(t, "update app.grants set actions=actions||array['device.view','device.manage','device.control','desktop.open','box.lifecycle'],revision=revision+1 where constraints->>'bot'='"+bot+"'")
	})
	defer l.destroy(t)
	l.perform(t, openAction())
	l.perform(t, host.BoxAction{Action: "desktop"})
	id := desktopID(t, l)
	l.perform(t, host.BoxAction{Action: "hold", Task: l.task})
	before := shot(t, l, id, 1)
	deskControl(t, l, id, "login", 1, 200)
	deskControl(t, l, id, "take", 1, 409)
	deskControl(t, l, id, "frame", 2, 403)
	deskControl(t, l, id, "profile", 2, 422)
	// 仅合成普通按键，不采集秘密。登录响应只能返回确认水位。
	var secret shotResult
	read(t, l.c.call(t, "/api/devices/"+id+"/desktop", random(), `{"version":1,"action":"input","epoch":2,"seq":1,"kind":"key","key":97,"frame":"0000000000000000000000000000000000000000000000000000000000000000"}`, 200), &secret)
	if secret.Ack != 1 || secret.Frame != "" || len(secret.PNG) != 0 || len(secret.Events) != 0 {
		t.Fatal("sensitive frame")
	}
	deskControl(t, l, id, "return", 2, 200)
	a := host.Desktop{Action: "input", Epoch: 2, Seq: 1, Kind: "key", Key: 97, Frame: before.Frame}
	action(t, l, id, a, 409)
	time.Sleep(510 * time.Millisecond)
	f := shot(t, l, id, 3)
	if f.At <= before.At {
		t.Fatal("old frame")
	}
	deskControl(t, l, id, "take", 3, 200)
	deskControl(t, l, id, "stop", 1, 200)
	deskControl(t, l, id, "return", 4, 409)
	stopCheck(t, "select count(*) from app.desktop_transfers where reason='return' and confirmed", "1")
	l.stop()
	fixture(t, "update app.box_waits set expires_at=expires_at-interval '16 minutes',last_input=last_input-interval '16 minutes'")
	l.serve(t, "headless")
	waitValue(t, "select observed_state from app.boxes where id='"+l.box+"'", "paused")
	l.perform(t, host.BoxAction{Action: "resume"})
	stopCheck(t, "select state from run.tasks where id='"+l.task+"'", "waiting")
	t.Log("returned once, stopped, real pause and resume", l.task)
}
