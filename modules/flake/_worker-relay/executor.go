package main

// WORKER_RELAY_MODE=executor: after acquire the relay creates the executor pod
// from its own pod's spec through the Kubernetes API, with its own pod's
// service account, and serves the agent in it over TLS pinned to a
// certificate made for this job. The executor is owned by the runner pod, so
// garbage collection removes it when ARC deletes the runner pod.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type kube struct {
	base, token, ns string
	client          *http.Client
}

func inCluster() (*kube, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, errors.New("KUBERNETES_SERVICE_HOST or KUBERNETES_SERVICE_PORT unset")
	}
	dir := env("WORKER_RELAY_SA_DIR", "/var/run/secrets/kubernetes.io/serviceaccount")
	read := func(name string) (string, error) {
		b, err := os.ReadFile(filepath.Join(dir, name))
		return strings.TrimSpace(string(b)), err
	}
	ca, err1 := read("ca.crt")
	token, err2 := read("token")
	ns, err3 := read("namespace")
	if err := errors.Join(err1, err2, err3); err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM([]byte(ca)) {
		return nil, errors.New("no certificate in ca.crt")
	}
	// No proxy: the job's HTTP(S)_PROXY must not apply to the API server.
	tr := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}
	return &kube{base: "https://" + net.JoinHostPort(host, port), token: token, ns: ns, client: &http.Client{Transport: tr}}, nil
}

// call returns the response to a request that got a 2xx status. Errors carry
// the status code and the Status reason only: the message of a rejected pod
// can quote its env values.
func (k *kube) call(ctx context.Context, method, path string, body any) (*http.Response, error) {
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, k.base+path, r)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+k.token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := k.client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode/100 != 2 {
		defer resp.Body.Close()
		var st struct{ Reason string }
		json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&st) //nolint:errcheck
		return nil, fmt.Errorf("HTTP %d %s", resp.StatusCode, st.Reason)
	}
	return resp, nil
}

// do makes one API call that must finish within 30 s and by deadline.
func (k *kube) do(deadline time.Time, method, path string, body, out any) error {
	if d := time.Now().Add(30 * time.Second); d.Before(deadline) {
		deadline = d
	}
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	resp, err := k.call(ctx, method, path, body)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	d := json.NewDecoder(resp.Body)
	d.UseNumber() // keeps integers such as runAsUser exact through the copy
	return d.Decode(out)
}

func podName() string {
	if n := os.Getenv("HOSTNAME"); n != "" {
		return n
	}
	n, _ := os.Hostname()
	return n
}

type executorParams struct {
	Container  string // the own pod's container the executor is derived from
	Command    string // this binary, which the executor runs as `agent`
	Connect    string // host:port of the relay
	Token, Pin string
	RunnerRoot string
	Resources  map[string]any // nil keeps the runner container's
	Meter      map[string]any // resources of the job-meter sidecar; nil adds none
}

func list(v any) []any { l, _ := v.([]any); return l }

func copyKeys(dst, src map[string]any, keys ...string) {
	for _, k := range keys {
		if v, ok := src[k]; ok {
			dst[k] = v
		}
	}
}

// trimName cuts a pod name to n bytes that still end in an alphanumeric.
func trimName(s string, n int) string {
	if len(s) > n {
		s = s[:n]
	}
	return strings.TrimRight(s, "-.")
}

func hasTokenSource(vol map[string]any) bool {
	p, _ := vol["projected"].(map[string]any)
	for _, s := range list(p["sources"]) {
		if m, _ := s.(map[string]any); m != nil && m["serviceAccountToken"] != nil {
			return true
		}
	}
	return false
}

