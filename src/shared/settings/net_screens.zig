//! Network play's screens of this machine (DESIGN.md 9), overlays over the game in the settings
//! screen's style (screen.zig): the host's network options, opened by its menu's NETWORK PLAY, and
//! a client's name entry.
//!
//! - **The network options**: NAME first, the cursor on it as they open, for all of network play
//!   (this machine's player's, which other machines' lists show: A, B or C edits it a letter at a
//!   time, up and down turning the letter, left and right moving, A, B, C or START keeping it,
//!   Escape or BACK leaving it as it was). Then, on a native game whose server is not running, JOIN
//!   A GAME: the games heard on the local network, up to three, each a line with its host's name
//!   (or address), and JOIN, OBSERVE or why it can't be entered (the cursor passes a game that
//!   can't). A, B, C or START on a game joins it: this machine becomes that host's client
//!   (network_play.zig). With none, NO GAME FOUND. Then HOST A GAME: PLAYERS (2 to 4: the places of
//!   the game, one player a machine, the host's player 1; DESIGN.md 10.7, E4), PORT (the native
//!   host's, which it listens at once its server starts: fixed from then on; none on a page),
//!   OBSERVERS (whether the session takes them), SAME CHARACTER (whether two players may choose one
//!   character: always with 4 players, who cannot all differ), JOIN IN PROGRESS (whether a player
//!   may join a game under way, past its select: the host's own player coming back too); then START
//!   SERVER (the session opens: the screen stays, the host's lobby, listing who is connected while
//!   clients come), or STOP SERVER while it runs (its clients go; the screen stays), START GAME
//!   (the session opens if it is not, and the host's player goes to the character select) and EXIT
//!   (back to the menu, the server as it is). Over a game the host's player left for its clients to
//!   play on (`in_game`), START GAME is RETURN TO GAME (player 1 drops back in, when JOIN IN
//!   PROGRESS allows it), and EXIT shows the game (the host's player watching it). Up and down
//!   move, left, right, A, B or C change a value, A, B, C or START on an action act; START on a
//!   value is START GAME; Escape, the settings key's place, and a gamepad's BACK leave as EXIT
//!   does. A, B or C on PORT edits it, a digit at a time: left and right move between the digits,
//!   up and down change the one there, A, B, C or START keep the port (1 to 65535), Escape or BACK
//!   leave it as it was.
//! - **The name entry**: ENTER YOUR NAME, three letters (A to Z, then 0 to 9): up and down change
//!   the letter under the cursor, left and right move it; A, B, C or START keeps the name, Escape
//!   or BACK leaves it as it was.
//!
//! The pads' keys of this machine's players work them as they work the menus, and the arrows and
//! Escape whatever those keys are; so do the gamepads, their d-pad (or stick: game.zig gives it as
//! the d-pad) and their buttons.
const std = @import("std");
const platform = @import("../platform.zig");
const netplay = @import("../net/netplay.zig");
const protocol = @import("../net/protocol.zig");
const input = @import("../input.zig");
const panel_mod = @import("../panel.zig");
const record = @import("record.zig");

const Panel = panel_mod.Panel;
const Settings = record.Settings;

/// What a press did on a screen: stay, act and stay (the network options' server), or leave
/// (with the screen's answer kept).
pub const Result = enum { stay, acted, done, cancel };

/// A press, as the screens take it.
const Nav = enum { up, down, left, right, choose, start, back };

/// The press `e` is on this machine: a player's key (pad 1 or 2's) or a gamepad's button (its
/// d-pad, or its A, B, C and START as the players' gamepads have them: `Layout.faceOf`), by the
/// players' layout, or the arrows, Enter and Escape whatever the keys are; null for another.
fn navOf(settings: *const Settings, players: usize, e: platform.Event) ?Nav {
    switch (e.payload) {
        .key_down => |k| {
            if (k.repeat) return switch (k.key) {
                .up => .up,
                .down => .down,
                .left => .left,
                .right => .right,
                else => null,
            };
            if (settings.layout.find(k.key)) |place| if (place.player < players) return navOfButton(place.button);
            return switch (k.key) {
                .up => .up,
                .down => .down,
                .left => .left,
                .right => .right,
                .enter => .start,
                .escape => .back,
                else => null,
            };
        },
        .controller_button_down => |b| return switch (b.button) {
            .dpad_up => .up,
            .dpad_down => .down,
            .dpad_left => .left,
            .dpad_right => .right,
            .back => .back,
            else => if (settings.layout.faceOf(players, b.button)) |face| navOfButton(face) else null,
        },
        else => return null,
    }
}

fn navOfButton(b: input.Button) Nav {
    return switch (b) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .a, .b, .c => .choose,
        .start => .start,
    };
}

