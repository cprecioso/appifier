//go:build linux

package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"unsafe"

	"golang.org/x/sys/unix"
)

// installFirewall lets the virtual machine open connections, but nobody else
// open connections to it. Services listen on every address, as they do in
// Docker, so without this the Mac and its other virtual machines could reach them.
//
// The kernel has no IPv6 filter, so IPv6 is switched off on network cards.
//
// The mode "offline" also drops everything that goes out, for tests.
func installFirewall(mode string) error {
	outgoing := []rule{{verdict: verdictAccept}}
	switch mode {
	case "install":
	case "offline":
		outgoing = []rule{{out: "lo", verdict: verdictAccept}, {verdict: verdictDrop}}
	default:
		return fmt.Errorf("unknown firewall mode %q", mode)
	}
	cards, err := filepath.Glob("/proc/sys/net/ipv6/conf/*/disable_ipv6")
	if err != nil {
		return err
	}
	for _, path := range cards {
		if name := filepath.Base(filepath.Dir(path)); name == "lo" || name == "all" {
			continue
		}
		if err := os.WriteFile(path, []byte("1"), 0); err != nil {
			return fmt.Errorf("switch off IPv6: %w", err)
		}
	}
	return replaceFilterTable(outgoing)
}

// The types below are the kernel's binary interface for iptables, from
// linux/netfilter/x_tables.h and linux/netfilter_ipv4/ip_tables.h. There is no
// iptables program in the virtual machine, and one table does not justify one.

const (
	iptSetReplace = 64
	iptGetInfo    = 64

	hookInput, hookForward, hookOutput = 1, 2, 3
	hooks                              = 5

	verdictDrop   = -1 // -NF_DROP - 1
	verdictAccept = -2 // -NF_ACCEPT - 1

	stateEstablished, stateRelated = 1 << 1, 1 << 2
)

type iptInfo struct {
	Name       [32]byte
	ValidHooks uint32
	HookEntry  [hooks]uint32
	Underflow  [hooks]uint32
	Entries    uint32
	Size       uint32
}

type iptReplace struct {
	Name       [32]byte
	ValidHooks uint32
	Entries    uint32
	Size       uint32
	HookEntry  [hooks]uint32
	Underflow  [hooks]uint32
	OldEntries uint32
	Counters   uint64 // pointer to room for OldEntries counters
}

type iptEntry struct {
	Source, Destination, SourceMask, DestinationMask uint32
	In, Out, InMask, OutMask                         [16]byte
	Protocol                                         uint16
	Flags, InverseFlags                              uint8
	Cache                                            uint32
	TargetOffset, NextOffset                         uint16
	ComeFrom                                         uint32
	Packets, Bytes                                   uint64
}

type xtHeader struct {
	Size     uint16
	Name     [29]byte
	Revision uint8
}

type stateMatch struct {
	xtHeader
	States uint32
	_      uint32
}

type standardTarget struct {
	xtHeader
	Verdict int32
	_       uint32
}

type errorTarget struct {
	xtHeader
	Message [30]byte
	_       [2]byte
}

// rule is one line of the table. Empty fields match everything.
type rule struct {
	in, out string
	states  uint32
	verdict int32
}

func (r rule) encode() []byte {
	var match []byte
	if r.states != 0 {
		header := xtHeader{Size: uint16(binary.Size(stateMatch{}))}
		copy(header.Name[:], "state")
		match = encode(stateMatch{xtHeader: header, States: r.states})
	}
	// An empty name is the standard target: a plain verdict.
	target := encode(standardTarget{xtHeader: xtHeader{Size: uint16(binary.Size(standardTarget{}))}, Verdict: r.verdict})
	entry := iptEntry{}
	matchCard(&entry.In, &entry.InMask, r.in)
	matchCard(&entry.Out, &entry.OutMask, r.out)
	return assemble(entry, match, target)
}

func matchCard(name, mask *[16]byte, card string) {
	if card == "" {
		return
	}
	copy(name[:], card)
	for i := range len(card) + 1 { // the end too, so that "lo" is not "lo1"
		mask[i] = 0xff
	}
}

func assemble(entry iptEntry, match, target []byte) []byte {
	size := binary.Size(entry) + len(match)
	entry.TargetOffset, entry.NextOffset = uint16(size), uint16(size+len(target))
	return bytes.Join([][]byte{encode(entry), match, target}, nil)
}

func encode(value any) []byte {
	var buffer bytes.Buffer
	if err := binary.Write(&buffer, binary.NativeEndian, value); err != nil {
		panic(err) // Only for types without a fixed size.
	}
	return buffer.Bytes()
}

func replaceFilterTable(outgoing []rule) error {
	// The last rule of each chain is its policy.
	chains := []struct {
		hook  int
		rules []rule
	}{
		{hookInput, []rule{{in: "lo", verdict: verdictAccept}, {states: stateEstablished | stateRelated, verdict: verdictAccept}, {verdict: verdictDrop}}},
		{hookForward, []rule{{verdict: verdictDrop}}},
		{hookOutput, outgoing},
	}

	replace := iptReplace{}
	copy(replace.Name[:], "filter")
	var table []byte
	for _, chain := range chains {
		replace.ValidHooks |= 1 << chain.hook
		replace.HookEntry[chain.hook] = uint32(len(table))
		for _, rule := range chain.rules {
			replace.Underflow[chain.hook] = uint32(len(table))
			table = append(table, rule.encode()...)
			replace.Entries++
		}
	}
	end := errorTarget{xtHeader: xtHeader{Size: uint16(binary.Size(errorTarget{}))}}
	copy(end.Name[:], "ERROR")
	copy(end.Message[:], "ERROR")
	table = append(table, assemble(iptEntry{}, nil, encode(end))...)
	replace.Entries++
	replace.Size = uint32(len(table))

	socket, err := unix.Socket(unix.AF_INET, unix.SOCK_RAW|unix.SOCK_CLOEXEC, unix.IPPROTO_RAW)
	if err != nil {
		return fmt.Errorf("firewall socket: %w", err)
	}
	defer unix.Close(socket)

	info := iptInfo{}
	copy(info.Name[:], "filter")
	size := uint32(unsafe.Sizeof(info))
	if _, _, errno := unix.Syscall6(unix.SYS_GETSOCKOPT, uintptr(socket), unix.IPPROTO_IP, iptGetInfo,
		uintptr(unsafe.Pointer(&info)), uintptr(unsafe.Pointer(&size)), 0); errno != 0 {
		return fmt.Errorf("read the firewall: %w", errno)
	}
	// The kernel hands back the counters of the rules that it removes.
	counters := make([][2]uint64, info.Entries)
	replace.OldEntries = info.Entries
	replace.Counters = uint64(uintptr(unsafe.Pointer(&counters[0])))
	message := append(encode(replace), table...)
	if _, _, errno := unix.Syscall6(unix.SYS_SETSOCKOPT, uintptr(socket), unix.IPPROTO_IP, iptSetReplace,
		uintptr(unsafe.Pointer(&message[0])), uintptr(len(message)), 0); errno != 0 {
		return fmt.Errorf("set the firewall: %w", errno)
	}
	runtime.KeepAlive(counters)
	return nil
}
