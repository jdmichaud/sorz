//! The interactive host: the outer loop of the SDL targets, Linux and Windows (DESIGN.md).
//!
//! It owns the backend, the asset and storage providers and the game. It decides when the next
//! update runs; the game decides what happens in an update. The display paces the presentation when
//! the renderer presents in step with it; else a sleep at `fallback_hz` paces it.
//!
//! Information goes to standard error, as log lines (native/log.zig). Standard output carries only
//! the `--event-log` lines.
const std = @import("std");
const sorz = @import("sorz");
const native = @import("native");
const c = @import("c");
const version = @import("root.zig");
const SdlBackend = @import("backend.zig").SdlBackend;

/// The rate of the fallback pacer, when the display does not pace the presentation.
pub const fallback_hz: u32 = 60;

/// Whether the executable refuses to start without a game path. Without one the game shows its
/// test pattern (game.zig), which the checks run on.
pub const assets_required = false;

/// The help's head: how sorz is called (then `--help` names the folders: native/cli.zig
/// `writeStorageHelp`), and its options.
pub const usage_head =
    \\usage: sorz [OPTIONS] [DIR|ROM]
    \\       sorz DIR|ROM --server [ADDRESS:]PORT
    \\
;

pub const usage_options =
    \\  DIR|ROM              the game directory (its content tree), or the user's ROM, whose
    \\                       content is extracted in memory; without either, the ROM built
    \\                       into sorz-standalone, else a test pattern
    \\  --help, -h           show this help
    \\  --scale N            window scale, 1 to 64, for this run (default: the settings',
    \\                       3 at first)
    \\  --fullscreen         the whole display for this run (default: the settings')
    \\  --no-vsync           do not ask for display-paced presentation
    \\  --software           force SDL's software renderer
    \\  --event-log SECONDS  write every polled event to standard output as one JSON line
    \\                       and quit after that many seconds
    \\  --run-for SECONDS    quit after that many seconds, without the event log
    \\  --fps N              the fallback pacer's rate, 1 to 1000 (default 60)
    \\  --saves DIR          where the replays are kept (default: above)
    \\  --config DIR         where the settings are kept (default: above)
    \\  --original           the cartridge exactly: its game menu, its options and its pause on
    \\                       START, without the port's additions (ADVANCED SETTINGS in
    \\                       OPTIONS, START opening the settings during play); the settings
    \\                       key (F1) opens the settings; not with network play
    \\  --netplay [ADDRESS:]PORT  play with a second player over the network, as the host
    \\                       (player 1): listen at PORT, where the browser build's page is
    \\                       served too, with the game's files; the guest's 2 PLAYERS joins
    \\                       your game, at the character select or in the round
    \\  --join ws://ADDRESS:PORT  play with the host at that address, as player 2: your
    \\                       2 PLAYERS joins its game
    \\  --delay N            the host's input delay in display ticks, 2 to 6 (default: from
    \\                       the round trip)
    \\  --server [ADDRESS:]PORT  server mode, with no window and no game: serve the page and
    \\                       the game's files of DIR|ROM at PORT, and relay network play between
    \\                       the browsers (sorz-server does the same without SDL's libraries)
    \\  --replay FILE        play the replay FILE (F5 saves the last 20 seconds of a game as
    \\                       one in the saves): Space pauses, Right steps a tick while paused,
    \\                       Left goes back to the previous snapshot (every 5 s), S plays at
    \\                       full, half and quarter speed in turn, F4 hides and shows the pads
    \\                       and the replay's line, Escape leaves; a gamepad's START is Space,
    \\                       its D-pad's Left and Right the arrows
    \\
;

pub const usage = usage_head ++ usage_options;

pub const Options = struct {
    help: bool = false,
    scale: ?u32 = null,
    /// `--fullscreen`: the whole display for this run, whatever the settings say.
    fullscreen: bool = false,
    /// `--no-vsync` sets it to false.
    vsync: ?bool = null,
    software: bool = false,
    /// When set, the run stops after this many nanoseconds, and the host logs every event.
    event_log_ns: ?u64 = null,
    /// `--run-for`: stop after this many nanoseconds, without an event log.
    run_for_ns: ?u64 = null,
    /// `--fps`: the rate of the fallback pacer. It changes only the pacing, never the game.
    fps: ?u32 = null,
    /// The sources of the game's assets and saves.
    providers: native.cli.Options = .{},

    /// The time at which the run ends by itself: the nearer of the given deadlines, or null.
    pub fn deadlineNs(self: Options) ?u64 {
        if (self.event_log_ns) |ns| {
            if (self.run_for_ns) |other| return @min(ns, other);
            return ns;
        }
        return self.run_for_ns;
    }
};

/// `page` is the browser build built into the executable, which `--netplay` and `--server` serve
/// with the game's files.
pub fn run(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, options: Options, page: native.net.Page) !u8 {
    // Server mode: the relay and the game's files, before SDL and without a game.
    if (options.providers.server) |address| return native.relay.serve(gpa, io, options.providers.assets.?, address, page);

    var ver_buf: [32]u8 = undefined;
    const check = version.checkVersion(&ver_buf);
    std.log.info("SDL {s} linked (pinned {s})", .{ check.linked, check.pinned });

    // The providers: the save directory, the configuration's, and the game directory of the positional argument. They
    // outlive the game and the backend, which only borrow their interfaces.
    var providers: native.cli.Providers = .empty;
    defer providers.deinit();
    providers.open(gpa, io, environ, options.providers, .user) catch |e| {
        std.log.err("cannot open the game's data or saves: {s}", .{native.cli.openErrorText(e)});
        return 1;
    };
    std.log.info("assets: {s}, saves: {s}, config: {s}", .{ @tagName(providers.kind), providers.saves_path, providers.configPath() });

    // Network play: the WebSocket transport outlives the backend that holds it.
    // A client with `--join`; else the native game may host (its menu's NETWORK PLAY), when it
    // has game data (a game without has no game to share).
    const asked = (options.providers.network() catch .none) == .netplay;
    var netplay = asked or (options.providers.hosts() and providers.kind != .none);
    var net_side: native.cli.Netplay = undefined;
    var net_options: sorz.net.netplay.Options = undefined;
    // The data's identity, worked out once: network play's, and the replays'.
    var data_identity: ?sorz.net.protocol.DataId = null;
    if (netplay) net: {
        const id = providers.dataIdentity() catch |e| {
            std.log.err("cannot read the game data for its identity: {s}", .{@errorName(e)});
            if (!asked) {
                netplay = false;
                break :net;
            }
            return 1;
        };
        data_identity = id;
        net_options = options.providers.netplayOptions(id);
        // A host serves its own files to a guest's page; a guest serves nothing.
        net_side.init(gpa, io, page, if (net_options.role == .host) providers.assetSource() else null) catch |e| {
            std.log.err("cannot read the game's files to serve them: {s}", .{@errorName(e)});
            return 1;
        };
        const hex = sorz.net.identity.hex(&id);
        if (net_options.role == .host) {
            std.log.info("network play: NETWORK PLAY hosts at {s}, serving its page and the game's files; data {s}, build {s}", .{ net_options.address, hex[0..16], sorz.version.build });
        } else std.log.info("network play: joining {s}; data {s}, build {s}", .{ net_options.address, hex[0..16], sorz.version.build });
    }
    defer if (netplay) net_side.deinit();

    // The backend is made before the game and released after it.
    defer c.SDL_Quit();
    var backend = try SdlBackend.init(gpa, .{
        .title = "sorz",
        .initial_window_scale = options.scale orelse 3,
        .prefer_vsync = options.vsync orelse true,
    });
    defer backend.deinit();
    backend.force_software_renderer = options.software;

    var out_buf: [64 * 1024]u8 = undefined;
    var out_writer = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_writer.interface;
    defer out.flush() catch {};
    if (options.event_log_ns != null) backend.event_log = out;

    var game = try sorz.Game.initWith(gpa, providers.assetSource(), providers.storages());
    defer game.deinit();
    game.variant = options.providers.variant();
    game.data_identity = data_identity;
    // A replay plays in place of the controls, or is refused, told why.
    if (options.providers.replay) |path| if (!native.cli.openReplay(gpa, io, &game, path)) return 1;
    std.log.info("variant: {s}", .{@tagName(game.variant)});
    if (netplay) {
        backend.transport = net_side.transport.transport();
        try game.startNetplay(net_options);
    }
    // The window's mode from the settings (DESIGN.md 7); `--scale` and `--fullscreen` win for
    // this run, until the player changes the window's settings.
    var window: WindowMode = .init(game.settings.window, options.scale, options.fullscreen);
    backend.setWindowMode(window.mode.scale, window.mode.fullscreen);
    std.log.info("settings: {s}, window scale {d}{s}, settings key {s}", .{
        if (game.notice != .none) "damaged, see above" else if (game.loads_done != 0) "kept" else "the defaults",
        backend.options.initial_window_scale,
        if (window.mode.fullscreen) ", full screen" else "",
        @tagName(game.settings.settings_key),
    });

    var p = backend.asPlatform();
    var pacer: Pacer = .{ .period_ns = std.time.ns_per_s / (options.fps orelse fallback_hz) };
    var deadline_ns: ?u64 = null;
    const deadline_limit = options.deadlineNs();
    var announced_first_frame = false;
    const start_ns = p.nowNs();
    while (true) {
        const frames_before = game.frames_presented;
        const result = game.update(&p) catch |e| {
            std.log.err("game update failed: {s}", .{@errorName(e)});
            try out.flush();
            return 1;
        };
        // A window that never painted looks the same as a window whose frames do not reach the
        // display. The renderer's name and the first frame tell them apart.
        if (!announced_first_frame and game.frames_presented > 0) {
            announced_first_frame = true;
            const size = backend.window_size;
            std.log.info("first frame after {d}ms in a {d}x{d} window, renderer {s}{s}{s}", .{
                (p.nowNs() - start_ns) / std.time.ns_per_ms,
                size.width,
                size.height,
                if (backend.rendererName().len != 0) backend.rendererName() else "unknown",
                if (backend.vsync) ", display-paced" else "",
                if (backend.picture_turned) ", the picture turned a quarter (a bare display taller than wide)" else "",
            });
        }
        if (backend.event_log != null) try out.flush();
        if (result == .finished) break;
        // The date, for the replays' names: the wall clock's, once the platform's clock runs.
        if (game.wall == null and backend.started) game.wall = .{ .unix_s = std.Io.Clock.real.now(io).toSeconds(), .at_ns = p.nowNs() };
        if (window.follow(game.settings.window, game.settingsOpen())) |mode| backend.setWindowMode(mode.scale, mode.fullscreen);
        const now = p.nowNs();
        if (deadline_limit) |limit| {
            // The deadline starts when the platform is up, so a slow start does not use log time.
            if (deadline_ns == null and backend.started) deadline_ns = now + limit;
            if (deadline_ns) |d| if (now >= d) break;
        }
        // The display paces an iteration only if the iteration presented a frame.
        pacer.wait(now, backend.vsync and game.frames_presented != frames_before);
    }

    const audio = p.audioStatus();
    std.log.info("{d} updates, {d} frames presented, {d} events consumed, paced by {s}", .{
        game.update_count,
        game.frames_presented,
        game.events_consumed,
        if (backend.vsync) "the display" else "the fallback clock",
    });
    std.log.info("audio {s}, {d} frames played, {d} still queued", .{ if (audio.running) "open" else "closed", audio.played_frames, audio.queued_frames });
    try out.flush();
    return 0;
}

/// Keeps the fallback rate. A long update does not cause a burst of short frames after it.
pub const Pacer = struct {
    period_ns: u64 = std.time.ns_per_s / fallback_hz,
    next_ns: u64 = 0,

    /// `vsync` tells that the display paced this iteration, which is true only if the iteration
    /// presented a frame. Otherwise the clock paces it, so a loop that draws nothing does not spin.
    pub fn wait(self: *Pacer, now_ns: u64, vsync: bool) void {
        if (vsync) {
            self.next_ns = 0;
            return;
        }
        // Keep the ideal grid, so the next sleep makes up for a sleep that overran. Only an update
        // more than one full period late resynchronises, so no burst of instant frames follows.
        if (self.next_ns == 0 or now_ns > self.next_ns + self.period_ns) self.next_ns = now_ns;
        self.next_ns += self.period_ns;
        if (self.next_ns <= now_ns) return;
        const ms = (self.next_ns - now_ns) / std.time.ns_per_ms;
        if (ms > 0) c.SDL_Delay(@intCast(ms));
    }
};

pub const ArgError = error{ BadArguments, MissingAssets };

/// Parses the command line from an iterator shaped like `std.process.Args.iterate()`, whose first
/// item is the program name.
pub fn parseArgs(iter: anytype) ArgError!Options {
    var args = iter;
    var options: Options = .{};
    _ = args.skip();
    while (args.next()) |arg| {
        if (options.providers.take(arg, &args) catch return error.BadArguments) continue;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            options.help = true;
        } else if (std.mem.eql(u8, arg, "--scale")) {
            const value = args.next() orelse return error.BadArguments;
            const scale = std.fmt.parseInt(u32, value, 10) catch return error.BadArguments;
            if (scale == 0 or scale > SdlBackend.max_window_scale) return error.BadArguments;
            options.scale = scale;
        } else if (std.mem.eql(u8, arg, "--fullscreen")) {
            options.fullscreen = true;
        } else if (std.mem.eql(u8, arg, "--no-vsync")) {
            options.vsync = false;
        } else if (std.mem.eql(u8, arg, "--software")) {
            options.software = true;
        } else if (std.mem.eql(u8, arg, "--event-log")) {
            options.event_log_ns = try seconds(args.next());
        } else if (std.mem.eql(u8, arg, "--run-for")) {
            options.run_for_ns = try seconds(args.next());
        } else if (std.mem.eql(u8, arg, "--fps")) {
            const value = args.next() orelse return error.BadArguments;
            const rate = std.fmt.parseInt(u32, value, 10) catch return error.BadArguments;
            if (rate == 0 or rate > 1000) return error.BadArguments;
            options.fps = rate;
        } else {
            return error.BadArguments;
        }
    }
    if (assets_required and !options.help and options.providers.assets == null) return error.MissingAssets;
    _ = options.providers.network() catch |err| return if (err == error.MissingValue) error.MissingAssets else error.BadArguments;
    return options;
}

