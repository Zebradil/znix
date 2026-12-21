package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

func TestParseQuantity(t *testing.T) {
	for in, want := range map[string]float64{"6Gi": 6 * gib, "64Mi": 64 * mib, "1": 1, "500m": 0.5, "1G": 1e9, "1073741824": gib} {
		if got, err := parseQuantity(in); err != nil || got != want {
			t.Errorf("parseQuantity(%q) = %v, %v", in, got, err)
		}
	}
	if _, err := parseQuantity(""); err == nil {
		t.Error("empty quantity parsed")
	}
}

func TestExceeded(t *testing.T) {
	for _, tc := range []struct {
		ws, rec, applied float64
		oom, want        bool
	}{
		{1 * gib, 2 * gib, 6 * gib, false, false},
		{3 * gib, 2 * gib, 6 * gib, false, true},
		{5.9 * gib, 6 * gib, 6 * gib, true, true},  // killed at the recommended size
		{3.9 * gib, 8 * gib, 4 * gib, true, false}, // killed below a bigger recommendation
	} {
		if got := exceeded(tc.ws, tc.rec, tc.applied, tc.oom); got != tc.want {
			t.Errorf("exceeded(%+v) = %v", tc, got)
		}
	}
}

// runnerEvent renames the EphemeralRunner fixture to the runner pod's name
// (they share it in ARC).
func runnerEvent(t *testing.T, name string) event {
	t.Helper()
	var er map[string]any
	if err := json.Unmarshal(fixture(t, "ephemeralrunner.json"), &er); err != nil {
		t.Fatal(err)
	}
	er["metadata"] = map[string]any{"name": name}
	b, _ := json.Marshal(er)
	return event{"runner", "MODIFIED", b}
}

func fixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// TestJoin replays the final watch events of two playground runner pods
// (2026-12-21): a 1 GiB plateau job and a job OOM-killed at its 6 GiB limit.
func TestJoin(t *testing.T) {
	var queries []string
	vm := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		queries = append(queries, r.URL.Query().Get("query"))
		// Three complete runs of ci / check: working set 1 GiB at most.
		var res []string
		for name, vals := range map[string][3]string{
			"ci_job_memory_working_set_max_bytes": {"536870912", "1073741824", "805306368"},
			"ci_job_record_complete":              {"1", "1", "1"},
			"ci_job_oom_killed":                   {"0", "0", "0"},
			"ci_job_cpu_seconds":                  {"60", "60", "60"},
			"ci_job_duration_seconds":             {"60", "60", "60"},
		} {
			res = append(res, fmt.Sprintf(`{"metric":{"__name__":%q,"repo":"zebradil/znix","workflow":"w","job":"ci / check"},"values":[[1766280000,%q],[1766283600,%q],[1766287200,%q]]}`,
				name, vals[0], vals[1], vals[2]))
		}
		fmt.Fprintf(w, `{"status":"success","data":{"resultType":"matrix","result":[%s]}}`, strings.Join(res, ","))
	}))
	defer vm.Close()
	var imported bytes.Buffer
	agent := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(&imported, r.Body)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer agent.Close()
	var logs bytes.Buffer
	logOut = &logs
	defer func() { logOut = os.Stdout }()

	s := &sizer{history: vm.URL, importURL: agent.URL, hc: vm.Client(), runners: map[string]*tracked{}}
	ctx := context.Background()
	for _, p := range []string{"x9jmp", "4kt2d"} {
		name := "homelab-github-actions-playground-runner-" + p
		s.handle(ctx, runnerEvent(t, name))
		s.handle(ctx, event{"pod", "DELETED", fixture(t, "pod-"+p+".json")})
		s.handle(ctx, event{"pod", "DELETED", fixture(t, "pod-"+p+".json")}) // a repeat writes nothing
	}

	if len(queries) != 2 || !strings.Contains(queries[0], `job=~"ci / check( \\(.*\\))?"`) {
		t.Errorf("queries %q", queries)
	}
	labels := `{repo="zebradil/znix",workflow="zebradil/nix-ci/.github/workflows/ci.yaml",job="ci / check"}`
	for _, want := range []string{
		// x9jmp, job_end 2026-12-21T02:32:55Z
		"ci_job_memory_working_set_max_bytes" + labels + " 1562923008 1797820375000",
		"ci_job_duration_seconds" + labels + " 24 1797820375000",
		"ci_job_record_complete" + labels + " 1 1797820375000",
		"ci_job_oom_killed" + labels + " 0 1797820375000",
		"ci_job_recommended_memory_limit_bytes" + labels + " 2147483648 1797820375000",
		"ci_job_recommendation_exceeded" + labels + " 0 1797820375000",
		// 4kt2d, job_end 2026-12-21T02:33:02Z: OOM-killed at the 6 GiB limit
		"ci_job_oom_killed" + labels + " 1 1797820382000",
		"ci_job_memory_limit_bytes" + labels + " 6442450944 1797820382000",
		"ci_job_recommendation_exceeded" + labels + " 1 1797820382000",
	} {
		if !strings.Contains(imported.String(), want+"\n") {
			t.Errorf("import lacks %q", want)
		}
	}
	if n := strings.Count(imported.String(), "ci_job_record_complete"); n != 2 {
		t.Errorf("%d records imported, want 2:\n%s", n, imported.String())
	}
	if n := strings.Count(logs.String(), `"reason":"history"`); n != 2 {
		t.Errorf("%d history recommendations logged:\n%s", n, logs.String())
	}
}
