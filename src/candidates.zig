//! Interaction candidates: static eligibility checks, deterministic ranking, and prompt metadata.
//!
//! Selecting a candidate never mutates anything. Mutation happens only in `controller.zig`, after
//! the target has been validated again. Candidates come from any provider (a picking adapter, a
//! proximity query, or a test mock), so this module needs no physics or input backend.

const std = @import("std");

/// Maximum candidates a single provider call may return.
pub const max_candidates: usize = 32;

/// Result of a line-of-sight check supplied by the game or a physics provider.
pub const Visibility = enum {
    visible,
    blocked,
    /// No visibility provider answered. Targets that require visibility fail closed.
    unknown,
};

/// Why an interaction cannot be used or was stopped.
pub const FailureReason = enum {
    /// The target no longer exists, or is no longer in the world.
    target_missing,
    /// The candidate or its target is disabled.
    disabled,
    /// The target is farther than its range, or the distance is not finite.
    out_of_range,
    /// The candidate's layers do not overlap the instigator's layer mask.
    layer_mismatch,
    /// Line of sight is blocked.
    not_visible,
    /// The target requires visibility, but no provider could answer.
    no_visibility_provider,
    /// No candidate provider is installed.
    no_provider,
    /// Another interaction already owns the target or the instigator's slot.
    busy,
    /// The game's validation hook refused the interaction.
    condition_failed,
    /// The instigator cancelled the hold.
    cancelled,
    /// The instigator released the input before the hold completed.
    released,
};

/// One possible interaction target, as reported by a provider.
pub const Candidate = struct {
    /// Opaque target identity, normally `EntityHandle.toU64`.
    subject: u64,
    /// Game-owned prompt key. The package never interprets it.
    prompt_id: u64 = 0,
    /// Maximum distance at which the target can be used. Providers should use the smaller of the
    /// target's own range and the instigator's reach.
    range: f32 = 3.0,
    /// Distance from the instigator to the target, measured by the provider.
    distance: f32 = 0.0,
    /// Higher priority wins before distance is considered.
    priority: i32 = 0,
    /// Layers this target belongs to. It is eligible when this overlaps the instigator mask.
    layers: u64 = 1,
    enabled: bool = true,
    /// True when the target needs a clear line of sight.
    requires_visibility: bool = false,
    visibility: Visibility = .visible,
};

/// Fixed-capacity candidate list. Providers fill it, so there are no allocations per query.
pub const CandidateBuffer = struct {
    items: [max_candidates]Candidate = undefined,
    len: usize = 0,

    /// Removes all candidates.
    pub fn clear(self: *CandidateBuffer) void {
        self.len = 0;
    }

    /// Appends a candidate, or fails with `CapacityExceeded` without changing the buffer.
    pub fn push(self: *CandidateBuffer, candidate: Candidate) error{CapacityExceeded}!void {
        if (self.len >= max_candidates) return error.CapacityExceeded;
        self.items[self.len] = candidate;
        self.len += 1;
    }

    /// Returns the candidates in the order they were pushed.
    pub fn slice(self: *const CandidateBuffer) []const Candidate {
        return self.items[0..self.len];
    }
};

/// Source of candidates for one instigator position. The provider fills `out`; it must not
/// mutate gameplay state.
pub const Provider = struct {
    context: ?*anyopaque = null,
    collect: *const fn (context: ?*anyopaque, origin: [3]f32, out: *CandidateBuffer) void,
};

/// Fills `out` from `provider`. A missing provider is reported explicitly, so callers can show
/// "unavailable" instead of silently finding nothing.
pub fn collect(provider: ?Provider, origin: [3]f32, out: *CandidateBuffer) error{NoProvider}!void {
    const active = provider orelse return error.NoProvider;
    out.clear();
    active.collect(active.context, origin, out);
}

/// Returns why `candidate` cannot be used with `layer_mask`, or null when it passes the static
/// checks. These checks are read-only and do not ask the game whether the interaction is allowed.
pub fn rejection(candidate: Candidate, layer_mask: u64) ?FailureReason {
    if (!candidate.enabled) return .disabled;
    if (candidate.layers & layer_mask == 0) return .layer_mismatch;
    if (!std.math.isFinite(candidate.range) or candidate.range < 0) return .out_of_range;
    if (!std.math.isFinite(candidate.distance) or candidate.distance < 0 or candidate.distance > candidate.range) {
        return .out_of_range;
    }
    if (candidate.requires_visibility) switch (candidate.visibility) {
        .visible => {},
        .blocked => return .not_visible,
        .unknown => return .no_visibility_provider,
    };
    return null;
}

/// Ranking order: higher priority first, then nearer, then lower subject value. The last key
/// makes the order total, so equal candidates always resolve the same way regardless of
/// provider order.
pub fn precedes(lhs: Candidate, rhs: Candidate) bool {
    if (lhs.priority != rhs.priority) return lhs.priority > rhs.priority;
    if (lhs.distance != rhs.distance) return lhs.distance < rhs.distance;
    return lhs.subject < rhs.subject;
}

