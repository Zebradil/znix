package main

// Executor sizing: the relay asks runner-sizer for the job's size and falls
// back to the configured one on any failure, so a lookup never fails the job.

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// jobKey holds the job message fields that match the EphemeralRunner status
// fields runner-sizer keys a job by (actions/runner v2.338.2,
// AgentJobRequestMessage.cs; ARC scaler.go patchJobStarted).
type jobKey struct{ Repo, WorkflowRef, Job string }

// ctxDict returns the string entries of a serialized DictionaryContextData,
// {"t":2,"d":[{"k":"repository","v":"owner/repo"},...]}
// (PipelineContextDataJsonConverter.cs).
func ctxDict(raw json.RawMessage) map[string]string {
	var d struct {
		D []struct {
			K string
			V json.RawMessage
		}
	}
	json.Unmarshal(raw, &d) //nolint:errcheck // a missing or odd context yields no entries
	out := map[string]string{}
	for _, e := range d.D {
		var s string
		if json.Unmarshal(e.V, &s) == nil {
			out[e.K] = s
		}
	}
	return out
}

// readJobKey extracts the job key from frame 1. ARC's fields come from the
// Actions service's JobStarted message, not from this one, so the match rests
// on the documented meaning of each field.
// shortcut: JobDisplayName equal to ARC's jobDisplayName for reusable and matrix
// jobs ("ci / check", "build (x86_64-linux)") is unverified; compare the logged
// key with the EphemeralRunner status on the cluster.
func readJobKey(body []byte) (jobKey, error) {
	var msg struct {
		JobDisplayName string
		ContextData    map[string]json.RawMessage
	}
	if err := json.Unmarshal([]byte(decodeUTF16LE(body)), &msg); err != nil {
		return jobKey{}, err
	}
	// job.workflow_ref names the workflow file that defines the job, the called
	// one for a reusable workflow, as ARC's jobWorkflowRef does; github.workflow_ref
	// would name the caller.
	k := jobKey{ctxDict(msg.ContextData["github"])["repository"], ctxDict(msg.ContextData["job"])["workflow_ref"], msg.JobDisplayName}
	if k.Repo == "" || k.WorkflowRef == "" || k.Job == "" {
		return k, fmt.Errorf("job message lacks github.repository, job.workflow_ref or jobDisplayName (%q, %q, %q)",
			k.Repo, k.WorkflowRef, k.Job)
	}
	return k, nil
}

// lookupSize asks runner-sizer for the job's executor resources and returns
// them with the size's source.
func lookupSize(base string, timeout time.Duration, k jobKey) (map[string]any, string, error) {
	q := url.Values{"repo": {k.Repo}, "workflow_ref": {k.WorkflowRef}, "job": {k.Job}}
	// A Transport without Proxy: the job's HTTP(S)_PROXY must not apply to an in-cluster service.
	c := &http.Client{Timeout: timeout, Transport: &http.Transport{}}
	resp, err := c.Get(strings.TrimRight(base, "/") + "/size?" + q.Encode())
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var s struct {
		MemoryLimitBytes   float64 `json:"memory_limit_bytes"`
		MemoryRequestBytes float64 `json:"memory_request_bytes"`
		CPURequest         float64 `json:"cpu_request"`
		Source             string  `json:"source"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&s); err != nil {
		return nil, "", err
	}
	ok := func(v float64) bool { return v > 0 && !math.IsInf(v, 0) }
	if !ok(s.MemoryLimitBytes) || !ok(s.MemoryRequestBytes) || !ok(s.CPURequest) || s.MemoryRequestBytes > s.MemoryLimitBytes {
		return nil, "", fmt.Errorf("invalid size: memory request %v, limit %v, cpu %v", s.MemoryRequestBytes, s.MemoryLimitBytes, s.CPURequest)
	}
	whole := func(v float64) string { return strconv.FormatFloat(math.Ceil(v), 'f', 0, 64) }
	return map[string]any{
		"requests": map[string]any{"memory": whole(s.MemoryRequestBytes), "cpu": whole(s.CPURequest*1000) + "m"},
		"limits":   map[string]any{"memory": whole(s.MemoryLimitBytes)},
	}, "runner-sizer " + s.Source, nil
}

// executorSize returns the executor's resources: runner-sizer's answer, else
// def (nil keeps the runner container's). It logs why it fell back, if it did,
// and the size it chose.
func executorSize(body []byte, def map[string]any) map[string]any {
	res, source, err := sizerResources(body)
	if err != nil {
		logf("size lookup failed, using the default: %v", err)
		res, source = def, "default"
	}
	if res == nil {
		logf("executor size: the runner container's, source %s", source)
	} else {
		b, _ := json.Marshal(res)
		logf("executor size: %s, source %s", b, source)
	}
	return res
}

func sizerResources(body []byte) (map[string]any, string, error) {
	base := os.Getenv("WORKER_RELAY_SIZER_URL")
	if base == "" {
		return nil, "", errors.New("WORKER_RELAY_SIZER_URL unset")
	}
	k, err := readJobKey(body)
	if err != nil {
		return nil, "", err
	}
	logf("job key repo=%q workflow_ref=%q job=%q", k.Repo, k.WorkflowRef, k.Job)
	return lookupSize(base, envDuration("WORKER_RELAY_SIZER_TIMEOUT", 2*time.Second), k)
}
