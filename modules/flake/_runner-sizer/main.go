// Command runner-sizer watches the ARC runner pods and EphemeralRunners of one
// namespace. In shadow mode it never resizes anything:
//
//   - When ARC sets an EphemeralRunner's job fields (JobStarted), it queries the
//     job key's history and logs one JSON line with the size it would give.
//   - When the runner pod ends, it joins the job-meter record from the sidecar's
//     termination message with the job key, the OOM verdict and the applied
//     limit, logs it and writes the ci_job_* samples through vmagent.
//
// In a scale set switched to the worker relay, the runner pod's runner
// container (env WORKER_RELAY_MODE=executor) runs only the Listener and the
// relay; the job runs in an executor pod, labelled
// app.kubernetes.io/name=worker-relay-executor and owned by the runner pod.
// Such a relay pod is recorded from its executor alone: the job-meter record,
// the OOM verdict and the applied limit of the executor container, once the
// executor ended or was deleted. A relay pod whose executor's final state never
// shows is recorded incomplete when it is forgotten.
//
// It also serves GET /size?repo=&workflow_ref=&job= on RUNNER_SIZER_LISTEN for
// the worker relay, which sizes a job's executor pod with the answer. The answer
// is the default size, with the recommendation only reported, until
// RUNNER_SIZER_APPLY_RECOMMENDED opens the predictor gate.
//
// Shadow mode of the job-sized-runners project; the rule and the record schema are
// decided in the KB tickets reserve-high-shrink-on-bind and per-job-runner-metrics.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	saDir        = "/var/run/secrets/kubernetes.io/serviceaccount"
	historyRange = "30d"
	// forgetAfter is also how long a pod that ended before ARC's JobStarted waits
	// for its job key, and how long a deleted relay pod waits for its executor's
	// final state: GC deletes the executor right after the runner pod, so its
	// DELETED event comes within its grace period.
	forgetAfter = 10 * time.Minute
	// A runner with no event for staleAfter is forgotten: its pod vanished during a
	// watch gap, so no DELETED event will come. GitHub ends a job after 6 hours.
	staleAfter = 24 * time.Hour
	// The server ends a watch after watchTimeout; the client gives up a little
	// later, so a connection that stalls silently is restarted too.
	watchTimeout = 300 * time.Second
	listTimeout  = time.Minute
	// A failed import is retried every retryEvery, at most maxTries times, with
	// its original timestamp; at most maxUnsent imports wait.
	retryEvery = 30 * time.Second
	maxTries   = 20
	maxUnsent  = 1000
	// Retries of one tick stop after retryBudget, so the event loop keeps up with
	// the watches.
	retryBudget = 20 * time.Second
)

var logOut io.Writer = os.Stdout

// fallback is the size of a runner pod not yet seen; the template's own size
// replaces it as soon as the pod is, unless defaults are configured.
var fallback = size{memLimit: 6 * gib, memRequest: 3 * gib, cpu: 1}

// defaults is the configured size of a job without history. It replaces the
// runner pod's own size, which says nothing about the job once the job runs in
// an executor pod and the runner pod is small for every job.
type defaults struct {
	size   size
	byRepo map[string]float64 // memory limit by lower-cased owner/repo
}

func (d *defaults) forRepo(repo string) size {
	s := d.size
	if v, ok := d.byRepo[repo]; ok {
		s.memLimit = v
	}
	// A request above the limit is invalid in a pod spec.
	s.memRequest = min(s.memRequest, s.memLimit)
	return s
}

