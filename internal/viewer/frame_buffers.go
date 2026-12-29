// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import "time"

// One writer and one assembler per main track. Cache only the storage of
// completed pictures, never more than 512 KiB or an extra queued frame.
const maxCachedFrame = 256 << 10

type frameBuffers chan []byte

func newFrameBuffers() frameBuffers {
	return make(frameBuffers, 2)
}

func (b frameBuffers) take() []byte {
	select {
	case p := <-b:
		return p
	default:
		return nil
	}
}

func (b frameBuffers) put(p []byte) {
	if cap(p) == 0 || cap(p) > maxCachedFrame {
		return
	}
	select {
	case b <- p[:0]:
	default:
	}
}

// Hand the allocation back only after the synchronous consumer returns.
// Frames still waiting in the FIFO and rejected frames are never reused.
func (b frameBuffers) recycleAfter(write func([]byte, time.Time)) func([]byte, time.Time) {
	if b == nil {
		return write
	}
	return func(p []byte, first time.Time) {
		write(p, first)
		b.put(p)
	}
}