const box_col = 1;
const box_row = 1;
const label_col = 3;
const value_col = 24;
const title_row = 2;
const first_row = 5;

/// The host's network options.
pub const NetOptions = struct {
    row: Row = .observers,
    /// JOIN A GAME is shown (a native game, which can connect to another), its server stopped.
    joins: bool = false,
    /// The address of the game chosen in the list, which this machine joins (`Action.join`).
    joining: ?JoinAddress = null,
    /// This machine's player's name (the settings'), which other machines' lists show; the letter
    /// of it edited, and the name before the edit.
    name: [3]u8 = "AAA".*,
    editing_name: ?u2 = null,
    name_before: [3]u8 = "AAA".*,
    /// The games heard on the network, in the order they came (`setFound`).
    found: [max_found]Found = undefined,
    found_count: u8 = 0,
    /// The players of the game, the host's among them (2 to 4).
    places: u8 = 2,
    observers: bool = true,
    same_character: bool = false,
    join_in_progress: bool = true,
    /// Over a game the host's player left for its clients (the game runs on under the screen),
    /// and whether player 1 can come back to it now.
    in_game: bool = false,
    can_return: bool = false,
    /// The port the host listens at (null: none, a page's), and whether it is fixed (it listens).
    port: ?u16 = null,
    port_fixed: bool = false,
    /// The digit of the port edited (0 the first of five), and the port before the edit.
    editing: ?u3 = null,
    port_before: u16 = 0,
    /// The host's server runs (its line is STOP SERVER), and the action last taken.
    serving: bool = false,
    /// Where clients connect while the server runs, shown after CONNECTED (empty: not known).
    address: platform.NetAddress = .{},
    action: Action = .start_game,
    /// Who is connected, while the server runs (the game keeps it up to date).
    clients: [max_clients]netplay.Entry = undefined,
    client_count: u8 = 0,
    /// The players of this machine, whose keys work the screen.
    players: usize = 1,

    pub const Row = enum(u8) { name, found_0, found_1, found_2, players, port, observers, same_character, join_in_progress, server, game, exit };
    pub const Action = enum { start_server, stop_server, start_game, return_to_game, join, rename };

    /// A game's address: an IPv4 address and a port.
    pub const JoinAddress = struct {
        ip: [4]u8,
        port: u16,

        /// The URL a client connects to, in `buf`.
        pub fn url(self: JoinAddress, buf: *[26]u8) []const u8 {
            return std.fmt.bufPrint(buf, "ws://{d}.{d}.{d}.{d}:{d}", .{ self.ip[0], self.ip[1], self.ip[2], self.ip[3], self.port }) catch unreachable;
        }
    };

    /// The games JOIN A GAME lists at most.
    pub const max_found = 3;

    /// A game heard on the network, as JOIN A GAME shows it.
    pub const Found = struct {
        ip: [4]u8,
        port: u16,
        name: [3]u8,
        players: u8,
        places: u8,
        game: protocol.Status.Game,
        can: Can,

        /// What this machine can do there: JOIN (a player's place is free), OBSERVE, nothing
        /// (FULL), or nothing since the game differs (OTHER VERSION: another protocol; OTHER
        /// DATA).
        pub const Can = enum { join, observe, full, other_version, other_data };

        pub fn same(a: *const Found, b: *const Found) bool {
            return std.mem.eql(u8, &a.ip, &b.ip) and a.port == b.port;
        }

        pub fn enters(f: *const Found) bool {
            return f.can == .join or f.can == .observe;
        }

        /// Its line: its host's name, NAME on its screen (`JDM`); a host without one (a build
        /// before NAME) by its address.
        fn line(f: *const Found, buf: *[24]u8) []const u8 {
            const ip = f.ip;
            if (f.name[0] == ' ') return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch unreachable;
            return std.fmt.bufPrint(buf, "{s}", .{f.name}) catch unreachable;
        }

        fn canText(f: *const Found) []const u8 {
            return switch (f.can) {
                .join => "JOIN",
                .observe => "OBSERVE",
                .full => "FULL",
                .other_version => "OTHER VERSION",
                .other_data => "OTHER DATA",
            };
        }
    };

    /// The games heard now, in their order (at most `max_found`). The cursor on a game stays on
    /// it; on a game gone, it goes to the line now there, or the next it takes.
    pub fn setFound(self: *NetOptions, games: []const Found) void {
        const n = @min(games.len, max_found);
        const at = foundIndex(self.row);
        const was: ?Found = if (at) |i| (if (i < self.found_count) self.found[i] else null) else null;
        @memcpy(self.found[0..n], games[0..n]);
        self.found_count = @intCast(n);
        const i = at orelse return;
        if (was) |w| for (self.found[0..n], 0..) |*f, j| if (f.same(&w) and f.enters()) {
            self.row = foundRow(j);
            return;
        };
        self.row = foundRow(i);
        if (!self.takes(self.row)) self.move(1);
    }

    fn foundIndex(r: Row) ?usize {
        return switch (r) {
            .found_0 => 0,
            .found_1 => 1,
            .found_2 => 2,
            else => null,
        };
    }

    fn foundRow(i: usize) Row {
        return @fromBackingInt(@intCast(@backingInt(Row.found_0) + i));
    }
    /// The clients the screen lists.
    pub const max_clients = 8;

    const digits = 5;

    /// What the options choose of the session.
    pub const Choice = struct { places: u8 = 2, observers: bool = true, same_character: bool = false, join_in_progress: bool = true };

    pub fn choice(self: *const NetOptions) Choice {
        return .{ .places = self.places, .observers = self.observers, .same_character = self.sameCharacter(), .join_in_progress = self.join_in_progress };
    }

    /// Whether two players may choose one character: the line's, and always with four.
    pub fn sameCharacter(self: *const NetOptions) bool {
        return self.same_character or self.places == max_places;
    }

    pub const min_places = 2;
    pub const max_places = 4;

    /// The options as they open: the cursor on NAME.
    pub fn open(self: NetOptions) NetOptions {
        var o = self;
        o.row = .name;
        return o;
    }

    /// JOIN A GAME's lines are there.
    fn joinShown(self: *const NetOptions) bool {
        return self.joins and !self.serving and !self.in_game;
    }

    /// Takes one event.
    pub fn handle(self: *NetOptions, settings: *const Settings, e: platform.Event) Result {
        const nav = navOf(settings, self.players, e) orelse return .stay;
        if (self.editing_name) |*at| {
            switch (nav) {
                .left => at.* = if (at.* == 0) 2 else at.* - 1,
                .right => at.* = if (at.* == 2) 0 else at.* + 1,
                .up, .down => self.name[at.*] = turnLetter(self.name[at.*], nav == .down),
                .choose, .start => {
                    self.editing_name = null;
                    if (std.mem.eql(u8, &self.name, &self.name_before)) return .stay;
                    self.action = .rename;
                    return .acted;
                },
                .back => {
                    self.name = self.name_before;
                    self.editing_name = null;
                },
            }
            return .stay;
        }
        if (self.editing) |*at| {
            const port = self.port.?;
            switch (nav) {
                .left => at.* = if (at.* == 0) digits - 1 else at.* - 1,
                .right => at.* = if (at.* == digits - 1) 0 else at.* + 1,
                .up, .down => self.port = turnDigit(port, at.*, nav == .up),
                .choose, .start => {
                    if (port == 0) self.port = self.port_before;
                    self.editing = null;
                },
                .back => {
                    self.port = self.port_before;
                    self.editing = null;
                },
            }
            return .stay;
        }
        switch (nav) {
            .up => self.move(-1),
            .down => self.move(1),
            .left, .right => self.change(nav == .right),
            .choose => switch (self.row) {
                .server, .game, .exit, .found_0, .found_1, .found_2 => return self.act(self.row),
                .name => {
                    self.name_before = self.name;
                    self.editing_name = 0;
                },
                .port => {
                    self.port_before = self.port.?;
                    self.editing = 0;
                },
                else => self.change(true),
            },
            // On an action, START is A there; on a value, START GAME.
            .start => return self.act(switch (self.row) {
                .server, .exit, .found_0, .found_1, .found_2 => self.row,
                else => .game,
            }),
            .back => return .cancel,
        }
        return .stay;
    }

    /// The action of line `r`: START SERVER or STOP SERVER (the screen stays), START GAME, EXIT.
    fn act(self: *NetOptions, r: Row) Result {
        switch (r) {
            .server => {
                self.action = if (self.serving) .stop_server else .start_server;
                return .acted;
            },
            .game => {
                if (!self.takes(.game)) return .stay;
                self.action = if (self.in_game) .return_to_game else .start_game;
                return .done;
            },
            // A game heard: joined at its address.
            .found_0, .found_1, .found_2 => {
                if (!self.takes(r)) return .stay;
                const f = &self.found[foundIndex(r).?];
                self.joining = .{ .ip = f.ip, .port = f.port };
                self.action = .join;
                return .done;
            },
            else => return .cancel,
        }
    }

    /// The server as the game left it after an action: running or not, its port fixed or not;
    /// started, the cursor goes to START GAME.
    pub fn served(self: *NetOptions, serving: bool, port_fixed: bool, address: ?platform.NetAddress) void {
        if (serving and !self.serving) self.row = .game;
        // JOIN A GAME goes while the server runs: the cursor on it goes to START SERVER.
        if (!serving and self.serving and self.joins) self.row = .server;
        self.serving = serving;
        self.port_fixed = port_fixed;
        self.address = if (serving) address orelse .{} else .{};
        if (!serving) self.client_count = 0;
    }

    /// Whether the cursor takes line `r`: PORT when there is one to change, SAME CHARACTER but
    /// with four players.
    fn takes(self: *const NetOptions, r: Row) bool {
        return switch (r) {
            .port => self.port != null and !self.port_fixed,
            .same_character => self.places != max_places,
            .game => !self.in_game or self.can_return,
            .found_0, .found_1, .found_2 => self.joinShown() and foundIndex(r).? < self.found_count and self.found[foundIndex(r).?].enters(),
            else => true,
        };
    }

    /// The cursor to the next line it takes up (`step` -1) or down, round the ends.
    fn move(self: *NetOptions, step: i8) void {
        const n = std.enums.values(Row).len;
        var i: usize = @backingInt(self.row);
        for (0..n) |_| {
            i = if (step < 0) (i + n - 1) % n else (i + 1) % n;
            if (self.takes(@fromBackingInt(@intCast(i)))) break;
        }
        self.row = @fromBackingInt(@intCast(i));
    }

    /// The value of the cursor's line changed: a yes or no turned, PLAYERS one up (`up`) or down,
    /// round from 4 to 2.
    fn change(self: *NetOptions, up: bool) void {
        switch (self.row) {
            .players => self.places = if (up)
                (if (self.places >= max_places) min_places else self.places + 1)
            else if (self.places <= min_places) max_places else self.places - 1,
            .observers => self.observers = !self.observers,
            .same_character => self.same_character = !self.same_character,
            .join_in_progress => self.join_in_progress = !self.join_in_progress,
            else => {},
        }
    }

    /// The port with its digit `at` (of five, from the first) one up or down, round from 9 to 0;
    /// past 65535, 65535.
    fn turnDigit(port: u16, at: u3, up: bool) u16 {
        var weight: u32 = 1;
        for (0..digits - 1 - @as(usize, at)) |_| weight *= 10;
        const d = (port / weight) % 10;
        const turned: u32 = if (up) (d + 1) % 10 else (d + 9) % 10;
        const v = @as(u32, port) - d * weight + turned * weight;
        return @intCast(@min(v, std.math.maxInt(u16)));
    }

    /// The panel's row of line `r` (PORT's none without a port; the actions after a blank).
    fn rowOf(self: *const NetOptions, r: Row) usize {
        var row: usize = first_row;
        const join = self.joinShown();
        for (std.enums.values(Row)) |x| {
            if (x == .port and self.port == null) continue;
            if (foundIndex(x) != null and !join) continue;
            // With JOIN A GAME: a blank after NAME and its heading above the games heard (three
            // rows, whether there are or not), a blank and HOST A GAME's above PLAYERS. Without
            // (the server running), the lines one under the other, room for the lobby below.
            if (join and x == .found_0) row += 2;
            if (join and x == .players) row += 2;
            if (x == .server) row += 1;
            if (x == r) return row;
            row += 1;
        }
        unreachable;
    }

    pub fn draw(self: *const NetOptions, p: *Panel, arrow: bool) Panel.Error!void {
        try p.box(box_col, box_row, panel_mod.columns - 2 * box_col, panel_mod.rows - 2 * box_row);
        try p.text(label_col, title_row, "NETWORK PLAY", .bright);
        var port_buf: [8]u8 = undefined;
        const port_text: ?[]const u8 = if (self.port) |v| std.fmt.bufPrint(&port_buf, "{d}", .{v}) catch unreachable else null;
        const places_text: []const u8 = switch (self.places) {
            2 => "2",
            3 => "3",
            else => "4",
        };
        const join = self.joinShown();
        if (join) {
            try p.text(label_col, self.rowOf(.found_0) - 1, "JOIN A GAME", .bright);
            try p.text(label_col, self.rowOf(.players) - 1, "HOST A GAME", .bright);
            if (self.found_count == 0) try p.text(label_col, self.rowOf(.found_0), "NO GAME FOUND", .plain);
            for (self.found[0..self.found_count], 0..) |*f, i| {
                const r = foundRow(i);
                const tone: panel_mod.Tone = if (r == self.row) .bright else .dim;
                var buf: [24]u8 = undefined;
                try p.text(label_col, self.rowOf(r), f.line(&buf), tone);
                try p.text(value_col, self.rowOf(r), f.canText(), tone);
            }
        }
        const rows = [_]struct { Row, []const u8, ?[]const u8 }{
            .{ .name, "NAME", &self.name },
            .{ .players, "PLAYERS", places_text },
            .{ .port, "PORT", port_text },
            .{ .observers, "OBSERVERS", if (self.observers) "YES" else "NO" },
            .{ .same_character, "SAME CHARACTER", if (self.sameCharacter()) "YES" else "NO" },
            .{ .join_in_progress, "JOIN IN PROGRESS", if (self.join_in_progress) "YES" else "NO" },
            .{ .server, if (self.serving) "STOP SERVER" else "START SERVER", null },
            .{ .game, if (self.in_game) "RETURN TO GAME" else "START GAME", null },
            .{ .exit, "EXIT", null },
        };
        for (rows) |r| {
            if (r[0] == .port and self.port == null) continue;
            // A fixed port the one listened at, SAME CHARACTER with four: dim, never chosen.
            const tone: panel_mod.Tone = if (r[0] == self.row) .bright else .dim;
            const row = self.rowOf(r[0]);
            try p.text(label_col, row, r[1], tone);
            if (r[0] == .name) if (self.editing_name) |at| {
                // Its three letters apart, as the port's digits, the one edited bright.
                for (self.name, 0..) |ch, i| try p.text(value_col + 2 * i, row, &.{ch}, if (i == at) .bright else .dim);
                if (arrow) p.arrowAt(@intCast(value_col + 2 * @as(usize, at) - 1), @intCast(row));
                continue;
            };
            if (r[0] == .port) if (self.editing) |at| {
                // Its five digits apart, the one edited bright, the arrow before it.
                var buf: [digits]u8 = undefined;
                _ = std.fmt.bufPrint(&buf, "{d:0>5}", .{self.port.?}) catch unreachable;
                for (buf, 0..) |ch, i| try p.text(value_col + 2 * i, row, &.{ch}, if (i == at) .bright else .dim);
                if (arrow) p.arrowAt(@intCast(value_col + 2 * @as(usize, at) - 1), @intCast(row));
                continue;
            };
            if (r[2]) |v| try p.text(value_col, row, v, tone);
        }
        // The lobby: who is connected, while the server runs.
        if (self.serving) {
            const top = self.rowOf(.exit) + 2;
            try p.text(label_col, top, "CONNECTED", .bright);
            try p.text(label_col + "CONNECTED ".len, top, self.address.text(), .plain);
            // The host's player out of the game its clients play on: in its lobby. Legible, not
            // lines to choose: plain.
            try p.text(label_col, top + 1, if (self.in_game) "LOCAL - LOBBY" else netplay.local_line, .plain);
            for (self.clients[0..self.client_count], 0..) |*c, i| {
                var buf: [24]u8 = undefined;
                try p.text(label_col, top + 2 + i, c.line(&buf), .plain);
            }
        }
        if (self.editing != null or self.editing_name != null) return;
        const action = self.row == .server or self.row == .game or self.row == .exit or foundIndex(self.row) != null;
        const col: i32 = if (action) label_col - 1 else value_col - 1;
        if (arrow) p.arrowAt(col, @intCast(self.rowOf(self.row)));
    }
};