// parseDefaults reads RUNNER_SIZER_DEFAULT_MEMORY_LIMIT, _MEMORY_REQUEST, _CPU
// (Kubernetes quantities) and _MEMORY_LIMIT_BY_REPO ("owner/repo=10Gi,..."). It
// returns nil when none is set, which keeps the runner pod's size as default.
func parseDefaults(getenv func(string) string) (*defaults, error) {
	const p = "RUNNER_SIZER_DEFAULT_"
	d := &defaults{size: fallback, byRepo: map[string]float64{}}
	set := false
	for _, f := range []struct {
		name string
		dst  *float64
	}{{"MEMORY_LIMIT", &d.size.memLimit}, {"MEMORY_REQUEST", &d.size.memRequest}, {"CPU", &d.size.cpu}} {
		v := getenv(p + f.name)
		if v == "" {
			continue
		}
		q, err := parsePositive(v)
		if err != nil {
			return nil, fmt.Errorf("%s%s: %w", p, f.name, err)
		}
		*f.dst, set = q, true
	}
	if v := getenv(p + "MEMORY_LIMIT_BY_REPO"); v != "" {
		for _, item := range strings.Split(v, ",") {
			repo, qty, ok := strings.Cut(item, "=")
			repo = strings.TrimSpace(repo)
			q, err := parsePositive(strings.TrimSpace(qty))
			owner, name, slash := strings.Cut(repo, "/")
			if !ok || !slash || owner == "" || name == "" || strings.Contains(name, "/") || err != nil {
				return nil, fmt.Errorf("%sMEMORY_LIMIT_BY_REPO: bad item %q", p, item)
			}
			d.byRepo[strings.ToLower(repo)] = q
		}
		set = true
	}
	if !set {
		return nil, nil
	}
	return d, nil
}

// parsePositive parses a quantity that must be a finite size above zero; NaN
// would also break the JSON log lines.
func parsePositive(v string) (float64, error) {
	q, err := parseQuantity(v)
	if err == nil && !(q > 0 && !math.IsInf(q, 1)) {
		err = fmt.Errorf("%q is not a positive quantity", v)
	}
	return q, err
}

type kube struct {
	base string
	hc   *http.Client
	auth bool
}

func newKube() (*kube, error) {
	if u := os.Getenv("RUNNER_SIZER_API"); u != "" { // kubectl proxy, for runs outside the cluster
		return &kube{base: strings.TrimSuffix(u, "/"), hc: &http.Client{}}, nil
	}
	ca, err := os.ReadFile(saDir + "/ca.crt")
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(ca)
	return &kube{
		base: "https://" + os.Getenv("KUBERNETES_SERVICE_HOST") + ":" + os.Getenv("KUBERNETES_SERVICE_PORT"),
		hc:   &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}},
		auth: true,
	}, nil
}

func (k *kube) get(ctx context.Context, path string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, k.base+path, nil)
	if err != nil {
		return nil, err
	}
	if k.auth {
		// Read per request: the kubelet rotates the projected token.
		tok, err := os.ReadFile(saDir + "/token")
		if err != nil {
			return nil, err
		}
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(tok)))
	}
	resp, err := k.hc.Do(req)
	if err == nil && resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		resp.Body.Close()
		return nil, fmt.Errorf("GET %s: %s: %s", path, resp.Status, b)
	}
	return resp, err
}

type event struct {
	kind, typ string // kind: pod, executor or runner
	obj       json.RawMessage
}

// watch lists path, then watches it, and sends every object to out. A relist
// sends existing objects again as ADDED, so handlers are idempotent.
// shortcut: a pod deleted during a relist gap leaves no record (the relist no
// longer shows it); counted as a missing record, good enough for shadow mode.
func (k *kube) watch(ctx context.Context, kind, path string, out chan<- event) {
	for ctx.Err() == nil {
		rv, err := k.list(ctx, kind, path, out)
		for err == nil && ctx.Err() == nil {
			rv, err = k.stream(ctx, kind, path, rv, out)
		}
		if ctx.Err() == nil {
			logf(map[string]any{"event": "watch-restart", "kind": kind, "error": err.Error()})
			time.Sleep(5 * time.Second)
		}
	}
}

func (k *kube) list(ctx context.Context, kind, path string, out chan<- event) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, listTimeout)
	defer cancel()
	resp, err := k.get(ctx, path)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	var l struct {
		Metadata struct{ ResourceVersion string }
		Items    []json.RawMessage
	}
	if err := json.NewDecoder(resp.Body).Decode(&l); err != nil {
		return "", err
	}
	for _, it := range l.Items {
		out <- event{kind, "ADDED", it}
	}
	return l.Metadata.ResourceVersion, nil
}

