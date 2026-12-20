//! The SDL platform module, of Linux and Windows: the only code that links SDL3.
const std = @import("std");
const sorz = @import("sorz");
pub const c = @import("c");
pub const backend = @import("backend.zig");
pub const eventlog = @import("eventlog.zig");
pub const host = @import("host.zig");
pub const SdlBackend = backend.SdlBackend;

test {
    std.testing.refAllDecls(@This());
}

/// The linked SDL release, as "major.minor.patch".
pub fn linkedVersion(buf: []u8) []const u8 {
    const v = c.SDL_GetVersion();
    const major = @divTrunc(v, 1_000_000);
    const minor = @mod(@divTrunc(v, 1000), 1000);
    const patch = @mod(v, 1000);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ major, minor, patch }) catch unreachable;
}

pub const VersionCheck = struct {
    linked: []const u8,
    pinned: []const u8,
    matches: bool,
};

/// Compares the linked SDL release with the release that build.zig recorded, the `sdl3` package's:
/// they differ only if the package and build.zig's `sdl_version` fall out of step.
pub fn checkVersion(buf: []u8) VersionCheck {
    const linked = linkedVersion(buf);
    return .{ .linked = linked, .pinned = sorz.version.sdl, .matches = std.mem.eql(u8, linked, sorz.version.sdl) };
}

test "the linked library is the pinned SDL 3 release" {
    var buf: [32]u8 = undefined;
    try std.testing.expect(checkVersion(&buf).matches);
    try std.testing.expect(std.mem.startsWith(u8, linkedVersion(&buf), "3."));
}

test "SDL initialises and shuts down without a display" {
    try std.testing.expect(c.SDL_Init(0));
    c.SDL_Quit();
}
