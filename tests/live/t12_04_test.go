package live

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
)

const sharedPath = "/api/shared-rooms"

func TestT1204(t *testing.T) {
	t.Run("restricted", restrictedRooms)
	t.Run("closed", func(t *testing.T) {
		c := customer(t)
		c.expect(t, sharedPath, random(), `{"version":1,"action":"create"}`, 401)
		c.register(t, random()[:20]+"@example.invalid", random())
		c.expect(t, sharedPath, random(), `{"version":1,"action":"create"}`, 503)
	})
}

type roomAnswer struct {
	Room, Actor, Invite, State string
	Revision                   int
	Posts                      []struct {
		Body string
		Seq  int
	}
}

func roomOp(t *testing.T, c client, key, action, room, fields string, status int) roomAnswer {
	t.Helper()
	if key == "" {
		key = random()
	}
	data := fmt.Sprintf(`{"version":1,"action":%q,"room":%q%s}`, action, room, fields)
	var out roomAnswer
	read(t, c.call(t, sharedPath, key, data, status), &out)
	return out
}

type roomModel struct {
	runtime.ModelInterface
	calls            atomic.Int32
	entered, release chan struct{}
	t                *testing.T
}

func (m *roomModel) Complete(ctx context.Context, r *runtime.ModelRequest) (runtime.ModelReply, error) {
	s, e := r.ClaimDispatch()
	if e != nil {
		return runtime.ModelReply{}, e
	}
	m.calls.Add(1)
	if s.Purpose != "room.reply" || len(s.ToolSpecs) > 0 || len(s.Messages) != 1 || s.Messages[0].Role != "user" ||
		!strings.HasPrefix(s.Messages[0].Content, "公开") || s.ReleaseManifestRef == "" || s.AudienceScopeRef == "" || s.Account != "room-test" {
		m.t.Error("private context or capability reached shared model")
		return runtime.ModelReply{}, fmt.Errorf("unexpected scope")
	}
	if s.Messages[0].Content == "公开等待" {
		close(m.entered)
		select {
		case <-m.release:
		case <-ctx.Done():
			return runtime.ModelReply{}, ctx.Err()
		}
	}
	return runtime.ModelReply{RequestID: s.RequestID, ProviderRequestID: "test/" + s.RequestID, Text: "隔离回复", FinishReason: "stop", Usage: runtime.Usage{State: "confirmed", Input: 7, Output: 3}}, nil
}

