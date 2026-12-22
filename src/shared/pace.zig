//! A tick a display frame (PLAN item 75). The sound's queue paces the ticks (game.zig `runDue`),
//! but a device that takes the queue in lumps makes the ticks come in lumps too: on the RG ARC,
//! 28% of the frames ran no tick and 28% two, at 60 frames a second, and the picture stuttered.
//! When the updates come at the tick's rate within 0.4% (a display of about 60 Hz paces them),
//! the pace locks: each update runs one tick, two after a missed frame, and each tick's sound
//! lasts a display frame (its frames stretched by the display's difference), with a correction
//! that keeps the queue's length; the sound's tempo then follows the display, by at most 0.5%.
//! Network play's balancing, which slows a machine that is ahead, drops a tick now and then.
//! Away from that rate (a 120 Hz display, an unpaced loop), the queue paces the ticks as before.
const std = @import("std");
const sound_out = @import("sound_out.zig");

/// The tick's time in nanoseconds (59.92 ticks a second).
const tick_ns: u64 = sound_out.tick_ps / 1000;
/// The updates of a measure (2 s): of the display's frame time, then of the queue's length.
const window = 120;
/// How far from the tick's time the display's frame may be, in millionths, for the pace to lock,
/// and to stay locked (the stretch keeps room for the queue's correction within 0.5%).
const lock_ppm = 4000;
const unlock_ppm = 4500;
/// A window's frame this far from the frame measured so far: the display changed, its measure
/// starts again.
const changed_ppm = 1000;
/// The share of a window's gaps that may be odd (no display frame, or more than 4: a stall)
/// with the pace still locked: a tenth.
const most_odd = window / 10;
/// The correction of the stretch: millionths for a tick of sound too many or too few in the
/// queue, and at most.
const correction_per_tick_ppm = 1000;
const max_correction_ppm = 2000;
/// How far the ticks run may drift from the time before a tick is added or dropped, in
/// millionths of a tick: far from the boundary, so that the updates' uneven starts never make a
/// frame run none and the next two.
const drift_limit = 750_000;
const one_tick = 1_000_000;

