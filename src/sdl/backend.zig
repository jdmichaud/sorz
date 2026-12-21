//! `SdlBackend`: the Linux/SDL platform (DESIGN.md). It presents through a window,
//! a renderer and one streaming texture. It translates SDL's event queue into the
//! project's events, with monotonic nanosecond time stamps. The performance counter is the
//! clock. An SDL audio stream bound to the device implements the bounded PCM queue contract. An
//! event reports the relative mouse capture. This file has no palette logic and no game knowledge.
//!
//! `SDL_InitSubSystem` starts each subsystem, and each one is released separately, so several
//! backends (or the tests) can exist in one process. `deinit` is valid after a successful or a
//! failed `start`.
const std = @import("std");
const sorz = @import("sorz");
const platform = sorz.platform;
const c = @import("c");
const eventlog = @import("eventlog.zig");

pub const SdlBackend = struct {
    allocator: std.mem.Allocator,
    /// The host options, with `title` pointing to the backend's own NUL-terminated copy.
    options: platform.HostOptions,
    title: [:0]u8,

    // Host settings outside the shared options. The host sets them between `init` and `start`.
    /// Use SDL's software renderer, not an accelerated one (useful under Xvfb).
    force_software_renderer: bool = false,
    /// The window covers the display (at the desktop's mode) rather than being the resolution
    /// times the scale. `setWindowMode` changes it once the window exists.
    fullscreen: bool = false,
    /// The audio queue capacity in sample frames. 0 means one second at the negotiated rate.
    audio_capacity_frames: u64 = 0,
    /// When set, the backend writes each delivered event to it as one JSON line (`eventlog.zig`).
    event_log: ?*std.Io.Writer = null,
    /// Test hook: the next texture creation fails as an SDL failure does.
    fail_next_texture: bool = false,

    started: bool = false,
    /// The subsystem flags that this backend initialised. `deinit` releases them.
    subsystems: u32 = 0,
    capabilities: platform.Capabilities = .{},
    counter_base: u64 = 0,
    counter_freq: u64 = 1,
    /// `SDL_GetTicksNS` at `start`: the origin for the conversion of SDL event time stamps.
    ticks_base_ns: u64 = 0,
    last_event_ns: u64 = 0,

    window: ?*c.SDL_Window = null,
    keyboard_focused: bool = false,
    renderer: ?*c.SDL_Renderer = null,
    texture: ?*c.SDL_Texture = null,
    /// The texture's pixel format (`textureFormat`).
    texture_format: c.SDL_PixelFormat = c.SDL_PIXELFORMAT_RGBA32,
    resolution: ?platform.Size = null,
    /// The window size that the backend last requested. A different actual size means that the
    /// user resized the window; a later mode change then keeps the user's size.
    window_size: platform.Size = .{ .width = 0, .height = 0 },
    /// Whether the renderer really presents in step with the display.
    vsync: bool = false,
    software: bool = false,
    frames_presented: u64 = 0,
    /// Whether SDL draws on a bare display, its KMS/DRM driver with no desktop: a handheld's,
    /// whose panel may be mounted on its side (`turnsPicture`).
    bare_display: bool = false,
    /// Whether the last frame was turned a quarter (`turnsPicture`), for the host's log.
    picture_turned: bool = false,

    /// Events that the backend made itself (capture changes) or that did not fit in the
    /// destination of a poll. They come before new SDL events, so the order stays correct.
    pending: std.ArrayList(platform.Event) = .empty,
    pending_next: usize = 0,
    /// Whether the game has the pointer. A game that asks for the mouse's relative counts
    /// (`relative_wanted`, the platform contract's; this game does not ask) has no desktop
    /// pointer: on a desktop the pointer must thus be captured, else it leaves the window during
    /// a stroke and the window edge stops it. Escape is a game
    /// key, so Ctrl+F10 (the DOSBox chord) releases the pointer. Focus loss also releases it,
    /// and a click captures it again.
    captured: bool = false,
    /// Whether the game requested the pointer. If not, the desktop keeps the pointer, and a
    /// click in the window is a normal click, not a capture.
    relative_wanted: bool = false,
    /// The button release of the click that captured the pointer belongs to the host, not to
    /// the game.
    swallow_button_up: bool = false,
    /// Optional device calibration, independent of the video size and the window size.
    mouse_scale_num: i64 = 1,
    mouse_scale_den: i64 = 1,
    scale_text: [32]u8 = @splat(0),
    scale_text_len: usize = 0,
    /// The remainder of the division from device counts to mickeys, one per axis, in device
    /// counts times the scale numerator (see `pageMotion`).
    motion_residue_x: i64 = 0,
    motion_residue_y: i64 = 0,
    renderer_name_buf: [32]u8 = @splat(0),
    renderer_name_len: usize = 0,
    controllers: std.ArrayList(Opened) = .empty,

    audio: Audio = .{},
    /// The transport of the `net_*` calls, which the host attaches (the native WebSocket
    /// transport of network play); none by default.
    transport: ?platform.Transport = null,

    pub const Audio = struct {
        /// The stream that takes the game's samples, bound to `device`.
        stream: ?*c.SDL_AudioStream = null,
        device: c.SDL_AudioDeviceID = 0,
        format: platform.AudioFormat = .{},
        bytes_per_frame: u32 = 0,
        capacity_frames: u64 = 0,
        /// All frames that `audio_queue` accepted. `played` is computed from this count and
        /// what the stream still holds.
        accepted_frames: u64 = 0,
        /// The frames that `audio_clear` discarded. They are never reported as played.
        discarded_frames: u64 = 0,
    };

    /// The largest render resolution that the backend accepts, in each dimension.
    pub const max_dimension: u32 = 16384;
    /// The largest window scale. It keeps `resolution * scale` inside a `u32`.
    pub const max_window_scale: u32 = 64;
    /// The maximum number of project events for one SDL event. Only text input splits. A key
    /// gives a few bytes; each chunk except the last holds at least five bytes (a chunk ends only
    /// when a code point of up to four bytes does not fit), so eight chunks carry 31 bytes or more.
    /// A longer text, which only an input method commits, loses its end.
    pub const max_events_per_sdl_event = 8;

    pub fn init(allocator: std.mem.Allocator, options: platform.HostOptions) !SdlBackend {
        const title = try allocator.dupeSentinel(u8, options.title, 0);
        return .{
            .allocator = allocator,
            .options = .{
                .title = title,
                .initial_window_scale = options.initial_window_scale,
                .prefer_vsync = options.prefer_vsync,
            },
            .title = title,
        };
    }

    /// Stops the running devices, releases every SDL object and subsystem that this backend
    /// acquired, then frees the Zig-owned state. Valid after a failed `start` or without one.
    pub fn deinit(self: *SdlBackend) void {
        self.closeAudio();
        for (self.controllers.items) |o| c.SDL_CloseGamepad(o.handle);
        self.controllers.deinit(self.allocator);
        self.destroyPresentation();
        if (self.subsystems != 0) c.SDL_QuitSubSystem(self.subsystems);
        self.pending.deinit(self.allocator);
        self.allocator.free(self.title);
        self.* = undefined;
    }

    pub fn asPlatform(self: *SdlBackend) platform.Platform {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = platform.Platform.VTable{
        .start = start,
        .set_resolution = setResolution,
        .present = present,
        .poll_events = pollEvents,
        .now_ns = nowNs,
        .audio_open = audioOpen,
        .audio_queue = audioQueue,
        .audio_status = audioStatus,
        .audio_clear = audioClear,
        .audio_close = audioClose,
        .set_relative_mouse = setRelativeMouse,
        .controller_info = controllerInfo,
        .net_listen = Net.listen,
        .net_unlisten = Net.unlisten,
        .net_address = Net.address,
        .net_announce = Net.announce,
        .net_hear = Net.hear,
        .net_connect = Net.connect,
        .net_send = Net.send,
        .net_close = Net.close,
    };

    const Net = platform.Transport.Delegate(SdlBackend);

    fn cast(ctx: *anyopaque) *SdlBackend {
        return @ptrCast(@alignCast(ctx));
    }

    // --- lifecycle ---------------------------------------------------------------------------

    fn initSubsystem(self: *SdlBackend, flags: u32) bool {
        if (!c.SDL_InitSubSystem(flags)) {
            std.log.warn("SDL subsystem 0x{x} unavailable: {s}", .{ flags, c.SDL_GetError() });
            return false;
        }
        self.subsystems |= flags;
        return true;
    }

    /// Events and video are required. If the audio or gamepad subsystem fails, the capability
    /// is reported as absent. A failed attempt releases the subsystems that it acquired, so a
    /// later `start` begins from the state after `init`. SDL3 declares itself aware of the
    /// display's DPI on Windows, and sizes the window in the display's own pixels, which the
    /// window scale divides exactly.
    fn start(ctx: *anyopaque) platform.PlatformError!platform.Capabilities {
        const self = cast(ctx);
        if (self.started) return self.capabilities;
        const held = self.subsystems;
        errdefer {
            const acquired = self.subsystems & ~held;
            if (acquired != 0) c.SDL_QuitSubSystem(acquired);
            self.subsystems = held;
        }
        if (!self.initSubsystem(c.SDL_INIT_EVENTS)) return error.DeviceFailure;
        if (!self.initSubsystem(c.SDL_INIT_VIDEO)) return error.DeviceFailure;
        const audio = self.initSubsystem(c.SDL_INIT_AUDIO);
        const controllers = self.initSubsystem(c.SDL_INIT_GAMEPAD);
        self.counter_freq = @max(c.SDL_GetPerformanceFrequency(), 1);
        self.counter_base = c.SDL_GetPerformanceCounter();
        self.ticks_base_ns = c.SDL_GetTicksNS();
        self.last_event_ns = 0;
        self.started = true;
        self.capabilities = .{ .video = true, .audio = audio, .controllers = controllers };
        return self.capabilities;
    }

    // --- time --------------------------------------------------------------------------------

    /// Converts counter ticks to nanoseconds, with no overflow for frequencies up to 1 GHz.
    pub fn counterToNs(delta: u64, freq: u64) u64 {
        const whole = delta / freq;
        const rest = delta % freq;
        return whole * std.time.ns_per_s + rest * std.time.ns_per_s / freq;
    }

    fn nowNs(ctx: *anyopaque) u64 {
        const self = cast(ctx);
        return self.elapsedNs();
    }

    fn elapsedNs(self: *const SdlBackend) u64 {
        if (!self.started) return 0;
        const delta = c.SDL_GetPerformanceCounter() -| self.counter_base;
        return counterToNs(delta, self.counter_freq);
    }

    /// Converts an SDL event time stamp (nanoseconds, `SDL_GetTicksNS` domain) into the `now_ns`
    /// domain. The result is never later than now and never earlier than the previous event, so
    /// the delivery order and the time stamps agree.
    fn eventTimeNs(self: *SdlBackend, timestamp_ns: u64) u64 {
        const t = @min(timestamp_ns -| self.ticks_base_ns, self.elapsedNs());
        return self.orderedTime(t);
    }

    fn orderedTime(self: *SdlBackend, t: u64) u64 {
        const ordered = @max(t, self.last_event_ns);
        self.last_event_ns = ordered;
        return ordered;
    }

    // --- presentation ------------------------------------------------------------------------

    /// The window size for a mode: the resolution times the scale preference. The scale is
    /// reduced until the window fits the usable display bounds, but never below 1.
    pub fn fitWindowSize(width: u32, height: u32, scale: u32, bounds: ?platform.Size) platform.Size {
        var s: u32 = std.math.clamp(scale, 1, max_window_scale);
        if (bounds) |b| {
            while (s > 1 and (width * s > b.width or height * s > b.height)) s -= 1;
        }
        return .{ .width = width * s, .height = height * s };
    }

    /// The largest rectangle with the aspect ratio of the frame that fits the output, centred.
    pub fn fitRect(out_w: i32, out_h: i32, width: u32, height: u32) c.SDL_Rect {
        if (out_w <= 0 or out_h <= 0 or width == 0 or height == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const ow: i64 = out_w;
        const oh: i64 = out_h;
        const w: i64 = width;
        const h: i64 = height;
        var dw: i64 = ow;
        var dh: i64 = oh;
        if (ow * h <= oh * w) {
            dh = @max(@divTrunc(ow * h, w), 1);
        } else {
            dw = @max(@divTrunc(oh * w, h), 1);
        }
        return .{
            .x = @intCast(@divTrunc(ow - dw, 2)),
            .y = @intCast(@divTrunc(oh - dh, 2)),
            .w = @intCast(dw),
            .h = @intCast(dh),
        };
    }

    /// Whether the picture is turned a quarter, clockwise, on an output `w` wide and `h` tall: only
    /// on a bare display taller than wide, a handheld's panel mounted on its side (the Anbernic RG
    /// ARC's is 480 by 640), as ffnyz turns it. A desktop shows a turned screen the right way up
    /// itself, so its windows taller than wide keep the picture upright, letterboxed.
    pub fn turnsPicture(bare_display: bool, w: i32, h: i32) bool {
        return bare_display and h > w;
    }

    /// Where `present` draws the frame on an output `out_w` by `out_h`, as large as fits at the
    /// frame's aspect and centred: the rectangle before the turn when `turned` (a quarter
    /// clockwise about its centre, as SDL_RenderTextureRotated turns it), so its width lies along
    /// the output's height.
    pub fn pictureRect(out_w: i32, out_h: i32, width: u32, height: u32, turned: bool) c.SDL_FRect {
        const r = if (turned) fitRect(out_h, out_w, width, height) else fitRect(out_w, out_h, width, height);
        const half = struct {
            fn f(outer: i32, inner: c_int) f32 {
                return @as(f32, @floatFromInt(outer - inner)) / 2;
            }
        }.f;
        return .{ .x = half(out_w, r.w), .y = half(out_h, r.h), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) };
    }

    /// The rectangle of the page in the window, where `present` blits the frame (upright: the
    /// pointer's place is not turned with a turned picture, which a handheld with no mouse shows).
    fn presentRect(self: *SdlBackend) ?struct { rect: c.SDL_Rect, page: platform.Size } {
        const res = self.resolution orelse return null;
        const out = self.outputSize() orelse return null;
        const rect = fitRect(
            @intCast(@min(out.width, std.math.maxInt(i32))),
            @intCast(@min(out.height, std.math.maxInt(i32))),
            res.width,
            res.height,
        );
        if (rect.w <= 0 or rect.h <= 0) return null;
        return .{ .rect = rect, .page = res };
    }

    /// One pointer motion, converted from device counts to mickeys by the `--mouse-scale`
    /// fraction. The game reads the result as the counts of a DOS mouse driver.
    ///
    /// The window scale does not apply: a relative delta is not a window measurement. Each axis
    /// keeps its remainder, so a slow drag does not round to zero.
    fn pageMotion(self: *SdlBackend, dx: i32, dy: i32) struct { dx: i32, dy: i32 } {
        if (self.mouse_scale_den == 0) return .{ .dx = dx, .dy = dy };
        self.motion_residue_x += @as(i64, dx) * self.mouse_scale_num;
        self.motion_residue_y += @as(i64, dy) * self.mouse_scale_num;
        const step_x = @divTrunc(self.motion_residue_x, self.mouse_scale_den);
        const step_y = @divTrunc(self.motion_residue_y, self.mouse_scale_den);
        self.motion_residue_x -= step_x * self.mouse_scale_den;
        self.motion_residue_y -= step_y * self.mouse_scale_den;
        return .{ .dx = @intCast(step_x), .dy = @intCast(step_y) };
    }

    /// One pointer position in page pixels: the window point minus the offset of the blit,
    /// scaled. Outside the blit, the position is clamped to the page, where the pointer is drawn.
    fn pagePoint(self: *SdlBackend, x: i32, y: i32) struct { x: i32, y: i32 } {
        const found = self.presentRect() orelse return .{ .x = x, .y = y };
        const page_x = @divTrunc(@as(i64, x - found.rect.x) * @as(i64, found.page.width), found.rect.w);
        const page_y = @divTrunc(@as(i64, y - found.rect.y) * @as(i64, found.page.height), found.rect.h);
        return .{
            .x = @intCast(std.math.clamp(page_x, 0, @as(i64, found.page.width) - 1)),
            .y = @intCast(std.math.clamp(page_y, 0, @as(i64, found.page.height) - 1)),
        };
    }

    fn setResolution(ctx: *anyopaque, width: u32, height: u32) platform.PlatformError!void {
        const self = cast(ctx);
        if (!self.started) return error.NotStarted;
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) return error.InvalidResolution;
        // An unchanged resolution is not a mode change. The film player sets its size on every
        // frame. A new texture and a window resize on each frame stall the update loop, and the
        // sound queue then runs empty.
        if (self.window != null) if (self.resolution) |current| {
            if (current.width == width and current.height == height) return;
        };
        if (self.window == null) {
            try self.createPresentation(width, height);
        } else {
            // Make the new texture before the change. The old texture stays until the new one
            // exists.
            const renderer = self.renderer orelse return error.DeviceFailure;
            const fresh = self.createTexture(renderer, self.window.?, width, height) orelse return error.DeviceFailure;
            if (self.texture) |old| c.SDL_DestroyTexture(old);
            self.texture = fresh;
            self.refitWindow(width, height);
        }
        self.resolution = .{ .width = width, .height = height };
    }

    /// The usable area of the display that shows the window, if SDL can report it.
    fn displayBounds(self: *const SdlBackend) ?platform.Size {
        const display = if (self.window) |w| c.SDL_GetDisplayForWindow(w) else c.SDL_GetPrimaryDisplay();
        if (display == 0) return null;
        var rect: c.SDL_Rect = undefined;
        if (!c.SDL_GetDisplayUsableBounds(display, &rect) or rect.w <= 0 or rect.h <= 0) return null;
        return .{ .width = @intCast(rect.w), .height = @intCast(rect.h) };
    }

    /// Sets the window size for the new resolution after a mode change. A window that the user
    /// resized keeps its size: the frame is then letterboxed into it, as the design requires for
    /// window state and render resolution.
    fn refitWindow(self: *SdlBackend, width: u32, height: u32) void {
        const window = self.window orelse return;
        var w: c_int = 0;
        var h: c_int = 0;
        if (!c.SDL_GetWindowSize(window, &w, &h) or w < 0 or h < 0) return;
        if (@as(u32, @intCast(w)) != self.window_size.width or @as(u32, @intCast(h)) != self.window_size.height) return;
        const size = fitWindowSize(width, height, self.options.initial_window_scale, self.displayBounds());
        _ = c.SDL_SetWindowSize(window, @intCast(size.width), @intCast(size.height));
        self.window_size = size;
    }

    /// The window's mode, as the settings choose it (DESIGN.md 7): `scale` times the resolution
    /// (less when the display is smaller), or the whole display. Before the window exists, it is
    /// the mode the window opens in. A mode the display refuses leaves the previous one, with a
    /// warning; the frame keeps its resolution either way.
    pub fn setWindowMode(self: *SdlBackend, scale: u32, fullscreen: bool) void {
        self.options.initial_window_scale = std.math.clamp(scale, 1, max_window_scale);
        self.fullscreen = fullscreen;
        const window = self.window orelse return;
        // The whole display at the desktop's mode: SDL3's full screen without a mode.
        if (!c.SDL_SetWindowFullscreen(window, fullscreen)) {
            std.log.warn("the window cannot change its mode: {s}", .{c.SDL_GetError()});
            return;
        }
        if (fullscreen) return;
        const res = self.resolution orelse return;
        const size = fitWindowSize(res.width, res.height, self.options.initial_window_scale, self.displayBounds());
        _ = c.SDL_SetWindowSize(window, @intCast(size.width), @intCast(size.height));
        self.window_size = size;
    }

    fn createPresentation(self: *SdlBackend, width: u32, height: u32) platform.PlatformError!void {
        const size = fitWindowSize(width, height, self.options.initial_window_scale, self.displayBounds());
        var flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (self.fullscreen) flags |= c.SDL_WINDOW_FULLSCREEN;
        const window = c.SDL_CreateWindow(self.title.ptr, @intCast(size.width), @intCast(size.height), flags) orelse {
            std.log.err("SDL_CreateWindow failed: {s}", .{c.SDL_GetError()});
            return error.DeviceFailure;
        };
        errdefer c.SDL_DestroyWindow(window);
        const created = self.createRenderer(window) orelse {
            std.log.err("SDL_CreateRenderer failed: {s}", .{c.SDL_GetError()});
            return error.DeviceFailure;
        };
        errdefer c.SDL_DestroyRenderer(created.renderer);
        self.recordRendererInfo(created);
        const texture = self.createTexture(created.renderer, window, width, height) orelse return error.DeviceFailure;
        self.window = window;
        self.renderer = created.renderer;
        self.texture = texture;
        self.window_size = size;
        // SDL3 sends text input only for a window that asked for it.
        _ = c.SDL_StartTextInput(window);
    }

    const CreatedRenderer = struct { renderer: *c.SDL_Renderer, asked_vsync: bool };

    /// SDL's best renderer for the window (an accelerated one where there is one), else its
    /// software renderer; with vsync when the host prefers it and the renderer takes it.
    fn createRenderer(self: *const SdlBackend, window: *c.SDL_Window) ?CreatedRenderer {
        const r = if (self.force_software_renderer)
            c.SDL_CreateRenderer(window, c.SDL_SOFTWARE_RENDERER) orelse return null
        else
            c.SDL_CreateRenderer(window, null) orelse c.SDL_CreateRenderer(window, c.SDL_SOFTWARE_RENDERER) orelse return null;
        const asked_vsync = !self.force_software_renderer and self.options.prefer_vsync and c.SDL_SetRenderVSync(r, 1);
        return .{ .renderer = r, .asked_vsync = asked_vsync };
    }

    /// SDL's software renderer does not wait for the display when it presents, whatever its vsync
    /// says. Thus vsync alone does not prove display pacing: only an accelerated renderer that
    /// this backend gave vsync counts as paced.
    fn recordRendererInfo(self: *SdlBackend, created: CreatedRenderer) void {
        const driver = c.SDL_GetCurrentVideoDriver();
        self.bare_display = driver != null and std.mem.eql(u8, std.mem.span(driver), "kmsdrm");
        const name = c.SDL_GetRendererName(created.renderer) orelse return;
        const text = std.mem.span(name);
        self.software = std.mem.eql(u8, text, c.SDL_SOFTWARE_RENDERER);
        var vsync: c_int = 0;
        self.vsync = created.asked_vsync and !self.software and c.SDL_GetRenderVSync(created.renderer, &vsync) and vsync != 0;
        // The SDL driver in use, for the host's start-up line: "opengl", "software",
        // "opengles2" and others. A window that never paints is almost always a driver problem,
        // and only this code knows the driver.
        const n = @min(text.len, self.renderer_name_buf.len);
        @memcpy(self.renderer_name_buf[0..n], text[0..n]);
        self.renderer_name_len = n;
    }

    /// The name of the driver, as `SDL_GetRendererName` reports it.
    pub fn rendererName(self: *const SdlBackend) []const u8 {
        return self.renderer_name_buf[0..self.renderer_name_len];
    }

    fn createTexture(self: *SdlBackend, renderer: *c.SDL_Renderer, window: *c.SDL_Window, width: u32, height: u32) ?*c.SDL_Texture {
        if (self.fail_next_texture) {
            self.fail_next_texture = false;
            return null;
        }
        const format = self.textureFormat(renderer, window);
        const texture = c.SDL_CreateTexture(renderer, format, c.SDL_TEXTUREACCESS_STREAMING, @intCast(width), @intCast(height)) orelse {
            std.log.err("SDL_CreateTexture({d}x{d}) failed: {s}", .{ width, height, c.SDL_GetError() });
            return null;
        };
        // The frame is opaque: its pixels replace the window's, with no blending. Its pixels are
        // scaled as squares, never smoothed.
        _ = c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_NONE);
        _ = c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST);
        self.texture_format = format;
        return texture;
    }

    /// The texture's pixel format. The frame's own, RGBA32, which `SDL_UpdateTexture` copies as
    /// it is: an accelerated renderer takes it, or converts it itself, and scales it on the GPU.
    /// The software renderer scales on the CPU, and converts each pixel of the window on the way
    /// when the formats differ: its texture takes the window's format when it has it, and the
    /// frame is converted into it at its own size (`present`), which leaves a plain stretch.
    fn textureFormat(self: *const SdlBackend, renderer: *c.SDL_Renderer, window: *c.SDL_Window) c.SDL_PixelFormat {
        if (!self.software) return c.SDL_PIXELFORMAT_RGBA32;
        const wanted = c.SDL_GetWindowPixelFormat(window);
        // The renderer's texture formats, a list that SDL_PIXELFORMAT_UNKNOWN ends.
        const listed = c.SDL_GetPointerProperty(c.SDL_GetRendererProperties(renderer), c.SDL_PROP_RENDERER_TEXTURE_FORMATS_POINTER, null) orelse return c.SDL_PIXELFORMAT_RGBA32;
        const formats: [*]const c.SDL_PixelFormat = @ptrCast(@alignCast(listed));
        var i: usize = 0;
        while (formats[i] != c.SDL_PIXELFORMAT_UNKNOWN) : (i += 1) {
            if (formats[i] == wanted) return wanted;
        }
        return c.SDL_PIXELFORMAT_RGBA32;
    }

    fn destroyPresentation(self: *SdlBackend) void {
        if (self.texture) |t| c.SDL_DestroyTexture(t);
        if (self.renderer) |r| c.SDL_DestroyRenderer(r);
        if (self.window) |w| c.SDL_DestroyWindow(w);
        self.texture = null;
        self.renderer = null;
        self.window = null;
        self.resolution = null;
        self.window_size = .{ .width = 0, .height = 0 };
    }

    /// The output size of the renderer in pixels, or null before the window exists.
    pub fn outputSize(self: *const SdlBackend) ?platform.Size {
        const renderer = self.renderer orelse return null;
        var w: c_int = 0;
        var h: c_int = 0;
        if (!c.SDL_GetRenderOutputSize(renderer, &w, &h) or w < 0 or h < 0) return null;
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    fn present(ctx: *anyopaque, frame: platform.RgbaFrame) platform.PlatformError!void {
        const self = cast(ctx);
        if (!self.started) return error.NotStarted;
        frame.validate() catch return error.InvalidFrame;
        const res = self.resolution orelse return error.InvalidResolution;
        if (frame.width != res.width or frame.height != res.height) return error.InvalidFrame;
        const pitch = std.math.cast(c_int, frame.stride) orelse return error.InvalidFrame;
        const renderer = self.renderer orelse return error.InvalidResolution;
        const texture = self.texture orelse return error.InvalidResolution;
        // SDL copies the rows into the texture. The backend keeps no reference to the buffer.
        if (self.texture_format == c.SDL_PIXELFORMAT_RGBA32) {
            if (!c.SDL_UpdateTexture(texture, null, frame.pixels.ptr, pitch)) return error.DeviceFailure;
        } else {
            var pixels: ?*anyopaque = null;
            var texture_pitch: c_int = 0;
            if (!c.SDL_LockTexture(texture, null, &pixels, &texture_pitch)) return error.DeviceFailure;
            const converted = c.SDL_ConvertPixels(@intCast(frame.width), @intCast(frame.height), c.SDL_PIXELFORMAT_RGBA32, frame.pixels.ptr, pitch, self.texture_format, pixels.?, texture_pitch);
            c.SDL_UnlockTexture(texture);
            if (!converted) return error.DeviceFailure;
        }
        const out = self.outputSize() orelse platform.Size{ .width = res.width, .height = res.height };
        const out_w: i32 = @intCast(@min(out.width, std.math.maxInt(i32)));
        const out_h: i32 = @intCast(@min(out.height, std.math.maxInt(i32)));
        const turned = turnsPicture(self.bare_display, out_w, out_h);
        self.picture_turned = turned;
        const dst = pictureRect(out_w, out_h, res.width, res.height, turned);
        // The bars beside a frame that does not cover the output are black. A frame that covers
        // it replaces every pixel: nothing to clear.
        const across, const down = if (turned) .{ dst.h, dst.w } else .{ dst.w, dst.h };
        if (across != @as(f32, @floatFromInt(out_w)) or down != @as(f32, @floatFromInt(out_h))) {
            _ = c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 255);
            _ = c.SDL_RenderClear(renderer);
        }
        const drawn = if (turned)
            c.SDL_RenderTextureRotated(renderer, texture, null, &dst, 90, null, c.SDL_FLIP_NONE)
        else
            c.SDL_RenderTexture(renderer, texture, null, &dst);
        if (!drawn) return error.DeviceFailure;
        _ = c.SDL_RenderPresent(renderer);
        self.frames_presented += 1;
    }

    // --- events ------------------------------------------------------------------------------

    fn pollEvents(ctx: *anyopaque, dst: []platform.Event) usize {
        const self = cast(ctx);
        const n = self.poll(dst);
        if (self.event_log) |w| {
            // A full log is only a diagnostic. It never causes the loss of an event for the game.
            for (dst[0..n]) |ev| eventlog.writeEvent(ev, w) catch {};
        }
        return n;
    }

    fn poll(self: *SdlBackend, dst: []platform.Event) usize {
        var n: usize = 0;
        while (n < dst.len and self.pending_next < self.pending.items.len) : (self.pending_next += 1) {
            dst[n] = self.pending.items[self.pending_next];
            n += 1;
        }
        if (self.pending_next == self.pending.items.len and self.pending_next != 0) {
            self.pending.clearRetainingCapacity();
            self.pending_next = 0;
        }
        if (!self.started) return n;
        var ev: c.SDL_Event = undefined;
        while (n < dst.len and c.SDL_PollEvent(&ev)) {
            var out: [max_events_per_sdl_event]platform.Event = undefined;
            const count = self.translate(&ev, &out);
            for (out[0..count]) |e| {
                if (n < dst.len) {
                    dst[n] = e;
                    n += 1;
                } else {
                    // Only a multi-event translation can overflow. Keep the rest in order.
                    self.pending.append(self.allocator, e) catch {};
                }
            }
        }
        // The transport's events follow the devices' (the order between the two is free).
        if (self.transport) |t| {
            if (n < dst.len) n += t.poll(dst[n..], self.elapsedNs());
        }
        return n;
    }

    /// Translates one SDL event into zero or more project events. A text input can split into
    /// several events. `out` needs room for `max_events_per_sdl_event` events.
    fn translate(self: *SdlBackend, ev: *const c.SDL_Event, out: []platform.Event) usize {
        const payload: platform.Event.Payload = switch (ev.type) {
            c.SDL_EVENT_QUIT => .quit,
            c.SDL_EVENT_WINDOW_FOCUS_GAINED => blk: {
                self.keyboard_focused = true;
                break :blk .focus_gained;
            },
            c.SDL_EVENT_WINDOW_FOCUS_LOST => blk: {
                const was_focused = self.keyboard_focused;
                self.keyboard_focused = false;
                // The pointer goes back to the desktop with the focus.
                self.setCapture(false);
                if (!was_focused) return 0;
                break :blk .focus_lost;
            },
            c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => .{ .drawable_resized = self.outputSize() orelse .{
                .width = @intCast(@max(ev.window.data1, 0)),
                .height = @intCast(@max(ev.window.data2, 0)),
            } },
            c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => blk: {
                // SDL releases held keys before it queues the window's focus loss. Report the
                // loss first, so these synthetic releases cannot commit a drag or a stroke.
                // Injected events without a window are kept.
                if (ev.key.windowID != 0 and self.window != null and
                    (!self.keyboard_focused or c.SDL_GetKeyboardFocus() != self.window))
                {
                    if (!self.keyboard_focused) return 0;
                    self.keyboard_focused = false;
                    break :blk .focus_lost;
                }
                // Ctrl+F10 is the host's chord, and the game never sees it. It moves the pointer
                // between the desktop and the game.
                if (keyFromScancode(ev.key.scancode) == .f10 and (ev.key.mod & c.SDL_KMOD_CTRL) != 0) {
                    if (ev.key.down) self.setCapture(!self.captured);
                    return 0;
                }
                const key: platform.Event.KeyEvent = .{ .key = keyFromScancode(ev.key.scancode), .repeat = ev.key.repeat };
                break :blk if (ev.key.down) .{ .key_down = key } else .{ .key_up = key };
            },
            c.SDL_EVENT_TEXT_INPUT => {
                const t = self.eventTimeNs(ev.common.timestamp);
                const text: []const u8 = if (ev.text.text) |p| std.mem.span(p) else "";
                return splitText(text, t, out);
            },
            c.SDL_EVENT_MOUSE_MOTION => blk: {
                if (self.relative_wanted and !self.captured) return 0;
                const motion = self.pageMotion(wholePixels(ev.motion.xrel), wholePixels(ev.motion.yrel));
                const at = self.pagePoint(wholePixels(ev.motion.x), wholePixels(ev.motion.y));
                break :blk .{ .mouse_motion = .{ .dx = motion.dx, .dy = motion.dy, .x = at.x, .y = at.y } };
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => blk: {
                // A click while the desktop has the pointer captures the pointer. The game does
                // not get this click.
                if (self.swallow_button_up and !ev.button.down) {
                    self.swallow_button_up = false;
                    return 0;
                }
                if (!self.captured and self.relative_wanted and ev.button.down) {
                    self.setCapture(true);
                    self.swallow_button_up = true;
                    return 0;
                }
                const at = self.pagePoint(wholePixels(ev.button.x), wholePixels(ev.button.y));
                const button: platform.Event.MouseButtonEvent = .{ .button = mouseButton(ev.button.button), .x = at.x, .y = at.y };
                break :blk if (ev.button.down) .{ .mouse_button_down = button } else .{ .mouse_button_up = button };
            },
            c.SDL_EVENT_MOUSE_WHEEL => blk: {
                // SDL's whole steps, its fractions of a step (smooth scrolling) gathered.
                const sign: i32 = if (ev.wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED) -1 else 1;
                break :blk .{ .mouse_wheel = .{ .dx = ev.wheel.integer_x * sign, .dy = ev.wheel.integer_y * sign } };
            },
            // A joystick SDL has no gamepad mapping for (a Mega Drive pad, say) gets the generic
            // one (`genericMapping`), and is opened as a gamepad: SDL tells nothing more of it.
            // One it maps comes as GAMEPAD_ADDED.
            c.SDL_EVENT_JOYSTICK_ADDED => blk: {
                const instance = ev.jdevice.which;
                if (c.SDL_IsGamepad(instance)) return 0;
                if (!addGenericMapping(instance)) return 0;
                const id = self.openController(instance) orelse return 0;
                break :blk .{ .controller_added = id };
            },
            c.SDL_EVENT_GAMEPAD_ADDED => blk: {
                // Opened already (with the generic mapping): not twice.
                if (c.SDL_GetGamepadFromID(ev.gdevice.which) != null) return 0;
                const id = self.openController(ev.gdevice.which) orelse return 0;
                break :blk .{ .controller_added = id };
            },
            c.SDL_EVENT_GAMEPAD_REMOVED => blk: {
                self.closeController(ev.gdevice.which);
                break :blk .{ .controller_removed = controllerId(ev.gdevice.which) };
            },
            c.SDL_EVENT_GAMEPAD_BUTTON_DOWN, c.SDL_EVENT_GAMEPAD_BUTTON_UP => blk: {
                const button: platform.Event.ControllerButtonEvent = .{ .controller = controllerId(ev.gbutton.which), .button = @fromBackingInt(ev.gbutton.button) };
                break :blk if (ev.gbutton.down) .{ .controller_button_down = button } else .{ .controller_button_up = button };
            },
            c.SDL_EVENT_GAMEPAD_AXIS_MOTION => .{ .controller_axis = .{ .controller = controllerId(ev.gaxis.which), .axis = @fromBackingInt(ev.gaxis.axis), .value = ev.gaxis.value } },
            else => return 0,
        };
        out[0] = .{ .time_ns = self.eventTimeNs(ev.common.timestamp), .payload = payload };
        return 1;
    }

    /// Packs UTF-8 `text` into `TextInput` events of at most 8 bytes. It splits only between code
    /// points. Returns the number of events written to `out`.
    pub fn splitText(text: []const u8, time_ns: u64, out: []platform.Event) usize {
        var i: usize = 0;
        var count: usize = 0;
        while (i < text.len and count < out.len) {
            var chunk: platform.Event.TextInput = .{};
            while (i < text.len) {
                const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
                const len = @min(@as(usize, seq), text.len - i);
                if (chunk.len + len > chunk.bytes.len) break;
                @memcpy(chunk.bytes[chunk.len..][0..len], text[i..][0..len]);
                chunk.len += @intCast(len);
                i += len;
            }
            out[count] = .{ .time_ns = time_ns, .payload = .{ .text_input = chunk } };
            count += 1;
        }
        return count;
    }

    /// Gives the joystick `instance` the generic gamepad mapping, from its GUID and its counts of
    /// axes, buttons and hats. False when SDL refuses it.
    fn addGenericMapping(instance: c.SDL_JoystickID) bool {
        const joystick = c.SDL_OpenJoystick(instance) orelse return false;
        defer c.SDL_CloseJoystick(joystick);
        var guid: [33]u8 = undefined;
        c.SDL_GUIDToString(c.SDL_GetJoystickGUIDForID(instance), &guid, guid.len);
        var buf: [max_mapping]u8 = undefined;
        const mapping = genericMapping(&buf, std.mem.sliceTo(&guid, 0), @intCast(@max(c.SDL_GetNumJoystickAxes(joystick), 0)), @intCast(@max(c.SDL_GetNumJoystickButtons(joystick), 0)), c.SDL_GetNumJoystickHats(joystick) > 0);
        if (c.SDL_AddGamepadMapping(mapping.ptr) < 0) return false;
        std.log.info("the joystick {s} has no gamepad mapping: the generic one ({s})", .{ guid[0..32], mapping });
        return true;
    }

    fn controllerId(instance: c.SDL_JoystickID) platform.ControllerId {
        return @fromBackingInt(@as(u32, instance));
    }

    /// Opens the gamepad `instance` and returns its id.
    fn openController(self: *SdlBackend, instance: c.SDL_JoystickID) ?platform.ControllerId {
        const handle = c.SDL_OpenGamepad(instance) orelse return null;
        const joystick = c.SDL_GetGamepadJoystick(handle) orelse {
            c.SDL_CloseGamepad(handle);
            return null;
        };
        var o: Opened = .{ .handle = handle, .instance = c.SDL_GetJoystickID(joystick) };
        // Its model: SDL's GUID (the same for every pad of the model); its name: the device's
        // (not a mapping's, which the generic one names "generic gamepad").
        c.SDL_GUIDToString(c.SDL_GetJoystickGUID(joystick), &o.model, o.model.len);
        const name = if (c.SDL_GetJoystickName(joystick)) |n| std.mem.span(n) else "";
        o.name_len = @intCast(@min(name.len, o.name.len));
        @memcpy(o.name[0..o.name_len], name[0..o.name_len]);
        self.controllers.append(self.allocator, o) catch {
            c.SDL_CloseGamepad(handle);
            return null;
        };
        return controllerId(o.instance);
    }

    /// An open controller: SDL's handle and instance, its GUID's text and its name.
    const Opened = struct {
        handle: *c.SDL_Gamepad,
        instance: c.SDL_JoystickID,
        model: [33]u8 = @splat(0),
        name: [64]u8 = @splat(0),
        name_len: u8 = 0,
    };

    fn controllerInfo(ctx: *anyopaque, id: platform.ControllerId) ?platform.ControllerInfo {
        const self = cast(ctx);
        for (self.controllers.items) |*o| if (controllerId(o.instance) == id) {
            return .{ .model = std.mem.sliceTo(&o.model, 0), .name = o.name[0..o.name_len] };
        };
        return null;
    }

    fn closeController(self: *SdlBackend, instance: c.SDL_JoystickID) void {
        for (self.controllers.items, 0..) |o, i| {
            if (o.instance == instance) {
                _ = self.controllers.swapRemove(i);
                c.SDL_CloseGamepad(o.handle);
                return;
            }
        }
    }

    // --- audio -------------------------------------------------------------------------------

    fn audioOpen(ctx: *anyopaque, requested: platform.AudioFormat) platform.PlatformError!platform.AudioFormat {
        const self = cast(ctx);
        if (!self.started) return error.NotStarted;
        if (!self.capabilities.audio) return error.Unsupported;
        if (requested.channels == 0 or requested.sample_rate == 0 or requested.sample_rate > std.math.maxInt(c_int)) return error.Unsupported;
        self.closeAudio();
        const device = c.SDL_OpenAudioDevice(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, null);
        if (device == 0) {
            std.log.err("SDL_OpenAudioDevice failed: {s}", .{c.SDL_GetError()});
            return error.DeviceFailure;
        }
        var device_spec: c.SDL_AudioSpec = undefined;
        if (!c.SDL_GetAudioDeviceFormat(device, &device_spec, null) or device_spec.freq <= 0) {
            std.log.err("SDL_GetAudioDeviceFormat failed: {s}", .{c.SDL_GetError()});
            c.SDL_CloseAudioDevice(device);
            return error.DeviceFailure;
        }
        // The device's own rate is taken (the game resamples, SDL does not), not its channels:
        // the stream mixes the game's down or up to a surround device's (WASAPI reports a 5.1 or
        // 7.1 output's own layout, and the game plays stereo only).
        const spec: c.SDL_AudioSpec = .{ .format = c.SDL_AUDIO_S16, .channels = requested.channels, .freq = device_spec.freq };
        const stream = c.SDL_CreateAudioStream(&spec, &device_spec) orelse {
            std.log.err("SDL_CreateAudioStream failed: {s}", .{c.SDL_GetError()});
            c.SDL_CloseAudioDevice(device);
            return error.DeviceFailure;
        };
        if (!c.SDL_BindAudioStream(device, stream)) {
            std.log.err("SDL_BindAudioStream failed: {s}", .{c.SDL_GetError()});
            c.SDL_DestroyAudioStream(stream);
            c.SDL_CloseAudioDevice(device);
            return error.DeviceFailure;
        }
        const format: platform.AudioFormat = .{ .channels = requested.channels, .sample_rate = @intCast(device_spec.freq) };
        self.audio = .{
            .stream = stream,
            .device = device,
            .format = format,
            .bytes_per_frame = @as(u32, requested.channels) * @sizeOf(i16),
            .capacity_frames = if (self.audio_capacity_frames != 0) self.audio_capacity_frames else format.sample_rate,
        };
        _ = c.SDL_ResumeAudioStreamDevice(stream);
        return format;
    }

    fn queuedFrames(self: *const SdlBackend) u64 {
        const stream = self.audio.stream orelse return 0;
        return @as(u64, @intCast(@max(c.SDL_GetAudioStreamQueued(stream), 0))) / self.audio.bytes_per_frame;
    }

    fn audioQueue(ctx: *anyopaque, samples: []const i16) platform.PlatformError!usize {
        const self = cast(ctx);
        const stream = self.audio.stream orelse return error.DeviceFailure;
        const channels: usize = self.audio.format.channels;
        const offered = samples.len / channels;
        const room = self.audio.capacity_frames -| self.queuedFrames();
        const accepted: usize = @intCast(@min(offered, room));
        if (accepted == 0) return 0;
        const bytes: c_int = @intCast(accepted * self.audio.bytes_per_frame);
        if (!c.SDL_PutAudioStreamData(stream, samples.ptr, bytes)) return error.DeviceFailure;
        self.audio.accepted_frames += accepted;
        return accepted;
    }

    /// `played` counts the frames that the device took from the stream. Discarded frames are not
    /// counted.
    fn audioStatus(ctx: *anyopaque) platform.AudioStatus {
        const self = cast(ctx);
        const stream = self.audio.stream orelse return .{};
        const queued = self.queuedFrames();
        const paused = c.SDL_AudioStreamDevicePaused(stream);
        return .{
            .queued_frames = queued,
            .played_frames = self.audio.accepted_frames -| self.audio.discarded_frames -| queued,
            .running = !paused,
            .suspended = paused,
        };
    }

    fn audioClear(ctx: *anyopaque) void {
        const self = cast(ctx);
        const stream = self.audio.stream orelse return;
        _ = c.SDL_LockAudioStream(stream);
        self.audio.discarded_frames += self.queuedFrames();
        _ = c.SDL_ClearAudioStream(stream);
        _ = c.SDL_UnlockAudioStream(stream);
    }

    fn audioClose(ctx: *anyopaque) void {
        cast(ctx).closeAudio();
    }

    fn closeAudio(self: *SdlBackend) void {
        if (self.audio.stream) |stream| c.SDL_DestroyAudioStream(stream);
        if (self.audio.device != 0) c.SDL_CloseAudioDevice(self.audio.device);
        self.audio = .{};
    }

    // --- capture -------------------------------------------------------------------------

    /// Requests relative mode. A `capture_changed` event reports the state that SDL really
    /// reached, also when the request failed.
    fn setRelativeMouse(ctx: *anyopaque, enabled: bool) platform.PlatformError!void {
        const self = cast(ctx);
        if (!self.started) return error.NotStarted;
        self.relative_wanted = enabled;
        // SDL3's relative mode is a window's: none before the window exists.
        const granted = if (self.window) |w| c.SDL_SetWindowRelativeMouseMode(w, enabled) else !enabled;
        const actual = self.relativeMode();
        self.captured = actual;
        showCursor(!actual);
        const t = self.orderedTime(self.elapsedNs());
        self.pending.append(self.allocator, .{ .time_ns = t, .payload = .{ .capture_changed = actual } }) catch return error.OutOfMemory;
        if (!granted) return error.Unsupported;
    }

    /// The device-count scale, as a fraction. The host sets it from `--mouse-scale`.
    pub fn setMouseScale(self: *SdlBackend, num: i64, den: i64) void {
        if (num <= 0 or den <= 0) return;
        self.mouse_scale_num = num;
        self.mouse_scale_den = den;
        self.motion_residue_x = 0;
        self.motion_residue_y = 0;
    }

    /// The scale, for the line the host prints.
    pub fn mouseScaleText(self: *SdlBackend) []const u8 {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}/{d} of the device's counts", .{ self.mouse_scale_num, self.mouse_scale_den }) catch return "an unprintable scale";
        @memcpy(self.scale_text[0..text.len], text);
        self.scale_text_len = text.len;
        return self.scale_text[0..self.scale_text_len];
    }

    /// Changes the capture for the host's own chord, not for the game. It does the work of
    /// `setRelativeMouse` without the `NotStarted` contract, so an event handler can use it.
    fn setCapture(self: *SdlBackend, enabled: bool) void {
        if (!self.started or enabled == self.captured) return;
        if (self.window) |w| _ = c.SDL_SetWindowRelativeMouseMode(w, enabled);
        self.captured = self.relativeMode();
        showCursor(!self.captured);
        const t = self.orderedTime(self.elapsedNs());
        self.pending.append(self.allocator, .{ .time_ns = t, .payload = .{ .capture_changed = self.captured } }) catch {};
        self.motion_residue_x = 0;
        self.motion_residue_y = 0;
    }

    /// Whether the window has the pointer in relative mode.
    fn relativeMode(self: *const SdlBackend) bool {
        const w = self.window orelse return false;
        return c.SDL_GetWindowRelativeMouseMode(w);
    }

    fn showCursor(shown: bool) void {
        _ = if (shown) c.SDL_ShowCursor() else c.SDL_HideCursor();
    }
};

