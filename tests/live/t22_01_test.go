package live

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Zhaottth/HiSuda/internal/runtime"
	"github.com/Zhaottth/HiSuda/internal/server"
)

func TestT2201(t *testing.T) {
	now := time.Now().UTC()
	t.Run("worker_only", func(t *testing.T) {
		for _, kind := range []string{"search", "page", "route", "travel", "market", "price"} {
			if _, ok := runtime.WorkSpec("chat", kind); ok {
				t.Fatal("chat tool")
			}
			s, ok := runtime.WorkSpec("work", kind)
			if !ok || s.Executor != "product" || s.SchemaDigest == "" {
				t.Fatal(kind)
			}
		}
		if _, ok := runtime.WorkSpec("work", "buy"); ok {
			t.Fatal("transaction")
		}
		for _, s := range []string{"http://go.dev/", "https://127.0.0.1/", "https://[::1]/", "https://go.dev@localhost/", "https://go.dev.evil.test/", "https://go.dev/?key=secret", "https://go.dev:8080/"} {
			if server.PublicSource("page", s) {
				t.Fatal("accepted invalid source")
			}
		}
	})
	t.Run("five_sessions", func(t *testing.T) {
		dates := []string{"2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10", "2026-12-11"}
		feed := server.Market{Index: "sample", AsOf: time.Date(2026, 12, 11, 8, 0, 0, 0, time.UTC), DelayMinutes: 15}
		for i, d := range dates {
			feed.Closes = append(feed.Closes, server.Close{Day: d, Points: 10000 + int64(i)*100})
		}
		if change, e := feed.ChangeBP(dates); e != nil || change != 400 {
			t.Fatal("not reproducible")
		}
		feed.Closes[1].Day = dates[0]
		if _, e := feed.ChangeBP(dates); e == nil {
			t.Fatal("calendar gap")
		}
	})
	t.Run("prices", func(t *testing.T) {
		p := server.Quote{Item: "room", Spec: "double", Vendor: "example", Currency: "CNY", Fen: 62000, Count: 1, At: now, Until: now.Add(time.Hour), Terms: "tax included"}
		q := p
		q.Count = 2
		q.Item = "rail"
		q.Fen = 42000
		if v, e := server.TotalFen([]server.Quote{p, q}, now); e != nil || v != 146000 {
			t.Fatal("units")
		}
		q.Until = now
		if _, e := server.TotalFen([]server.Quote{q}, now); e == nil {
			t.Fatal("stale")
		}
	})
	t.Run("public_read", func(t *testing.T) {
		if os.Getenv("HISUDA_TEST_DIR") == "" || os.Getenv("HISUDA_TEST_PUBLIC_READ") != "1" {
			t.Skip("requires isolated files and free public read")
		}
		dir := t.TempDir()
		check(t, os.Chmod(dir, 0700))
		c, stop := fileStart(t, dir)
		defer stop()
		fileLogin(t, c)
		for _, kind := range []string{"page", "search", "route", "travel"} {
			t.Run(kind, func(t *testing.T) {
				id := random()
				current := true
				urls := map[string]string{"page": "https://www.gsb.stanford.edu/faculty-research/working-papers/generative-ai-work", "search": "https://api.crossref.org/works?query.title=Generative+AI+at+work&rows=3", "route": "https://router.project-osrm.org/route/v1/driving/120.155,30.274;120.130,30.259?overview=false", "travel": "https://en.wikivoyage.org/wiki/Hangzhou"}
				job, err := server.NewSourceRead("work", kind, urls[kind], id, now.Add(2*time.Minute), func(ctx context.Context) bool { return current })
				check(t, err)
				if _, e := server.NewSourceRead("chat", kind, urls[kind], id, now.Add(time.Minute), func(context.Context) bool { return true }); e == nil {
					t.Fatal("role")
				}
				ctx, cancel := context.WithCancel(t.Context())
				cancel()
				if _, e := job.Read(ctx); e == nil {
					t.Fatal("cancel")
				}
				t.Logf("read=%s kind=%s", id, kind)
				var v server.SourceEvidence
				if os.Getenv("HISUDA_TEST_LOCAL_CONNECT") == "1" {
					v, err = job.ReadViaLoopback(t.Context(), 10808)
				} else {
					v, err = job.Read(t.Context())
				}
				check(t, err)
				if v.Effect != id || v.URL == "" || len(v.SHA256) != 64 || strings.TrimSpace(v.Result) == "" {
					t.Fatal("no evidence")
				}
				if again, e := job.Read(t.Context()); e != nil || again != v {
					t.Fatal("replay")
				}
				if kind == "page" && !strings.Contains(v.Result, "Generative AI at Work") {
					t.Fatal("unexpected source")
				}
				data, e := json.Marshal(v)
				check(t, e)
				u := beginUpload(t, c, data, kind+".json", "")
				filePartRequest(t, c, u, 0, data, 200)
				finishUpload(t, c, u, true)
				path := fmt.Sprintf("/api/files/%s/versions/1", u.File)
				got := readFile(t, c, path, fileTicket(t, c, path, "download"), "download", "", 200)
				if sha256.Sum256(data) != sha256.Sum256(got) {
					t.Fatal("download")
				}
				current = false
				if _, e := job.Read(t.Context()); e == nil {
					t.Fatal("revoked replay")
				}
				t.Logf("effect=%s url=%s accessed=%s source=%s version=%s file=%x", id, v.URL, v.Accessed, v.SHA256, u.ID, sha256.Sum256(got))
			})
		}
	})
}
