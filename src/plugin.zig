//! Engine module registration for `gameplay-interaction`.
//!
//! `module()` inserts one `Controller` resource, which holds the input-slot sessions for the app.
//! The package adds no systems: the game calls `Controller.tick` at its own fixed-update boundary,
//! so the order of hold progress relative to the game's other work stays explicit.

const std = @import("std");
const engine = @import("engine");
const controller_mod = @import("controller.zig");

/// Module id declared in the engine module descriptor.
pub const module_id = "gameplay.interaction";

/// App-owned interaction sessions for every input slot.
pub const InteractionController = controller_mod.Controller;

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.contains(InteractionController)) return error.AlreadyRegistered;
    try app.resources.insert(InteractionController, .{});
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.resources.remove(InteractionController);
}

/// Returns the `engine.Module` descriptor for `gameplay-interaction`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = module_id,
            .version = "0.1.0",
            .provides_capabilities = &.{"gameplay.interaction/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
