//! QUIC 对端证书校验适配：从 zlquic 再导出校验入口与策略。
pub const verify = @import("zlquic").client_peer_verify.verify;
pub const Policy = @import("zlquic").client_peer_verify.Policy;