/// The letters a name takes, in their order.
const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

/// A name's letter turned: the next in `letters` (`next`), or the one before, round the ends.
fn turnLetter(ch: u8, next: bool) u8 {
    const i = std.mem.indexOfScalar(u8, letters, ch) orelse 0;
    const n = letters.len;
    return letters[if (next) (i + 1) % n else (i + n - 1) % n];
}

/// A client's name entry.
pub const NameEntry = struct {
    name: [3]u8 = "AAA".*,
    at: u2 = 0,
    players: usize = 1,

    pub fn open(name: [3]u8, players: usize) NameEntry {
        var e: NameEntry = .{ .players = players };
        for (name, 0..) |ch, i| e.name[i] = if (std.mem.indexOfScalar(u8, letters, ch) != null) ch else 'A';
        return e;
    }

    pub fn handle(self: *NameEntry, settings: *const Settings, e: platform.Event) Result {
        const nav = navOf(settings, self.players, e) orelse return .stay;
        switch (nav) {
            .up, .down => self.name[self.at] = turnLetter(self.name[self.at], nav == .down),
            .left => self.at = if (self.at == 0) 2 else self.at - 1,
            .right => self.at = if (self.at == 2) 0 else self.at + 1,
            .choose, .start => return .done,
            .back => return .cancel,
        }
        return .stay;
    }

    pub fn draw(self: *const NameEntry, p: *Panel, arrow: bool) Panel.Error!void {
        try p.box(box_col, box_row, panel_mod.columns - 2 * box_col, panel_mod.rows - 2 * box_row);
        try p.text(label_col, title_row, "ENTER YOUR NAME", .bright);
        const col = (panel_mod.columns - 5) / 2;
        for (self.name, 0..) |ch, i| try p.text(col + 2 * i, 12, &.{ch}, if (i == self.at) .bright else .dim);
        if (arrow) p.arrowAt(@intCast(col + 2 * @as(usize, self.at) - 1), 12);
        try p.text(label_col, panel_mod.rows - 3, "UP, DOWN: THE LETTER. A, B, C: DONE.", .plain);
    }
};

