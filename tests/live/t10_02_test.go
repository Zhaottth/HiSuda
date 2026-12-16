package live

import (
	"fmt"
	"github.com/Zhaottth/HiSuda/internal/runtime"
	"os"
	"strings"
	"testing"
	"time"
)

func TestT1002(t *testing.T) {
	if os.Getenv("HISUDA_TEST_DIR") == "" {
		t.Skip("requires tests/pg.sh")
	}
	for _, mode := range []string{"current", "revoked", "stale_source", "before_delivery", "after_delivery"} {
		t.Run(mode, func(t *testing.T) {
			p := &computation{delayed: true, release: make(chan struct{})}
			const amendment = "请改用英文大写数字，并告诉我进度"
			const other = "今天的无关话题"
			const proposed = "是否可以改成法文？先不要改"
			resumed := make(chan runtime.ModelSpec, 1)
			allow := make(chan struct{})
			c, path, bot := setupWork(t, p, controlledDM{reply: func(s runtime.ModelSpec) runtime.ModelReply {
				r := workReply(s)
				if s.OutputMode == "task_act" {
					return r
				}
				switch s.Messages[0].Content {
				case amendment:
					r.Call.Arguments = `{"amend":true,"body":"已记录英文要求"}`
				case proposed, other:
					if len(s.Messages) > 1 {
						r.Call.Arguments = `{"body":"已收到","amend":false}`
					}
				default:
					resumed <- s
					if mode == "before_delivery" {
						select {
						case <-allow:
						case <-t.Context().Done():
						}
					}
					if len(s.Messages) == 2 && strings.Contains(s.Messages[1].Content, amendment) {
						r.Call.Arguments = `{"body":"FOUR HUNDRED TWENTY FIVE"}`
					}
				}
				return r
			}})
			m := postText(t, c, path, workQuestion)
			id := "owner_bot_id='" + bot + "'"
			waitValue(t, "select state from run.tasks where "+id, "waiting")
			original := fixture(t, "select args_hash from run.effects f join run.tasks t on t.id=f.task_id where "+id+" and f.kind='model'")
			send := func(text string) accepted {
				x := postText(t, c, path, text)
				waitValue(t, "select count(*) from app.messages where reply_to_id='"+x.ID+"' and sender_kind='bot'", "1")
				return x
			}
			task := "(select id from run.tasks where " + id + ")"
			if mode == "current" || mode == "stale_source" {
				send(other)
				send(proposed)
				waitValue(t, "select checkpoint->>'constraint_revision' from run.tasks where "+id, "1")
				x := send(amendment)
				waitValue(t, "select checkpoint->>'constraint_revision' from run.tasks where "+id, "2")
				send(other)
				if fixture(t, "select count(*) from run.events where task_id="+task+" and kind='requirements_changed'") != "1" {
					t.Fatal("lost mixed requirement")
				}
				if mode == "stale_source" {
					fixture(t, "update app.messages set message_revision=message_revision+1 where id='"+x.ID+"'")
				}
			}
			if mode == "revoked" {
				fixture(t, "update app.grants set revoked_at=clock_timestamp() where constraints->>'bot'='"+bot+"'")
			}
			close(p.release)
			if mode == "stale_source" || mode == "revoked" {
				want := "failed"
				if mode == "revoked" {
					want = "cancelled"
				}
				waitValue(t, "select state from run.tasks where "+id, want)
				if len(resumed) != 0 {
					t.Fatal("used unauthorized context")
				}
			} else {
				var s runtime.ModelSpec
				select {
				case s = <-resumed:
				case <-time.After(4 * time.Second):
					t.Fatal("no reentry", fixture(t, "select state from run.tasks where "+id))
				}
				if len(s.Messages) != 2 || s.InputIDs[0] != m.ID || strings.Contains(s.Messages[1].Content, other) || strings.Contains(s.Messages[1].Content, proposed) {
					t.Fatal("projection leaked unrelated input")
				}
				if mode == "before_delivery" {
					postText(t, c, path, amendment)
					close(allow)
					waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"' and body='FOUR HUNDRED TWENTY FIVE'", "1")
					waitValue(t, "select state from run.tasks where "+id, "succeeded")
					waitValue(t, "select count(*) from run.effects where task_id="+task+" and executor='product' and state='failed'", "1")
				} else {
					waitValue(t, "select state from run.tasks where "+id, "succeeded")
					expected := "425"
					if mode == "current" {
						expected = "FOUR HUNDRED TWENTY FIVE"
						if !strings.Contains(s.Messages[1].Content, `"constraint_revision": 2`) || !strings.Contains(s.Messages[1].Content, `"basis": 1`) {
							t.Fatal("wrong basis")
						}
					}
					if mode == "after_delivery" {
						postText(t, c, path, other)
					}
					waitValue(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"' and body='"+expected+"'", "1")
				}
			}
			if mode != "current" && mode != "after_delivery" && fixture(t, "select count(*) from app.messages where reply_to_id='"+m.ID+"' and body='425'") != "0" {
				t.Fatal("stale release")
			}
			if p.starts.Load() != 1 || fixture(t, "select count(*) from run.effects where task_id="+task+" and args_hash='"+original+"' and args_hash=encode(sha256(convert_to(args_ref::text,'UTF8')),'hex')") != "1" {
				t.Fatal("repeated or changed attempt")
			}
			q := fmt.Sprintf(`select count(*) filter(where entry_kind='user_input'),count(*) filter(where entry_kind='tool_call')-count(*) filter(where entry_kind='tool_result') from run.history_entries where root_id=(select root_id from run.tasks where %s)`, id)
			waitValue(t, q, "1|0")
		})
	}
}
