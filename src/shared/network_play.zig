//! Network play as each machine's game runs it (DESIGN.md 9): each machine its own front end, the
//! players meeting in one game, others watching it. One owner, `NetPlay` (the game's `net`),
//! holds this machine's part as two state machines, the host's and the client's; the game asks it
//! what follows from them (the menu's next step, whether the game holds, whether its sound is
//! silent), and network play's driver (net/) carries the sessions.
//!
//! **The host's player** (`HostPlayer`), its server open or closed beside it (`net.Netplay.open`):
//!
//! | state      | what it is                                           | leaves for                     |
//! |------------|------------------------------------------------------|--------------------------------|
//! | `front`    | its front end (the menu, the title...)               | `lobby` (NETWORK PLAY), `game` |
//! | `lobby`    | the network options over its menu, or pending there: | `front` (EXIT), `starting`     |
//! |            | the menu opens them as it comes                      | (START GAME)                   |
//! | `starting` | START GAME chosen: the menu goes on to the select    | `game` (the select comes)      |
//! | `game`     | in a game: alone, with its local players, or with a  | `front` (the game's end),      |
//! |            | client in a session                                  | `left`, `lobby` (Escape)       |
//! | `left`     | it left a round its client plays: the game runs on   | `game` (RETURN TO GAME),       |
//! |            | under its lobby (not held, silent), player 1 out     | `watching` (EXIT), `lobby`     |
//! | `watching` | the same, the lobby closed: its player watches       | `left` (Escape), `lobby`       |
//!
//! Escape in `game`: in a round its client plays, player 1 leaves at a tick both machines share
//! (`protocol.Event`), and `left`; else the session ends (the client told, its connection kept)
//! and the host's menu comes back, its lobby while the server runs. The game `left` or `watching`
//! ends (its rounds over, or no client left in it): its observers are let go, and the menu comes
//! back under the lobby. STOP SERVER (in the lobby) lets every client go; the lobby stays.
//!
//! **A client's player** (`ClientPlayer`):
//!
//! | state         | what it is                                        | leaves for                   |
//! |---------------|---------------------------------------------------|------------------------------|
//! | `menu`        | its front end                                     | `own_select` (JOIN),         |
//! |               |                                                   | `watch_asked` (OBSERVE)      |
//! | `own_select`  | its own select (its cursor player 2's), choosing  | `asking`, `menu` (Escape)    |
//! |               | or chosen, waiting for the host's offer           |                              |
//! | `asking`      | it asked to join what the host offered            | `playing` (the game comes),  |
//! |               |                                                   | `own_select` (a new status)  |
//! | `watch_asked` | it asked to watch                                 | `observing`, `menu`          |
//! | `observing`   | it watches the host's game                        | `menu` (START, Escape, the   |
//! |               |                                                   | watch ended), `after_game`   |
//! | `playing`     | it plays the host's game, player 2                | `after_game` (its end),      |
//! |               |                                                   | `own_select` (the host left  |
//! |               |                                                   | the select), `menu`          |
//! | `after_game`  | its game ended: it plays on to its own front end  | `menu`                       |
//!
//! Its own set-up is kept while its game is the host's (`own_setup`), and comes back (with its
//! own variant) as the client leaves that game: `backToMenu`, `toOwnSelect`, `after_game`'s
//! menu. THE HOST STOPPED sends it to its menu from anywhere.
//!
//! **Joining from NETWORK PLAY** (`Switch`): a native game whose server is not running joins a
//! host at the lobby's ADDRESS. Its own network play is kept (`Home`: the host's options, its
//! variant, its players), and it becomes a client of that host, with the network variant's menu
//! and DISCONNECT on it. It becomes its own again (its menu, told why) on DISCONNECT or Escape at
//! that menu, when the host refuses it, stops its server or quits, and when no host is reached
//! for `reach_ns` outside a game. The change is made at the next update's network step, never
//! inside the driver's calls.
//!
//! **The games on the network** (`heard`, `lists`, `announce`): while its session is open, a
//! native host sends a beacon once a second (net/beacon.zig); while JOIN A GAME shows, this
//! machine hears them and lists the games, a game not heard for `forget_ns` gone.
//!
//! **The offer**: what the host's game takes (`statusOf`, the status its clients hear, and
//! `takes`, the join it takes, from one reading): a place free among the network options'
//! PLAYERS (2 to 4: DESIGN.md 10.7, E4), the first (player 2, then 3, then 4) that no client
//! plays or is about to: at its select once it shows; in play, a place whose fighter is not in
//! the round, when JOIN IN PROGRESS allows; nothing between rounds, in a local game of two or
//! more, nor outside a game. A client asks only what the offer allows; the host takes it if its
//! game still offers it (in a session under way, at a tick every machine shares:
//! `net.Netplay.scheduleJoin`), else answers with its status, and the client decides again. The
//! CPU's player 2 (PLAN item 30) is a place: a client that joins takes it from the CPU (at the
//! select, where player 1 has not yet chosen for the CPU, or in the round, as a join drops in),
//! and the CPU takes it back as the client leaves.
const std = @import("std");
const platform = @import("platform.zig");
const net = @import("net/root.zig");
const overlay = @import("overlay.zig");
const setup_mod = @import("setup.zig");
const scene = @import("scene.zig");
const settings_mod = @import("settings/root.zig");
const game_mod = @import("game.zig");
const variant_mod = @import("variant.zig");

const protocol = net.protocol;
const Game = game_mod.Game;
const State = game_mod.State;
const Setup = setup_mod.Setup;
const Character = setup_mod.Character;
const Message = overlay.Message;
const NetOptions = settings_mod.net_screens.NetOptions;

pub const HostPlayer = enum { front, lobby, starting, game, left, watching };
pub const ClientPlayer = enum { menu, own_select, asking, watch_asked, observing, playing, after_game };

/// The host's session options: its lobby's.
pub const Options = NetOptions.Choice;

/// How long a game that joined from NETWORK PLAY waits for its host, outside a game, before it
/// is its own again (CANNOT REACH THE HOST).
pub const reach_ns: u64 = 5 * std.time.ns_per_s;
/// A host's beacons are sent this often, and a game not heard for `forget_ns` leaves the list.
pub const announce_ns: u64 = std.time.ns_per_s;
pub const forget_ns: u64 = 3 * std.time.ns_per_s;
/// The games heard that the list keeps, its first `NetOptions.max_found` shown.
const max_heard = 8;

/// A game heard: its sender's address, its beacon, when it was last heard.
const Heard = struct { ip: [4]u8, beacon: net.beacon.Beacon, at_ns: u64 };