/// A position or a motion of SDL's, in fractions of a pixel, as whole pixels.
fn wholePixels(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

// --- key and button mapping ------------------------------------------------------------------

const ScancodeKey = struct { u16, platform.Key };

/// SDL scancode to project key. Every key of the `Key` enum has an entry (a test checks this), and
/// a scancode without an entry is `unknown`.
const scancode_keys = [_]ScancodeKey{
    .{ c.SDL_SCANCODE_ESCAPE, .escape },              .{ c.SDL_SCANCODE_RETURN, .enter },
    .{ c.SDL_SCANCODE_SPACE, .space },                .{ c.SDL_SCANCODE_TAB, .tab },
    .{ c.SDL_SCANCODE_BACKSPACE, .backspace },        .{ c.SDL_SCANCODE_LEFT, .left },
    .{ c.SDL_SCANCODE_RIGHT, .right },                .{ c.SDL_SCANCODE_UP, .up },
    .{ c.SDL_SCANCODE_DOWN, .down },                  .{ c.SDL_SCANCODE_HOME, .home },
    .{ c.SDL_SCANCODE_END, .end },                    .{ c.SDL_SCANCODE_PAGEUP, .page_up },
    .{ c.SDL_SCANCODE_PAGEDOWN, .page_down },         .{ c.SDL_SCANCODE_INSERT, .insert },
    .{ c.SDL_SCANCODE_DELETE, .delete },              .{ c.SDL_SCANCODE_LSHIFT, .left_shift },
    .{ c.SDL_SCANCODE_RSHIFT, .right_shift },         .{ c.SDL_SCANCODE_LCTRL, .left_ctrl },
    .{ c.SDL_SCANCODE_RCTRL, .right_ctrl },           .{ c.SDL_SCANCODE_LALT, .left_alt },
    .{ c.SDL_SCANCODE_RALT, .right_alt },             .{ c.SDL_SCANCODE_A, .a },
    .{ c.SDL_SCANCODE_B, .b },                        .{ c.SDL_SCANCODE_C, .c },
    .{ c.SDL_SCANCODE_D, .d },                        .{ c.SDL_SCANCODE_E, .e },
    .{ c.SDL_SCANCODE_F, .f },                        .{ c.SDL_SCANCODE_G, .g },
    .{ c.SDL_SCANCODE_H, .h },                        .{ c.SDL_SCANCODE_I, .i },
    .{ c.SDL_SCANCODE_J, .j },                        .{ c.SDL_SCANCODE_K, .k },
    .{ c.SDL_SCANCODE_L, .l },                        .{ c.SDL_SCANCODE_M, .m },
    .{ c.SDL_SCANCODE_N, .n },                        .{ c.SDL_SCANCODE_O, .o },
    .{ c.SDL_SCANCODE_P, .p },                        .{ c.SDL_SCANCODE_Q, .q },
    .{ c.SDL_SCANCODE_R, .r },                        .{ c.SDL_SCANCODE_S, .s },
    .{ c.SDL_SCANCODE_T, .t },                        .{ c.SDL_SCANCODE_U, .u },
    .{ c.SDL_SCANCODE_V, .v },                        .{ c.SDL_SCANCODE_W, .w },
    .{ c.SDL_SCANCODE_X, .x },                        .{ c.SDL_SCANCODE_Y, .y },
    .{ c.SDL_SCANCODE_Z, .z },                        .{ c.SDL_SCANCODE_0, .digit_0 },
    .{ c.SDL_SCANCODE_1, .digit_1 },                  .{ c.SDL_SCANCODE_2, .digit_2 },
    .{ c.SDL_SCANCODE_3, .digit_3 },                  .{ c.SDL_SCANCODE_4, .digit_4 },
    .{ c.SDL_SCANCODE_5, .digit_5 },                  .{ c.SDL_SCANCODE_6, .digit_6 },
    .{ c.SDL_SCANCODE_7, .digit_7 },                  .{ c.SDL_SCANCODE_8, .digit_8 },
    .{ c.SDL_SCANCODE_9, .digit_9 },                  .{ c.SDL_SCANCODE_F1, .f1 },
    .{ c.SDL_SCANCODE_F2, .f2 },                      .{ c.SDL_SCANCODE_F3, .f3 },
    .{ c.SDL_SCANCODE_F4, .f4 },                      .{ c.SDL_SCANCODE_F5, .f5 },
    .{ c.SDL_SCANCODE_F6, .f6 },                      .{ c.SDL_SCANCODE_F7, .f7 },
    .{ c.SDL_SCANCODE_F8, .f8 },                      .{ c.SDL_SCANCODE_F9, .f9 },
    .{ c.SDL_SCANCODE_F10, .f10 },                    .{ c.SDL_SCANCODE_F11, .f11 },
    .{ c.SDL_SCANCODE_F12, .f12 },                    .{ c.SDL_SCANCODE_MINUS, .minus },
    .{ c.SDL_SCANCODE_EQUALS, .equals },              .{ c.SDL_SCANCODE_COMMA, .comma },
    .{ c.SDL_SCANCODE_PERIOD, .period },              .{ c.SDL_SCANCODE_SLASH, .slash },
    .{ c.SDL_SCANCODE_SEMICOLON, .semicolon },        .{ c.SDL_SCANCODE_APOSTROPHE, .apostrophe },
    .{ c.SDL_SCANCODE_GRAVE, .grave },                .{ c.SDL_SCANCODE_LEFTBRACKET, .left_bracket },
    .{ c.SDL_SCANCODE_RIGHTBRACKET, .right_bracket }, .{ c.SDL_SCANCODE_BACKSLASH, .backslash },
    .{ c.SDL_SCANCODE_KP_PLUS, .keypad_plus },        .{ c.SDL_SCANCODE_KP_MINUS, .keypad_minus },
    // The keypad's Enter is Enter, and its other keys are the keys that they double with Num Lock
    // off: 0 is Insert, the period Delete, and 8, 2, 4 and 6 the arrows. The digits that a text
    // field takes arrive as text input. Change this when the game reads the keypad differently.
    .{ c.SDL_SCANCODE_KP_ENTER, .enter },             .{ c.SDL_SCANCODE_KP_0, .insert },
    .{ c.SDL_SCANCODE_KP_PERIOD, .delete },           .{ c.SDL_SCANCODE_KP_8, .up },
    .{ c.SDL_SCANCODE_KP_2, .down },                  .{ c.SDL_SCANCODE_KP_4, .left },
    .{ c.SDL_SCANCODE_KP_6, .right },                 .{ c.SDL_SCANCODE_KP_7, .home },
    .{ c.SDL_SCANCODE_KP_9, .page_up },               .{ c.SDL_SCANCODE_KP_1, .end },
    .{ c.SDL_SCANCODE_KP_3, .page_down },
};

const key_table: [c.SDL_SCANCODE_COUNT]platform.Key = blk: {
    var table: [c.SDL_SCANCODE_COUNT]platform.Key = @splat(.unknown);
    for (scancode_keys) |entry| table[entry[0]] = entry[1];
    break :blk table;
};

pub fn keyFromScancode(scancode: u32) platform.Key {
    return if (scancode < key_table.len) key_table[scancode] else .unknown;
}

/// SDL numbers buttons from 1. The project's enum starts at `left = 0`, in the same order.
pub fn mouseButton(sdl_button: u8) platform.MouseButton {
    return @fromBackingInt(sdl_button -| 1);
}

// --- tests -----------------------------------------------------------------------------------

/// Picks SDL's video driver whatever the environment says, on every platform: SDL reads the
/// driver from its hint, and a hint of override priority wins over the environment variable.
fn useVideoDriver(name: [*:0]const u8) void {
    _ = c.SDL_SetHintWithPriority(c.SDL_HINT_VIDEO_DRIVER, name, c.SDL_HINT_OVERRIDE);
}

/// The tests run without a display or a sound card.
fn useDummyDrivers() void {
    useVideoDriver("dummy");
    _ = c.SDL_SetHintWithPriority(c.SDL_HINT_AUDIO_DRIVER, "dummy", c.SDL_HINT_OVERRIDE);
}

fn startedBackend(scale: u32) !SdlBackend {
    useDummyDrivers();
    var backend = try SdlBackend.init(std.testing.allocator, .{ .title = "sorz test", .initial_window_scale = scale });
    backend.force_software_renderer = true;
    return backend;
}

/// Reads the whole output of the renderer as RGBA32 rows of `width * 4` bytes.
fn readBack(backend: *SdlBackend, dst: []u8, width: u32) !void {
    const renderer = backend.renderer orelse return error.NoRenderer;
    const read = c.SDL_RenderReadPixels(renderer, null) orelse return error.ReadBackFailed;
    defer c.SDL_DestroySurface(read);
    const rgba = c.SDL_ConvertSurface(read, c.SDL_PIXELFORMAT_RGBA32) orelse return error.ReadBackFailed;
    defer c.SDL_DestroySurface(rgba);
    const row = width * 4;
    const rows: usize = @intCast(rgba.*.h);
    const pitch: usize = @intCast(rgba.*.pitch);
    const pixels: [*]const u8 = @ptrCast(rgba.*.pixels orelse return error.ReadBackFailed);
    if (@as(usize, @intCast(rgba.*.w)) != width or rows * row > dst.len) return error.ReadBackFailed;
    for (0..rows) |y| @memcpy(dst[y * row ..][0..row], pixels[y * pitch ..][0..row]);
}

fn patternByte(x: u32, y: u32, channel: u32) u8 {
    return switch (channel) {
        0 => @truncate(x * 40 + 3),
        1 => @truncate(y * 70 + 5),
        2 => @truncate((x ^ y) * 90 + 7),
        else => 255,
    };
}

/// The longest generic mapping: the GUID, the name, and each button's, axis' and hat's part.
const max_mapping = 512;

/// The generic gamepad mapping of a joystick SDL has none for (SDL's mapping format: the GUID, a
/// name, then each gamepad part and the joystick's input that gives it): its buttons in turn A, B,
/// X, Y, the shoulders, the sticks' clicks, BACK and START (START the tenth, the generic pads'
/// usual, or the last of fewer), then GUIDE; its axes the left stick then the right, then the
/// triggers; its first hat the d-pad. The player binds the game's buttons to whichever it has in
/// the settings' INPUT CONFIGURATION.
fn genericMapping(buf: *[max_mapping]u8, guid: []const u8, axes: usize, buttons: usize, hat: bool) [:0]const u8 {
    const in_turn = [_][]const u8{ "a", "b", "x", "y", "leftshoulder", "rightshoulder", "leftstick", "rightstick", "back" };
    const axis_names = [_][]const u8{ "leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger" };
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print("{s},generic gamepad,", .{guid}) catch unreachable;
    const start = if (buttons >= 10) 9 else buttons -| 1;
    var next: usize = 0;
    for (0..@min(buttons, 11)) |b| {
        const name = if (b == start) "start" else if (b == 10) "guide" else blk: {
            if (next == in_turn.len) continue;
            next += 1;
            break :blk in_turn[next - 1];
        };
        w.print("{s}:b{d},", .{ name, b }) catch unreachable;
    }
    for (axis_names[0..@min(axes, axis_names.len)], 0..) |name, a| w.print("{s}:a{d},", .{ name, a }) catch unreachable;
    if (hat) w.writeAll("dpup:h0.1,dpright:h0.2,dpdown:h0.4,dpleft:h0.8,") catch unreachable;
    const n = w.buffered().len;
    buf[n] = 0;
    return buf[0..n :0];
}

test "the generic mapping: a Mega Drive pad's ten buttons and three axes; a small pad's last button START" {
    var buf: [max_mapping]u8 = undefined;
    try std.testing.expectEqualStrings("03001a0da30c00002400000011010000,generic gamepad,a:b0,b:b1,x:b2,y:b3,leftshoulder:b4," ++
        "rightshoulder:b5,leftstick:b6,rightstick:b7,back:b8,start:b9,leftx:a0,lefty:a1,rightx:a2,", genericMapping(&buf, "03001a0da30c00002400000011010000", 3, 10, false));
    try std.testing.expectEqualStrings("g,generic gamepad,a:b0,b:b1,x:b2,start:b3,leftx:a0,lefty:a1,dpup:h0.1,dpright:h0.2,dpdown:h0.4,dpleft:h0.8,", genericMapping(&buf, "g", 2, 4, true));
    try std.testing.expectEqualStrings("g,generic gamepad,", genericMapping(&buf, "g", 0, 0, false));
    // Many buttons: GUIDE the eleventh, none past it.
    try std.testing.expect(std.mem.endsWith(u8, genericMapping(&buf, "g", 8, 16, true), "back:b8,start:b9,guide:b10,leftx:a0,lefty:a1,rightx:a2,righty:a3,lefttrigger:a4,righttrigger:a5,dpup:h0.1,dpright:h0.2,dpdown:h0.4,dpleft:h0.8,"));
}

test "every named key has a scancode" {
    inline for (@typeInfo(platform.Key).@"enum".field_names) |name| {
        const key: platform.Key = @field(platform.Key, name);
        if (key == .unknown) continue;
        var found = false;
        for (scancode_keys) |entry| {
            if (entry[1] == key) found = true;
        }
        if (!found) {
            std.debug.print("key {s} has no scancode\n", .{name});
            return error.UnmappedKey;
        }
    }
    try std.testing.expectEqual(platform.Key.a, keyFromScancode(4));
    try std.testing.expectEqual(platform.Key.enter, keyFromScancode(88));
    try std.testing.expectEqual(platform.Key.unknown, keyFromScancode(57)); // caps lock
    try std.testing.expectEqual(platform.Key.unknown, keyFromScancode(100_000));
    try std.testing.expectEqual(platform.MouseButton.left, mouseButton(c.SDL_BUTTON_LEFT));
    try std.testing.expectEqual(platform.MouseButton.x2, mouseButton(c.SDL_BUTTON_X2));
}

test "the picture turned a quarter on a bare display taller than wide alone, as large as fits" {
    const turns = SdlBackend.turnsPicture;
    try std.testing.expect(turns(true, 480, 640));
    try std.testing.expect(!turns(true, 640, 480));
    try std.testing.expect(!turns(false, 600, 900));
    try std.testing.expect(!turns(false, 1920, 1080));
    // The RG ARC's 480 by 640: the 320 by 224 picture at twice its size, 448 across once turned,
    // centred (its rectangle before the turn about the output's centre).
    const rect = SdlBackend.pictureRect;
    try std.testing.expectEqual(c.SDL_FRect{ .x = -80, .y = 96, .w = 640, .h = 448 }, rect(480, 640, 320, 224, true));
    // Upright: the letterbox as before.
    try std.testing.expectEqual(c.SDL_FRect{ .x = 0, .y = 16, .w = 640, .h = 448 }, rect(640, 480, 320, 224, false));
}

test "fitting: window size and letterbox rectangle" {
    const fit = SdlBackend.fitWindowSize;
    try std.testing.expectEqual(platform.Size{ .width = 960, .height = 600 }, fit(320, 200, 3, .{ .width = 1024, .height = 768 }));
    try std.testing.expectEqual(platform.Size{ .width = 640, .height = 400 }, fit(320, 200, 3, .{ .width = 800, .height = 600 }));
    try std.testing.expectEqual(platform.Size{ .width = 320, .height = 200 }, fit(320, 200, 3, .{ .width = 100, .height = 100 }));
    try std.testing.expectEqual(platform.Size{ .width = 320, .height = 200 }, fit(320, 200, 0, null));
    try std.testing.expectEqual(platform.Size{ .width = 1280, .height = 800 }, fit(320, 200, 4, null));
    // A very large scale is clamped, so the multiplication does not overflow.
    const capped = fit(1024, 768, std.math.maxInt(u32), null);
    try std.testing.expectEqual(1024 * SdlBackend.max_window_scale, capped.width);

    const rect = SdlBackend.fitRect;
    try std.testing.expectEqual(c.SDL_Rect{ .x = 0, .y = 0, .w = 640, .h = 400 }, rect(640, 400, 320, 200));
    try std.testing.expectEqual(c.SDL_Rect{ .x = 0, .y = 100, .w = 640, .h = 400 }, rect(640, 600, 320, 200));
    try std.testing.expectEqual(c.SDL_Rect{ .x = 160, .y = 0, .w = 320, .h = 200 }, rect(640, 200, 320, 200));
    try std.testing.expectEqual(c.SDL_Rect{ .x = 0, .y = 0, .w = 0, .h = 0 }, rect(0, 200, 320, 200));
    try std.testing.expectEqual(@as(u64, 1_500_000_000), SdlBackend.counterToNs(1500, 1000));
    try std.testing.expectEqual(@as(u64, 3_000_000_000), SdlBackend.counterToNs(3_000_000_000, 1_000_000_000));
}

test "text input splits between code points into 8-byte chunks" {
    var out: [SdlBackend.max_events_per_sdl_event]platform.Event = undefined;
    // "héllo wörld": 13 bytes; 'é' and 'ö' are two bytes each.
    const n = SdlBackend.splitText("héllo wörld", 7, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("héllo w", out[0].payload.text_input.slice());
    try std.testing.expectEqualStrings("örld", out[1].payload.text_input.slice());
    try std.testing.expectEqual(@as(u64, 7), out[1].time_ns);
    try std.testing.expectEqual(@as(usize, 0), SdlBackend.splitText("", 0, &out));

    // The worst case that SDL can deliver: 31 bytes that pack five to a chunk. The translation
    // buffer holds eight events for this case, so no event is lost.
    const worst = "a\u{10000}a\u{10000}a\u{10000}a\u{10000}a\u{10000}a\u{10000}a";
    try std.testing.expectEqual(@as(usize, 31), worst.len);
    const chunks = SdlBackend.splitText(worst, 0, &out);
    try std.testing.expect(chunks <= SdlBackend.max_events_per_sdl_event);
    var seen: usize = 0;
    for (out[0..chunks]) |e| seen += e.payload.text_input.len;
    try std.testing.expectEqual(worst.len, seen);
}

test "present honours channel order and stride and retains nothing" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    try std.testing.expectEqual(@as(u64, 0), p.nowNs());
    try std.testing.expectError(error.NotStarted, p.setResolution(8, 6));
    const caps = try p.start();
    try std.testing.expect(caps.video);
    try p.setResolution(8, 6);
    try std.testing.expect(backend.software);
    // The software renderer sets PRESENTVSYNC but does not wait for a display. The host must not
    // treat it as paced.
    try std.testing.expect(!backend.vsync);
    try std.testing.expectEqual(platform.Size{ .width = 8, .height = 6 }, backend.outputSize().?);
    // The software renderer's texture has the window's format: the frame is converted into it.
    try std.testing.expectEqual(c.SDL_GetWindowPixelFormat(backend.window.?), backend.texture_format);
    try std.testing.expect(backend.texture_format != c.SDL_PIXELFORMAT_RGBA32);

    // Rows of 8 pixels, padded to a 40-byte stride. The padding holds a marker that must not
    // reach the screen.
    const stride = 40;
    var pixels: [6 * stride]u8 = @splat(0xEE);
    var y: u32 = 0;
    while (y < 6) : (y += 1) {
        var x: u32 = 0;
        while (x < 8) : (x += 1) {
            var ch: u32 = 0;
            while (ch < 4) : (ch += 1) pixels[y * stride + x * 4 + ch] = patternByte(x, y, ch);
        }
    }
    try p.present(.{ .width = 8, .height = 6, .stride = stride, .pixels = &pixels });
    @memset(&pixels, 0);
    var back: [8 * 6 * 4]u8 = undefined;
    try readBack(&backend, &back, 8);
    y = 0;
    while (y < 6) : (y += 1) {
        var x: u32 = 0;
        while (x < 8) : (x += 1) {
            var ch: u32 = 0;
            while (ch < 4) : (ch += 1) {
                try std.testing.expectEqual(patternByte(x, y, ch), back[(y * 8 + x) * 4 + ch]);
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 1), backend.frames_presented);
    try std.testing.expectError(error.InvalidFrame, p.present(.{ .width = 8, .height = 6, .stride = 31, .pixels = &pixels }));
    try std.testing.expectError(error.InvalidFrame, p.present(.{ .width = 4, .height = 6, .stride = 16, .pixels = &pixels }));
    try std.testing.expect(p.nowNs() > 0);
}

test "a failed mode change leaves the previous mode usable" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    _ = try p.start();
    try std.testing.expectError(error.InvalidResolution, p.setResolution(0, 6));
    try p.setResolution(8, 6);
    var small: [8 * 6 * 4]u8 = @splat(0x80);
    try p.present(.{ .width = 8, .height = 6, .stride = 32, .pixels = &small });

    backend.fail_next_texture = true;
    try std.testing.expectError(error.DeviceFailure, p.setResolution(16, 12));
    try std.testing.expectEqual(platform.Size{ .width = 8, .height = 6 }, backend.resolution.?);
    try p.present(.{ .width = 8, .height = 6, .stride = 32, .pixels = &small });
    try std.testing.expectError(error.InvalidResolution, p.setResolution(SdlBackend.max_dimension + 1, 12));

    try p.setResolution(16, 12);
    var large: [16 * 12 * 4]u8 = @splat(0x40);
    try p.present(.{ .width = 16, .height = 12, .stride = 64, .pixels = &large });
    try std.testing.expectError(error.InvalidFrame, p.present(.{ .width = 8, .height = 6, .stride = 32, .pixels = &small }));
    // The user did not resize the window, so it follows the new mode at the same scale.
    try std.testing.expectEqual(platform.Size{ .width = 16, .height = 12 }, backend.outputSize().?);
    var back: [16 * 12 * 4]u8 = undefined;
    try readBack(&backend, &back, 16);
    try std.testing.expectEqual(@as(u8, 0x40), back[0]);
    try std.testing.expectEqual(@as(u64, 3), backend.frames_presented);
}

test "a window the user resized keeps its size and letterboxes the frame" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    _ = try p.start();
    try p.setResolution(16, 12);
    // A window manager or the user resizes the window without the backend.
    _ = c.SDL_SetWindowSize(backend.window.?, 40, 40);
    try std.testing.expectEqual(platform.Size{ .width = 40, .height = 40 }, backend.outputSize().?);

    try p.setResolution(8, 6);
    try std.testing.expectEqual(platform.Size{ .width = 40, .height = 40 }, backend.outputSize().?);
    var frame: [8 * 6 * 4]u8 = @splat(0x7F);
    try p.present(.{ .width = 8, .height = 6, .stride = 32, .pixels = &frame });

    // 8x6 in a 40x40 output is 40x30 centred vertically: five black rows, then the frame.
    var back: [40 * 40 * 4]u8 = undefined;
    try readBack(&backend, &back, 40);
    try std.testing.expectEqual(@as(u8, 0), back[0]);
    try std.testing.expectEqual(@as(u8, 0), back[4 * 40 * 4]);
    try std.testing.expectEqual(@as(u8, 0x7F), back[5 * 40 * 4]);
    try std.testing.expectEqual(@as(u8, 0x7F), back[34 * 40 * 4]);
    try std.testing.expectEqual(@as(u8, 0), back[35 * 40 * 4]);
}