pub const Pace = struct {
    /// The last update's start, and the time since the one before.
    last_ns: ?u64 = null,
    elapsed_ns: ?u64 = null,
    /// The window under measure: its updates, its odd gaps, its time and display frames (the odd
    /// gaps' left out).
    updates: u32 = 0,
    odd: u32 = 0,
    window_ns: u64 = 0,
    window_frames: u64 = 0,
    /// The windows measured since the display's frame last changed: their time and frames.
    total_ns: u64 = 0,
    total_frames: u64 = 0,
    /// The display's frame time (the tick's before a measure).
    frame_ns: u64 = tick_ns,
    locked: bool = false,
    /// The ticks run behind (positive) or ahead of the time, in millionths of a tick.
    drift: i64 = 0,
    /// The queue's samples since the last correction, and their sum.
    samples: u32 = 0,
    queued_sum: u64 = 0,
    /// The display's frame against the tick, and the queue's correction, in millionths.
    display_ppm: i32 = 0,
    correction_ppm: i32 = 0,

    /// At an update's start: the display frames since the last one (rounded) count in the window;
    /// a whole window gives the display's frame time and the lock.
    pub fn begin(self: *Pace, now_ns: u64) void {
        defer self.last_ns = now_ns;
        const last = self.last_ns orelse return;
        const e = now_ns -| last;
        self.elapsed_ns = e;
        const k = (e + self.frame_ns / 2) / self.frame_ns;
        if (k == 0 or k > 4) {
            self.odd += 1;
        } else {
            self.window_ns += e;
            self.window_frames += k;
        }
        self.updates += 1;
        if (self.updates == window) self.endWindow();
    }

    fn endWindow(self: *Pace) void {
        defer {
            self.updates = 0;
            self.odd = 0;
            self.window_ns = 0;
            self.window_frames = 0;
        }
        if (self.odd > most_odd or self.window_frames == 0) {
            // The updates do not follow a display.
            self.locked = false;
            self.total_ns = 0;
            self.total_frames = 0;
            return;
        }
        const frame = self.window_ns / self.window_frames;
        if (self.total_frames == 0 or @abs(ppmOff(frame, self.frame_ns)) > changed_ppm) {
            self.total_ns = 0;
            self.total_frames = 0;
        }
        self.total_ns += self.window_ns;
        self.total_frames += self.window_frames;
        self.frame_ns = self.total_ns / self.total_frames;
        self.display_ppm = ppmOff(self.frame_ns, tick_ns);
        const away = @abs(self.display_ppm);
        if (self.locked) {
            if (away > unlock_ppm) self.locked = false;
        } else if (away <= lock_ppm) {
            self.locked = true;
            self.drift = 0;
        }
    }

    /// The ticks this update runs while locked (null otherwise: the queue paces them), one a
    /// display frame since the last update, the frames `slow_ppm` millionths longer (network
    /// play's balancing); at most `most`, the rest dropped.
    pub fn ticks(self: *Pace, slow_ppm: u32, most: u32) ?u32 {
        if (!self.locked) return null;
        const e = self.elapsed_ns orelse return 1;
        const slow: u64 = @min(slow_ppm, sound_out.max_stretch_ppm);
        const frame = self.frame_ns * (1_000_000 + slow) / 1_000_000;
        self.drift += @as(i64, @intCast(@min(e * one_tick / frame, 64 * one_tick))) - one_tick;
        var n: u32 = 1;
        while (self.drift > drift_limit and n < most) {
            n += 1;
            self.drift -= one_tick;
        }
        if (self.drift > drift_limit) self.drift = 0;
        if (self.drift < -drift_limit) {
            n = 0;
            self.drift += one_tick;
        }
        return n;
    }

    /// A hold: the time it took is not caught up.
    pub fn held(self: *Pace) void {
        self.drift = 0;
    }

    /// After an update's ticks: the sound's queue, `queued` frames, against its `target`, for
    /// ticks of `per_tick` frames. A window of them gives the correction.
    pub fn measure(self: *Pace, queued: u64, target: u64, per_tick: u64) void {
        self.queued_sum += queued;
        self.samples += 1;
        if (self.samples < window) return;
        // The queue's mean against its target: too long, the ticks' sound is shortened; too
        // short, lengthened.
        const mean: i64 = @intCast(self.queued_sum / self.samples);
        const ticks_off = @divTrunc((mean - @as(i64, @intCast(target))) * correction_per_tick_ppm, @as(i64, @intCast(@max(per_tick, 1))));
        self.correction_ppm = @intCast(std.math.clamp(-ticks_off, -max_correction_ppm, max_correction_ppm));
        self.samples = 0;
        self.queued_sum = 0;
    }

    /// The stretch of the ticks' sound while locked: a display frame's time, network play's
    /// balancing `slow_ppm` and the queue's correction, within 0.5%.
    pub fn stretchPpm(self: *const Pace, slow_ppm: u32) i32 {
        const slow: i64 = @min(slow_ppm, sound_out.max_stretch_ppm);
        const sum = @as(i64, self.display_ppm) + self.correction_ppm + slow;
        return sound_out.clampStretch(@intCast(std.math.clamp(sum, std.math.minInt(i32), std.math.maxInt(i32))));
    }
};

/// How much longer `a_ns` is than `b_ns`, in millionths (negative: shorter).
fn ppmOff(a_ns: u64, b_ns: u64) i32 {
    const diff = @as(i64, @intCast(a_ns)) - @as(i64, @intCast(b_ns));
    return @intCast(std.math.clamp(@divTrunc(diff * 1_000_000, @as(i64, @intCast(b_ns))), std.math.minInt(i32), std.math.maxInt(i32)));
}

const testing = std.testing;

/// `n` updates `frame_ns` apart from `start_ns`, each measuring the queue `queued`; the ticks
/// each ran (99: unlocked). The time after.
fn run(p: *Pace, start_ns: u64, n: usize, frame_ns: u64, queued: u64, out: []u32) u64 {
    var t = start_ns;
    for (0..n) |i| {
        p.begin(t);
        const k = p.ticks(0, 4);
        if (i < out.len) out[i] = k orelse 99;
        p.measure(queued, 2400, 800);
        t += frame_ns;
    }
    return t;
}

/// The RG ARC's display: 60.054 Hz, 0.22% shorter than the tick.
const arc_frame_ns = 16_651_870;