// stream follows one watch request; it returns the last resource version, or
// an error when the caller must relist.
func (k *kube) stream(ctx context.Context, kind, path, rv string, out chan<- event) (string, error) {
	sep := "?"
	if strings.Contains(path, "?") {
		sep = "&"
	}
	ctx, cancel := context.WithTimeout(ctx, watchTimeout+30*time.Second)
	defer cancel()
	resp, err := k.get(ctx, fmt.Sprintf("%s%swatch=1&allowWatchBookmarks=true&timeoutSeconds=%d&resourceVersion=%s",
		path, sep, int(watchTimeout.Seconds()), rv))
	if err != nil {
		return rv, err
	}
	defer resp.Body.Close()
	dec := json.NewDecoder(resp.Body)
	for {
		var ev struct {
			Type   string
			Object json.RawMessage
		}
		if err := dec.Decode(&ev); err != nil {
			if errors.Is(err, io.EOF) {
				return rv, nil // server-side timeout: watch again from rv
			}
			return rv, err
		}
		if ev.Type == "ERROR" { // typically 410 Gone: the resource version expired
			return rv, fmt.Errorf("watch error: %s", ev.Object)
		}
		var m struct {
			Metadata struct{ ResourceVersion string }
		}
		if err := json.Unmarshal(ev.Object, &m); err == nil && m.Metadata.ResourceVersion != "" {
			rv = m.Metadata.ResourceVersion
		}
		if ev.Type != "BOOKMARK" {
			out <- event{kind, ev.Type, ev.Object}
		}
	}
}

type resources struct{ Limits, Requests map[string]string }

type containerStatus struct {
	Name  string
	State struct {
		Terminated *struct {
			Reason, Message string
			FinishedAt      time.Time
		}
	}
	Resources *resources // applied resources, after an in-place resize
}

type pod struct {
	Metadata struct {
		Name            string
		OwnerReferences []struct{ Kind, Name string }
	}
	Spec struct {
		Containers []struct {
			Name      string
			Resources resources
			Env       []struct{ Name, Value string }
		}
	}
	Status struct{ ContainerStatuses, InitContainerStatuses []containerStatus }
}

type ephemeralRunner struct {
	Metadata struct{ Name string }
	Status   struct{ JobRepositoryName, JobWorkflowRef, JobDisplayName string }
}

func status(list []containerStatus, name string) *containerStatus {
	for i := range list {
		if list[i].Name == name {
			return &list[i]
		}
	}
	return nil
}

