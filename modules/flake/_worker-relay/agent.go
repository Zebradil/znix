package main

// Both ends of the connection to the remote Worker. `Runner.Worker agent` runs
// in the executor pod (executor.go), dials out to the relay over TLS, runs the
// stock Worker and streams its output and exit code back. Frames on the connection use the pipe framing:
// the Listener's types 1 to 4 pass through unchanged, the types below are ours.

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
	"sync/atomic"
	"syscall"
	"time"
)

const (
	msgHello  = 201 // agent to relay: the one-time token
	msgSetup  = 202 // relay to agent: setup JSON
	msgSignal = 203 // relay to agent: signal number for the Worker
	msgStdout = 210 // agent to relay: Worker output
	msgStderr = 211
	msgExit   = 212 // agent to relay: Worker exit code
)

type setup struct {
	Env    []string // the Listener's environment, as the relay inherited it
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

// maxOutput caps the Worker output the relay passes on: the Listener keeps
// all of it in memory (actions/runner JobDispatcher.cs).
const maxOutput = 1 << 20

// keepAlive lets either side notice an idle peer that vanished (a node or
// network failure) within about 30 s instead of the kernel's two hours.
var keepAlive = net.KeepAliveConfig{Enable: true, Idle: 15 * time.Second, Interval: 5 * time.Second, Count: 3}

// userTimeout does the same for a peer that stops acknowledging writes (Linux
// only, sysproc_linux.go).
const userTimeout = 30 * time.Second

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

// relayEnv is the environment the Worker would get, without the runner's
// registration secret.
func relayEnv() []string {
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
	fmt.Printf("worker-relay: executor unavailable: "+format+"\n", args...)
	logf("executor unavailable after %s: "+format, append([]any{time.Since(start)}, args...)...)
	return 1
}

// Job code in any executor can reach the relay's port, so connections
// authenticate concurrently, each within authTimeout, at most maxPreAuth at a
// time, and read no more than a hello before they do: peers that never present
// the token hold up no one for long and cannot exhaust memory. Only
// maxRejectLogs rejections are logged one by one: the Listener keeps the
// relay's stderr in memory.
const (
	authTimeout   = 5 * time.Second
	maxPreAuth    = 16
	maxHello      = 256 // the token is 64 hex characters
	maxRejectLogs = 10
)

// acceptAgent returns the first TLS connection that presents the token and
// closes ln. The connection keeps deadline for the setup writes. Once agentIP
// returns the executor pod's IP, connections from any other address are
// closed before TLS and without taking a slot.
func acceptAgent(ln *net.TCPListener, srv *tls.Config, token string, deadline time.Time, agentIP func() net.IP) (net.Conn, error) {
	defer ln.Close()
	ln.SetDeadline(deadline) //nolint:errcheck
	won := make(chan net.Conn, 1)
	slots := make(chan struct{}, maxPreAuth)
	var rejected atomic.Int64
	reject := func(c net.Conn, why string) {
		if rejected.Add(1) <= maxRejectLogs {
			logf("rejected a connection from %s%s", c.RemoteAddr(), why)
		}
		c.Close()
	}
	defer func() {
		if n := rejected.Load(); n > maxRejectLogs {
			logf("rejected %d connections in all", n)
		}
	}()
	for {
		c, err := ln.Accept()
		select {
		case w := <-won:
			if c != nil {
				c.Close()
			}
			return w, nil
		default:
		}
		if err != nil {
			return nil, err
		}
		if ip := agentIP(); ip != nil && !ip.Equal(c.RemoteAddr().(*net.TCPAddr).IP) {
			reject(c, ": not the executor pod")
			continue
		}
		select {
		case slots <- struct{}{}:
		default:
			reject(c, fmt.Sprintf(": %d already authenticating", maxPreAuth))
			continue
		}
		go func() {
			defer func() { <-slots }()
			tc := tls.Server(c, srv)
			// Also bounds the TLS handshake, which runs inside the first read.
			d := time.Now().Add(authTimeout)
			if deadline.Before(d) {
				d = deadline
			}
			tc.SetDeadline(d) //nolint:errcheck
			t, b, err := readFrameMax(tc, maxHello)
			if err == nil && t == msgHello && subtle.ConstantTimeCompare(b, []byte(token)) == 1 {
				tc.SetDeadline(deadline) //nolint:errcheck
				rc, err := c.(*net.TCPConn).SyscallConn()
				if err == nil {
					err = tcpUserTimeout("", "", rc)
				}
				if err != nil {
					logf("agent connection: TCP_USER_TIMEOUT: %v", err)
				}
				select {
				case won <- tc:
					ln.Close() // ends the Accept the loop waits in
					return
				default:
				}
			}
			reject(tc, "")
		}()
	}
}

// relay sends the setup and the job to a connected agent and relays until the
// remote Worker exits. Everything from the agent is untrusted: unknown frame
// types are dropped. The Listener's frames that arrived before the agent, early,
// go out right after the job.
func relay(conn net.Conn, listener <-chan pipeFrame, early []pipeFrame, runnerFile []byte, typ int32, body []byte, start time.Time) int {
	defer conn.Close()
	logf("agent %s connected after %s", conn.RemoteAddr(), time.Since(start))

	s, _ := json.Marshal(setup{Env: relayEnv(), Runner: runnerFile})
	if err := writeFrame(conn, msgSetup, s); err != nil {
		return fail(start, "send setup: %v", err)
	}
	if err := writeFrame(conn, typ, body); err != nil {
		return fail(start, "send job: %v", err)
	}
	// The job may run for hours; keepalive detects a lost agent from here on.
	conn.SetDeadline(time.Time{}) //nolint:errcheck
	go func() {
		forward := func(f pipeFrame) error {
			logf("relaying frame type %d (%d bytes) to the agent", f.typ, len(f.body))
			return writeFrame(conn, f.typ, f.body)
		}
		for _, f := range early {
			if forward(f) != nil {
				return
			}
		}
		for f := range listener {
			if forward(f) != nil {
				return
			}
		}
	}()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(sigs)
	go func() {
		for s := range sigs {
			logf("forwarding %v to the agent", s)
			writeFrame(conn, msgSignal, []byte(strconv.Itoa(int(s.(syscall.Signal))))) //nolint:errcheck
		}
	}()
	forwarded, truncated := 0, false
	for {
		t, b, err := readFrame(conn)
		if err != nil {
			return fail(start, "connection lost: %v", err)
		}
		switch t {
		case msgStdout, msgStderr:
			if truncated {
				continue
			}
			w := os.Stdout
			if t == msgStderr {
				w = os.Stderr
			}
			keep := min(len(b), maxOutput-forwarded)
			w.Write(b[:keep]) //nolint:errcheck
			forwarded += keep
			if keep < len(b) {
				truncated = true
				fmt.Printf("\nworker-relay: output past %d bytes dropped\n", maxOutput)
			}
		case msgExit:
			// os.Exit keeps the low 8 bits, which would turn 356 into 100.
			code, err := strconv.Atoi(string(b))
			if err != nil || code < 0 || code > 255 {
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

var errPin = errors.New("relay certificate does not match WORKER_RELAY_PIN")

// dialPinned dials the relay over TLS and trusts only the certificate whose
// SHA-256 is pin: the relay makes a self-signed one per job and passes its pin
// in the executor pod's env. It retries while the relay is unreachable, for up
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
	d := &net.Dialer{Timeout: 5 * time.Second, KeepAliveConfig: keepAlive, Control: tcpUserTimeout}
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

// dialRelay connects to the relay and returns the token to present; the
// executor pod's env carries both.
func dialRelay() (net.Conn, []byte, error) {
	addr, token, pin := os.Getenv("WORKER_RELAY_CONNECT"), os.Getenv("WORKER_RELAY_TOKEN"), os.Getenv("WORKER_RELAY_PIN")
	if addr == "" || token == "" || pin == "" {
		return nil, nil, errors.New("WORKER_RELAY_CONNECT, WORKER_RELAY_TOKEN or WORKER_RELAY_PIN unset")
	}
	conn, err := dialPinned(addr, pin, 60*time.Second)
	return conn, []byte(token), err
}

// killGrace is how long a Worker gets to finish its job after the relay is
// gone; nobody waits for its result then.
const killGrace = 30 * time.Second

// agent serves one job: it connects to the relay and runs the stock Worker next
// to this binary under its own RUNNER_ROOT.
func agent() int {
	start := time.Now()
	conn, token, err := dialRelay()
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
	var lost atomic.Bool
	// exit sends the job's exit code to the relay. The agent's own exit code
	// is 0 only when the relay got it.
	exit := func(code int) int {
		if writeFrame(conn, msgExit, []byte(strconv.Itoa(code))) != nil || lost.Load() {
			return 1
		}
		return 0
	}
	failf := func(format string, args ...any) int {
		fmt.Fprintf(frameWriter{conn, msgStdout}, "worker-relay agent: "+format+"\n", args...)
		exit(1)
		return 1
	}
	root := os.Getenv("RUNNER_ROOT")
	err = os.MkdirAll(root, 0o700)
	if err == nil {
		err = os.WriteFile(filepath.Join(root, ".runner"), s.Runner, 0o600)
	}
	if err != nil {
		return failf("prepare RUNNER_ROOT: %v", err)
	}
	workerEnv := []string{"RUNNER_ROOT=" + root}
	for _, kv := range s.Env {
		if !strings.HasPrefix(kv, "RUNNER_ROOT=") {
			workerEnv = append(workerEnv, kv)
		}
	}

	exe, err := os.Executable()
	if err != nil {
		return failf("%v", err)
	}
	toWorker, workerIn, err1 := os.Pipe()
	fromWorker, workerOut, err2 := os.Pipe()
	if err := errors.Join(err1, err2); err != nil {
		return failf("%v", err)
	}
	cmd := exec.Command(exe+".stock", "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{toWorker, workerOut}
	cmd.Env = workerEnv
	cmd.Stdout, cmd.Stderr = frameWriter{conn, msgStdout}, frameWriter{conn, msgStderr}
	cmd.SysProcAttr = sysProcAttr()
	// A job process that inherited the Worker's stdout or stderr must not keep
	// Wait, and with it the agent, from returning after the Worker exits.
	cmd.WaitDelay = 10 * time.Second
	runtime.LockOSThread()
	if err := cmd.Start(); err != nil {
		return failf("start stock Worker: %v", err)
	}
	toWorker.Close()
	workerOut.Close()
	go io.Copy(io.Discard, fromWorker) //nolint:errcheck // the Worker never writes here
	// The Worker's frames go through a queue: a Worker that stops reading its
	// pipe must not stall the connection reader, which notices a lost relay.
	queue := make(chan pipeFrame, 16)
	queue <- pipeFrame{jobType, job}
	go func() {
		for f := range queue {
			if err := writeFrame(workerIn, f.typ, f.body); err != nil {
				logf("agent: frame type %d to the Worker: %v", f.typ, err)
				return
			}
		}
	}()
	logf("agent: stock Worker pid %d started %s after connect", cmd.Process.Pid, time.Since(connected))

	exited := make(chan struct{})
	go func() {
		for {
			t, b, err := readFrame(conn)
			if err != nil {
				select {
				case <-exited: // our own close after the exit code went out
				default:
					// The relay is gone, and with it the Listener's wait: stop the job.
					lost.Store(true)
					logf("agent: relay connection: %v; stopping the Worker", err)
					cmd.Process.Signal(syscall.SIGTERM)                      //nolint:errcheck
					time.AfterFunc(killGrace, func() { cmd.Process.Kill() }) //nolint:errcheck
				}
				return
			}
			if t == msgSignal {
				if n, err := strconv.Atoi(string(b)); err == nil {
					logf("agent: signal %d from the relay", n)
					cmd.Process.Signal(syscall.Signal(n)) //nolint:errcheck
				}
				continue
			}
			logf("agent: relaying frame type %d (%d bytes)", t, len(b))
			select {
			case queue <- pipeFrame{t, b}:
			default:
				logf("agent: the Worker is not reading its pipe; dropped frame type %d", t)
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
