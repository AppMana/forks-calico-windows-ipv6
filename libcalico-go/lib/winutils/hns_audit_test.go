package winutils

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHNSNetworkDeletionRecordsSurviveAndResume(t *testing.T) {
	old := HNSNetworkDeletionLog
	HNSNetworkDeletionLog = filepath.Join(t.TempDir(), "log", "hns-network-deletions.log")
	t.Cleanup(func() { HNSNetworkDeletionLog = old })
	t.Setenv("CNI_COMMAND", "ADD")
	t.Setenv("CNI_CONTAINERID", "abc123")

	records, offset, err := ReadHNSNetworkDeletions(0)
	if err != nil || len(records) != 0 || offset != 0 {
		t.Fatalf("missing log: %v %v %d", records, err, offset)
	}
	if err := RecordHNSNetworkDeletion(NewHNSNetworkDeletion("Calico", "id-1", "L2Bridge", "first reason", nil)); err != nil {
		t.Fatal(err)
	}
	records, offset, err = ReadHNSNetworkDeletions(0)
	if err != nil || len(records) != 1 {
		t.Fatalf("got %v %v", records, err)
	}
	r := records[0]
	if r.Reason != "first reason" || r.Context["CNI_CONTAINERID"] != "abc123" || r.PID != os.Getpid() ||
		!strings.Contains(r.CodePath, "TestHNSNetworkDeletionRecordsSurviveAndResume") {
		t.Fatalf("incomplete record %+v", r)
	}
	if msg := r.Message(); !strings.Contains(msg, "deleted HNS network Calico id-1 (L2Bridge): first reason") || !strings.Contains(msg, "CNI_CONTAINERID=abc123") {
		t.Fatalf("message %q", msg)
	}

	if err := RecordHNSNetworkDeletion(NewHNSNetworkDeletion("External", "id-2", "L2Bridge", "second", errors.New("boom"))); err != nil {
		t.Fatal(err)
	}
	f, err := os.OpenFile(HNSNetworkDeletionLog, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString(`{"network":"partial`)
	_ = f.Close()
	records, next, err := ReadHNSNetworkDeletions(offset)
	if err != nil || len(records) != 1 || records[0].Network != "External" || !strings.Contains(records[0].Message(), "failed to delete") {
		t.Fatalf("resume read %+v %v", records, err)
	}
	if records, again, err := ReadHNSNetworkDeletions(next); err != nil || len(records) != 0 || again != next {
		t.Fatalf("partial trailing line consumed: %+v %d %v", records, again, err)
	}
}
