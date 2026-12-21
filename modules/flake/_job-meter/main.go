// Command job-meter runs as a native sidecar of an ARC runner pod. It samples
// the runner container's cgroup (every second, the working set every 100 ms),
// and on SIGTERM it writes one JSON
// usage record (version 1) to the termination message, where the sizing
// controller joins it with the job key and the pod's OOM verdict.
//
// The pod sets shareProcessNamespace. This container sees only its own cgroup
// at /sys/fs/cgroup, but the runner's cgroup is reachable through
// /proc/<pid>/root/sys/fs/cgroup of any runner process.
//
// Part of the job-sized-runners project; the record schema is decided in the
// KB (per-job-runner-metrics ticket).
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	scanInterval = time.Second
	// A 1-second sampler missed a sub-second allocation burst worth 28 % of the
	// peak working set (playground meter job, 2026-12-21).
	wsInterval = 100 * time.Millisecond
)

// reading is one sample of the runner container's cgroup. PSI totals are in
// microseconds, as the kernel reports them.
type reading struct {
	current, inactiveFile, peak, max uint64 // max 0: no limit
	cpuUsec                          uint64
	memSome, memFull                 uint64
	cpuSome, ioFull                  uint64
}

func (r reading) workingSet() uint64 {
	// cAdvisor's working set: page cache the kernel can drop first is not usage.
	if r.inactiveFile > r.current {
		return 0
	}
	return r.current - r.inactiveFile
}

func parseValue(data []byte) (uint64, error) {
	s := strings.TrimSpace(string(data))
	if s == "max" {
		return 0, nil
	}
	return strconv.ParseUint(s, 10, 64)
}

// parseKeyed returns the value of key in a flat-keyed file such as memory.stat
// or cpu.stat ("key value" per line).
func parseKeyed(data []byte, key string) (uint64, error) {
	for _, line := range strings.Split(string(data), "\n") {
		k, v, ok := strings.Cut(line, " ")
		if ok && k == key {
			return strconv.ParseUint(strings.TrimSpace(v), 10, 64)
		}
	}
	return 0, fmt.Errorf("no %q", key)
}

// parsePressure returns the total= values of the some and full lines of a PSI
// file such as memory.pressure.
func parsePressure(data []byte) (some, full uint64, err error) {
	var seen int
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		var total uint64
		var found bool
		for _, f := range fields[1:] {
			if v, ok := strings.CutPrefix(f, "total="); ok {
				if total, err = strconv.ParseUint(v, 10, 64); err != nil {
					return 0, 0, err
				}
				found = true
			}
		}
		if !found {
			return 0, 0, fmt.Errorf("no total in %q", line)
		}
		switch fields[0] {
		case "some":
			some, seen = total, seen|1
		case "full":
			full, seen = total, seen|2
		}
	}
	if seen != 3 {
		return 0, 0, errors.New("missing some or full line")
	}
	return some, full, nil
}

func readCgroup(dir string) (reading, error) {
	f := map[string][]byte{}
	for _, name := range []string{"memory.current", "memory.stat", "memory.peak", "memory.max", "cpu.stat",
		"memory.pressure", "cpu.pressure", "io.pressure"} {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return reading{}, err
		}
		f[name] = b
	}
	var r reading
	var errs [8]error
	r.current, errs[0] = parseValue(f["memory.current"])
	r.inactiveFile, errs[1] = parseKeyed(f["memory.stat"], "inactive_file")
	r.peak, errs[2] = parseValue(f["memory.peak"])
	r.max, errs[3] = parseValue(f["memory.max"])
	r.cpuUsec, errs[4] = parseKeyed(f["cpu.stat"], "usage_usec")
	r.memSome, r.memFull, errs[5] = parsePressure(f["memory.pressure"])
	r.cpuSome, _, errs[6] = parsePressure(f["cpu.pressure"])
	_, r.ioFull, errs[7] = parsePressure(f["io.pressure"])
	if err := errors.Join(errs[:]...); err != nil {
		return reading{}, fmt.Errorf("parse %s: %w", dir, err)
	}
	return r, nil
}

// scan returns the cgroup directories of the runner container's processes and
// whether a job Worker runs. PID 1 is the pause container, whose root this
// user cannot read; a process in cgroup "0::/" is in this container.
func scan(proc string) (dirs []string, worker bool) {
	entries, _ := os.ReadDir(proc)
	var pids []int
	for _, e := range entries {
		if pid, err := strconv.Atoi(e.Name()); err == nil && pid != 1 {
			pids = append(pids, pid)
		}
	}
	// Lowest PID first: the oldest process, the runner's entrypoint or Listener,
	// outlives the job's short-lived ones, so fast() keeps a valid path.
	slices.Sort(pids)
	for _, pid := range pids {
		dir := filepath.Join(proc, strconv.Itoa(pid))
		cg, err := os.ReadFile(filepath.Join(dir, "cgroup"))
		if err != nil || strings.TrimSpace(string(cg)) == "0::/" {
			continue
		}
		dirs = append(dirs, filepath.Join(dir, "root/sys/fs/cgroup"))
		cmd, _ := os.ReadFile(filepath.Join(dir, "cmdline"))
		argv0, _, _ := bytes.Cut(cmd, []byte{0})
		// Runner.Worker, or Runner.Worker.stock behind the worker-shim.
		if strings.HasPrefix(filepath.Base(string(argv0)), "Runner.Worker") {
			worker = true
		}
	}
	return dirs, worker
}

