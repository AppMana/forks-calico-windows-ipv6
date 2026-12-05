package winutils

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestHostEndpointRefusalKeepsFirstRecordUntilCleared(t *testing.T) {
	old := HostEndpointRefusalPath
	HostEndpointRefusalPath = filepath.Join(t.TempDir(), "state", "refused.json")
	t.Cleanup(func() { HostEndpointRefusalPath = old })

	if r, err := ReadHostEndpointRefusal(); err != nil || r != nil {
		t.Fatalf("no refusal expected, got %+v %v", r, err)
	}
	if err := RecordHostEndpointRefusal(NewHostEndpointRefusal("Calico_ep", "id-1", "net", "first", []string{"pod-a"})); err != nil {
		t.Fatal(err)
	}
	if err := RecordHostEndpointRefusal(NewHostEndpointRefusal("Calico_ep", "id-1", "net", "second", []string{"pod-a"})); err != nil {
		t.Fatal(err)
	}
	r, err := ReadHostEndpointRefusal()
	if err != nil || r == nil || r.Reason != "first" || !strings.Contains(r.Message(), "pod-a") {
		t.Fatalf("want the first refusal, got %+v %v", r, err)
	}
	if err := ClearHostEndpointRefusal(); err != nil {
		t.Fatal(err)
	}
	if err := ClearHostEndpointRefusal(); err != nil {
		t.Fatal(err)
	}
	if r, err := ReadHostEndpointRefusal(); err != nil || r != nil {
		t.Fatalf("refusal must be cleared, got %+v %v", r, err)
	}
}