/// A game's own network play while it is another host's client (`Game.home`): the host's
/// options as they were, its variant and whether its machine had one player.
pub const Home = struct {
    address: [64]u8 = undefined,
    address_len: u8 = 0,
    build: protocol.Build,
    data: protocol.DataId,
    delay: ?u8,
    log: bool,
    variant: variant_mod.Variant,
    one_player: bool,

    fn options(self: *const Home) net.netplay.Options {
        return .{ .role = .host, .address = self.address[0..self.address_len], .build = self.build, .data = self.data, .delay = self.delay, .log = self.log };
    }
};

/// A change of this machine's part, due at the next network step (`update`): joining a host at
/// an address, or back to its own game, with the notice that says why.
pub const Switch = union(enum) { join: NetOptions.JoinAddress, home: ?Message };

pub const NetPlay = struct {
    host: HostPlayer = .front,
    client: ClientPlayer = .menu,
    options: Options = .{},
    /// The host's game is a local game of two or more (its 2, 3 or 4 PLAYERS): it offers no
    /// place.
    local_two: bool = false,
    /// The host's client took player 2 from the CPU: the CPU takes it back as the client leaves.
    cpu_seat: bool = false,
    /// A client's own set-up while its game is the host's.
    own_setup: ?Setup = null,
    /// A client's count of a player's dropped connection (the seconds left, as the host said),
    /// and that player.
    away_seconds: u8 = 0,
    away_player: @import("input.zig").Player = 1,
    /// START held at the last update (an observer leaves with a new press).
    start_held: bool = false,
    /// The host's settings changed the rules of the game its client plays: they change at a tick
    /// both machines share, once the session takes the change (`protocol.Event`).
    pending_rules: ?setup_mod.Rules = null,
    /// The host's game changed otherwise than by its pads with no client in it (its settings'
    /// rules): its observers get it again at the next update.
    resync_due: bool = false,
    /// A game that joined from NETWORK PLAY: since when its host has not been reached.
    unreached_since: ?u64 = null,
    /// The games heard on the network, in the order they came; whether the platform hears; the
    /// host's next beacon.
    heard: [max_heard]Heard = undefined,
    heard_count: u8 = 0,
    hearing: bool = false,
    hear_refused: bool = false,
    announce_at: u64 = 0,

    /// Whether the lobby is over a game the host's player left: the game runs on under it (it
    /// does not hold), silent, its pad playing nothing.
    pub fn lobbyOverGame(self: *const NetPlay) bool {
        return self.host == .left;
    }
};

// --- once per update -------------------------------------------------------------------------

/// Once per update, after the events and the driver's update: what the sessions said, then the
/// host's or the client's step, the waits and their messages.
pub fn update(g: *Game, p: *platform.Platform) void {
    if (g.net_switch) |s| {
        g.net_switch = null;
        switch (s) {
            .join => |a| joinHost(g, p, a),
            .home => |m| goHome(g, p, m),
        }
    }
    const np = g.netplay orelse return;
    const start_now = g.controls.pads().pad1.start;
    const start_new = start_now and !g.net.start_held;
    g.net.start_held = start_now;
    var stopped = false;
    for (np.pending()) |n| switch (np.role) {
        .host => hostNote(g, p, np, n),
        .guest => stopped = clientNote(g, p, np, n) or stopped,
    };
    np.clearNotes();
    switch (np.role) {
        .host => {
            host(g, p, np);
            announce(g, p, np);
        },
        .guest => {
            // THE HOST STOPPED: back to the menu from wherever the client was.
            if (stopped) {
                if (g.net.client != .menu) backToMenu(g, p);
                g.notify(.host_stopped);
            }
            client(g, p, np, start_new);
            if (g.home != null) unreached(g, p, np);
        },
    }
    waits(g, p, np);
}

fn hostNote(g: *Game, p: *platform.Platform, np: *net.Netplay, n: net.netplay.Note) void {
    switch (n) {
        .started => |st| if (!st.resumed) g.notify(null),
        // A client left the game (quit, Escape, or not back in time) while the host's player was
        // in it, or out of it for its clients: its player dies and is out, or goes back to the
        // CPU it was taken from (at the tick its pads ran out: a change the others made with the
        // host's game, `made`, while they play on; else now); the observers get the game again.
        // (The host's own leaving ends the session too: nothing to say.)
        .member_ended => |x| if (x.why != .game_over and (g.net.host == .game or g.net.host == .left or g.net.host == .watching) and g.state.inGame()) {
            const cpu = g.net.cpu_seat and np.cpu_place == x.player;
            if (!x.made) {
                if (g.scene_assets) |*a| if (cpu) g.state.toCpu(x.player, a) else g.state.dropOut(x.player, a);
                g.stateChanged();
                var buf: [Game.join_max]u8 = undefined;
                np.resync(p, g.joinForm(&buf));
            }
            if (cpu) {
                g.net.cpu_seat = false;
                np.cpu_place = null;
            }
            g.notify(Message.left(x.player));
        },
        else => {},
    }
}

/// A note for the client; true for the host's farewell as it stops its server.
fn clientNote(g: *Game, p: *platform.Platform, np: *net.Netplay, n: net.netplay.Note) bool {
    switch (n) {
        .started => |st| if (!st.resumed) g.notify(null),
        // The host's game, to play: taken only when this client asked for it (a late answer to
        // an ask withdrawn is left at once).
        .joined => if (g.net.client == .own_select or g.net.client == .asking) {
            loadGame(g, p, np, .playing);
        } else np.leaveGame(p),
        .observing => if (g.net.client == .watch_asked or g.net.client == .observing) {
            loadGame(g, p, np, .observing);
        } else np.stopObserve(p),
        .ended => |why| if (g.net.client == .playing) switch (why) {
            // Each plays on to its own front end: the client's variant again, its set-up once
            // its menu comes.
            .game_over => {
                g.state.start = g.start();
                g.stateChanged();
                g.net.client = .after_game;
            },
            // The host's player left the select they shared: the client keeps it, its own again;
            // else (the host left, or was not back in time) its menu.
            .left, .lost => {
                if (why == .lost or !toOwnSelect(g)) backToMenu(g, p);
                g.notify(.player_1_left);
            },
        },
        .watch_ended => if (g.net.client == .observing) {
            backToMenu(g, p);
            g.notify(.player_1_left);
        },
        // A new status answers an ask: the client decides again.
        .status => if (g.net.client == .asking) {
            g.net.client = .own_select;
        },
        .refused => |r| if (g.home != null and !np.inSession()) {
            g.net_switch = .{ .home = refusalNotice(r) orelse .host_stopped };
        } else if (refusalNotice(r)) |m| g.notify(m),
        .left => |r| {
            if (g.home != null and (r == .stopped or r == .quit)) g.net_switch = .{ .home = if (r == .stopped) .host_stopped else .host_left };
            return r == .stopped;
        },
        .away => |a| {
            // The end of one player's count, or another's.
            if (a.seconds != 0 or a.player == g.net.away_player) g.net.away_seconds = a.seconds;
            if (a.seconds != 0) g.net.away_player = @intCast(a.player);
        },
        else => {},
    }
    return false;
}

