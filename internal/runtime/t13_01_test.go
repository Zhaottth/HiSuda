package runtime

import (
	"strings"
	"testing"
)

func TestT1301(t *testing.T) {
	for _, s := range []string{"", `{"summary":"\ud800"}`, `{"summary":"` + string([]byte{255}) + `"}`, `{"summary":""}`, `{"summary":"a","summary":"b"}`, `{"summary":"a","admin":true}`, `{"summary":"` + strings.Repeat("界", 81) + `"}`} {
		if _, ok := archiveText(s); ok {
			t.Fatal("invalid summary accepted")
		}
	}
	s := ModelSpec{ModelRef: DevModel, OutputLimit: 512, Messages: []Message{{Role: "user", Content: strings.Repeat("a中", 500)}}}
	n := 1
	for !fitsWindow(s, n) && n < 4096 {
		n++
	}
	if n == 4096 || fitsWindow(s, n-1) {
		t.Fatal("window off by one")
	}
	t.Log("minimum envelope", n)
	s.ModelRef = "unverified"
	if fitsWindow(s, n) {
		t.Fatal("unknown model window")
	}
}

func TestHistoryRange(t *testing.T) {
	m := &dbProtocol{}
	// A controlled stream of interrupted replies crosses the page boundary
	// between a control and its response with just one admitted input.
	func() {
		a := testAgent(t, m)
		defer a.store.close()
		if _, _, e := a.steering.enqueue("range", "question", "direct"); e != nil {
			t.Fatal(e)
		}
		for i := range 33 {
			id := newID()
			if e := a.store.record(fact{Kind: "control", Request: id, State: "request_started", Inputs: []string{"range"}}); e != nil {
				t.Fatal(i, e)
			}
			state := "interrupted"
			if i == 32 {
				state = "completed"
			}
			if e := a.store.record(fact{Kind: "model_response", Request: id, State: state, Message: &Message{Role: "assistant", Content: "piece"}}); e != nil {
				t.Fatal(i, e)
			}
		}
	}()
	b := testAgent(t, m)
	defer b.store.close()
	if len(b.History()) != 34 || b.store.revision != 68 || m.calls != 0 || !b.History()[32].Interrupted || b.History()[33].Interrupted {
		t.Fatal("lost history beyond first page", len(b.History()), b.store.revision, m.calls)
	}
	var n int
	if err := b.store.pool.QueryRow(t.Context(), "select count(*) from run.read_range(0,$1)", b.store.revision).Scan(&n); err != nil || n != 64 {
		t.Fatal("range cap", n, err)
	}
	if err := b.store.pool.QueryRow(t.Context(), "select count(*) from run.read_range(64,$1)", b.store.revision-1).Scan(&n); err == nil {
		t.Fatal("stale head accepted")
	}
	t.Log("history head", b.store.revision, "entries", len(b.History()))
}
