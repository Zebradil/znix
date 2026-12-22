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
	"time"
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
		"ci_job_recommended_memory_limit_bytes" + labels + " 1610612736 1797820375000",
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

// replay feeds events to a sizer whose history is empty and whose import
// endpoint answers with the given statuses in turn, then 204.
func replay(t *testing.T, statuses []int, events ...event) (*sizer, *bytes.Buffer) {
	t.Helper()
	return replayWith(t, nil, statuses, events...)
}

// replayWith is replay with configured defaults.
func replayWith(t *testing.T, defs *defaults, statuses []int, events ...event) (*sizer, *bytes.Buffer) {
	t.Helper()
	vm := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"status":"success","data":{"resultType":"matrix","result":[]}}`)
	}))
	t.Cleanup(vm.Close)
	imported := &bytes.Buffer{}
	agent := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(statuses) > 0 {
			w.WriteHeader(statuses[0])
			statuses = statuses[1:]
			return
		}
		io.Copy(imported, r.Body)
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(agent.Close)
	logOut = io.Discard
	t.Cleanup(func() { logOut = os.Stdout })
	s := &sizer{history: vm.URL, importURL: agent.URL, hc: vm.Client(), runners: map[string]*tracked{}, defaults: defs}
	for _, ev := range events {
		s.handle(context.Background(), ev)
	}
	return s, imported
}

// podWithMeter returns the x9jmp pod fixture with job-meter's message replaced.
func podWithMeter(t *testing.T, message string) []byte {
	t.Helper()
	var p map[string]any
	if err := json.Unmarshal(fixture(t, "pod-x9jmp.json"), &p); err != nil {
		t.Fatal(err)
	}
	st := p["status"].(map[string]any)["initContainerStatuses"].([]any)[0].(map[string]any)
	st["state"].(map[string]any)["terminated"].(map[string]any)["message"] = message
	b, _ := json.Marshal(p)
	return b
}

const x9jmp = "homelab-github-actions-playground-runner-x9jmp"

func TestRecordWaitsForJobKey(t *testing.T) {
	pod := fixture(t, "pod-x9jmp.json")
	_, imported := replay(t, nil,
		event{"pod", "MODIFIED", pod}, event{"pod", "DELETED", pod}, runnerEvent(t, x9jmp))
	if n := strings.Count(imported.String(), "ci_job_record_complete"); n != 1 {
		t.Errorf("%d records imported, want 1:\n%s", n, imported)
	}
}

func TestRecordWithoutSamplesIsIncomplete(t *testing.T) {
	_, imported := replay(t, nil, runnerEvent(t, x9jmp),
		event{"pod", "DELETED", podWithMeter(t, `{"v":1,"interval_ms":100,"samples":0,"end":"sigterm"}`)})
	if !strings.Contains(imported.String(), "ci_job_record_complete{") ||
		!strings.Contains(imported.String(), `job="ci / check"} 0 `) ||
		strings.Contains(imported.String(), "ci_job_memory_working_set_max_bytes") {
		t.Errorf("import:\n%s", imported)
	}
}

func TestFailedImportIsRetried(t *testing.T) {
	s, imported := replay(t, []int{http.StatusServiceUnavailable}, runnerEvent(t, x9jmp),
		event{"pod", "DELETED", fixture(t, "pod-x9jmp.json")})
	if imported.Len() != 0 || len(s.unsent) != 1 {
		t.Fatalf("after a 503: %d unsent, import %q", len(s.unsent), imported)
	}
	s.housekeep(context.Background(), time.Now()) // before retryEvery: nothing happens
	s.housekeep(context.Background(), time.Now().Add(retryEvery))
	if len(s.unsent) != 0 || !strings.Contains(imported.String(), " 1797820375000\n") {
		t.Errorf("after the retry: %d unsent, import %q", len(s.unsent), imported)
	}
}

func TestPodWithoutJobIsForgotten(t *testing.T) {
	s, imported := replay(t, nil, event{"pod", "DELETED", fixture(t, "pod-x9jmp.json")})
	s.housekeep(context.Background(), time.Now().Add(forgetAfter+time.Second))
	if len(s.runners) != 0 || imported.Len() != 0 {
		t.Errorf("%d runners left, import %q", len(s.runners), imported)
	}
}

func TestRetriesStopAtFirstFailure(t *testing.T) {
	var attempts int
	agent := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		attempts++
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer agent.Close()
	logOut = io.Discard
	defer func() { logOut = os.Stdout }()
	s := &sizer{importURL: agent.URL, hc: agent.Client(), runners: map[string]*tracked{}}
	for range 3 {
		s.unsent = append(s.unsent, &unsent{samples: map[string]float64{"ci_job_oom_killed": 0}})
	}
	s.housekeep(context.Background(), time.Now())
	if attempts != 1 || len(s.unsent) != 3 {
		t.Errorf("%d attempts, %d unsent; want 1 and 3", attempts, len(s.unsent))
	}
}

func TestParseDefaults(t *testing.T) {
	env := func(m map[string]string) func(string) string { return func(k string) string { return m[k] } }
	if d, err := parseDefaults(env(nil)); d != nil || err != nil {
		t.Fatalf("unset: got %+v, %v; want nil, nil", d, err)
	}
	d, err := parseDefaults(env(map[string]string{
		"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT":         "4Gi",
		"RUNNER_SIZER_DEFAULT_CPU":                  "500m",
		"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "Zebradil/znix = 10Gi, zebradil/kasha=2Gi",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if got := d.forRepo("zebradil/sito"); got != (size{memLimit: 4 * gib, memRequest: 3 * gib, cpu: 0.5}) {
		t.Errorf("sito: %+v", got)
	}
	if got := d.forRepo("zebradil/znix").memLimit; got != 10*gib {
		t.Errorf("znix limit %v, want 10Gi", got)
	}
	if got := d.forRepo("zebradil/kasha"); got.memLimit != 2*gib || got.memRequest != 2*gib {
		t.Errorf("kasha: %+v, want limit and request 2Gi", got)
	}
	for _, bad := range []map[string]string{
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT": "lots"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT": "NaN"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_REQUEST": "-1Gi"},
		{"RUNNER_SIZER_DEFAULT_CPU": "0"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "zebradil/znix=Inf"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "znix=10Gi"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "/znix=10Gi"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "zebradil/=10Gi"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "zebradil/znix/extra=10Gi"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "zebradil/znix"},
		{"RUNNER_SIZER_DEFAULT_MEMORY_LIMIT_BY_REPO": "=1Gi"},
	} {
		if _, err := parseDefaults(env(bad)); err == nil {
			t.Errorf("%v: no error", bad)
		}
	}
}

// Configured defaults size the recommendation only: the applied limit stays the
// pod's own, also when the container status carries no resources.
func TestDefaultsKeepAppliedLimit(t *testing.T) {
	var p map[string]any
	if err := json.Unmarshal(podWithMeter(t, `{"v":1,"interval_ms":100,"samples":0,"end":"sigterm"}`), &p); err != nil {
		t.Fatal(err)
	}
	for _, c := range p["status"].(map[string]any)["containerStatuses"].([]any) {
		delete(c.(map[string]any), "resources")
	}
	pod, _ := json.Marshal(p)
	defs := &defaults{size: size{memLimit: 10 * gib, memRequest: 3 * gib, cpu: 1}}
	_, imported := replayWith(t, defs, nil, event{"pod", "MODIFIED", pod}, runnerEvent(t, x9jmp),
		event{"pod", "DELETED", pod})
	labels := `{repo="zebradil/znix",workflow="zebradil/nix-ci/.github/workflows/ci.yaml",job="ci / check"}`
	for _, want := range []string{
		fmt.Sprintf("ci_job_memory_limit_bytes%s %d ", labels, 6*gib),
		fmt.Sprintf("ci_job_recommended_memory_limit_bytes%s %d ", labels, 10*gib),
	} {
		if !strings.Contains(imported.String(), want) {
			t.Errorf("import lacks %q:\n%s", want, imported)
		}
	}
}

func TestServeSize(t *testing.T) {
	// Three complete runs of ci / check of at most 1 GiB: a 2 GiB recommendation.
	history := `{"status":"success","data":{"resultType":"matrix","result":[` +
		`{"metric":{"__name__":"ci_job_memory_working_set_max_bytes","job":"ci / check"},"values":[[1,"1073741824"],[2,"536870912"],[3,"805306368"]]},` +
		`{"metric":{"__name__":"ci_job_record_complete","job":"ci / check"},"values":[[1,"1"],[2,"1"],[3,"1"]]}]}}`
	var queries []string
	vm := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query().Get("query")
		queries = append(queries, q)
		if strings.Contains(q, `repo="zebradil/broken"`) {
			fmt.Fprint(w, `{"status":"error","error":"boom"}`)
			return
		}
		if strings.Contains(q, `repo="zebradil/proxied"`) {
			// A proxy's error page carrying a cached success body.
			w.WriteHeader(http.StatusBadGateway)
			fmt.Fprint(w, history)
			return
		}
		fmt.Fprint(w, history)
	}))
	defer vm.Close()
	logOut = io.Discard
	defer func() { logOut = os.Stdout }()
	defs := &defaults{size: size{memLimit: 4 * gib, memRequest: 3 * gib, cpu: 1}, byRepo: map[string]float64{}}
	const ok = "/size?repo=Zebradil/Znix&workflow_ref=Zebradil/nix-ci/.github/workflows/ci.yaml@refs/heads/main&job=CI+/+Check"
	for _, tc := range []struct {
		name, method, url string
		apply             bool
		status            int
		source            string
		limit             float64
		historyError      bool
	}{
		{"gate closed", "GET", ok, false, 200, "default", 4 * gib, false},
		{"gate open", "GET", ok, true, 200, "recommended", 1.5 * gib, false},
		{"history error", "GET", strings.Replace(ok, "Znix", "broken", 1), true, 200, "default", 4 * gib, true},
		{"history HTTP error", "GET", strings.Replace(ok, "Znix", "proxied", 1), true, 200, "default", 4 * gib, true},
		{"missing job", "GET", "/size?repo=a/b&workflow_ref=w", false, 400, "", 0, false},
		{"not GET", "POST", ok, false, 405, "", 0, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			queries = nil
			s := &sizer{history: vm.URL, hc: vm.Client(), defaults: defs, applyRecommended: tc.apply}
			w := httptest.NewRecorder()
			s.serveSize(w, httptest.NewRequest(tc.method, tc.url, nil))
			if w.Code != tc.status {
				t.Fatalf("status %d, want %d: %s", w.Code, tc.status, w.Body)
			}
			if tc.status != 200 {
				return
			}
			var got struct {
				MemLimit     float64 `json:"memory_limit_bytes"`
				Source       string
				HistoryError string `json:"history_error"`
				Recommended  struct {
					MemLimit float64 `json:"memory_limit_bytes"`
					Reason   string
				}
			}
			if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
				t.Fatal(err)
			}
			if got.Source != tc.source || got.MemLimit != tc.limit || (got.HistoryError != "") != tc.historyError {
				t.Errorf("got %s", w.Body)
			}
			if !tc.historyError && (got.Recommended.MemLimit != 1.5*gib || got.Recommended.Reason != "history") {
				t.Errorf("recommendation %+v", got.Recommended)
			}
			if len(queries) != 1 || !strings.Contains(queries[0], `workflow="zebradil/nix-ci/.github/workflows/ci.yaml",job=~"ci / check`) {
				t.Errorf("queries %q", queries)
			}
		})
	}
}

