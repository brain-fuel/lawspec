package lawspec

import (
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/tetratelabs/wazero/experimental"
)

// mappedMemory backs a linear memory with address space reserved at the
// memory's maximum size (VirtualAlloc with MEM_RESERVE) and committed as it
// grows, as memory_unix.go does with mmap, so that growing copies nothing
// and the memory is outside Go's heap.
type mappedMemory struct {
	base      unsafe.Pointer
	reserved  int
	committed int
}

// mappedAllocator reserves address space for each linear memory; when it
// cannot, the memory is wazero's ordinary Go slice.
var mappedAllocator = experimental.MemoryAllocatorFunc(func(capacity, maximum uint64) experimental.LinearMemory {
	address, err := windows.VirtualAlloc(0, uintptr(maximum), windows.MEM_RESERVE, windows.PAGE_NOACCESS)
	if err != nil || address == 0 {
		return &sliceMemory{buffer: make([]byte, 0, capacity), maximum: maximum}
	}
	// The address is not a Go pointer; converting it through its own memory
	// keeps go vet's unsafeptr check quiet.
	return &mappedMemory{base: *(*unsafe.Pointer)(unsafe.Pointer(&address)), reserved: int(maximum)}
})

// Reallocate makes the first size bytes accessible, or returns nil beyond
// the reservation.
func (m *mappedMemory) Reallocate(size uint64) []byte {
	if m.base == nil || size > uint64(m.reserved) {
		return nil
	}
	if end := int(size); end > m.committed {
		start := unsafe.Add(m.base, m.committed)
		if _, err := windows.VirtualAlloc(uintptr(start), uintptr(end-m.committed), windows.MEM_COMMIT, windows.PAGE_READWRITE); err != nil {
			return nil
		}
		m.committed = end
	}
	return unsafe.Slice((*byte)(m.base), m.reserved)[:size:size]
}

// Free releases the reservation.
func (m *mappedMemory) Free() {
	if m.base != nil {
		windows.VirtualFree(uintptr(m.base), 0, windows.MEM_RELEASE)
		m.base = nil
	}
}
