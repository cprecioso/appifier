//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// serviceConfig is written by the runtime (ServiceSupervision.swift). The
// service's environment is the supervisor's own.
type serviceConfig struct {
	Arguments        []string `json:"arguments"`
	User             string   `json:"user"`
	WorkingDirectory string   `json:"workingDirectory"`
	NoNewPrivileges  bool     `json:"noNewPrivileges"`
	UseInit          bool     `json:"useInit"`
	StopSignal       string   `json:"stopSignal"`
	StopGraceSeconds float64  `json:"stopGraceSeconds"`
	Restart          struct {
		Policy     string `json:"policy"`
		MaxRetries int    `json:"maxRetries"`
	} `json:"restart"`
	Mounts []mountConfig `json:"mounts"`
	Files  []fileConfig  `json:"files"`
}

// event is one line of JSON on standard error. The service never gets that
// descriptor: its own output and errors both go to standard output.
type event struct {
	Event string `json:"event"`
	// PID of the service, as seen from its container.
	PID     int    `json:"pid,omitempty"`
	Code    int    `json:"code"`
	Message string `json:"message,omitempty"`
	// RestartInSeconds is set when an exited service will be started again.
	RestartInSeconds float64 `json:"restartInSeconds,omitempty"`
}

func emit(e event) {
	line, _ := json.Marshal(e)
	os.Stderr.Write(append(line, '\n'))
}

const (
	firstBackoff = 100 * time.Millisecond
	maxBackoff   = time.Minute
	// A service that ran this long was fine, so its next restart is quick again.
	stableAfter = 10 * time.Second
	// What shells report when a command cannot be started.
	cannotStart = 127
)

// supervise runs one service until it is told to stop or the restart policy
// says to give up. It exists because the containerization framework cannot
// start a stopped container again.
//
// Each run gets its own PID namespace. That gives the service PID 1, which some
// images insist on, and makes the kernel remove every leftover process when the
// service dies, exactly like a container restart in Docker.
func supervise(argument string) int {
	var config serviceConfig
	if err := json.Unmarshal([]byte(argument), &config); err != nil {
		emit(event{Event: "failed", Code: cannotStart, Message: err.Error()})
		return cannotStart
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM)
	children := make(chan os.Signal, 1)
	signal.Notify(children, unix.SIGCHLD)

	if err := prepareMounts(config.Mounts); err != nil {
		emit(event{Event: "failed", Code: cannotStart, Message: err.Error()})
		return cannotStart
	}

	if err := writeFiles(config.Files); err != nil {
		emit(event{Event: "failed", Code: cannotStart, Message: err.Error()})
		return cannotStart
	}

	backoff := firstBackoff
	for failures := 0; ; {
		started := time.Now()
		code, stopped := runOnce(argument, config, stop, children)
		if stopped {
			emit(event{Event: "stopped", Code: code})
			return code
		}
		if code != 0 {
			failures++
		}
		if !shouldRestart(config, code, failures) {
			emit(event{Event: "finished", Code: code})
			return code
		}
		if time.Since(started) >= stableAfter {
			backoff = firstBackoff
		}
		emit(event{Event: "exited", Code: code, RestartInSeconds: backoff.Seconds()})
		select {
		case <-stop:
			emit(event{Event: "stopped", Code: code})
			return code
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, maxBackoff)
	}
}

func shouldRestart(config serviceConfig, code, failures int) bool {
	switch config.Restart.Policy {
	case "always":
		return true
	case "on-failure":
		limit := config.Restart.MaxRetries
		return code != 0 && (limit == 0 || failures <= limit)
	}
	return false
}

// runOnce starts the service and waits for it to end. stopped is true when it
// ended because the supervisor was told to stop.
func runOnce(argument string, config serviceConfig, stop, children <-chan os.Signal) (code int, stopped bool) {
	pid, err := startService(argument)
	if err != nil {
		emit(event{Event: "failed", Code: cannotStart, Message: err.Error()})
		return cannotStart, false
	}
	emit(event{Event: "started", PID: pid})

	var kill <-chan time.Time
	for {
		if status, exited := reap(pid); exited {
			return exitCode(status), stopped
		}
		select {
		case <-children:
		case <-stop:
			stopped = true
			unix.Kill(pid, unix.SignalNum(config.StopSignal))
			kill = time.After(time.Duration(config.StopGraceSeconds * float64(time.Second)))
		case <-kill:
			unix.Kill(pid, unix.SIGKILL)
		}
	}
}

// reap collects every process that has ended. As PID 1 of the container the
// supervisor also inherits orphans, for example from healthchecks.
func reap(service int) (status unix.WaitStatus, exited bool) {
	for {
		var current unix.WaitStatus
		pid, err := unix.Wait4(-1, &current, unix.WNOHANG, nil)
		if err == unix.EINTR {
			continue
		}
		if err != nil || pid <= 0 {
			return status, exited
		}
		if pid == service {
			status, exited = current, true
		}
	}
}

func exitCode(status unix.WaitStatus) int {
	if status.Signaled() {
		return 128 + int(status.Signal())
	}
	return status.ExitStatus()
}

// startService starts `launch` in new PID and mount namespaces and waits until
// it has turned into the service. launch reports problems on descriptor 3,
// which closes by itself when the service's program takes over.
func startService(argument string) (int, error) {
	null, err := os.OpenFile("/dev/null", os.O_RDONLY, 0)
	if err != nil {
		return 0, err
	}
	defer null.Close()
	problems, report, err := os.Pipe()
	if err != nil {
		return 0, err
	}
	defer problems.Close()

	pid, err := syscall.ForkExec("/proc/self/exe", []string{"appifier-guest", "launch", argument}, &syscall.ProcAttr{
		Env:   os.Environ(),
		Files: []uintptr{null.Fd(), 1, 1, report.Fd()},
		Sys:   &syscall.SysProcAttr{Cloneflags: unix.CLONE_NEWPID | unix.CLONE_NEWNS, Setsid: true},
	})
	report.Close()
	if err != nil {
		return 0, fmt.Errorf("start: %w", err)
	}
	message, err := io.ReadAll(problems)
	if err != nil || len(message) > 0 {
		unix.Wait4(pid, nil, 0, nil)
		return 0, fmt.Errorf("%s", message)
	}
	return pid, nil
}
