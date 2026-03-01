const c = @cImport({
    @cInclude("srtp2/srtp.h");
});

// Types
pub const srtp_t = c.srtp_t;
pub const srtp_policy_t = c.srtp_policy_t;
pub const srtp_err_status_t = c.srtp_err_status_t;

// Status codes
pub const srtp_err_status_ok = c.srtp_err_status_ok;
pub const srtp_err_status_fail = c.srtp_err_status_fail;

// Functions
pub const srtp_init = c.srtp_init;
pub const srtp_shutdown = c.srtp_shutdown;
pub const srtp_create = c.srtp_create;
pub const srtp_dealloc = c.srtp_dealloc;
pub const srtp_protect = c.srtp_protect;
pub const srtp_unprotect = c.srtp_unprotect;
pub const srtp_protect_rtcp = c.srtp_protect_rtcp;
pub const srtp_unprotect_rtcp = c.srtp_unprotect_rtcp;

// Policy setup
pub const srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80 = c.srtp_crypto_policy_set_aes_cm_128_hmac_sha1_80;
pub const srtp_crypto_policy_set_aes_cm_128_hmac_sha1_32 = c.srtp_crypto_policy_set_aes_cm_128_hmac_sha1_32;

// Constants
pub const SRTP_MAX_TRAILER_LEN = c.SRTP_MAX_TRAILER_LEN;

// SSRC types for policy
pub const ssrc_any_inbound = c.ssrc_any_inbound;
pub const ssrc_any_outbound = c.ssrc_any_outbound;

test "srtp_bindings_compile" {
    // Verify that libsrtp2 bindings compile and init works
    const status = srtp_init();
    try @import("std").testing.expect(status == srtp_err_status_ok);
    _ = srtp_shutdown();
}
