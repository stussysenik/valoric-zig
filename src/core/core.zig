//! Valoric document core for Zig.
//! Faithful port of valoric-typescript/core/ (Rust).
//!
//! The valoric idea: one typed document, edited three ways. Every mutation is an
//! append-only event. State is fold(events). Invalid states are unrepresentable.

pub const event = @import("event.zig");
pub const log = @import("log.zig");
pub const fold = @import("fold.zig");
pub const canonical = @import("canonical.zig");
pub const op = @import("op.zig");

// Re-export the most-used types for convenience
pub const Event = event.Event;
pub const Writer = event.Writer;
pub const Kind = event.Kind;
pub const Payload = event.Payload;
pub const Log = log.Log;
pub const State = fold.State;
pub const Json = canonical.Json;
pub const Op = op.Op;

// Re-export the most-used functions
pub const foldEvents = fold.fold;
pub const coalesce = op.coalesce;
pub const applyOp = op.applyOp;
pub const invert = op.invert;
pub const serializeLog = canonical.serializeLog;
pub const parseLog = canonical.parseLog;
