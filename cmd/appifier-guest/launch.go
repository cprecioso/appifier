//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// problemDescriptor is where launch tells the supervisor what went wrong.
const problemDescriptor = 3

// launch runs as PID 1 of the service's own namespaces. It gives up everything
// a service should not have and then replaces itself with the service.
func launch(argument string) {
	// Capabilities belong to a thread, and exec keeps those of the calling one.
	runtime.LockOSThread()
	unix.CloseOnExec(problemDescriptor)
	err := becomeService(argument)
	fmt.Fprint(os.NewFile(problemDescriptor, "problems"), err)
	os.Exit(cannotStart)
}

func becomeService(argument string) error {
	var config serviceConfig
	if err := json.Unmarshal([]byte(argument), &config); err != nil {
		return err
	}
	if err := mountProc(); err != nil {
		return err
	}
	account, err := lookUpUser(config.User)
	if err != nil {
		return err
	}
	// Services log to /dev/stdout by name, which needs ownership of the pipe.
	unix.Fchown(1, account.uid, -1)

	if err := os.MkdirAll(config.WorkingDirectory, 0o755); err != nil {
		return err
	}
	if _, isSet := os.LookupEnv("HOME"); !isSet {
		os.Setenv("HOME", account.home)
	}
	if err := dropPrivileges(account, config.NoNewPrivileges); err != nil {
		return err
	}
	if err := os.Chdir(config.WorkingDirectory); err != nil {
		return err
	}
	program, err := findProgram(config.Arguments[0])
	if err != nil {
		return err
	}
	arguments := config.Arguments
	if config.UseInit {
		arguments = append([]string{"appifier-guest", "init"}, arguments...)
		program = guestBinary
	}
	return fmt.Errorf("cannot run %s: %w", config.Arguments[0], syscall.Exec(program, arguments, os.Environ()))
}

func findProgram(name string) (string, error) {
	program, err := exec.LookPath(name)
	if errors.Is(err, exec.ErrDot) {
		err = nil // A relative path in the compose file is meant as such.
	}
	if err != nil {
		return "", fmt.Errorf("cannot run %s: %w", name, errors.Unwrap(err))
	}
	return program, nil
}

// mountProc shows the service its own processes only, and hides the same parts
// of /proc that container runtimes hide.
func mountProc() error {
	if err := unix.Mount("proc", "/proc", "proc", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, ""); err != nil {
		return fmt.Errorf("mount /proc: %w", err)
	}
	for _, path := range []string{"/proc/kcore", "/proc/keys", "/proc/latency_stats", "/proc/timer_list", "/proc/sched_debug"} {
		if err := unix.Mount("/dev/null", path, "", unix.MS_BIND, ""); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return fmt.Errorf("hide %s: %w", path, err)
		}
	}
	for _, path := range []string{"/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys", "/proc/sysrq-trigger"} {
		if err := bindReadOnly(path, path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	return nil
}

// serviceCapabilities is the default set of Docker and of the framework.
var serviceCapabilities = map[int]bool{
	unix.CAP_CHOWN: true, unix.CAP_DAC_OVERRIDE: true, unix.CAP_FSETID: true, unix.CAP_FOWNER: true,
	unix.CAP_MKNOD: true, unix.CAP_NET_RAW: true, unix.CAP_SETGID: true, unix.CAP_SETUID: true,
	unix.CAP_SETFCAP: true, unix.CAP_SETPCAP: true, unix.CAP_NET_BIND_SERVICE: true,
	unix.CAP_SYS_CHROOT: true, unix.CAP_KILL: true, unix.CAP_AUDIT_WRITE: true,
}

// dropPrivileges removes the capabilities only the supervisor needs. Dropping
// them from the bounding set is enough: exec recomputes the others from it, and
// leaves none at all to a user other than root.
func dropPrivileges(account user, noNewPrivileges bool) error {
	for capability := 0; capability <= unix.CAP_LAST_CAP; capability++ {
		if serviceCapabilities[capability] {
			continue
		}
		if err := unix.Prctl(unix.PR_CAPBSET_DROP, uintptr(capability), 0, 0, 0); err != nil && err != unix.EINVAL {
			return fmt.Errorf("drop capability %d: %w", capability, err)
		}
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("clear ambient capabilities: %w", err)
	}
	if noNewPrivileges {
		if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
			return fmt.Errorf("no new privileges: %w", err)
		}
	}
	if err := syscall.Setgroups(account.groups); err != nil {
		return fmt.Errorf("set groups: %w", err)
	}
	if err := syscall.Setgid(account.gid); err != nil {
		return fmt.Errorf("set group: %w", err)
	}
	if err := syscall.Setuid(account.uid); err != nil {
		return fmt.Errorf("set user: %w", err)
	}
	return nil
}

// runInit is a minimal init: it passes signals on and collects orphans.
func runInit(arguments []string) int {
	program, err := findProgram(arguments[0])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return cannotStart
	}
	signals := make(chan os.Signal, 16)
	notifyAll(signals)
	pid, err := syscall.ForkExec(program, arguments, &syscall.ProcAttr{Env: os.Environ(), Files: []uintptr{0, 1, 2}})
	if err != nil {
		fmt.Fprintf(os.Stderr, "cannot run %s: %v\n", strings.Join(arguments, " "), err)
		return cannotStart
	}
	for received := range signals {
		if received != unix.SIGCHLD {
			unix.Kill(pid, received.(syscall.Signal))
			continue
		}
		if status, exited := reap(pid); exited {
			return exitCode(status)
		}
	}
	return 0
}
