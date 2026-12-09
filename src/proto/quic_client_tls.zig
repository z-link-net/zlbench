//! QUIC 客户端 TLS 适配：从 zlquic 再导出客户端 TLS 设施。
const zlquic = @import("zlquic");

pub const QuicClientTls = zlquic.client_tls.QuicClientTls;
pub const QuicKeySet = zlquic.client_tls.QuicKeySet;
pub const fillRandom = zlquic.client_tls.fillRandom;
