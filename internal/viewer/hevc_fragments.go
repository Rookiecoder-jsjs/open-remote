// SPDX-License-Identifier: GPL-3.0-only
package viewer

import (
	"slices"

	"github.com/pepedd864/open-remote/internal/hostio"
)

type hevcFragments struct {
	// Embedded for the common single-slice picture. Spills grow normally.
	small [64][]byte
	parts [][]byte
	size  int
	paci  bool
}

// The caller has checked FU ordering, sizes and start/end flags. As in
// Pion, borrow packet payloads until the last fragment. Keep incomplete
// NALs out of f.data: the reorder timer inspects it for keyframes.
func (f *videoFrame) appendHEVCFragment(payload []byte, end bool) bool {
	fu := &f.hevcFU
	const prefix = 4 + 2 // Annex B start code and two-byte HEVC header
	fu.size += len(payload) - 3
	if len(f.data)+prefix+fu.size > hostio.MaxFrame {
		return false
	}
	fu.parts = append(fu.parts, payload)
	if !end {
		return true
	}
	// RFC 7798 §4.4.3, no DONL. Only replace the type bits of the first
	// payload header. Write directly into the access unit owned by the
	// decoder queue, with no intermediate contiguous NAL.
	first := fu.parts[0]
	f.data = slices.Grow(f.data, prefix+fu.size)
	f.data = append(f.data, 0, 0, 0, 1, first[0]&0x81|(first[2]&0x3f)<<1, first[1])
	for _, part := range fu.parts {
		f.data = append(f.data, part[3:]...)
	}
	*fu = hevcFragments{}
	return true
}

// An incomplete HEVC FU isn't in Annex B yet. Only give it the normal
// keyframe repair window after seeing both the VPS and an IRAP FU start.
// This is a scheduling hint. Emission still requires a complete picture.
func (f *videoFrame) awaitingIRAP() bool {
	if !f.fragmented || len(f.hevcFU.parts) == 0 {
		return false
	}
	// appendHEVCFragment validates lengths and fragment order on entry.
	typ := f.hevcFU.parts[0][2] & 0x3f
	return typ >= 16 && typ <= 21 && hostio.IsHEVC(f.data)
}
