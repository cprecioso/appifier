//go:build linux

package main

import (
	"fmt"
	"os"
	"os/signal"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

type user struct {
	uid, gid int
	groups   []int
	home     string
}

// lookUpUser resolves "name", "uid", "name:group" or "uid:gid" against the
// image's own files, with Docker's rules.
func lookUpUser(text string) (user, error) {
	name, group, hasGroup := strings.Cut(text, ":")
	if name == "" {
		name = "0"
	}
	result := user{uid: -1, home: "/"}
	if number, err := strconv.Atoi(name); err == nil {
		result.uid = number
	}
	for _, entry := range readTable("/etc/passwd", 6) {
		uid, _ := strconv.Atoi(entry[2])
		if entry[0] == name || uid == result.uid {
			result.uid, result.home, name = uid, entry[5], entry[0]
			result.gid, _ = strconv.Atoi(entry[3])
			break
		}
	}
	if result.uid < 0 {
		return user{}, fmt.Errorf("the image has no user %q", name)
	}

	groups := readTable("/etc/group", 4)
	if !hasGroup {
		for _, entry := range groups {
			if gid, err := strconv.Atoi(entry[2]); err == nil && slices.Contains(strings.Split(entry[3], ","), name) {
				result.groups = append(result.groups, gid)
			}
		}
		return result, nil
	}
	if gid, err := strconv.Atoi(group); err == nil {
		result.gid = gid
		return result, nil
	}
	for _, entry := range groups {
		if entry[0] == group {
			result.gid, _ = strconv.Atoi(entry[2])
			return result, nil
		}
	}
	return user{}, fmt.Errorf("the image has no group %q", group)
}

// readTable reads a colon separated file and skips lines with too few fields.
func readTable(path string, fields int) [][]string {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var rows [][]string
	for line := range strings.Lines(string(content)) {
		if row := strings.Split(strings.TrimSpace(line), ":"); len(row) >= fields {
			rows = append(rows, row)
		}
	}
	return rows
}

// notifyAll subscribes to every signal an init should pass on.
func notifyAll(signals chan<- os.Signal) {
	signal.Notify(signals, unix.SIGCHLD, unix.SIGTERM, unix.SIGINT, unix.SIGHUP, unix.SIGQUIT,
		unix.SIGUSR1, unix.SIGUSR2, unix.SIGWINCH)
}