test "the window's mode: a scale, the whole display and back" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    _ = try p.start();
    // Before the window: the mode it opens in.
    backend.setWindowMode(2, false);
    try p.setResolution(8, 6);
    try std.testing.expectEqual(platform.Size{ .width = 16, .height = 12 }, backend.outputSize().?);
    backend.setWindowMode(3, false);
    try std.testing.expectEqual(platform.Size{ .width = 24, .height = 18 }, backend.outputSize().?);
    backend.setWindowMode(3, true);
    try std.testing.expect(c.SDL_GetWindowFlags(backend.window.?) & c.SDL_WINDOW_FULLSCREEN != 0);
    var frame: [8 * 6 * 4]u8 = @splat(0x7F);
    try p.present(.{ .width = 8, .height = 6, .stride = 32, .pixels = &frame });
    backend.setWindowMode(1, false);
    try std.testing.expect(c.SDL_GetWindowFlags(backend.window.?) & c.SDL_WINDOW_FULLSCREEN == 0);
    try std.testing.expectEqual(platform.Size{ .width = 8, .height = 6 }, backend.outputSize().?);
}

test "audio: open, bounded queue with partial acceptance, status, clear, close" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    try std.testing.expectError(error.NotStarted, p.audioOpen(.{}));
    const caps = try p.start();
    try std.testing.expect(caps.audio);
    backend.audio_capacity_frames = 1000;
    // The game's channels, at the device's own rate.
    const fmt = try p.audioOpen(.{ .channels = 2, .sample_rate = 8000 });
    try std.testing.expectEqual(@as(u8, 2), fmt.channels);
    var device_spec: c.SDL_AudioSpec = undefined;
    try std.testing.expect(c.SDL_GetAudioDeviceFormat(backend.audio.device, &device_spec, null));
    try std.testing.expectEqual(@as(u32, @intCast(device_spec.freq)), fmt.sample_rate);
    // Pause the device, so the dummy driver does not drain the queue during the count.
    _ = c.SDL_PauseAudioStreamDevice(backend.audio.stream);
    try std.testing.expect(p.audioStatus().suspended);

    const samples: [2400]i16 = @splat(0x1234); // 1200 frames offered, 1000 fit
    try std.testing.expectEqual(@as(usize, 1000), try p.audioQueue(&samples));
    try std.testing.expectEqual(@as(usize, 0), try p.audioQueue(&samples));
    var status = p.audioStatus();
    try std.testing.expectEqual(@as(u64, 1000), status.queued_frames);
    try std.testing.expectEqual(@as(u64, 0), status.played_frames);
    try std.testing.expect(!status.running);

    p.audioClear();
    status = p.audioStatus();
    try std.testing.expectEqual(@as(u64, 0), status.queued_frames);
    try std.testing.expectEqual(@as(u64, 0), status.played_frames);
    try std.testing.expectEqual(@as(usize, 300), try p.audioQueue(samples[0..600]));
    try std.testing.expectEqual(@as(u64, 300), p.audioStatus().queued_frames);

    // Let the device run. The frames that it takes are reported as played, never lost.
    _ = c.SDL_ResumeAudioStreamDevice(backend.audio.stream);
    try std.testing.expect(p.audioStatus().running);
    c.SDL_Delay(50);
    status = p.audioStatus();
    try std.testing.expectEqual(@as(u64, 300), status.queued_frames + status.played_frames);

    p.audioClose();
    try std.testing.expectError(error.DeviceFailure, p.audioQueue(&samples));
    try std.testing.expectEqual(platform.AudioStatus{}, p.audioStatus());
    try std.testing.expectError(error.Unsupported, p.audioOpen(.{ .channels = 0 }));
}

