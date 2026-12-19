package live

import (
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

func TestT1801(t *testing.T) {
	t.Run("timer_and_signed_event", testSchedule)
	t.Run("restart", testScheduleRestart)
	t.Run("overlap_and_disable", testRuleOverlap)
	t.Run("reproduction_boundary", testReproductionBoundary)
}

func testSchedule(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			return runtime.ModelReply{FinishReason: "stop", Text: originalResult}
		}
		return decisionReply(s, `{"task_description":"","actions":[],"reply":"收到规则原文。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	// 通道进程不继承服务、登录、数据库或模型环境。
	health, err := c.Get(c.url + "/health")
	check(t, err)
	health.Body.Close()
	exe, err := os.Executable()
	check(t, err)
	cmd := exec.CommandContext(t.Context(), exe, "-test.run=^TestRuleChannel$")
	cmd.Env = []string{"HISUDA_TEST_SIGNER=1"}
	input, err := cmd.StdinPipe()
	check(t, err)
	output, err := cmd.StdoutPipe()
	check(t, err)
	check(t, cmd.Start())
	enc, dec := json.NewEncoder(input), json.NewDecoder(output)
	t.Cleanup(func() { _ = input.Close(); _ = cmd.Wait() })
	check(t, enc.Encode(health.TLS.PeerCertificates[0].Raw))
	var pub []byte
	check(t, dec.Decode(&pub))
	t.Logf("签名事件来源 PID %d，接收端 PID %d", cmd.Process.Pid, os.Getpid())
	fixture(t, `update app.grants set actions=actions||array['automation.run'],constraints=constraints||'{"sources":{"catalog":"`+hex.EncodeToString(pub)+`"},"proactive":"auto","automation_budget":200000}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
	def := fmt.Sprintf(`{"version":1,"bot":"%s","input":"%s","timezone":"Asia/Taipei","schedule":"@every 60s","sources":["catalog"],"start":%d,"end":%d,"budget":100000,"count":2,"misfire":"coalesce","overlap":"queue","mode":"auto"}`, bot, src.ID, time.Now().Unix()+2, time.Now().Unix()+240)
	type receipt struct {
		ID       string
		Revision int
	}
	var first, again receipt
	k := random()
	read(t, c.call(t, "/api/automations", k, def, 201), &first)
	read(t, c.call(t, "/api/automations", k, def, 201), &again)
	if first != again || first.Revision != 1 || first.ID == "" {
		t.Fatal("定义重放", first, again)
	}
	c.expect(t, "/api/automations", k, strings.Replace(def, "coalesce", "skip", 1), 409)
	c.expect(t, "/api/automations", random(), strings.Replace(def, "catalog", "forged", 1), 403)
	c.expect(t, "/api/automations", random(), strings.Replace(def, "Asia/Taipei", "Bogus", 1), 422)
	c.expect(t, "/api/automations", random(), strings.Replace(def, "100000", "100001", 1), 403)
	for _, bad := range []string{
		strings.Replace(def, `["catalog"]`, `[["catalog"]]`, 1),
		strings.Replace(def, `["catalog"]`, `["a","b","c","d","e","f","g","h","i"]`, 1),
		strings.Replace(def, `"auto"`, `"reproduction"`, 1),
		strings.Replace(def, `"auto"`, `"off","mode":"auto"`, 1),
	} {
		c.expect(t, "/api/automations", random(), bad, 422)
	}
	c.CloseIdleConnections()
	q := " from app.occurrences where automation_id='" + first.ID + "'"
	waitValue(t, "select count(*)"+q+" and status='accepted' and source='clock'", "1")
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "1")
	event := fmt.Sprintf(`{"rule":"%s","revision":1,"source":"catalog","id":"news-01","timestamp":%d}`, first.ID, time.Now().Unix())
	send := func(body string, valid bool, want int) {
		t.Helper()
		check(t, enc.Encode(channelRequest{body, valid}))
		var code int
		check(t, dec.Decode(&code))
		if code != want {
			t.Fatal("签名事件", code, "want", want)
		}
	}
	send(event, false, 403)
	send(strings.Replace(event, `"timestamp":`, `"timestamp":0,"x":`, 1), true, 422)
	send(event, true, 202)
	send(event, true, 202)
	send(event+" ", true, 409)
	send(strings.Replace(event, `"revision":1`, `"revision":2`, 1), true, 409)
	send(strings.Replace(event, "news-01", "news-02", 1), true, 409)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"' and body='"+originalResult+"'", "2")
	stopCheck(t, "select count(distinct root_id)"+q+" and status='accepted'", "2")
	stopCheck(t, "select count(*) from run.runs where root_id in(select root_id"+q+") and mode='work' and state='succeeded'", "2")
	t.Log("rule", first.ID, fixture(t, "select source,event_id,root_id"+q+" order by source"))
}