// The relay fixtures are synthetic: a runner pod of a scale set switched to
// the worker relay, and the executor pod it owns, which ran the job.
const (
	relay   = "homelab-znix-runner-r7k2p"
	ciCheck = `{repo="zebradil/znix",workflow="zebradil/nix-ci/.github/workflows/ci.yaml",job="ci / check"}`
)

// executor returns the executor fixture with edit applied to the state of each
// of its container statuses.
func executor(t *testing.T, edit func(name string, state map[string]any)) []byte {
	t.Helper()
	var p map[string]any
	if err := json.Unmarshal(fixture(t, "executor.json"), &p); err != nil {
		t.Fatal(err)
	}
	st := p["status"].(map[string]any)
	for _, list := range []string{"containerStatuses", "initContainerStatuses"} {
		for _, c := range st[list].([]any) {
			c := c.(map[string]any)
			edit(c["name"].(string), c["state"].(map[string]any))
		}
	}
	b, _ := json.Marshal(p)
	return b
}

func running(_ string, state map[string]any) {
	delete(state, "terminated")
	state["running"] = map[string]any{}
}

func wantImport(t *testing.T, imported *bytes.Buffer, records int, lines ...string) {
	t.Helper()
	if n := strings.Count(imported.String(), "ci_job_record_complete"); n != records {
		t.Errorf("%d records imported, want %d:\n%s", n, records, imported)
	}
	for _, want := range lines {
		if !strings.Contains(imported.String(), want) {
			t.Errorf("import lacks %q:\n%s", want, imported)
		}
	}
}

