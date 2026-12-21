//! The machine's own scenes over the game (DESIGN.md 10.4, S3): the settings screen, network play's
//! screens (the host's network options, a client's name entry) and the host's list of who is
//! connected, the notice that the other player of network play is in their settings, network
//! play's messages and stats, the frame's stats, the controller overlay (controller_overlay.zig),
//! a notice about the settings record, a gamepad's coming or going. Each is pushed over the game's
//! scenes and holds them or not by its own rule (`holds`): the settings hold the game, and so does
//! the other player's (both games of network play wait while either player is in the settings);
//! network play's waits hold it; a notice does not, nor does a gamepad's message, which fades out
//! as it goes, nor do the stats and the controller overlay.
//!
//! They are this machine's, not the game's: the game's canonical state (game.zig), which both
//! machines of network play keep the same, has the scenes of the flow and their loads
//! (scene.zig); these overlays are not in it, since one machine shows the settings while the other
//! says why it waits. They take this machine's events (keys, gamepads' buttons and sticks, not the
//! pads) and are drawn over the game's last picture with the panel (panel.zig), in the game's font
//! and the colours of its menu.
const std = @import("std");
const settings_mod = @import("settings/root.zig");
const panel_mod = @import("panel.zig");
const input = @import("input.zig");
const controller_overlay = @import("controller_overlay.zig");

const Panel = panel_mod.Panel;
const Settings = settings_mod.Settings;
const net_screens = settings_mod.net_screens;
const netplay = @import("net/netplay.zig");
const protocol = @import("net/protocol.zig");

/// What the game has to tell about its settings record, or about a replay F5 saved.
pub const Notice = enum {
    none,
    /// The record was damaged: the rest was kept, and the damaged one kept aside.
    damaged,
    /// The storage did not give the record: the defaults stand.
    unreadable,
    /// The record could not be written.
    not_saved,
    /// F5 saved the last seconds as a replay (replay.zig); or could not; or had nothing to save
    /// (in network play, or before a tick ran).
    replay_saved,
    replay_not_saved,
    no_replay,

    pub fn text(n: Notice) []const u8 {
        return switch (n) {
            .none => "",
            .damaged => "THE SETTINGS FILE WAS DAMAGED.",
            .unreadable => "THE SETTINGS FILE CANNOT BE READ.",
            .not_saved => "THE SETTINGS COULD NOT BE SAVED.",
            .replay_saved => "REPLAY SAVED.",
            .replay_not_saved => "THE REPLAY COULD NOT BE SAVED.",
            .no_replay => "NO REPLAY: NOTHING RECORDED.",
        };
    }
};

/// How long a notice shows.
pub const notice_ns: u64 = 5 * std.time.ns_per_s;

/// How long a gamepad's message shows, and the fade out of its last part.
pub const gamepad_ns: u64 = 3 * std.time.ns_per_s;
pub const gamepad_fade_ns: u64 = std.time.ns_per_s;