// executorPod derives the executor from the own pod. Copied subtrees stay
// untyped so fields this program does not know survive. The executor runs
// job steps, so it gets no API credentials, none of the own pod's init
// containers, none of the runner container's env and only the volumes the
// runner container mounts. With p.Meter it gets a job-meter sidecar of its
// own, with the executor container's image and security context.
func executorPod(own map[string]any, p executorParams) (map[string]any, error) {
	meta, _ := own["metadata"].(map[string]any)
	spec, _ := own["spec"].(map[string]any)
	name, _ := meta["name"].(string)
	uid, _ := meta["uid"].(string)
	if name == "" || uid == "" || spec == nil {
		return nil, errors.New("own pod lacks metadata.name, metadata.uid or spec")
	}
	var runner map[string]any
	for _, c := range list(spec["containers"]) {
		if m, _ := c.(map[string]any); m != nil && m["name"] == p.Container {
			runner = m
		}
	}
	if runner == nil {
		return nil, fmt.Errorf("own pod has no container %q", p.Container)
	}

	token := map[any]bool{}
	for _, v := range list(spec["volumes"]) {
		if m, _ := v.(map[string]any); m != nil && hasTokenSource(m) {
			token[m["name"]] = true
		}
	}
	mounted := map[any]bool{}
	var volumes, mounts []any
	for _, v := range list(runner["volumeMounts"]) {
		if m, _ := v.(map[string]any); m != nil && !token[m["name"]] {
			mounted[m["name"]] = true
			mounts = append(mounts, v)
		}
	}
	for _, v := range list(spec["volumes"]) {
		if m, _ := v.(map[string]any); m != nil && mounted[m["name"]] {
			volumes = append(volumes, v)
		}
	}

	envVar := func(n, v string) any { return map[string]any{"name": n, "value": v} }
	c := map[string]any{
		"name":    "executor",
		"command": []any{p.Command, "agent"},
		"env": []any{
			envVar("WORKER_RELAY_CONNECT", p.Connect),
			envVar("WORKER_RELAY_TOKEN", p.Token),
			envVar("WORKER_RELAY_PIN", p.Pin),
			envVar("RUNNER_ROOT", p.RunnerRoot),
		},
	}
	copyKeys(c, runner, "image", "imagePullPolicy", "securityContext", "workingDir", "resources")
	if p.Resources != nil {
		c["resources"] = p.Resources
	}
	if mounts != nil {
		c["volumeMounts"] = mounts
	}

	s := map[string]any{
		"restartPolicy":                "Never",
		"automountServiceAccountToken": false,
		"enableServiceLinks":           false,
		"containers":                   []any{c},
	}
	copyKeys(s, spec, "securityContext", "priorityClassName", "nodeSelector", "tolerations", "affinity",
		"imagePullSecrets", "dnsPolicy", "dnsConfig")
	if volumes != nil {
		s["volumes"] = volumes
	}
	if p.Meter != nil {
		// job-meter finds the executor's cgroup through /proc/<pid>/root of its
		// Runner.Worker processes, so it needs the shared PID namespace.
		m := map[string]any{"name": "job-meter", "command": []any{"job-meter"}, "restartPolicy": "Always", "resources": p.Meter}
		copyKeys(m, c, "image", "imagePullPolicy", "securityContext")
		s["initContainers"] = []any{m}
		s["shareProcessNamespace"] = true
	}
	return map[string]any{
		"apiVersion": "v1",
		"kind":       "Pod",
		"metadata": map[string]any{
			// 50 + "-exec-" + 5 random characters fit the 63 of a hostname.
			"generateName": trimName(name, 50) + "-exec-",
			"labels": map[string]any{
				"app.kubernetes.io/name":  "worker-relay-executor",
				"worker-relay/runner-pod": trimName(name, 63),
			},
			"ownerReferences": []any{map[string]any{"apiVersion": "v1", "kind": "Pod", "name": name, "uid": uid}},
		},
		"spec": s,
	}, nil
}

type podStatus struct {
	Phase             string
	PodIP             string
	Conditions        []struct{ Type, Status, Reason, Message string }
	ContainerStatuses []struct {
		Name  string
		State struct {
			Waiting    *struct{ Reason, Message string }
			Running    *struct{}
			Terminated *struct {
				Reason   string
				ExitCode int
			}
		}
	}
}

var fatalWaiting = map[string]bool{
	// ErrImagePull is left out: the kubelet retries it, and ImagePullBackOff follows if it persists.
	"ImagePullBackOff": true, "InvalidImageName": true,
	"CreateContainerConfigError": true, "CreateContainerError": true,
}

func oneLine(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > 200 {
		s = s[:200] + "..."
	}
	return s
}