// TestExecutorJoin replays an executor that ended before its runner pod was
// seen, then a relist repeat: one record, from the executor's job-meter, limit
// and verdict, with the fallback default rather than the runner container's 256Mi.
func TestExecutorJoin(t *testing.T) {
	relayPod, exec := fixture(t, "pod-relay.json"), fixture(t, "executor.json")
	_, imported := replay(t, nil, runnerEvent(t, relay),
		event{"executor", "MODIFIED", exec},
		event{"pod", "MODIFIED", relayPod}, event{"pod", "DELETED", relayPod},
		event{"executor", "ADDED", exec})
	wantImport(t, imported, 1,
		"ci_job_memory_working_set_max_bytes"+ciCheck+" 2147483648 1797820384000\n",
		"ci_job_memory_limit_bytes"+ciCheck+" 4294967296 1797820384000\n",
		"ci_job_oom_killed"+ciCheck+" 0 1797820384000\n",
		"ci_job_record_complete"+ciCheck+" 1 1797820384000\n",
		"ci_job_recommended_memory_limit_bytes"+ciCheck+" 6442450944 1797820384000\n")
}

func TestExecutorOOM(t *testing.T) {
	oom := executor(t, func(name string, state map[string]any) {
		if name == "executor" {
			state["terminated"].(map[string]any)["reason"] = "OOMKilled"
		}
	})
	_, imported := replay(t, nil, runnerEvent(t, relay),
		event{"pod", "MODIFIED", fixture(t, "pod-relay.json")}, event{"executor", "DELETED", oom})
	wantImport(t, imported, 1, "ci_job_oom_killed"+ciCheck+" 1 1797820384000\n")
}

