const std = @import("std");
const builtin = @import("builtin");

pub const Handle = *anyopaque;
pub const EntryFn = *const fn (?*anyopaque) callconv(.winapi) u32;
pub const infinite: u32 = 0xffff_ffff;
pub const max_cpu_sets: usize = 256;

const relation_processor_core: u32 = 0;
const cpu_set_information_type_cpu_set: u32 = 0;

const SystemCpuSetInformation = extern struct {
    size: u32,
    info_type: u32,
    id: u32,
    group: u16,
    logical_processor_index: u8,
    core_index: u8,
    last_level_cache_index: u8,
    numa_node_index: u8,
    efficiency_class: u8,
    all_flags: u8,
    scheduling_class: u32,
    allocation_tag: u64,
};

const SystemLogicalProcessorInformationExHeader = extern struct {
    relationship: u32,
    size: u32,
};

extern "kernel32" fn CreateThread(
    attributes: ?*anyopaque,
    stack_size: usize,
    start_address: EntryFn,
    parameter: ?*anyopaque,
    creation_flags: u32,
    thread_id: ?*u32,
) callconv(.winapi) ?Handle;
extern "kernel32" fn WaitForSingleObject(handle: Handle, timeout_ms: u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) Handle;
extern "kernel32" fn SetThreadDescription(thread: Handle, description: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn SetThreadSelectedCpuSets(thread: Handle, cpu_set_ids: ?[*]const u32, cpu_set_id_count: u32) callconv(.winapi) i32;
extern "kernel32" fn GetSystemCpuSetInformation(
    information: ?[*]u8,
    buffer_length: u32,
    returned_length: *u32,
    process: ?Handle,
    flags: u32,
) callconv(.winapi) i32;
extern "kernel32" fn GetLogicalProcessorInformationEx(
    relationship_type: u32,
    buffer: ?[*]u8,
    returned_length: *u32,
) callconv(.winapi) i32;
extern "kernel32" fn SwitchToThread() callconv(.winapi) i32;

extern "api-ms-win-core-synch-l1-2-0" fn WaitOnAddress(
    address: *const anyopaque,
    compare_address: *const anyopaque,
    address_size: usize,
    timeout_ms: u32,
) callconv(.winapi) i32;
extern "api-ms-win-core-synch-l1-2-0" fn WakeByAddressSingle(address: *const anyopaque) callconv(.winapi) void;
extern "api-ms-win-core-synch-l1-2-0" fn WakeByAddressAll(address: *const anyopaque) callconv(.winapi) void;

pub const Thread = struct {
    handle: Handle,
    id: u32,

    /// Wait for the thread to exit and close its OS handle.
    pub fn join(self: *Thread) void {
        if (builtin.target.os.tag != .windows) return;
        _ = WaitForSingleObject(self.handle, infinite);
        _ = CloseHandle(self.handle);
        self.* = undefined;
    }

    /// Assign a UTF-8 name to this thread for debuggers and profilers.
    pub fn setName(self: Thread, name: []const u8) void {
        setNameHandle(self.handle, name);
    }

    /// Pin or prefer this thread on the specified Windows CPU set IDs.
    pub fn setSelectedCpuSets(self: Thread, cpu_set_ids: []const u32) bool {
        return setSelectedCpuSetsHandle(self.handle, cpu_set_ids);
    }
};

pub const CpuTopology = struct {
    physical_cores: u32 = 1,
    logical_cores: u32 = 1,
    is_hybrid: bool = false,
    p_core_count: u32 = 1,
    p_core_cpu_sets: [max_cpu_sets]u32 = @splat(0),
    p_core_cpu_set_count: u32 = 0,

    pub fn pCoreCpuSets(self: *const CpuTopology) []const u32 {
        return self.p_core_cpu_sets[0..self.p_core_cpu_set_count];
    }
};

pub fn spawn(entry: EntryFn, arg: ?*anyopaque, stack_size: usize) error{ UnsupportedPlatform, SpawnFailed }!Thread {
    if (builtin.target.os.tag != .windows) return error.UnsupportedPlatform;
    var id: u32 = 0;
    const handle = CreateThread(null, stack_size, entry, arg, 0, &id) orelse return error.SpawnFailed;
    return .{ .handle = handle, .id = id };
}

pub fn join(thread: *Thread) void {
    thread.join();
}

pub fn setName(thread: Thread, name: []const u8) void {
    thread.setName(name);
}

pub fn setCurrentName(name: []const u8) void {
    if (builtin.target.os.tag != .windows) return;
    setNameHandle(GetCurrentThread(), name);
}

pub fn setSelectedCpuSets(thread: Thread, cpu_set_ids: []const u32) bool {
    return thread.setSelectedCpuSets(cpu_set_ids);
}

pub fn setCurrentSelectedCpuSets(cpu_set_ids: []const u32) bool {
    if (builtin.target.os.tag != .windows) return false;
    return setSelectedCpuSetsHandle(GetCurrentThread(), cpu_set_ids);
}

pub fn currentId() u32 {
    if (builtin.target.os.tag != .windows) return 0;
    return GetCurrentThreadId();
}

pub fn yield() void {
    if (builtin.target.os.tag != .windows) return;
    _ = SwitchToThread();
}

/// Block while `*address == *compare_address` up to `timeout_ms` (or `infinite`).
/// `address_size` must be 1, 2, 4, or 8 bytes.
pub fn waitOnAddress(address: *const anyopaque, compare_address: *const anyopaque, address_size: usize, timeout_ms: u32) bool {
    if (builtin.target.os.tag != .windows) return false;
    std.debug.assert(address_size == 1 or address_size == 2 or address_size == 4 or address_size == 8);
    return WaitOnAddress(address, compare_address, address_size, timeout_ms) != 0;
}

pub fn wakeByAddressSingle(address: *const anyopaque) void {
    if (builtin.target.os.tag != .windows) return;
    WakeByAddressSingle(address);
}

pub fn wakeByAddressAll(address: *const anyopaque) void {
    if (builtin.target.os.tag != .windows) return;
    WakeByAddressAll(address);
}

/// Query physical core count and performance-core CPU set IDs.
/// Uses GetSystemCpuSetInformation first, falling back to GetLogicalProcessorInformationEx.
pub fn queryCpuTopology() CpuTopology {
    if (builtin.target.os.tag != .windows) return .{};
    if (queryViaCpuSets()) |topo| return topo;
    if (queryViaLogicalProcessorInfo()) |physical| {
        return .{
            .physical_cores = physical,
            .logical_cores = physical,
            .is_hybrid = false,
            .p_core_count = physical,
        };
    }
    return .{};
}

fn setNameHandle(handle: Handle, name: []const u8) void {
    if (builtin.target.os.tag != .windows) return;
    var wide_buf: [128]u16 = undefined;
    var out_len: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(name);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0xFFFF) {
            if (out_len + 1 >= wide_buf.len) break;
            wide_buf[out_len] = @intCast(cp);
            out_len += 1;
        } else {
            if (out_len + 2 >= wide_buf.len) break;
            const adjusted = cp - 0x10000;
            wide_buf[out_len] = @intCast(0xD800 + (adjusted >> 10));
            wide_buf[out_len + 1] = @intCast(0xDC00 + (adjusted & 0x3FF));
            out_len += 2;
        }
    }
    wide_buf[out_len] = 0;
    _ = SetThreadDescription(handle, @ptrCast(&wide_buf));
}