func testScheduleRestart(t *testing.T) {
	var off, observe, skip, missed, expired, revoked string
	var bot string
	m := controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			t.Error("观察或过期规则不得执行")
		}
		return decisionReply(s, `{"task_description":"","actions":[],"reply":"收到。"}`)
	}}
	if !t.Run("definitions", func(t *testing.T) {
		c := dmClient(t, m, "publish_complete")
		var path string
		path, bot = dmSetup(t, c)
		grantWorker(t, bot, 1)
		fixture(t, `update app.grants set actions=actions||array['automation.run'],constraints=constraints||'{"proactive":"auto","automation_budget":500000}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
		src := postText(t, c, path, workerGoal)
		waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
		start := time.Now().Unix() + 60
		def := func(mode, why string) string {
			var x struct{ ID string }
			body := fmt.Sprintf(`{"version":1,"bot":"%s","input":"%s","timezone":"UTC","schedule":"@every 60s","sources":[],"start":%d,"end":%d,"budget":10000,"count":4,"misfire":"%s","overlap":"skip","mode":"%s"}`, bot, src.ID, start, start+180, why, mode)
			read(t, c.call(t, "/api/automations", random(), body, 201), &x)
			return x.ID
		}
		off = def("off", "coalesce")
		observe = def("observe", "coalesce")
		skip = def("auto", "skip")
		missed = def("observe", "catch_up")
		expired = def("auto", "coalesce")
		revoked = def("auto", "coalesce")
	}) {
		return
	}
	// 停服后仅回拨本次专库的规则时钟。三次服务连接都使用独立的测试池。
	fixture(t, `update app.automations set starts_at=now()-interval '10 minutes',next_due_at=now()-interval '140 seconds' where bot_id='`+bot+`';
 update app.automations set expires_at=now()-interval '1 second' where id='`+expired+`';
 update app.automations set grant_revision=grant_revision+1 where id='`+revoked+`'`)
	if !t.Run("boot", func(t *testing.T) {
		dmClient(t, m, "publish_complete")
		for id, want := range map[string]string{skip: "missed", observe: "observed", expired: "expired", revoked: "revoked"} {
			waitValue(t, "select status from app.occurrences where automation_id='"+id+"'", want)
		}
		waitValue(t, "select count(*) from app.occurrences where automation_id='"+missed+"' and status='observed'", "3")
		stopCheck(t, "select count(*) from app.occurrences where automation_id='"+off+"'", "0")
	}) {
		return
	}
	dmClient(t, m, "publish_complete")
	time.Sleep(600 * time.Millisecond)
	stopCheck(t, "select count(*) from app.occurrences o join app.automations a on a.id=o.automation_id where a.bot_id='"+bot+"'", "7")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
}

func testRuleOverlap(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			t.Error("冻结时不得首启")
		}
		return decisionReply(s, `{"task_description":"","actions":[],"reply":"已收到。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	fixture(t, `update run.worker_gate set slots=0;
 update app.grants set actions=actions||array['automation.run'],constraints=constraints||'{"proactive":"auto","automation_budget":800000}',revision=revision+1 where constraints->>'bot'='`+bot+"'")
	defer fixture(t, "update run.worker_gate set slots=256")
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
	for _, mode := range []string{"skip", "queue", "replace"} {
		var rule struct{ ID string }
		body := fmt.Sprintf(`{"version":1,"bot":"%s","input":"%s","timezone":"UTC","schedule":"@every 60s","sources":[],"start":%d,"end":%d,"budget":100000,"count":2,"misfire":"catch_up","overlap":"%s","mode":"auto"}`, bot, src.ID, time.Now().Unix()-75, time.Now().Unix()+240, mode)
		read(t, c.call(t, "/api/automations", random(), body, 201), &rule)
		q := " from app.occurrences where automation_id='" + rule.ID + "'"
		waitValue(t, "select count(*)"+q, "2")
		where := " from run.tasks where root_id in(select root_id" + q + ")"
		ready := "1"
		if mode == "queue" {
			ready = "2"
		}
		stopCheck(t, "select count(*)"+where+" and state='ready'", ready)
		if mode == "skip" {
			stopCheck(t, "select count(*)"+q+" and status='overlap'", "1")
		}
		if mode == "replace" {
			stopCheck(t, "select count(*)"+where+" and state='cancelled'", "1")
		}
		key := random()
		url := "/api/automations/" + rule.ID + "/disable"
		c.expect(t, url, key, `{"version":1,"revision":4}`, 409)
		for range 2 {
			var stop struct {
				Revision, Outstanding int
				State                 string
			}
			read(t, c.call(t, url, key, `{"version":1,"revision":1}`, 200), &stop)
			if stop.State != "disabled" || stop.Revision != 2 || stop.Outstanding != 0 {
				t.Fatal(stop)
			}
		}
		stopCheck(t, "select count(*)"+where+" and (state<>'cancelled' or kind='child')", "0")
		stopCheck(t, "select count(*) from run.events where root_id in(select root_id"+q+") and state in('ready','claimed')", "0")
	}
}

type channelRequest struct {
	Body  string
	Valid bool
}

// 独立的 HTTPS 来源只接收本次测试的临时公证书。签名材料留在本进程。
func TestRuleChannel(t *testing.T) {
	if os.Getenv("HISUDA_TEST_SIGNER") != "1" {
		return
	}
	dec := json.NewDecoder(os.Stdin)
	enc := json.NewEncoder(os.Stdout)
	pub, sign, err := ed25519.GenerateKey(nil)
	check(t, err)
	var raw []byte
	check(t, dec.Decode(&raw))
	leaf, err := x509.ParseCertificate(raw)
	check(t, err)
	ca := x509.NewCertPool()
	ca.AddCert(leaf)
	channel := http.Client{Timeout: 4 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: ca, MinVersion: tls.VersionTLS13}}}
	defer channel.CloseIdleConnections()
	check(t, enc.Encode(pub))
	for {
		var event channelRequest
		if err := dec.Decode(&event); err == io.EOF {
			return
		} else {
			check(t, err)
		}
		sig := ed25519.Sign(sign, []byte(event.Body))
		if !event.Valid {
			sig[0] ^= 1
		}
		req, err := http.NewRequest("POST", "https://localhost:8000/api/webhooks/automation", strings.NewReader(event.Body))
		check(t, err)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Signature", hex.EncodeToString(sig))
		res, err := channel.Do(req)
		check(t, err)
		res.Body.Close()
		check(t, enc.Encode(res.StatusCode))
	}
}

func testReproductionBoundary(t *testing.T) {
	c := dmClient(t, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
		if s.Purpose == "work" {
			t.Error("没有隔离环境却已执行")
		}
		return decisionReply(s, `{"task_description":"","actions":[],"reply":"已收到。"}`)
	}}, "publish_complete")
	path, bot := dmSetup(t, c)
	grantWorker(t, bot, 1)
	ref := fixture(t, "select uuidv7()")
	fixture(t, `update app.grants set actions=actions||array['automation.run','automation.reproduce'],
 constraints=constraints||jsonb_build_object('proactive','off','reproduction',jsonb_build_object(
 'id','`+ref+`','target','fixture/3','input_hash',constraints->'work_hash','input_version',1,'cooldown',60,
 'isolation','copy','evidence','mismatch-v1','attempts',1,'budget',10000)),
 revision=revision+1 where constraints->>'bot'='`+bot+"'")
	src := postText(t, c, path, workerGoal)
	waitValue(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
	body := fmt.Sprintf(`{"version":1,"bot":"%s","input":"%s","timezone":"UTC","schedule":"@every 60s","sources":[],"start":%d,"end":%d,"budget":10000,"count":1,"misfire":"coalesce","overlap":"skip","mode":"reproduction","reproduction":"%s"}`, bot, src.ID, time.Now().Unix()-2, time.Now().Unix()+120, ref)
	c.expect(t, "/api/automations", random(), strings.Replace(body, ref, bot, 1), 403)
	var rule struct{ ID string }
	read(t, c.call(t, "/api/automations", random(), body, 201), &rule)
	c.expect(t, "/api/automations", random(), body, 403)
	waitValue(t, "select status from app.occurrences where automation_id='"+rule.ID+"'", "isolation_unavailable")
	stopCheck(t, "select count(*) from run.tasks where owner_bot_id='"+bot+"'", "0")
	stopCheck(t, "select count(*) from app.messages where reply_to_id='"+src.ID+"'", "1")
}
