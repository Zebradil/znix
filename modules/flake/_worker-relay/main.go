// Command worker-relay stands in for the runner's Runner.Worker apphost. The
// Listener starts it as `Runner.Worker spawnclient <readFd> <writeFd>` and
// sends the job over the read pipe, framed as Int32 type, Int32 byte length
// and a UTF-16LE body (actions/runner ProcessChannel.cs, StreamString.cs).
//
// Part of the job-sized-runners project. With WORKER_RELAY_MODE unset it
// becomes the stock Worker, kept next to it as Runner.Worker.stock, so every
// scale set can carry this image before any of them switches. With
// WORKER_RELAY_MODE=executor it reads the job, logs the job token's lifetime
// (never the token) and hands the job to `Runner.Worker agent` in an executor
// pod it creates (executor.go, agent.go), sized by runner-sizer when it
// answers (size.go).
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
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf16"
)

// Listener message types (actions/runner MessageType).
const (
	newJobRequest           = 1
	cancelRequest           = 2
	runnerShutdown          = 3
	operatingSystemShutdown = 4
)

const maxBody = 50 * 1000000

var logSink io.Writer = os.Stderr

func logf(format string, args ...any) {
	fmt.Fprintf(logSink, "worker-relay: "+format+"\n", args...)
}

func readFrame(r io.Reader) (int32, []byte, error) { return readFrameMax(r, maxBody) }

func readFrameMax(r io.Reader, limit int32) (int32, []byte, error) {
	var hdr [8]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	typ := int32(binary.LittleEndian.Uint32(hdr[0:4]))
	n := int32(binary.LittleEndian.Uint32(hdr[4:8]))
	if n < 0 || n > limit {
		return typ, nil, fmt.Errorf("frame type %d: body length %d out of range", typ, n)
	}
	body := make([]byte, n)
	_, err := io.ReadFull(r, body)
	return typ, body, err
}

type pipeFrame struct {
	typ  int32
	body []byte
}

// readListener reads the Listener's frames into a channel that closes when
// the pipe does.
func readListener(r io.Reader) <-chan pipeFrame {
	ch := make(chan pipeFrame)
	go func() {
		defer close(ch)
		for {
			t, b, err := readFrame(r)
			if err != nil {
				logf("listener pipe: %v", err)
				return
			}
			ch <- pipeFrame{t, b}
		}
	}()
	return ch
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
		fmt.Println("worker-relay: bad fd argument:", arg)
		os.Exit(1)
	}
	return os.NewFile(uintptr(fd), name)
}

// execStock replaces this process with the stock Worker. The Listener's pipe
// ends are inherited as they are, so the stock Worker sees the same argv tail,
// environment and fds as if the Listener had started it.
func execStock() {
	exe, err := os.Executable()
	if err == nil {
		stock := exe + ".stock"
		err = syscall.Exec(stock, append([]string{stock}, os.Args[1:]...), os.Environ())
	}
	fmt.Println("worker-relay: exec stock Worker:", err)
	os.Exit(1)
}

// survivePipes makes a write to a closed stdout or stderr fail with EPIPE:
// otherwise the Go runtime kills the process with SIGPIPE, and with it the
// relay connection and the job, when the Listener closes its end early. The
// handler does not survive exec, so the Worker and job processes keep the
// default SIGPIPE.
func survivePipes() { signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE) }

func main() {
	if len(os.Args) == 2 && os.Args[1] == "agent" {
		survivePipes()
		os.Exit(agent())
	}
	mode := os.Getenv("WORKER_RELAY_MODE")
	if mode == "" {
		execStock()
	}
	survivePipes()
	// Container stderr of PID 1 keeps the relay's log in `kubectl logs`; the
	// Listener drops a valid Worker's output. PID 1 is the runner container's
	// entrypoint only without shareProcessNamespace, which relay pods do not set:
	// job-meter, which needs it, runs in the executor. It goes first: MultiWriter stops
	// at the first failed write, and the Listener may close stderr early.
	if f, err := os.OpenFile("/proc/1/fd/2", os.O_WRONLY|os.O_APPEND, 0); err == nil {
		logSink = io.MultiWriter(f, os.Stderr)
	}
	if len(os.Args) != 4 || os.Args[1] != "spawnclient" {
		fmt.Println("worker-relay: usage: Runner.Worker spawnclient <readFd> <writeFd>")
		os.Exit(1)
	}
	in := fdFile(os.Args[2], "listener-in")

	start := time.Now()
	// Read the job at once: the Listener gives up on a blocked send after 30 s.
	typ, body, err := readFrame(in)
	if err != nil || typ != newJobRequest {
		fmt.Printf("worker-relay: first frame: type %d, error %v\n", typ, err)
		os.Exit(1)
	}
	logf("job frame read: %d bytes", len(body))
	logToken(body)

	if mode != "executor" {
		os.Exit(fail(start, "unknown WORKER_RELAY_MODE %q", mode))
	}
	os.Exit(toExecutor(in, typ, body, start))
}
