package live

import (
	"fmt"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const quotaURL = "/api/billing/quotas"
const entitlementURL = "/api/billing/entitlements"
const skyURL = "/api/skydive/sessions"
const catalogURL = "/api/catalog/plans?region=TW"

func TestT2001(t *testing.T) {
	t.Run("pricing_entitlements", func(t *testing.T) {
		t.Run("default_and_forgery", testPricingDefault)
		t.Run("computer_and_skydive", testPricingDevice)
		t.Run("four_bots_and_replay", testPricingBots)
		t.Run("catalog_and_rollback", testPlanVersions)
		t.Run("subscription_fences", testPlanSubscription)
		t.Run("role_costs_and_modes", testPlanCharges)
		t.Run("background_floor", testPlanFloor)
		t.Run("inflight_downgrade", testPlanInflight)
		t.Run("saved_changes", testPlanChanges)
		t.Run("missing_limits_and_overlap", testPlanInvalid)
		t.Run("two_accounts_and_last_slot", testPlanRace)
		t.Run("expiry_and_sublimits", testPlanExpiry)
		t.Run("revoked_change", testPlanRevoked)
		t.Run("rejected_reservations", testPlanReject)
		t.Run("shared_clock_isolation", testPlanIsolation)
		t.Run("primary_read_only", testPrimaryReadOnly)
		t.Run("group_plan_limit", testGroupPlanLimit)
		t.Run("unknown_usage", testPlanUnknown)
	})
}

func testPricingDefault(t *testing.T) {
	c := customer(t)
	c.expect(t, quotaURL, "", "", 401)
	c.register(t, random()[:18]+"@example.invalid", random())
	c.expect(t, quotaURL+"?payer=other", "", "", 403)
	c.expect(t, catalogURL+"&price=0", "", "", 403)
	c.expect(t, skyURL, random(), `{"version":1,"plan":"Max","enabled":true,"payer":"other"}`, 422)
	var card struct{ Plans []any }
	read(t, c.call(t, catalogURL, "", "", 200), &card)
	if card.Plans == nil || len(card.Plans) > 0 {
		t.Fatal("未发布价格")
	}
	var state struct {
		Skydive struct {
			Entitled, CanStart bool
			Reason             string `json:"reason"`
		}
	}
	read(t, c.call(t, entitlementURL, "", "", 200), &state)
	if state.Skydive.Entitled || state.Skydive.CanStart || state.Skydive.Reason != "skydive_not_entitled" {
		t.Fatal("无订阅却获得高级能力")
	}
}

func testPricingDevice(t *testing.T) {
	c := customer(t)
	c.register(t, random()[:18]+"@example.invalid", random())
	b := c.create(t, random()).Bot
	fixture(t, `update app.grants set actions=actions||array['device.manage','device.view','device.control'],revision=revision+1 where tenant_id=(select tenant_id from app.bots where id='`+b.ID+"')")
	var d struct{ ID string }
	read(t, c.call(t, "/api/devices", random(), `{"version":1,"capabilities":["view","control"]}`, 200), &d)
	path := "/api/devices/" + d.ID
	var ticket struct{ Ticket string }
	read(t, c.call(t, path+"/tickets", random(), `{"version":1,"purpose":"view","control_epoch":1}`, 200), &ticket)
	c.expect(t, path+"/redeem", random(), fmt.Sprintf(`{"version":1,"purpose":"view","control_epoch":1,"ticket":"%s"}`, ticket.Ticket), 200)
	c.expect(t, path+"/tickets", random(), `{"version":1,"purpose":"skydive","control_epoch":1}`, 422)
	c.expect(t, path+"/tickets", random(), `{"version":1,"purpose":"view","control_epoch":1,"continuous":true}`, 422)
	body := fmt.Sprintf(`{"version":1,"device_id":"%s","control_epoch":1,"scope":"view","consent":true}`, d.ID)
	k := random()
	for range 2 {
		var denied struct{ Error struct{ Code string } }
		read(t, c.call(t, skyURL, k, body, 403), &denied)
		if denied.Error.Code != "skydive_not_entitled" {
			t.Fatal("错误原因", denied.Error.Code)
		}
	}
	c.expect(t, path+"/tickets", random(), `{"version":1,"purpose":"view","control_epoch":1}`, 200)
	stopCheck(t, "select count(*) from run.effects where tenant_id=(select tenant_id from app.bots where id='"+b.ID+"')", "0")
	stopCheck(t, "select count(*) from app.usage where tenant_id=(select tenant_id from app.bots where id='"+b.ID+"')", "0")
	t.Log("普通观看票已兑换，未接设备画面", d.ID)
}

func testPricingBots(t *testing.T) {
	c := customer(t)
	c.register(t, random()[:18]+"@example.invalid", random())
	for range 3 {
		c.create(t, random())
	}
	k := random()
	fourth := c.create(t, k)
	if c.create(t, k) != fourth {
		t.Fatal("重放改变资源")
	}
	c.expect(t, bots, random(), create, 409)
	stopCheck(t, `select count(*) from app.bots b join app.rooms r on r.id=b.default_dm_id and r.dm_bot_id=b.id join run.sessions s on s.id=b.main_session_id where b.tenant_id=(select tenant_id from app.bots where id='`+fourth.Bot.ID+"')", "4")
}

// 所有价格、名单及订阅凭据只在本次专库中合成，不能作为商业合同。
const pricingPolicy = `{"name":"Pro","region":"TW","currency":"TWD","minor":200,"cycle":"month","tax_included":true,
"bots":4,"computer":true,"weekly":100000,"companion":30000,"minimum":1024,"background_floor":0.15,
"chat":{"purpose":"chat","model":"gpt-6.3-astra","price":"chat-1","input":5,"output":20,"max_tokens":16384},
"work":{"purpose":"work","model":"gpt-6.3-astra","price":"work-1","input":6,"output":30,"max_tokens":16384},
"skydive":{"enabled":false}}`
const skyCard = `{"enabled":true,"purpose":"skydive","model":"dedicated-test","profile":"skydive.test","price":"sky-test","input":12,"output":60,"max_tokens":500,"session_tokens":3000,"weekly_tokens":7000,"session_seconds":60}`

func publishPlan(t *testing.T, sku string, ver int, policy string) {
	t.Helper()
	fixture(t, fmt.Sprintf(`begin;
 insert into app.catalog(scope,kind,key,state,current_version) values('platform','plan','%s','active',%d)
 on conflict(key) do update set current_version=excluded.current_version;
 with data as (select '%s'::jsonb p)
 insert into app.config_versions(catalog_id,version,schema_version,config,digest,published_by,verified_ref)
 select id,%d,1,p,encode(sha256(convert_to(p::text,'UTF8')),'hex'),'test','local-only' from app.catalog,data where key='%s';
 commit;`, sku, ver, policy, ver, sku))
}

func planTenant(bot string) string { return "(select tenant_id from app.bots where id='" + bot + "')" }
func bindPlan(t *testing.T, bot, sku string, v int, source string) string {
	t.Helper()
	return fixture(t, fmt.Sprintf("select app.bind_plan(%s,'%s',%d,'%s','fixture',clock_timestamp()+interval '1 day','%s',false)", planTenant(bot), sku, v, source, random()))
}

type planView struct {
	Plan         string
	BotLimit     int `json:"bot_limit"`
	Availability struct {
		Mode, Reason string
		CanWork      bool `json:"can_start_work"`
		Companion    struct {
			State string
			Used  int
		}
	}
	Skydive struct {
		Entitled bool
		CanStart bool `json:"can_start"`
		Reason   string
		Weekly   int `json:"weekly_tokens"`
	}
}

func pricingView(t *testing.T, c client) planView {
	t.Helper()
	var p planView
	read(t, c.call(t, quotaURL, "", "", 200), &p)
	return p
}

func testPlanVersions(t *testing.T) {
	c := customer(t)
	c.register(t, random()[:18]+"@example.invalid", random())
	b := c.create(t, random()).Bot
	tenant := planTenant(b.ID)
	for _, name := range []string{"Free", "Plus", "Pro", "Enterprise", "Max"} {
		policy := strings.Replace(pricingPolicy, `"Pro"`, fmt.Sprintf("%q", name), 1)
		if name == "Free" {
			policy = strings.Replace(policy, `"minor":200`, `"minor":0`, 1)
		}
		publishPlan(t, name, 1, policy)
	}
	var list struct {
		Plans []struct {
			SKU, Name, Region, Currency string
			Minor, Version              int
			Skydive                     bool
			Chat, Work, Profile         any
		}
	}
	read(t, c.call(t, catalogURL, "", "", 200), &list)
	if len(list.Plans) != 5 {
		t.Fatal("未返回已发布版本")
	}
	for _, x := range list.Plans {
		if x.Name != x.SKU || x.Region != "TW" || x.Currency != "TWD" || x.Version != 1 || x.Skydive || x.Chat != nil || x.Work != nil || x.Profile != nil || x.Name != "Free" && x.Minor != 200 {
			t.Fatal("报价泄漏或错误", x)
		}
	}
	read(t, c.call(t, "/api/catalog/plans?region=US", "", "", 200), &list)
	if len(list.Plans) != 0 {
		t.Fatal("跨市场报价")
	}
	first := bindPlan(t, b.ID, "Pro", 1, "onboarding")
	for range 3 {
		c.create(t, random())
	}
	c.expect(t, bots, random(), create, 409)
	if view := pricingView(t, c); view.BotLimit != 4 || view.Plan != "Pro/1" {
		t.Fatal(view)
	}
	lower := strings.NewReplacer(`"bots":4`, `"bots":2`, `"minor":200`, `"minor":100`).Replace(pricingPolicy)
	publishPlan(t, "Pro", 2, lower)
	if pricingView(t, c).Plan != "Pro/1" {
		t.Fatal("发布新价改变旧合同")
	}
	read(t, c.call(t, catalogURL, "", "", 200), &list)
	found := false
	for _, x := range list.Plans {
		if x.SKU == "Pro" && x.Version == 2 && x.Minor == 100 {
			found = true
		}
	}
	if !found {
		t.Fatal("新报价缺失")
	}
	bindPlan(t, b.ID, "Pro", 2, "subscription")
	if view := pricingView(t, c); view.BotLimit != 2 || view.Plan != "Pro/2" {
		t.Fatal(view)
	}
	stopCheck(t, "select count(*) from app.bots where tenant_id="+tenant, "4")
	stopCheck(t, "select state from app.entitlements where id='"+first+"'", "revoked")
	fixture(t, `do $$ begin
 begin update app.config_versions set config='{}'; raise exception 'mutable'; exception when check_violation then null;end;
 begin perform app.bind_plan(`+tenant+`,'Pro',1,'subscription','fixture',clock_timestamp()+interval '1 hour','bad',true);
 raise exception 'wider';exception when insufficient_privilege then null;end;
 end $$;`)
	publishPlan(t, "Pro", 3, pricingPolicy)
	bindPlan(t, b.ID, "Pro", 3, "subscription")
	stmt := "select app.bind_plan(" + tenant + ",'Pro',2,'subscription','fixture',(select effective_until from app.entitlements where tenant_id=" + tenant + " and plan_ref='Pro/3'),'restore',true)"
	if key := fixture(t, stmt); len(key) != 36 || fixture(t, stmt) != key || pricingView(t, c).Plan != "Pro/2" {
		t.Fatal("回退未按原键生效")
	}
	fixture(t, `do $$ begin
 begin perform app.bind_plan(`+tenant+`,'Pro',3,'subscription','fixture',clock_timestamp()+interval '1 hour','widen',true);
 raise exception 'reopened higher limit';exception when insufficient_privilege then null;end;
 end $$;`)
	stopCheck(t, "select not has_function_privilege('hisuda_api','run.apply_task_input(run.runs,uuid,uuid,bigint)','execute') and not has_function_privilege('hisuda_runtime','run.apply_task_input(run.runs,uuid,uuid,bigint)','execute')", "t")
	stopCheck(t, `select not has_function_privilege('hisuda_api','app.bind_plan(uuid,text,integer,text,text,timestamptz,text,boolean)','execute') and not has_table_privilege('hisuda_api','app.config_versions','select') and not has_table_privilege('hisuda_runtime','app.skydive_allowlist','update')`, "t")
}

func testPlanSubscription(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply { t.Error("不应调用模型"); return runtime.ModelReply{} }}, "publish_complete")
	_, bot := dmSetup(t, c)
	tenant := planTenant(bot)
	other := separate(t, c)
	other.register(t, random()[:18]+"@example.invalid", random())
	fixture(t, "update app.grants set actions=actions||array['device.manage','device.view'],revision=revision+1 where tenant_id="+tenant)
	var d struct{ ID string }
	read(t, c.call(t, "/api/devices", random(), `{"version":1,"capabilities":["view"]}`, 200), &d)
	body := fmt.Sprintf(`{"version":1,"device_id":"%s","control_epoch":1,"scope":"view","consent":true}`, d.ID)
	k := random()
	other.expect(t, skyURL, k, body, 404)
	publishPlan(t, "max-test", 1, strings.Replace(pricingPolicy, `"Pro"`, `"Max"`, 1))
	bindPlan(t, bot, "max-test", 1, "subscription")
	c.expect(t, skyURL, k, body, 403)
	policy := strings.Replace(pricingPolicy, `{"enabled":false}`, skyCard, 1)
	publishPlan(t, "advanced", 1, policy)
	bindPlan(t, bot, "advanced", 1, "subscription")
	c.expect(t, skyURL, k, body, 403)
	fixture(t, "insert into app.skydive_allowlist(catalog_id,version) select id,1 from app.catalog where key='advanced'")
	c.expect(t, skyURL, k, body, 403)
	fixture(t, "update app.skydive_allowlist set enabled=true")
	if v := pricingView(t, c); !v.Skydive.Entitled || v.Skydive.CanStart || v.Skydive.Weekly != 7000 || !v.Availability.CanWork {
		t.Fatal(v)
	}
	c.expect(t, skyURL, k, strings.Replace(body, "true", "false", 1), 403)
	c.expect(t, skyURL, k, body, 503)
	c.expect(t, skyURL, k, strings.Replace(body, `"control_epoch":1`, `"control_epoch":2`, 1), 409)
	fixture(t, "update app.skydive_allowlist set enabled=false")
	c.expect(t, skyURL, k, body, 403)
	fixture(t, "update app.skydive_allowlist set enabled=true")
	bindPlan(t, bot, "advanced", 1, "onboarding")
	c.expect(t, skyURL, k, body, 403)
	grant := bindPlan(t, bot, "advanced", 1, "subscription")
	c.expect(t, skyURL, k, body, 503)
	fixture(t, "update app.entitlements set state='revoked',revoked_at=clock_timestamp() where id='"+grant+"'")
	c.expect(t, skyURL, k, body, 403)
	c.expect(t, bots, random(), create, 409)
	publishPlan(t, "free-test", 1, strings.NewReplacer(`"Pro"`, `"Free"`, `"minor":200`, `"minor":0`).Replace(pricingPolicy))
	bindPlan(t, bot, "free-test", 1, "free")
	c.expect(t, skyURL, k, body, 403)
	c.expect(t, "/api/devices/"+d.ID+"/tickets", random(), `{"version":1,"purpose":"view","control_epoch":1}`, 200)
	for _, table := range []string{"run.effects", "app.reservations", "app.usage"} {
		stopCheck(t, "select count(*) from "+table+" where tenant_id="+tenant, "0")
	}
	stopCheck(t, "select count(*) from app.ledger_transactions where kind='usage' and tenant_id="+tenant, "0")
	t.Log("开发设备", d.ID, "受控撤权", grant, "原键重试无新效果")
}

