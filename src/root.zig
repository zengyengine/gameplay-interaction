//! Public facade for the `gameplay-interaction` package.
//!
//! Interaction candidates from any provider, deterministic eligibility and ranking, hold and cancel
//! sessions per input slot, validation at execution time, and a picking adapter that reuses the
//! SDK's `Interactable` component. The package has no physics, input, or UI dependency: visibility
//! and prompts are game-owned bindings.

/// Candidates, eligibility rules, ranking, and prompt metadata.
pub const candidates = @import("candidates.zig");
/// Per-slot hold sessions with validation and execution boundaries.
pub const controller = @import("controller.zig");
/// Adapter from SDK picking hits to candidates.
pub const picking_adapter = @import("picking_adapter.zig");
/// Engine module that installs the app's interaction controller resource.
pub const plugin = @import("plugin.zig");

pub const Candidate = candidates.Candidate;
pub const CandidateBuffer = candidates.CandidateBuffer;
pub const Provider = candidates.Provider;
pub const Visibility = candidates.Visibility;
pub const FailureReason = candidates.FailureReason;
pub const Prompt = candidates.Prompt;
pub const Definition = controller.Definition;
pub const Hooks = controller.Hooks;
pub const Controller = controller.Controller;
pub const Outcome = controller.Outcome;
pub const BeginResult = controller.BeginResult;
pub const VisibilityProvider = picking_adapter.VisibilityProvider;
pub const InteractionController = plugin.InteractionController;

/// Returns the `engine.Module` for registering `gameplay-interaction` with an `engine.App`.
pub const module = plugin.module;

test {
    _ = candidates;
    _ = controller;
    _ = plugin;
}