// parseQuantity reads a Kubernetes resource quantity such as 6Gi or 500m.
func parseQuantity(s string) (float64, error) {
	mult := map[string]float64{"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40,
		"k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "m": 1e-3}
	for _, suf := range []string{"Ki", "Mi", "Gi", "Ti", "k", "M", "G", "T", "m"} {
		if n, ok := strings.CutSuffix(s, suf); ok {
			v, err := strconv.ParseFloat(n, 64)
			return v * mult[suf], err
		}
	}
	return strconv.ParseFloat(s, 64)
}

// meterRecord is the job-meter termination message, version 1.
type meterRecord struct {
	V        int     `json:"v"`
	Samples  int     `json:"samples"`
	JobStart string  `json:"job_start"`
	JobEnd   string  `json:"job_end"`
	WSMax    float64 `json:"ws_max"`
	Peak     float64 `json:"peak"`
	CPUS     float64 `json:"cpu_s"`
	MemFullS float64 `json:"psi_mem_full_s"`
	CPUSomeS float64 `json:"psi_cpu_some_s"`
	End      string  `json:"end"`
}

func (r meterRecord) duration() float64 {
	a, err1 := time.Parse(time.RFC3339, r.JobStart)
	b, err2 := time.Parse(time.RFC3339, r.JobEnd)
	if err1 != nil || err2 != nil {
		return 0
	}
	return b.Sub(a).Seconds()
}

type tracked struct {
	key         key
	hasKey      bool
	def         size
	hasPod      bool
	seenAt      time.Time
	recommended bool
	rec         recommendation
	recorded    bool
	final       *pod // the pod once it ended or was deleted, kept until it is recorded
	deletedAt   time.Time
	relay       bool    // the job runs in an executor pod, recorded from exec
	exec        *pod    // the executor once it ended or was deleted
	execLimit   float64 // memory limit of the executor container's spec, 0 until seen
}

// unsent is an import that failed, kept for a retry.
type unsent struct {
	k       key
	at      time.Time
	samples map[string]float64
	tries   int
	next    time.Time
}

type sizer struct {
	history   string // VictoriaMetrics Prometheus API base, e.g. http://vmselect:8481/select/0/prometheus
	importURL string // vmagent /api/v1/import/prometheus; empty: log only
	hc        *http.Client
	runners   map[string]*tracked
	unsent    []*unsent
	defaults  *defaults // nil: a job without history gets its runner pod's size
	// applyRecommended is the predictor gate: until it passes, /size answers
	// with the default and only reports the recommendation.
	applyRecommended bool
}

func (s *sizer) get(name string) *tracked {
	t, ok := s.runners[name]
	if !ok {
		t = &tracked{def: fallback}
		s.runners[name] = t
	}
	t.seenAt = time.Now()
	return t
}

// housekeep retries failed imports and forgets runners deleted forgetAfter ago,
// recording a pod that never got its job key or its executor first.
func (s *sizer) housekeep(ctx context.Context, now time.Time) {
	var keep []*unsent
	failed := false
	budget := time.Now().Add(retryBudget)
	for _, u := range s.unsent {
		// After one failure the rest wait for the next tick: each attempt can take
		// the full write timeout.
		if failed || now.Before(u.next) || time.Now().After(budget) {
			keep = append(keep, u)
			continue
		}
		line := map[string]any{"event": "write-retry", "repo": u.k.repo, "workflow": u.k.workflow, "job": u.k.job,
			"at": u.at.UTC().Format(time.RFC3339Nano)}
		err := s.write(ctx, u.k, u.at, u.samples)
		u.tries++
		switch {
		case err == nil:
			line["result"] = "written"
		case u.tries >= maxTries:
			line["result"], line["write_error"] = "dropped", err.Error()
		default:
			line["result"], line["write_error"] = "retry", err.Error()
			u.next = now.Add(retryEvery)
			keep = append(keep, u)
		}
		failed = failed || err != nil
		logf(line)
	}
	s.unsent = keep
	for name, t := range s.runners {
		if (!t.deletedAt.IsZero() && now.Sub(t.deletedAt) > forgetAfter) || now.Sub(t.seenAt) > staleAfter {
			s.maybeRecord(ctx, name, t, true)
			delete(s.runners, name)
		}
	}
}

// maybeRecord records the pod's final state once, as soon as its job key is
// known; force records it without one. A relay pod is recorded from its
// executor's final state; force records one without it once its runner pod was
// seen, also when the pod's DELETED event was missed.
func (s *sizer) maybeRecord(ctx context.Context, name string, t *tracked, force bool) {
	if t.recorded || (!t.hasKey && !force) {
		return
	}
	p, main := t.final, "runner"
	if t.relay {
		p, main = t.exec, "executor"
		if p == nil && force && (t.final != nil || t.hasPod) {
			p = &pod{} // no executor status: an incomplete record
		}
	}
	if p == nil {
		return
	}
	s.record(ctx, name, t, status(p.Status.ContainerStatuses, main), status(p.Status.InitContainerStatuses, "job-meter"))
	t.recorded = true
}

// ended reports whether the pod's main container and its job-meter both terminated.
func ended(p *pod, main string) bool {
	c, meter := status(p.Status.ContainerStatuses, main), status(p.Status.InitContainerStatuses, "job-meter")
	return c != nil && c.State.Terminated != nil && meter != nil && meter.State.Terminated != nil
}

func (s *sizer) handle(ctx context.Context, ev event) {
	now := time.Now()
	switch ev.kind {
	case "runner":
		var er ephemeralRunner
		if json.Unmarshal(ev.obj, &er) != nil || er.Status.JobDisplayName == "" {
			return
		}
		t := s.get(er.Metadata.Name)
		if !t.hasKey {
			t.key = jobKey(er.Status.JobRepositoryName, er.Status.JobWorkflowRef, er.Status.JobDisplayName)
			t.hasKey = true
		}
		s.maybeRecommend(ctx, er.Metadata.Name, t)
		// The job fields can arrive after the pod ended (seen for jobs of a few seconds).
		s.maybeRecord(ctx, er.Metadata.Name, t, false)
	case "pod":
		var p pod
		if json.Unmarshal(ev.obj, &p) != nil {
			return
		}
		t := s.get(p.Metadata.Name)
		for _, c := range p.Spec.Containers {
			if c.Name == "runner" && !t.hasPod {
				for _, e := range c.Env {
					t.relay = t.relay || (e.Name == "WORKER_RELAY_MODE" && e.Value == "executor")
				}
				t.hasPod = true
				if t.relay {
					// The runner container is the Listener's size, not the job's: keep fallback.
					continue
				}
				t.def = fallback
				if v, err := parseQuantity(c.Resources.Limits["memory"]); err == nil {
					t.def.memLimit = v
				}
				if v, err := parseQuantity(c.Resources.Requests["memory"]); err == nil {
					t.def.memRequest = v
				}
				if v, err := parseQuantity(c.Resources.Requests["cpu"]); err == nil {
					t.def.cpu = v
				}
			}
		}
		s.maybeRecommend(ctx, p.Metadata.Name, t)
		if ended(&p, "runner") || ev.typ == "DELETED" {
			t.final = &p
		}
		if ev.typ == "DELETED" {
			t.deletedAt = now
		}
		s.maybeRecord(ctx, p.Metadata.Name, t, false)
	case "executor":
		var p pod
		if json.Unmarshal(ev.obj, &p) != nil {
			return
		}
		// The owner reference names the runner pod in full; the label may be truncated.
		var name string
		for _, o := range p.Metadata.OwnerReferences {
			if o.Kind == "Pod" {
				name = o.Name
			}
		}
		if name == "" {
			return
		}
		t := s.get(name)
		t.relay = true
		for _, c := range p.Spec.Containers {
			if v, err := parseQuantity(c.Resources.Limits["memory"]); c.Name == "executor" && err == nil {
				t.execLimit = v
			}
		}
		s.maybeRecommend(ctx, name, t)
		// GC can delete the executor before its job-meter's status update is seen:
		// the DELETED event carries the last status.
		if ended(&p, "executor") || ev.typ == "DELETED" {
			t.exec = &p
		}
		s.maybeRecord(ctx, name, t, false)
	}
}

// defaultSize is the size of a job of repo without history: the configured
// default, else own.
func (s *sizer) defaultSize(repo string, own size) size {
	if s.defaults != nil {
		return s.defaults.forRepo(repo)
	}
	return own
}

// recommendFor queries k's history and applies the rule. A failed query
// recommends def: no history is never a reason to size above the default.
func (s *sizer) recommendFor(ctx context.Context, k key, def size) (recommendation, error) {
	exact, legs, err := s.runs(ctx, k) // nil runs on error
	return recommend(exact, legs, def), err
}

func (s *sizer) maybeRecommend(ctx context.Context, name string, t *tracked) {
	// A relay pod's default size never comes from its pod, so it needs none.
	if t.recommended || !t.hasKey || (!t.hasPod && !t.relay) {
		return
	}
	t.recommended = true
	line := map[string]any{"event": "recommendation", "pod": name, "repo": t.key.repo, "workflow": t.key.workflow,
		"job": t.key.job}
	// t.def stays the pod's own size: record falls back to it as the applied limit.
	def := s.defaultSize(t.key.repo, t.def)
	var err error
	if t.rec, err = s.recommendFor(ctx, t.key, def); err != nil {
		line["history_error"] = err.Error()
	}
	for k, v := range map[string]any{"reason": t.rec.reason, "memory_limit_bytes": t.rec.memLimit,
		"memory_request_bytes": t.rec.memRequest, "cpu_request": t.rec.cpu, "runs": t.rec.runs,
		"history_ws_max_bytes": t.rec.histMax, "oom_bump_bytes": t.rec.oomBump,
		"default_memory_limit_bytes": def.memLimit} {
		line[k] = v
	}
	logf(line)
}

func sizeFields(z size) map[string]any {
	return map[string]any{"memory_limit_bytes": z.memLimit, "memory_request_bytes": z.memRequest, "cpu_request": z.cpu}
}

// serveSize answers the worker relay's GET /size?repo=&workflow_ref=&job= with
// the size of the job's executor pod. It runs beside the event loop, so it
// reads only the sizer's fields fixed at start and leaves runners alone.
func (s *sizer) serveSize(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET only", http.StatusMethodNotAllowed)
		return
	}
	start := time.Now()
	q := r.URL.Query()
	repo, ref, job := q.Get("repo"), q.Get("workflow_ref"), q.Get("job")
	if repo == "" || ref == "" || job == "" {
		http.Error(w, "repo, workflow_ref and job are required", http.StatusBadRequest)
		return
	}
	k := jobKey(repo, ref, job)
	def := s.defaultSize(k.repo, fallback)
	rec, err := s.recommendFor(r.Context(), k, def)
	resp, source := sizeFields(def), "default"
	if s.applyRecommended && err == nil {
		resp, source = sizeFields(rec.size), "recommended"
	}
	resp["source"] = source
	recFields := sizeFields(rec.size)
	recFields["reason"], recFields["runs"] = rec.reason, rec.runs
	resp["recommended"] = recFields
	if err != nil {
		// Still a 200: the default is what a job without history gets anyway.
		resp["history_error"] = err.Error()
	}
	body, err := json.Marshal(resp)
	if err != nil {
		// A 500 sends the relay to its fallback instead of an empty 200.
		http.Error(w, err.Error(), http.StatusInternalServerError)
		resp["encode_error"] = err.Error()
	} else {
		w.Header().Set("Content-Type", "application/json")
		w.Write(body)
	}
	line := map[string]any{"event": "size-lookup", "repo": k.repo, "workflow": k.workflow, "job": k.job,
		"duration_ms": time.Since(start).Milliseconds()}
	maps.Copy(line, resp)
	logf(line)
}

