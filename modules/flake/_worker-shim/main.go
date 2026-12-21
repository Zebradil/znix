// Command worker-shim stands in for the runner's Runner.Worker apphost. The
// Listener starts it as `Runner.Worker spawnclient <readFd> <writeFd>` and
// sends the job over the read pipe, framed as Int32 type, Int32 byte length
// and a UTF-16LE body (actions/runner ProcessChannel.cs, StreamString.cs).
//
// Spike for the job-sized-runners project: it relays the job to the stock
// Worker, kept next to it as Runner.Worker.stock, and logs the job token's
// lifetime (never the token). WORKER_SHIM_MODE=fail-fast instead exits 1 right
// after reading the job, which makes the Listener fail the job at once with
// this program's output as the error. WORKER_SHIM_MODE=agent hands the job to
// an agent in a sidecar (agent.go), WORKER_SHIM_MODE=executor to an agent in a
// pod the shim creates (executor.go).
package main

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf16"
)

const (
	newJobRequest = 1
	maxBody       = 50 * 1000000
)

var logSink io.Writer = os.Stderr

func logf(format string, args ...any) {
	fmt.Fprintf(logSink, "worker-shim: "+format+"\n", args...)
}

func readFrame(r io.Reader) (int32, []byte, error) {
	var hdr [8]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	typ := int32(binary.LittleEndian.Uint32(hdr[0:4]))
	n := int32(binary.LittleEndian.Uint32(hdr[4:8]))
	if n < 0 || n > maxBody {
		return typ, nil, fmt.Errorf("frame type %d: body length %d out of range", typ, n)
	}
	body := make([]byte, n)
	_, err := io.ReadFull(r, body)
	return typ, body, err
}

func writeFrame(w io.Writer, typ int32, body []byte) error {
	var hdr [8]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(typ))
	binary.LittleEndian.PutUint32(hdr[4:8], uint32(len(body)))
	_, err := w.Write(append(hdr[:], body...))
	return err
}

func decodeUTF16LE(b []byte) string {
	u := make([]uint16, len(b)/2)
	for i := range u {
		u[i] = binary.LittleEndian.Uint16(b[2*i:])
	}
	return string(utf16.Decode(u))
}

// tokenClaims returns the iat, nbf and exp claims of the job's access token
// (Resources.Endpoints["SystemVssConnection"].Authorization.Parameters["AccessToken"]).
func tokenClaims(body []byte) (map[string]int64, error) {
	var msg struct {
		Resources struct {
			Endpoints []struct {
				Name          string
				Authorization struct {
					Parameters map[string]string
				}
			}
		}
	}
	if err := json.Unmarshal([]byte(decodeUTF16LE(body)), &msg); err != nil {
		return nil, err
	}
	var token string
	for _, e := range msg.Resources.Endpoints {
		if !strings.EqualFold(e.Name, "SystemVssConnection") {
			continue
		}
		for k, v := range e.Authorization.Parameters {
			if strings.EqualFold(k, "AccessToken") {
				token = v
			}
		}
	}
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return nil, errors.New("no JWT access token in the job message")
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, err
	}
	var raw map[string]any
	d := json.NewDecoder(bytes.NewReader(payload))
	d.UseNumber()
	if err := d.Decode(&raw); err != nil {
		return nil, err
	}
	out := map[string]int64{}
	for _, k := range []string{"iat", "nbf", "exp"} {
		if n, ok := raw[k].(json.Number); ok {
			if v, err := n.Int64(); err == nil {
				out[k] = v
			}
		}
	}
	return out, nil
}

func logToken(body []byte) {
	c, err := tokenClaims(body)
	if err != nil {
		logf("job token claims unreadable: %v", err)
		return
	}
	now := time.Now().Unix()
	logf("job token iat=%d nbf=%d exp=%d exp-now=%ds exp-iat=%ds", c["iat"], c["nbf"], c["exp"], c["exp"]-now, c["exp"]-c["iat"])
}

