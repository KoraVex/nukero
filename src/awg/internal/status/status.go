// Package status publishes the daemon state as a small JSON document, written
// atomically (temp file + rename in the same directory, mode 0644). It holds
// counters and timestamps only: never keys, endpoints or destinations.
package status

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

// Status is the published document.
type Status struct {
	PID               int    `json:"pid"`
	Up                bool   `json:"up"`
	LastHandshakeUnix int64  `json:"lastHandshakeUnix"`
	HandshakeRTTMs    *int64 `json:"handshakeRttMs"`
	RxBytes           uint64 `json:"rxBytes"`
	TxBytes           uint64 `json:"txBytes"`
	TCPConns          int64  `json:"tcpConns"`
	UDPFlows          int64  `json:"udpFlows"`
	UpdatedUnix       int64  `json:"updatedUnix"`
}

// Write replaces path atomically with st.
func Write(path string, st Status) error {
	if path == "" {
		return nil
	}
	data, err := json.Marshal(st)
	if err != nil {
		return err
	}
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".status-*.tmp")
	if err != nil {
		return errors.New("status: cannot create temp file in status directory")
	}
	name := tmp.Name()
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(name)
		}
	}()
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		_ = tmp.Close()
		return errors.New("status: write failed")
	}
	if err := tmp.Chmod(0o644); err != nil {
		_ = tmp.Close()
		return errors.New("status: chmod failed")
	}
	if err := tmp.Close(); err != nil {
		return errors.New("status: close failed")
	}
	if err := os.Rename(name, path); err != nil {
		return errors.New("status: rename failed")
	}
	ok = true
	return nil
}
