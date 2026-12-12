//! HTTP/2 流失败与连接清理的可选诊断。
const c = @cImport({
    @cInclude("stdlib.h");
});

pub fn enabled() bool {
    const value = c.getenv("ZLBENCH_H2_DIAG");
    return value != null and value[0] != 0 and value[0] != '0';
}
