//! Interaction sessions: hold, cancel, validation at execution, and duplicate prevention.
//!
//! One `Controller` holds one session per input slot (for local multiplayer, one slot per
//! player-owned input device). A session is either idle or holding a target. Starting an
//! interaction checks the candidate, validates the target, and then either runs it immediately or
//! starts a hold. Completion checks the target again, so a target that changed during the hold is
//! not mutated.
//!
//! Validation (`Hooks.validate`) must be read-only. Execution (`Hooks.execute`) is the only place
//! the game may mutate state, and the controller calls it only after validation passes.

const std = @import("std");
const candidates = @import("candidates.zig");

const Candidate = candidates.Candidate;
const FailureReason = candidates.FailureReason;

/// Number of independent input slots (sessions) per controller.
pub const max_instigators: usize = 4;

/// Per-interaction behavior chosen by the game.
pub const Definition = struct {
    /// Prompt key passed through to hooks and outcomes.
    prompt_id: u64 = 0,
    /// Seconds the instigator must hold. Zero means instant.
    hold_s: f32 = 0,
    /// Stop the hold when the target moves out of range.
    cancel_when_out_of_range: bool = true,
};

/// Game-owned hooks. `context` is passed to every call.
pub const Hooks = struct {
    context: ?*anyopaque = null,
    /// Returns the target's current distance from `origin`, or null when the target no longer
    /// exists. Liveness and range are checked through this one call.
    distance_to: *const fn (context: ?*anyopaque, origin: [3]f32, subject: u64) ?f32,
    /// Read-only check that the interaction is currently allowed. Must not mutate state.
    validate: *const fn (context: ?*anyopaque, subject: u64, prompt_id: u64) ?FailureReason,
    /// Applies the interaction. Called only after a successful `validate` and range check.
    execute: *const fn (context: ?*anyopaque, subject: u64, prompt_id: u64) ?FailureReason,
};

/// Result of one finished interaction.
pub const Result = union(enum) {
    completed,
    failed: FailureReason,
};

/// Notification for a hold that finished during `tick` or `release`.
pub const Outcome = struct {
    slot: u8,
    subject: u64,
    prompt_id: u64,
    result: Result,
};

/// Result of `Controller.begin`.
pub const BeginResult = union(enum) {
    /// The hold started and will finish in `tick`.
    started,
    /// An instant interaction completed.
    completed,
    rejected: FailureReason,
};

/// Errors that are programming mistakes rather than gameplay outcomes.
pub const ControllerError = error{
    InvalidSlot,
    InvalidHold,
};

/// Active or idle state for one input slot.
pub const Session = struct {
    holding: bool = false,
    subject: u64 = 0,
    prompt_id: u64 = 0,
    range: f32 = 0,
    hold_s: f32 = 0,
    elapsed_s: f32 = 0,
    cancel_when_out_of_range: bool = true,
};

