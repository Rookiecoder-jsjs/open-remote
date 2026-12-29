// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#import "include/PairingIPC.h"

NSData *ORPairingCall(NSString *label, NSString *requirement, NSData *request, BOOL certificateLookup) {
    if (request.length > 1024) return nil;
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithMachServiceName:label
                                    options:NSXPCConnectionPrivileged];
    @try {
        [connection setCodeSigningRequirement:requirement];
        connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(ORPairingIPC)];
        dispatch_semaphore_t signal = dispatch_semaphore_create(0);
        __block NSData *answer = nil;
        [connection resume];
        // NSXPC's proxy is not an ordinary Swift object. Avoid a runtime cast
        // (including checking protocol conformance) before sending the message.
        id<ORPairingIPC> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
            dispatch_semaphore_signal(signal);
        }];
        [proxy exchange:request withReply:^(NSData *value) {
            if ([value isKindOfClass:NSData.class] && value.length > 0 && value.length <= 1024)
                answer = value;
            dispatch_semaphore_signal(signal);
        }];
        // A certificate lookup can start the daemon and validate both signatures
        // for the first time after login. Live TLS signatures have a 3s caller budget.
        int64_t timeout = (certificateLookup ? 6 : 2) * NSEC_PER_SEC;
        if (dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, timeout))) return nil;
        return answer;
    } @catch (NSException *exception) {
        return nil;
    } @finally {
        [connection invalidate];
    }
}
