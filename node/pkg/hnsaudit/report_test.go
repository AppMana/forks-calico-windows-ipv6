package hnsaudit

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"github.com/projectcalico/calico/libcalico-go/lib/winutils"
)

func TestReportPostsEachDeletionOnceAndRetriesFailures(t *testing.T) {
	dir := t.TempDir()
	old := winutils.HNSNetworkDeletionLog
	winutils.HNSNetworkDeletionLog = filepath.Join(dir, "deletions.log")
	t.Cleanup(func() { winutils.HNSNetworkDeletionLog = old })
	state := filepath.Join(dir, "state", "reported")

	for _, reason := range []string{"first", "second"} {
		if err := winutils.RecordHNSNetworkDeletion(winutils.NewHNSNetworkDeletion("Calico", "id-"+reason, "L2Bridge", reason, nil)); err != nil {
			t.Fatal(err)
		}
	}
	client := fake.NewSimpleClientset()
	failures := 1
	client.PrependReactor("create", "events", func(action k8stesting.Action) (bool, runtime.Object, error) {
		event := action.(k8stesting.CreateAction).GetObject().(*corev1.Event)
		if strings.Contains(event.Message, "second") && failures > 0 {
			failures--
			return true, nil, errors.New("apiserver unavailable")
		}
		return false, nil, nil
	})

	if err := Report(context.Background(), client, "node-a", state); err == nil {
		t.Fatal("unreported deletion was not surfaced")
	}
	if err := Report(context.Background(), client, "node-a", state); err != nil {
		t.Fatal(err)
	}
	if err := Report(context.Background(), client, "node-a", state); err != nil {
		t.Fatal(err)
	}
	events, err := client.CoreV1().Events("default").List(context.Background(), metav1.ListOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var reasons []string
	for _, e := range events.Items {
		if e.InvolvedObject.Kind != "Node" || e.InvolvedObject.Name != "node-a" || e.Type != corev1.EventTypeWarning || e.Reason != "HNSNetworkDeleted" {
			t.Errorf("unexpected event %+v", e)
		}
		reasons = append(reasons, e.Message)
	}
	if len(reasons) != 2 || !strings.Contains(strings.Join(reasons, "\n"), ": first;") || !strings.Contains(strings.Join(reasons, "\n"), ": second;") {
		t.Fatalf("want each deletion exactly once, got %q", reasons)
	}
}

func TestEventMarksFailedDeletion(t *testing.T) {
	e := Event(winutils.NewHNSNetworkDeletion("Calico", "id", "L2Bridge", "why", errors.New("boom")), "node-a")
	if e.Reason != "HNSNetworkDeleteFailed" || !strings.Contains(e.Message, "error: boom") || e.Source.Host != "node-a" {
		t.Fatalf("%+v", e)
	}
}

func TestReportHostEndpointRefusalPostsOneNodeWarning(t *testing.T) {
	old := winutils.HostEndpointRefusalPath
	winutils.HostEndpointRefusalPath = filepath.Join(t.TempDir(), "refused.json")
	t.Cleanup(func() { winutils.HostEndpointRefusalPath = old })
	client := fake.NewSimpleClientset()

	if err := ReportHostEndpointRefusal(context.Background(), client, "node-a"); err != nil {
		t.Fatal(err)
	}
	if err := winutils.RecordHostEndpointRefusal(winutils.NewHostEndpointRefusal("Calico_ep", "host-ep", "net-1", "attaching it to the host failed", []string{"pod_Calico"})); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := ReportHostEndpointRefusal(context.Background(), client, "node-a"); err != nil {
			t.Fatal(err)
		}
	}
	events, err := client.CoreV1().Events("default").List(context.Background(), metav1.ListOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if len(events.Items) != 1 {
		t.Fatalf("want exactly one Event for one refusal, got %d", len(events.Items))
	}
	e := events.Items[0]
	if e.InvolvedObject.Kind != "Node" || e.InvolvedObject.Name != "node-a" || e.Type != corev1.EventTypeWarning ||
		e.Reason != "HostEndpointReplacementRefused" || !strings.Contains(e.Message, "pod_Calico") || !strings.Contains(e.Message, "attaching it to the host failed") {
		t.Fatalf("unexpected event %+v", e)
	}
}

func TestReportAllPostsTheRefusalWhenDeletionReportingFails(t *testing.T) {
	dir := t.TempDir()
	oldLog, oldRefusal := winutils.HNSNetworkDeletionLog, winutils.HostEndpointRefusalPath
	winutils.HNSNetworkDeletionLog = filepath.Join(dir, "deletions.log")
	winutils.HostEndpointRefusalPath = filepath.Join(dir, "refused.json")
	t.Cleanup(func() { winutils.HNSNetworkDeletionLog, winutils.HostEndpointRefusalPath = oldLog, oldRefusal })
	if err := winutils.RecordHNSNetworkDeletion(winutils.NewHNSNetworkDeletion("Calico", "id", "L2Bridge", "restart", nil)); err != nil {
		t.Fatal(err)
	}
	if err := winutils.RecordHostEndpointRefusal(winutils.NewHostEndpointRefusal("Calico_ep", "host-ep", "net-1", "its address is stale", []string{"pod_Calico"})); err != nil {
		t.Fatal(err)
	}
	client := fake.NewSimpleClientset()
	client.PrependReactor("create", "events", func(action k8stesting.Action) (bool, runtime.Object, error) {
		if action.(k8stesting.CreateAction).GetObject().(*corev1.Event).Reason == "HNSNetworkDeleted" {
			return true, nil, errors.New("apiserver unavailable")
		}
		return false, nil, nil
	})

	if err := ReportAll(context.Background(), client, "node-a", filepath.Join(dir, "reported")); err == nil {
		t.Fatal("the failed deletion report was not surfaced")
	}
	events, err := client.CoreV1().Events("default").List(context.Background(), metav1.ListOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if len(events.Items) != 1 || events.Items[0].Reason != "HostEndpointReplacementRefused" {
		t.Fatalf("a failed deletion report must not hold back the refusal Event, got %+v", events.Items)
	}
}