test "the event log receives every delivered event, once, in delivery order" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var log_buf: [4096]u8 = undefined;
    var log = std.Io.Writer.fixed(&log_buf);
    backend.event_log = &log;
    var p = backend.asPlatform();
    _ = try p.start();
    try p.setResolution(8, 6);
    var buf: [16]platform.Event = undefined;
    while (p.pollEvents(&buf) != 0) {} // the events from the window creation
    log.end = 0;

    p.setRelativeMouse(true) catch {};
    p.setRelativeMouse(false) catch {};
    try std.testing.expectEqual(@as(usize, 2), p.pollEvents(&buf));
    try std.testing.expectEqual(@as(usize, 0), p.pollEvents(&buf));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log.buffered(), "\n"), '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());
    try std.testing.expect(std.mem.indexOf(u8, first, "\"kind\":\"capture_changed\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, second, "\"captured\":false}"));
}

test "relative mouse requests report the actual capture state" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    try std.testing.expectError(error.NotStarted, p.setRelativeMouse(true));
    _ = try p.start();
    try p.setResolution(8, 6);
    var buf: [8]platform.Event = undefined;
    _ = p.pollEvents(&buf); // discard the events from the window creation
    const granted = if (p.setRelativeMouse(true)) true else |err| blk: {
        try std.testing.expectEqual(error.Unsupported, err);
        break :blk false;
    };
    try std.testing.expectEqual(@as(usize, 1), p.pollEvents(&buf));
    try std.testing.expectEqual(platform.Event.Kind.capture_changed, std.meta.activeTag(buf[0].payload));
    try std.testing.expectEqual(granted, buf[0].payload.capture_changed);
    try std.testing.expectEqual(backend.relativeMode(), buf[0].payload.capture_changed);
    p.setRelativeMouse(false) catch {};
    try std.testing.expectEqual(@as(usize, 1), p.pollEvents(&buf));
    try std.testing.expect(!buf[0].payload.capture_changed);
    try std.testing.expect(buf[0].time_ns <= p.nowNs());
}

