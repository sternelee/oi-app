//! What a wire adapter may read from the kernel.
//!
//! The adapters encode a request for one provider: they choose the body
//! shape, the cache markers and the reasoning fields. They must not read or
//! change session state, so they do not see a `*Kernel`. `WireEnv` carries
//! the few read-only facts a body depends on, and `llm.zig` builds it once
//! per request.
//!
//! `scripts/check_boundaries.py` fails the build when a file under `src/wire/`
//! imports `Kernel`, `Turn`, `Store`, `dispatch`, `tools`, `gate` or `agent`.

const std = @import("std");
const config = @import("../config.zig");
const catalog = @import("../catalog.zig");

pub const WireEnv = struct {
    cfg: *const config.Config,
    catalog: *const catalog.Catalog,
    /// A scripted provider is answering: send the whole history inline.
    mock: bool = false,

    pub fn init(k: anytype) WireEnv {
        return .{ .cfg = &k.cfg, .catalog = &k.catalog, .mock = k.mock != null };
    }

    /// The request's output limit, lowered near a full window so input and
    /// output fit together. Implemented in `llm.zig`, which owns the rule;
    /// this keeps the kernel pointer out of the adapters.
    pub fn maxTokens(k: WireEnv, m: catalog.Model, req: anytype) u32 {
        return @import("../llm.zig").maxTokensFromConfig(k.cfg, m, req);
    }
};
