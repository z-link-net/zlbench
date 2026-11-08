//! TLS 1.3 server identity checks for the QUIC client.
const std = @import("std");
const c = @cImport({
    @cInclude("openssl/x509.h");
    @cInclude("openssl/x509_vfy.h");
    @cInclude("openssl/x509v3.h");
    @cInclude("openssl/evp.h");
    @cInclude("openssl/rsa.h");
    @cInclude("arpa/inet.h");
});

fn readU24(b: []const u8) usize {
    return (@as(usize, b[0]) << 16) | (@as(usize, b[1]) << 8) | b[2];
}

/// Validates Certificate and CertificateVerify against the pre-CV transcript.
/// All OpenSSL objects are confined to this call and released on every path.
pub fn verify(certificate: []const u8, cv: []const u8, host: []const u8, transcript_hash: [32]u8) !void {
    if (host.len == 0 or host.len > 253 or std.mem.indexOfScalar(u8, host, 0) != null) return error.InvalidPeerName;
    var host_z: [254:0]u8 = [_:0]u8{0} ** 254;
    @memcpy(host_z[0..host.len], host);
    if (certificate.len < 4 or certificate[0] != 0) return error.InvalidCertificateMessage;
    if (readU24(certificate[1..4]) != certificate.len - 4) return error.InvalidCertificateMessage;
    var certs: [16]*c.X509 = undefined;
    var count: usize = 0;
    defer for (certs[0..count]) |cert| c.X509_free(cert);
    var p: usize = 4;
    while (p < certificate.len) {
        if (count == certs.len or certificate.len - p < 3) return error.InvalidCertificateMessage;
        const len = readU24(certificate[p..][0..3]);
        p += 3;
        if (len == 0 or len > certificate.len - p or certificate.len - p - len < 2) return error.InvalidCertificateMessage;
        var cursor: [*c]const u8 = certificate[p..].ptr;
        const start = cursor;
        const cert = c.d2i_X509(null, &cursor, @intCast(len)) orelse return error.InvalidCertificateMessage;
        certs[count] = cert;
        count += 1;
        if (@intFromPtr(cursor) - @intFromPtr(start) != len) return error.InvalidCertificateMessage;
        p += len;
        const ext_len = std.mem.readInt(u16, certificate[p..][0..2], .big);
        p += 2;
        // No certificate extensions were requested in ClientHello.
        if (ext_len != 0) return error.UnexpectedCertificateExtension;
    }
    if (count == 0) return error.InvalidCertificateMessage;

    const store = c.X509_STORE_new() orelse return error.OutOfMemory;
    defer c.X509_STORE_free(store);
    if (c.X509_STORE_set_default_paths(store) != 1) return error.TrustStoreUnavailable;
    const untrusted = c.OPENSSL_sk_new_null() orelse return error.OutOfMemory;
    defer c.OPENSSL_sk_free(untrusted);
    for (certs[1..count]) |cert| {
        if (c.OPENSSL_sk_push(untrusted, @ptrCast(cert)) <= 0) return error.OutOfMemory;
    }
    const ctx = c.X509_STORE_CTX_new() orelse return error.OutOfMemory;
    defer c.X509_STORE_CTX_free(ctx);
    if (c.X509_STORE_CTX_init(ctx, store, certs[0], @ptrCast(untrusted)) != 1) return error.CertificateValidationFailed;
    if (c.X509_STORE_CTX_set_purpose(ctx, c.X509_PURPOSE_SSL_SERVER) != 1) return error.CertificateValidationFailed;
    const param = c.X509_STORE_CTX_get0_param(ctx) orelse return error.CertificateValidationFailed;
    var addr: [16]u8 = undefined;
    if (c.inet_pton(c.AF_INET, &host_z, &addr) == 1 or c.inet_pton(c.AF_INET6, &host_z, &addr) == 1) {
        if (c.X509_VERIFY_PARAM_set1_ip_asc(param, &host_z) != 1) return error.InvalidPeerName;
    } else {
        if (c.X509_VERIFY_PARAM_set1_host(param, &host_z, host.len) != 1) return error.InvalidPeerName;
    }
    if (c.X509_verify_cert(ctx) != 1) return error.CertificateValidationFailed;

    if (cv.len < 4) return error.InvalidCertificateVerify;
    const scheme = std.mem.readInt(u16, cv[0..2], .big);
    const sig_len = std.mem.readInt(u16, cv[2..4], .big);
    if (sig_len == 0 or sig_len != cv.len - 4) return error.InvalidCertificateVerify;
    const key = c.X509_get_pubkey(certs[0]) orelse return error.InvalidCertificateVerify;
    defer c.EVP_PKEY_free(key);
    const rsa = scheme == 0x0804 or scheme == 0x0805;
    const md = switch (scheme) {
        0x0403, 0x0804 => c.EVP_sha256(),
        0x0503, 0x0805 => c.EVP_sha384(),
        else => return error.UnsupportedSignatureAlgorithm,
    };
    if (rsa) {
        if (c.EVP_PKEY_base_id(key) != c.EVP_PKEY_RSA) return error.InvalidCertificateVerify;
    } else {
        if (c.EVP_PKEY_base_id(key) != c.EVP_PKEY_EC) return error.InvalidCertificateVerify;
        var group: [80]u8 = undefined;
        var n: usize = 0;
        if (c.EVP_PKEY_get_group_name(key, &group, group.len, &n) != 1 or n >= group.len) return error.InvalidCertificateVerify;
        const expected = if (scheme == 0x0403) "prime256v1" else "secp384r1";
        if (!std.mem.eql(u8, group[0..n], expected)) return error.InvalidCertificateVerify;
    }
    var signed: [130]u8 = undefined;
    @memset(signed[0..64], 0x20);
    @memcpy(signed[64..97], "TLS 1.3, server CertificateVerify");
    signed[97] = 0;
    @memcpy(signed[98..130], &transcript_hash);
    const md_ctx = c.EVP_MD_CTX_new() orelse return error.OutOfMemory;
    defer c.EVP_MD_CTX_free(md_ctx);
    var key_ctx: ?*c.EVP_PKEY_CTX = null;
    if (c.EVP_DigestVerifyInit(md_ctx, &key_ctx, md, null, key) != 1) return error.InvalidCertificateVerify;
    if (rsa and (c.EVP_PKEY_CTX_set_rsa_padding(key_ctx, c.RSA_PKCS1_PSS_PADDING) != 1 or
        c.EVP_PKEY_CTX_set_rsa_pss_saltlen(key_ctx, c.RSA_PSS_SALTLEN_DIGEST) != 1)) return error.InvalidCertificateVerify;
    if (c.EVP_DigestVerify(md_ctx, cv[4..].ptr, sig_len, &signed, signed.len) != 1) return error.CertificateVerifyFailed;
}

test "quic_peer_verify: rejects malformed certificate and empty peer identity" {
    const zero = [_]u8{0} ** 32;
    try std.testing.expectError(error.InvalidPeerName, verify(&.{}, &.{}, "", zero));
    try std.testing.expectError(error.InvalidCertificateMessage, verify(&.{ 0, 0, 0, 4, 0 }, &.{}, "localhost", zero));
    try std.testing.expectError(error.InvalidCertificateMessage, verify(&.{ 0, 0, 0, 0 }, &.{}, "localhost", zero));
}
