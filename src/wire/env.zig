//! What a wire adapter may read from the kernel.
//!
//! The adapters encode a request for one provider: they choose the body
//! shape, the cache markers and the reasoning fields. They must not read or
//! change session state, so they do not see a `*Kernel`. `WireEnv` carries
//! the few read-only facts a body depends on, and `llm.zig` builds it once
//! per request.
//!
//! `scripts/check_boundaries.py` fails the build when a file under `src/wire/`
//! imports anything outside the shared contract (config, catalog, json, util,
//! media, subscription), `llm.zig`, `std` and the wire layer itself, or names
//! the `Kernel` type in code. The whitelist is deliberate: a new kernel module
//! stays out of reach until someone adds it here.

const std = @import("std");
const config = @import("../config.zig");
const catalog = @import("../catalog.zig");
const llm = @import("../llm.zig");

pub const WireEnv = struct {
    cfg: *const config.Config,
    catalog: *const catalog.Catalog,
    /// A scripted provider is answering: send the whole history inline.
    mock: bool = false,

    /// Built from the kernel by `llm.zig`. The parameter is structural
    /// rather than a `*Kernel` so this file never names the kernel type; a
    /// caller that passes something else is a compile error at the field
    /// access, which is exactly the check we want.
    pub fn init(k: anytype) WireEnv {
        const K = @TypeOf(k.*);
        if (@TypeOf(k) != *K and @TypeOf(k) != *const K) @compileError("WireEnv.init takes a pointer to the kernel");
        return .{ .cfg = &k.cfg, .catalog = &k.catalog, .mock = k.mock != null };
    }

    /// The request's output limit, lowered near a full window so input and
    /// output fit together. Implemented in `llm.zig`, which owns the rule;
    /// this keeps the kernel pointer out of the adapters.
    pub fn maxTokens(k: WireEnv, m: catalog.Model, req: llm.Request) u32 {
        return llm.maxTokensFromConfig(k.cfg, m, req);
    }
};
