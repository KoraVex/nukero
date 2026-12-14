//go:build darwin

package roam

import (
	"context"
	"net"
	"os"
	"syscall"
)

// Watch reports relevant network changes (see Relevant) from the kernel's
// route socket. It needs no privileges. The channel is coalesced (capacity 1)
// and closed when ctx ends or the socket fails.
func Watch(ctx context.Context) (<-chan struct{}, error) {
	fd, err := syscall.Socket(syscall.AF_ROUTE, syscall.SOCK_RAW, syscall.AF_UNSPEC)
	if err != nil {
		return nil, err
	}
	syscall.CloseOnExec(fd)
	// Non-blocking, so os.NewFile registers it with the runtime poller and
	// Close interrupts a pending Read; a blocking fd would keep the reader
	// stuck until the kernel happened to send a message.
	if err := syscall.SetNonblock(fd, true); err != nil {
		syscall.Close(fd)
		return nil, err
	}
	f := os.NewFile(uintptr(fd), "route-socket")
	out := make(chan struct{}, 1)
	go func() {
		<-ctx.Done()
		f.Close() // unblocks Read
	}()
	go func() {
		defer close(out)
		buf := make([]byte, 64<<10)
		for {
			n, err := f.Read(buf)
			if err != nil {
				return
			}
			if relevantBatch(buf[:n], interfaceName) {
				select {
				case out <- struct{}{}:
				default:
				}
			}
		}
	}()
	return out, nil
}

func interfaceName(index int) string {
	if index <= 0 {
		return ""
	}
	ifi, err := net.InterfaceByIndex(index)
	if err != nil {
		return ""
	}
	return ifi.Name
}
