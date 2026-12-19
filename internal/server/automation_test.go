package server

import (
	"testing"
	"time"
)

func TestT1801(t *testing.T) {
	t.Run("DST", func(t *testing.T) {
		s, err := parseSchedule("America/New_York", "30 1 * * *", "alpha")
		if err != nil {
			t.Fatal(err)
		}
		one := s.next(time.Date(2026, 11, 1, 5, 0, 0, 0, time.UTC))
		two := s.next(one)
		if !one.Equal(time.Date(2026, 11, 1, 5, 30, 0, 0, time.UTC).Add(s.offset)) || two.Sub(one) != time.Hour {
			t.Fatal("回拨", one, two)
		}
		s.hour = 2
		gap := s.next(time.Date(2026, 3, 8, 5, 0, 0, 0, time.UTC))
		if !gap.Equal(time.Date(2026, 3, 9, 6, 30, 0, 0, time.UTC).Add(s.offset)) {
			t.Fatal("春季缺口", gap)
		}
		t.Log("重复与缺失", one, two, gap)
	})
	t.Run("catch_up_boundary", func(t *testing.T) {
		start := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
		for _, expr := range []string{"@every 60s", "30 1 * * *"} {
			s, err := parseSchedule("America/New_York", expr, "alpha")
			if err != nil {
				t.Fatal(err)
			}
			due := s.next(start)
			last := s.next(s.next(s.next(due)))
			for _, skew := range []time.Duration{-time.Microsecond, 0, time.Microsecond} {
				now := last.Add(skew)
				var kept []time.Time
				for at := due; !at.After(now); {
					next, skip := s.advance(at, now, "catch_up")
					if !next.After(at) {
						t.Fatal("时间未前进")
					}
					if !skip {
						kept = append(kept, at)
					}
					at = next
				}
				if len(kept) != 3 || (skew < 0) != kept[0].Equal(due) {
					t.Errorf("%s 偏移 %v，保留 %v", expr, skew, kept)
				}
			}
		}
	})
	t.Run("stagger", func(t *testing.T) {
		start := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
		var offsets [3]time.Duration
		for i, bot := range []string{"alpha", "beta", "alpha"} {
			s, err := parseSchedule("Asia/Taipei", "@every 60s", bot)
			if err != nil {
				t.Fatal(err)
			}
			offsets[i] = s.offset
			first := start.Add(s.offset)
			if s.next(s.next(first)) != first.Add(2*time.Minute) {
				t.Fatal("跨周期漂移")
			}
		}
		if offsets[0] == offsets[1] || offsets[0] != offsets[2] {
			t.Fatal("错峰不稳定", offsets)
		}
		for _, bad := range []string{"@every 0s", "* * * * *", "61 4 * * *", "5 25 * * *"} {
			if _, err := parseSchedule("UTC", bad, "alpha"); err == nil {
				t.Fatal("未拒绝", bad)
			}
		}
	})
}