// --- the host ----------------------------------------------------------------------------------

/// The host's step: its player's state as the scenes move it, its status, the join and the
/// watches asked of it.
fn host(g: *Game, p: *platform.Platform, np: *net.Netplay) void {
    const assets = if (g.scene_assets) |*a| a else return;
    switch (g.net.host) {
        .front, .starting => if (g.state.inGame()) {
            // START GAME's game, or a local one from the menu (with two players or more: no
            // place, but the CPU's).
            g.net.local_two = g.net.host == .front and g.state.setup.players != .one and !g.state.setup.cpu[1];
            g.net.host = .game;
        },
        .game => if (!g.state.inGame()) {
            g.net.host = .front;
            g.net.local_two = false;
            g.net.cpu_seat = false;
        },
        // The game the host's player left is over (its rounds, or no client left in it): the
        // observers let go, the menu under the lobby.
        .left, .watching => if (!(np.inSession() and g.state.inRounds())) {
            np.endWatches(p);
            backToMenu(g, p);
            g.net.host = .lobby;
            if (lobbyOf(g)) |x| x.in_game = false;
        },
        .lobby => {},
    }
    if (g.net.resync_due) {
        g.net.resync_due = false;
        var buf: [Game.join_max]u8 = undefined;
        np.resync(p, g.joinForm(&buf));
    }
    // The rules its settings changed, in the game its client plays.
    if (g.net.pending_rules) |rules| {
        if (!np.inSession()) {
            g.net.pending_rules = null;
        } else if (np.schedule(p, .{ .tick = 0, .what = .rules, .lives = rules.lives, .continues = rules.continues, .friendly_hit = rules.friendly_hit })) {
            g.net.pending_rules = null;
        }
    }
    const offer = offerOf(g, np);
    np.setStatus(p, statusOf(&g.state, offer));
    if (np.joinAsked()) |ask_| {
        const character: ?Character = if (ask_.character == protocol.no_character) null else @fromBackingInt(@as(u8, ask_.character));
        const cursor: ?Character = if (ask_.cursor == protocol.no_character) null else @fromBackingInt(@as(u8, ask_.cursor));
        const place = statusOf(&g.state, offer).next_place;
        const name = ask_.peer.session.peer_name;
        if (g.net.host == .game and place != 0 and takes(&g.state, offer, np.join_in_progress, character)) {
            const k: @import("input.zig").Player = @intCast(place);
            const cpu = g.state.setup.cpu[k];
            if (!np.inSession()) {
                // A new session: the client's game starts from this state, the host's next tick
                // the session's first.
                g.net.cpu_seat = cpu;
                np.cpu_place = if (cpu) k else null;
                g.state.join(k, character, cursor, assets);
                g.state.setup.names[0] = hostName(g);
                g.state.setup.names[k] = name;
                g.stateChanged();
                var buf: [Game.join_max]u8 = undefined;
                const form = g.joinForm(&buf);
                np.begin(p, ask_.peer, k, form);
                np.resync(p, form);
                g.redraw = true;
            } else if (np.scheduleJoin(p, ask_.peer, k, ask_.character, ask_.cursor, name)) {
                // In the session under way: every machine makes the join at one tick to come
                // (`applyEvent`).
                if (cpu) {
                    g.net.cpu_seat = true;
                    np.cpu_place = k;
                }
            } else np.declineJoin(p, ask_.peer);
        } else np.declineJoin(p, ask_.peer);
    }
    if (np.observeAsked()) |peer| {
        const watchable = g.net.options.observers and g.state.inGame() and (g.net.host == .game or g.net.host == .left or g.net.host == .watching);
        if (watchable) {
            var buf: [Game.join_max]u8 = undefined;
            np.beginObserve(p, peer, g.joinForm(&buf));
        } else np.declineObserve(p, peer);
    }
}

/// What the host's session offers beside its game: whether its game is a local one of two or
/// more (no place), its places (the network options' PLAYERS), the places its clients play or
/// are about to (a bit each), and whether two players may play one character.
pub const Offer = struct { local_two: bool = false, places: u8 = 2, taken: u8 = 0, same_character: bool = false };

fn offerOf(g: *const Game, np: *const net.Netplay) Offer {
    var o: Offer = .{ .local_two = g.net.local_two, .places = g.net.options.places, .same_character = np.same_character };
    for (1..net.netplay.max_players) |k| if (np.placeTaken(k)) {
        o.taken |= @as(u8, 1) << @intCast(k);
    };
    return o;
}

/// Three letters from A to Z, from `seed`.
fn randomName(seed: u64) [3]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var n: [3]u8 = undefined;
    for (&n) |*ch| ch.* = 'A' + r.uintLessThan(u8, 26);
    return n;
}

/// The host's player's name in its game: its settings' name, when given.
fn hostName(g: *const Game) ?[3]u8 {
    return if (g.settings.named()) g.settings.name else null;
}

/// What the host's game offers, as its clients hear it: its front end (`none`, a place free for
/// a client to wait at its own select), its select (a place free once it shows, while a player's
/// place is free at it), or play with player 1's character, a place free while a player's place
/// has no fighter in the round or is the CPU's (and no join is under way there); with the place a
/// join takes (`next_place`, the first free) and the characters the round's players play.
/// Between rounds, in a local game of two or more, or a select not shown yet: no place now; a
/// game to watch all the same. (Netplay adds the session's flags: open, JOIN IN PROGRESS.)
pub fn statusOf(s: *const State, o: Offer) protocol.Status {
    if (!s.inGame()) return .{ .place = true, .next_place = firstFree(o, null) orelse 1 };
    if (s.scenes.next == null) switch (s.scenes.base) {
        .select => |*sel| if (sel.phase != .wait and sel.phase != .fade_out and sel.phase != .leaving) {
            const k = if (o.local_two or !sel.joinableUpTo(o.places) or !sel.settled()) null else firstFree(o, sel);
            return .{ .game = .select, .place = k != null, .next_place = k orelse 0 };
        },
        else => {},
    };
    const c = s.setup.characters[0] orelse return .{};
    var st: protocol.Status = .{ .game = .play, .character = @backingInt(c) };
    switch (s.scenes.base) {
        .round => |*r| {
            const w = &r.play.world;
            const open = !o.local_two and s.scenes.next == null and r.takesJoins() and r.join_as == null;
            if (open) for (1..o.places) |k| {
                const free = o.taken & @as(u8, 1) << @intCast(k) == 0 and (w.players[k].entity == null or s.setup.cpu[k]);
                if (free) {
                    st.place = true;
                    st.next_place = @intCast(k);
                    break;
                }
            };
            for (w.players, s.setup.characters, 0..) |pl, ch, k| if (pl.entity != null and k != st.next_place) if (ch) |x| {
                st.taken |= @as(u8, 1) << @intCast(@backingInt(x));
            };
        },
        else => {},
    }
    return st;
}

