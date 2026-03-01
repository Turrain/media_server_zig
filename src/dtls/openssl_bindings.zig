const c = @cImport({
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
    @cInclude("openssl/bio.h");
    @cInclude("openssl/x509.h");
    @cInclude("openssl/evp.h");
    @cInclude("openssl/rand.h");
    @cInclude("openssl/srtp.h");
    @cInclude("openssl/asn1.h");
});

// Re-export OpenSSL types as public
pub const SSL_CTX = c.SSL_CTX;
pub const SSL = c.SSL;
pub const BIO = c.BIO;
pub const BIO_METHOD = c.BIO_METHOD;
pub const X509 = c.X509;
pub const EVP_PKEY = c.EVP_PKEY;
pub const SSL_METHOD = c.SSL_METHOD;

// Methods
pub const DTLS_server_method = c.DTLS_server_method;
pub const DTLS_client_method = c.DTLS_client_method;

// SSL_CTX functions
pub const SSL_CTX_new = c.SSL_CTX_new;
pub const SSL_CTX_free = c.SSL_CTX_free;
pub const SSL_CTX_use_certificate = c.SSL_CTX_use_certificate;
pub const SSL_CTX_use_PrivateKey = c.SSL_CTX_use_PrivateKey;
pub const SSL_CTX_set_tlsext_use_srtp = c.SSL_CTX_set_tlsext_use_srtp;

// SSL functions
pub const SSL_new = c.SSL_new;
pub const SSL_free = c.SSL_free;
pub const SSL_set_bio = c.SSL_set_bio;
pub const SSL_do_handshake = c.SSL_do_handshake;
pub const SSL_read = c.SSL_read;
pub const SSL_write = c.SSL_write;
pub const SSL_get_error = c.SSL_get_error;
pub const SSL_set_accept_state = c.SSL_set_accept_state;
pub const SSL_set_connect_state = c.SSL_set_connect_state;
pub const SSL_export_keying_material = c.SSL_export_keying_material;
pub const SSL_get_selected_srtp_profile = c.SSL_get_selected_srtp_profile;

// SSL error codes
pub const SSL_ERROR_NONE = c.SSL_ERROR_NONE;
pub const SSL_ERROR_WANT_READ = c.SSL_ERROR_WANT_READ;
pub const SSL_ERROR_WANT_WRITE = c.SSL_ERROR_WANT_WRITE;
pub const SSL_ERROR_SSL = c.SSL_ERROR_SSL;

// BIO functions
pub const BIO_new = c.BIO_new;
pub const BIO_s_mem = c.BIO_s_mem;
pub const BIO_read = c.BIO_read;
pub const BIO_write = c.BIO_write;
pub const BIO_ctrl_pending = c.BIO_ctrl_pending;

// X509 functions
pub const X509_new = c.X509_new;
pub const X509_free = c.X509_free;
pub const X509_set_version = c.X509_set_version;
pub const X509_set_pubkey = c.X509_set_pubkey;
pub const X509_sign = c.X509_sign;
pub const X509_digest = c.X509_digest;

// EVP functions
pub const EVP_sha256 = c.EVP_sha256;
pub const EVP_PKEY_free = c.EVP_PKEY_free;
pub const EVP_PKEY_Q_keygen = c.EVP_PKEY_Q_keygen;
pub const OSSL_LIB_CTX = c.OSSL_LIB_CTX;

/// Generate an EC key pair (replacement for EVP_EC_gen macro)
pub fn generateEcKey(curve: [*c]const u8) ?*EVP_PKEY {
    return EVP_PKEY_Q_keygen(@as(?*OSSL_LIB_CTX, null), @as([*c]const u8, null), "EC", curve);
}

// Error functions
pub const ERR_get_error = c.ERR_get_error;
pub const ERR_error_string_n = c.ERR_error_string_n;

// DTLS timeout/retransmit
pub const DTLSv1_get_timeout = c.DTLSv1_get_timeout;
pub const DTLSv1_handle_timeout = c.DTLSv1_handle_timeout;

// Additional SSL functions
pub const SSL_is_init_finished = c.SSL_is_init_finished;
pub const SSL_ERROR_SYSCALL = c.SSL_ERROR_SYSCALL;
pub const SSL_ERROR_ZERO_RETURN = c.SSL_ERROR_ZERO_RETURN;

// SRTP protection profile
pub const SRTP_PROTECTION_PROFILE = c.SRTP_PROTECTION_PROFILE;

// X509 additional
pub const X509_gmtime_adj = c.X509_gmtime_adj;
pub const X509_get_serialNumber = c.X509_get_serialNumber;
pub const X509_NAME_add_entry_by_txt = c.X509_NAME_add_entry_by_txt;
pub const X509_get_subject_name = c.X509_get_subject_name;
pub const X509_set_issuer_name = c.X509_set_issuer_name;
pub const ASN1_INTEGER_set = c.ASN1_INTEGER_set;
pub const MBSTRING_ASC = c.MBSTRING_ASC;
pub const NID_commonName = c.NID_commonName;

// Timeval for DTLSv1_get_timeout
pub const timeval = c.timeval;

// X509 notBefore/notAfter accessors (these are macros in OpenSSL)
pub const X509_getm_notBefore = c.X509_getm_notBefore;
pub const X509_getm_notAfter = c.X509_getm_notAfter;
pub const ASN1_TIME = c.ASN1_TIME;

/// Get the last OpenSSL error as a string
pub fn getLastError() [256]u8 {
    var buf: [256]u8 = undefined;
    const err_code = ERR_get_error();
    ERR_error_string_n(err_code, &buf, buf.len);
    return buf;
}

test "openssl_bindings_compile" {
    // Verify that OpenSSL bindings compile and basic functions are callable
    const method = DTLS_server_method();
    try @import("std").testing.expect(method != null);
}
