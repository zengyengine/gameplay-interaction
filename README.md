# gameplay-interaction

Interaction candidates, eligibility and ranking, prompt metadata, hold and cancel sessions per input slot,
and validation at execution time. It reuses the SDK's picking `Interactable` component through an adapter.

The package has no physics, input, or UI dependency. Visibility, input mapping, and prompt display are
game-owned bindings.

## Install

Source: <https://github.com/zengyengine/gameplay-interaction>, release `v0.1.1`. It is built against the Zengy SDK 0.3.0 archive pinned in `build.zig.zon` (tag `v0.3.0`, commit `d39aa95`).

Add it to a managed Zengy project with the CLI. The CLI pins the release commit, records it in the project lock, and generates its composition:

```sh
zengy add zengyengine/gameplay-interaction@v0.1.1
```

`zengy add gameplay-interaction` resolves to the newest release tag in this repository. Use the `owner/repo@ref` form above to pin a specific version.
The package's `build.zig.zon` pins the SDK by URL and hash; do not change that pin in a consumer.

## Concepts

- **Candidate** (`Candidate`): one possible target. It carries `subject`, `prompt_id`, `range`, `distance`,
  `priority`, `layers`, `enabled`, and visibility fields. Providers fill a fixed `CandidateBuffer`.
- **Provider** (`Provider`): any source of candidates. The picking adapter is one; a headless or mock
  provider is another. The package never imports a backend directly.
- **Eligibility** (`rejection`): read-only static checks, in this order: enabled, layer mask, range (the
  distance must be finite, non-negative, and within the range), then visibility when the interactable
  requires it. The game is not asked whether the interaction is allowed at this stage.
- **Ranking** (`best`, `precedes`): higher `priority` first, then nearer, then lower `subject`. The last key
  makes the order total, so the result does not depend on provider order.
- **Prompt** (`promptFor`): `{ prompt_id, available, reason }`. The package reports why a prompt is
  unavailable. Displaying it is the game's job.
- **Controller** (`Controller`): one session per input slot (up to 4). A session is idle or holding a target.

## Validation and execution boundaries

Selecting a candidate is never permission to change anything. The controller runs in these steps:

1. `begin` checks the slot is idle, the candidate passes `rejection`, no other slot holds the same target
   (duplicate activation is refused as `busy`), the target still exists (`distance_to`), it is in range,
   and `validate` passes. Hooks are read-only. Failures return a `FailureReason`.
2. An instant interaction (`hold_s = 0`) runs `execute` immediately after those checks.
3. A positive hold starts a session. `tick(dt, origin, hooks, out)` advances holds. A hold is cancelled when
   its target disappears, or when it leaves range and `cancel_when_out_of_range` is set.
4. Completion repeats the existence, range, and `validate` checks. Only then does `execute` run. A target
   that changed during the hold is never mutated.

`execute` is the only hook allowed to mutate game state.

Finished holds are written to an `Outcome` array in slot order, even when several finish in the same tick.

`release(slot)` stops a hold because the player let go of the input. `cancel(slot)` stops it for a game
reason, such as being stunned. Both return the `Outcome` for the stopped session, or `null` if the slot was
idle. Both report `failed` with `released` or `cancelled`, and neither runs `execute`.

## Picking adapter

`picking_adapter.fromHits(world, hits, origin, visibility, out)` converts SDK picking hits into candidates.

- Only `world_3d` and `custom` hits are considered. UI hits are skipped.
- Dead entities and entities without an `Interactable` are skipped.
- Disabled interactables are kept with `enabled = false`, so a UI can explain them.
- If an `Interactable` requires line of sight and no `VisibilityProvider` is supplied, the candidate's
  visibility is `unknown`, which fails closed. The game is not called.
- More than `max_candidates` (32) eligible hits returns `error.CapacityExceeded`, and the buffer keeps the
  candidates that fit.

`VisibilityProvider` is a game-owned function: `check(context, origin, subject) ?Visibility`. Return `null`
for "no answer", which fails closed. Physics queries belong in this function. The package does not
depend on any physics backend.

## Input

The package does not read input. The game maps its own input actions to `begin` and `release` for each
slot. Input ownership for local multiplayer is the slot index; this package does not implement networking.

## Engine module

```zig
try app.registerModule(gameplay_interaction.module());
```

The module registers one `InteractionController` resource (the `Controller` type). Deinit removes it.

## Example

```zig
const gi = @import("gameplay_interaction");

var controller = gi.Controller{};
var buffer = gi.CandidateBuffer{};
try gi.picking_adapter.fromHits(&app.world, hits, origin, visibility, &buffer);

const target = gi.candidates.best(buffer.slice(), layer_mask) orelse return;
const result = try controller.begin(0, target, .{ .prompt_id = target.prompt_id, .hold_s = 0.5 }, origin, layer_mask, .{
    .context = &game,
    .distance_to = distanceTo,
    .validate = validate,
    .execute = execute,
});
switch (result) {
    .started => {},
    .completed => {},
    .rejected => |reason| showReason(reason),
}
```

## Limits

| Limit | Value |
| --- | --- |
| `max_instigators` | 4 slots |
| `max_candidates` | 32 per query |

## Tests

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
```

The tests cover doors (instant, repeat refused), pickups (hold completes only after its full duration), NPC
talk (validation refuses a busy NPC; the game cancels an active hold), range cancellation, destruction during
a hold, conditions that change during a hold, duplicate activation, static rejections that never call hooks,
the missing visibility provider, invalid slots and holds, outcome ordering, the picking adapter, candidate
capacity, and the module lifecycle.

## Scope

- Multiplayer networking is out of scope. Slots are local indices only.
- Prompts expose an id and availability. Text, icons, and layout belong to the game.
- Visibility and physics queries are supplied by the game through `VisibilityProvider`.