test "the pace locks to a display at the tick's rate, a tick a frame, and its sound lasts a frame" {
    var p: Pace = .{};
    var ticks: [600]u32 = undefined;
    var t = run(&p, 0, 121, arc_frame_ns, 2400, &ticks);
    try testing.expect(p.locked);
    try testing.expectEqual(@as(u32, 99), ticks[0]);
    t = run(&p, t, 600, arc_frame_ns, 2400, &ticks);
    for (ticks) |k| try testing.expectEqual(@as(u32, 1), k);
    try testing.expect(p.stretchPpm(0) < -2100 and p.stretchPpm(0) > -2300);
    // Starts a millisecond early or late in turn: still one each.
    for (0..600) |i| {
        p.begin(if (i % 2 == 0) t + 1_000_000 else t - 1_000_000);
        try testing.expectEqual(@as(?u32, 1), p.ticks(0, 4));
        p.measure(2400, 2400, 800);
        t += arc_frame_ns;
    }
    // A missed frame: two ticks, then one again.
    t += arc_frame_ns;
    p.begin(t);
    try testing.expectEqual(@as(?u32, 2), p.ticks(0, 4));
    t += arc_frame_ns;
    p.begin(t);
    try testing.expectEqual(@as(?u32, 1), p.ticks(0, 4));
}

test "the pace's sound: a queue too long shortens the ticks' sound, too short lengthens it" {
    var p: Pace = .{};
    var ticks: [1]u32 = undefined;
    const t = run(&p, 0, 241, 16_688_154, 3200, &ticks);
    try testing.expect(p.locked);
    try testing.expectEqual(@as(i32, -1000), p.stretchPpm(0));
    _ = run(&p, t, 240, 16_688_154, 1600, &ticks);
    try testing.expectEqual(@as(i32, 1000), p.stretchPpm(0));
    // Within 0.5% whatever is asked.
    try testing.expectEqual(@as(i32, 5000), p.stretchPpm(9000));
}

test "network play's balancing drops a tick now and then, never two in a row" {
    var p: Pace = .{};
    var ticks: [1]u32 = undefined;
    var t = run(&p, 0, 121, 16_688_154, 2400, &ticks);
    try testing.expect(p.locked);
    var none: u32 = 0;
    var last: u32 = 1;
    for (0..1000) |_| {
        p.begin(t);
        const k = p.ticks(3000, 4).?;
        try testing.expect(k <= 1 and !(k == 0 and last == 0));
        none += @intFromBool(k == 0);
        last = k;
        t += 16_688_154;
    }
    // 0.3% slower: 3 in 1000.
    try testing.expect(none >= 2 and none <= 4);
}

test "the pace does not lock away from the tick's rate, nor when updates outrun the display" {
    var ticks: [1]u32 = undefined;
    // A 120 Hz display.
    var p: Pace = .{};
    _ = run(&p, 0, 400, 8_333_333, 2400, &ticks);
    try testing.expect(!p.locked);
    try testing.expectEqual(@as(?u32, null), p.ticks(0, 4));
    // 50 Hz.
    var q: Pace = .{};
    _ = run(&q, 0, 400, 20_000_000, 2400, &ticks);
    try testing.expect(!q.locked);
    // Locked, then the display slows to 59 Hz: it lets go; then the updates spin: it stays off.
    var r: Pace = .{};
    var t = run(&r, 0, 121, 16_666_667, 2400, &ticks);
    try testing.expect(r.locked);
    t = run(&r, t, 240, 16_949_152, 2400, &ticks);
    try testing.expect(!r.locked);
    var s: Pace = .{};
    t = run(&s, 0, 121, 16_666_667, 2400, &ticks);
    try testing.expect(s.locked);
    _ = run(&s, t, 240, 100_000, 2400, &ticks);
    try testing.expect(!s.locked);
}

test "a stall is not caught up beyond the most ticks an update runs" {
    var p: Pace = .{};
    var ticks: [1]u32 = undefined;
    var t = run(&p, 0, 121, 16_688_154, 2400, &ticks);
    t += 10 * 16_688_154;
    p.begin(t);
    try testing.expectEqual(@as(?u32, 4), p.ticks(0, 4));
    t += 16_688_154;
    p.begin(t);
    try testing.expectEqual(@as(?u32, 1), p.ticks(0, 4));
}
