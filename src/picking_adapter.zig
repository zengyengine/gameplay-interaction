//! Converts SDK picking hits into interaction candidates.
//!
//! Picking keeps owning pointer and ray selection. This adapter reads the SDK's `Interactable`
//! component for each hit, so prompt, range, priority, and layer data have one source of truth.
//! Line of sight is supplied by the game or a physics provider. Without that provider, targets that
//! require visibility fail closed as `no_visibility_provider`.

const std = @import("std");
const engine = @import("engine");
const picking = @import("picking");
const candidates = @import("candidates.zig");

const Candidate = candidates.Candidate;
const CandidateBuffer = candidates.CandidateBuffer;
const Visibility = candidates.Visibility;

/// Optional visibility source. Returning null means "no answer", which fails closed.
pub const VisibilityProvider = struct {
    context: ?*anyopaque = null,
    check: *const fn (context: ?*anyopaque, origin: [3]f32, subject: u64) ?Visibility,
};

/// Appends one candidate per eligible picking hit to `out`.
///
/// Only 3D world and custom hits are considered. Entities that are not alive or have no
/// `Interactable` component are skipped. Disabled interactables are kept with `enabled = false`, so
/// a UI can explain them. Hits are read in order and the output keeps that order; ranking is done
/// by `candidates.best`.
pub fn fromHits(
    world: *const engine.World,
    hits: []const picking.PickHit,
    origin: [3]f32,
    visibility: ?VisibilityProvider,
    out: *CandidateBuffer,
) error{CapacityExceeded}!void {
    out.clear();
    for (hits) |hit| {
        if (hit.backend_kind != .world_3d and hit.backend_kind != .custom) continue;
        if (!world.isAlive(hit.entity)) continue;
        const interactable = world.getConst(hit.entity, picking.Interactable) orelse continue;

        const subject = hit.entity.toU64();
        const visible: Visibility = if (interactable.require_line_of_sight)
            if (visibility) |provider| (provider.check(provider.context, origin, subject) orelse .unknown) else .unknown
        else
            .visible;

        try out.push(.{
            .subject = subject,
            .prompt_id = interactable.prompt_id,
            .range = interactable.range,
            .distance = distance3(origin, hit.hit_world),
            .priority = interactable.priority,
            .layers = interactable.layers,
            .enabled = interactable.enabled,
            .requires_visibility = interactable.require_line_of_sight,
            .visibility = visible,
        });
    }
}

fn distance3(a: [3]f32, b: [3]f32) f32 {
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    const dz = a[2] - b[2];
    return @sqrt(dx * dx + dy * dy + dz * dz);
}
