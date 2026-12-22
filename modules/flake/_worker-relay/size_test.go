package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// keyedJobJSON is a job message as the Listener sends it, with the fields the
// job key needs and context data in PipelineContextDataJsonConverter's form.
const keyedJobJSON = `{"messageType":"PipelineAgentJobRequest","jobDisplayName":"ci / build (x86_64-linux)","jobName":"build",
 "contextData":{
  "github":{"t":2,"d":[{"k":"repository","v":"Zebradil/znix"},{"k":"run_id","v":"1"},
    {"k":"workflow_ref","v":"Zebradil/znix/.github/workflows/main.yaml@refs/heads/main"},
    {"k":"event","v":{"t":2,"d":[{"k":"ref","v":"refs/heads/main"}]}}]},
  "job":{"t":2,"d":[{"k":"check_run_id","v":42},
    {"k":"workflow_ref","v":"zebradil/nix-ci/.github/workflows/ci.yaml@refs/tags/v1"}]}}}`

func TestReadJobKey(t *testing.T) {
	k, err := readJobKey(utf16le(keyedJobJSON))
	want := jobKey{"Zebradil/znix", "zebradil/nix-ci/.github/workflows/ci.yaml@refs/tags/v1", "ci / build (x86_64-linux)"}
	if err != nil || k != want {
		t.Errorf("readJobKey = %+v, %v; want %+v", k, err, want)
	}
	if _, err := readJobKey(jobBody(4600)); err == nil {
		t.Error("readJobKey of a message without context data: no error")
	}
}

func TestExecutorSize(t *testing.T) {
	def := map[string]any{"requests": map[string]any{"cpu": "1"}}
	for _, tc := range []struct {
		name, answer string
		status       int
		delay        time.Duration
		unset        bool
		want, why    string // why: the fallback's log line, "" for success
	}{
		{name: "success", status: 200,
			answer: `{"memory_limit_bytes":6442450944,"memory_request_bytes":3221225472,"cpu_request":1.5,"source":"recommended","recommended":{}}`,
			want:   `{"limits":{"memory":"6442450944"},"requests":{"cpu":"1500m","memory":"3221225472"}}`},
		{name: "unset", unset: true, why: "WORKER_RELAY_SIZER_URL unset"},
		{name: "timeout", status: 200, delay: 2 * time.Second, answer: `{}`, why: "Client.Timeout exceeded"},
		{name: "500", status: 500, answer: `oops`, why: "HTTP 500"},
		{name: "bad JSON", status: 200, answer: `{"memory_limit_bytes":`, why: "unexpected EOF"},
		{name: "request over limit", status: 200,
			answer: `{"memory_limit_bytes":1073741824,"memory_request_bytes":2147483648,"cpu_request":1}`,
			why:    "invalid size: memory request 2.147483648e+09, limit 1.073741824e+09"},
		{name: "zero cpu", status: 200, answer: `{"memory_limit_bytes":2,"memory_request_bytes":1,"cpu_request":0}`,
			why: "invalid size"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var query string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				query = r.URL.Path + "?" + r.URL.RawQuery
				select {
				case <-time.After(tc.delay):
				case <-r.Context().Done():
				}
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.answer) //nolint:errcheck
			}))
			defer srv.Close()
			url := srv.URL + "/"
			if tc.unset {
				url = ""
			}
			t.Setenv("WORKER_RELAY_SIZER_URL", url)
			t.Setenv("WORKER_RELAY_SIZER_TIMEOUT", "200ms")
			var log strings.Builder
			old := logSink
			logSink = &log
			defer func() { logSink = old }()

			begin := time.Now()
			res := executorSize(utf16le(keyedJobJSON), def)
			if time.Since(begin) > time.Second {
				t.Errorf("lookup took %s", time.Since(begin))
			}
			got, _ := json.Marshal(res)
			fallbacks := strings.Count(log.String(), "size lookup failed")
			if tc.why == "" {
				if string(got) != tc.want || fallbacks != 0 || !strings.Contains(log.String(), "source runner-sizer recommended") {
					t.Errorf("resources %s; log:\n%s", got, log.String())
				}
				if want := "/size?job=ci+%2F+build+%28x86_64-linux%29&repo=Zebradil%2Fznix&workflow_ref=zebradil%2Fnix-ci%2F.github%2Fworkflows%2Fci.yaml%40refs%2Ftags%2Fv1"; query != want {
					t.Errorf("query %s, want %s", query, want)
				}
				return
			}
			if string(got) != `{"requests":{"cpu":"1"}}` || fallbacks != 1 || !strings.Contains(log.String(), tc.why) ||
				!strings.Contains(log.String(), "source default") {
				t.Errorf("resources %s; log:\n%s", got, log.String())
			}
		})
	}
}
