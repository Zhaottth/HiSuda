package live

import (
	"fmt"
	"testing"
	"time"
)

func TestT1703(t *testing.T) {
	t.Run("device_core", func(t *testing.T) {
		a := customer(t)
		b, other := separate(t, a), separate(t, a)
		email, pw := random()[:18]+"@example.invalid", random()
		a.register(t, email, pw)
		b.expect(t, password, random(), b.form(t, email, pw, "login"), 200)
		other.register(t, random()[:18]+"@example.invalid", random())
		const base = "/api/devices"
		const register = `{"version":1,"capabilities":["view","control"]}`
		a.expect(t, base, random(), register, 403)
		fixture(t, `update app.grants set actions=actions||array['device.manage','device.view','device.control'],revision=revision+1 where revoked_at is null`)
		a.expect(t, base, random(), `{"version":1,"capabilities":["skydive"]}`, 422)
		type receipt struct {
			ID, Ticket, State string
			Epoch             int64 `json:"control_epoch"`
		}
		post := func(c client, path, key, body string) receipt {
			t.Helper()
			var r receipt
			read(t, c.call(t, path, key, body, 200), &r)
			return r
		}
		k := random()
		d := post(a, base, k, register)
		if len(d.ID) != 36 || d.Epoch != 1 || d.State != "active" || post(a, base, k, register) != d {
			t.Fatal("registration receipt")
		}
		a.expect(t, base, k, `{"version":1,"capabilities":["view"]}`, 409)
		var list struct{ Devices []receipt }
		read(t, b.call(t, base, "", "", 200), &list)
		if len(list.Devices) != 1 || list.Devices[0] != d {
			t.Fatal("device absent")
		}
		read(t, other.call(t, base, "", "", 200), &list)
		if len(list.Devices) != 0 {
			t.Fatal("foreign device")
		}
		path := base + "/" + d.ID
		issue := func(epoch int64, purpose string) string {
			return fmt.Sprintf(`{"version":1,"purpose":"%s","control_epoch":%d}`, purpose, epoch)
		}
		consume := func(epoch int64, purpose, ticket string) string {
			return fmt.Sprintf(`{"version":1,"purpose":"%s","control_epoch":%d,"ticket":"%s"}`, purpose, epoch, ticket)
		}
		control := func(epoch int64, action string) string {
			return fmt.Sprintf(`{"version":1,"action":"%s","control_epoch":%d}`, action, epoch)
		}
		other.expect(t, path+"/tickets", random(), issue(1, "control"), 404)
		other.expect(t, path+"/control", random(), control(1, "revoke"), 404)
		b.expect(t, path+"/tickets", random(), issue(1, "skydive"), 422)
		view := post(b, path+"/tickets", random(), issue(1, "view"))
		if len(view.Ticket) != 64 {
			t.Fatal("missing ticket")
		}
		a.expect(t, path+"/redeem", random(), consume(1, "control", view.Ticket), 403)
		b.expect(t, path+"/redeem", random(), consume(1, "view", view.Ticket), 403)
		other.expect(t, path+"/redeem", random(), consume(1, "view", view.Ticket), 404)
		if post(a, path+"/redeem", random(), consume(1, "view", view.Ticket)).Epoch != 1 {
			t.Fatal("view changed control")
		}
		a.expect(t, path+"/redeem", random(), consume(1, "view", view.Ticket), 409)
		key := random()
		ticket := post(b, path+"/tickets", key, issue(1, "control"))
		if len(ticket.Ticket) != 64 || post(b, path+"/tickets", key, issue(1, "control")) != ticket {
			t.Fatal("ticket replay")
		}
		b.expect(t, path+"/tickets", key, issue(1, "view"), 409)
		stale := post(b, path+"/tickets", random(), issue(1, "control"))
		// 同一张票并发兑换，只允许一次取得控制。
		statuses := make(chan int, 2)
		for range 2 {
			go func() { statuses <- decision(t, a, path+"/redeem", random(), consume(1, "control", ticket.Ticket)) }()
		}
		one, two := <-statuses, <-statuses
		if !(one == 200 && two == 409 || one == 409 && two == 200) {
			t.Fatal("concurrent receipt", one, two)
		}
		a.expect(t, path+"/redeem", random(), consume(1, "control", stale.Ticket), 409)
		b.expect(t, path+"/tickets", random(), issue(2, "control"), 409)
		b.expect(t, path+"/control", random(), control(1, "handback"), 409)
		key = random()
		back := post(b, path+"/control", key, control(2, "handback"))
		if back.Epoch != 3 || post(b, path+"/control", key, control(2, "handback")) != back {
			t.Fatal("handback")
		}
		expired := post(b, path+"/tickets", random(), issue(3, "view"))
		// 等数据库期限自然失效，原签发回执不可改写。
		time.Sleep(30 * time.Second)
		a.expect(t, path+"/redeem", random(), consume(3, "view", expired.Ticket), 403)
		old := post(b, path+"/tickets", random(), issue(3, "control"))
		fixture(t, `update app.grants set revision=revision+1 where 'device.manage'=any(actions)`)
		a.expect(t, path+"/redeem", random(), consume(3, "control", old.Ticket), 403)
		live := post(b, path+"/tickets", random(), issue(3, "control"))
		if post(a, path+"/redeem", random(), consume(3, "control", live.Ticket)).Epoch != 4 {
			t.Fatal("new holder")
		}
		b.expect(t, "/api/auth/logout", random(), version, 200)
		if fixture(t, `select count(*) from app.devices where control_epoch=5 and control_holder is null`) != "1" {
			t.Fatal("logout did not fence")
		}
		b.expect(t, path+"/tickets", random(), issue(5, "view"), 401)
		b.expect(t, password, random(), b.form(t, email, pw, "login"), 200)
		last := post(b, path+"/tickets", random(), issue(5, "view"))
		if res := post(a, path+"/control", random(), control(5, "revoke")); res.Epoch != 6 || res.State != "revoked" {
			t.Fatal("device revoke")
		}
		a.expect(t, path+"/redeem", random(), consume(5, "view", last.Ticket), 409)
		b.expect(t, path+"/tickets", random(), issue(6, "view"), 409)
		limited := post(a, base, random(), `{"version":1,"capabilities":["view"]}`)
		b.expect(t, base+"/"+limited.ID+"/tickets", random(), issue(1, "control"), 403)
		fixture(t, `update app.grants set actions=array_remove(actions,'device.view'),revision=revision+1`)
		b.expect(t, base+"/"+limited.ID+"/tickets", random(), issue(1, "view"), 403)
		if fixture(t, `select not has_table_privilege('hisuda_api','app.devices','UPDATE') and not has_table_privilege('hisuda_runtime','app.devices','SELECT') and not exists(select from app.request_receipts where operation like 'device.%' and response ? 'ticket')`) != "t" {
			t.Fatal("device access or plaintext receipt")
		}
		// 仅有控制权限时不能借设备登记申请观看。撤权清掉原持有者，设备端退出后旧票失效。
		fresh := post(a, base, random(), register)
		freshPath := base + "/" + fresh.ID
		freshTicket := post(b, freshPath+"/tickets", random(), issue(1, "control"))
		post(a, freshPath+"/redeem", random(), consume(1, "control", freshTicket.Ticket))
		fixture(t, `update app.grants set revision=revision+1 where 'device.manage'=any(actions)`)
		if fixture(t, `select count(*) from app.devices where control_epoch=3 and control_holder is null and state='active'`) != "1" {
			t.Fatal("grant change did not fence")
		}
		reissued := post(b, freshPath+"/tickets", random(), issue(3, "control"))
		a.expect(t, "/api/auth/logout", random(), version, 200)
		b.expect(t, freshPath+"/tickets", random(), issue(3, "control"), 409)
		b.expect(t, freshPath+"/redeem", random(), consume(3, "control", reissued.Ticket), 409)
		t.Log("independent sessions, concurrent redeem", one, two, "logout epoch 5, revoke epoch 6")
	})
}