/// The first player's place free (1 to 3) among `o`'s places: no client's, nor at the select
/// `sel`, if there is one.
fn firstFree(o: Offer, sel: ?*const @import("screens/select.zig").Select) ?u8 {
    for (1..o.places) |k| {
        if (o.taken & @as(u8, 1) << @intCast(k) != 0) continue;
        if (sel) |x| if (x.has(k)) continue;
        return @intCast(k);
    }
    return null;
}

/// Whether the host's game takes a join now, as `character` (null: none chosen): its offer, the
/// same reading as `statusOf`'s; in play, not as a character its round's players play unless
/// two may play one (two clients may have asked for it at once).
fn takes(s: *const State, o: Offer, join_in_progress: bool, character: ?Character) bool {
    const st = statusOf(s, o);
    return switch (st.game) {
        .none => false,
        .select => st.place,
        .play => st.place and join_in_progress and if (character) |c| o.same_character or st.taken & @as(u8, 1) << @intCast(@backingInt(c)) == 0 else false,
    };
}

/// The host's lobby: over its menu (fading in), or over the game its player left for its client
/// (`over_game`: at once, the game running on under it).
pub fn openLobby(g: *Game, p: *platform.Platform, over_game: bool) void {
    const np = g.netplay orelse return;
    // A game without a name gets one, three random letters (the clock's, not the game's), kept:
    // other machines' lists show it.
    if (!g.settings.named()) {
        g.settings.name = randomName(p.nowNs());
        g.writeSettings(&g.settings);
        np.rename(p, g.settings.name);
    }
    const o = g.net.options;
    const options: NetOptions = .{
        .places = o.places,
        .observers = o.observers,
        .same_character = o.same_character,
        .join_in_progress = o.join_in_progress,
        .port = np.port(),
        .port_fixed = np.portFixed(),
        .joins = np.port() != null,
        .name = g.settings.name,
        .serving = np.open,
        .address = if (np.open) p.netAddress() orelse .{} else .{},
        .in_game = over_game,
        .players = g.controls.players(),
    };
    g.openModal(.{ .net_options = options.open() }, if (over_game) null else p.nowNs());
    lists(g, p);
}

fn lobbyOf(g: *Game) ?*NetOptions {
    const o = g.overlays.find(.net_options) orelse return null;
    return &o.net_options;
}

/// The host's server opens (START SERVER, START GAME): it listens (at the lobby's port, the first
/// time), with the lobby's options.
fn openServer(g: *Game, p: *platform.Platform, x: *const NetOptions) void {
    const np = g.netplay orelse return;
    g.net.options = x.choice();
    if (x.port) |port| np.setPort(port) catch {};
    np.openSession(p, g.net.options.observers, g.net.options.same_character, g.net.options.join_in_progress) catch |err| {
        std.log.err("network play cannot listen at {s}: {s}", .{ np.address, @errorName(err) });
        g.notify(.cannot_host);
    };
}

/// What the lobby's line did (`result`): the server started or stopped (the lobby stays); START
/// GAME, RETURN TO GAME, EXIT. Returns whether the lobby closes.
pub fn lobbyAction(g: *Game, p: *platform.Platform, x: *NetOptions, result: settings_mod.net_screens.Result) bool {
    const np = g.netplay orelse return true;
    switch (result) {
        .stay => return false,
        .acted => {
            switch (x.action) {
                .start_server => openServer(g, p, x),
                // NAME kept: the settings', the one the session and the beacon give.
                .rename => {
                    g.settings.name = x.name;
                    g.writeSettings(&g.settings);
                    np.rename(p, x.name);
                },
                else => {
                    np.stopSession(p);
                    // The game its player left goes with its client: the menu under the lobby.
                    if (g.net.host == .left or g.net.host == .watching) {
                        backToMenu(g, p);
                        g.net.host = .lobby;
                        x.in_game = false;
                    }
                },
            }
            x.served(np.open, np.portFixed(), p.netAddress());
            lists(g, p);
            return false;
        },
        .done => switch (x.action) {
            // This machine joins the host of the game chosen, at the next network step.
            .join => {
                g.net_switch = .{ .join = x.joining orelse return false };
                g.net.host = .front;
                return true;
            },
            // Player 1 drops back in at a tick both machines share.
            .return_to_game => {
                const c = g.state.setup.characters[0] orelse return false;
                if (!np.schedule(p, .{ .tick = 0, .what = .back, .character = @backingInt(c) })) return false;
                g.net.host = .game;
                return true;
            },
            else => {
                openServer(g, p, x);
                g.net.host = .starting;
                return true;
            },
        },
        // EXIT: over the game its player left, the game shown (watching); else the menu.
        .cancel => {
            g.net.host = if (g.net.host == .left) .watching else .front;
            return true;
        },
    }
}

/// The host's lists of who is connected: the lobby's (its values applied to the session while
/// the server runs; whether player 1 can come back), and the one at the bottom left of its front
/// end, outside the lobby.
pub fn lists(g: *Game, p: *platform.Platform) void {
    const np = g.netplay orelse return;
    if (np.role != .host) return;
    const lobby = lobbyOf(g);
    // Not with its own session open: it would hear itself (its lobby fading out after START
    // GAME still shows JOIN A GAME).
    hear(g, p, if (lobby) |x| x.joins and !x.serving and !x.in_game and !np.open else false);
    if (lobby) |x| {
        if (g.net.hearing) {
            forget(g, p.nowNs());
            var found: [NetOptions.max_found]NetOptions.Found = undefined;
            const n = @min(g.net.heard_count, found.len);
            for (g.net.heard[0..n], found[0..n]) |*h, *f| f.* = foundOf(h, np);
            const same = x.found_count == n and for (x.found[0..n], found[0..n]) |a, b| {
                if (!std.meta.eql(a, b)) break false;
            } else true;
            if (!same) {
                x.setFound(found[0..n]);
                g.overlay_dirty = true;
            }
        }
        if (!std.meta.eql(x.choice(), g.net.options)) {
            g.net.options = x.choice();
            if (np.open) np.setOptions(p, g.net.options.observers, g.net.options.same_character, g.net.options.join_in_progress);
        }
        const can_return = g.net.host == .left and x.join_in_progress and !np.eventDue() and np.inSession() and switch (g.state.scenes.base) {
            .round => |*r| g.state.scenes.next == null and r.play.world.players[0].entity == null,
            else => false,
        };
        if (can_return != x.can_return) {
            x.can_return = can_return;
            g.overlay_dirty = true;
        }
        var entries: [NetOptions.max_clients]net.netplay.Entry = undefined;
        const now = if (np.open) np.roster(&entries) else entries[0..0];
        var same = x.client_count == now.len;
        if (same) for (x.clients[0..now.len], now) |a, b| {
            same = same and std.meta.eql(a, b);
        };
        if (!same) {
            @memcpy(x.clients[0..now.len], now);
            x.client_count = @intCast(now.len);
            g.overlay_dirty = true;
        }
    }
    const show = np.open and !g.state.inRounds() and !g.modalOpen();
    if (!show) {
        if (g.overlays.find(.roster) != null) {
            g.overlays.remove(.roster);
            g.overlay_dirty = true;
        }
        return;
    }
    var r: overlay.Roster = .{};
    r.len = @intCast(np.roster(&r.entries).len);
    if (g.overlays.find(.roster)) |o| if (o.roster.eql(r)) return;
    g.overlays.push(.{ .roster = r });
    g.overlay_dirty = true;
}

