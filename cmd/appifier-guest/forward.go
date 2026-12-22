//go:build linux

package main

import (
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// forward accepts vsock connections, which only the Mac can open, and connects
// each one to a TCP port on the virtual machine's loopback interface. That is
// how a service is reached although the machine may have no network card.
func forward(rule string) error {
	portText, target, ok := strings.Cut(rule, "=")
	port, err := strconv.ParseUint(portText, 10, 32)
	if !ok || err != nil {
		return fmt.Errorf("bad forwarding rule %q", rule)
	}

	go func() {
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, unix.SIGTERM)
		<-stop
		unix.Sync()
		os.Exit(0)
	}()

	listener, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("vsock socket: %w", err)
	}
	if err := unix.Bind(listener, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: uint32(port)}); err != nil {
		return fmt.Errorf("vsock bind: %w", err)
	}
	if err := unix.Listen(listener, 128); err != nil {
		return fmt.Errorf("vsock listen: %w", err)
	}
	for {
		connection, _, err := unix.Accept4(listener, unix.SOCK_CLOEXEC|unix.SOCK_NONBLOCK)
		if err == unix.EINTR || err == unix.ECONNABORTED {
			continue
		}
		if err != nil {
			return fmt.Errorf("vsock accept: %w", err)
		}
		go bridge(os.NewFile(uintptr(connection), "vsock"), target)
	}
}

// bridge copies both ways and passes on each side's end of stream, so that
// half-closed connections keep working.
func bridge(host *os.File, target string) {
	defer host.Close()
	service, err := net.Dial("tcp", target)
	if err != nil {
		return // The service is not up (yet). The Mac sees a closed connection.
	}
	defer service.Close()

	done := make(chan struct{})
	go func() {
		io.Copy(service, host)
		service.(*net.TCPConn).CloseWrite()
		close(done)
	}()
	io.Copy(host, service)
	if raw, err := host.SyscallConn(); err == nil {
		raw.Control(func(fd uintptr) { unix.Shutdown(int(fd), unix.SHUT_WR) })
	}
	<-done
}