test "translation: keys, buttons, wheel direction and timestamps" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    _ = try p.start();
    var out: [4]platform.Event = undefined;
    var ev = std.mem.zeroes(c.SDL_Event);
    ev.key.type = c.SDL_EVENT_KEY_DOWN;
    ev.key.timestamp = c.SDL_GetTicksNS();
    ev.key.down = true;
    ev.key.repeat = true;
    ev.key.scancode = c.SDL_SCANCODE_S;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.Key.s, out[0].payload.key_down.key);
    try std.testing.expect(out[0].payload.key_down.repeat);
    try std.testing.expect(out[0].time_ns <= p.nowNs());

    ev = std.mem.zeroes(c.SDL_Event);
    ev.wheel.type = c.SDL_EVENT_MOUSE_WHEEL;
    ev.wheel.y = 1;
    ev.wheel.integer_y = 1;
    ev.wheel.direction = c.SDL_MOUSEWHEEL_FLIPPED;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(@as(i32, -1), out[0].payload.mouse_wheel.dy);
    // A time stamp of 0 ms is before the backend's origin. It is clamped to the time of the
    // previous event, never earlier, so the delivery order and the time stamps agree.
    const first = out[0].time_ns;

    ev = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    ev.button.timestamp = c.SDL_GetTicksNS();
    ev.button.button = c.SDL_BUTTON_RIGHT;
    ev.button.clicks = 1;
    ev.button.x = 3;
    ev.button.y = 4;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.MouseButton.right, out[0].payload.mouse_button_up.button);
    try std.testing.expectEqual(@as(i32, 4), out[0].payload.mouse_button_up.y);
    try std.testing.expect(out[0].time_ns >= first);

    ev = std.mem.zeroes(c.SDL_Event);
    ev.text.type = c.SDL_EVENT_TEXT_INPUT;
    ev.text.text = "abcdefghi";
    try std.testing.expectEqual(@as(usize, 2), backend.translate(&ev, &out));
    try std.testing.expectEqualStrings("i", out[1].payload.text_input.slice());

    ev = std.mem.zeroes(c.SDL_Event);
    ev.common.type = c.SDL_EVENT_TEXT_EDITING;
    try std.testing.expectEqual(@as(usize, 0), backend.translate(&ev, &out));
}

