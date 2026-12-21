package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

// testdata holds cgroup v2 files read from a homelab k3s pod (kernel of d1 to d3).
func fixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestParsers(t *testing.T) {
	if v, err := parseKeyed(fixture(t, "memory.stat"), "inactive_file"); err != nil || v != 5644288 {
		t.Errorf("inactive_file = %d, %v", v, err)
	}
	// "file" must not match "file_mapped" or "inactive_file".
	if v, err := parseKeyed(fixture(t, "memory.stat"), "file"); err != nil || v != 14344192 {
		t.Errorf("file = %d, %v", v, err)
	}
	if v, err := parseKeyed(fixture(t, "cpu.stat"), "usage_usec"); err != nil || v != 119791387 {
		t.Errorf("usage_usec = %d, %v", v, err)
	}
	if _, err := parseKeyed(fixture(t, "cpu.stat"), "absent"); err == nil {
		t.Error("absent key parsed")
	}
	if s, f, err := parsePressure(fixture(t, "memory.pressure")); err != nil || s != 65010 || f != 65010 {
		t.Errorf("pressure = %d %d, %v", s, f, err)
	}
	if _, _, err := parsePressure([]byte("some avg10=0.00 total=1\n")); err == nil {
		t.Error("pressure without full line parsed")
	}
	for in, want := range map[string]uint64{"1073741824\n": 1073741824, "max\n": 0} {
		if v, err := parseValue([]byte(in)); err != nil || v != want {
			t.Errorf("parseValue(%q) = %d, %v", in, v, err)
		}
	}
}

type fakeProc struct {
	t    *testing.T
	root string
}

func (p fakeProc) write(rel, content string) {
	p.t.Helper()
	path := filepath.Join(p.root, rel)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		p.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		p.t.Fatal(err)
	}
}

// cgroup writes the runner container's cgroup files as seen through pid's root.
func (p fakeProc) cgroup(pid string, current, inactive, peak, cpuUsec, psi uint64) {
	dir := pid + "/root/sys/fs/cgroup/"
	p.write(dir+"memory.current", u(current))
	p.write(dir+"memory.stat", "anon 1\ninactive_file "+u(inactive)+"\nactive_file 2\n")
	p.write(dir+"memory.peak", u(peak))
	p.write(dir+"memory.max", "6442450944\n")
	p.write(dir+"cpu.stat", "usage_usec "+u(cpuUsec)+"\nuser_usec 1\n")
	pressure := "some avg10=0.00 avg60=0.00 avg300=0.00 total=" + u(psi) +
		"\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=" + u(psi/2) + "\n"
	for _, f := range []string{"memory.pressure", "cpu.pressure", "io.pressure"} {
		p.write(dir+f, pressure)
	}
}

func u(v uint64) string { return strconv.FormatUint(v, 10) + "\n" }

func TestMeterJobLife(t *testing.T) {
	p := fakeProc{t, t.TempDir()}
	// Pause container: its cgroup is not ours, but it must be skipped by PID.
	p.write("1/cgroup", "0::/../cri-containerd-pause.scope\n")
	p.cgroup("1", 9e9, 0, 9e9, 0, 0)
	// job-meter itself.
	p.write("7/cgroup", "0::/\n")
	p.write("7/cmdline", "/bin/job-meter\x00")
	// Runner.Listener.
	p.write("20/cgroup", "0::/../cri-containerd-runner.scope\n")
	p.write("20/cmdline", "/nix/store/x/lib/github-runner/Runner.Listener\x00run\x00")
	p.cgroup("20", 300<<20, 100<<20, 300<<20, 1_000_000, 0)

	m := &meter{proc: p.root}
	t0 := time.Date(2026, 12, 21, 1, 25, 20, 0, time.UTC)
	m.sample(t0) // idle Listener: working set 200 MiB

	// The Worker behind the shim starts.
	p.write("30/cgroup", "0::/../cri-containerd-runner.scope\n")
	p.write("30/cmdline", "/nix/store/x/lib/github-runner/Runner.Worker.stock\x00spawnclient\x003\x004\x00")
	p.cgroup("20", 1<<30, 100<<20, 1<<30, 2_000_000, 1_000_000)
	m.sample(t0.Add(2 * time.Second))

	p.cgroup("20", 2<<30, 1<<30, 2<<30, 14_400_000, 1_500_000) // working set 1 GiB, cache-heavy
	m.sample(t0.Add(3 * time.Second))

	// A burst between full samples: working set 2500 MiB for under a second.
	p.cgroup("20", 2600<<20, 100<<20, 2600<<20, 14_500_000, 1_500_000)
	m.fast(t0.Add(3500 * time.Millisecond))

	p.cgroup("20", 1900<<20, 100<<20, 2600<<20, 15_000_000, 1_600_000) // working set 1800 MiB
	m.sample(t0.Add(4 * time.Second))

	// The Worker exits; the Listener cleans up.
	os.RemoveAll(filepath.Join(p.root, "30"))
	p.cgroup("20", 500<<20, 100<<20, 2600<<20, 16_000_000, 1_700_000)
	m.sample(t0.Add(5 * time.Second))
	// The peak rises after the last full sample.
	p.cgroup("20", 500<<20, 100<<20, 2700<<20, 16_000_000, 1_700_000)
	m.fast(t0.Add(5500 * time.Millisecond))

	// The runner container exits: its processes and cgroup vanish.
	os.RemoveAll(filepath.Join(p.root, "20"))
	m.sample(t0.Add(6 * time.Second))

	got := m.record()
	want := record{
		V: 1, IntervalMS: 100, Samples: 7,
		JobStart: "2026-12-21T01:25:22.000Z", JobEnd: "2026-12-21T01:25:24.000Z",
		WSMax: 2500 << 20, WSMaxAt: "2026-12-21T01:25:23.500Z",
		Peak: 2700 << 20, Limit: 6442450944,
		CPUS: 13, MemSomeS: 0.6, MemFullS: 0.3, CPUSomeS: 0.6, IOFullS: 0.3,
		End: "cgroup-gone",
	}
	if got != want {
		t.Errorf("record\n got %+v\nwant %+v", got, want)
	}
	if b, _ := json.Marshal(got); len(b) > 4096 {
		t.Errorf("record is %d bytes, over the termination message limit", len(b))
	}
}

func TestMeterNoRunner(t *testing.T) {
	m := &meter{proc: t.TempDir()}
	m.sample(time.Now())
	got := m.record()
	if got.Samples != 0 || got.JobStart != "" || got.End != "sigterm" {
		t.Errorf("record %+v", got)
	}
}

func TestScanOrdersPIDsNumerically(t *testing.T) {
	proc := t.TempDir()
	for _, pid := range []string{"100", "20", "3"} {
		os.MkdirAll(filepath.Join(proc, pid), 0o755)
		os.WriteFile(filepath.Join(proc, pid, "cgroup"), []byte("0::/kubepods/runner\n"), 0o644)
		os.WriteFile(filepath.Join(proc, pid, "cmdline"), []byte("bash\x00"), 0o644)
	}
	dirs, _ := scan(proc)
	want := []string{"3", "20", "100"}
	if len(dirs) != len(want) {
		t.Fatalf("scan found %v", dirs)
	}
	for i, d := range dirs {
		if filepath.Base(filepath.Dir(filepath.Dir(filepath.Dir(filepath.Dir(d))))) != want[i] {
			t.Fatalf("scan order %v, want PIDs %v", dirs, want)
		}
	}
}