// TestExecutorLimitFromSpec: a cluster that reports no container status
// resources still records the executor's 4Gi limit, not the runner pod's fallback.
func TestExecutorLimitFromSpec(t *testing.T) {
	var p map[string]any
	if err := json.Unmarshal(fixture(t, "executor.json"), &p); err != nil {
		t.Fatal(err)
	}
	for _, c := range p["status"].(map[string]any)["containerStatuses"].([]any) {
		delete(c.(map[string]any), "resources")
	}
	exec, _ := json.Marshal(p)
	_, imported := replay(t, nil, runnerEvent(t, relay),
		event{"pod", "MODIFIED", fixture(t, "pod-relay.json")}, event{"executor", "DELETED", exec})
	wantImport(t, imported, 1, "ci_job_memory_limit_bytes"+ciCheck+" 4294967296 1797820384000\n")
}

// TestRunnerPodDeletedBeforeExecutor: the relay pod's deletion waits for the
// executor's final status, which a repeat after a watch restart does not record again.
func TestRunnerPodDeletedBeforeExecutor(t *testing.T) {
	relayPod := fixture(t, "pod-relay.json")
	s, imported := replay(t, nil, runnerEvent(t, relay), event{"pod", "MODIFIED", relayPod},
		event{"executor", "MODIFIED", executor(t, running)}, event{"pod", "DELETED", relayPod})
	wantImport(t, imported, 0)
	ctx := context.Background()
	s.handle(ctx, event{"executor", "DELETED", fixture(t, "executor.json")})
	s.handle(ctx, event{"executor", "ADDED", fixture(t, "executor.json")})
	s.housekeep(ctx, time.Now().Add(forgetAfter+time.Second))
	wantImport(t, imported, 1, "ci_job_record_complete"+ciCheck+" 1 1797820384000\n")
	if len(s.runners) != 0 {
		t.Errorf("%d runners left", len(s.runners))
	}
}

// TestRelayWithoutExecutor: a relay pod whose job never reached an executor
// gets one incomplete record forgetAfter after its deletion.
func TestRelayWithoutExecutor(t *testing.T) {
	s, imported := replay(t, nil, runnerEvent(t, relay), event{"pod", "DELETED", fixture(t, "pod-relay.json")})
	wantImport(t, imported, 0)
	s.housekeep(context.Background(), time.Now().Add(forgetAfter+time.Second))
	wantImport(t, imported, 1, "ci_job_record_complete"+ciCheck+" 0 ", "ci_job_memory_limit_bytes"+ciCheck+" 6442450944 ",
		"ci_job_oom_killed"+ciCheck+" 0 ")
}

// TestStaleRelayWithoutExecutor: a relay pod whose job never reached an
// executor and whose DELETED event was missed still gets one incomplete record.
func TestStaleRelayWithoutExecutor(t *testing.T) {
	s, imported := replay(t, nil, runnerEvent(t, relay), event{"pod", "MODIFIED", fixture(t, "pod-relay.json")})
	s.housekeep(context.Background(), time.Now().Add(staleAfter+time.Second))
	wantImport(t, imported, 1, "ci_job_record_complete"+ciCheck+" 0 ")
	if len(s.runners) != 0 {
		t.Errorf("%d runners left", len(s.runners))
	}
}