/// What network play tells this machine's player (DESIGN.md 9), in the game's words.
pub const Message = enum {
    /// The guest's player chose and waits for the host's game.
    waiting_for_player_1,
    /// The client asked to join or to watch; the host's game is on its way.
    joining,
    /// The client's connection to its host is down: the game holds.
    player_1_away,
    /// Player 2's (3's, 4's) connection is down: the game holds, counting down the seconds before
    /// it leaves.
    player_2_away,
    player_3_away,
    player_4_away,
    /// Another player left: this one plays on, or goes back to its menu (notices).
    player_1_left,
    player_2_left,
    player_3_left,
    player_4_left,
    /// The host has as many clients as it takes (a notice).
    busy,
    /// The host runs another version of sorz: another protocol, or a game whose form this one
    /// does not read (a notice).
    other_version,
    /// The host plays other game data: another content tree, a mod (a notice).
    other_data,
    /// The two games differ: the session stopped, and the game with it.
    desynced,
    /// The host cannot listen at its port (a notice).
    cannot_host,
    /// The host stopped its server: the client is back at its menu (a notice).
    host_stopped,
    /// The host quit (a notice: a game that joined it from NETWORK PLAY is its own again).
    host_left,
    /// No host answered at the address joined, or it went (a notice, as `host_left`).
    cannot_reach,

    pub fn text(m: Message) []const u8 {
        return switch (m) {
            .waiting_for_player_1 => "WAITING FOR PLAYER 1",
            .joining => "JOINING",
            .player_1_away => "PLAYER 1 CANNOT BE REACHED\nWAITING",
            .player_2_away => "PLAYER 2 DISCONNECTED",
            .player_3_away => "PLAYER 3 DISCONNECTED",
            .player_4_away => "PLAYER 4 DISCONNECTED",
            .player_1_left => "PLAYER 1 LEFT",
            .player_2_left => "PLAYER 2 LEFT",
            .player_3_left => "PLAYER 3 LEFT",
            .player_4_left => "PLAYER 4 LEFT",
            .busy => "THE HOST HAS NO ROOM FOR YOU",
            .other_version => "THE HOST RUNS ANOTHER\nVERSION OF SORZ",
            .other_data => "THE HOST HAS OTHER\nGAME DATA",
            .desynced => "THE TWO GAMES DIFFER\nTHE GAME STOPPED",
            .cannot_host => "THIS MACHINE CANNOT HOST\nITS PORT IS TAKEN",
            .host_stopped => "THE HOST STOPPED",
            .host_left => "THE HOST LEFT",
            .cannot_reach => "CANNOT REACH THE HOST",
        };
    }

    /// Player `k`'s (from 0: player 2 is 1) dropped connection, a client's.
    pub fn away(k: input.Player) Message {
        return switch (k) {
            0, 1 => .player_2_away,
            2 => .player_3_away,
            3 => .player_4_away,
        };
    }

    /// Player `k` left (from 0).
    pub fn left(k: input.Player) Message {
        return switch (k) {
            0 => .player_1_left,
            1 => .player_2_left,
            2 => .player_3_left,
            3 => .player_4_left,
        };
    }

    /// Its text with its count of `seconds` (a player's dropped connection's), in `buf`.
    pub fn textWith(m: Message, seconds: u8, buf: *[64]u8) []const u8 {
        if (m != .player_2_away and m != .player_3_away and m != .player_4_away) return m.text();
        return std.fmt.bufPrint(buf, "{s}\nWAIT FOR {d} SEC", .{ m.text(), seconds }) catch m.text();
    }

    /// Whether the game waits under it; else it is a notice, which goes after `notice_ns`.
    pub fn holds(m: Message) bool {
        return switch (m) {
            .waiting_for_player_1, .joining, .player_1_away, .player_2_away, .player_3_away, .player_4_away, .desynced => true,
            .player_1_left, .player_2_left, .player_3_left, .player_4_left, .busy, .other_version, .other_data, .cannot_host, .host_stopped, .host_left, .cannot_reach => false,
        };
    }
};

pub const Kind = enum { settings, net_options, name_entry, peer_settings, network, net_notice, notice, gamepad, roster, net_stats, frame_stats, controllers, replay };

/// The frame's stats over the last second (game.zig), with the settings' STATS: the frames
/// presented a second, whole, and the milliseconds an update worked on its frame before
/// presenting it, in tenths.
pub const FrameStats = struct {
    fps: u32,
    tpf_tenths: u32,

    /// Their line, three places before the point each: "FPS  60  TPF   1.2 MS".
    pub fn line(s: FrameStats, buf: *[32]u8) []const u8 {
        const tpf = @min(s.tpf_tenths, 9999);
        return std.fmt.bufPrint(buf, "FPS {d:>3}  TPF {d:>3}.{d} MS", .{ @min(s.fps, 999), tpf / 10, tpf % 10 }) catch unreachable;
    }
};

/// The frame's stats' row: the bottom line in the box's place; network play's stats go above them.
const frame_stats_row = panel_mod.rows - 2;

/// A replay's line (`--replay`, game.zig): the display ticks played of all, and how it plays.
pub const ReplayLine = struct {
    tick: u32,
    ticks: u32,
    how: How = .playing,

    pub const How = enum { playing, half, quarter, paused, end };

    /// "REPLAY 123 OF 1500", then "HALF SPEED", "QUARTER SPEED", "PAUSED" or "END" (the
    /// game's font has no slash).
    pub fn line(r: ReplayLine, buf: *[64]u8) []const u8 {
        const how: []const u8 = switch (r.how) {
            .playing => "",
            .half => "  HALF SPEED",
            .quarter => "  QUARTER SPEED",
            .paused => "  PAUSED",
            .end => "  END",
        };
        return std.fmt.bufPrint(buf, "REPLAY {d} OF {d}{s}", .{ r.tick, r.ticks, how }) catch unreachable;
    }
};

