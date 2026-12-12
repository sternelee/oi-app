//! Messages between the UI and the in-process oi backend.
//!
//! The request shapes stay the same as the old `oi serve` HTTP client so the
//! view and its tests do not need to know where an answer came from. The
//! backend now runs the kernel in this process: requests are executed on the
//! UI thread and events are delivered as `.event` messages.
pub const SessionRequest = struct {
    id: []const u8,
    /// The app's prompt generation when this load was asked for. A reply
    /// that arrives after a newer prompt is stale and must not replace the
    /// optimistic conversation.
    epoch: u64 = 0,
};

pub const ImagePayload = struct {
    media_type: []const u8,
    data: []const u8,
};

pub const PromptRequest = struct {
    sid: []const u8,
    text: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    fast: bool = false,
    images: []const ImagePayload = &.{},
};

pub const Request = union(enum) {
    health,
    sessions,
    projects,
    add_project: []const u8,
    remove_project: []const u8,
    models,
    commands,
    permissions,
    session: SessionRequest,
    create: []const u8,
    prompt: PromptRequest,
    rewind: struct { sid: []const u8, event_id: []const u8, files: bool },
    checkpoint: []const u8,
    swarm: struct { sid: []const u8, task: []const u8 },
    swarms: SessionRequest,
    swarms_all,
    swarm_stop: struct { sid: []const u8, id: []const u8, all: bool },
    cancel: []const u8,
    answer: struct { id: []const u8, decision: []const u8 },
};

pub const Kind = enum {
    health,
    sessions,
    projects,
    add_project,
    remove_project,
    session,
    create,
    prompt,
    rewind,
    checkpoint,
    swarm,
    swarms,
    swarms_all,
    swarm_stop,
    cancel,
    models,
    commands,
    permissions,
    answer,
    event,
    sse_open,
    sse_error,
    failure,
};

pub const Message = struct {
    kind: Kind,
    status: u16 = 0,
    body: []u8 = &.{},
    /// The event name, for `.event`.
    tag: []u8 = &.{},
    /// For `.session`: the epoch the request was sent with.
    epoch: u64 = 0,
};
