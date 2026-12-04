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
	"sync"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"github.com/projectcalico/calico/libcalico-go/lib/backend/model"
	cerrors "github.com/projectcalico/calico/libcalico-go/lib/errors"
	"github.com/projectcalico/calico/libcalico-go/lib/ipam/ipamtestutils"
	cnet "github.com/projectcalico/calico/libcalico-go/lib/net"
)

// memStore is a minimal in-memory backend for the keys ReleaseIPs touches.
type memStore struct {
	mu      sync.Mutex
	kvs     map[string]*model.KVPair
	updates map[string]int
	deletes map[string]int
}

func newMemStore() *memStore {
	return &memStore{kvs: map[string]*model.KVPair{}, updates: map[string]int{}, deletes: map[string]int{}}
}

func (m *memStore) put(kvp *model.KVPair) {
	m.mu.Lock()
	defer m.mu.Unlock()
	kvp.Revision = "1"
	m.kvs[kvp.Key.String()] = kvp
}

func (m *memStore) client() *fakeClient {
	fc := newFakeClient()
	fc.getFuncs["default"] = func(_ context.Context, key model.Key, _ string) (*model.KVPair, error) {
		m.mu.Lock()
		defer m.mu.Unlock()
		if kvp, ok := m.kvs[key.String()]; ok {
			return copyKVP(kvp), nil
		}
		return nil, cerrors.ErrorResourceDoesNotExist{Identifier: key}
	}
	fc.updateFuncs["default"] = func(_ context.Context, object *model.KVPair) (*model.KVPair, error) {
		m.mu.Lock()
		defer m.mu.Unlock()
		k := object.Key.String()
		cur, ok := m.kvs[k]
		if !ok {
			return nil, cerrors.ErrorResourceDoesNotExist{Identifier: object.Key}
		}
		if cur.Revision != object.Revision {
			return nil, cerrors.ErrorResourceUpdateConflict{Identifier: object.Key}
		}
		stored := copyKVP(object)
		stored.Revision = cur.Revision + "1"
		m.kvs[k] = stored
		m.updates[k]++
		return copyKVP(stored), nil
	}
	fc.createFuncs["default"] = func(_ context.Context, object *model.KVPair) (*model.KVPair, error) {
		m.mu.Lock()
		defer m.mu.Unlock()
		k := object.Key.String()
		if _, ok := m.kvs[k]; ok {
			return nil, cerrors.ErrorResourceAlreadyExists{Identifier: object.Key}
		}
		stored := copyKVP(object)
		stored.Revision = "1"
		m.kvs[k] = stored
		return copyKVP(stored), nil
	}
	fc.deleteKVPFuncs["default"] = func(_ context.Context, object *model.KVPair) (*model.KVPair, error) {
		m.mu.Lock()
		defer m.mu.Unlock()
		k := object.Key.String()
		if _, ok := m.kvs[k]; !ok {
			return nil, cerrors.ErrorResourceDoesNotExist{Identifier: object.Key}
		}
		delete(m.kvs, k)
		m.deletes[k]++
		return object, nil
	}
	fc.listFuncs["default"] = func(_ context.Context, list model.ListInterface, _ string) (*model.KVPairList, error) {
		m.mu.Lock()
		defer m.mu.Unlock()
		out := &model.KVPairList{}
		for _, kvp := range m.kvs {
			switch list.(type) {
			case model.BlockListOptions:
				if _, ok := kvp.Key.(model.BlockKey); ok {
					out.KVPairs = append(out.KVPairs, copyKVP(kvp))
				}
			case model.IPAMHandleListOptions:
				if _, ok := kvp.Key.(model.IPAMHandleKey); ok {
					out.KVPairs = append(out.KVPairs, copyKVP(kvp))
				}
			case model.BlockAffinityListOptions:
				o := list.(model.BlockAffinityListOptions)
				k, ok := kvp.Key.(model.BlockAffinityKey)
				if !ok || (o.Host != "" && k.Host != o.Host) || (o.AffinityType != "" && k.AffinityType != o.AffinityType) {
					continue
				}
				if o.IPVersion != 0 && ((o.IPVersion == 4) != k.CIDR.Addr().Is4()) {
					continue
				}
				out.KVPairs = append(out.KVPairs, copyKVP(kvp))
			}
		}
		return out, nil
	}
	return fc
}

func copyKVP(kvp *model.KVPair) *model.KVPair {
	c := *kvp
	switch v := kvp.Value.(type) {
	case *model.AllocationBlock:
		b := *v
		b.Allocations = append([]*int(nil), v.Allocations...)
		b.Unallocated = append([]int(nil), v.Unallocated...)
		b.Attributes = append([]model.AllocationAttribute(nil), v.Attributes...)
		b.SequenceNumberForAllocation = map[string]uint64{}
		for k, s := range v.SequenceNumberForAllocation {
			b.SequenceNumberForAllocation[k] = s
		}
		c.Value = &b
	case *model.BlockAffinity:
		a := *v
		c.Value = &a
	case *model.IPAMHandle:
		h := *v
		h.Block = map[string]int{}
		for k, n := range v.Block {
			h.Block[k] = n
		}
		c.Value = &h
	}
	return &c
}

