// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build darwin && !ios && cgo

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import "_cgo_export.h"

#import "../../packages/openremote_native/macos/openremote_native/Sources/PairingIPC/include/PairingIPC.h"

@interface ORPairingServer : NSObject <NSXPCListenerDelegate, ORPairingIPC>
@end

@implementation ORPairingServer
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    if (connection.effectiveUserIdentifier == 0) return NO;
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(ORPairingIPC)];
    connection.exportedObject = self;
    [connection resume];
    return YES;
}
- (void)exchange:(NSData *)request withReply:(void (^)(NSData *))reply {
    NSXPCConnection *client = NSXPCConnection.currentConnection;
    if (!client || ![request isKindOfClass:NSData.class] || request.length > 1024) {
        reply([NSData data]);
        return;
    }
    unsigned char response[1024];
    int length = ORPairingReply(client.effectiveUserIdentifier,
                                (void *)request.bytes, (int)request.length, response);
    reply([NSData dataWithBytes:response length:length]);
}
@end

int ORRun(void) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            SecCodeRef code = NULL;
            CFDictionaryRef info = NULL;
            if (SecCodeCopySelf(kSecCSDefaultFlags, &code) != errSecSuccess ||
                SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) != errSecSuccess) return 1;
            NSDictionary *signature = (__bridge NSDictionary *)info;
            NSString *label = signature[(id)kSecCodeInfoIdentifier];
            if (![label isEqualToString:@"org.openremote.app.pairing"]) return 1;
            NSArray *chain = signature[(id)kSecCodeInfoCertificates];
            if (chain.count == 0) return 1;
            NSData *leaf = (NSData *)SecCertificateCopyData((SecCertificateRef)chain.firstObject);
            if (!leaf) return 1;
            unsigned char digest[CC_SHA1_DIGEST_LENGTH];
            // The leaf fingerprint is the format of a macOS code signing requirement.
            CC_SHA1(leaf.bytes, (CC_LONG)leaf.length, digest);
            NSMutableString *fingerprint = [NSMutableString string];
            for (unsigned int i = 0; i < sizeof digest; i++) [fingerprint appendFormat:@"%02x",digest[i]];
            NSString *app = @"org.openremote.app";
            NSString *rule = [NSString stringWithFormat:@"identifier \"%@\" and certificate leaf = H\"%@\"",app,fingerprint];
            NSXPCListener *listener = [[NSXPCListener alloc] initWithMachServiceName:label];
            [listener setConnectionCodeSigningRequirement:rule];
            ORPairingServer *server = [ORPairingServer new];
            listener.delegate = server;
            NSRunLoop *loop = NSRunLoop.currentRunLoop;
            [loop addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode];
            [listener resume];
            [loop run];
            return 0;
        }
        return 1;
    }
}
