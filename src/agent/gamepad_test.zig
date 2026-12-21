//! A gamepad for a player whose own is missing (input.zig `Layout.claim`), in the game as the
//! agent host runs it: a press takes it, and the settings and their record keep it. The agent's
//! gamepads are all of one model.
const std = @import("std");
const sorz = @import("sorz");
const AgentBackend = @import("backend.zig").AgentBackend;

const platform = sorz.platform;
const testing = std.testing;

test "a press on a gamepad of another model gives it to player 1, whose own is missing, for good" {
    var storage = sorz.memory.MemoryStorage.init(testing.allocator);
    defer storage.deinit();
    // The record of an earlier run: player 1 on a gamepad of a model the agent has not.
    var before: sorz.settings.Settings = .{};
    _ = before.layout.identify("absent", "ABSENT", &.{});
    before.layout.assign(0, 1);
    try sorz.settings.record.save(storage.storage(), &before);

    var backend = AgentBackend.init(testing.allocator, .{});
    defer backend.deinit();
    var game = try sorz.Game.init(testing.allocator, null, storage.storage());
    defer game.deinit();
    game.pacing = .per_update;
    var p = backend.asPlatform();
    _ = try game.update(&p);

    // It comes: known, and kept in the record, but no player's yet.
    const pad: platform.ControllerId = @fromBackingInt(@intCast(1));
    try backend.inject(.{ .time_ns = backend.clock_ns, .payload = .{ .controller_added = pad } });
    _ = try game.update(&p);
    try testing.expectEqual(@as(?u16, 1), game.settings.layout.players[0].gamepad);
    const written = game.saves_written;

    // A press: player 1's, for good, the press with it.
    try backend.inject(.{ .time_ns = backend.clock_ns, .payload = .{ .controller_button_down = .{ .controller = pad, .button = .start } } });
    _ = try game.update(&p);
    try testing.expectEqual(@as(?u16, 2), game.controls.layout.players[0].gamepad);
    try testing.expectEqual(@as(?u16, 2), game.settings.layout.players[0].gamepad);
    try testing.expect(game.controls.pads().pad1.start);
    try testing.expectEqual(written + 1, game.saves_written);
    const read = sorz.settings.record.load(testing.allocator, storage.storage());
    try testing.expect(read.found);
    try testing.expectEqual(@as(?u16, 2), read.settings.layout.players[0].gamepad);
    try testing.expect(read.settings.layout.pad(1) != null);

    // Its next presses write nothing more.
    try backend.inject(.{ .time_ns = backend.clock_ns, .payload = .{ .controller_button_up = .{ .controller = pad, .button = .start } } });
    try backend.inject(.{ .time_ns = backend.clock_ns, .payload = .{ .controller_button_down = .{ .controller = pad, .button = .a } } });
    _ = try game.update(&p);
    try testing.expectEqual(written + 1, game.saves_written);
}