/// Returns the best candidate that passes the static checks, or null if none is eligible.
/// Input order does not affect the result.
pub fn best(candidates: []const Candidate, layer_mask: u64) ?Candidate {
    var winner: ?Candidate = null;
    for (candidates) |candidate| {
        if (rejection(candidate, layer_mask) != null) continue;
        if (winner == null or precedes(candidate, winner.?)) winner = candidate;
    }
    return winner;
}

/// Prompt metadata for UI. The UI, not this package, turns it into text or icons.
pub const Prompt = struct {
    prompt_id: u64,
    available: bool,
    /// Why the prompt is unavailable, or null when it is available.
    reason: ?FailureReason,
};

/// Describes whether a candidate can currently be used, so a UI can show or grey out its prompt.
pub fn promptFor(candidate: Candidate, layer_mask: u64) Prompt {
    const reason = rejection(candidate, layer_mask);
    return .{ .prompt_id = candidate.prompt_id, .available = reason == null, .reason = reason };
}

test "ranking is priority, then distance, then subject, regardless of input order" {
    const forward = [_]Candidate{
        .{ .subject = 3, .priority = 1, .distance = 2.0 },
        .{ .subject = 1, .priority = 1, .distance = 1.0 },
        .{ .subject = 2, .priority = 0, .distance = 0.1 },
    };
    const reversed = [_]Candidate{ forward[2], forward[1], forward[0] };
    try std.testing.expectEqual(@as(u64, 1), best(&forward, 1).?.subject);
    try std.testing.expectEqual(@as(u64, 1), best(&reversed, 1).?.subject);

    const tied = [_]Candidate{
        .{ .subject = 9, .distance = 1.0 },
        .{ .subject = 4, .distance = 1.0 },
    };
    try std.testing.expectEqual(@as(u64, 4), best(&tied, 1).?.subject);
}

test "static rejections name the reason" {
    try std.testing.expectEqual(FailureReason.disabled, rejection(.{ .subject = 1, .enabled = false }, 1).?);
    try std.testing.expectEqual(FailureReason.layer_mismatch, rejection(.{ .subject = 1, .layers = 2 }, 1).?);
    try std.testing.expectEqual(FailureReason.out_of_range, rejection(.{ .subject = 1, .range = 3, .distance = 3.5 }, 1).?);
    try std.testing.expectEqual(FailureReason.out_of_range, rejection(.{ .subject = 1, .distance = std.math.nan(f32) }, 1).?);
    try std.testing.expect(rejection(.{ .subject = 1, .range = 3, .distance = 3 }, 1) == null);

    const blocked = Candidate{ .subject = 1, .requires_visibility = true, .visibility = .blocked };
    try std.testing.expectEqual(FailureReason.not_visible, rejection(blocked, 1).?);
    // Missing physics or visibility provider: the candidate fails closed.
    const unknown = Candidate{ .subject = 1, .requires_visibility = true, .visibility = .unknown };
    try std.testing.expectEqual(FailureReason.no_visibility_provider, rejection(unknown, 1).?);
    // Visibility is ignored when the target does not require it.
    try std.testing.expect(rejection(.{ .subject = 1, .visibility = .unknown }, 1) == null);
}

test "selection and prompt metadata never choose an ineligible target" {
    const candidates = [_]Candidate{
        .{ .subject = 1, .priority = 9, .distance = 1.0, .enabled = false },
        .{ .subject = 2, .priority = 0, .distance = 1.0, .layers = 4 },
        .{ .subject = 3, .priority = 0, .distance = 2.0, .prompt_id = 33 },
    };
    try std.testing.expectEqual(@as(u64, 3), best(&candidates, 1).?.subject);
    try std.testing.expect(best(&candidates, 8) == null);

    const prompt = promptFor(candidates[2], 1);
    try std.testing.expect(prompt.available);
    try std.testing.expectEqual(@as(u64, 33), prompt.prompt_id);
    try std.testing.expect(!promptFor(candidates[1], 1).available);
}

test "candidate buffer has a fixed capacity and missing providers are explicit" {
    var buffer = CandidateBuffer{};
    var index: usize = 0;
    while (index < max_candidates) : (index += 1) {
        try buffer.push(.{ .subject = index + 1 });
    }
    try std.testing.expectError(error.CapacityExceeded, buffer.push(.{ .subject = 999 }));
    try std.testing.expectEqual(max_candidates, buffer.slice().len);

    // A missing provider is an explicit error, and it leaves the buffer untouched.
    const before = buffer.len;
    try std.testing.expectError(error.NoProvider, collect(null, .{ 0, 0, 0 }, &buffer));
    try std.testing.expectEqual(before, buffer.len);
}