const testing = std.testing;

fn key(k: platform.Key) platform.Event {
    return .{ .time_ns = 0, .payload = .{ .key_down = .{ .key = k } } };
}

test "the network options: values changed, START SERVER or GAME, STOP SERVER; EXIT or Escape leave" {
    const s: Settings = .{};
    var o: NetOptions = .{};
    try testing.expectEqual(Result.stay, o.handle(&s, key(.z)));
    try testing.expect(!o.observers);
    _ = o.handle(&s, key(.down));
    _ = o.handle(&s, key(.right));
    try testing.expect(o.same_character);
    _ = o.handle(&s, key(.down));
    _ = o.handle(&s, key(.z));
    try testing.expect(!o.join_in_progress);
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(Result.acted, o.handle(&s, key(.x)));
    try testing.expectEqual(NetOptions.Action.start_server, o.action);
    // Started: STOP SERVER, the cursor on START GAME, the address shown; stopped, none.
    o.served(true, true, .of("192.168.1.97", 8000));
    try testing.expectEqual(NetOptions.Row.game, o.row);
    try testing.expectEqualStrings("192.168.1.97:8000", o.address.text());
    o.served(false, true, .of("192.168.1.97", 8000));
    try testing.expectEqualStrings("", o.address.text());
    o.served(true, true, null);
    try testing.expectEqualStrings("", o.address.text());
    o.row = .server;
    try testing.expectEqual(Result.acted, o.handle(&s, key(.x)));
    try testing.expectEqual(NetOptions.Action.stop_server, o.action);
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(Result.done, o.handle(&s, key(.x)));
    try testing.expectEqual(NetOptions.Action.start_game, o.action);
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(Result.cancel, o.handle(&s, key(.c)));
    try testing.expectEqual(Result.cancel, o.handle(&s, key(.escape)));
    o.row = .observers;
    o.action = .stop_server;
    try testing.expectEqual(Result.done, o.handle(&s, key(.enter)));
    try testing.expectEqual(NetOptions.Action.start_game, o.action);
    // START on an action is A there.
    o.row = .server;
    o.serving = false;
    try testing.expectEqual(Result.acted, o.handle(&s, key(.enter)));
    try testing.expectEqual(NetOptions.Action.start_server, o.action);
    o.row = .exit;
    try testing.expectEqual(Result.cancel, o.handle(&s, key(.enter)));
    // PORT is not a line the cursor takes without one: up from OBSERVERS, PLAYERS.
    o.row = .observers;
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.players, o.row);
}

