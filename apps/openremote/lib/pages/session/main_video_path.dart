// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';

/// Single main picture only. Merged screens, window streams and detached
/// surfaces select their own textures before reaching this decision.
enum MainVideoPath {
  texture,
  macMetal,
  windowsViewport,
  mobileHdr,
  mobileNative;

  static MainVideoPath select({
    required TargetPlatform platform,
    required bool nativeVideo,
    required bool hdr,
    bool separateColorTexture = false,
  }) {
    // HDR has its own capability negotiation. An unavailable SDR output
    // must not turn a negotiated HDR picture into an SDR Flutter texture.
    return switch (platform) {
      TargetPlatform.macOS when hdr || nativeVideo => macMetal,
      TargetPlatform.windows when hdr || nativeVideo => windowsViewport,
      TargetPlatform.iOS || TargetPlatform.android
          when nativeVideo && !separateColorTexture =>
        mobileNative,
      TargetPlatform.iOS || TargetPlatform.android when hdr => mobileHdr,
      _ => texture,
    };
  }
}