/// Network play's stats over the picture (DESIGN.md 9): with the settings' STATS on, in
/// a session's rounds from its first second, while no screen of this machine's is open; drawn
/// again when they change.
pub fn stats(g: *Game) void {
    const np = g.netplay orelse return;
    const shown = g.settings.stats and g.state.inRounds() and !g.settingsOpen() and !g.modalOpen();
    const now = (if (shown) np.stats() else null) orelse {
        if (g.overlays.find(.net_stats) != null) {
            g.overlays.remove(.net_stats);
            g.overlay_dirty = true;
        }
        return;
    };
    // The other clients' names are the game's (their sessions are the host's).
    var with_names = now;
    for (with_names.machines[1..], g.state.setup.names[1..]) |*m, name| if (m.in) if (name) |x| {
        m.name = x;
    };
    const shown_now: @FieldType(overlay.Overlay, "net_stats") = .{ .stats = with_names, .raised = g.overlays.find(.frame_stats) != null };
    if (g.overlays.find(.net_stats)) |o| if (std.meta.eql(o.net_stats, shown_now)) return;
    g.overlays.push(.{ .net_stats = shown_now });
    g.overlay_dirty = true;
}

// --- the client --------------------------------------------------------------------------------

/// The client's step: its own select's asks; a watch left with START or ended with its game; its
/// menu after a game; where its player is, said to the host.
fn client(g: *Game, p: *platform.Platform, np: *net.Netplay, start_new: bool) void {
    switch (g.net.client) {
        .menu => if (atOwnSelect(&g.state)) {
            g.net.client = .own_select;
        },
        .own_select => {
            // Its choice taken meanwhile by another client's join: its player chooses again.
            if (choice(&g.state)) |c| if (taken(g) & @as(u8, 1) << @intCast(@backingInt(c)) != 0) switch (g.state.scenes.base) {
                .select => |*sel| if (sel.unchoose(&g.state.setup)) {
                    g.redraw = true;
                },
                else => {},
            };
            ask(g, p, np);
        },
        .asking => {},
        .watch_asked => if (!np.observeWanted() and !np.observing()) {
            g.net.client = .menu;
        },
        .observing => if (start_new) {
            np.stopObserve(p);
            backToMenu(g, p);
        } else if (!g.state.inGame()) {
            np.stopObserve(p);
            g.state.start = g.start();
            g.stateChanged();
            g.net.client = .after_game;
        },
        .playing => {},
        .after_game => if (std.meta.activeTag(g.state.scenes.base) == .menu) {
            if (g.net.own_setup) |own| {
                g.state.setup = own;
                g.state.setup.progress = .{};
                g.stateChanged();
                g.net.own_setup = null;
            }
            g.net.client = .menu;
        },
    }
    np.sayWhere(p, whereOf(g));
}

/// The client at its own select asks what the host offers: at its select, at once (its
/// character, if chosen); in play, once chosen (not player 1's character unless both may choose
/// one).
fn ask(g: *Game, p: *platform.Platform, np: *net.Netplay) void {
    if (np.phase() != .lobby) return;
    const st = np.hostStatus();
    if (!st.open or !st.place) return;
    const chosen = choice(&g.state);
    switch (st.game) {
        .select => np.askJoin(p, if (chosen) |c| @backingInt(c) else protocol.no_character),
        .play => {
            const c = chosen orelse return;
            if (!st.join_in_progress or taken(g) & @as(u8, 1) << @intCast(@backingInt(c)) != 0) return;
            np.askJoin(p, @backingInt(c));
        },
        .none => return,
    }
    g.net.client = .asking;
}

/// Where the client's player is in its own game, for the host's lists and its join: its select
/// (its cursor there), or its menu.
fn whereOf(g: *const Game) protocol.Where {
    if (g.net.client != .own_select and g.net.client != .asking) return .{};
    return switch (g.state.scenes.base) {
        .select => |*sel| .{ .at = .select, .cursor = @backingInt(sel.cursors[0].place) },
        else => .{ .at = .select },
    };
}

/// Whether the client's game is at its own select (its JOIN led it there: a network client's
/// select has one player).
fn atOwnSelect(s: *const State) bool {
    const k = if (s.scenes.next) |n| n.kind else std.meta.activeTag(s.scenes.base);
    if (k != .select) return false;
    return switch (s.scenes.base) {
        .select => |*sel| sel.players == .one,
        else => true,
    };
}

/// The character the client's player chose at its own select.
fn choice(s: *const State) ?Character {
    return switch (s.scenes.base) {
        .select => |*sel| sel.chosenAlone(),
        else => null,
    };
}

/// The characters the client's player cannot choose to join (a bit each): those the host's
/// game's players play in its round, player 1's among them, unless the host allows the same
/// character.
pub fn taken(g: *const Game) u8 {
    const np = g.netplay orelse return 0;
    if (np.role != .guest or np.inSession()) return 0;
    const st = np.hostStatus();
    if (st.game != .play or st.character >= protocol.characters or st.same_character) return 0;
    return st.taken | @as(u8, 1) << @intCast(st.character);
}

/// The client has the host's game, to play it or to watch it: it loads it (its own set-up kept),
/// and runs it from now on; a game that does not load is left.
fn loadGame(g: *Game, p: *platform.Platform, np: *net.Netplay, as: ClientPlayer) void {
    if (g.net.own_setup == null) g.net.own_setup = g.state.setup;
    g.takeGame(p, np.gameForm()) catch |err| {
        std.log.err("the host's game does not load ({s}): another version of sorz; this client leaves it", .{@errorName(err)});
        np.leaveGame(p);
        backToMenu(g, p);
        g.notify(.other_version);
        return;
    };
    g.net.client = as;
}

