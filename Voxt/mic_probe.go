//go:build micprobe

package main

// The microphone probe (repro/mac-mic-after-update.sh): with -tags
// micprobe, `Voxt --mic-probe <dir>` runs instead of the app, with no
// window and no data. It starts the helper as the app does (helperlink.go:
// the bundled helper, the same Stale check) and records from the
// microphone each time a request file <dir>/req-N appears, writing what
// happened to <dir>/res-N.json, so a script can ask the same running
// process to record before and after an update replaces its bundle.
// <dir>/quit ends it.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo"
	"github.com/sgl-project/sglang-omni/Voxt/internal/appbundle"
	"github.com/sgl-project/sglang-omni/Voxt/internal/core"
	"github.com/sgl-project/sglang-omni/Voxt/internal/helper"
	"github.com/sgl-project/sglang-omni/Voxt/internal/helper/proto"
)

func init() { micProbe = runMicProbe }

// probeResult is one request's answer.
type probeResult struct {
	N                int             `json:"n"`
	At               string          `json:"at"`
	PID              int             `json:"pid"`
	Version          string          `json:"version"`
	DiskVersion      string          `json:"diskVersion"`
	Stale            bool            `json:"stale"`
	UpdaterEnabled   bool            `json:"updaterEnabled"`
	UpdateFound      string          `json:"updateFound"`
	UpdateCheckErr   string          `json:"updateCheckErr"`
	UpdateInstallErr string          `json:"updateInstallErr"`
	HelperState      string          `json:"helperState"`
	HelperPID        int             `json:"helperPID"`
	HelperErr        string          `json:"helperErr,omitempty"`
	Permissions      json.RawMessage `json:"permissions"`
	PermissionsErr   string          `json:"permissionsErr,omitempty"`
	CaptureOK        bool            `json:"captureOK"`
	Result           json.RawMessage `json:"result,omitempty"`
	Started          json.RawMessage `json:"started,omitempty"`
	Frames           int             `json:"frames"`
	ErrCode          string          `json:"errCode,omitempty"`
	ErrMessage       string          `json:"errMessage,omitempty"`
	ErrData          json.RawMessage `json:"errData,omitempty"`
}

func runMicProbe(dir string) int {
	resources, _ := mygo.App.Path(mygo.PathResources)
	running := mygo.App.Version()
	stale := func() bool { return appbundle.Updated(resources, running) }
	logf, err := os.OpenFile(filepath.Join(dir, "probe.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer logf.Close()
	var mu sync.Mutex
	say := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Fprintf(logf, time.Now().UTC().Format(time.RFC3339Nano)+" "+format+"\n", args...)
	}
	sup := helper.New(helper.Config{
		Bin: helper.Find(resources), AppVersion: running, LogDir: dir, Bus: core.NewBus(), Stale: stale,
		Log:  func(e core.LogEntry) { say("helper %s: %s", e.Level, e.Message) },
		Logf: say,
	})
	if err := sup.Start(context.Background()); err != nil {
		say("start: %v", err)
	}
	defer sup.Stop()
	deadline := time.Now().Add(30 * time.Second)
	for st := sup.Status(); st.State != helper.Ready && st.State != helper.Failed && time.Now().Before(deadline); st = sup.Status() {
		time.Sleep(50 * time.Millisecond)
	}
	diskVersion := func() string { v, _ := appbundle.Version(resources); return v }
	st := sup.Status()
	ready := map[string]any{"pid": os.Getpid(), "version": running, "diskVersion": diskVersion(),
		"helperState": st.State, "helperPID": st.PID, "helperErr": st.Err}
	if err := writeJSON(filepath.Join(dir, "ready.json"), ready); err != nil {
		say("ready.json: %v", err)
		return 1
	}
	say("ready: helper %s pid %d", st.State, st.PID)
	for n := 1; ; {
		if _, err := os.Stat(filepath.Join(dir, "quit")); err == nil {
			say("quit")
			return 0
		}
		req, err := os.ReadFile(filepath.Join(dir, "req-"+strconv.Itoa(n)))
		if errors.Is(err, os.ErrNotExist) {
			time.Sleep(100 * time.Millisecond)
			continue
		}
		if err != nil {
			say("req-%d: %v", n, err)
			return 1
		}
		r := probeResult{N: n, At: time.Now().UTC().Format(time.RFC3339Nano), PID: os.Getpid(), Version: running, UpdaterEnabled: mygo.Updater.Enabled()}
		if strings.TrimSpace(string(req)) == "update" {
			r.installUpdate()
		}
		r.Stale, r.DiskVersion = stale(), diskVersion()
		r.capture(sup)
		say("req-%d: capture ok %v, %s %s", n, r.CaptureOK, r.ErrCode, r.ErrMessage)
		if err := writeJSON(filepath.Join(dir, "res-"+strconv.Itoa(n)+".json"), r); err != nil {
			say("res-%d: %v", n, err)
			return 1
		}
		n++
	}
}

func (r *probeResult) installUpdate() {
	mygo.Updater.SetPrereleases(false)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	up, err := mygo.Updater.Check(ctx)
	if err != nil {
		r.UpdateCheckErr = err.Error()
	}
	if up != nil {
		r.UpdateFound = up.Version
		if err := up.Install(ctx, func(int64, int64) {}); err != nil {
			r.UpdateInstallErr = err.Error()
		}
	}
}

// capture asks the helper for its permissions, then records a second.
func (r *probeResult) capture(sup helper.Supervisor) {
	st := sup.Status()
	r.HelperState, r.HelperPID, r.HelperErr = string(st.State), st.PID, st.Err
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	perms, err := sup.Call(ctx, "", proto.MethodPermissionsStatus, nil, nil)
	cancel()
	if err != nil {
		r.PermissionsErr = err.Error()
	} else {
		r.Permissions = perms
	}
	ctx, cancel = context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	params := proto.CaptureParams{SampleRate: 16000, FrameMS: 100, LevelHz: 20, MaxSeconds: 1}
	res, err := sup.Call(ctx, "probe-"+strconv.Itoa(r.N), proto.MethodCaptureStart, params, func(m proto.Message) {
		switch m.Method {
		case proto.MethodCaptureStarted:
			r.Started = append(json.RawMessage(nil), m.Params...)
		case proto.MethodCapturePCM:
			r.Frames++
		}
	})
	if err == nil {
		r.CaptureOK, r.Result = true, res
		return
	}
	var pe *proto.Error
	if errors.As(err, &pe) {
		r.ErrCode, r.ErrMessage, r.ErrData = pe.Code, pe.Message, pe.Data
	} else {
		r.ErrMessage = err.Error()
	}
}

// writeJSON writes v to path in one rename, so a reader never sees half.
func writeJSON(path string, v any) error {
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(path+".tmp", append(data, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(path+".tmp", path)
}