test "the network options' PLAYERS: 2 to 4 round both ways; with 4, SAME CHARACTER on and fixed" {
    const s: Settings = .{};
    var o: NetOptions = .{ .row = .players };
    try testing.expectEqual(@as(u8, 2), o.choice().places);
    _ = o.handle(&s, key(.right));
    try testing.expectEqual(@as(u8, 3), o.places);
    try testing.expect(!o.choice().same_character);
    _ = o.handle(&s, key(.z));
    try testing.expectEqual(@as(u8, 4), o.places);
    try testing.expect(o.choice().same_character and !o.same_character);
    // SAME CHARACTER is skipped: down from OBSERVERS goes to JOIN IN PROGRESS.
    o.row = .observers;
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(NetOptions.Row.join_in_progress, o.row);
    o.row = .players;
    _ = o.handle(&s, key(.right));
    try testing.expectEqual(@as(u8, 2), o.places);
    _ = o.handle(&s, key(.left));
    try testing.expectEqual(@as(u8, 4), o.places);
    _ = o.handle(&s, key(.left));
    try testing.expectEqual(@as(u8, 3), o.places);
}

test "over a game in progress: RETURN TO GAME when player 1 can come back, else skipped; EXIT" {
    const s: Settings = .{};
    var o: NetOptions = .{ .in_game = true, .serving = true, .row = .server };
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(NetOptions.Row.exit, o.row);
    // START on a value would be RETURN TO GAME: not now.
    o.row = .observers;
    try testing.expectEqual(Result.stay, o.handle(&s, key(.enter)));
    o.can_return = true;
    o.row = .server;
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(NetOptions.Row.game, o.row);
    try testing.expectEqual(Result.done, o.handle(&s, key(.z)));
    try testing.expectEqual(NetOptions.Action.return_to_game, o.action);
    o.row = .exit;
    try testing.expectEqual(Result.cancel, o.handle(&s, key(.z)));
}

