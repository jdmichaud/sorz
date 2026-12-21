//! A host's beacon (DESIGN.md 9): what NETWORK PLAY's list says of a game on the local network,
//! sent once a second while the host's session is open, and read by the machines that hear it.
//! Its form is fixed, 24 bytes, little-endian:
//!
//! | bytes | what                                                                    |
//! |-------|-------------------------------------------------------------------------|
//! | 0-3   | `SORZ`                                                                  |
//! | 4     | the form's version (1)                                                  |
//! | 5-6   | the session protocol's version (`protocol.version`)                     |
//! | 7-14  | the first 8 bytes of the game data's identity                           |
//! | 15-16 | the TCP port the host listens at                                        |
//! | 17-19 | its player's name (spaces: none)                                        |
//! | 20    | its game's places (the network options' PLAYERS, 2 to 4)                |
//! | 21    | the players in its game, its own player among them                      |
//! | 22    | its game: 0 none (its menu), 1 its select, 2 play                       |
//! | 23    | a player's place is free (bit 0), it takes observers (bit 1)           |
//!
//! The sender's address is the packet's; anything else is not a beacon.
const std = @import("std");
const protocol = @import("protocol.zig");

pub const len = 24;
const magic = "SORZ";
const form_version = 1;

pub const Beacon = struct {
    protocol: u16 = protocol.version,
    data: [8]u8,
    port: u16,
    name: protocol.Name,
    places: u8,
    players: u8,
    game: protocol.Status.Game,
    place: bool,
    observers: bool,

    pub fn encode(b: *const Beacon, buf: *[len]u8) []const u8 {
        buf[0..4].* = magic.*;
        buf[4] = form_version;
        std.mem.writeInt(u16, buf[5..7], b.protocol, .little);
        buf[7..15].* = b.data;
        std.mem.writeInt(u16, buf[15..17], b.port, .little);
        buf[17..20].* = b.name;
        buf[20] = b.places;
        buf[21] = b.players;
        buf[22] = @backingInt(b.game);
        buf[23] = @as(u8, @intFromBool(b.place)) | @as(u8, @intFromBool(b.observers)) << 1;
        return buf;
    }

    /// The beacon in `bytes`, or null for anything else (another length, another magic or form
    /// version, a value out of its range).
    pub fn decode(bytes: []const u8) ?Beacon {
        if (bytes.len != len or !std.mem.eql(u8, bytes[0..4], magic) or bytes[4] != form_version) return null;
        const game = std.enums.fromInt(protocol.Status.Game, bytes[22]) orelse return null;
        if (bytes[23] >> 2 != 0) return null;
        const b: Beacon = .{
            .protocol = std.mem.readInt(u16, bytes[5..7], .little),
            .data = bytes[7..15].*,
            .port = std.mem.readInt(u16, bytes[15..17], .little),
            .name = bytes[17..20].*,
            .places = bytes[20],
            .players = bytes[21],
            .game = game,
            .place = bytes[23] & 1 != 0,
            .observers = bytes[23] & 2 != 0,
        };
        if (b.port == 0 or b.places < 2 or b.places > 4 or b.players > b.places) return null;
        return b;
    }
};

test "a beacon's form: read back; anything else is not one" {
    const b: Beacon = .{ .data = .{ 1, 2, 3, 4, 5, 6, 7, 8 }, .port = 8000, .name = "JDM".*, .places = 4, .players = 2, .game = .play, .place = true, .observers = false };
    var buf: [len]u8 = undefined;
    const form = b.encode(&buf);
    try std.testing.expectEqual(@as(usize, len), form.len);
    try std.testing.expectEqual(b, Beacon.decode(form).?);
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(form[0 .. len - 1]));
    var bad = buf;
    bad[0] = 'X';
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(&bad));
    bad = buf;
    bad[4] = 2;
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(&bad));
    bad = buf;
    bad[22] = 3;
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(&bad));
    bad = buf;
    bad[21] = 5;
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(&bad));
    bad = buf;
    bad[23] = 4;
    try std.testing.expectEqual(@as(?Beacon, null), Beacon.decode(&bad));
}
