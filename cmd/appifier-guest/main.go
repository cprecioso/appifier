//go:build linux

// appifier-guest is the only Appifier code inside the virtual machine. It is a
// static binary, mounted read-only into every container, with these jobs:
//
//	forward <vsock port>=<host:port>   bridge the Mac to the web service
//	firewall install|offline           refuse connections from outside, or all
//	dial <host:port>                   try to connect, for tests
//	supervise <config>                 run one service, and restart it
//	launch <config>                    become the service (used by supervise)
//	init <command...>                  minimal PID 1, for "init: true"
//	kill <pid>                         crash a service on purpose, for tests
//	disk open|format|scratch ...       unlock the disk of an encrypted library
//	write-logs|show-logs <folder>      keep logs inside an encrypted library
package main

import (
	"fmt"
	"net"
	"os"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

func main() {
	if len(os.Args) < 3 {
		fatal("usage: appifier-guest forward|firewall|dial|supervise|launch|init|kill|disk|write-logs|show-logs <argument>")
	}
	switch command, argument := os.Args[1], os.Args[2]; command {
	case "forward":
		fatal("%v", forward(argument))
	case "firewall":
		if err := installFirewall(argument); err != nil {
			fatal("%v", err)
		}
	case "dial":
		connection, err := net.DialTimeout("tcp", argument, 3*time.Second)
		if err != nil {
			fatal("%v", err)
		}
		connection.Close()
	case "supervise":
		os.Exit(supervise(argument))
	case "launch":
		launch(argument)
	case "init":
		os.Exit(runInit(os.Args[2:]))
	case "kill":
		pid, err := strconv.Atoi(argument)
		if err == nil {
			err = unix.Kill(pid, unix.SIGKILL)
		}
		if err != nil {
			fatal("kill %s: %v", argument, err)
		}
	case "disk":
		if err := disk(os.Args[2:]); err != nil {
			fatal("%v", err)
		}
	case "write-logs":
		if err := writeLogs(argument, os.Stdin); err != nil {
			fatal("%v", err)
		}
	case "show-logs":
		if err := showLogs(argument); err != nil {
			fatal("%v", err)
		}
	default:
		fatal("unknown command %q", command)
	}
}

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
	os.Exit(1)
}