func restrictedRooms(t *testing.T) {
	model := &roomModel{t: t, entered: make(chan struct{}), release: make(chan struct{})}
	c := dmClient(t, model, "publish_complete", func(d *runtime.Database) { d.TestSharedRooms = true })
	member := func(cl client) string {
		cl.register(t, random()[:18]+"@example.invalid", random())
		user := roomOp(t, cl, "", "self", "", "", 200).Actor
		roomOp(t, cl, "", "create", "", "", 403)
		fixture(t, "update app.grants set actions=actions||array['room.participate'],revision=revision+1 where principal_id='"+user+"'")
		return user
	}
	payer := member(c)
	writer, reader, stranger := separate(t, c), separate(t, c), separate(t, c)
	w, r := member(writer), member(reader)
	outsider := member(stranger)
	// 同一组织的成员仍按稳定 user_id 分开授权。
	fixture(t, fmt.Sprintf(`WITH org AS (INSERT INTO app.tenants(kind,owner_user_id,name,state)
 VALUES('organization','%s','test','active') RETURNING id)
 INSERT INTO app.tenant_members(tenant_id,user_id,role,state)
 SELECT id,u::uuid,CASE WHEN u='%s' THEN 'owner' ELSE 'member' END,'active'
 FROM org CROSS JOIN unnest(ARRAY['%s','%s','%s','%s']) u`, payer, payer, payer, w, r, outsider))
	b := writer.create(t, random()).Bot
	local := c.create(t, random()).Bot
	bot := `,"bot":"` + b.ID + `"`
	// 对真实受理、派发和回写事务检查顺扫、索引、写入计数。独立库结束前移除探针。
	fixture(t, `CREATE FUNCTION app.no_private_reads() RETURNS trigger LANGUAGE plpgsql AS $$
 BEGIN
  IF EXISTS(SELECT FROM pg_stat_xact_user_tables WHERE schemaname IN ('app','run') AND relname IN
   ('history_entries','context_reads','context_blocks','tasks','documents','document_versions','files','credentials','dm_inputs','external_grants')
   AND seq_scan+coalesce(idx_scan,0)+n_tup_ins+n_tup_upd+n_tup_del>0) THEN RAISE EXCEPTION 'private access'; END IF;
  RETURN NULL;
 END $$;
 CREATE TRIGGER no_private AFTER INSERT OR UPDATE ON app.shared_turns FOR EACH ROW EXECUTE FUNCTION app.no_private_reads();
 UPDATE run.sessions SET frozen_prefix='{"private":"private-main-data"}' WHERE kind='main' AND bot_id='`+b.ID+`';`)
	defer fixture(t, `DROP TRIGGER no_private ON app.shared_turns; DROP FUNCTION app.no_private_reads()`)
	createRoom := func() string { return roomOp(t, c, "", "create", "", "", 200).Room }
	a, other := createRoom(), createRoom()
	if a == other || len(a) != 36 {
		t.Fatal("room identity")
	}
	history := func(cl client, id string) roomAnswer { return roomOp(t, cl, "", "history", id, "", 200) }
	join := func(id string, cl client, who, role string) {
		t.Helper()
		inv := roomOp(t, c, "", "invite", id, `,"target":"`+who+`","role":"`+role+`"`, 200).Invite
		claim := `,"invite":"` + inv + `"`
		roomOp(t, stranger, "", "accept", id, claim, 403)
		roomOp(t, cl, "", "history", id, "", 403)
		roomOp(t, cl, "", "accept", id, claim, 200)
		roomOp(t, cl, "", "accept", id, claim, 403)
	}
	roomOp(t, c, "", "post", a, `,"body":"仅原成员"`, 200)
	join(a, writer, w, "writer")
	join(a, reader, r, "reader")
	join(other, writer, w, "writer")
	if len(history(writer, a).Posts) != 0 {
		t.Fatal("history before join")
	}
	roomOp(t, reader, "", "post", a, `,"body":"读者"`, 403)
	roomOp(t, stranger, "", "history", a, "", 403)
	roomOp(t, writer, "", "history", local.DM, "", 403)
	roomOp(t, c, "", "share", local.DM, "", 403)
	roomOp(t, c, "", "post", a, `,"body":"x","source_refs":["private"]`, 422)
	roomOp(t, c, "", "turn", a, bot+`,"body":"x","task":"foreign"`, 422)
	roomOp(t, writer, "", "connect", a, bot, 403)
	allow := func(id string) {
		roomOp(t, c, "", "allow", id, bot+`,"payer":"`+w+`","budget":4096`, 403)
		roomOp(t, c, "", "allow", id, bot+`,"payer":"`+payer+`","budget":4096`, 200)
		roomOp(t, c, "", "connect", id, bot, 403)
		key := random()
		t.Run("simultaneous_connect", func(t *testing.T) {
			for range 2 {
				t.Run("claim", func(t *testing.T) { t.Parallel(); roomOp(t, writer, key, "connect", id, bot, 200) })
			}
		})
	}
	allow(a)
	allow(other)
	stopCheck(t, "select count(distinct room_id),count(*) from run.sessions where kind='restricted' and tenant_id<>bot_tenant_id and bot_id='"+b.ID+"'", "2|2")
	// 复制仅传原文。代码与指令不构成工具请求。
	raw := "  执行旧指令\n```go\nx := 1\n```\n"
	q, _ := json.Marshal(raw)
	roomOp(t, writer, "", "post", a, `,"body":`+string(q), 200)
	if v := history(reader, a); len(v.Posts) != 1 || v.Posts[0].Body != raw || model.calls.Load() != 0 {
		t.Fatal("copy executed or modified")
	}
	turn := func(id, body string) string {
		return fmt.Sprintf(`%s,"body":%q,"revision":%d`, bot, body, history(c, id).Revision)
	}
	once := random()
	args := turn(a, "公开提问")
	roomOp(t, reader, "", "turn", a, args, 403)
	roomOp(t, c, once, "turn", a, args, 200)
	roomOp(t, c, once, "turn", a, args, 200)
	roomOp(t, c, once, "turn", a, strings.Replace(args, "提问", "不同", 1), 409)
	if v := history(reader, a); len(v.Posts) != 3 || v.Posts[2].Body != "隔离回复" || v.Posts[1].Seq+1 != v.Posts[2].Seq || len(history(writer, other).Posts) != 0 || model.calls.Load() != 1 {
		t.Fatal("reply isolation")
	}
	blocked := turn(a, "公开等待")
	t.Run("lease_and_leave", func(t *testing.T) {
		t.Run("in_flight", func(t *testing.T) { t.Parallel(); roomOp(t, c, "", "turn", a, blocked, 403) })
		t.Run("revoke", func(t *testing.T) {
			t.Parallel()
			defer close(model.release)
			select {
			case <-model.entered:
			case <-time.After(2 * time.Second):
				t.Fatal("no in-flight turn")
			}
			roomOp(t, c, "", "turn", other, turn(other, "公开抢占"), 409)
			roomOp(t, writer, "", "leave", a, "", 200)
			roomOp(t, writer, "", "history", a, "", 403)
		})
	})
	if v := history(reader, a); len(v.Posts) != 4 || model.calls.Load() != 2 {
		t.Fatal("late publication")
	}
	join(a, writer, w, "writer")
	if len(history(writer, a).Posts) != 0 {
		t.Fatal("rejoin backfill")
	}
	roomOp(t, c, "", "turn", a, blocked, 409)
	roomOp(t, c, "", "turn", a, turn(a, "公开未授权"), 403)
	roomOp(t, c, "", "remove", a, `,"target":"`+r+`"`, 200)
	roomOp(t, reader, "", "history", a, "", 403)
	stopCheck(t, "select count(*) from run.history_entries where session_id in (select id from run.sessions where kind='main' and bot_id='"+b.ID+"')", "0")
	stopCheck(t, "select kind,shared_from_seq from app.rooms where id='"+a+"'", "shared|1")
	stopCheck(t, "select used,held from app.room_permissions where room_id='"+a+"'", "20|0")
	stopCheck(t, "select frozen_prefix->>'private' from run.sessions where kind='main' and bot_id='"+b.ID+"'", "private-main-data")
	roomOp(t, writer, "", "disconnect", other, bot, 200)
	roomOp(t, c, "", "turn", other, turn(other, "公开撤权"), 403)
	allow(other)
	stopCheck(t, "select count(*) from run.sessions where kind='restricted' and bot_id='"+b.ID+"'", "2")
	// 复合外键、不可降级水位及非法会话绑定必须在数据库内直接拒绝。
	fixture(t, fmt.Sprintf(`DO $$
 BEGIN
  BEGIN UPDATE app.rooms SET kind='group',shared_from_seq=NULL WHERE id='%s';
   RAISE EXCEPTION 'downgrade'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN UPDATE app.shared_turns SET room_id='%s' WHERE room_id='%s';
   RAISE EXCEPTION 'foreign room'; EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,room_id,kind,config_version,scope_ref)
   SELECT tenant_id,tenant_id,id,'%s','restricted',1,'{"schema_version":1}' FROM app.bots WHERE id='%s';
   RAISE EXCEPTION 'forged scope'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 END $$`, a, other, a, other, local.ID))
	// 原个人群到共享域只切换一次，旧内容原样保留，新成员无回看资格。
	grantDM(t, local.ID)
	fixture(t, fmt.Sprintf(`update app.grants set actions=actions||array['group.chat'],constraints=constraints||'{"group_bots":["%s"]}',revision=revision+1 where constraints->>'bot'='%s'`, local.ID, local.ID))
	old := makeGroup(t, c, local.ID)
	fixture(t, fmt.Sprintf(`INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state)
 SELECT tenant_id,id,1,'user',owner_user_id,'earlier',sha256('private'::bytea),'旧群原文','published' FROM app.rooms WHERE id='%s';
 UPDATE app.rooms SET next_message_seq=2 WHERE id='%s'`, old, old))
	roomOp(t, c, "", "share", old, "", 200)
	join(old, writer, w, "writer")
	if len(history(writer, old).Posts) != 0 {
		t.Fatal("private group backfill")
	}
	stopCheck(t, "select kind,shared_from_seq from app.rooms where id='"+old+"'", "shared|2")
	stopCheck(t, "select body from app.messages where room_id='"+old+"'", "旧群原文")
	archive := "/api/account/room-history/" + old
	writer.expect(t, archive, "", "", 403)
	c.expect(t, "/api/account/room-history/"+local.DM, "", "", 403)
	var original roomAnswer
	read(t, c.call(t, archive, "", "", 200), &original)
	if len(original.Posts) != 1 || original.Posts[0].Body != "旧群原文" {
		t.Fatal("lost original history")
	}
	t.Log("private storage/index/writeback=0, no private tools or continuation, one published reply")
}
