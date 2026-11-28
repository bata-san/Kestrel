const std = @import("std");
const builtin = @import("builtin");
const data = @import("data.zig");

/// Runtime backend selected for an upscaling / anti-aliasing request.
/// Proprietary vendor runtimes (NVIDIA Streamline/DLSS/DLAA, Intel XeSS, AMD FidelityFX DLL)
/// are loaded dynamically when placed alongside the executable or in the library search path,
/// keeping Kestrel's OSS build free of closed-source binary redistribution (see docs/research/licenses.md).
pub const ActiveBackend = enum {
    off,
    builtin_taa_cas,
    builtin_tsr_rcas,
    amd_fsr_sdk,
    nvidia_dlss_sdk,
    intel_xess_sdk,
};

const Handle = if (builtin.target.os.tag == .windows) *anyopaque else std.DynLib;

extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) i32;

pub const Probe = struct {
    requested: data.Upscaler = .taa,
    active: ActiveBackend = .builtin_taa_cas,
    dll_loaded: bool = false,
    lib: ?Handle = null,

    pub fn init(requested: data.Upscaler) Probe {
        var self: Probe = .{ .requested = requested };
        switch (requested) {
            .off => self.active = .off,
            .taa => self.active = .builtin_taa_cas,
            .fsr => {
                if (tryOpenAny(&fsr_libs)) |lib| {
                    self.lib = lib;
                    self.dll_loaded = true;
                    self.active = .amd_fsr_sdk;
                } else {
                    self.active = .builtin_tsr_rcas;
                }
            },
            .dlaa, .dlss => {
                if (tryOpenAny(&dlss_libs)) |lib| {
                    self.lib = lib;
                    self.dll_loaded = true;
                    self.active = .nvidia_dlss_sdk;
                } else {
                    self.active = .builtin_tsr_rcas;
                }
            },
            .xess => {
                if (tryOpenAny(&xess_libs)) |lib| {
                    self.lib = lib;
                    self.dll_loaded = true;
                    self.active = .intel_xess_sdk;
                } else {
                    self.active = .builtin_tsr_rcas;
                }
            },
        }
        return self;
    }

    pub fn deinit(self: *Probe) void {
        if (self.lib) |*lib| {
            if (builtin.target.os.tag == .windows) {
                _ = FreeLibrary(lib.*);
            } else {
                lib.close();
            }
            self.lib = null;
        }
    }
};

const fsr_libs = if (builtin.target.os.tag == .windows)
    [_][:0]const u8{ "ffx_fsr3upscaler_x64.dll", "amd_fidelityfx_vk.dll" }
else
    [_][:0]const u8{ "libffx_fsr3upscaler_x64.so", "libamd_fidelityfx_vk.so" };

const dlss_libs = if (builtin.target.os.tag == .windows)
    [_][:0]const u8{ "sl.interposer.dll", "nvngx_dlss.dll" }
else
    [_][:0]const u8{ "libnvidia-ngx-dlss.so", "libsl.interposer.so" };

const xess_libs = if (builtin.target.os.tag == .windows)
    [_][:0]const u8{"libxess.dll"}
else
    [_][:0]const u8{"libxess.so"};

fn tryOpenAny(names: []const [:0]const u8) ?Handle {
    for (names) |name| {
        if (builtin.target.os.tag == .windows) {
            if (LoadLibraryA(name.ptr)) |h| return h;
        } else {
            if (std.DynLib.open(name)) |lib| return lib else |_| {}
        }
    }
    return null;
}
