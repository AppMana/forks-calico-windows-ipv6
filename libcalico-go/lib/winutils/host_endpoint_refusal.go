package winutils

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// HostEndpointRefusalPath holds the record of a refused replacement of the
// HNS host endpoint. Its presence keeps calico-node-windows unready, and
// node-service relays it as a Warning Event on the Node, until a later
// reconciliation finds the host endpoint attached and removes it.
var HostEndpointRefusalPath = `C:\var\lib\calico\host-endpoint-replacement-refused.json`

// HostEndpointRefusal names the host endpoint Calico refused to replace and the
// pod endpoints that replacing it would have cut off from the host.
type HostEndpointRefusal struct {
	Time          time.Time `json:"time"`
	Endpoint      string    `json:"endpoint"`
	ID            string    `json:"id"`
	Network       string    `json:"network"`
	Reason        string    `json:"reason"`
	LiveEndpoints []string  `json:"liveEndpoints"`
	Process       string    `json:"process"`
	PID           int       `json:"pid"`
}

// NewHostEndpointRefusal describes a refusal by the calling process.
func NewHostEndpointRefusal(endpoint, id, network, reason string, liveEndpoints []string) HostEndpointRefusal {
	record := HostEndpointRefusal{
		Time:          time.Now().UTC(),
		Endpoint:      endpoint,
		ID:            id,
		Network:       network,
		Reason:        reason,
		LiveEndpoints: liveEndpoints,
		Process:       filepath.Base(os.Args[0]),
		PID:           os.Getpid(),
	}
	if exe, err := os.Executable(); err == nil {
		record.Process = exe
	}
	return record
}

// Message is the one-line account used in logs and Kubernetes Events.
func (r HostEndpointRefusal) Message() string {
	return fmt.Sprintf("%s (pid %d) refused to replace HNS host endpoint %s %s on network %s: %s; replacing it would cut %d pod endpoint(s) off from the host: %s. Drain the node and recover it deliberately.",
		r.Process, r.PID, r.Endpoint, r.ID, r.Network, r.Reason, len(r.LiveEndpoints), strings.Join(r.LiveEndpoints, ", "))
}

// RecordHostEndpointRefusal keeps the first refusal until it is cleared, so a
// condition that every CNI ADD rediscovers is reported once.
func RecordHostEndpointRefusal(record HostEndpointRefusal) error {
	if _, err := os.Stat(HostEndpointRefusalPath); err == nil {
		return nil
	} else if !os.IsNotExist(err) {
		return err
	}
	data, err := json.Marshal(record)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(HostEndpointRefusalPath), 0o755); err != nil {
		return err
	}
	temporary := fmt.Sprintf("%s.%d.tmp", HostEndpointRefusalPath, os.Getpid())
	if err := os.WriteFile(temporary, data, 0o644); err != nil {
		return err
	}
	return os.Rename(temporary, HostEndpointRefusalPath)
}

// ReadHostEndpointRefusal returns the outstanding refusal, or nil.
func ReadHostEndpointRefusal() (*HostEndpointRefusal, error) {
	data, err := os.ReadFile(HostEndpointRefusalPath)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var record HostEndpointRefusal
	if err := json.Unmarshal(data, &record); err != nil {
		return &HostEndpointRefusal{Endpoint: "unknown", Reason: "unreadable refusal record: " + strings.TrimSpace(string(data))}, nil
	}
	return &record, nil
}

// ClearHostEndpointRefusal removes the record once the host endpoint is
// attached again.
func ClearHostEndpointRefusal() error {
	if err := os.Remove(HostEndpointRefusalPath); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}
