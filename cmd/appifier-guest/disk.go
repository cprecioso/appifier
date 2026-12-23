//go:build linux

package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Two AES-256 keys, as XTS needs.
const diskKeySize = 64

// How the disk of a library is encrypted. This is fixed here and never read from
// the library, because a header there could be edited to turn encryption off.
// Changing it needs a new document format. It is the same as:
//
//	cryptsetup open --type plain --cipher aes-xts-plain64 --key-size 512 --sector-size 4096 --key-file <64 bytes>
const (
	diskCipher     = "aes-xts-plain64"
	diskSectorSize = 4096
	// allow_discards gives deleted space back to the Mac. It shows which parts of
	// the disk are in use, but not what is in them.
	diskOptions = "4 allow_discards sector_size:4096 no_read_workqueue no_write_workqueue"
)

// disk runs in the virtual machine's root, before any container:
//
//	open <vsock port> <device>      unlock the library's disk
//	format <vsock port> <device>    the same for a new disk, and make a file system
//	scratch <vsock port> <device>   a file system under a key that nobody ever sees
//
// It takes the key from the Mac over vsock, except for scratch, and answers with the
// path of the unlocked device, or "error" and the reason. The key is never an
// argument, a variable or a file.
func disk(arguments []string) error {
	if len(arguments) != 3 {
		return errors.New("usage: disk open|format|scratch <vsock port> <device>")
	}
	port, err := strconv.ParseUint(arguments[1], 10, 32)
	if err != nil {
		return err
	}
	mac, err := acceptMac(uint32(port))
	if err != nil {
		return err
	}
	defer mac.Close()
	device, err := unlock(mac, arguments[0], arguments[2])
	if err != nil {
		fmt.Fprintf(mac, "error %v\n", err)
		return err
	}
	fmt.Fprintln(mac, device)
	return nil
}

func unlock(mac io.Reader, action, device string) (string, error) {
	name, source, options := "library", mac, []string{"-J", "size=64"}
	switch action {
	case "open", "format":
	case "scratch":
		name, source, options = "scratch", rand.Reader, []string{"-O", "^has_journal"}
	default:
		return "", fmt.Errorf("unknown action %q", action)
	}
	key := make([]byte, diskKeySize)
	defer clear(key)
	if _, err := io.ReadFull(source, key); err != nil {
		return "", fmt.Errorf("receive the key: %w", err)
	}
	opened, err := openEncrypted(device, name, key)
	if err != nil || action == "open" {
		return opened, err
	}
	return opened, makeFileSystem(opened, options...)
}

// acceptMac waits for one connection from the Mac. Nothing else can connect at
// this point, but the key is worth a check.
func acceptMac(port uint32) (*os.File, error) {
	listener, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("vsock socket: %w", err)
	}
	defer unix.Close(listener)
	if err := unix.Bind(listener, &unix.SockaddrVM{CID: unix.VMADDR_CID_ANY, Port: port}); err != nil {
		return nil, fmt.Errorf("vsock bind: %w", err)
	}
	if err := unix.Listen(listener, 1); err != nil {
		return nil, fmt.Errorf("vsock listen: %w", err)
	}
	for {
		connection, peer, err := unix.Accept4(listener, unix.SOCK_CLOEXEC)
		if err == unix.EINTR || err == unix.ECONNABORTED {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("vsock accept: %w", err)
		}
		if address, ok := peer.(*unix.SockaddrVM); ok && address.CID == unix.VMADDR_CID_HOST {
			return os.NewFile(uintptr(connection), "vsock"), nil
		}
		unix.Close(connection)
	}
}

// makeFileSystem formats a device. Large groups and no zeroing keep a new library
// small. Leaving out the zeroing is safe: what the disk held before reads as noise
// under a new key.
func makeFileSystem(device string, options ...string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	arguments := []string{"-q", "-F", "-t", "ext4", "-m", "0", "-G", "4096", "-E", "lazy_itable_init=1,lazy_journal_init=1,nodiscard"}
	command := exec.Command(filepath.Join(filepath.Dir(self), "mke2fs"), append(append(arguments, options...), device)...)
	if output, err := command.CombinedOutput(); err != nil {
		return fmt.Errorf("mke2fs: %w: %s", err, bytes.TrimSpace(output))
	}
	return nil
}