fn seconds(value: ?[]const u8) ArgError!u64 {
    const text = value orelse return error.BadArguments;
    const s = std.fmt.parseFloat(f64, text) catch return error.BadArguments;
    if (!(s > 0) or s > 86_400) return error.BadArguments;
    return @intFromFloat(s * std.time.ns_per_s);
}

/// A replacement for the process argument iterator, to test the parser without a process. Its
/// methods are public because the shared option parser (`native.cli`) reads the iterator
/// generically, and Zig sees only public declarations across modules.
const SliceArgs = struct {
    items: []const []const u8,
    index: usize = 0,

    pub fn skip(self: *SliceArgs) bool {
        if (self.index >= self.items.len) return false;
        self.index += 1;
        return true;
    }

    pub fn next(self: *SliceArgs) ?[]const u8 {
        if (self.index >= self.items.len) return null;
        defer self.index += 1;
        return self.items[self.index];
    }
};

/// The window's mode, from the settings, `--scale` and `--fullscreen`: an option wins for the run
/// until the player changes the window's settings on the settings screen, and leaving the screen
/// without saving goes back to the mode it opened with, the options' included.
pub const WindowMode = struct {
    pub const Mode = struct { scale: u32, fullscreen: bool };
    const Window = sorz.settings.Settings.Window;

    /// The settings' window last seen, and the mode applied.
    window: Window,
    mode: Mode,
    /// The window's settings and the mode when the settings screen opened.
    opened: ?struct { window: Window, mode: Mode } = null,

    pub fn init(window: Window, scale_option: ?u32, fullscreen_option: bool) WindowMode {
        return .{ .window = window, .mode = .{ .scale = scale_option orelse window.scale, .fullscreen = fullscreen_option or window.fullscreen } };
    }

    /// After an update, with the settings' window and whether the screen is open: the mode to
    /// apply now, or null when it stays.
    pub fn follow(self: *WindowMode, window: Window, screen_open: bool) ?Mode {
        if (screen_open and self.opened == null) self.opened = .{ .window = self.window, .mode = self.mode };
        var next = self.mode;
        if (!std.meta.eql(window, self.window)) next = .{ .scale = window.scale, .fullscreen = window.fullscreen };
        self.window = window;
        if (!screen_open) {
            // Closed with the window it opened with (left without saving, or not changed): the
            // mode it opened with.
            if (self.opened) |o| if (std.meta.eql(window, o.window)) {
                next = o.mode;
            };
            self.opened = null;
        }
        if (std.meta.eql(next, self.mode)) return null;
        self.mode = next;
        return next;
    }
};

