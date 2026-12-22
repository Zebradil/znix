package main

import (
	"math"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	gib       = 1 << 30
	mib       = 1 << 20
	margin    = 1.2
	headroom  = 512 * mib // the least a limit adds over the working set, so small jobs keep room for a spike
	maxRuns   = 20
	minRuns   = 3
	oomKeep   = 5 // runs after an OOM kill that keep the bump
	cpuMin    = 0.5
	cpuMax    = 4.0
	cpuNoHist = 1.0
)

// Memory size classes, every whole GiB: executor pods are created at any size,
// so wider steps would only reserve memory no job uses. 12 GiB is the cap: a
// request must fit a 15.3 GiB node.
var classes = []float64{1 * gib, 2 * gib, 3 * gib, 4 * gib, 5 * gib, 6 * gib, 7 * gib, 8 * gib, 9 * gib, 10 * gib, 11 * gib, 12 * gib}

func classCeil(b float64) float64 {
	for _, c := range classes {
		if b <= c {
			return c
		}
	}
	return classes[len(classes)-1]
}

// fit is the limit for a job whose working set reaches b.
func fit(b float64) float64 {
	return classCeil(max(b*margin, b+headroom))
}

// key identifies a job across runs: the labels of the ci_job_* series.
type key struct{ repo, workflow, job string }

// jobKey builds the key from the EphemeralRunner status fields.
func jobKey(repository, workflowRef, displayName string) key {
	wf, _, _ := strings.Cut(workflowRef, "@")
	return key{strings.ToLower(repository), strings.ToLower(wf), strings.ToLower(displayName)}
}

var matrixSuffix = regexp.MustCompile(` \([^()]*\)$`)

// legsPattern matches the display names of all matrix legs of k's job: the
// name without its trailing " (...)", alone or with any such suffix.
func (k key) legsPattern() string {
	base := matrixSuffix.ReplaceAllString(k.job, "")
	return regexp.QuoteMeta(base) + `( \(.*\))?`
}

// run is one finished job of a key, from the ci_job_* series.
type run struct {
	job      string
	at       time.Time
	ws       float64 // ci_job_memory_working_set_max_bytes
	limit    float64
	cpu, dur float64
	oom      bool
	complete bool
}

type size struct {
	memLimit, memRequest float64 // bytes
	cpu                  float64 // cores
}

type recommendation struct {
	size
	reason  string // history, matrix, oom or default
	runs    int    // runs the memory figure rests on
	histMax float64
	oomBump float64
}

func newestFirst(runs []run) []run {
	runs = slices.Clone(runs)
	slices.SortFunc(runs, func(a, b run) int { return b.at.Compare(a.at) })
	return runs
}

// sizing returns the newest maxRuns complete runs without an OOM kill.
func sizing(runs []run) []run {
	var out []run
	for _, r := range newestFirst(runs) {
		if r.complete && !r.oom && len(out) < maxRuns {
			out = append(out, r)
		}
	}
	return out
}

func maxWS(runs []run) float64 {
	var m float64
	for _, r := range runs {
		m = max(m, r.ws)
	}
	return m
}

func cpuRequest(runs []run) float64 {
	var rates []float64
	for _, r := range runs {
		if r.dur > 0 {
			rates = append(rates, r.cpu/r.dur)
		}
	}
	if len(rates) == 0 {
		return cpuNoHist
	}
	slices.Sort(rates)
	p95 := rates[int(math.Ceil(0.95*float64(len(rates))))-1]
	return min(max(math.Ceil(p95*2)/2, cpuMin), cpuMax)
}

// recommend applies the shadow rule of the reserve-high-shrink-on-bind
// decision: history of the exact key, then of all its matrix legs, then the
// scale set default, with an OOM bump on top. exact and legs hold the key's
// runs and its legs' runs (exact included) from the last 30 days.
func recommend(exact, legs []run, def size) recommendation {
	var rec recommendation
	ex, lg := sizing(exact), sizing(legs)
	switch {
	case len(ex) >= minRuns:
		rec = recommendation{reason: "history", runs: len(ex), histMax: maxWS(ex)}
		rec.memLimit, rec.cpu = fit(rec.histMax), cpuRequest(ex)
	case len(lg) >= minRuns:
		rec = recommendation{reason: "matrix", runs: len(lg), histMax: maxWS(lg)}
		rec.memLimit, rec.cpu = fit(rec.histMax), cpuRequest(lg)
	default:
		rec = recommendation{reason: "default", runs: len(ex), size: def}
		if len(ex) > 0 {
			rec.histMax = maxWS(ex)
			rec.memLimit = max(def.memLimit, fit(rec.histMax))
		}
	}
	// OOM bump: the newest OOM kill among the key's last oomKeep+1 complete runs.
	// A kill counts without job-meter's record: verdict and limit come from the pod.
	var done []run
	for _, r := range newestFirst(exact) {
		if r.complete || r.oom {
			done = append(done, r)
		}
	}
	for i, r := range done {
		if i > oomKeep {
			break
		}
		if r.oom {
			rec.oomBump = fit(r.limit)
			if rec.oomBump > rec.memLimit {
				rec.memLimit, rec.reason = rec.oomBump, "oom"
			}
			break
		}
	}
	// Shadow mode: request = limit; enforce mode decides on overcommit.
	rec.memRequest = rec.memLimit
	return rec
}