test "the network options' PORT: edited a digit at a time, kept or left; fixed, not taken" {
    const s: Settings = .{};
    var o = (NetOptions{ .port = 8000 }).open();
    try testing.expectEqual(NetOptions.Row.name, o.row);
    o.row = .port;
    _ = o.handle(&s, key(.z));
    try testing.expectEqual(@as(?u3, 0), o.editing);
    // 08000: the first digit up twice, the second down once, kept.
    _ = o.handle(&s, key(.up));
    _ = o.handle(&s, key(.up));
    _ = o.handle(&s, key(.right));
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(@as(?u16, 27000), o.port);
    try testing.expectEqual(Result.stay, o.handle(&s, key(.enter)));
    try testing.expect(o.editing == null and o.port.? == 27000);
    // Past 65535: 65535. Escape leaves the port as it was.
    _ = o.handle(&s, key(.z));
    for (0..4) |_| _ = o.handle(&s, key(.up));
    try testing.expectEqual(@as(?u16, 65535), o.port);
    _ = o.handle(&s, key(.escape));
    try testing.expectEqual(@as(?u16, 27000), o.port);
    // Up from PORT goes to PLAYERS, NAME, then round to EXIT; fixed, the cursor does not take it.
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.players, o.row);
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.name, o.row);
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.exit, o.row);
    var fixed = (NetOptions{ .port = 8000, .port_fixed = true }).open();
    fixed.row = .observers;
    _ = fixed.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.players, fixed.row);
}

