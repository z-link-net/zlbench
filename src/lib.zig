//! zlbench 可选子系统装配：按 build_options 裁剪 webui / agent / orchestrator。
//!
//! 默认三个开关全开（全功能构建）。关闭时把对应模块替换为空结构体，使入口分派
//! 处可以在 comptime 分支里引用而不实例化整棵子树。核心分布式执行仍直接依赖
//! orchestrator/cluster.zig（run/ladder/soak/adaptive/capacity/doctor 都会用到），
//! 因此 `-Dorchestrator=false` 裁剪的是 cluster 子命令与 agent cluster 表面。
const build_options = @import("build_options");

pub const webui = if (build_options.webui) @import("webui/webui.zig") else struct {};
pub const agent = if (build_options.agent) @import("agent/agent.zig") else struct {};
pub const orchestrator = if (build_options.orchestrator) @import("orchestrator/cluster.zig") else struct {};
pub const cluster_manager = if (build_options.orchestrator) @import("orchestrator/cluster_manager.zig") else struct {};