fn setSelectedCpuSetsHandle(handle: Handle, cpu_set_ids: []const u32) bool {
    if (builtin.target.os.tag != .windows) return false;
    if (cpu_set_ids.len == 0) {
        return SetThreadSelectedCpuSets(handle, null, 0) != 0;
    }
    return SetThreadSelectedCpuSets(handle, cpu_set_ids.ptr, @intCast(cpu_set_ids.len)) != 0;
}

fn queryViaCpuSets() ?CpuTopology {
    var buffer: [64 * 1024]u8 align(8) = undefined;
    var returned_len: u32 = 0;
    if (GetSystemCpuSetInformation(&buffer, @intCast(buffer.len), &returned_len, null, 0) == 0) {
        return null;
    }
    if (returned_len == 0) return null;

    var min_eff: u8 = 255;
    var max_eff: u8 = 0;
    var logical_count: u32 = 0;

    // First pass: find efficiency class range and logical count.
    var offset: usize = 0;
    while (offset + @sizeOf(SystemCpuSetInformation) <= returned_len) {
        const entry: *const SystemCpuSetInformation = @ptrCast(@alignCast(&buffer[offset]));
        if (entry.size == 0) break;
        if (entry.info_type == cpu_set_information_type_cpu_set) {
            logical_count += 1;
            min_eff = @min(min_eff, entry.efficiency_class);
            max_eff = @max(max_eff, entry.efficiency_class);
        }
        offset += entry.size;
    }
    if (logical_count == 0) return null;

    // Second pass: count distinct physical cores and collect P-core CPU set IDs.
    var seen_cores: [max_cpu_sets]u32 = undefined;
    var seen_core_count: usize = 0;
    var seen_p_cores: [max_cpu_sets]u32 = undefined;
    var seen_p_core_count: usize = 0;

    var topo = CpuTopology{
        .logical_cores = logical_count,
        .is_hybrid = max_eff > min_eff,
    };

    offset = 0;
    while (offset + @sizeOf(SystemCpuSetInformation) <= returned_len) {
        const entry: *const SystemCpuSetInformation = @ptrCast(@alignCast(&buffer[offset]));
        if (entry.size == 0) break;
        if (entry.info_type == cpu_set_information_type_cpu_set) {
            const core_key: u32 = (@as(u32, entry.group) << 8) | @as(u32, entry.core_index);
            if (!containsU32(seen_cores[0..seen_core_count], core_key) and seen_core_count < seen_cores.len) {
                seen_cores[seen_core_count] = core_key;
                seen_core_count += 1;
            }
            if (entry.efficiency_class == max_eff) {
                if (!containsU32(seen_p_cores[0..seen_p_core_count], core_key) and seen_p_core_count < seen_p_cores.len) {
                    seen_p_cores[seen_p_core_count] = core_key;
                    seen_p_core_count += 1;
                }
                if (topo.p_core_cpu_set_count < max_cpu_sets) {
                    topo.p_core_cpu_sets[topo.p_core_cpu_set_count] = entry.id;
                    topo.p_core_cpu_set_count += 1;
                }
            }
        }
        offset += entry.size;
    }

    topo.physical_cores = @max(@as(u32, 1), @as(u32, @intCast(seen_core_count)));
    topo.p_core_count = @max(@as(u32, 1), @as(u32, @intCast(seen_p_core_count)));
    return topo;
}