test "the window follows the settings; leaving the screen without saving gives back its mode" {
    const record: WindowMode.Window = .{ .scale = 3, .fullscreen = false };
    // `--fullscreen` wins over the record's window.
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 3, .fullscreen = true }, WindowMode.init(record, null, true).mode);
    // `--scale 2` wins over the record's 3 until the screen changes the window.
    var w: WindowMode = .init(record, 2, false);
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 2, .fullscreen = false }, w.mode);
    try std.testing.expectEqual(@as(?WindowMode.Mode, null), w.follow(record, false));
    try std.testing.expectEqual(@as(?WindowMode.Mode, null), w.follow(record, true));
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 4, .fullscreen = false }, w.follow(.{ .scale = 4, .fullscreen = false }, true).?);
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 3, .fullscreen = true }, w.follow(.{ .scale = 3, .fullscreen = true }, true).?);
    // Without saving: the record's window again, and the option's scale.
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 2, .fullscreen = false }, w.follow(record, false).?);
    // Saved: the new window stays.
    _ = w.follow(record, true);
    try std.testing.expectEqual(WindowMode.Mode{ .scale = 5, .fullscreen = false }, w.follow(.{ .scale = 5, .fullscreen = false }, true).?);
    try std.testing.expectEqual(@as(?WindowMode.Mode, null), w.follow(.{ .scale = 5, .fullscreen = false }, false));
    // Opened and closed without a change: the mode stays.
    try std.testing.expectEqual(@as(?WindowMode.Mode, null), w.follow(.{ .scale = 5, .fullscreen = false }, true));
    try std.testing.expectEqual(@as(?WindowMode.Mode, null), w.follow(.{ .scale = 5, .fullscreen = false }, false));
}