// classify returns why the executor will never connect, if it will not, and
// the scheduler's message while the pod waits for room: an unschedulable pod
// can still start once resources free up.
func classify(st podStatus) (terminal, unschedulable string) {
	if st.Phase == "Failed" || st.Phase == "Succeeded" {
		return "pod phase " + st.Phase, ""
	}
	for _, c := range st.ContainerStatuses {
		if w := c.State.Waiting; w != nil && fatalWaiting[w.Reason] {
			return fmt.Sprintf("container %s: %s: %s", c.Name, w.Reason, oneLine(w.Message)), ""
		}
		if t := c.State.Terminated; t != nil {
			return fmt.Sprintf("container %s terminated: %s, exit code %d", c.Name, t.Reason, t.ExitCode), ""
		}
	}
	for _, c := range st.Conditions {
		if c.Type == "PodScheduled" && c.Status == "False" && c.Reason == "Unschedulable" {
			return "", oneLine(c.Message)
		}
	}
	return "", ""
}

// podWatch follows the executor pod until its agent connects. It logs the
// startup latencies and closes ln once the pod can no longer start.
type podWatch struct {
	start time.Time
	ln    io.Closer

	mu                      sync.Mutex
	podIP                   net.IP
	terminal, unschedulable string
	scheduled               bool
	running                 map[string]bool
}

func (w *podWatch) observe(evType string, st podStatus) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.terminal != "" {
		return
	}
	if ip := net.ParseIP(st.PodIP); ip != nil {
		w.podIP = ip
	}
	for _, c := range st.Conditions {
		if c.Type == "PodScheduled" && c.Status == "True" {
			w.unschedulable = ""
			if !w.scheduled {
				w.scheduled = true
				logf("executor scheduled after %s", time.Since(w.start))
			}
		}
	}
	for _, c := range st.ContainerStatuses {
		if c.State.Running != nil && !w.running[c.Name] {
			w.running[c.Name] = true
			logf("executor container %s running after %s", c.Name, time.Since(w.start))
		}
	}
	term, unsched := classify(st)
	if evType == "DELETED" {
		term = "pod deleted"
	}
	if unsched != "" {
		w.unschedulable = unsched
	}
	if term != "" {
		w.terminal = term
		w.ln.Close()
	}
}

// agentIP is the executor pod's IP, nil until the watch has seen it.
func (w *podWatch) agentIP() net.IP {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.podIP
}

func (w *podWatch) reasons() (terminal, unschedulable string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.terminal, w.unschedulable
}

// watch streams the pod's events into w until ctx ends. A dropped stream is
// re-established once; past that the start deadline decides.
func (k *kube) watch(ctx context.Context, name, rv string, w *podWatch) {
	for attempt := 0; attempt < 2 && ctx.Err() == nil; attempt++ {
		path := fmt.Sprintf("/api/v1/namespaces/%s/pods?watch=true&fieldSelector=%s&resourceVersion=%s",
			k.ns, url.QueryEscape("metadata.name="+name), url.QueryEscape(rv))
		resp, err := k.call(ctx, http.MethodGet, path, nil)
		if err != nil {
			if ctx.Err() == nil {
				logf("watch executor pod: %v", err)
			}
			continue
		}
		d := json.NewDecoder(resp.Body)
		for {
			var ev struct {
				Type   string
				Object struct {
					Metadata struct{ ResourceVersion string }
					Status   podStatus
				}
			}
			if d.Decode(&ev) != nil || ev.Type == "ERROR" {
				break
			}
			if v := ev.Object.Metadata.ResourceVersion; v != "" {
				rv = v
			}
			w.observe(ev.Type, ev.Object.Status)
		}
		resp.Body.Close()
	}
}

// selfSigned makes the per-job server certificate. The agent trusts it by
// its SHA-256 pin alone, so it needs no names.
func selfSigned() (tls.Certificate, string, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, "", err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 127))
	if err != nil {
		return tls.Certificate{}, "", err
	}
	now := time.Now()
	tmpl := &x509.Certificate{SerialNumber: serial, NotBefore: now.Add(-time.Minute), NotAfter: now.Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, "", err
	}
	sum := sha256.Sum256(der)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, hex.EncodeToString(sum[:]), nil
}

