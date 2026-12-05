// Package hnsaudit relays the host's HNS network deletion records, written by
// calico.exe, calico-node.exe and node-service, to Kubernetes Events.
package hnsaudit

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	corev1 "k8s.io/api/core/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"

	"github.com/projectcalico/calico/libcalico-go/lib/winutils"
)

const maxEventMessage = 4096

// Report posts one Event per record not yet reported and remembers, in
// statePath, the log offset up to which every record has an Event. A record
// whose Event cannot be created is retried on the next call.
func Report(ctx context.Context, client kubernetes.Interface, nodeName, statePath string) error {
	records, end, err := winutils.ReadHNSNetworkDeletions(readOffset(statePath))
	if err != nil {
		return err
	}
	for _, record := range records {
		logrus.Warn("HNS network deletion: " + record.Message())
		_, err := client.CoreV1().Events(metav1.NamespaceDefault).Create(ctx, Event(record, nodeName), metav1.CreateOptions{})
		if err != nil && !kerrors.IsAlreadyExists(err) {
			return fmt.Errorf("report HNS network deletion of %s: %w", record.Network, err)
		}
		if err := writeOffset(statePath, record.End); err != nil {
			return err
		}
	}
	return writeOffset(statePath, end)
}

// Event is the Kubernetes Event for one deletion, attached to the Node.
func Event(record winutils.HNSNetworkDeletion, nodeName string) *corev1.Event {
	reason := "HNSNetworkDeleted"
	if record.Error != "" {
		reason = "HNSNetworkDeleteFailed"
	}
	message := record.Message()
	if len(message) > maxEventMessage {
		message = message[:maxEventMessage]
	}
	when := metav1.NewTime(record.Time)
	return &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{
			// Named by the record, so a retry after a lost response cannot
			// report one deletion twice.
			Name:      eventName(nodeName, record),
			Namespace: metav1.NamespaceDefault,
		},
		InvolvedObject: corev1.ObjectReference{
			APIVersion: "v1",
			Kind:       "Node",
			Name:       nodeName,
			UID:        types.UID(nodeName),
		},
		Reason:              reason,
		Message:             message,
		Type:                corev1.EventTypeWarning,
		Source:              corev1.EventSource{Component: "calico-node", Host: nodeName},
		FirstTimestamp:      when,
		LastTimestamp:       when,
		Count:               1,
		ReportingController: "projectcalico.org/calico-node",
		ReportingInstance:   nodeName,
	}
}

func eventName(nodeName string, record winutils.HNSNetworkDeletion) string {
	sum := sha256.Sum256([]byte(record.Time.Format(time.RFC3339Nano) + "\x00" + record.Network + "\x00" + record.ID + "\x00" + strconv.Itoa(record.PID) + "\x00" + record.Reason))
	return fmt.Sprintf("%s.hns-network-deleted.%x", nodeName, sum[:8])
}

func readOffset(path string) int64 {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	offset, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
	if err != nil || offset < 0 {
		return 0
	}
	return offset
}

func writeOffset(path string, offset int64) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	temporary := path + ".tmp"
	if err := os.WriteFile(temporary, []byte(strconv.FormatInt(offset, 10)), 0o644); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

// ReportHostEndpointRefusal posts the outstanding host endpoint refusal, if
// any, as a Warning Event on the Node. The Event is named by the record, so
// repeated calls report one refusal once.
func ReportHostEndpointRefusal(ctx context.Context, client kubernetes.Interface, nodeName string) error {
	record, err := winutils.ReadHostEndpointRefusal()
	if err != nil || record == nil {
		return err
	}
	message := record.Message()
	logrus.Error("Host endpoint replacement refused: " + message)
	if len(message) > maxEventMessage {
		message = message[:maxEventMessage]
	}
	when := metav1.NewTime(record.Time)
	sum := sha256.Sum256([]byte(record.Time.Format(time.RFC3339Nano) + "\x00" + record.ID + "\x00" + record.Reason))
	event := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{
			Name:      fmt.Sprintf("%s.host-endpoint-replacement-refused.%x", nodeName, sum[:8]),
			Namespace: metav1.NamespaceDefault,
		},
		InvolvedObject: corev1.ObjectReference{
			APIVersion: "v1",
			Kind:       "Node",
			Name:       nodeName,
			UID:        types.UID(nodeName),
		},
		Reason:              "HostEndpointReplacementRefused",
		Message:             message,
		Type:                corev1.EventTypeWarning,
		Source:              corev1.EventSource{Component: "calico-node", Host: nodeName},
		FirstTimestamp:      when,
		LastTimestamp:       when,
		Count:               1,
		ReportingController: "projectcalico.org/calico-node",
		ReportingInstance:   nodeName,
	}
	_, err = client.CoreV1().Events(metav1.NamespaceDefault).Create(ctx, event, metav1.CreateOptions{})
	if err != nil && !kerrors.IsAlreadyExists(err) {
		return fmt.Errorf("report host endpoint refusal: %w", err)
	}
	return nil
}

// ReportAll relays the deletion records and the host endpoint refusal. Each is
// reported regardless of the other failing, and both failures are returned.
func ReportAll(ctx context.Context, client kubernetes.Interface, nodeName, statePath string) error {
	return errors.Join(Report(ctx, client, nodeName, statePath), ReportHostEndpointRefusal(ctx, client, nodeName))
}
