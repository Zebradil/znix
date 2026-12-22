package main

import (
	"bytes"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const ownPodJSON = `{
  "apiVersion": "v1", "kind": "Pod",
  "metadata": {"name": "runner-abc", "namespace": "ns1", "uid": "uid-1", "labels": {"app": "runner"}},
  "spec": {
    "serviceAccountName": "runner", "shareProcessNamespace": true, "nodeName": "n1",
    "securityContext": {"fsGroup": 1001}, "priorityClassName": "low",
    "tolerations": [{"key": "k", "operator": "Exists"}],
    "initContainers": [{"name": "init", "image": "busybox"}],
    "containers": [
      {"name": "runner", "image": "img:1", "imagePullPolicy": "IfNotPresent", "workingDir": "/w",
       "securityContext": {"runAsUser": 1001}, "command": ["/run.sh"],
       "env": [{"name": "ACTIONS_RUNNER_INPUT_JITCONFIG", "value": "registration-secret"}, {"name": "X", "value": "y"}],
       "resources": {"requests": {"cpu": "1"}},
       "volumeMounts": [{"name": "work", "mountPath": "/w"}, {"name": "runner-secret", "mountPath": "/s"},
         {"name": "kube-api-access-x", "mountPath": "/var/run/secrets/kubernetes.io/serviceaccount", "readOnly": true}]},
      {"name": "meter", "image": "meter:1", "volumeMounts": [{"name": "meter-secret", "mountPath": "/m"}]}
    ],
    "volumes": [{"name": "work", "emptyDir": {}},
      {"name": "runner-secret", "secret": {"secretName": "runner-s"}},
      {"name": "meter-secret", "secret": {"secretName": "meter-s"}},
      {"name": "kube-api-access-x", "projected": {"sources": [{"serviceAccountToken": {"path": "token"}},
        {"configMap": {"name": "kube-root-ca.crt"}}]}}]
  },
  "status": {"podIP": "127.0.0.1"}
}`

type builtPod struct {
	Metadata struct {
		GenerateName    string
		Labels          map[string]string
		OwnerReferences json.RawMessage
	}
	Spec struct {
		RestartPolicy                string
		AutomountServiceAccountToken *bool
		ServiceAccountName           string
		ShareProcessNamespace        *bool
		NodeName                     string
		InitContainers               []any
		SecurityContext              map[string]any
		Volumes                      []struct{ Name string }
		Containers                   []struct {
			Name, Image  string
			Command      []string
			Env          []struct{ Name, Value string }
			Resources    json.RawMessage
			VolumeMounts []struct{ Name string }
		}
	}
}

func TestExecutorPod(t *testing.T) {
	var own map[string]any
	d := json.NewDecoder(strings.NewReader(ownPodJSON))
	d.UseNumber()
	if err := d.Decode(&own); err != nil {
		t.Fatal(err)
	}
	pod, err := executorPod(own, executorParams{
		Container: "runner", Command: "/bin/Runner.Worker", Connect: "127.0.0.1:7171",
		Token: "tok", Pin: "pin", RunnerRoot: "/r",
		Resources: map[string]any{"limits": map[string]any{"cpu": "2"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(pod)
	var p builtPod
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"registration-secret", "kube-api-access", "serviceAccountToken", "/run.sh", "meter"} {
		if bytes.Contains(raw, []byte(s)) {
			t.Errorf("pod carries %q: %s", s, raw)
		}
	}
	if got := string(p.Metadata.OwnerReferences); got != `[{"apiVersion":"v1","kind":"Pod","name":"runner-abc","uid":"uid-1"}]` {
		t.Errorf("ownerReferences %s", got)
	}
	if p.Metadata.GenerateName != "runner-abc-exec-" || p.Metadata.Labels["worker-relay/runner-pod"] != "runner-abc" ||
		p.Metadata.Labels["app.kubernetes.io/name"] != "worker-relay-executor" || len(p.Metadata.Labels) != 2 {
		t.Errorf("metadata %+v", p.Metadata)
	}
	s := p.Spec
	if s.AutomountServiceAccountToken == nil || *s.AutomountServiceAccountToken || s.RestartPolicy != "Never" {
		t.Errorf("automount %v, restartPolicy %q", s.AutomountServiceAccountToken, s.RestartPolicy)
	}
	if s.ServiceAccountName != "" || s.ShareProcessNamespace != nil || s.NodeName != "" || s.InitContainers != nil {
		t.Errorf("copied a field it must not: %s", raw)
	}
	if fmt.Sprint(s.SecurityContext) != "map[fsGroup:1001]" || fmt.Sprint(s.Volumes) != "[{work} {runner-secret}]" {
		t.Errorf("securityContext %v, volumes %v", s.SecurityContext, s.Volumes)
	}
	if len(s.Containers) != 1 {
		t.Fatalf("containers %d", len(s.Containers))
	}
	c := s.Containers[0]
	if c.Name != "executor" || c.Image != "img:1" || fmt.Sprint(c.Command) != "[/bin/Runner.Worker agent]" {
		t.Errorf("container %+v", c)
	}
	if fmt.Sprint(c.Env) != "[{WORKER_RELAY_CONNECT 127.0.0.1:7171} {WORKER_RELAY_TOKEN tok} {WORKER_RELAY_PIN pin} {RUNNER_ROOT /r}]" {
		t.Errorf("env %v", c.Env)
	}
	if string(c.Resources) != `{"limits":{"cpu":"2"}}` || fmt.Sprint(c.VolumeMounts) != "[{work} {runner-secret}]" {
		t.Errorf("resources %s, mounts %v", c.Resources, c.VolumeMounts)
	}
}

func TestExecutorPodMeter(t *testing.T) {
	var own map[string]any
	if err := json.Unmarshal([]byte(ownPodJSON), &own); err != nil {
		t.Fatal(err)
	}
	pod, err := executorPod(own, executorParams{Container: "runner", Command: "/bin/Runner.Worker",
		Meter: map[string]any{"requests": map[string]any{"memory": "32Mi"}}})
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(pod["spec"])
	var s struct {
		ShareProcessNamespace *bool
		InitContainers        []map[string]any
		Containers            []map[string]any
	}
	if err := json.Unmarshal(raw, &s); err != nil {
		t.Fatal(err)
	}
	if s.ShareProcessNamespace == nil || !*s.ShareProcessNamespace || len(s.InitContainers) != 1 {
		t.Fatalf("spec %s", raw)
	}
	m := s.InitContainers[0]
	if m["name"] != "job-meter" || m["restartPolicy"] != "Always" || m["image"] != "img:1" ||
		fmt.Sprint(m["command"]) != "[job-meter]" || fmt.Sprint(m["resources"]) != "map[requests:map[memory:32Mi]]" {
		t.Errorf("sidecar %v", m)
	}
	if fmt.Sprint(m["securityContext"]) != fmt.Sprint(s.Containers[0]["securityContext"]) || m["securityContext"] == nil {
		t.Errorf("sidecar securityContext %v, executor %v", m["securityContext"], s.Containers[0]["securityContext"])
	}
	if m["env"] != nil || m["volumeMounts"] != nil {
		t.Errorf("sidecar carries env or mounts: %v", m)
	}
}

func TestTrimName(t *testing.T) {
	if got := trimName(strings.Repeat("a", 49)+"-bcd", 50); got != strings.Repeat("a", 49) {
		t.Errorf("trimName %q", got)
	}
}

func TestClassify(t *testing.T) {
	for _, tc := range []struct{ status, terminal, unsched string }{
		{`{"phase":"Pending","containerStatuses":[{"name":"executor","state":{"waiting":{"reason":"ImagePullBackOff","message":"Back-off pulling image \"img:1\""}}}]}`,
			`container executor: ImagePullBackOff: Back-off pulling image "img:1"`, ""},
		{`{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"0/3 nodes are available:\n 3 Insufficient cpu."}]}`,
			"", "0/3 nodes are available: 3 Insufficient cpu."},
		{`{"phase":"Pending","containerStatuses":[{"name":"executor","state":{"waiting":{"reason":"ContainerCreating"}}}]}`, "", ""},
		{`{"phase":"Running","containerStatuses":[{"name":"executor","state":{"terminated":{"reason":"Error","exitCode":1}}}]}`,
			"container executor terminated: Error, exit code 1", ""},
		{`{"phase":"Failed"}`, "pod phase Failed", ""},
	} {
		var st podStatus
		if err := json.Unmarshal([]byte(tc.status), &st); err != nil {
			t.Fatal(err)
		}
		if term, unsched := classify(st); term != tc.terminal || unsched != tc.unsched {
			t.Errorf("classify(%s) = %q, %q", tc.status, term, unsched)
		}
	}
}

func TestPodWatch(t *testing.T) {
	var log strings.Builder
	logSink = &log
	defer func() { logSink = os.Stderr }()
	w := &podWatch{start: time.Now(), ln: io.NopCloser(nil), running: map[string]bool{}}
	for _, ev := range []string{
		`{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"0/3 nodes"}]}`,
		`{"phase":"Running","podIP":"10.0.0.7","conditions":[{"type":"PodScheduled","status":"True"}],"containerStatuses":[{"name":"executor","state":{"running":{}}}]}`,
	} {
		var st podStatus
		if err := json.Unmarshal([]byte(ev), &st); err != nil {
			t.Fatal(err)
		}
		w.observe("MODIFIED", st)
	}
	if term, unsched := w.reasons(); term != "" || unsched != "" {
		t.Errorf("reasons after scheduling: %q, %q", term, unsched)
	}
	if ip := w.agentIP(); !ip.Equal(net.IPv4(10, 0, 0, 7)) {
		t.Errorf("agentIP %v", ip)
	}
	for _, want := range []string{"executor scheduled after", "executor container executor running after"} {
		if !strings.Contains(log.String(), want) {
			t.Errorf("log lacks %q:\n%s", want, log.String())
		}
	}
}

func TestDialPinned(t *testing.T) {
	cert, pin, err := selfSigned()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() { c.(*tls.Conn).Handshake(); c.Close() }() //nolint:errcheck
		}
	}()
	begin := time.Now()
	if _, err := dialPinned(ln.Addr().String(), strings.Repeat("0", 64), 10*time.Second); !errors.Is(err, errPin) {
		t.Fatalf("wrong pin: err %v", err)
	}
	if time.Since(begin) > 2*time.Second {
		t.Errorf("wrong pin retried for %s", time.Since(begin))
	}
	conn, err := dialPinned(ln.Addr().String(), pin, 10*time.Second)
	if err != nil {
		t.Fatalf("right pin: %v", err)
	}
	conn.Close()
}

// agentListener returns a relay listener, its TLS config and a dial function
// for clients that skip the pin check.
func agentListener(t *testing.T) (*net.TCPListener, *tls.Config, func() *tls.Conn) {
	t.Helper()
	cert, _, err := selfSigned()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	dial := func() *tls.Conn {
		c, err := tls.Dial("tcp", ln.Addr().String(), &tls.Config{InsecureSkipVerify: true}) //nolint:gosec
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	return ln, &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{cert}}, dial
}

func TestAcceptAgentSlowPeer(t *testing.T) {
	ln, srv, dial := agentListener(t)
	silent, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer silent.Close()
	accepted := make(chan error, 1)
	go func() {
		c, err := acceptAgent(ln, srv, "tok", time.Now().Add(10*time.Second), func() net.IP { return nil })
		if err == nil {
			c.Close()
		}
		accepted <- err
	}()
	begin := time.Now()
	if err := writeFrame(dial(), msgHello, []byte("tok")); err != nil {
		t.Fatal(err)
	}
	if err := <-accepted; err != nil {
		t.Fatal(err)
	}
	if d := time.Since(begin); d > authTimeout/2 {
		t.Errorf("valid agent accepted after %s, behind the silent peer", d)
	}
}

func TestAcceptAgentOversizedHello(t *testing.T) {
	ln, srv, dial := agentListener(t)
	agentIP := func() net.IP { return net.IPv4(127, 0, 0, 1) }
	go acceptAgent(ln, srv, "tok", time.Now().Add(10*time.Second), agentIP) //nolint:errcheck
	c := dial()
	var hdr [8]byte
	binary.LittleEndian.PutUint32(hdr[0:4], msgHello)
	binary.LittleEndian.PutUint32(hdr[4:8], 1<<20)
	if _, err := c.Write(hdr[:]); err != nil {
		t.Fatal(err)
	}
	c.SetReadDeadline(time.Now().Add(authTimeout)) //nolint:errcheck
	begin := time.Now()
	_, err := c.Read(make([]byte, 1))
	var ne net.Error
	if err == nil || errors.As(err, &ne) && ne.Timeout() || time.Since(begin) > authTimeout/2 {
		t.Errorf("oversized hello not rejected at once: err %v after %s", err, time.Since(begin))
	}
}

// relayTo runs relay against an in-memory agent that answers the job with
// frames, and returns the exit code and what the relay wrote to stdout and
// stderr.
func relayTo(t *testing.T, frames ...[]byte) (int, string) {
	t.Helper()
	conn, agentEnd := net.Pipe()
	go func() {
		defer agentEnd.Close()
		readFrame(agentEnd) //nolint:errcheck // setup
		readFrame(agentEnd) //nolint:errcheck // job
		for _, f := range frames {
			if _, err := agentEnd.Write(f); err != nil {
				return
			}
		}
	}()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, stderr := os.Stdout, os.Stderr
	os.Stdout, os.Stderr = w, w
	defer func() { os.Stdout, os.Stderr = stdout, stderr }()
	out := make(chan string)
	go func() { b, _ := io.ReadAll(r); out <- string(b) }()
	listener := make(chan pipeFrame)
	close(listener)
	code := relay(conn, listener, nil, nil, newJobRequest, nil, time.Now())
	w.Close()
	return code, <-out
}

func TestRelayExitCodeRange(t *testing.T) {
	if code, out := relayTo(t, frame(msgExit, []byte("356"))); code != 1 || !strings.Contains(out, "bad exit code") {
		t.Errorf("exit %d; output:\n%s", code, out)
	}
}

func TestRelayOutputCap(t *testing.T) {
	chunk := bytes.Repeat([]byte("x"), 64<<10)
	var frames [][]byte
	for i := range 20 {
		frames = append(frames, frame(msgStdout+int32(i%2), chunk))
	}
	frames = append(frames, frame(msgStdout, []byte("late")), frame(msgExit, []byte("100")))
	code, out := relayTo(t, frames...)
	if code != 100 || strings.Count(out, "x") != maxOutput ||
		!strings.HasSuffix(out, fmt.Sprintf("\nworker-relay: output past %d bytes dropped\n", maxOutput)) {
		t.Errorf("exit %d, %d bytes of output ending %q", code, len(out), out[max(0, len(out)-80):])
	}
}

// Once the executor's IP is known, other peers are closed at once: before
// TLS, which would wait for their ClientHello, and without taking one of the
// maxPreAuth slots.
func TestAcceptAgentOtherIP(t *testing.T) {
	ln, srv, _ := agentListener(t)
	agentIP := func() net.IP { return net.IPv4(192, 0, 2, 1) }
	go acceptAgent(ln, srv, "tok", time.Now().Add(10*time.Second), agentIP) //nolint:errcheck
	begin := time.Now()
	for i := range maxPreAuth + 4 {
		c, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		c.SetReadDeadline(time.Now().Add(authTimeout)) //nolint:errcheck
		if _, err := c.Read(make([]byte, 1)); err != io.EOF {
			t.Fatalf("connection %d: read %v after %s, want EOF", i, err, time.Since(begin))
		}
	}
	if d := time.Since(begin); d > authTimeout/2 {
		t.Errorf("rejections took %s", d)
	}
}

type createdPod struct {
	Spec struct {
		Containers []struct {
			Command []string
			Env     []struct{ Name, Value string }
		}
	}
}

// fakeAPI serves the own pod, takes the executor pod's creation and answers
// the watch with one event of the given pod status. It returns the env that
// points the relay at it.
func fakeAPI(t *testing.T, status string, onCreate func(createdPod)) []string {
	t.Helper()
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer sa-token" {
			http.Error(w, `{"reason":"Unauthorized"}`, http.StatusUnauthorized)
			return
		}
		q := r.URL.Query()
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/namespaces/ns1/pods/runner-abc":
			io.WriteString(w, ownPodJSON) //nolint:errcheck
		case r.Method == http.MethodPost && r.URL.Path == "/api/v1/namespaces/ns1/pods":
			var p createdPod
			json.NewDecoder(r.Body).Decode(&p) //nolint:errcheck
			onCreate(p)
			w.WriteHeader(http.StatusCreated)
			io.WriteString(w, `{"metadata":{"name":"runner-abc-exec-x1","resourceVersion":"7"}}`) //nolint:errcheck
		case r.Method == http.MethodGet && r.URL.Path == "/api/v1/namespaces/ns1/pods" && q.Get("watch") == "true" &&
			q.Get("fieldSelector") == "metadata.name=runner-abc-exec-x1" && q.Get("resourceVersion") == "7":
			fmt.Fprintf(w, `{"type":"ADDED","object":{"metadata":{"resourceVersion":"8"},"status":%s}}`+"\n", status)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		default:
			http.Error(w, `{"reason":"NotFound"}`, http.StatusNotFound)
		}
	}))
	t.Cleanup(srv.Close)
	dir := t.TempDir()
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	for n, v := range map[string][]byte{"ca.crt": ca, "token": []byte("sa-token\n"), "namespace": []byte("ns1")} {
		if err := os.WriteFile(filepath.Join(dir, n), v, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	host, port, _ := net.SplitHostPort(srv.Listener.Addr().String())
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_, relayPort, _ := net.SplitHostPort(ln.Addr().String())
	ln.Close()
	root := t.TempDir()
	os.WriteFile(filepath.Join(root, ".runner"), []byte(`{"agentName":"r1"}`), 0o600) //nolint:errcheck
	return []string{"WORKER_RELAY_MODE=executor", "WORKER_RELAY_SA_DIR=" + dir, "HOSTNAME=runner-abc",
		"KUBERNETES_SERVICE_HOST=" + host, "KUBERNETES_SERVICE_PORT=" + port, "WORKER_RELAY_PORT=" + relayPort,
		"RUNNER_ROOT=" + root, "ACTIONS_RUNNER_INPUT_JITCONFIG=registration-secret"}
}

func secrets(p createdPod) []string {
	var out []string
	for _, e := range p.Spec.Containers[0].Env {
		if e.Name == "WORKER_RELAY_TOKEN" || e.Name == "WORKER_RELAY_PIN" {
			out = append(out, e.Value)
		}
	}
	return out
}

const runningPod = `{"phase":"Running","podIP":"127.0.0.1","conditions":[{"type":"PodScheduled","status":"True"}],` +
	`"containerStatuses":[{"name":"executor","state":{"running":{}}}]}`

// startAgent runs the executor's agent as the kubelet would, with extraEnv
// overriding the pod's env.
func startAgent(t *testing.T, p createdPod, log io.Writer, extraEnv ...string) *exec.Cmd {
	c := p.Spec.Containers[0]
	agent := exec.Command(c.Command[0], c.Command[1:]...)
	agent.Env = append(os.Environ(), "RELAY_TEST=1")
	for _, e := range c.Env {
		agent.Env = append(agent.Env, e.Name+"="+e.Value)
	}
	agent.Env = append(agent.Env, extraEnv...)
	agent.Stdout, agent.Stderr = log, log
	if err := agent.Start(); err != nil {
		t.Error(err)
	}
	return agent
}

func TestExecutor(t *testing.T) {
	var agent *exec.Cmd
	var agentLog strings.Builder
	var leaks []string
	env := fakeAPI(t, runningPod, func(p createdPod) {
		agent = startAgent(t, p, &agentLog)
		leaks = append(secrets(p), "registration-secret", ".sig")
	})
	// A frame that is not a cancel waits for the agent and follows the job.
	out, code := runRelay(t, env, frame(1, jobBody(time.Now().Unix()+3600)), frame(5, nil))
	if agent == nil {
		t.Fatalf("no executor pod created; exit %d, relay:\n%s", code, out)
	}
	agent.Wait() //nolint:errcheck
	if code != 103 {
		t.Fatalf("exit %d, want 103; relay:\n%s\nagent:\n%s", code, out, agentLog.String())
	}
	// The agent may connect before the watch delivers the pod's events, so
	// the startup log lines are TestPodWatch's.
	for _, want := range []string{"executor pod runner-abc-exec-x1 created after",
		`.runner "{\"agentName\":\"r1\"}", jitconfig set false`, "control frame 5", "remote Worker exited 103"} {
		if !strings.Contains(out, want) {
			t.Errorf("relay output lacks %q:\n%s", want, out)
		}
	}
	for _, s := range leaks {
		if strings.Contains(out, s) || strings.Contains(agentLog.String(), s) {
			t.Errorf("%q leaked into output", s)
		}
	}
}

func TestExecutorRunnerWriteFails(t *testing.T) {
	root := t.TempDir()
	if err := os.Mkdir(filepath.Join(root, ".runner"), 0o700); err != nil {
		t.Fatal(err)
	}
	var agent *exec.Cmd
	var agentLog strings.Builder
	env := fakeAPI(t, runningPod, func(p createdPod) { agent = startAgent(t, p, &agentLog, "RUNNER_ROOT="+root) })
	out, code := runRelay(t, env, frame(1, jobBody(time.Now().Unix()+60)))
	if agent == nil {
		t.Fatalf("no executor pod created; exit %d, relay:\n%s", code, out)
	}
	agent.Wait() //nolint:errcheck
	if code != 1 || agent.ProcessState.ExitCode() != 1 || !strings.Contains(out, "worker-relay agent: prepare RUNNER_ROOT: ") ||
		strings.Contains(out, "fake worker") {
		t.Fatalf("relay exit %d, agent exit %d; relay:\n%s\nagent:\n%s", code, agent.ProcessState.ExitCode(), out, agentLog.String())
	}
}

func TestExecutorCancelBeforeStart(t *testing.T) {
	env := fakeAPI(t, `{"phase":"Pending"}`, func(createdPod) {})
	out, code := runRelay(t, env, frame(1, jobBody(time.Now().Unix()+60)), frame(cancelRequest, nil))
	if code != 1 || !strings.Contains(out, "worker-relay: cancelled before the executor started\n") {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
}

func TestExecutorImagePullBackOff(t *testing.T) {
	var leaks []string
	env := fakeAPI(t, `{"phase":"Pending","containerStatuses":[{"name":"executor","state":`+
		`{"waiting":{"reason":"ImagePullBackOff","message":"Back-off pulling image"}}}]}`,
		func(p createdPod) { leaks = secrets(p) })
	out, code := runRelay(t, env, frame(1, jobBody(time.Now().Unix()+60)))
	want := "worker-relay: executor unavailable: executor pod runner-abc-exec-x1: container executor: ImagePullBackOff: Back-off pulling image\n"
	if code != 1 || !strings.HasPrefix(out, want) && !strings.Contains(out, "\n"+want) {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
	for _, s := range leaks {
		if strings.Contains(out, s) {
			t.Errorf("%q leaked into output", s)
		}
	}
}
