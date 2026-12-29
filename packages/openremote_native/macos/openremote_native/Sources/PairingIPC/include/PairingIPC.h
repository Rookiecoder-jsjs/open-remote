// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@protocol ORPairingIPC <NSObject>
- (void)exchange:(NSData *)request withReply:(void (^)(NSData *))reply;
@end

// Keep protocol metadata and the NSProxy message send on the Objective-C side.
FOUNDATION_EXPORT NSData *_Nullable ORPairingCall(NSString *label, NSString *requirement,
                                                 NSData *request, BOOL certificateLookup)
    API_AVAILABLE(macos(13.0));
NS_ASSUME_NONNULL_END
