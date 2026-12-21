package main

import (
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

// Copies of the test binary act as the shim (Runner.Worker) and as a fake
// stock Worker (Runner.Worker.stock), chosen by file name.
func TestMain(m *testing.M) {
	if os.Getenv("SHIM_TEST") == "1" {
		switch filepath.Base(os.Args[0]) {
		case "Runner.Worker":
			main()
		case "Runner.Worker.stock":
			fakeWorker()
		}
	}
	os.Exit(m.Run())
}

// fakeWorker reads the job and one control frame like Worker.cs, then exits
// with 100 + Canceled.
func fakeWorker() {
	in := os.NewFile(3, "in")
	typ, body, err := readFrame(in)
	if err != nil {
		os.Exit(2)
	}
	fmt.Printf("fake worker: type %d job %q\n", typ, decodeUTF16LE(body)[:12])
	runner, _ := os.ReadFile(filepath.Join(os.Getenv("RUNNER_ROOT"), ".runner"))
	_, jit := os.LookupEnv("ACTIONS_RUNNER_INPUT_JITCONFIG")
	fmt.Printf("fake worker: .runner %q, jitconfig set %v\n", runner, jit)
	typ, _, err = readFrame(in)
	if err != nil {
		os.Exit(2)
	}
	fmt.Printf("fake worker: control frame %d\n", typ)
	os.Exit(103)
}

func utf16le(s string) []byte {
	u := utf16.Encode([]rune(s))
	b := make([]byte, 2*len(u))
	for i, v := range u {
		binary.LittleEndian.PutUint16(b[2*i:], v)
	}
	return b
}

func jobBody(exp int64) []byte {
	enc := base64.RawURLEncoding.EncodeToString
	jwt := enc([]byte(`{"alg":"none"}`)) + "." +
		enc([]byte(fmt.Sprintf(`{"iat":1000,"nbf":1000,"exp":%d,"orch_id":"x"}`, exp))) + ".sig"
	return utf16le(`{"messageType":"PipelineAgentJobRequest","resources":{"endpoints":[` +
		`{"name":"SystemVssConnection","authorization":{"scheme":"OAuth","parameters":{"AccessToken":"` + jwt + `"}}}]}}`)
}

func TestTokenClaims(t *testing.T) {
	c, err := tokenClaims(jobBody(4600))
	if err != nil || c["iat"] != 1000 || c["exp"] != 4600 {
		t.Fatalf("claims %v, err %v", c, err)
	}
}

// copies returns a directory holding the test binary as Runner.Worker and
// Runner.Worker.stock.
func copies(t *testing.T) string {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	data, err := os.ReadFile(self)
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range []string{"Runner.Worker", "Runner.Worker.stock"} {
		if err := os.WriteFile(filepath.Join(dir, n), data, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func runShim(t *testing.T, env []string, frames ...[]byte) (string, int) {
	t.Helper()
	dir := copies(t)
	shimIn, listenerOut, _ := os.Pipe()
	listenerIn, shimOut, _ := os.Pipe()
	cmd := exec.Command(filepath.Join(dir, "Runner.Worker"), "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{shimIn, shimOut}
	cmd.Env = append(append(os.Environ(), "SHIM_TEST=1"), env...)
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	shimIn.Close()
	shimOut.Close()
	go io.Copy(io.Discard, listenerIn) //nolint:errcheck
	for _, f := range frames {
		listenerOut.Write(f) //nolint:errcheck
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }() //nolint:errcheck
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		cmd.Process.Kill() //nolint:errcheck
		t.Fatalf("shim hung; output:\n%s", out.String())
	}
	listenerOut.Close()
	return out.String(), cmd.ProcessState.ExitCode()
}

func frame(typ int32, body []byte) []byte {
	var b strings.Builder
	var hdr [8]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(typ))
	binary.LittleEndian.PutUint32(hdr[4:8], uint32(len(body)))
	b.Write(hdr[:])
	b.Write(body)
	return []byte(b.String())
}

func TestPassthrough(t *testing.T) {
	exp := time.Now().Unix() + 3600
	out, code := runShim(t, []string{"WORKER_SHIM_MODE="}, frame(1, jobBody(exp)), frame(2, nil))
	if code != 103 {
		t.Fatalf("exit %d, want 103; output:\n%s", code, out)
	}
	for _, want := range []string{`job "{\"messageTyp"`, "control frame 2", "exp-now=", "relaying frame type 2"} {
		if !strings.Contains(out, want) {
			t.Errorf("output lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, ".sig") {
		t.Errorf("token leaked into output:\n%s", out)
	}
}

func TestFailFast(t *testing.T) {
	out, code := runShim(t, []string{"WORKER_SHIM_MODE=fail-fast"}, frame(1, jobBody(time.Now().Unix()+60)))
	if code != 1 || !strings.Contains(out, "fail-fast test mode") || strings.Contains(out, "fake worker") {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
}

func agentEnv(t *testing.T) []string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()
	return []string{"WORKER_SHIM_LISTEN=" + addr, "WORKER_SHIM_TOKEN_FILE=" + filepath.Join(t.TempDir(), "token")}
}

func TestAgent(t *testing.T) {
	common := agentEnv(t)
	agentRoot := filepath.Join(t.TempDir(), "agent-root")
	agent := exec.Command(filepath.Join(copies(t), "Runner.Worker"), "agent")
	agent.Env = append(append(os.Environ(), "SHIM_TEST=1", "RUNNER_ROOT="+agentRoot), common...)
	var agentLog strings.Builder
	agent.Stdout, agent.Stderr = &agentLog, &agentLog
	if err := agent.Start(); err != nil {
		t.Fatal(err)
	}
	defer agent.Process.Kill() //nolint:errcheck

	listenerRoot := t.TempDir()
	os.WriteFile(filepath.Join(listenerRoot, ".runner"), []byte(`{"agentName":"r1"}`), 0o600) //nolint:errcheck
	env := append([]string{"WORKER_SHIM_MODE=agent", "RUNNER_ROOT=" + listenerRoot,
		"ACTIONS_RUNNER_INPUT_JITCONFIG=registration-secret"}, common...)
	out, code := runShim(t, env, frame(1, jobBody(time.Now().Unix()+3600)), frame(2, nil))
	agent.Wait() //nolint:errcheck
	if code != 103 {
		t.Fatalf("exit %d, want 103; shim:\n%s\nagent:\n%s", code, out, agentLog.String())
	}
	for _, want := range []string{`job "{\"messageTyp"`, `.runner "{\"agentName\":\"r1\"}", jitconfig set false`,
		"control frame 2", "agent 127.0.0.1:", "remote Worker exited 103"} {
		if !strings.Contains(out, want) {
			t.Errorf("shim output lacks %q:\n%s", want, out)
		}
	}
	for _, s := range []string{".sig", "registration-secret"} {
		if strings.Contains(out, s) || strings.Contains(agentLog.String(), s) {
			t.Errorf("%q leaked into output", s)
		}
	}
}

func TestAgentMissing(t *testing.T) {
	root := t.TempDir()
	os.WriteFile(filepath.Join(root, ".runner"), []byte(`{}`), 0o600) //nolint:errcheck
	env := append([]string{"WORKER_SHIM_MODE=agent", "RUNNER_ROOT=" + root, "WORKER_SHIM_AGENT_TIMEOUT=300ms"}, agentEnv(t)...)
	out, code := runShim(t, env, frame(1, jobBody(time.Now().Unix()+60)))
	if code != 1 || !strings.Contains(out, "worker-shim: executor unavailable: no agent within 300ms") {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
}