/// A replay's row: over the controller overlay's pads, clear of the game's status bar.
const replay_row = panel_mod.rows - 8;

/// The host's list of who is connected: its own player, then its clients.
pub const Roster = struct {
    entries: [8]netplay.Entry = undefined,
    len: u8 = 0,

    pub fn eql(a: Roster, b: Roster) bool {
        if (a.len != b.len) return false;
        for (a.entries[0..a.len], b.entries[0..b.len]) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

pub const Overlay = union(Kind) {
    settings: settings_mod.screen.Screen,
    net_options: net_screens.NetOptions,
    name_entry: net_screens.NameEntry,
    /// The other player (of network play) is in their settings: this player, `player` (from 0).
    peer_settings: input.Player,
    /// Network play's wait (it holds the game while it lasts), its count where it has one.
    network: struct { what: Message, seconds: u8 = 0 },
    /// Network play's notice, until the time it goes (set when first shown): over a wait, it
    /// stays in its own place.
    net_notice: struct { what: Message, until_ns: ?u64 = null },
    /// A notice, until the time it goes (set when first shown).
    notice: struct { what: Notice, until_ns: ?u64 = null },
    /// A gamepad came, or went: its label (input.zig), until the time the message goes (set
    /// when first shown).
    gamepad: struct { label: u16, connected: bool = true, until_ns: ?u64 = null },
    /// The host's list of who is connected.
    roster: Roster,
    /// Network play's stats of the session (DESIGN.md 9), with the settings' STATS; `raised` a
    /// line, over the frame's.
    net_stats: struct { stats: netplay.Stats, raised: bool = false },
    /// The frame's stats, with the settings' STATS (F3 too turns them on and off).
    frame_stats: FrameStats,
    /// The controller overlay, with the settings' CONTROLLER OVERLAY (F4 too): its pads are drawn
    /// over the panel's picture, under its text (game.zig, controller_overlay.zig `draw`).
    controllers: controller_overlay.Shown,
    /// A replay's line: its tick, and whether it is paused, slowed or at its end.
    replay: ReplayLine,

    /// Whether it holds the game under it: no tick runs, the picture stays, the sound fades out.
    pub fn holds(o: *const Overlay) bool {
        return switch (o.*) {
            .notice, .gamepad, .roster, .net_notice, .net_stats, .frame_stats, .controllers, .replay => false,
            .network => |n| n.what.holds(),
            else => true,
        };
    }

    /// Whether the game's picture shows dimmed under it.
    pub fn dims(o: *const Overlay) bool {
        return o.* == .settings or o.* == .net_options or o.* == .name_entry;
    }

    /// Draws it on `p`. `arrow`: the settings' arrow shows (it blinks while they wait for a key).
    pub fn draw(o: *const Overlay, p: *Panel, settings: *const Settings, arrow: bool) Panel.Error!void {
        switch (o.*) {
            .settings => |*s| try s.draw(settings, p, arrow),
            .net_options => |*s| try s.draw(p, arrow),
            .name_entry => |*s| try s.draw(p, arrow),
            .peer_settings => |player| _ = try p.message(peerText(player), 11, true),
            .network => |n| {
                var buf: [64]u8 = undefined;
                _ = try p.message(n.what.textWith(n.seconds, &buf), 11, true);
            },
            .net_notice => |n| _ = try p.message(n.what.text(), 5, true),
            .roster => |r| try drawRoster(&r, p),
            .net_stats => |s| try drawStats(&s.stats, p, s.raised),
            .frame_stats => |s| {
                var buf: [32]u8 = undefined;
                try p.textOutlined(1, frame_stats_row, s.line(&buf), .bright);
            },
            .notice => |n| {
                try p.box(1, panel_mod.rows - 5, panel_mod.columns - 2, 3);
                try p.text(3, panel_mod.rows - 4, n.what.text(), .bright);
            },
            .gamepad => |g| {
                var buf: [32]u8 = undefined;
                _ = try p.message(gamepadText(g.label, g.connected, &buf), panel_mod.rows - 4, true);
            },
            .replay => |r| {
                var buf: [64]u8 = undefined;
                try p.textOutlined(1, replay_row, r.line(&buf), .bright);
            },
            // Not the panel's: drawn over its picture once mixed.
            .controllers => {},
        }
    }
};

/// The host's list at the bottom left, in white over the picture: LOCAL - PLAYER 1, then each
/// client by its name and what it does (`netplay.Entry.line`).
fn drawRoster(r: *const Roster, p: *Panel) Panel.Error!void {
    const n = @as(usize, r.len) + 1;
    const top = panel_mod.rows - 1 - n;
    try p.textClear(1, top, netplay.local_line, .bright);
    for (r.entries[0..r.len], 1..) |*e, i| {
        var buf: [24]u8 = undefined;
        try p.textClear(1, top + i, e.line(&buf), .bright);
    }
}

/// Network play's stats at the bottom left, in white over the picture, outlined in black as the
/// frame's (`textOutlined`), the same on every machine of the session: the host's line (HOST),
/// then each client's by its player (its name; GUEST without one), each with the ticks its game
/// ran over its last second, the percent of it that it was busy and that it waited for the
/// others' pads, the round trip it measured in milliseconds, and the input delay in ticks;
/// `raised`, a line higher, over the frame's stats.
fn drawStats(s: *const netplay.Stats, p: *Panel, raised: bool) Panel.Error!void {
    var n: usize = 0;
    for (s.machines) |m| n += @intFromBool(m.in);
    const top = panel_mod.rows - 2 - n - @as(usize, @intFromBool(raised));
    try p.textOutlined(1, top, "      TICKS BUSY WAIT PING DELAY", .bright);
    var buf: [40]u8 = undefined;
    var row = top + 1;
    for (s.machines, 0..) |m, k| if (m.in) {
        const name: []const u8 = if (k == 0) "HOST" else if (m.name[0] == ' ') "GUEST" else &m.name;
        try p.textOutlined(1, row, statsLine(&buf, name, m.load, s.delay), .bright);
        row += 1;
    };
}

/// A machine's line of the stats, under the header's columns: its name and its load (blank before
/// the first), and the input delay.
fn statsLine(buf: *[40]u8, name: []const u8, load: ?protocol.Load, delay: u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s:<5}", .{name}) catch unreachable;
    if (load) |l| {
        w.print(" {d:>5} {d:>3}% {d:>3}% {d:>4}", .{ l.ticks, l.busy, l.wait, l.ping }) catch unreachable;
    } else w.splatByteAll(' ', 21) catch unreachable;
    w.print(" {d:>5}", .{delay}) catch unreachable;
    return w.buffered();
}

/// What a player sees while the other is in the settings, by the other player.
pub fn peerText(player: input.Player) []const u8 {
    return switch (player) {
        0 => "PLAYER 1 IS IN THE SETTINGS MENU",
        1 => "PLAYER 2 IS IN THE SETTINGS MENU",
        2 => "PLAYER 3 IS IN THE SETTINGS MENU",
        3 => "PLAYER 4 IS IN THE SETTINGS MENU",
    };
}

/// A gamepad's message, by its label: it came, or went.
pub fn gamepadText(label: u16, connected: bool, buf: *[32]u8) []const u8 {
    return std.fmt.bufPrint(buf, "GAMEPAD {d} {s}", .{ label, if (connected) "CONNECTED" else "DISCONNECTED" }) catch unreachable;
}

/// The overlays over the game, from the bottom: one of each kind at most.
pub const Stack = struct {
    items: [std.enums.values(Kind).len]Overlay = undefined,
    len: u8 = 0,

    pub fn slice(self: *Stack) []Overlay {
        return self.items[0..self.len];
    }

    pub fn find(self: *Stack, k: Kind) ?*Overlay {
        for (self.slice()) |*o| if (o.* == k) return o;
        return null;
    }

    /// `o` on top; one already there of its kind is replaced, in its place.
    pub fn push(self: *Stack, o: Overlay) void {
        if (self.find(std.meta.activeTag(o))) |there| {
            there.* = o;
            return;
        }
        self.items[self.len] = o;
        self.len += 1;
    }

    pub fn remove(self: *Stack, k: Kind) void {
        for (self.slice(), 0..) |*o, i| if (o.* == k) {
            std.mem.copyForwards(Overlay, self.items[i .. self.len - 1], self.items[i + 1 .. self.len]);
            self.len -= 1;
            return;
        };
    }

    /// Whether any overlay holds the game.
    pub fn holds(self: *const Stack) bool {
        for (self.items[0..self.len]) |*o| if (o.holds()) return true;
        return false;
    }

    pub fn dims(self: *const Stack) bool {
        for (self.items[0..self.len]) |*o| if (o.dims()) return true;
        return false;
    }
};

test "the stats' lines: under the header's columns, the other's blank before its first" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("HOST     60  35%   0%   41     3", statsLine(&buf, "HOST", .{ .ticks = 60, .busy = 35, .wait = 0, .ping = 41 }, 3));
    try std.testing.expectEqualStrings("BOB      58 100%  12% 1250     6", statsLine(&buf, "BOB", .{ .ticks = 58, .busy = 100, .wait = 12, .ping = 1250 }, 6));
    try std.testing.expectEqualStrings("GUEST                          3", statsLine(&buf, "GUEST", null, 3));
}