func (s *sizer) runs(ctx context.Context, k key) (exact, legs []run, err error) {
	q := fmt.Sprintf(`{__name__=~"ci_job_(memory_working_set_max_bytes|memory_limit_bytes|cpu_seconds|duration_seconds|oom_killed|record_complete)",repo=%s,workflow=%s,job=~%s}[%s]`,
		strconv.Quote(k.repo), strconv.Quote(k.workflow), strconv.Quote(k.legsPattern()), historyRange)
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.history+"/api/v1/query?query="+url.QueryEscape(q), nil)
	if err != nil {
		return nil, nil, err
	}
	resp, err := s.hc.Do(req)
	if err != nil {
		return nil, nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return nil, nil, fmt.Errorf("query: HTTP %s", resp.Status)
	}
	var body struct {
		Status string
		Error  string
		Data   struct {
			Result []struct {
				Metric map[string]string
				Values [][2]any
			}
		}
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return nil, nil, err
	}
	if body.Status != "success" {
		return nil, nil, fmt.Errorf("query: %s", body.Error)
	}
	type id struct {
		job string
		ts  float64
	}
	byRun := map[id]*run{}
	for _, series := range body.Data.Result {
		for _, v := range series.Values {
			ts, _ := v[0].(float64)
			str, _ := v[1].(string)
			val, err := strconv.ParseFloat(str, 64)
			// ParseFloat accepts "NaN" and "Inf"; neither is a usable sample.
			if err != nil || math.IsNaN(val) || math.IsInf(val, 0) {
				continue
			}
			i := id{series.Metric["job"], ts}
			r := byRun[i]
			if r == nil {
				r = &run{job: i.job, at: time.UnixMilli(int64(ts * 1000))}
				byRun[i] = r
			}
			switch series.Metric["__name__"] {
			case "ci_job_memory_working_set_max_bytes":
				r.ws = val
			case "ci_job_memory_limit_bytes":
				r.limit = val
			case "ci_job_cpu_seconds":
				r.cpu = val
			case "ci_job_duration_seconds":
				r.dur = val
			case "ci_job_oom_killed":
				r.oom = val == 1
			case "ci_job_record_complete":
				r.complete = val == 1
			}
		}
	}
	for _, r := range byRun {
		legs = append(legs, *r)
		if r.job == k.job {
			exact = append(exact, *r)
		}
	}
	return exact, legs, nil
}

