package main

// Remote Worker over TCP. WORKER_SHIM_MODE=agent makes the shim hand the job
// to `Runner.Worker agent`, which runs the stock Worker elsewhere (a native
// sidecar for now, a pod created after acquire later) and streams its output
// and exit code back. Frames on the TCP connection use the pipe framing: the
// Listener's types 1 to 4 pass through unchanged, the types below are ours.

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	msgHello  = 201 // agent to shim: the one-time token
	msgSetup  = 202 // shim to agent: setup JSON
	msgSignal = 203 // shim to agent: signal number for the Worker
	msgStdout = 210 // agent to shim: Worker output
	msgStderr = 211
	msgExit   = 212 // agent to shim: Worker exit code
)

type setup struct {
	Env    []string // the Listener's environment, as the shim inherited it
	Runner []byte   // {RUNNER_ROOT}/.runner
}

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

func agentAddr() string { return env("WORKER_SHIM_LISTEN", "127.0.0.1:7171") }
func tokenFile() string { return env("WORKER_SHIM_TOKEN_FILE", "/run/worker-shim/token") }
func agentWait() time.Duration {
	d, err := time.ParseDuration(env("WORKER_SHIM_AGENT_TIMEOUT", "60s"))
	if err != nil {
		return 60 * time.Second
	}
	return d
}

// shimEnv is the environment the Worker would get, without the runner's
// registration secret.
func shimEnv() []string {
	var out []string
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "ACTIONS_RUNNER_INPUT_JITCONFIG=") {
			out = append(out, kv)
		}
	}
	return out
}

// toAgent hands the job to the first agent that presents the token and relays
// until the Worker exits. Its output reaches GitHub as the failure annotation
// when the exit code is outside 100..105, so it never prints the token or env.
func toAgent(in *os.File, typ int32, body []byte, start time.Time) int {
	fail := func(format string, args ...any) int {
		fmt.Printf("worker-shim: executor unavailable: "+format+"\n", args...)
		logf("agent mode failed after %s: "+format, append([]any{time.Since(start)}, args...)...)
		return 1
	}
	runnerFile, err := os.ReadFile(filepath.Join(os.Getenv("RUNNER_ROOT"), ".runner"))
	if err != nil {
		return fail("read .runner: %v", err)
	}
	ln, err := net.Listen("tcp", agentAddr())
	if err != nil {
		return fail("listen: %v", err)
	}
	defer ln.Close()
	var raw [32]byte
	rand.Read(raw[:]) //nolint:errcheck // never fails on Linux
	token := hex.EncodeToString(raw[:])
	// shortcut: the token travels through a volume shared with the sidecar
	// agent; a broker hands it to an executor pod in the next spike step.
	tf := tokenFile()
	if err := os.WriteFile(tf+".tmp", []byte(token), 0o600); err != nil {
		return fail("write token: %v", err)
	}
	if err := os.Rename(tf+".tmp", tf); err != nil {
		return fail("write token: %v", err)
	}
	defer os.Remove(tf)

	ln.(*net.TCPListener).SetDeadline(start.Add(agentWait())) //nolint:errcheck
	var conn net.Conn
	for conn == nil {
		c, err := ln.Accept()
		if err != nil {
			return fail("no agent within %s: %v", agentWait(), err)
		}
		c.SetReadDeadline(time.Now().Add(5 * time.Second)) //nolint:errcheck
		t, b, err := readFrame(c)
		if err != nil || t != msgHello || subtle.ConstantTimeCompare(b, []byte(token)) != 1 {
			logf("rejected a connection from %s", c.RemoteAddr())
			c.Close()
			continue
		}
		c.SetReadDeadline(time.Time{}) //nolint:errcheck
		conn = c
	}
	ln.Close()
	os.Remove(tf)
	defer conn.Close()
	logf("agent %s connected after %s", conn.RemoteAddr(), time.Since(start))

	s, _ := json.Marshal(setup{Env: shimEnv(), Runner: runnerFile})
	if err := writeFrame(conn, msgSetup, s); err != nil {
		return fail("send setup: %v", err)
	}
	if err := writeFrame(conn, typ, body); err != nil {
		return fail("send job: %v", err)
	}
	go func() {
		for {
			t, b, err := readFrame(in)
			if err != nil {
				logf("listener pipe: %v", err)
				return
			}
			logf("relaying frame type %d (%d bytes) to the agent", t, len(b))
			if writeFrame(conn, t, b) != nil {
				return
			}
		}
	}()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		for s := range sigs {
			logf("forwarding %v to the agent", s)
			writeFrame(conn, msgSignal, []byte(strconv.Itoa(int(s.(syscall.Signal))))) //nolint:errcheck
		}
	}()
	for {
		t, b, err := readFrame(conn)
		if err != nil {
			return fail("connection lost: %v", err)
		}
		switch t {
		case msgStdout:
			os.Stdout.Write(b) //nolint:errcheck
		case msgStderr:
			os.Stderr.Write(b) //nolint:errcheck
		case msgExit:
			code, err := strconv.Atoi(string(b))
			if err != nil {
				return fail("bad exit code %q", b)
			}
			logf("remote Worker exited %d after %s", code, time.Since(start))
			return code
		}
	}
}