func fdFile(arg, name string) *os.File {
	fd, err := strconv.Atoi(arg)
	if err != nil {
		fmt.Println("worker-shim: bad fd argument:", arg)
		os.Exit(1)
	}
	// The stock Worker must not inherit the Listener's pipe ends.
	syscall.CloseOnExec(fd)
	return os.NewFile(uintptr(fd), name)
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "agent" {
		os.Exit(agent())
	}
	// Container stderr of PID 1 keeps the shim's log in `kubectl logs`; the
	// Listener drops a valid Worker's output.
	if f, err := os.OpenFile("/proc/1/fd/2", os.O_WRONLY|os.O_APPEND, 0); err == nil {
		logSink = io.MultiWriter(os.Stderr, f)
	}
	if len(os.Args) != 4 || os.Args[1] != "spawnclient" {
		fmt.Println("worker-shim: usage: Runner.Worker spawnclient <readFd> <writeFd>")
		os.Exit(1)
	}
	in := fdFile(os.Args[2], "listener-in")
	out := fdFile(os.Args[3], "listener-out")
	defer out.Close()

	start := time.Now()
	// Read the job at once: the Listener gives up on a blocked send after 30 s.
	typ, body, err := readFrame(in)
	if err != nil || typ != newJobRequest {
		fmt.Printf("worker-shim: first frame: type %d, error %v\n", typ, err)
		os.Exit(1)
	}
	logf("job frame read: %d bytes", len(body))
	logToken(body)

	if os.Getenv("WORKER_SHIM_MODE") == "fail-fast" {
		fmt.Println("worker-shim: fail-fast test mode: the job was acquired and failed on purpose before any step ran.")
		logf("fail-fast exit after %s", time.Since(start))
		os.Exit(1)
	}
	switch os.Getenv("WORKER_SHIM_MODE") {
	case "agent":
		os.Exit(toAgent(in, typ, body, start))
	case "executor":
		os.Exit(toExecutor(in, typ, body, start))
	}

	exe, err := os.Executable()
	if err != nil {
		fmt.Println("worker-shim:", err)
		os.Exit(1)
	}
	toWorker, workerIn, err := os.Pipe()
	if err != nil {
		fmt.Println("worker-shim:", err)
		os.Exit(1)
	}
	fromWorker, workerOut, err := os.Pipe()
	if err != nil {
		fmt.Println("worker-shim:", err)
		os.Exit(1)
	}

	cmd := exec.Command(exe+".stock", "spawnclient", "3", "4")
	cmd.ExtraFiles = []*os.File{toWorker, workerOut}
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	cmd.SysProcAttr = sysProcAttr()
	// Pdeathsig follows the thread that forked; keep it alive for the Worker's life.
	runtime.LockOSThread()
	if err := cmd.Start(); err != nil {
		fmt.Println("worker-shim: start stock Worker:", err)
		os.Exit(1)
	}
	toWorker.Close()
	workerOut.Close()
	go io.Copy(io.Discard, fromWorker) //nolint:errcheck // the Worker never writes here

	if err := writeFrame(workerIn, typ, body); err != nil {
		logf("relay job frame: %v", err)
	}
	logf("stock Worker pid %d started after %s", cmd.Process.Pid, time.Since(start))

	go func() {
		for {
			t, b, err := readFrame(in)
			if err != nil {
				// EOF means the Listener is gone; the stock Worker sees silence too.
				logf("listener pipe: %v", err)
				return
			}
			logf("relaying frame type %d (%d bytes)", t, len(b))
			if err := writeFrame(workerIn, t, b); err != nil {
				logf("relay frame: %v", err)
				return
			}
		}
	}()

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		for s := range sigs {
			logf("forwarding %v", s)
			cmd.Process.Signal(s) //nolint:errcheck
		}
	}()

	_ = cmd.Wait()
	code := cmd.ProcessState.ExitCode()
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		code = 128 + int(ws.Signal())
	}
	logf("stock Worker exited %d after %s", code, time.Since(start))
	os.Exit(code)
}