/// The client's game at the select it shared with the host's player, who left it: the select
/// its own again (its cursor as it was, player 2's), with its own set-up and variant. False when
/// it is not at that select.
fn toOwnSelect(g: *Game) bool {
    if (g.state.scenes.next != null) return false;
    const sel = switch (g.state.scenes.base) {
        .select => |*s| s,
        else => return false,
    };
    const a = if (g.scene_assets) |*x| &x.select else return false;
    const np = g.netplay orelse return false;
    if (!sel.keepOnly(np.localPlayer(), a)) return false;
    var own = g.net.own_setup orelse g.state.setup;
    own.progress = .{};
    own.players = .one;
    own.characters = @splat(null);
    if (sel.cursors[0].chosen) own.characters[0] = sel.cursors[0].place;
    own.same_character = null;
    g.state.setup = own;
    g.state.start = g.start();
    g.stateChanged();
    g.net.own_setup = null;
    g.net.client = .own_select;
    g.redraw = true;
    return true;
}

// --- the games on the network ------------------------------------------------------------------

/// The host's beacon, once every `announce_ns` while its session is open: a native host's, at
/// a port of every interface (a host on its loopback alone can't be reached by another machine).
fn announce(g: *Game, p: *platform.Platform, np: *net.Netplay) void {
    if (!np.open) return;
    const port = np.port() orelse return;
    const a = platform.parseListenAddress(np.address) catch return;
    if (std.mem.startsWith(u8, a.host, "127.") or std.ascii.eqlIgnoreCase(a.host, "localhost") or std.mem.eql(u8, a.host, "::1")) return;
    const now = p.nowNs();
    if (now < g.net.announce_at) return;
    g.net.announce_at = now + announce_ns;
    const st = np.statusFor();
    const b: net.beacon.Beacon = .{
        .data = np.config.data[0..8].*,
        .port = port,
        .name = g.settings.name,
        .places = g.net.options.places,
        .players = @intCast(@min(1 + np.memberCount(), g.net.options.places)),
        .game = st.game,
        .place = st.place,
        .observers = st.observers and st.game != .none,
    };
    var buf: [net.beacon.len]u8 = undefined;
    p.netAnnounce(b.encode(&buf)) catch {};
}

/// The platform hears the beacons while JOIN A GAME shows (`on`), and not otherwise; the games
/// heard are forgotten as it stops.
fn hear(g: *Game, p: *platform.Platform, on: bool) void {
    // Once refused (the port another program's, no UDP), not asked again until JOIN A GAME goes.
    if (!on) g.net.hear_refused = false;
    if (on == g.net.hearing or (on and g.net.hear_refused)) return;
    p.netHear(on) catch |err| {
        if (on and err != error.Unsupported) std.log.warn("network play cannot hear the games on the network: {s}", .{@errorName(err)});
        g.net.hearing = false;
        g.net.hear_refused = on;
        return;
    };
    g.net.hearing = on;
    if (!on) g.net.heard_count = 0;
}

/// A beacon heard: its game listed, or its line brought up to date (anything else is dropped).
pub fn heard(g: *Game, time_ns: u64, h: platform.Event.NetHeard) void {
    if (!g.net.hearing) return;
    const b = net.beacon.Beacon.decode(h.bytes) orelse return;
    const list = g.net.heard[0..g.net.heard_count];
    for (list) |*x| if (std.mem.eql(u8, &x.ip, &h.from) and x.beacon.port == b.port) {
        x.beacon = b;
        x.at_ns = time_ns;
        return;
    };
    if (g.net.heard_count == max_heard) return;
    g.net.heard[g.net.heard_count] = .{ .ip = h.from, .beacon = b, .at_ns = time_ns };
    g.net.heard_count += 1;
    std.log.info("network play: a game heard at {d}.{d}.{d}.{d}:{d}", .{ h.from[0], h.from[1], h.from[2], h.from[3], b.port });
}

/// The games not heard for `forget_ns` leave the list, the others keeping their order.
fn forget(g: *Game, now_ns: u64) void {
    var kept: u8 = 0;
    for (g.net.heard[0..g.net.heard_count]) |x| if (now_ns -| x.at_ns < forget_ns) {
        g.net.heard[kept] = x;
        kept += 1;
    };
    g.net.heard_count = kept;
}

/// A game heard as JOIN A GAME shows it: what this machine can do there.
fn foundOf(h: *const Heard, np: *const net.Netplay) NetOptions.Found {
    const b = &h.beacon;
    const can: NetOptions.Found.Can = if (b.protocol != protocol.version)
        .other_version
    else if (!std.mem.eql(u8, &b.data, np.config.data[0..8]))
        .other_data
    else if (b.place)
        .join
    else if (b.observers)
        .observe
    else
        .full;
    return .{ .ip = h.ip, .port = b.port, .name = b.name, .players = b.players, .places = b.places, .game = b.game, .can = can };
}

// --- joining from NETWORK PLAY ----------------------------------------------------------------

/// This machine, a host whose server is not running, becomes a client of the host at `a`: its
/// own network play kept to go back to, its menu a client's.
fn joinHost(g: *Game, p: *platform.Platform, a: NetOptions.JoinAddress) void {
    const np = g.netplay orelse return;
    if (np.role != .host or np.open or g.home != null) return;
    var home: Home = .{
        .build = np.config.build,
        .data = np.config.data,
        .delay = np.config.delay,
        .log = np.log_enabled,
        .variant = g.variant,
        .one_player = g.controls.one_player,
    };
    if (np.address.len > home.address.len) return;
    @memcpy(home.address[0..np.address.len], np.address);
    home.address_len = @intCast(np.address.len);
    var url_buf: [26]u8 = undefined;
    const url = a.url(&url_buf);
    hear(g, p, false);
    np.quit(p);
    g.startNetplay(.{ .role = .guest, .address = url, .build = home.build, .data = home.data, .log = home.log }) catch {
        std.log.err("network play cannot join {s}: out of memory", .{url});
        return;
    };
    if (home.log) std.log.info("network play: joining {s} from NETWORK PLAY", .{url});
    g.home = home;
    g.variant = .network;
    // A game without content (a test pattern) has no menu to go to.
    if (g.scene_assets != null) backToMenu(g, p);
}

/// A game that joined from NETWORK PLAY is its own again: its host left (told goodbye), its own
/// network play back, its variant and its players, at its menu, with the notice `m`.
fn goHome(g: *Game, p: *platform.Platform, m: ?Message) void {
    const home = g.home orelse return;
    if (g.netplay) |np| np.quit(p);
    g.startNetplay(home.options()) catch {
        std.log.err("network play cannot come back: out of memory", .{});
        return;
    };
    if (home.log) std.log.info("network play: this game is its own again{s}{s}", .{ if (m != null) ": " else "", if (m) |x| @tagName(x) else "" });
    g.home = null;
    g.controls.one_player = home.one_player;
    g.variant = home.variant;
    if (g.scene_assets != null) backToMenu(g, p);
    if (m) |x| g.notify(x);
}