type frameWriter struct {
	w   io.Writer
	typ int32
}

func (f frameWriter) Write(p []byte) (int, error) {
	// One Write per frame: net.Conn serializes concurrent Writes.
	if err := writeFrame(f.w, f.typ, p); err != nil {
		return 0, err
	}
	return len(p), nil
}

// agent serves one job: it waits for the shim's token, connects, and runs the
// stock Worker next to this binary under its own RUNNER_ROOT.
func agent() int {
	start := time.Now()
	var token []byte
	for {
		b, err := os.ReadFile(tokenFile())
		if err == nil && len(b) > 0 {
			token = b
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	logf("agent: token found after %s", time.Since(start))
	var conn net.Conn
	var err error
	for i := 0; i < 100; i++ {
		if conn, err = net.Dial("tcp", agentAddr()); err == nil {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if err != nil {
		logf("agent: connect: %v", err)
		return 1
	}
	defer conn.Close()
	connected := time.Now()
	if err := writeFrame(conn, msgHello, token); err != nil {
		logf("agent: hello: %v", err)
		return 1
	}
	t, b, err := readFrame(conn)
	var s setup
	if err != nil || t != msgSetup || json.Unmarshal(b, &s) != nil {
		logf("agent: setup frame: type %d, error %v", t, err)
		return 1
	}
	jobType, job, err := readFrame(conn)
	if err != nil || jobType != newJobRequest {
		logf("agent: job frame: type %d, error %v", jobType, err)
		return 1
	}
	exit := func(code int) int {
		writeFrame(conn, msgExit, []byte(strconv.Itoa(code))) //nolint:errcheck
		return 0
	}
	root := os.Getenv("RUNNER_ROOT")
	if err := os.MkdirAll(root, 0o700); err == nil {
		err = os.WriteFile(filepath.Join(root, ".runner"), s.Runner, 0o600)
	}
	if err != nil {
		fmt.Fprintf(frameWriter{conn, msgStdout}, "worker-shim agent: prepare RUNNER_ROOT: %v\n", err)
		return exit(1)
	}
	workerEnv := []string{"RUNNER_ROOT=" + root}
	for _, kv := range s.Env {
		if !strings.HasPrefix(kv, "RUNNER_ROOT=") {
			workerEnv = append(workerEnv, kv)
		}
	}

	exe, err := os.Executable()
	if err != nil {
		fmt.Fprintf(frameWriter{conn, msgStdout}, "worker-shim agent: %v\n", err)
		return exit(1)
	}
	toWorker, workerIn, err1 := os.Pipe()
	fromWorker, workerOut, err2 := os.Pipe()
	if err := errors.Join(err1, err2); err != nil {
		fmt.Fprintf(frameWriter{conn, msgStdout}, "worker-shim agent: %v\n", err)
		return exit(1)
	}
	cmd := exec.Command(exe+".stock", "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{toWorker, workerOut}
	cmd.Env = workerEnv
	cmd.Stdout, cmd.Stderr = frameWriter{conn, msgStdout}, frameWriter{conn, msgStderr}
	cmd.SysProcAttr = sysProcAttr()
	runtime.LockOSThread()
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(frameWriter{conn, msgStdout}, "worker-shim agent: start stock Worker: %v\n", err)
		return exit(1)
	}
	toWorker.Close()
	workerOut.Close()
	go io.Copy(io.Discard, fromWorker) //nolint:errcheck // the Worker never writes here
	if err := writeFrame(workerIn, jobType, job); err != nil {
		logf("agent: relay job frame: %v", err)
	}
	logf("agent: stock Worker pid %d started %s after connect", cmd.Process.Pid, time.Since(connected))

	exited := make(chan struct{})
	go func() {
		for {
			t, b, err := readFrame(conn)
			if err != nil {
				select {
				case <-exited: // our own close after the exit code went out
				default:
					// The shim is gone, and with it the Listener's wait: stop the job.
					logf("agent: shim connection: %v; stopping the Worker", err)
					cmd.Process.Signal(syscall.SIGTERM) //nolint:errcheck
				}
				return
			}
			if t == msgSignal {
				if n, err := strconv.Atoi(string(b)); err == nil {
					logf("agent: signal %d from the shim", n)
					cmd.Process.Signal(syscall.Signal(n)) //nolint:errcheck
				}
				continue
			}
			logf("agent: relaying frame type %d (%d bytes)", t, len(b))
			if writeFrame(workerIn, t, b) != nil {
				return
			}
		}
	}()
	_ = cmd.Wait()
	close(exited)
	code := cmd.ProcessState.ExitCode()
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		code = 128 + int(ws.Signal())
	}
	logf("agent: stock Worker exited %d after %s", code, time.Since(connected))
	return exit(code)
}