// record joins t's job key with runner, the status of the container the job ran
// in, and meter, the job-meter status beside it; either may be nil.
func (s *sizer) record(ctx context.Context, name string, t *tracked, runner, meter *containerStatus) {
	line := map[string]any{"event": "record", "pod": name}
	var m meterRecord
	// A record without samples means job-meter never found the runner's cgroup.
	complete := meter != nil && meter.State.Terminated != nil &&
		json.Unmarshal([]byte(meter.State.Terminated.Message), &m) == nil && m.V == 1 && m.Samples > 0
	if complete {
		line["meter"] = m
	}
	if !t.hasKey {
		// The pod never got a job, or ended before ARC's JobStarted.
		line["job_start"] = m.JobStart
		logf(line)
		return
	}
	oom := runner != nil && runner.State.Terminated != nil && runner.State.Terminated.Reason == "OOMKilled"
	limit := t.def.memLimit
	if t.execLimit > 0 {
		// A relay pod's t.def is fallback, not the job's size: without status
		// resources the executor's spec is the closest to the applied limit.
		limit = t.execLimit
	}
	if runner != nil && runner.Resources != nil {
		if v, err := parseQuantity(runner.Resources.Limits["memory"]); err == nil {
			limit = v
		}
	}
	at := time.Now()
	if end, err := time.Parse(time.RFC3339, m.JobEnd); complete && err == nil {
		at = end
	} else if runner != nil && runner.State.Terminated != nil {
		// shortcut: whole seconds, so two runs of one key without job_end (no meter
		// record, or a job shorter than one Worker scan) that end in the same second
		// merge into one run of the history; upgrade if such runs show up.
		at = runner.State.Terminated.FinishedAt
	}
	samples := map[string]float64{
		"ci_job_memory_limit_bytes": limit,
		"ci_job_oom_killed":         b2f(oom),
		"ci_job_record_complete":    b2f(complete),
	}
	if complete {
		samples["ci_job_memory_working_set_max_bytes"] = m.WSMax
		samples["ci_job_memory_peak_bytes"] = m.Peak
		samples["ci_job_cpu_seconds"] = m.CPUS
		samples["ci_job_duration_seconds"] = m.duration()
		samples["ci_job_memory_pressure_full_seconds"] = m.MemFullS
		samples["ci_job_cpu_pressure_some_seconds"] = m.CPUSomeS
	}
	if t.recommended {
		samples["ci_job_recommended_memory_limit_bytes"] = t.rec.memLimit
		samples["ci_job_recommended_cpu_request"] = t.rec.cpu
		// An OOM kill is known from the pod status alone, with or without job-meter's record.
		if complete || oom {
			samples["ci_job_recommendation_exceeded"] = b2f(exceeded(m.WSMax, t.rec.memLimit, limit, oom))
		}
	}
	for k, v := range map[string]any{"repo": t.key.repo, "workflow": t.key.workflow, "job": t.key.job,
		"at": at.UTC().Format(time.RFC3339Nano), "samples": samples} {
		line[k] = v
	}
	if s.importURL != "" {
		if err := s.write(ctx, t.key, at, samples); err != nil {
			line["write_error"] = err.Error()
			if len(s.unsent) >= maxUnsent {
				line["dropped_oldest_unsent"] = true
				s.unsent = s.unsent[1:]
			}
			s.unsent = append(s.unsent, &unsent{k: t.key, at: at, samples: samples, next: time.Now().Add(retryEvery)})
		}
	}
	logf(line)
}