test "the frame's stats' line: FPS whole, TPF in tenths, three places before the point" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("FPS  60  TPF   1.2 MS", (FrameStats{ .fps = 60, .tpf_tenths = 12 }).line(&buf));
    try std.testing.expectEqualStrings("FPS 144  TPF  16.7 MS", (FrameStats{ .fps = 144, .tpf_tenths = 167 }).line(&buf));
    try std.testing.expectEqualStrings("FPS   0  TPF 999.9 MS", (FrameStats{ .fps = 0, .tpf_tenths = 123456 }).line(&buf));
}

test "a replay's line: its tick of all, and how it plays" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("REPLAY 0 OF 1500", (ReplayLine{ .tick = 0, .ticks = 1500 }).line(&buf));
    try std.testing.expectEqualStrings("REPLAY 77 OF 1500  PAUSED", (ReplayLine{ .tick = 77, .ticks = 1500, .how = .paused }).line(&buf));
    try std.testing.expectEqualStrings("REPLAY 9 OF 1500  HALF SPEED", (ReplayLine{ .tick = 9, .ticks = 1500, .how = .half }).line(&buf));
    // A replay of 99,999 ticks fits the picture's width; the most a file can say, the buffer.
    try std.testing.expect((ReplayLine{ .tick = 99_999, .ticks = 99_999, .how = .quarter }).line(&buf).len <= panel_mod.columns - 1);
    _ = (ReplayLine{ .tick = std.math.maxInt(u32), .ticks = std.math.maxInt(u32), .how = .quarter }).line(&buf);
    try std.testing.expectEqualStrings("REPLAY 1500 OF 1500  END", (ReplayLine{ .tick = 1500, .ticks = 1500, .how = .end }).line(&buf));
}

test "the overlays: one of each kind, the settings hold and dim, a notice does neither" {
    var s: Stack = .{};
    s.push(.{ .notice = .{ .what = .damaged } });
    try std.testing.expect(!s.holds() and !s.dims());
    s.push(.{ .gamepad = .{ .label = 12 } });
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("GAMEPAD 12 DISCONNECTED", gamepadText(12, false, &buf));
    try std.testing.expect(!s.holds() and !s.dims());
    s.remove(.gamepad);
    s.push(.{ .peer_settings = 1 });
    try std.testing.expect(s.holds() and !s.dims());
    s.push(.{ .settings = .open(&.{}, .{}) });
    s.push(.{ .peer_settings = 0 });
    try std.testing.expectEqual(@as(u8, 3), s.len);
    try std.testing.expectEqual(@as(input.Player, 0), s.items[1].peer_settings);
    try std.testing.expect(s.holds() and s.dims());
    s.remove(.peer_settings);
    try std.testing.expect(s.items[1] == .settings and s.len == 2);
    s.remove(.settings);
    s.remove(.settings);
    try std.testing.expect(!s.holds() and s.len == 1);
    try std.testing.expectEqualStrings("PLAYER 2 IS IN THE SETTINGS MENU", peerText(1));
}
