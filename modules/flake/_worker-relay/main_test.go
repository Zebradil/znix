package main

import (
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

// Copies of the test binary act as the relay (Runner.Worker) and as a fake
// stock Worker (Runner.Worker.stock), chosen by file name.
func TestMain(m *testing.M) {
	if os.Getenv("RELAY_TEST") == "1" {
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
	fmt.Printf("fake worker: args %q\n", os.Args[1:])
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

func runRelay(t *testing.T, env []string, frames ...[]byte) (string, int) {
	t.Helper()
	dir := copies(t)
	relayIn, listenerOut, _ := os.Pipe()
	listenerIn, relayOut, _ := os.Pipe()
	cmd := exec.Command(filepath.Join(dir, "Runner.Worker"), "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{relayIn, relayOut}
	cmd.Env = append(append(os.Environ(), "RELAY_TEST=1"), env...)
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	relayIn.Close()
	relayOut.Close()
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
		t.Fatalf("relay hung; output:\n%s", out.String())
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

// Unset mode must leave the job to the stock Worker as the Listener would run
// it: same argv tail, environment and pipe fds.
func TestStock(t *testing.T) {
	out, code := runRelay(t, []string{"WORKER_RELAY_MODE=", "ACTIONS_RUNNER_INPUT_JITCONFIG=x"},
		frame(1, jobBody(time.Now().Unix()+3600)), frame(2, nil))
	if code != 103 {
		t.Fatalf("exit %d, want 103; output:\n%s", code, out)
	}
	for _, want := range []string{`args ["spawnclient" "3" "4"]`, `job "{\"messageTyp"`, "jitconfig set true", "control frame 2"} {
		if !strings.Contains(out, want) {
			t.Errorf("output lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "worker-relay") {
		t.Errorf("relay ran instead of the stock Worker:\n%s", out)
	}
}

// The Listener may close its pipes while the relay still writes to them.
func TestClosedStdout(t *testing.T) {
	dir := copies(t)
	relayIn, listenerOut, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	r.Close()
	cmd := exec.Command(filepath.Join(dir, "Runner.Worker"), "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{relayIn, w}
	cmd.Env = append(os.Environ(), "RELAY_TEST=1", "WORKER_RELAY_MODE=Executor")
	cmd.Stdout, cmd.Stderr = w, w
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	relayIn.Close()
	w.Close()
	listenerOut.Write(frame(1, jobBody(time.Now().Unix()+60))) //nolint:errcheck
	defer listenerOut.Close()
	cmd.Wait() //nolint:errcheck
	if cmd.ProcessState.ExitCode() != 1 {
		t.Errorf("relay %v, want exit 1 after its writes failed", cmd.ProcessState)
	}
}

func TestUnknownMode(t *testing.T) {
	out, code := runRelay(t, []string{"WORKER_RELAY_MODE=Executor"}, frame(1, jobBody(time.Now().Unix()+60)))
	if code != 1 || !strings.Contains(out, `worker-relay: executor unavailable: unknown WORKER_RELAY_MODE "Executor"`) ||
		strings.Contains(out, "fake worker") {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
}
