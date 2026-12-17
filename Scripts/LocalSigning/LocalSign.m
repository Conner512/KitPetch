// Build helper for the macOS 27 SDK. Never linked into KitPetch.
// The Security framework's signing SPI calls our local SecKey callback. There
// is no network signer, credential import, keychain write or trust override.
#import <Foundation/Foundation.h>
#import <Security/Security.h>

typedef CFDataRef (^DigestSigner)(CFDataRef, uint32_t, SecKeyAlgorithm);
extern OSStatus SecCodeSignerRemoteCreate(CFDictionaryRef, SecCSFlags, CFTypeRef *, CFErrorRef *);
extern OSStatus SecCodeSignerRemoteAddCertificateChain(CFTypeRef, CFArrayRef, SecCSFlags, CFErrorRef *);
extern OSStatus SecCodeSignerRemoteAddSignature(CFTypeRef, SecStaticCodeRef, SecCSFlags, DigestSigner, CFErrorRef *);

static int fail(const char *step, OSStatus result) {
    fprintf(stderr, "KitPetch local signing: %s (%d)\n", step, (int)result);
    return 1;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3 || NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 27)
            return fail("expected macOS 27, app path and certificate", errSecParam);
        NSURL *url = [NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        NSBundle *app = [NSBundle bundleWithURL:url];
        if (![url.lastPathComponent isEqual:@"KitPetch.app"] ||
            ![app.bundleIdentifier isEqual:@"com.conner.kitpetch"] ||
            ![app.executableURL.lastPathComponent isEqual:@"KitPetch"])
            return fail("unexpected product", errSecParam);

        NSData *certData = [NSData dataWithContentsOfFile:@(argv[2])];
        NSData *der = NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
        if (!certData.length || !der.length) return fail("identity not found", errSecItemNotFound);
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)certData);
        NSDictionary *attrs = @{(__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
                                (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate};
        SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)der, (__bridge CFDictionaryRef)attrs, NULL);
        if (!cert || !key) return fail("invalid credentials", errSecDecode);
        SecIdentityRef identity = SecIdentityCreate(NULL, cert, key);
        if (!identity) return fail("key and certificate mismatch", errSecParam);

        SecStaticCodeRef product = NULL;
        OSStatus result = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, 0, &product);
        if (result) return fail("read product", result);
        CFTypeRef signer = NULL;
        CFErrorRef error = NULL;
        result = SecCodeSignerRemoteCreate((__bridge CFDictionaryRef)@{}, 0, &signer, &error);
        if (result || !signer) return fail("initialize signer", result);
        NSArray *chain = @[(__bridge id)cert];
        result = SecCodeSignerRemoteAddCertificateChain(signer, (__bridge CFArrayRef)chain, 0, &error);
        if (result) return fail("load certificate", result);
        __block int requests = 0;
        result = SecCodeSignerRemoteAddSignature(signer, product, 0,
            ^CFDataRef(CFDataRef digest, uint32_t hash, SecKeyAlgorithm algorithm) {
                if (++requests != 1 || hash != kSecCodeSignatureHashSHA256 || CFDataGetLength(digest) != 32 ||
                    !CFEqual(algorithm, kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256)) return NULL;
                return SecKeyCreateSignature(key, algorithm, digest, NULL);
            }, &error);
        if (result || requests != 1) return fail("sign product", result);
        CFRelease(signer);
        CFRelease(product);
        CFRelease(identity);
        CFRelease(cert);
        CFRelease(key);
    }
    return 0;
}
