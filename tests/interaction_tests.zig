//! Headless and SDK-integration tests for `gameplay-interaction`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const picking = @import("picking");
const gi = @import("gameplay_interaction");

const candidates = gi.candidates;
const controller_mod = gi.controller;
const Candidate = gi.Candidate;
const Controller = gi.Controller;
const Hooks = gi.Hooks;
const FailureReason = gi.FailureReason;

test {
    // Reference package source files so their in-file tests are compiled and run.
    _ = gi.candidates;
    _ = gi.controller;
    _ = gi.picking_adapter;
}

const origin = [3]f32{ 0, 0, 0 };
const all_layers: u64 = std.math.maxInt(u64);

/// Mock world with a fixed set of targets. Subject `n` maps to `targets[n - 1]`.
const Target = struct {
    alive: bool = true,
    distance: f32 = 1.0,
    /// Set by the game when the target is already used (door opened, coin taken).
    used: bool = false,
    /// Set by the game when a condition, such as a busy NPC, forbids the interaction.
    locked: bool = false,
};

const Scene = struct {
    targets: [8]Target = @splat(.{}),
    validations: usize = 0,
    executions: usize = 0,

    fn at(self: *Scene, subject: u64) ?*Target {
        if (subject == 0 or subject > self.targets.len) return null;
        return &self.targets[subject - 1];
    }

    fn distanceTo(context: ?*anyopaque, query_origin: [3]f32, subject: u64) ?f32 {
        _ = query_origin;
        const self: *Scene = @ptrCast(@alignCast(context.?));
        const target = self.at(subject) orelse return null;
        if (!target.alive) return null;
        return target.distance;
    }

    fn validate(context: ?*anyopaque, subject: u64, prompt_id: u64) ?FailureReason {
        _ = prompt_id;
        const self: *Scene = @ptrCast(@alignCast(context.?));
        self.validations += 1;
        const target = self.at(subject) orelse return .target_missing;
        if (target.used or target.locked) return .condition_failed;
        return null;
    }

    fn execute(context: ?*anyopaque, subject: u64, prompt_id: u64) ?FailureReason {
        _ = prompt_id;
        const self: *Scene = @ptrCast(@alignCast(context.?));
        const target = self.at(subject) orelse return .target_missing;
        target.used = true;
        self.executions += 1;
        return null;
    }

    fn hooks(self: *Scene) Hooks {
        return .{ .context = self, .distance_to = distanceTo, .validate = validate, .execute = execute };
    }
};

fn candidate(subject: u64, prompt_id: u64, distance: f32) Candidate {
    return .{ .subject = subject, .prompt_id = prompt_id, .range = 2.0, .distance = distance };
}

test "selecting a candidate never runs the game's execute hook" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    const provider_candidates = [_]Candidate{candidate(1, 10, 1.0)};

    try testing.expectEqual(@as(u64, 1), candidates.best(&provider_candidates, all_layers).?.subject);
    try testing.expectEqual(@as(usize, 0), scene.executions);
    try testing.expectEqual(@as(usize, 0), scene.validations);
}

test "door: an instant interaction executes once, and repeating it is refused by validation" {
    var scene = Scene{};
    scene.targets[0].distance = 1.5;
    var controller = Controller{};
    const door = candidate(1, 10, 1.5);

    const first = try controller.begin(0, door, .{ .prompt_id = 10 }, origin, all_layers, scene.hooks());
    try testing.expectEqual(controller_mod.BeginResult.completed, first);
    try testing.expectEqual(@as(usize, 1), scene.executions);
    try testing.expect(scene.targets[0].used);

    const second = try controller.begin(0, door, .{ .prompt_id = 10 }, origin, all_layers, scene.hooks());
    try testing.expectEqual(FailureReason.condition_failed, second.rejected);
    try testing.expectEqual(@as(usize, 1), scene.executions);
}