/// Holds one session per input slot and enforces the duplicate-activation rules.
pub const Controller = struct {
    sessions: [max_instigators]Session = @splat(.{}),

    /// Starts an interaction for `slot` on `candidate`.
    ///
    /// Read-only checks run first: the slot must be idle, the candidate must pass the static
    /// checks, no other slot may hold the same target, the target must exist and be in range, and
    /// `validate` must pass. Instant interactions then execute. A positive hold starts the hold.
    /// Selecting or beginning a candidate does not run `execute` until the hold completes.
    pub fn begin(
        self: *Controller,
        slot: u8,
        candidate: Candidate,
        definition: Definition,
        origin: [3]f32,
        layer_mask: u64,
        hooks: Hooks,
    ) ControllerError!BeginResult {
        if (slot >= max_instigators) return error.InvalidSlot;
        if (!std.math.isFinite(definition.hold_s) or definition.hold_s < 0) return error.InvalidHold;

        if (self.sessions[slot].holding) return .{ .rejected = .busy };
        if (candidates.rejection(candidate, layer_mask)) |reason| return .{ .rejected = reason };
        if (self.isClaimedByOther(candidate.subject, slot)) return .{ .rejected = .busy };

        const distance = hooks.distance_to(hooks.context, origin, candidate.subject) orelse {
            return .{ .rejected = .target_missing };
        };
        if (!inRange(distance, candidate.range)) return .{ .rejected = .out_of_range };
        if (hooks.validate(hooks.context, candidate.subject, definition.prompt_id)) |reason| {
            return .{ .rejected = reason };
        }

        if (definition.hold_s > 0) {
            self.sessions[slot] = .{
                .holding = true,
                .subject = candidate.subject,
                .prompt_id = definition.prompt_id,
                .range = candidate.range,
                .hold_s = definition.hold_s,
                .elapsed_s = 0,
                .cancel_when_out_of_range = definition.cancel_when_out_of_range,
            };
            return .started;
        }

        return switch (finish(hooks, candidate.subject, definition.prompt_id, candidate.range, origin)) {
            .completed => .completed,
            .failed => |reason| .{ .rejected = reason },
        };
    }

    /// Advances all holds by `dt` seconds, writing finished holds to `out` in slot order.
    /// Returns the number written. A hold is cancelled when its target disappears or leaves range
    /// (if configured), and it completes only after the target validates again at completion.
    pub fn tick(self: *Controller, dt: f32, origin: [3]f32, hooks: Hooks, out: *[max_instigators]Outcome) usize {
        var written: usize = 0;
        for (&self.sessions, 0..) |*session, index| {
            if (!session.holding) continue;

            const distance = hooks.distance_to(hooks.context, origin, session.subject) orelse {
                out[written] = outcome(index, session.*, .{ .failed = .target_missing });
                written += 1;
                session.* = .{};
                continue;
            };
            if (session.cancel_when_out_of_range and !inRange(distance, session.range)) {
                out[written] = outcome(index, session.*, .{ .failed = .out_of_range });
                written += 1;
                session.* = .{};
                continue;
            }

            session.elapsed_s += dt;
            if (session.elapsed_s < session.hold_s) continue;

            const result = finish(hooks, session.subject, session.prompt_id, session.range, origin);
            out[written] = outcome(index, session.*, result);
            written += 1;
            session.* = .{};
        }
        return written;
    }

    /// Stops the hold on `slot` because the instigator let go of the input. Returns null when the
    /// slot was idle.
    pub fn release(self: *Controller, slot: u8) ControllerError!?Outcome {
        if (slot >= max_instigators) return error.InvalidSlot;
        return self.stop(slot, .released);
    }

    /// Stops the hold on `slot` for a game reason, such as the player being stunned. Returns null
    /// when the slot was idle.
    pub fn cancel(self: *Controller, slot: u8) ControllerError!?Outcome {
        if (slot >= max_instigators) return error.InvalidSlot;
        return self.stop(slot, .cancelled);
    }

    /// Returns true if `slot` is holding an interaction.
    pub fn isHolding(self: *const Controller, slot: u8) bool {
        return slot < max_instigators and self.sessions[slot].holding;
    }

    fn stop(self: *Controller, slot: u8, reason: FailureReason) ?Outcome {
        const session = &self.sessions[slot];
        if (!session.holding) return null;
        const result = Outcome{
            .slot = slot,
            .subject = session.subject,
            .prompt_id = session.prompt_id,
            .result = .{ .failed = reason },
        };
        session.* = .{};
        return result;
    }

    fn isClaimedByOther(self: *const Controller, subject: u64, slot: u8) bool {
        for (self.sessions, 0..) |session, index| {
            if (index == slot) continue;
            if (session.holding and session.subject == subject) return true;
        }
        return false;
    }
};

/// Revalidates the target at execution time: existence, range, validation, then mutation.
fn finish(hooks: Hooks, subject: u64, prompt_id: u64, range: f32, origin: [3]f32) Result {
    const distance = hooks.distance_to(hooks.context, origin, subject) orelse return .{ .failed = .target_missing };
    if (!inRange(distance, range)) return .{ .failed = .out_of_range };
    if (hooks.validate(hooks.context, subject, prompt_id)) |reason| return .{ .failed = reason };
    if (hooks.execute(hooks.context, subject, prompt_id)) |reason| return .{ .failed = reason };
    return .completed;
}

fn inRange(distance: f32, range: f32) bool {
    return std.math.isFinite(distance) and distance >= 0 and distance <= range;
}

fn outcome(index: usize, session: Session, result: Result) Outcome {
    return .{
        .slot = @intCast(index),
        .subject = session.subject,
        .prompt_id = session.prompt_id,
        .result = result,
    };
}