test "JOIN A GAME: under NAME, above HOST A GAME, the cursor on NAME as without it; gone while serving" {
    const s: Settings = .{};
    var o = (NetOptions{ .port = 8000, .joins = true }).open();
    try testing.expectEqual(NetOptions.Row.name, o.row);
    // No game: down from NAME, PLAYERS.
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(NetOptions.Row.players, o.row);
    o.row = .port;
    try testing.expectEqual(@as(usize, 5), o.rowOf(.name));
    try testing.expectEqual(@as(usize, 8), o.rowOf(.found_0));
    try testing.expectEqual(@as(usize, 13), o.rowOf(.players));
    try testing.expectEqual(@as(usize, 21), o.rowOf(.exit));
    // No game: up from PORT, PLAYERS, NAME, then round to EXIT; START on a value is START GAME.
    for (0..3) |_| _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.exit, o.row);
    o.row = .port;
    try testing.expectEqual(Result.done, o.handle(&s, key(.enter)));
    try testing.expectEqual(NetOptions.Action.start_game, o.action);
    // The server started: the part goes, the cursor never on it; stopped, back.
    o.served(true, true, null);
    try testing.expectEqual(@as(usize, 6), o.rowOf(.players));
    o.setFound(&.{.{ .ip = .{ 192, 168, 1, 9 }, .port = 8000, .name = "JDM".*, .players = 1, .places = 2, .game = .none, .can = .join }});
    for (0..12) |_| {
        _ = o.handle(&s, key(.down));
        try testing.expect(o.row != .found_0);
    }
    o.row = .server;
    o.served(false, true, null);
    try testing.expectEqual(NetOptions.Row.server, o.row);
    try testing.expectEqual(@as(usize, 13), o.rowOf(.players));
    // A machine that cannot join (a page) has no such part: NAME first, the cursor on it.
    const page = (NetOptions{}).open();
    try testing.expectEqual(NetOptions.Row.name, page.row);
    try testing.expectEqual(@as(usize, 5), page.rowOf(.name));
}

test "NAME: edited a letter at a time; kept, the game renames; Escape leaves it as it was" {
    const s: Settings = .{};
    var o = (NetOptions{ .port = 8000, .joins = true, .name = "JDM".* }).open();
    try testing.expectEqual(NetOptions.Row.name, o.row);
    _ = o.handle(&s, key(.z));
    try testing.expectEqual(@as(?u2, 0), o.editing_name);
    // Down: the next letter (J to K); left round to the last, up: M to L.
    _ = o.handle(&s, key(.down));
    _ = o.handle(&s, key(.left));
    _ = o.handle(&s, key(.up));
    try testing.expectEqualSlices(u8, "KDL", &o.name);
    try testing.expectEqual(Result.acted, o.handle(&s, key(.enter)));
    try testing.expectEqual(NetOptions.Action.rename, o.action);
    try testing.expect(o.editing_name == null);
    // Escape: as it was; kept unchanged: nothing to do.
    _ = o.handle(&s, key(.z));
    _ = o.handle(&s, key(.down));
    _ = o.handle(&s, key(.escape));
    try testing.expectEqualSlices(u8, "KDL", &o.name);
    _ = o.handle(&s, key(.z));
    try testing.expectEqual(Result.stay, o.handle(&s, key(.z)));
    // START on it, not edited: START GAME, as on any value.
    try testing.expectEqual(Result.done, o.handle(&s, key(.enter)));
    try testing.expectEqual(NetOptions.Action.start_game, o.action);
}