var _ = Describe("ReleaseIPs with a leftover block of a smaller size inside a pool-size block", func() {
	const (
		poolCIDR   = "2001:db8:1::/64"
		bigCIDR    = "2001:db8:1::2000/116"
		smallCIDR  = "2001:db8:1::2f00/122"
		leakedIP   = "2001:db8:1::2f2b"
		leakedOrd  = 0x2b
		leakHandle = "k8s-pod-network.leaked"
		liveHandle = "k8s-pod-network.live"
	)

	var (
		ctx      context.Context
		store    *memStore
		ic       *ipamClient
		smallKey string
		bigKey   string
		seq      uint64
	)

	blockKVP := func(cidr string) (*model.KVPair, *testBlock) {
		_, n, err := cnet.ParseCIDR(cidr)
		Expect(err).NotTo(HaveOccurred())
		tb := &testBlock{allocationBlock: newBlock(*n, nil)}
		return &model.KVPair{Key: model.BlockKey{CIDR: model.PrefixFromIPNet(*n)}, Value: tb.AllocationBlock}, tb
	}

	BeforeEach(func() {
		ctx = context.Background()
		store = newMemStore()

		big, bigBlock := blockKVP(bigCIDR)
		bigBlock.allocate([]int{0x5}, liveHandle)
		big.Value = bigBlock.AllocationBlock
		store.put(big)
		bigKey = big.Key.String()

		small, smallBlock := blockKVP(smallCIDR)
		smallBlock.allocate([]int{leakedOrd}, leakHandle)
		smallBlock.allocate([]int{0x2c}, liveHandle)
		smallBlock.SequenceNumberForAllocation["43"] = smallBlock.SequenceNumber + 7
		seq = smallBlock.GetSequenceNumberForOrdinal(leakedOrd)
		small.Value = smallBlock.AllocationBlock
		store.put(small)
		smallKey = small.Key.String()

		store.put(&model.KVPair{
			Key:   model.IPAMHandleKey{HandleID: leakHandle},
			Value: &model.IPAMHandle{HandleID: leakHandle, Block: map[string]int{smallCIDR: 1}},
		})
		store.put(&model.KVPair{
			Key:   model.IPAMHandleKey{HandleID: liveHandle},
			Value: &model.IPAMHandle{HandleID: liveHandle, Block: map[string]int{smallCIDR: 1, bigCIDR: 1}},
		})

		pools := &ipamtestutils.IPPoolAccessor{Pools: map[string]ipamtestutils.Pool{
			poolCIDR: {CIDR: poolCIDR, BlockSize: 116, Enabled: true},
		}}
		fc := store.client()
		ic = &ipamClient{client: fc, pools: pools, blockReaderWriter: blockReaderWriter{client: fc, pools: pools}}
	})

	smallBlock := func() *model.AllocationBlock {
		return store.kvs[smallKey].Value.(*model.AllocationBlock)
	}

	It("releases the address from the block that holds it, as kube-controllers' GC asks", func() {
		unalloc, released, err := ic.ReleaseIPs(ctx, ReleaseOptions{Address: leakedIP, Handle: leakHandle, SequenceNumber: &seq})

		Expect(err).NotTo(HaveOccurred())
		Expect(unalloc).To(BeEmpty())
		Expect(released).To(HaveLen(1))
		Expect(smallBlock().Allocations[leakedOrd]).To(BeNil())
		Expect(smallBlock().Allocations[0x2c]).NotTo(BeNil(), "the other allocation in the small block stays")
		Expect(store.updates[bigKey]).To(BeZero(), "the pool-size block does not hold the address and must not be written")
		Expect(store.kvs).NotTo(HaveKey(model.IPAMHandleKey{HandleID: leakHandle}.String()), "the handle drops to zero and is deleted")
	})

	It("does the same when several addresses are released together", func() {
		other := "2001:db8:1::2003"
		unalloc, released, err := ic.ReleaseIPs(ctx,
			ReleaseOptions{Address: leakedIP, Handle: leakHandle, SequenceNumber: &seq},
			ReleaseOptions{Address: other},
			ReleaseOptions{Address: "2001:db8:1::2004"},
		)

		Expect(err).NotTo(HaveOccurred())
		Expect(released).To(HaveLen(3))
		Expect(unalloc).To(HaveLen(2), "the two addresses nobody holds are reported unallocated")
		Expect(smallBlock().Allocations[leakedOrd]).To(BeNil())
	})

	It("still refuses a stale sequence number for an address the pool-size block holds", func() {
		stale := uint64(1)
		_, _, err := ic.ReleaseIPs(ctx, ReleaseOptions{Address: "2001:db8:1::2005", Handle: liveHandle, SequenceNumber: &stale})

		Expect(err).To(HaveOccurred())
		Expect(err).To(BeAssignableToTypeOf(cerrors.ErrorResourceUpdateConflict{}))
	})

	It("does not release from the small block when the handle does not match", func() {
		_, _, err := ic.ReleaseIPs(ctx, ReleaseOptions{Address: leakedIP, Handle: "k8s-pod-network.someone-else", SequenceNumber: &seq})

		Expect(err).To(HaveOccurred())
		Expect(smallBlock().Allocations[leakedOrd]).NotTo(BeNil())
	})
})