test "the host options are parsed, bounded and defaulted" {
    const defaults = try parseArgs(SliceArgs{ .items = &.{"sorz"} });
    try std.testing.expectEqual(@as(?u32, null), defaults.scale);
    try std.testing.expectEqual(@as(?bool, null), defaults.vsync);
    try std.testing.expectEqual(@as(?u64, null), defaults.deadlineNs());

    const all = try parseArgs(SliceArgs{ .items = &.{ "sorz", "--scale", "2", "--fullscreen", "--no-vsync", "--software", "--event-log", "1.5", "--run-for", "1", "game", "--saves", "saves" } });
    try std.testing.expectEqual(@as(?u32, 2), all.scale);
    try std.testing.expect(all.fullscreen and !defaults.fullscreen);
    try std.testing.expectEqual(@as(?bool, false), all.vsync);
    try std.testing.expect(all.software);
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), all.deadlineNs());
    try std.testing.expectEqualStrings("game", all.providers.assets.?);
    try std.testing.expectEqualStrings("saves", all.providers.saves.?);
    const hosting = try parseArgs(SliceArgs{ .items = &.{ "sorz", "game", "--netplay", "0.0.0.0:7000", "--delay", "4" } });
    try std.testing.expectEqualStrings("0.0.0.0:7000", hosting.providers.netplay.?);
    try std.testing.expectEqual(@as(?u8, 4), hosting.providers.delay);
    const joining = try parseArgs(SliceArgs{ .items = &.{ "sorz", "--join", "ws://10.0.0.2:7000" } });
    try std.testing.expectEqualStrings("ws://10.0.0.2:7000", joining.providers.join.?);
    const replaying = try parseArgs(SliceArgs{ .items = &.{ "sorz", "game", "--replay", "replay-0001.sorzreplay" } });
    try std.testing.expectEqualStrings("replay-0001.sorzreplay", replaying.providers.replay.?);
    // Server mode serves the game's data to its pages.
    try std.testing.expectError(error.MissingAssets, parseArgs(SliceArgs{ .items = &.{ "sorz", "--server", "7000" } }));

    for ([_][]const []const u8{
        &.{ "sorz", "--scale", "0" },
        &.{ "sorz", "--scale", "99999" },
        &.{ "sorz", "--event-log", "-1" },
        &.{ "sorz", "--fps", "0" },
        &.{ "sorz", "--frobnicate" },
        &.{ "sorz", "first", "second" },
        &.{ "sorz", "game", "--netplay", "nowhere:x" },
        &.{ "sorz", "game", "--server", "7000", "--saves", "s" },
        &.{ "sorz", "game", "--join", "ws://h:1", "--delay", "3" },
        &.{ "sorz", "game", "--original", "--netplay", "7000" },
        &.{ "sorz", "game", "--replay", "r", "--join", "ws://h:1" },
    }) |args| try std.testing.expectError(error.BadArguments, parseArgs(SliceArgs{ .items = args }));
}

test "the fallback pacer holds its period without accumulating debt" {
    var pacer: Pacer = .{};
    pacer.wait(0, true);
    try std.testing.expectEqual(@as(u64, 0), pacer.next_ns);
    pacer.wait(0, false);
    try std.testing.expectEqual(pacer.period_ns, pacer.next_ns);
    pacer.wait(pacer.period_ns, false);
    try std.testing.expectEqual(@as(u64, 2 * (std.time.ns_per_s / fallback_hz)), pacer.next_ns);
    pacer.wait(10 * std.time.ns_per_s, false);
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_s) + pacer.period_ns, pacer.next_ns);
}