func testPlanCharges(t *testing.T) {
	var n atomic.Int32
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		n.Add(1)
		if s.Purpose == "work" {
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		return decisionReply(s, `{"task_description":"校对","actions":[{"op":"start"}],"reply":"受理校对。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	publishPlan(t, "charges", 1, pricingPolicy)
	bindPlan(t, bot, "charges", 1, "subscription")
	tenant := planTenant(bot)
	q := " where tenant_id=" + tenant
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
	stopCheck(t, "select string_agg(price_ref||'/'||consumed_amount,',' order by price_ref) from app.reservations"+q+" and state='settled' and limit_snapshot->>'plan_ref'='charges/1'", "chat-1/740,work-1/960")
	stopCheck(t, "select sum(amount_micro) from app.ledger_entries"+q, "0")
	stopCheck(t, "select used_units from app.quota_periods"+q, "224")
	t.Log("原消息", src.ID, "主副用途和效果", fixture(t, "select purpose,effect_id from app.usage"+q))
	set := func(key, val string) { fixture(t, "update app.quota_periods set "+val+q+" and quota_key='"+key+"'") }
	set("advanced.week", "reserved_units=99776")
	if v := pricingView(t, c); v.Availability.Mode != "FULL" || v.Availability.Reason != "quota_held" {
		t.Fatal(v)
	}
	set("advanced.week", "used_units=100000,reserved_units=0")
	for range 2 {
		c.expect(t, bots, "", "", 200)
		c.expect(t, "/api/account", "", "", 200)
		if v := pricingView(t, c); v.Availability.Mode != "CHAT_ONLY" || v.Availability.Companion.State != "not_started" {
			t.Fatal(v)
		}
	}
	stopCheck(t, "select count(*) from app.quota_periods"+q, "1")
	msg := postText(t, c, path, workerGoal)
	waitValue(t, "select body from app.messages where reply_to_id='"+msg.ID+"'", "当前无法受理这项工作。")
	stopCheck(t, "select count(*) from run.tasks"+q+" and kind='work'", "1")
	stopCheck(t, "select count(*) from app.quota_periods"+q+" and quota_key='companion.window' and used_units=112 and period_end-period_start=interval '18000 seconds'", "1")
	set("companion.window", "used_units=30000")
	if v := pricingView(t, c); v.Availability.Mode != "RESTING" {
		t.Fatal(v)
	}
	set("companion.window", "used_units=112")
	if v := pricingView(t, c); v.Availability.Mode != "CHAT_ONLY" || v.Availability.CanWork {
		t.Fatal(v)
	}
	set("advanced.week", "used_units=224")
	if v := pricingView(t, c); v.Availability.Mode != "FULL" || !v.Availability.CanWork || v.Availability.Companion.Used != 112 || n.Load() != 3 {
		t.Fatal(v, n.Load())
	}
}

func testPlanFloor(t *testing.T) {
	for _, p := range []string{"composer_prediction", "proactive_chat", "autodream"} {
		stopCheck(t, "select string_agg(app.paid_background_ok('"+p+"',n,10000,0.15)::text,',' order by n) from generate_series(1499,1501)n", "false,true,true")
	}
	stopCheck(t, "select app.paid_background_ok('dm.reply',1,10000,0.15) and not app.paid_background_ok('composer_prediction',1501,10000,0.16)", "t")
}

func testPlanInflight(t *testing.T) {
	started, release := make(chan string, 1), make(chan struct{})
	var count atomic.Int32
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		count.Add(1)
		started <- s.RequestID
		select {
		case <-release:
		case <-time.After(5 * time.Second):
		}
		return decisionReply(s, ordinaryStart)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	publishPlan(t, "before", 1, pricingPolicy)
	bindPlan(t, bot, "before", 1, "subscription")
	src := postText(t, c, path, workerGoal)
	select {
	case req := <-started:
		t.Log("在途请求", req)
	case <-time.After(4 * time.Second):
		t.Fatal("未预留")
	}
	tenant := planTenant(bot)
	stopCheck(t, "select count(*) from app.reservations where state='open' and tenant_id="+tenant, "1")
	publishPlan(t, "after", 1, strings.Replace(pricingPolicy, "chat-1", "chat-2", 1))
	bindPlan(t, bot, "after", 1, "subscription")
	close(release)
	waitValue(t, "select body from app.messages where reply_to_id='"+src.ID+"'", "当前无法受理这项工作。")
	stopCheck(t, "select count(*) from app.reservations where state='settled' and price_ref='chat-1' and tenant_id="+tenant, "1")
	stopCheck(t, "select count(*) from run.tasks where tenant_id="+tenant, "0")
	if count.Load() != 1 {
		t.Fatal("未知结果重派")
	}
}

func testPlanChanges(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, "")
	publishPlan(t, "pending", 1, pricingPolicy)
	bindPlan(t, bot, "pending", 1, "subscription")
	replies <- ordinaryStart
	postText(t, c, path, planQuestion)
	q := " where owner_bot_id='" + bot + "' and kind='work'"
	waitValue(t, "select state from run.tasks"+q, "waiting")
	tid := fixture(t, "select id from run.tasks"+q)
	tenant := planTenant(bot)
	set := func(amount string) {
		fixture(t, "update app.quota_periods set used_units="+amount+" where quota_key='advanced.week' and tenant_id="+tenant)
	}
	set("100000")
	stage := func(body string) string {
		replies <- fmt.Sprintf(`{"task_description":"改稿","actions":[{"op":"start","mode":"amend","task_id":"%s"}],"reply":"已改。"}`, tid)
		in := postText(t, c, path, body)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+in.ID+"'", "1")
		if state := fixture(t, "select payload->>'status' from run.events where source='task_action' and payload->>'source'='"+in.ID+"'"); state != "saved" {
			t.Fatal("未按原消息暂存", state)
		}
		stopCheck(t, "select checkpoint->>'constraint_revision' from run.tasks"+q, "1")
		stopCheck(t, "select app.pending_input(t) from run.tasks t"+q, "t")
		return in.ID
	}
	op := func(id, action string, want int) {
		t.Helper()
		t.Log("处理", action, id, want)
		k := random()
		payload := fmt.Sprintf(`{"version":1,"source_id":"%s","action":"%s","expected_revision":1}`, id, action)
		for range 2 {
			c.expect(t, "/api/tasks/"+tid+"/changes", k, payload, want)
		}
	}
	first := stage("请用中文")
	op(first, "apply", 409)
	op(first, "withdraw", 200)
	stopCheck(t, "select app.pending_input(t) from run.tasks t"+q, "f")
	second := stage("改用英文")
	fixture(t, "update app.quota_periods set period_start=clock_timestamp()-interval '6 hours',period_end=clock_timestamp()-interval '1 hour' where quota_key='companion.window' and tenant_id="+tenant)
	op(second, "apply", 409)
	set("224")
	op(second, "apply", 200)
	op(second, "withdraw", 409)
	stopCheck(t, "select checkpoint->>'constraint_revision' from run.tasks"+q, "2")
	stopCheck(t, "select count(*) from run.events where task_id='"+tid+"' and kind='requirements_changed' and dedupe_key='"+second+"'", "1")
	stopCheck(t, "select state from app.approvals where tenant_id="+tenant+" order by request_generation limit 1", "revoked")
	if p.starts.Load() != 0 {
		t.Fatal("暂存引发执行")
	}
	var view struct{ Changes []struct{ Status string } }
	read(t, c.call(t, "/api/tasks/"+tid, "", "", 200), &view)
	if len(view.Changes) != 2 || view.Changes[0].Status != "withdrawn" || view.Changes[1].Status != "applied" {
		t.Fatal("回执缺失", view)
	}
}

func testPlanInvalid(t *testing.T) {
	// 无价、无界、用途串用及重叠窗口均须拒绝。
	for _, bad := range []string{strings.Replace(skyCard, `"input":12,`, "", 1), strings.Replace(skyCard, `"max_tokens":500`, `"max_tokens":0`, 1), strings.Replace(skyCard, `"purpose":"skydive"`, `"purpose":"work"`, 1)} {
		policy := strings.Replace(pricingPolicy, `{"enabled":false}`, bad, 1)
		fixture(t, `do $$ declare x uuid; p jsonb:='`+policy+`'; begin
 begin insert into app.catalog(scope,kind,key,state,current_version) values('platform','plan','invalid','active',1) returning id into x;
 insert into app.config_versions(catalog_id,version,schema_version,config,digest,published_by,verified_ref)
 values(x,1,1,p,encode(sha256(convert_to(p::text,'UTF8')),'hex'),'test','invalid');
 raise exception 'bad card accepted'; exception when check_violation then null;end;end $$`)
	}
	fixture(t, `do $$ begin begin
 insert into app.quota_periods(tenant_id,beneficiary_kind,beneficiary_id,quota_key,unit,period_start,period_end,effective_policy_digest,limit_units)
 select tenant_id,beneficiary_kind,beneficiary_id,quota_key,unit,period_start+interval '1 second',period_end,effective_policy_digest,limit_units from app.quota_periods where quota_key='advanced.week' limit 1;
 raise exception 'overlap accepted';exception when check_violation then null; end;end $$`)
}

func testPlanRace(t *testing.T) {
	c := customer(t)
	c.register(t, random()[:18]+"@example.invalid", random())
	other := separate(t, c)
	other.register(t, random()[:18]+"@example.invalid", random())
	b := c.create(t, random()).Bot
	publishPlan(t, "single", 1, strings.Replace(pricingPolicy, `"bots":4`, `"bots":2`, 1))
	bindPlan(t, b.ID, "single", 1, "subscription")
	result := make(chan int, 2)
	for range 2 {
		go func() { result <- decision(t, c, bots, random(), create) }()
	}
	x, y := <-result, <-result
	if x != 201 && y != 201 || x != 409 && y != 409 {
		t.Fatal("最后名额", x, y)
	}
	if pricingView(t, other).Plan != "" || pricingView(t, other).BotLimit != 4 {
		t.Fatal("借用其他账户的权益")
	}
	stopCheck(t, "select count(*) from app.bots where tenant_id="+planTenant(b.ID), "2")
}

func testPlanExpiry(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply {
		t.Error("拒绝前不应调用")
		return runtime.ModelReply{}
	}}, "publish_complete")
	_, bot := dmSetup(t, c)
	tenant := planTenant(bot)
	fixture(t, "update app.grants set actions=actions||array['device.manage','device.view'],revision=revision+1 where tenant_id="+tenant)
	var d struct{ ID string }
	read(t, c.call(t, "/api/devices", random(), `{"version":1,"capabilities":["view"]}`, 200), &d)
	body := fmt.Sprintf(`{"version":1,"device_id":"%s","control_epoch":1,"scope":"view","consent":true}`, d.ID)
	for i, card := range []string{
		strings.Replace(skyCard, `"session_tokens":3000`, `"session_tokens":499`, 1),
		strings.NewReplacer(`"session_tokens":3000`, `"session_tokens":499`, `"weekly_tokens":7000`, `"weekly_tokens":499`).Replace(skyCard),
		skyCard,
	} {
		v := i + 1
		publishPlan(t, "expiry", v, strings.Replace(pricingPolicy, `{"enabled":false}`, card, 1))
		fixture(t, fmt.Sprintf("insert into app.skydive_allowlist(catalog_id,version,enabled) select id,%d,true from app.catalog where key='expiry'", v))
		if v < 3 {
			bindPlan(t, bot, "expiry", v, "subscription")
			c.expect(t, skyURL, random(), body, 409)
			if view := pricingView(t, c); view.Availability.Mode != "FULL" || view.Skydive.Reason != "skydive_budget_exhausted" {
				t.Fatal(view)
			}
		}
	}
	fixture(t, "select app.bind_plan("+tenant+",'expiry',3,'subscription','fixture',clock_timestamp()+interval '1 second','short',false)")
	c.expect(t, skyURL, random(), body, 503)
	waitValue(t, "select effective_until<=clock_timestamp() from app.entitlements where tenant_id="+tenant+" and grant_key='short'", "t")
	c.expect(t, skyURL, random(), body, 403)
	if v := pricingView(t, c); v.Plan != "" || v.BotLimit != 0 || v.Skydive.Entitled {
		t.Fatal("失效后退回旧权", v)
	}
	stopCheck(t, "select count(*) from app.reservations where tenant_id="+tenant, "0")
}

func testPlanRevoked(t *testing.T) {
	c, path, bot, p, replies := actionSession(t, "")
	publishPlan(t, "revocation", 1, pricingPolicy)
	bindPlan(t, bot, "revocation", 1, "subscription")
	replies <- ordinaryStart
	postText(t, c, path, planQuestion)
	q := " where owner_bot_id='" + bot + "' and kind='work'"
	waitValue(t, "select state from run.tasks"+q, "waiting")
	tid := fixture(t, "select id from run.tasks"+q)
	tenant := planTenant(bot)
	fixture(t, "update app.quota_periods set used_units=100000 where tenant_id="+tenant)
	replies <- fmt.Sprintf(`{"task_description":"修改","actions":[{"op":"start","mode":"amend","task_id":"%s"}],"reply":"已改。"}`, tid)
	in := postText(t, c, path, "改稿")
	waitValue(t, "select change_state from app.dm_inputs where source_id='"+in.ID+"'", "saved")
	url := "/api/tasks/" + tid + "/changes"
	body := fmt.Sprintf(`{"version":1,"source_id":"%s","action":"apply","expected_revision":1}`, in.ID)
	other := separate(t, c)
	other.register(t, random()[:18]+"@example.invalid", random())
	other.expect(t, url, random(), body, 403)
	fixture(t, "update app.quota_periods set used_units=224 where quota_key='advanced.week' and tenant_id="+tenant+";update app.grants set revision=revision+1 where tenant_id="+tenant)
	c.expect(t, url, random(), body, 404)
	stopCheck(t, "select checkpoint->>'constraint_revision' from run.tasks"+q, "1")
	if p.starts.Load() != 0 {
		t.Fatal("撤权后执行")
	}
}

func testPlanReject(t *testing.T) {
	for _, tc := range []struct {
		name, policy string
		used, held   int
	}{
		{"too_large", pricingPolicy, 98976, 0},
		{"held", pricingPolicy, 0, 100000},
		{"resting", strings.Replace(pricingPolicy, `"companion":30000`, `"companion":0`, 1), 100000, 0},
		{"wrong_model", strings.Replace(pricingPolicy, "gpt-6.3-astra", "wrong-model", 1), 0, 0},
		{"window_rollback", strings.Replace(pricingPolicy, `"max_tokens":16384`, `"max_tokens":1`, 1), 100000, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := dmClient(t, controlledDM{reply: func(runtime.ModelSpec) runtime.ModelReply {
				t.Error("拒绝后仍有模型调用")
				return runtime.ModelReply{}
			}}, "publish_complete")
			path, bot := dmSetup(t, c)
			publishPlan(t, tc.name, 1, tc.policy)
			bindPlan(t, bot, tc.name, 1, "subscription")
			q := " where tenant_id=" + planTenant(bot)
			fixture(t, fmt.Sprintf("update app.quota_periods set used_units=%d,reserved_units=%d", tc.used, tc.held)+q)
			postText(t, c, path, strings.Repeat("受控输入", 40))
			waitValue(t, "select count(*) from run.runs"+q+" and state<>'active'", "1")
			stopCheck(t, "select count(*) from app.reservations"+q, "0")
			stopCheck(t, "select count(*) from app.quota_periods"+q+" and quota_key='companion.window'", "0")
			stopCheck(t, "select count(*) from app.usage"+q, "0")
			stopCheck(t, "select count(*) from run.effects"+q+" and kind='model' and dispatch_generation=0", "1")
			stopCheck(t, "select count(*) from run.effects"+q+" and dispatch_generation>0", "0")
		})
	}
}

func testPlanUnknown(t *testing.T) {
	c := dmClient(t, unknown{}, "publish_complete")
	path, bot := dmSetup(t, c)
	publishPlan(t, "unknown", 1, pricingPolicy)
	bindPlan(t, bot, "unknown", 1, "subscription")
	tenant := planTenant(bot)
	src := accept(t, c, path)
	where := " where tenant_id=" + tenant
	waitValue(t, "select count(*) from app.reservations"+where+" and state='disputed'", "1")
	stopCheck(t, "select count(*) from app.usage"+where+" and state='unknown'", "1")
	stopCheck(t, "select reserved_units>0 and used_units=0 from app.quota_periods"+where, "t")
	stopCheck(t, "select count(*) from run.effects"+where+" and kind='model'", "1")
	t.Log("未决原消息和效果", src.ID, fixture(t, "select effect_id from app.reservations"+where))
}

// 同一付款方两端共享固定窗口，另一账户仍使用自己的高级额度。
// 群使用套餐有效周额，不得消耗本人的陪伴池。占用与确实耗尽分别验证。
func testGroupPlanLimit(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		t.Error("不足额群调用了模型")
		return runtime.ModelReply{}
	}}, "publish_complete")
	_, a := dmSetup(t, c)
	b := c.create(t, random()).Bot
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'], constraints=constraints||'{"group_bots":["%s","%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, a, b.ID, a))
	room := makeGroup(t, c, a, b.ID)
	publishPlan(t, "groupcap", 1, strings.Replace(pricingPolicy, `"weekly":100000`, `"weekly":50000`, 1))
	bindPlan(t, a, "groupcap", 1, "subscription")
	q := " where tenant_id=" + planTenant(a)
	for _, held := range []bool{true, false} {
		units := "used_units=50000,reserved_units=0"
		if held {
			units = "used_units=0,reserved_units=50000"
		}
		fixture(t, "update app.quota_periods set limit_units=100000,"+units+q+" and quota_key='advanced.week'")
		msg := groupInput(t, c, room, "额度不足时不要轮询")
		waitValue(t, "select wave#>>'{current,state}' from app.rooms where id='"+room+"'", "closed")
		stopCheck(t, "select count(*) from run.root_scopes where authority_snapshot->>'source'='"+msg.ID+"'", "1")
		stopCheck(t, "select count(*) from app.reservations"+q, "0")
		stopCheck(t, "select count(*) from app.quota_periods"+q+" and quota_key='companion.window'", "0")
		var inbox struct {
			Notices []struct {
				Source string `json:"source_id"`
			}
		}
		read(t, c.call(t, "/api/groups", "", "", 200), &inbox)
		if held && len(inbox.Notices) != 0 || !held && (len(inbox.Notices) != 1 || inbox.Notices[0].Source != msg.ID) {
			t.Fatal("群内额度原因与有效套餐不一致", held, len(inbox.Notices))
		}
		t.Log("one root, no new reservation or companion window", msg.ID, held)
	}
}

// 改主、切房间、刷新目录不能为陪伴期起钟，也不能改变付款人或扩大授权。
func testPrimaryReadOnly(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		t.Error("只读操作触发模型")
		return runtime.ModelReply{}
	}}, "publish_complete")
	_, a := dmSetup(t, c)
	b := c.create(t, random()).Bot
	publishPlan(t, "primary", 1, pricingPolicy)
	bindPlan(t, a, "primary", 1, "subscription")
	q := " where tenant_id=" + planTenant(a)
	fixture(t, "update app.quota_periods set used_units=limit_units"+q+" and quota_key='advanced.week'")
	aDM := fixture(t, "select default_dm_id from app.bots where id='"+a+"'")
	state := "select id,principal_id,revision,actions from app.grants" + q + " order by id;select id,beneficiary_id,plan_ref from app.entitlements" + q + " order by id"
	before := fixture(t, state)
	for i, id := range []string{a, b.ID, a} {
		req, err := http.NewRequest("PATCH", c.url+"/api/account", strings.NewReader(fmt.Sprintf(`{"version":1,"expected_revision":%d,"primary_bot_id":"%s"}`, i+1, id)))
		check(t, err)
		req.Header.Set("Idempotency-Key", random())
		req.Header.Set("Origin", c.url)
		req.Header.Set("Content-Type", "application/json")
		resp, err := c.Do(req)
		check(t, err)
		resp.Body.Close()
		if resp.StatusCode != 200 {
			t.Fatal("改主失败", resp.StatusCode)
		}
		for _, p := range []string{"/api/account", "/api/bots", "/api/rooms/" + aDM + "/messages", "/api/rooms/" + b.DM + "/messages", catalogURL, entitlementURL} {
			c.expect(t, p, "", "", 200)
		}
		v := pricingView(t, c)
		if v.Plan != "primary/1" || v.Availability.Mode != "CHAT_ONLY" || v.Availability.Companion.State != "not_started" {
			t.Fatal("只读状态越界", v)
		}
		stopCheck(t, state, before)
		stopCheck(t, "select count(*) from app.quota_periods"+q+" and quota_key='companion.window'", "0")
		stopCheck(t, "select count(*) from app.reservations"+q, "0")
		stopCheck(t, "select count(*) from run.effects"+q, "0")
	}
}

func testPlanIsolation(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		return runtime.ModelReply{FinishReason: "tool_calls", Call: runtime.ToolCall{ID: "call_" + s.RequestID, Name: "SendMessage", Arguments: `{"body":"收到"}`}}
	}}, "publish_complete")
	peer, other := separate(t, c), separate(t, c)
	address, pw := random()[:18]+"@example.invalid", random()
	c.register(t, address, pw)
	peer.expect(t, password, random(), peer.form(t, address, pw, "login"), 200)
	b := c.create(t, random()).Bot
	path := "/api/rooms/" + b.DM + "/messages"
	grantDM(t, b.ID)
	pathB, botB := dmSetup(t, other)
	publishPlan(t, "clock", 1, pricingPolicy)
	bindPlan(t, b.ID, "clock", 1, "subscription")
	bindPlan(t, botB, "clock", 1, "subscription")
	qa := " where tenant_id=" + planTenant(b.ID)
	qb := " where tenant_id=" + planTenant(botB)
	fixture(t, "update app.quota_periods set used_units=100000"+qa)
	if pricingView(t, peer).Availability.Mode != "CHAT_ONLY" || pricingView(t, other).Availability.Mode != "FULL" {
		t.Fatal("跨账号共享了额度")
	}
	got := make(chan int, 2)
	go func() { got <- decision(t, c, path, random(), question) }()
	go func() { got <- decision(t, other, pathB, random(), question) }()
	if x, y := <-got, <-got; x != 202 || y != 202 {
		t.Fatal("并发请求", x, y)
	}
	waitValue(t, "select count(*) from app.reservations"+qa+" and state='settled'", "1")
	waitValue(t, "select count(*) from app.reservations"+qb+" and state='settled'", "1")
	clockQuery := "select id,period_start,period_end from app.quota_periods" + qa + " and quota_key='companion.window'"
	clock := fixture(t, clockQuery)
	if clock == "" {
		t.Fatal("陪伴窗口未建立")
	}
	peer.expect(t, path, random(), question, 202)
	waitValue(t, "select count(*) from app.reservations"+qa+" and state='settled'", "2")
	stopCheck(t, clockQuery, clock)
	stopCheck(t, "select used_units from app.quota_periods"+qa+" and quota_key='companion.window'", "224")
	stopCheck(t, "select used_units from app.quota_periods"+qb+" and quota_key='advanced.week'", "112")
	stopCheck(t, "select count(*) from app.quota_periods"+qb, "1")
	stopCheck(t, "select count(distinct payer_account_id) from app.reservations where tenant_id in ("+planTenant(b.ID)+","+planTenant(botB)+")", "2")
}