type meter struct {
	proc    string
	dir     string // cgroup of the runner container, from the latest scan
	samples int
	seen    bool // the runner cgroup was read at least once
	gone    bool // the latest attempt found no readable runner cgroup
	last    reading
	wsMax   uint64
	wsMaxAt time.Time
	// The job window runs from the first to the last sample with a Worker;
	// outside it the runner only starts up, waits for a job or exits.
	jobStart, jobEnd  time.Time
	jobFirst, jobLast reading
	loggedRunner      bool
}

func (m *meter) sample(now time.Time) {
	dirs, worker := scan(m.proc)
	var r reading
	err := errors.New("no runner process")
	m.dir = ""
	for _, d := range dirs {
		if r, err = readCgroup(d); err == nil {
			m.dir = d
			break
		}
	}
	if err != nil {
		m.gone = m.seen
		return
	}
	if !m.loggedRunner {
		logf("runner cgroup found")
		m.loggedRunner = true
	}
	m.seen, m.gone = true, false
	m.last = r
	m.noteWS(r, now)
	if worker {
		if m.jobStart.IsZero() {
			logf("job window started")
			m.jobStart, m.jobFirst = now, r
		}
		m.jobEnd, m.jobLast = now, r
	}
}

// fast reads only the working set, from the cgroup the latest scan found. When
// that path fails (its process exited) it scans again at once.
func (m *meter) fast(now time.Time) {
	if m.dir == "" {
		return
	}
	cur, err1 := os.ReadFile(filepath.Join(m.dir, "memory.current"))
	stat, err2 := os.ReadFile(filepath.Join(m.dir, "memory.stat"))
	// memory.peak too, so the record's peak is never older than its ws_max.
	peak, err3 := os.ReadFile(filepath.Join(m.dir, "memory.peak"))
	if err := errors.Join(err1, err2, err3); err != nil {
		m.sample(now)
		return
	}
	var r reading
	var err4, err5, err6 error
	r.current, err4 = parseValue(cur)
	r.inactiveFile, err5 = parseKeyed(stat, "inactive_file")
	p, err6 := parseValue(peak)
	if errors.Join(err4, err5, err6) == nil {
		m.last.peak = p
		m.noteWS(r, now)
	}
}

func (m *meter) noteWS(r reading, now time.Time) {
	m.samples++
	// Over the whole pod life, not only the job window: the limit has to fit the
	// Listener too, and a Worker can exit within a second of its peak.
	if ws := r.workingSet(); ws > m.wsMax || m.wsMaxAt.IsZero() {
		m.wsMax, m.wsMaxAt = ws, now
	}
}

type record struct {
	V          int     `json:"v"`
	IntervalMS int64   `json:"interval_ms"`
	Samples    int     `json:"samples"`
	JobStart   string  `json:"job_start,omitempty"`
	JobEnd     string  `json:"job_end,omitempty"`
	WSMax      uint64  `json:"ws_max"`
	WSMaxAt    string  `json:"ws_max_at,omitempty"`
	Peak       uint64  `json:"peak"`
	Limit      uint64  `json:"limit"`
	CPUS       float64 `json:"cpu_s"`
	MemSomeS   float64 `json:"psi_mem_some_s"`
	MemFullS   float64 `json:"psi_mem_full_s"`
	CPUSomeS   float64 `json:"psi_cpu_some_s"`
	IOFullS    float64 `json:"psi_io_full_s"`
	End        string  `json:"end"`
}

func stamp(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	// Milliseconds: two runs of one job key that end in the same second must not
	// share the timestamp their ci_job_* samples are keyed by.
	return t.UTC().Format("2006-01-02T15:04:05.000Z07:00")
}

func usecDiff(a, b uint64) float64 {
	if b < a {
		return 0
	}
	return float64(b-a) / 1e6
}

func (m *meter) record() record {
	rec := record{
		V: 1, IntervalMS: wsInterval.Milliseconds(), Samples: m.samples,
		JobStart: stamp(m.jobStart), JobEnd: stamp(m.jobEnd),
		WSMax: m.wsMax, WSMaxAt: stamp(m.wsMaxAt),
		Peak: m.last.peak, Limit: m.last.max,
		CPUS:     usecDiff(m.jobFirst.cpuUsec, m.jobLast.cpuUsec),
		MemSomeS: usecDiff(m.jobFirst.memSome, m.jobLast.memSome),
		MemFullS: usecDiff(m.jobFirst.memFull, m.jobLast.memFull),
		CPUSomeS: usecDiff(m.jobFirst.cpuSome, m.jobLast.cpuSome),
		IOFullS:  usecDiff(m.jobFirst.ioFull, m.jobLast.ioFull),
		End:      "sigterm",
	}
	if m.gone {
		rec.End = "cgroup-gone"
	}
	return rec
}

func logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "job-meter: "+format+"\n", args...)
}

func main() {
	out := os.Getenv("JOB_METER_OUT")
	if out == "" {
		out = "/dev/termination-log"
	}
	m := &meter{proc: "/proc"}
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	tick := time.NewTicker(wsInterval)
	logf("scanning every %s, working set every %s, record to %s", scanInterval, wsInterval, out)
	m.sample(time.Now())
	for n := 1; ; n++ {
		select {
		case now := <-tick.C:
			if n%int(scanInterval/wsInterval) == 0 {
				m.sample(now)
			} else {
				m.fast(now)
			}
		case <-sigs:
			m.sample(time.Now())
			b, _ := json.Marshal(m.record())
			fmt.Printf("%s\n", b)
			if err := os.WriteFile(out, append(b, '\n'), 0o644); err != nil {
				logf("write record: %v", err)
				os.Exit(1)
			}
			return
		}
	}
}
