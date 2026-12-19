package desktop

import (
	"strings"
	"testing"
)

func TestBatchScope(t *testing.T) {
	controls := []Control{{ID: 1, Role: "checkbox", X: 120, Y: 220}, {ID: 2, Role: "checkbox", X: 160, Y: 220}, {ID: 3, Role: "submit", X: 400, Y: 220}}
	for _, x := range []struct {
		calls string
		ok    bool
	}{
		{`{"kind":"click","target":1},{"kind":"click","target":2}`, true},
		{`{"kind":"click","target":1},{"kind":"click","target":3}`, false},
		{`{"kind":"click","target":1},{"kind":"click","target":1}`, false},
		{`{"kind":"key","target":1,"value":"Enter"}`, false},
		{`{"kind":"type","target":1,"value":"otp"}`, false},
		{`{"kind":"click","target":2,"x":10}`, false},
		{`{"kind":"click","target":2,"target":1}`, false},
		{strings.Repeat(`{"kind":"click","target":1},`, 8) + `{"kind":"click","target":2}`, false},
		{"", false},
	} {
		b, e := ValidateActionBatch(`{"frame_id":"snap","actions":[`+x.calls+`]}`, "snap", "fast", controls)
		if (e == nil) != x.ok || e != nil && len(b.Actions) != 0 {
			t.Fatal(x, e)
		}
	}
	for _, speed := range []string{"demo", "balanced", "fast", "turbo"} {
		_, e := ValidateActionBatch(`{"frame_id":"old","actions":[{"kind":"click","target":1}]}`, "snap", speed, controls)
		if e == nil {
			t.Fatal("stale")
		}
	}
}

func TestBatchEvidence(t *testing.T) {
	for name, pace := range map[string][2]int64{"demo": {400, 4000}, "balanced": {160, 1600}, "fast": {60, 600}} {
		gap, max := Pace(name)
		if gap != pace[0] || max != pace[1] {
			t.Fatal("pace", name)
		}
		b := Batch{Speed: name, Actions: []Action{{Target: 1, Kind: "click"}, {Target: 2, Kind: "click"}}}
		r := Report{Released: true, Ack: 4, Items: []Item{{Target: 1, Status: "confirmed", Down: 1, Up: 2, Verified: 5}, {Target: 2, Status: "aborted"}}}
		if !r.Valid(b, 4) || r.Valid(b, 5) {
			t.Fatal("interrupted")
		}
		r.Items[1].Down = 9
		if r.Valid(b, 4) {
			t.Fatal("aborted input")
		}
		r.Items[1] = Item{Target: 2, Status: "confirmed", Down: gap * 1e6, Up: gap*1e6 + 2, Verified: gap*1e6 + 3}
		if r.Valid(b, 4) {
			t.Fatal("early")
		}
		r.Items[1].Down++
		if !r.Valid(b, 4) {
			t.Fatal("valid")
		}
		r.Items[1].Verified = 2 + max*1e6
		if r.Valid(b, 4) {
			t.Fatal("late")
		}
		r.Items[1].Status = "unverified"
		r.Items[1].Down = 0
		if r.Valid(b, 4) {
			t.Fatal("missing press")
		}
	}
}
