// Copyright (c) 2026 Tigera, Inc. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package ipsets

import (
	"reflect"
	"testing"

	felixipsets "github.com/projectcalico/calico/felix/ipsets"
)

func TestGetIPSetMembers_DeterministicSortedOrder(t *testing.T) {
	v4 := NewIPSets(NewIPVersionConfig(IPFamilyV4))
	v4.SetCallback(func(string) {})

	membersA := []string{"10.0.0.9/32", "10.0.0.2/32", "10.0.0.1/32", "10.0.0.5/32", "fd00::1/128"}
	membersB := []string{"10.0.0.1/32", "10.0.0.5/32", "10.0.0.2/32", "10.0.0.9/32"}
	want := []string{"10.0.0.1/32", "10.0.0.2/32", "10.0.0.5/32", "10.0.0.9/32"}

	v4.AddOrReplaceIPSet(IPSetMetadata{SetID: "s1", Type: felixipsets.IPSetTypeHashNet}, membersA)
	v4.AddOrReplaceIPSet(IPSetMetadata{SetID: "s2", Type: felixipsets.IPSetTypeHashNet}, membersB)

	for range 20 {
		if got := v4.GetIPSetMembers("s1"); !reflect.DeepEqual(got, want) {
			t.Fatalf("GetIPSetMembers(s1) = %v, want sorted %v", got, want)
		}
		if got := v4.GetIPSetMembers("s2"); !reflect.DeepEqual(got, want) {
			t.Fatalf("GetIPSetMembers(s2) = %v, want sorted %v", got, want)
		}
	}
}

func TestHasIPSet_DistinguishesEmptyFromMissing(t *testing.T) {
	v4 := NewIPSets(NewIPVersionConfig(IPFamilyV4))
	v4.SetCallback(func(string) {})

	if v4.HasIPSet("missing") {
		t.Fatal("HasIPSet(missing) = true, want false")
	}

	v4.AddOrReplaceIPSet(IPSetMetadata{SetID: "empty-v4", Type: felixipsets.IPSetTypeHashIP}, []string{"fd00::1"})
	if !v4.HasIPSet("empty-v4") {
		t.Fatal("HasIPSet(empty-v4) = false after AddOrReplaceIPSet, want true")
	}
	if got := v4.GetIPSetMembers("empty-v4"); got != nil {
		t.Fatalf("GetIPSetMembers(empty-v4) = %v, want nil", got)
	}

	v4.AddMembers("empty-v4", []string{"10.0.0.4"})
	v4.RemoveMembers("empty-v4", []string{"10.0.0.4"})
	if !v4.HasIPSet("empty-v4") {
		t.Fatal("HasIPSet(empty-v4) = false after last member removed, want true")
	}

	v4.RemoveIPSet("empty-v4")
	if v4.HasIPSet("empty-v4") {
		t.Fatal("HasIPSet(empty-v4) = true after RemoveIPSet, want false")
	}
}
