package main

// Remote Worker. WORKER_SHIM_MODE=agent hands the job to `Runner.Worker agent`
// in a native sidecar over loopback TCP; WORKER_SHIM_MODE=executor hands it to
// the same agent in a pod the shim creates (executor.go), over TLS. The agent
// runs the stock Worker and streams its output and exit code back. Frames on
// the connection use the pipe framing: the Listener's types 1 to 4 pass
// through unchanged, the types below are ours.

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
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

func envDuration(name string, def time.Duration) time.Duration {
	if d, err := time.ParseDuration(os.Getenv(name)); err == nil {
		return d
	}
	return def
}

func agentAddr() string { return env("WORKER_SHIM_LISTEN", "127.0.0.1:7171") }
func tokenFile() string { return env("WORKER_SHIM_TOKEN_FILE", "/run/worker-shim/token") }

// keepAlive lets either side notice an idle peer that vanished (a node or
// network failure) within about 30 s instead of the kernel's two hours.
var keepAlive = net.KeepAliveConfig{Enable: true, Idle: 15 * time.Second, Interval: 5 * time.Second, Count: 3}

func listen(addr string) (*net.TCPListener, error) {
	ln, err := (&net.ListenConfig{KeepAliveConfig: keepAlive}).Listen(context.Background(), "tcp", addr)
	if err != nil {
		return nil, err
	}
	return ln.(*net.TCPListener), nil
}