// The event kinds that no injected input can make on a headless server: window state, quit, and
// controller activity without a controller.
test "translation: window state, quit and controller events" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    _ = try p.start();
    try p.setResolution(8, 6);
    var out: [4]platform.Event = undefined;
    var ev = std.mem.zeroes(c.SDL_Event);

    ev.window.type = c.SDL_EVENT_WINDOW_FOCUS_GAINED;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.Event.Kind.focus_gained, std.meta.activeTag(out[0].payload));
    ev.window.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.Event.Kind.focus_lost, std.meta.activeTag(out[0].payload));
    // A size change reports the drawable, which is the area where the renderer presents.
    ev.window.type = c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED;
    ev.window.data1 = 3;
    ev.window.data2 = 5;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(backend.outputSize().?, out[0].payload.drawable_resized);
    // Window states that the game does not need are dropped, not translated.
    ev.window.type = c.SDL_EVENT_WINDOW_SHOWN;
    try std.testing.expectEqual(@as(usize, 0), backend.translate(&ev, &out));

    ev = std.mem.zeroes(c.SDL_Event);
    ev.common.type = c.SDL_EVENT_QUIT;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.Event.Kind.quit, std.meta.activeTag(out[0].payload));

    // SDL's gamepad button and axis numbers are the project's numbers (SDL3's north the project's
    // y), so no mapping table is necessary.
    ev = std.mem.zeroes(c.SDL_Event);
    ev.gbutton.type = c.SDL_EVENT_GAMEPAD_BUTTON_DOWN;
    ev.gbutton.which = 7;
    ev.gbutton.button = c.SDL_GAMEPAD_BUTTON_NORTH;
    ev.gbutton.down = true;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.ControllerButton.y, out[0].payload.controller_button_down.button);
    try std.testing.expectEqual(@as(u32, 7), @backingInt(out[0].payload.controller_button_down.controller));
    ev = std.mem.zeroes(c.SDL_Event);
    ev.gaxis.type = c.SDL_EVENT_GAMEPAD_AXIS_MOTION;
    ev.gaxis.which = 7;
    ev.gaxis.axis = c.SDL_GAMEPAD_AXIS_RIGHT_TRIGGER;
    ev.gaxis.value = -1234;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(platform.ControllerAxis.trigger_right, out[0].payload.controller_axis.axis);
    try std.testing.expectEqual(@as(i16, -1234), out[0].payload.controller_axis.value);
    // A removal reports the instance id, even when this backend has no open controller.
    ev = std.mem.zeroes(c.SDL_Event);
    ev.gdevice.type = c.SDL_EVENT_GAMEPAD_REMOVED;
    ev.gdevice.which = 7;
    try std.testing.expectEqual(@as(usize, 1), backend.translate(&ev, &out));
    try std.testing.expectEqual(@as(u32, 7), @backingInt(out[0].payload.controller_removed));
    // An addition that SDL cannot open makes no event, not an unusable id.
    ev.gdevice.type = c.SDL_EVENT_GAMEPAD_ADDED;
    ev.gdevice.which = 99;
    try std.testing.expectEqual(@as(usize, 0), backend.translate(&ev, &out));
}