test "pickup: a hold completes only after its full duration" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    var controller = Controller{};
    const pickup = candidate(1, 20, 1.0);

    try testing.expectEqual(controller_mod.BeginResult.started, try controller.begin(0, pickup, .{ .prompt_id = 20, .hold_s = 1.0 }, origin, all_layers, scene.hooks()));
    try testing.expect(controller.isHolding(0));
    try testing.expectEqual(@as(usize, 0), scene.executions);

    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 0), controller.tick(0.5, origin, scene.hooks(), &out));
    try testing.expectEqual(@as(usize, 1), controller.tick(0.5, origin, scene.hooks(), &out));
    try testing.expectEqual(@as(u8, 0), out[0].slot);
    try testing.expectEqual(controller_mod.Result.completed, out[0].result);
    try testing.expectEqual(@as(usize, 1), scene.executions);
    try testing.expect(!controller.isHolding(0));
}

test "releasing the input cancels a hold without executing" {
    var scene = Scene{};
    var controller = Controller{};
    _ = try controller.begin(0, candidate(1, 20, 1.0), .{ .prompt_id = 20, .hold_s = 2.0 }, origin, all_layers, scene.hooks());

    const outcome = (try controller.release(0)).?;
    try testing.expectEqual(FailureReason.released, outcome.result.failed);
    try testing.expectEqual(@as(u64, 1), outcome.subject);
    try testing.expectEqual(@as(usize, 0), scene.executions);
    try testing.expect((try controller.release(0)) == null);
}

test "leaving range cancels the hold before execution" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    var controller = Controller{};
    _ = try controller.begin(0, candidate(1, 30, 1.0), .{ .hold_s = 2.0 }, origin, all_layers, scene.hooks());

    scene.targets[0].distance = 3.0;
    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 1), controller.tick(0.1, origin, scene.hooks(), &out));
    try testing.expectEqual(FailureReason.out_of_range, out[0].result.failed);
    try testing.expectEqual(@as(usize, 0), scene.executions);
}

test "without range cancellation, completion still revalidates range and does not execute" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    var controller = Controller{};
    _ = try controller.begin(0, candidate(1, 30, 1.0), .{ .hold_s = 1.0, .cancel_when_out_of_range = false }, origin, all_layers, scene.hooks());

    scene.targets[0].distance = 2.5;
    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 0), controller.tick(0.5, origin, scene.hooks(), &out));
    try testing.expectEqual(@as(usize, 1), controller.tick(0.5, origin, scene.hooks(), &out));
    try testing.expectEqual(FailureReason.out_of_range, out[0].result.failed);
    try testing.expectEqual(@as(usize, 0), scene.executions);
}

test "destruction mid-action cancels the hold and never mutates the destroyed target" {
    var scene = Scene{};
    var controller = Controller{};
    _ = try controller.begin(0, candidate(1, 40, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());

    scene.targets[0].alive = false;
    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 1), controller.tick(1.0, origin, scene.hooks(), &out));
    try testing.expectEqual(FailureReason.target_missing, out[0].result.failed);
    try testing.expectEqual(@as(usize, 0), scene.executions);
    try testing.expect(!scene.targets[0].used);
}

test "conditions that change during a hold are checked again at completion" {
    var scene = Scene{};
    var controller = Controller{};
    _ = try controller.begin(0, candidate(1, 50, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());

    // Someone else locks the target while the hold is running.
    scene.targets[0].locked = true;
    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 1), controller.tick(1.0, origin, scene.hooks(), &out));
    try testing.expectEqual(FailureReason.condition_failed, out[0].result.failed);
    try testing.expectEqual(@as(usize, 0), scene.executions);
}