/// A game that joined from NETWORK PLAY, its host not reached for `reach_ns` outside a game:
/// its own again.
fn unreached(g: *Game, p: *platform.Platform, np: *net.Netplay) void {
    if (g.net_switch != null) return;
    if (np.welcomed() or np.inSession()) {
        g.net.unreached_since = null;
        return;
    }
    const now = p.nowNs();
    const since = g.net.unreached_since orelse now;
    g.net.unreached_since = since;
    if (now - since >= reach_ns) g.net_switch = .{ .home = .cannot_reach };
}

// --- both --------------------------------------------------------------------------------------

/// This machine back at its menu, with its own set-up and variant (a client's came with the
/// host's game): the client's player at its menu; the host's at its lobby while its server
/// runs, else at its front end.
pub fn backToMenu(g: *Game, p: *platform.Platform) void {
    const own = g.net.own_setup orelse g.state.setup;
    g.state.start = g.start();
    g.state.backToMenu(own);
    g.net.own_setup = null;
    g.rebuild(p);
    if (g.netplay) |np| switch (np.role) {
        .host => g.net.host = if (np.open) .lobby else .front,
        .guest => g.net.client = .menu,
    };
}

/// Escape on this machine: its player leaves the game it is in, not the program (true), or, at
/// its front end, the program quits (false). The host's player who leaves a round its client
/// plays: player 1 leaves at a tick both machines share, the game running on under its lobby.
pub fn escape(g: *Game, p: *platform.Platform) bool {
    const np = g.netplay orelse {
        if (!g.state.inGame()) return false;
        g.state.backToMenu(g.state.setup);
        g.rebuild(p);
        return true;
    };
    switch (np.role) {
        .host => switch (g.net.host) {
            .game => {
                if (np.phase() == .playing and g.state.inRounds()) {
                    if (np.schedule(p, .{ .tick = 0, .what = .leave })) {
                        g.net.host = .left;
                        openLobby(g, p, true);
                    }
                    return true;
                }
                // Alone, at the select, or stopped at a mismatch: the session ends (the client
                // told), the observers let go, the menu (the lobby while the server runs).
                np.leaveGame(p);
                np.endWatches(p);
                backToMenu(g, p);
                return true;
            },
            .watching => {
                g.net.host = .left;
                openLobby(g, p, true);
                return true;
            },
            .front, .lobby, .starting, .left => return g.state.inGame(),
        },
        .guest => switch (g.net.client) {
            // A game that joined from NETWORK PLAY: its own again; else the program quits.
            .menu, .after_game => {
                if (g.home == null) return false;
                g.net_switch = .{ .home = null };
                return true;
            },
            .watch_asked => {
                np.leaveGame(p);
                g.net.client = .menu;
                return true;
            },
            // Its ask withdrawn, its watch or its game left: its menu.
            .own_select, .asking, .observing, .playing => {
                np.leaveGame(p);
                backToMenu(g, p);
                return true;
            },
        },
    }
}

/// What the game menu asked of network play at this tick.
pub fn request(g: *Game, p: *platform.Platform, r: scene.NetRequest) void {
    const np = g.netplay orelse return;
    switch (r) {
        .network_options => {
            g.net.host = .lobby;
            if (lobbyOf(g) == null) openLobby(g, p, false);
        },
        .observe => {
            np.askObserve(p);
            g.net.client = .watch_asked;
        },
        .disconnect => g.net_switch = .{ .home = null },
        .name => {},
    }
}

/// This machine's part in network play, for its menus.
pub fn facts(g: *const Game) scene.Net {
    const np = g.netplay orelse return .{};
    var n: scene.Net = .{
        .role = if (np.role == .host) .host else .client,
        .hosting = np.open,
        .intent = switch (g.net.host) {
            .lobby => .open_lobby,
            .starting => .start_game,
            else => .none,
        },
        .same_character = g.net.options.same_character,
        .observe_wait = g.net.client == .watch_asked,
        .can_leave = g.home != null,
        .named = g.settings.named(),
        .name = g.settings.name,
    };
    if (np.role == .guest) {
        n.intent = .none;
        if (np.welcomed()) {
            const st = np.hostStatus();
            n.can_join = st.open and st.place;
            n.can_observe = st.open and st.observers and st.game != .none;
            if (st.next_place != 0) n.seat = @intCast(st.next_place);
        }
    }
    return n;
}

/// A change of the game in the session before this tick (`protocol.Event`), on both machines:
/// the host's player leaving it (its fighter dies, out) or coming back (it drops in: in a round
/// alone; between two, the host is back in its lobby, out still), or the game's rules (the
/// host's settings: FRIENDLY HIT at once, the lives and continues at the next continue). The
/// host's observers take the game again.
pub fn applyEvent(g: *Game, p: *platform.Platform, np: *net.Netplay, e: protocol.Event) void {
    const a = if (g.scene_assets) |*x| x else return;
    const k: @import("input.zig").Player = @intCast(e.player);
    switch (e.what) {
        // A player leaves, or a client's place goes back to the CPU: the host hears its client's
        // leave from its session too (`member_ended`).
        .leave, .cpu => {
            if (e.what == .cpu) g.state.toCpu(k, a) else g.state.dropOut(k, a);
            if (np.role == .guest) g.notify(Message.left(k));
        },
        // Another client joins: in the game from this tick, its name with it; on the host, its
        // session begins from the game as it is now.
        .join => {
            const character: ?Character = if (e.character < protocol.characters) @fromBackingInt(e.character) else null;
            const cursor: ?Character = if (e.cursor < protocol.characters) @fromBackingInt(e.cursor) else null;
            g.state.join(k, character, cursor, a);
            if (e.name[0] != 0) g.state.setup.names[k] = e.name;
            if (np.role == .host) {
                var buf: [Game.join_max]u8 = undefined;
                np.beginJoin(p, k, g.joinForm(&buf));
            }
        },
        .back => {
            // In a round that still takes a join (not fading out to its end); else the host's
            // player is back at its lobby, to come back to the next.
            const in_round = g.state.scenes.next == null and switch (g.state.scenes.base) {
                .round => |*r| r.takesJoins(),
                else => false,
            };
            if (in_round and e.character < protocol.characters) {
                g.state.dropIn(@intCast(e.player), @fromBackingInt(e.character));
            } else if (np.role == .host) {
                g.net.host = .left;
                openLobby(g, p, true);
            }
        },
        .rules => if (g.state.setup.rules != null) {
            g.state.setup.rules = .{ .lives = e.lives, .continues = e.continues, .friendly_hit = e.friendly_hit };
        },
    }
    if (np.role == .host) {
        var buf: [Game.join_max]u8 = undefined;
        np.resync(p, g.joinForm(&buf));
    }
}