// exceeded reports whether the run would have outgrown the recommended limit.
// An OOM kill caps the measured working set at the applied limit, so a kill at
// a limit no lower than the recommendation counts too.
func exceeded(ws, recommended, applied float64, oom bool) bool {
	return ws > recommended || (oom && recommended <= applied)
}

func b2f(b bool) float64 {
	if b {
		return 1
	}
	return 0
}

func labelValue(s string) string {
	return strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`).Replace(s)
}

// exposition renders samples in the Prometheus text format with one timestamp.
func exposition(k key, at time.Time, samples map[string]float64) []byte {
	var b bytes.Buffer
	labels := fmt.Sprintf(`{repo="%s",workflow="%s",job="%s"}`, labelValue(k.repo), labelValue(k.workflow), labelValue(k.job))
	for name, v := range samples {
		fmt.Fprintf(&b, "%s%s %s %d\n", name, labels, strconv.FormatFloat(v, 'f', -1, 64), at.UnixMilli())
	}
	return b.Bytes()
}

func (s *sizer) write(ctx context.Context, k key, at time.Time, samples map[string]float64) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.importURL, bytes.NewReader(exposition(k, at, samples)))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "text/plain")
	resp, err := s.hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("import: %s: %s", resp.Status, b)
	}
	return nil
}

func logf(fields map[string]any) {
	fields["time"] = time.Now().UTC().Format(time.RFC3339)
	b, err := json.Marshal(fields)
	if err != nil {
		log.Printf("marshal log line: %v", err)
		return
	}
	logOut.Write(append(b, '\n'))
}

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

func main() {
	ns := env("RUNNER_SIZER_NAMESPACE", "arc-homelab")
	k, err := newKube()
	if err != nil {
		log.Fatal(err)
	}
	defs, err := parseDefaults(os.Getenv)
	if err != nil {
		log.Fatal(err)
	}
	apply, err := strconv.ParseBool(env("RUNNER_SIZER_APPLY_RECOMMENDED", "false"))
	if err != nil {
		log.Fatalf("RUNNER_SIZER_APPLY_RECOMMENDED: %v", err)
	}
	s := &sizer{
		defaults:         defs,
		applyRecommended: apply,
		history:          env("RUNNER_SIZER_HISTORY_URL", "http://vmselect-vmks-long.vmks.svc:8481/select/0/prometheus"),
		importURL:        os.Getenv("RUNNER_SIZER_IMPORT_URL"),
		hc:               &http.Client{},
		runners:          map[string]*tracked{},
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	mux := http.NewServeMux()
	mux.HandleFunc("/size", s.serveSize)
	// WriteTimeout covers the history query's own 10 s timeout; ReadTimeout
	// bounds a request body that never arrives.
	srv := &http.Server{Addr: env("RUNNER_SIZER_LISTEN", ":8080"), Handler: mux,
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 5 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: time.Minute}
	go func() { log.Fatal(srv.ListenAndServe()) }()
	events := make(chan event)
	go k.watch(ctx, "pod", "/api/v1/namespaces/"+ns+"/pods?labelSelector=actions.github.com%2Fscale-set-name", events)
	go k.watch(ctx, "executor", "/api/v1/namespaces/"+ns+"/pods?labelSelector=app.kubernetes.io%2Fname%3Dworker-relay-executor", events)
	go k.watch(ctx, "runner", "/apis/actions.github.com/v1alpha1/namespaces/"+ns+"/ephemeralrunners", events)
	logf(map[string]any{"event": "start", "namespace": ns, "history": s.history, "import": s.importURL,
		"configured_defaults": defs != nil, "listen": srv.Addr, "apply_recommended": apply})
	tick := time.NewTicker(retryEvery)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case ev := <-events:
			s.handle(ctx, ev)
		case now := <-tick.C:
			s.housekeep(ctx, now)
		}
	}
}
