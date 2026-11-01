//! Opt-in diagnostics for HTTP/2 stream failures and connection cleanup.
const c = @cImport({
    @cInclude("stdlib.h");
});

pub fn enabled() bool {
    const value = c.getenv("ZLBENCH_H2_DIAG");
    return value != null and value[0] != 0 and value[0] != '0';
}