// toExecutor creates the executor pod and hands the job to its agent.
func toExecutor(in *os.File, typ int32, body []byte, start time.Time) int {
	// A cancel or shutdown can come while the executor starts; unread, it
	// would be lost and the job would start anyway.
	listener := readListener(in)
	wait := envDuration("WORKER_RELAY_START_TIMEOUT", 5*time.Minute)
	deadline := start.Add(wait)
	runnerRoot := os.Getenv("RUNNER_ROOT")
	runnerFile, err := os.ReadFile(filepath.Join(runnerRoot, ".runner"))
	if err != nil {
		return fail(start, "read .runner: %v", err)
	}
	var resources map[string]any
	if v := os.Getenv("WORKER_RELAY_EXECUTOR_RESOURCES"); v != "" {
		if err := json.Unmarshal([]byte(v), &resources); err != nil {
			return fail(start, "WORKER_RELAY_EXECUTOR_RESOURCES: %v", err)
		}
	}
	var meter map[string]any
	if v := os.Getenv("WORKER_RELAY_METER_RESOURCES"); v != "" {
		if err := json.Unmarshal([]byte(v), &meter); err != nil {
			return fail(start, "WORKER_RELAY_METER_RESOURCES: %v", err)
		}
	}
	resources = executorSize(body, resources)
	exe, err := os.Executable()
	if err != nil {
		return fail(start, "%v", err)
	}
	k, err := inCluster()
	if err != nil {
		return fail(start, "kubernetes client: %v", err)
	}
	var own map[string]any
	if err := k.do(deadline, http.MethodGet, "/api/v1/namespaces/"+k.ns+"/pods/"+podName(), nil, &own); err != nil {
		return fail(start, "get own pod: %v", err)
	}
	status, _ := own["status"].(map[string]any)
	podIP, _ := status["podIP"].(string)
	if podIP == "" {
		return fail(start, "own pod has no IP")
	}
	cert, pin, err := selfSigned()
	if err != nil {
		return fail(start, "certificate: %v", err)
	}
	port := env("WORKER_RELAY_PORT", "7171")
	ln, err := listen(":" + port)
	if err != nil {
		return fail(start, "listen: %v", err)
	}
	defer ln.Close()
	token := newToken()
	pod, err := executorPod(own, executorParams{
		Container:  env("WORKER_RELAY_CONTAINER", "runner"),
		Command:    exe,
		Connect:    net.JoinHostPort(podIP, port),
		Token:      token,
		Pin:        pin,
		RunnerRoot: runnerRoot,
		Resources:  resources,
		Meter:      meter,
	})
	if err != nil {
		return fail(start, "executor pod: %v", err)
	}
	var created struct {
		Metadata struct{ Name, ResourceVersion string }
	}
	if err := k.do(deadline, http.MethodPost, "/api/v1/namespaces/"+k.ns+"/pods", pod, &created); err != nil {
		return fail(start, "create executor pod: %v", err)
	}
	name := created.Metadata.Name
	logf("executor pod %s created after %s", name, time.Since(start))

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	w := &podWatch{start: start, ln: ln, running: map[string]bool{}}
	go k.watch(ctx, name, created.Metadata.ResourceVersion, w)
	srv := &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{cert}}
	var conn net.Conn
	accepted := make(chan error, 1)
	go func() {
		var err error
		conn, err = acceptAgent(ln, srv, token, deadline, w.agentIP)
		accepted <- err
	}()
	var early []pipeFrame
	for {
		select {
		case err := <-accepted:
			cancel()
			if err == nil {
				return relay(conn, listener, early, runnerFile, typ, body, start)
			}
			terminal, unsched := w.reasons()
			switch {
			case terminal != "":
				return fail(start, "executor pod %s: %s", name, terminal)
			case unsched != "":
				return fail(start, "executor pod %s not scheduled within %s: %s", name, wait, unsched)
			default:
				return fail(start, "no agent in executor pod %s within %s", name, wait)
			}
		case f, ok := <-listener:
			if !ok {
				logf("the Listener is gone after %s, before the agent connected", time.Since(start))
				return 1
			}
			switch f.typ {
			case cancelRequest, runnerShutdown, operatingSystemShutdown:
				logf("listener frame type %d after %s, before the agent connected", f.typ, time.Since(start))
				fmt.Println("worker-relay: cancelled before the executor started")
				return 1
			}
			early = append(early, f)
		}
	}
}
