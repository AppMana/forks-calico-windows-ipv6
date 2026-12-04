package winutils

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// HNSNetworkDeletionLog is the host's append-only record of every HNS network
// deletion made by Calico, whichever process made it. It outlives the CNI
// process and the calico-node container, and node-service relays each record
// to its log and to a Kubernetes Event.
var HNSNetworkDeletionLog = `C:\var\log\calico\hns-network-deletions.log`

// HNSNetworkDeletion names who deleted an HNS network and why.
type HNSNetworkDeletion struct {
	Time     time.Time         `json:"time"`
	Network  string            `json:"network"`
	ID       string            `json:"id,omitempty"`
	Type     string            `json:"type,omitempty"`
	Reason   string            `json:"reason"`
	CodePath string            `json:"codePath"`
	Process  string            `json:"process"`
	PID      int               `json:"pid"`
	PPID     int               `json:"ppid"`
	Context  map[string]string `json:"context,omitempty"`
	Error    string            `json:"error,omitempty"`
	// End is the log offset just past this record, set when it is read.
	End int64 `json:"-"`
}

// NewHNSNetworkDeletion describes a deletion by the calling process. The code
// path is the caller's own stack, from the deleting function outwards.
func NewHNSNetworkDeletion(network, id, networkType, reason string, deleteErr error) HNSNetworkDeletion {
	record := HNSNetworkDeletion{
		Time:     time.Now().UTC(),
		Network:  network,
		ID:       id,
		Type:     networkType,
		Reason:   reason,
		CodePath: callerPath(3),
		Process:  filepath.Base(os.Args[0]),
		PID:      os.Getpid(),
		PPID:     os.Getppid(),
	}
	if exe, err := os.Executable(); err == nil {
		record.Process = exe
	}
	for _, name := range []string{"CNI_COMMAND", "CNI_CONTAINERID", "CNI_ARGS"} {
		if value := os.Getenv(name); value != "" {
			if record.Context == nil {
				record.Context = map[string]string{}
			}
			record.Context[name] = value
		}
	}
	if deleteErr != nil {
		record.Error = deleteErr.Error()
	}
	return record
}

func callerPath(skip int) string {
	pcs := make([]uintptr, 16)
	n := runtime.Callers(skip, pcs)
	frames := runtime.CallersFrames(pcs[:n])
	var path []string
	for {
		frame, more := frames.Next()
		if frame.Function != "" && !strings.HasPrefix(frame.Function, "runtime.") && !strings.HasPrefix(frame.Function, "testing.") {
			path = append(path, fmt.Sprintf("%s (%s:%d)", frame.Function, filepath.Base(frame.File), frame.Line))
		}
		if !more {
			break
		}
	}
	return strings.Join(path, " <- ")
}

// Message is the one-line account used in logs and Kubernetes Events.
func (r HNSNetworkDeletion) Message() string {
	outcome := "deleted"
	if r.Error != "" {
		outcome = "failed to delete"
	}
	message := fmt.Sprintf("%s (pid %d, parent %d) %s HNS network %s", r.Process, r.PID, r.PPID, outcome, r.Network)
	if r.ID != "" {
		message += " " + r.ID
	}
	if r.Type != "" {
		message += " (" + r.Type + ")"
	}
	message += ": " + r.Reason + "; via " + r.CodePath
	if len(r.Context) > 0 {
		var context []string
		for _, name := range []string{"CNI_COMMAND", "CNI_CONTAINERID", "CNI_ARGS"} {
			if value, ok := r.Context[name]; ok {
				context = append(context, name+"="+value)
			}
		}
		message += "; " + strings.Join(context, " ")
	}
	if r.Error != "" {
		message += "; error: " + r.Error
	}
	return message
}

// RecordHNSNetworkDeletion appends one JSON line. Each record is written with
// a single write to an O_APPEND file so concurrent Calico processes never
// interleave records.
func RecordHNSNetworkDeletion(record HNSNetworkDeletion) error {
	line, err := json.Marshal(record)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(HNSNetworkDeletionLog), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(HNSNetworkDeletionLog, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	_, err = f.Write(append(line, '\n'))
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	return err
}

// ReadHNSNetworkDeletions returns the complete records after offset and the
// offset just past the last complete one. A partially written trailing line is
// left for the next read.
func ReadHNSNetworkDeletions(offset int64) ([]HNSNetworkDeletion, int64, error) {
	f, err := os.Open(HNSNetworkDeletionLog)
	if os.IsNotExist(err) {
		return nil, 0, nil
	}
	if err != nil {
		return nil, offset, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, offset, err
	}
	if offset > info.Size() {
		offset = 0
	}
	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		return nil, offset, err
	}
	reader := bufio.NewReader(f)
	var records []HNSNetworkDeletion
	for {
		line, err := reader.ReadBytes('\n')
		if err == io.EOF {
			return records, offset, nil
		}
		if err != nil {
			return records, offset, err
		}
		offset += int64(len(line))
		var record HNSNetworkDeletion
		if err := json.Unmarshal([]byte(strings.TrimSpace(string(line))), &record); err != nil {
			record = HNSNetworkDeletion{Network: "unknown", Reason: "unreadable deletion record: " + strings.TrimSpace(string(line))}
		}
		record.End = offset
		records = append(records, record)
	}
}