/// The waits network play holds the game for, and their messages: a player's dropped connection
/// counted down (the host gives it up after `rejoin_ns`, the client a second later); another
/// player's connection down for the other clients and the observers; the client's watch asked,
/// or its choice made at its own select before the host's game takes it; two games that differ.
fn waits(g: *Game, p: *platform.Platform, np: *net.Netplay) void {
    var message: ?Message = null;
    var seconds: u8 = 0;
    if (np.phase() == .desynced) {
        message = .desynced;
    } else if (np.lostFor()) |t| switch (np.role) {
        .host => {
            message = Message.away(if (np.lostPlayer()) |d| d.player else 1);
            seconds = @intCast((net.session.rejoin_ns -| t + std.time.ns_per_s - 1) / std.time.ns_per_s);
            if (t > net.session.rejoin_ns) np.giveUp(p);
        },
        .guest => {
            message = .player_1_away;
            if (t > net.session.rejoin_ns + std.time.ns_per_s) np.end(p, .lost);
        },
    } else if (np.role == .guest) switch (g.net.client) {
        .observing, .playing => if (g.net.away_seconds != 0 and np.phase() != .lobby) {
            message = Message.away(g.net.away_player);
            seconds = g.net.away_seconds;
        },
        .watch_asked => message = .joining,
        .own_select, .asking => if (choice(&g.state) != null) {
            message = .waiting_for_player_1;
        },
        else => {},
    };
    g.showWait(message, seconds);
}

/// The notice of a refusal by the host, if one is told: a stopped host's is not (the client tries
/// again).
fn refusalNotice(r: protocol.RejectReason) ?overlay.Message {
    return switch (r) {
        .stopped => null,
        .busy => .busy,
        .data => .other_data,
        // Another protocol, or a host of an earlier sorz, which refused another build, or a
        // message it did not read.
        .protocol, .build, .malformed => .other_version,
        _ => .other_version,
    };
}

test "a refused client is told why" {
    try std.testing.expectEqual(@as(?overlay.Message, .other_version), refusalNotice(.protocol));
    try std.testing.expectEqual(@as(?overlay.Message, .other_version), refusalNotice(.build));
    try std.testing.expectEqual(@as(?overlay.Message, .other_data), refusalNotice(.data));
    try std.testing.expectEqual(@as(?overlay.Message, .busy), refusalNotice(.busy));
    try std.testing.expectEqual(@as(?overlay.Message, null), refusalNotice(.stopped));
}

/// The options' CONTROL this machine's player plays with: its own, in the host's game too (its
/// own set-up kept).
pub fn ownControl(g: *const Game) u8 {
    if (g.net.own_setup) |o| return o.control;
    return g.state.setup.control;
}

test "the host's status: its front end, a select once it shows, play with player 1's character; room" {
    var s: State = .{};
    try std.testing.expectEqual(protocol.Status{ .place = true, .next_place = 1 }, statusOf(&s, .{}));
    // The select: no place before it shows, none with two players at it; a game to watch.
    s.scenes.base = .{ .select = .{} };
    try std.testing.expectEqual(protocol.Status{ .game = .select }, statusOf(&s, .{}));
    s.scenes.base.select.players = .two;
    s.scenes.base.select.phase = .first_half;
    try std.testing.expectEqual(protocol.Status{ .game = .select }, statusOf(&s, .{}));
    // With three places, player 3's.
    try std.testing.expectEqual(protocol.Status{ .game = .select, .place = true, .next_place = 2 }, statusOf(&s, .{ .places = 3 }));
    s.scenes.base.select.players = .one;
    try std.testing.expectEqual(protocol.Status{ .game = .select, .place = true, .next_place = 1 }, statusOf(&s, .{}));
    // A local game of two offers no place; a place a client is about to take is not free.
    try std.testing.expect(!statusOf(&s, .{ .local_two = true }).place);
    try std.testing.expect(!statusOf(&s, .{ .taken = 0b10 }).place);
    try std.testing.expectEqual(@as(u8, 3), statusOf(&s, .{ .places = 4, .taken = 0b110 }).next_place);
    s.scenes.base.select.phase = .wait;
    s.setup.characters[0] = .blaze;
    try std.testing.expectEqual(protocol.Status{ .game = .play, .character = 2 }, statusOf(&s, .{}));
    s.scenes.base = .{ .round = .{} };
    try std.testing.expectEqual(protocol.Status{ .game = .play, .character = 2, .place = true, .next_place = 1 }, statusOf(&s, .{}));
    // The round fading out to its end: no place (a join would be made at no play tick).
    s.scenes.base.round.phase = .leaving;
    try std.testing.expect(!statusOf(&s, .{}).place);
    s.scenes.base.round.phase = .play;
    // Player 2 in the round: no room, but player 3's with three places; Blaze and Axel taken;
    // between rounds: none now.
    s.scenes.base.round.play.world.players[0].entity = .{ .index = 0, .generation = 0 };
    s.scenes.base.round.play.world.players[1].entity = .{ .index = 1, .generation = 0 };
    s.setup.characters[1] = .axel;
    try std.testing.expect(!statusOf(&s, .{}).place);
    try std.testing.expectEqual(protocol.Status{ .game = .play, .character = 2, .place = true, .next_place = 2, .taken = 0b110 }, statusOf(&s, .{ .places = 3 }));
    s.scenes.base = .{ .round_clear = .{} };
    try std.testing.expect(!statusOf(&s, .{}).place);
    s.scenes.base = .{ .high_scores = .{} };
    try std.testing.expectEqual(protocol.Status{ .place = true, .next_place = 1 }, statusOf(&s, .{}));
}

test "the join the host takes is its offer: its select at once, play with a character when allowed" {
    var s: State = .{};
    try std.testing.expect(!takes(&s, .{}, true, .adam));
    s.scenes.base = .{ .select = .{ .phase = .first_half } };
    try std.testing.expect(takes(&s, .{}, true, null));
    s.setup.characters[0] = .axel;
    s.scenes.base = .{ .round = .{} };
    try std.testing.expect(takes(&s, .{}, true, .adam));
    try std.testing.expect(!takes(&s, .{}, true, null));
    try std.testing.expect(!takes(&s, .{}, false, .adam));
    // Player 1's character in the round: not as it, unless two may play one.
    s.scenes.base.round.play.world.players[0].entity = .{ .index = 0, .generation = 0 };
    try std.testing.expect(!takes(&s, .{}, true, .axel) and takes(&s, .{ .same_character = true }, true, .axel));
}

test "a client's own select is the select alone" {
    var s: State = .{ .start = .{ .variant = .network } };
    s.scenes.base = .{ .menu = .{} };
    try std.testing.expect(!atOwnSelect(&s));
    s.scenes.next = .{ .kind = .select, .load = 31, .sound_held = true };
    try std.testing.expect(atOwnSelect(&s));
    s.scenes.next = null;
    s.scenes.base = .{ .select = .{} };
    try std.testing.expect(atOwnSelect(&s));
    s.scenes.base.select.players = .two;
    try std.testing.expect(!atOwnSelect(&s));
}