// The kernel's device mapper, from include/uapi/linux/dm-ioctl.h.
type dmHeader struct {
	Version                          [3]uint32
	DataSize, DataStart, TargetCount uint32
	OpenCount                        int32
	Flags, EventNumber, _            uint32
	Device                           uint64
	Name                             [128]byte
	UUID                             [129]byte
	_                                [7]byte
}

type dmTarget struct {
	Start, Length uint64
	Status        int32
	Next          uint32
	Type          [16]byte
}

const (
	dmCreate = 3
	dmRemove = 4
	dmResume = 6
	dmLoad   = 9
	// Makes the kernel wipe its copy of the request, which has the key.
	dmSecureData = 1 << 15
)

// openEncrypted puts a decrypting device on top of a device, and returns its path.
func openEncrypted(device, name string, key []byte) (string, error) {
	file, err := os.OpenFile(device, os.O_RDWR, 0)
	if err != nil {
		return "", err
	}
	defer file.Close()
	var size uint64
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, file.Fd(), unix.BLKGETSIZE64, uintptr(unsafe.Pointer(&size))); errno != 0 {
		return "", fmt.Errorf("size of %s: %w", device, errno)
	}
	size -= size % diskSectorSize

	// "<cipher> <key> <number of the first sector> <device> <first sector> <options>"
	table := []byte(diskCipher + " ")
	table = hex.AppendEncode(table, key)
	table = fmt.Appendf(table, " 0 %s 0 %s\x00", device, diskOptions)
	defer clear(table)

	created, err := deviceMapper(dmCreate, name, nil)
	if err != nil {
		return "", fmt.Errorf("create the device: %w", err)
	}
	target := dmTarget{Length: size / 512}
	copy(target.Type[:], "crypt")
	var request bytes.Buffer
	binary.Write(&request, binary.LittleEndian, target)
	request.Write(table)
	for request.Len()%8 != 0 {
		request.WriteByte(0)
	}
	defer clear(request.Bytes())
	if _, err := deviceMapper(dmLoad, name, request.Bytes()); err != nil {
		deviceMapper(dmRemove, name, nil)
		return "", fmt.Errorf("set up encryption: %w", err)
	}
	if _, err := deviceMapper(dmResume, name, nil); err != nil {
		deviceMapper(dmRemove, name, nil)
		return "", fmt.Errorf("start encryption: %w", err)
	}
	return fmt.Sprintf("/dev/dm-%d", unix.Minor(created)), nil
}

func deviceMapper(command uintptr, name string, data []byte) (device uint64, err error) {
	control, err := os.OpenFile("/dev/mapper/control", os.O_RDWR, 0)
	if err != nil {
		return 0, err
	}
	defer control.Close()

	header := dmHeader{Version: [3]uint32{4, 0, 0}, Flags: dmSecureData}
	header.DataStart = uint32(binary.Size(header))
	header.DataSize = header.DataStart + uint32(len(data))
	if len(data) > 0 {
		header.TargetCount = 1
	}
	copy(header.Name[:], name)
	var request bytes.Buffer
	request.Grow(int(header.DataSize))
	binary.Write(&request, binary.LittleEndian, header)
	request.Write(data)
	raw := request.Bytes()
	defer clear(raw)

	// _IOWR(0xfd, command, struct dm_ioctl)
	number := 3<<30 | uintptr(header.DataStart)<<16 | 0xfd<<8 | command
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, control.Fd(), number, uintptr(unsafe.Pointer(&raw[0]))); errno != 0 {
		return 0, errno
	}
	return binary.LittleEndian.Uint64(raw[unsafe.Offsetof(header.Device):]), nil
}

// isPlainName keeps names from the Mac from becoming paths.
func isPlainName(name string) bool {
	return name != "" && !strings.HasPrefix(name, ".") && !strings.Contains(name, "/")
}
