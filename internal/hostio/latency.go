// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import "time"

// Interactively presented video is released as soon as complete. This is
// the missing-packet deadline, not a playout delay for in-order pictures.
func RepairWait(rtt time.Duration) time.Duration {
	return min(300*time.Millisecond, max(60*time.Millisecond, 35*time.Millisecond+3*rtt/2))
}

// The T7 pacer emits empty RTP padding with the video SSRC and payload
// type. V3 uses these bounds only within a completed timestamp.
const (
	VideoProbePaddingBytes = 240
	VideoProbeMaxPackets   = 384
)
