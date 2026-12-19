package live

import (
	"net/http"
	"testing"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

// 原普通审批链路回归。使用本轮专库和真实子进程，故意丢弃回执，不引入复现入口。
func TestApprovalUnknownReplay(t *testing.T) {
	p := &computation{mode: "unknown"}
	const yes = `{"version":1,"expected_revision":1,"decision":"approve"}`
	key := random()
	var jar http.CookieJar
	var route, aid, bot, effect, counts string
	// 只核对原效果及其根的结算，不用第二笔执行来确认第一笔。
	totals := func(t *testing.T) string {
		return fixture(t, `select count(distinct f.id),count(distinct u.id),count(distinct j.id)
 from run.effects f left join app.usage u on u.effect_id=f.id left join app.ledger_transactions j on j.usage_id=u.id
 where f.root_id=(select root_id from run.effects where id='`+effect+"')")
	}
	if !t.Run("dispatch", func(t *testing.T) {
		c, path, b := setupWork(t, p, controlledDM{reply: workReply})
		bot = b
		fixture(t, `update app.grants set actions=actions||array['task.approve'],constraints=constraints||'{"approval_seconds":60}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
		src := postText(t, c, path, workQuestion)
		q := " from run.tasks where owner_bot_id='" + bot + "'"
		waitValue(t, "select wait_spec->>'reason'"+q, "approval")
		stopCheck(t, "select count(*) from run.occupancy where bot_id='"+bot+"'", "0")
		stopCheck(t, "select count(*) from app.approvals where requested_by='"+bot+"' and state='pending'", "1")
		aid = fixture(t, "select wait_spec->>'approval'"+q)
		effect = fixture(t, "select effect_id from app.approvals where id='"+aid+"'")
		stopCheck(t, "select state,dispatch_generation from run.effects where id='"+effect+"'", "prepared|0")
		if p.starts.Load() != 0 {
			t.Fatal("批准前执行")
		}
		route = "/api/approvals/" + aid + "/decision"
		c.expect(t, route, key, yes, 200)
		waitValue(t, "select wait_spec->>'reason'"+q, "verification_required")
		stopCheck(t, "select state,dispatch_generation from run.effects where id='"+effect+"'", "unknown|1")
		counts = totals(t)
		jar = c.Jar
		t.Logf("message=%s approval=%s effect=%s counts=%s", src.ID, aid, effect, counts)
	}) {
		return
	}
	t.Run("restart", func(t *testing.T) {
		c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply {
			t.Error("重启后重复推理")
			return runtime.ModelReply{}
		}}, "publish_complete", func(db *runtime.Database) { db.AsyncMultiply = p.start })
		c.Jar = jar
		c.expect(t, route, key, yes, 200)
		c.expect(t, route, random(), yes, 409)
		stopCheck(t, "select count(*),count(consumed_at),count(distinct consumed_effect_id) from app.approvals where requested_by='"+bot+"'", "1|1|1")
		stopCheck(t, "select count(*) from run.events where dedupe_key='"+aid+"' and kind='task_resume'", "1")
		stopCheck(t, "select state,dispatch_generation from run.effects where id='"+effect+"'", "unknown|1")
		if p.starts.Load() != 1 || totals(t) != counts {
			t.Fatal("未知效果被重复执行或结算")
		}
	})
}