// A pad SDL has no mapping for, as a virtual joystick of a Mega Drive pad's three axes and ten
// buttons: the generic mapping opens it as a gamepad, its tenth button START, its first axis the
// stick across.
test "a joystick without a gamepad mapping is opened with the generic one" {
    var backend = try startedBackend(1);
    defer backend.deinit();
    var p = backend.asPlatform();
    const caps = try p.start();
    if (!caps.controllers) return error.SkipZigTest;
    var desc = std.mem.zeroes(c.SDL_VirtualJoystickDesc);
    desc.version = @sizeOf(c.SDL_VirtualJoystickDesc);
    desc.type = c.SDL_JOYSTICK_TYPE_UNKNOWN;
    desc.naxes = 3;
    desc.nbuttons = 10;
    desc.name = "virtual pad";
    const instance = c.SDL_AttachVirtualJoystick(&desc);
    if (instance == 0) return error.SkipZigTest;
    defer _ = c.SDL_DetachVirtualJoystick(instance);
    try std.testing.expect(!c.SDL_IsGamepad(instance));
    var out: [8]platform.Event = undefined;
    var added: ?platform.ControllerId = null;
    for (0..4) |_| {
        const n = p.pollEvents(&out);
        for (out[0..n]) |e| if (e.payload == .controller_added) {
            try std.testing.expect(added == null);
            added = e.payload.controller_added;
        };
    }
    const id = added orelse return error.NoControllerAdded;
    // The platform names it: SDL's GUID its model, the device's name its name.
    const info = p.controllerInfo(id).?;
    try std.testing.expectEqual(@as(usize, 32), info.model.len);
    try std.testing.expect(info.name.len != 0);
    const handle = c.SDL_GetGamepadFromID(@backingInt(id)) orelse return error.NotOpened;
    const joystick = c.SDL_GetGamepadJoystick(handle).?;
    _ = c.SDL_SetJoystickVirtualButton(joystick, 9, true);
    _ = c.SDL_SetJoystickVirtualAxis(joystick, 0, 32767);
    c.SDL_UpdateJoysticks();
    var start = false;
    var across = false;
    for (0..4) |_| {
        const n = p.pollEvents(&out);
        for (out[0..n]) |e| switch (e.payload) {
            .controller_button_down => |b| start = start or (b.button == .start and b.controller == id),
            .controller_axis => |a| across = across or (a.axis == .left_x and a.value > 16384),
            else => {},
        };
    }
    try std.testing.expect(start and across);
}

test "a failed start leaves a backend that deinit cleans up" {
    useVideoDriver("nonexistent");
    defer useDummyDrivers();
    // The start's warning about the missing video is expected: the build would print it.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    var backend = try SdlBackend.init(std.testing.allocator, .{ .title = "no display" });
    defer backend.deinit();
    var p = backend.asPlatform();
    try std.testing.expectError(error.DeviceFailure, p.start());
    try std.testing.expect(!backend.started);
    // The attempt released every subsystem that it acquired before video failed.
    try std.testing.expectEqual(@as(u32, 0), backend.subsystems);
    var buf: [4]platform.Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), p.pollEvents(&buf));
    try std.testing.expectError(error.NotStarted, p.present(.{ .width = 1, .height = 1, .stride = 4, .pixels = &.{ 0, 0, 0, 255 } }));

    // The failure returned SDL to its initial state: the same backend starts when a driver exists.
    useDummyDrivers();
    _ = try p.start();
    backend.force_software_renderer = true;
    try p.setResolution(4, 4);
}