fn queryViaLogicalProcessorInfo() ?u32 {
    var buffer: [64 * 1024]u8 align(8) = undefined;
    var returned_len: u32 = @intCast(buffer.len);
    if (GetLogicalProcessorInformationEx(relation_processor_core, &buffer, &returned_len) == 0) {
        return null;
    }
    if (returned_len == 0) return null;

    var physical_cores: u32 = 0;
    var offset: usize = 0;
    while (offset + @sizeOf(SystemLogicalProcessorInformationExHeader) <= returned_len) {
        const header: *const SystemLogicalProcessorInformationExHeader = @ptrCast(@alignCast(&buffer[offset]));
        if (header.size == 0) break;
        if (header.relationship == relation_processor_core) {
            physical_cores += 1;
        }
        offset += header.size;
    }
    return if (physical_cores > 0) physical_cores else null;
}

fn containsU32(slice: []const u32, value: u32) bool {
    for (slice) |item| {
        if (item == value) return true;
    }
    return false;
}

test "thread spawn, join, currentId, setName, and WaitOnAddress" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    const State = struct {
        signal: std.atomic.Value(u32) = .init(0),
        worker_tid: std.atomic.Value(u32) = .init(0),
    };

    const workerEntry = struct {
        fn run(arg: ?*anyopaque) callconv(.winapi) u32 {
            const state: *State = @ptrCast(@alignCast(arg.?));
            setCurrentName("kestrel-test-worker");
            state.worker_tid.store(currentId(), .release);
            state.signal.store(1, .release);
            wakeByAddressSingle(&state.signal.raw);
            return 0;
        }
    }.run;

    var state = State{};
    const main_tid = currentId();
    try testing.expect(main_tid != 0);

    var t = try spawn(workerEntry, &state, 0);
    t.setName("kestrel-test-worker-ext");

    while (state.signal.load(.acquire) == 0) {
        const expected: u32 = 0;
        _ = waitOnAddress(&state.signal.raw, &expected, @sizeOf(u32), 1000);
    }

    t.join();
    try testing.expectEqual(@as(u32, 1), state.signal.load(.acquire));
    const worker_tid = state.worker_tid.load(.acquire);
    try testing.expect(worker_tid != 0);
    try testing.expect(worker_tid != main_tid);
}

test "queryCpuTopology returns valid core counts" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    const topo = queryCpuTopology();
    try testing.expect(topo.physical_cores >= 1);
    try testing.expect(topo.logical_cores >= topo.physical_cores);
    try testing.expect(topo.p_core_count >= 1);
    try testing.expect(topo.p_core_count <= topo.physical_cores);
}