func newToken() string {
	var raw [32]byte
	rand.Read(raw[:]) //nolint:errcheck // never fails on Linux
	return hex.EncodeToString(raw[:])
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

// fail reports a job that cannot reach a Worker. The Listener posts this
// process's output as the failure annotation when the exit code is outside
// 100..105, so nothing on this path may carry the token, the pin, env values
// or a pod spec.
func fail(start time.Time, format string, args ...any) int {
	fmt.Printf("worker-shim: executor unavailable: "+format+"\n", args...)
	logf("executor unavailable after %s: "+format, append([]any{time.Since(start)}, args...)...)
	return 1
}

// acceptAgent returns the first connection that presents the token and closes
// ln. wrap, when set, layers TLS over each accepted connection.
func acceptAgent(ln *net.TCPListener, wrap func(net.Conn) net.Conn, token string, deadline time.Time) (net.Conn, error) {
	defer ln.Close()
	ln.SetDeadline(deadline) //nolint:errcheck
	for {
		c, err := ln.Accept()
		if err != nil {
			return nil, err
		}
		if wrap != nil {
			c = wrap(c)
		}
		// Also bounds the TLS handshake, which runs inside the first read.
		c.SetReadDeadline(time.Now().Add(5 * time.Second)) //nolint:errcheck
		t, b, err := readFrame(c)
		if err != nil || t != msgHello || subtle.ConstantTimeCompare(b, []byte(token)) != 1 {
			logf("rejected a connection from %s", c.RemoteAddr())
			c.Close()
			continue
		}
		c.SetReadDeadline(time.Time{}) //nolint:errcheck
		return c, nil
	}
}

// toAgent hands the job to the sidecar agent, which finds the token in a
// volume both containers mount.
func toAgent(in *os.File, typ int32, body []byte, start time.Time) int {
	runnerFile, err := os.ReadFile(filepath.Join(os.Getenv("RUNNER_ROOT"), ".runner"))
	if err != nil {
		return fail(start, "read .runner: %v", err)
	}
	ln, err := listen(agentAddr())
	if err != nil {
		return fail(start, "listen: %v", err)
	}
	token := newToken()
	tf := tokenFile()
	if err := os.WriteFile(tf+".tmp", []byte(token), 0o600); err != nil {
		ln.Close()
		return fail(start, "write token: %v", err)
	}
	if err := os.Rename(tf+".tmp", tf); err != nil {
		ln.Close()
		return fail(start, "write token: %v", err)
	}
	defer os.Remove(tf)
	wait := envDuration("WORKER_SHIM_AGENT_TIMEOUT", 60*time.Second)
	conn, err := acceptAgent(ln, nil, token, start.Add(wait))
	if err != nil {
		return fail(start, "no agent within %s: %v", wait, err)
	}
	os.Remove(tf)
	return relay(conn, in, runnerFile, typ, body, start)
}

// relay sends the setup and the job to a connected agent and relays until the
// remote Worker exits. Everything from the agent is untrusted: unknown frame
// types are dropped.
func relay(conn net.Conn, in *os.File, runnerFile []byte, typ int32, body []byte, start time.Time) int {
	defer conn.Close()
	logf("agent %s connected after %s", conn.RemoteAddr(), time.Since(start))

	s, _ := json.Marshal(setup{Env: shimEnv(), Runner: runnerFile})
	if err := writeFrame(conn, msgSetup, s); err != nil {
		return fail(start, "send setup: %v", err)
	}
	if err := writeFrame(conn, typ, body); err != nil {
		return fail(start, "send job: %v", err)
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
			return fail(start, "connection lost: %v", err)
		}
		switch t {
		case msgStdout:
			os.Stdout.Write(b) //nolint:errcheck
		case msgStderr:
			os.Stderr.Write(b) //nolint:errcheck
		case msgExit:
			code, err := strconv.Atoi(string(b))
			if err != nil {
				return fail(start, "bad exit code from the agent")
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

var errPin = errors.New("shim certificate does not match WORKER_SHIM_PIN")

// dialPinned dials the shim over TLS and trusts only the certificate whose
// SHA-256 is pin: the shim makes a self-signed one per job and passes its pin
// in the executor pod's env. It retries while the shim is unreachable, for up
// to wait, but not after a pin mismatch.
func dialPinned(addr, pin string, wait time.Duration) (net.Conn, error) {
	cfg := &tls.Config{
		MinVersion:         tls.VersionTLS13,
		InsecureSkipVerify: true, //nolint:gosec // VerifyPeerCertificate checks the pin instead
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) == 0 {
				return errPin
			}
			sum := sha256.Sum256(raw[0])
			if subtle.ConstantTimeCompare([]byte(hex.EncodeToString(sum[:])), []byte(pin)) != 1 {
				return errPin
			}
			return nil
		},
	}
	d := &net.Dialer{Timeout: 5 * time.Second, KeepAliveConfig: keepAlive}
	deadline := time.Now().Add(wait)
	backoff := 50 * time.Millisecond
	for {
		conn, err := tls.DialWithDialer(d, "tcp", addr, cfg)
		if err == nil {
			return conn, nil
		}
		if errors.Is(err, errPin) || time.Now().Add(backoff).After(deadline) {
			return nil, err
		}
		time.Sleep(backoff)
		backoff = min(2*backoff, time.Second)
	}
}

// dialShim connects to the shim and returns the token to present: in an
// executor pod both come from the env, in the sidecar the token comes from the
// file the shim writes after acquiring a job.
func dialShim() (net.Conn, []byte, error) {
	if addr := os.Getenv("WORKER_SHIM_CONNECT"); addr != "" {
		token, pin := os.Getenv("WORKER_SHIM_TOKEN"), os.Getenv("WORKER_SHIM_PIN")
		if token == "" || pin == "" {
			return nil, nil, errors.New("WORKER_SHIM_TOKEN or WORKER_SHIM_PIN unset")
		}
		conn, err := dialPinned(addr, pin, 60*time.Second)
		return conn, []byte(token), err
	}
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
	d := &net.Dialer{KeepAliveConfig: keepAlive}
	var err error
	for i := 0; i < 100; i++ {
		var conn net.Conn
		if conn, err = d.Dial("tcp", agentAddr()); err == nil {
			return conn, token, nil
		}
		time.Sleep(50 * time.Millisecond)
	}
	return nil, nil, err
}

// agent serves one job: it connects to the shim and runs the stock Worker next
// to this binary under its own RUNNER_ROOT.
func agent() int {
	start := time.Now()
	conn, token, err := dialShim()
	if err != nil {
		logf("agent: connect: %v", err)
		return 1
	}
	defer conn.Close()
	connected := time.Now()
	logf("agent: connected after %s", connected.Sub(start))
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
