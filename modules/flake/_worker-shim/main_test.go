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

func runShim(t *testing.T, env string, frames ...[]byte) (string, int) {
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
	shimIn, listenerOut, _ := os.Pipe()
	listenerIn, shimOut, _ := os.Pipe()
	cmd := exec.Command(filepath.Join(dir, "Runner.Worker"), "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{shimIn, shimOut}
	cmd.Env = append(os.Environ(), "SHIM_TEST=1", env)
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
	out, code := runShim(t, "WORKER_SHIM_MODE=", frame(1, jobBody(exp)), frame(2, nil))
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
	out, code := runShim(t, "WORKER_SHIM_MODE=fail-fast", frame(1, jobBody(time.Now().Unix()+60)))
	if code != 1 || !strings.Contains(out, "fail-fast test mode") || strings.Contains(out, "fake worker") {
		t.Fatalf("exit %d; output:\n%s", code, out)
	}
}
