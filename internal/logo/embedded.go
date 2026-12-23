package logo

import (
	"bytes"
	"debug/elf"
	"encoding/binary"
)

// embedded calls visit for the files in a Go program that has its web pages built
// in, as many self-hosted apps do. For each file, `go:embed` stores the address
// and length of the name, and then the same of the content.
func embedded(program []byte, visit func(path string, content []byte)) {
	file, err := elf.NewFile(bytes.NewReader(program))
	if err != nil || file.Class != elf.ELFCLASS64 || file.Section(".go.buildinfo") == nil {
		return
	}
	read := func(address, length uint64) []byte {
		for _, part := range file.Progs {
			if part.Type != elf.PT_LOAD || address < part.Vaddr || address-part.Vaddr >= part.Filesz {
				continue
			}
			start := part.Off + address - part.Vaddr
			if length > part.Filesz-(address-part.Vaddr) || start+length > uint64(len(program)) {
				return nil
			}
			return program[start : start+length]
		}
		return nil
	}
	for _, part := range file.Progs {
		if part.Type != elf.PT_LOAD || part.Flags&elf.PF_X != 0 {
			continue
		}
		data := read(part.Vaddr, part.Filesz)
		for ; len(data) >= 32; data = data[8:] {
			nameLength, size := binary.LittleEndian.Uint64(data[8:]), binary.LittleEndian.Uint64(data[24:])
			if nameLength < 5 || nameLength > 300 || size == 0 || size > maxLogoSize {
				continue
			}
			name := read(binary.LittleEndian.Uint64(data), nameLength)
			if name == nil || !imageExtension.Match(name) {
				continue
			}
			if content := read(binary.LittleEndian.Uint64(data[16:]), size); content != nil {
				visit(string(name), content)
			}
		}
	}
}
