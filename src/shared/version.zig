//! Pinned toolchain versions, supplied by build.zig.
const build_versions = @import("build_versions");

/// The SDL release that the SDL host links (build.zig's `sdl_version`).
pub const sdl: []const u8 = build_versions.sdl;

/// The build's identity: the source's commit (`git describe --always`), or "unknown".
/// Network play refuses a peer of another build (DESIGN.md 9).
pub const build: []const u8 = build_versions.build;