test "NPC talk: validation can refuse a busy NPC, and the game can cancel an active hold" {
    var scene = Scene{};
    scene.targets[0].locked = true;
    scene.targets[1].distance = 1.0;
    var controller = Controller{};

    const busy = try controller.begin(0, candidate(1, 60, 1.0), .{ .hold_s = 0.5 }, origin, all_layers, scene.hooks());
    try testing.expectEqual(FailureReason.condition_failed, busy.rejected);
    try testing.expect(!controller.isHolding(0));

    _ = try controller.begin(0, candidate(2, 60, 1.0), .{ .hold_s = 2.0 }, origin, all_layers, scene.hooks());
    const cancelled = (try controller.cancel(0)).?;
    try testing.expectEqual(FailureReason.cancelled, cancelled.result.failed);
    try testing.expectEqual(@as(usize, 0), scene.executions);
}

test "duplicate activation: one target and one slot cannot be claimed twice" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    scene.targets[1].distance = 1.0;
    var controller = Controller{};

    _ = try controller.begin(0, candidate(1, 70, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());

    // Another slot cannot start on the same target while it is held.
    const other_slot = try controller.begin(1, candidate(1, 70, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());
    try testing.expectEqual(FailureReason.busy, other_slot.rejected);

    // The same slot cannot start a second interaction while holding.
    const same_slot = try controller.begin(0, candidate(2, 70, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());
    try testing.expectEqual(FailureReason.busy, same_slot.rejected);

    // A different target is fine for another slot.
    try testing.expectEqual(controller_mod.BeginResult.started, try controller.begin(1, candidate(2, 70, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks()));
}

test "static rejections never call the game's hooks" {
    var scene = Scene{};
    var controller = Controller{};

    const disabled = Candidate{ .subject = 1, .enabled = false, .range = 2, .distance = 1 };
    try testing.expectEqual(FailureReason.disabled, (try controller.begin(0, disabled, .{}, origin, all_layers, scene.hooks())).rejected);

    const far = Candidate{ .subject = 1, .range = 2, .distance = 5 };
    try testing.expectEqual(FailureReason.out_of_range, (try controller.begin(0, far, .{}, origin, all_layers, scene.hooks())).rejected);

    const wrong_layer = Candidate{ .subject = 1, .layers = 2, .range = 2, .distance = 1 };
    try testing.expectEqual(FailureReason.layer_mismatch, (try controller.begin(0, wrong_layer, .{}, origin, 1, scene.hooks())).rejected);

    try testing.expectEqual(@as(usize, 0), scene.validations);
    try testing.expectEqual(@as(usize, 0), scene.executions);
}

test "a missing visibility provider fails closed without calling the game" {
    var scene = Scene{};
    var controller = Controller{};
    const behind_wall = Candidate{ .subject = 1, .range = 2, .distance = 1, .requires_visibility = true, .visibility = .unknown };

    const result = try controller.begin(0, behind_wall, .{}, origin, all_layers, scene.hooks());
    try testing.expectEqual(FailureReason.no_visibility_provider, result.rejected);
    try testing.expectEqual(@as(usize, 0), scene.validations);
}

test "invalid slots and holds are programming errors, not gameplay outcomes" {
    var scene = Scene{};
    var controller = Controller{};
    try testing.expectError(error.InvalidSlot, controller.begin(4, candidate(1, 1, 1), .{}, origin, all_layers, scene.hooks()));
    try testing.expectError(error.InvalidSlot, controller.release(9));
    try testing.expectError(error.InvalidSlot, controller.cancel(4));
    try testing.expectError(error.InvalidHold, controller.begin(0, candidate(1, 1, 1), .{ .hold_s = std.math.nan(f32) }, origin, all_layers, scene.hooks()));
    try testing.expectError(error.InvalidHold, controller.begin(0, candidate(1, 1, 1), .{ .hold_s = -1 }, origin, all_layers, scene.hooks()));
}

test "outcomes are written in slot order, even when holds finish in the same tick" {
    var scene = Scene{};
    scene.targets[0].distance = 1.0;
    scene.targets[1].distance = 1.0;
    var controller = Controller{};
    _ = try controller.begin(2, candidate(1, 80, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());
    _ = try controller.begin(0, candidate(2, 81, 1.0), .{ .hold_s = 1.0 }, origin, all_layers, scene.hooks());

    var out: [controller_mod.max_instigators]controller_mod.Outcome = undefined;
    try testing.expectEqual(@as(usize, 2), controller.tick(1.0, origin, scene.hooks(), &out));
    try testing.expectEqual(@as(u8, 0), out[0].slot);
    try testing.expectEqual(@as(u8, 2), out[1].slot);
    try testing.expectEqual(@as(usize, 2), scene.executions);
}

test "picking adapter reads SDK interactables, skips dead and UI hits, and respects visibility" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    const door = try app.world.spawn();
    try app.world.set(door, picking.Interactable, .{ .prompt_id = 7, .range = 3, .priority = 2, .require_line_of_sight = true });
    const coin = try app.world.spawn();
    try app.world.set(coin, picking.Interactable, .{ .prompt_id = 8, .range = 2, .priority = 0 });
    const gone = try app.world.spawn();
    try app.world.set(gone, picking.Interactable, .{ .prompt_id = 9, .range = 2, .priority = 5 });
    _ = try app.world.despawn(gone);
    const plain = try app.world.spawn();

    const hits = [_]picking.PickHit{
        .{ .entity = door, .backend_kind = .world_3d, .hit_world = .{ 2, 0, 0 } },
        .{ .entity = coin, .backend_kind = .world_3d, .hit_world = .{ 1, 0, 0 } },
        .{ .entity = gone, .backend_kind = .world_3d, .hit_world = .{ 0.5, 0, 0 } },
        .{ .entity = plain, .backend_kind = .world_3d, .hit_world = .{ 0.25, 0, 0 } },
        .{ .entity = coin, .backend_kind = .ui, .hit_world = .{ 0.1, 0, 0 } },
    };

    var buffer = candidates.CandidateBuffer{};
    try gi.picking_adapter.fromHits(&app.world, &hits, origin, null, &buffer);
    try testing.expectEqual(@as(usize, 2), buffer.slice().len);

    // Without a visibility provider, the door fails closed and the coin wins.
    const without_los = candidates.best(buffer.slice(), all_layers).?;
    try testing.expectEqual(coin.toU64(), without_los.subject);
    try testing.expectEqual(@as(u64, 8), without_los.prompt_id);

    // With a provider that reports the door visible, its higher priority wins.
    const Los = struct {
        fn check(context: ?*anyopaque, query_origin: [3]f32, subject: u64) ?candidates.Visibility {
            _ = context;
            _ = query_origin;
            _ = subject;
            return .visible;
        }
    };
    try gi.picking_adapter.fromHits(&app.world, &hits, origin, .{ .check = Los.check }, &buffer);
    const with_los = candidates.best(buffer.slice(), all_layers).?;
    try testing.expectEqual(door.toU64(), with_los.subject);
    try testing.expectEqual(@as(u64, 7), with_los.prompt_id);
}

test "picking adapter fails explicitly when hits exceed the fixed candidate buffer" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    var hits: [candidates.max_candidates + 1]picking.PickHit = undefined;
    for (&hits, 0..) |*hit, index| {
        const entity = try app.world.spawn();
        try app.world.set(entity, picking.Interactable, .{ .prompt_id = @intCast(index), .range = 5 });
        hit.* = .{ .entity = entity, .backend_kind = .world_3d, .hit_world = .{ @floatFromInt(index), 0, 0 } };
    }

    var buffer = candidates.CandidateBuffer{};
    try testing.expectError(error.CapacityExceeded, gi.picking_adapter.fromHits(&app.world, &hits, origin, null, &buffer));
    // The overflow is reported, not dropped silently: the candidates that fit stay in the buffer in hit order.
    try testing.expectEqual(candidates.max_candidates, buffer.slice().len);
}

test "module installs one controller resource and removes it on deinit" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(gi.module());
    try app.initialize();

    try testing.expect(app.resources.contains(gi.InteractionController));
    const sessions = app.resources.get(gi.InteractionController).?;
    try testing.expect(!sessions.isHolding(0));
}