test "the games heard: listed in their order, the cursor kept on its game, one that can't be entered passed" {
    const s: Settings = .{};
    const game = struct {
        fn of(last: u8, can: NetOptions.Found.Can) NetOptions.Found {
            return .{ .ip = .{ 192, 168, 1, last }, .port = 8000, .name = "JDM".*, .players = 1, .places = 2, .game = .none, .can = can };
        }
    };
    var o = (NetOptions{ .port = 8000, .joins = true }).open();
    // Down from NAME: the first game. Up from PORT: PLAYERS, then the games from the last (one
    // that cannot be entered passed), then NAME.
    o.setFound(&.{ game.of(10, .join), game.of(11, .other_version), game.of(12, .observe) });
    _ = o.handle(&s, key(.down));
    try testing.expectEqual(NetOptions.Row.found_0, o.row);
    o.row = .port;
    for (0..2) |_| _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.found_2, o.row);
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.found_0, o.row);
    _ = o.handle(&s, key(.up));
    try testing.expectEqual(NetOptions.Row.name, o.row);
    o.row = .found_0;
    // A game comes before it, another goes: the cursor stays on its game.
    o.setFound(&.{ game.of(9, .join), game.of(10, .join), game.of(12, .observe) });
    try testing.expectEqual(NetOptions.Row.found_1, o.row);
    // Its game goes: the cursor on the line now there; the last gone, the next it takes.
    o.setFound(&.{ game.of(9, .join), game.of(12, .observe) });
    try testing.expectEqual(NetOptions.Row.found_1, o.row);
    o.setFound(&.{game.of(9, .join)});
    try testing.expectEqual(NetOptions.Row.players, o.row);
    // A game chosen: joined at its address.
    o.setFound(&.{ game.of(9, .join), game.of(13, .full) });
    o.row = .found_0;
    try testing.expectEqual(Result.done, o.handle(&s, key(.z)));
    try testing.expectEqual(NetOptions.Action.join, o.action);
    try testing.expectEqual(NetOptions.JoinAddress{ .ip = .{ 192, 168, 1, 9 }, .port = 8000 }, o.joining.?);
    // At most three; the rows the same whether there are games or not.
    o.setFound(&.{ game.of(1, .join), game.of(2, .join), game.of(3, .join), game.of(4, .join) });
    try testing.expectEqual(@as(u8, 3), o.found_count);
    try testing.expectEqual(@as(usize, 13), o.rowOf(.players));
    // A game's line: its host's name; without one, its address, which ends two columns before
    // what this machine can do there.
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("JDM", o.found[0].line(&buf));
    var other = o.found[0];
    other.name = "   ".*;
    other.ip = .{ 192, 168, 100, 100 };
    try testing.expectEqualStrings("192.168.100.100", other.line(&buf));
    try testing.expect(label_col + other.line(&buf).len + 2 <= value_col);
}

test "the name entry: letters up and down, the cursor round, A keeps it" {
    const s: Settings = .{};
    var e: NameEntry = .open(.{ ' ', 'B', '?' }, 1);
    try testing.expectEqualSlices(u8, "ABA", &e.name);
    _ = e.handle(&s, key(.up));
    try testing.expectEqual(@as(u8, '9'), e.name[0]);
    _ = e.handle(&s, key(.left));
    _ = e.handle(&s, key(.down));
    try testing.expectEqualSlices(u8, "9BB", &e.name);
    try testing.expectEqual(Result.done, e.handle(&s, key(.z)));
    try testing.expectEqual(Result.cancel, e.handle(&s, key(.escape)));
    // A gamepad: its d-pad, and its A, B or C as player 1's gamepad has them; its BACK leaves.
    var g: Settings = .{};
    _ = g.layout.identify("6B", "6B", &.{});
    g.layout.assign(0, 1);
    _ = g.bindButton(1, 0, .right_shoulder);
    _ = e.handle(&g, button(.dpad_down));
    try testing.expectEqualSlices(u8, "9BC", &e.name);
    try testing.expectEqual(Result.done, e.handle(&g, button(.right_shoulder)));
    try testing.expectEqual(Result.cancel, e.handle(&g, button(.back)));
}

fn button(b: platform.ControllerButton) platform.Event {
    return .{ .time_ns = 0, .payload = .{ .controller_button_down = .{ .controller = @fromBackingInt(1), .button = b } } };
}
