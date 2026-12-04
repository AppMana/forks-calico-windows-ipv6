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

package ipam

import (
	"context"
	"errors"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	v3 "github.com/projectcalico/api/pkg/apis/projectcalico/v3"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/projectcalico/calico/libcalico-go/lib/apis/internalapi"
	"github.com/projectcalico/calico/libcalico-go/lib/backend/model"
	"github.com/projectcalico/calico/libcalico-go/lib/ipam/ipamtestutils"
	cnet "github.com/projectcalico/calico/libcalico-go/lib/net"
)

var _ = Describe("AutoAssign on a one-block-per-host node whose only block is reserved", func() {
	const (
		host      = "win-1"
		poolCIDR  = "2001:db8:2::/64"
		oldCIDR   = "2001:db8:2::2f00/122"
		podHandle = "k8s-pod-network.running"
	)

	var (
		ctx    context.Context
		store  *memStore
		ic     *ipamClient
		oldNet cnet.IPNet
		rsvd   = &HostReservedAttr{StartOfBlock: 3, EndOfBlock: 1, Handle: WindowsReservedHandle, Note: "windows host rsvd"}
	)

	affinityKey := func(cidr cnet.IPNet) model.BlockAffinityKey {
		return model.BlockAffinityKey{CIDR: model.PrefixFromIPNet(cidr), Host: host, AffinityType: string(AffinityTypeHost)}
	}

	assign := func() (*IPAMAssignments, error) {
		_, v6, err := ic.AutoAssign(ctx, AutoAssignArgs{
			Num6:                  1,
			Hostname:              host,
			MaxBlocksPerHost:      1,
			HostReservedAttrIPv6s: rsvd,
			IntendedUse:           v3.IPPoolAllowedUseWorkload,
		})
		return v6, err
	}

	BeforeEach(func() {
		ctx = context.WithValue(context.Background(), "windowsHost", "windows")
		store = newMemStore()

		_, n, err := cnet.ParseCIDR(oldCIDR)
		Expect(err).NotTo(HaveOccurred())
		oldNet = *n
		tb := &testBlock{allocationBlock: newBlock(oldNet, rsvd)}
		aff := "host:" + host
		tb.Affinity = &aff
		store.put(&model.KVPair{Key: model.BlockKey{CIDR: model.PrefixFromIPNet(oldNet)}, Value: tb.AllocationBlock})
		store.put(&model.KVPair{Key: affinityKey(oldNet), Value: &model.BlockAffinity{State: model.StateConfirmed}})

		store.put(&model.KVPair{Key: model.IPAMConfigKey{}, Value: &model.IPAMConfig{StrictAffinity: true, AutoAllocateBlocks: true}})
		node := internalapi.NewNode()
		node.Name = host
		store.put(&model.KVPair{Key: model.ResourceKey{Kind: internalapi.KindNode, Name: host}, Value: node})

		pools := &ipamtestutils.IPPoolAccessor{Pools: map[string]ipamtestutils.Pool{
			poolCIDR: {CIDR: poolCIDR, BlockSize: 116, Enabled: true},
		}}
		reservations := &ipamtestutils.FakeReservations{Reservations: []v3.IPReservation{{
			ObjectMeta: metav1.ObjectMeta{Name: "old-blocks"},
			Spec:       v3.IPReservationSpec{ReservedCIDRs: []string{oldCIDR}},
		}}}
		fc := store.client()
		ic = &ipamClient{client: fc, pools: pools, blockReaderWriter: blockReaderWriter{client: fc, pools: pools}, reservations: reservations}
	})

	It("releases the emptied reserved block and assigns from a new one", func() {
		v6, err := assign()

		Expect(err).NotTo(HaveOccurred())
		Expect(v6.IPs).To(HaveLen(1))
		Expect(oldNet.Contains(v6.IPs[0].IP)).To(BeFalse(), "the address must come from outside the reserved block")
		Expect(store.kvs).NotTo(HaveKey(model.BlockKey{CIDR: model.PrefixFromIPNet(oldNet)}.String()), "the empty reserved block is deleted")
		Expect(store.kvs).NotTo(HaveKey(affinityKey(oldNet).String()), "and its affinity released")
	})

	It("keeps the per-host limit while the reserved block still holds a pod's address", func() {
		k := model.BlockKey{CIDR: model.PrefixFromIPNet(oldNet)}.String()
		tb := &testBlock{allocationBlock: allocationBlock{store.kvs[k].Value.(*model.AllocationBlock)}}
		tb.allocate([]int{5}, podHandle)

		_, err := assign()

		Expect(errors.Is(err, ErrBlockLimit)).To(BeTrue(), "got %v", err)
		Expect(store.kvs).To(HaveKey(k), "a block with a running pod is never released")
		Expect(store.kvs).To(HaveKey(affinityKey(oldNet).String()))
	})
})
