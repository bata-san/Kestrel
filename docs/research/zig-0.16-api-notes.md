# Zig 0.16.0 API 変更メモ(Kestrel 実装担当向け早見表)

調査日: 2026-11-27 / 対象バージョン: Zig 0.16.0 / 依頼: G3

## 結論(設計への影響)

- **公式ソースリポジトリの移転**: GitHub (`github.com/ziglang/zig`) のタグは `0.15.2` で止まっており、`0.16.0` の一次ソースは Codeberg (`https://codeberg.org/ziglang/zig/src/tag/0.16.0`) にある(`tasks/gemini/README.md` や `docs/DESIGN.md` §1.3 の参照先・同梱手順に影響)。
- **`extern` 文脈での暗黙バッキング型禁止**: 0.16.0 では、バッキング型・タグ型を明示しない `packed struct` / `packed union` / `enum` を `extern` 文脈で使うとコンパイルエラーになる(`docs/ENGINE.md` §2.9 の Vulkan ビットフラグ定義、`docs/DESIGN.md` §3 の C ABI 境界に直接影響)。
- **`std.ArrayList` の Unmanaged 化と `Allocator.VTable` の 4 関数化**: `std.ArrayList(T)` 自体が Unmanaged になり(`append(gpa, item)` / `.empty`)、`Allocator.VTable` は `remap` を含む 4 関数・`std.mem.Alignment` 引数になっている(`docs/DESIGN.md` §3.1 の自作アリーナと `src/core/` 実装に直接影響)。
- **`std.fs` / `std.Thread` 同期プリミティブの `std.Io` 統合と `os.windows` の NtDll 移行**: `std.fs` は 21 行の非推奨エイリアス群のみになり、`Mutex` / `Condition` / `WaitGroup` 等も `std.Io` へ移動、`std.os.windows` は `ntdll` ベースへ移行した(`docs/DESIGN.md` §1.3 と `AGENTS.md` の「`std` の I/O・スレッド・Windows API に依存せず `src/platform/` に自前実装する」方針の正当性を裏付け)。
- **Windows エントリポイント**: libc をリンクしない Windows 実行ファイルでは `pub fn main() !void` を書くだけで `wWinMainCRTStartup` が自動エクスポートされ、`WinMain` の定義はコンパイルエラーになる。**既定はコンソールサブシステムのまま維持**(標準出力ログ・CI 読み取りのため)し、配布用ビルドのみ `exe.subsystem = .windows;` に切り替える(`docs/DESIGN.md` §6 の Win32 プラットフォーム層に影響)。

---

## 1. `build.zig` の現行 API

Zig 0.14 以降(0.16.0 含む)では、`addExecutable` や `addTest` に直接 `root_source_file` / `target` / `optimize` を渡す旧 API は廃止され、**`root_module: *std.Build.Module` に一本化**されている(`std ソースで確認`: [lib/std/Build.zig#L770-L800](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L770-L800)、確認日: 2026-11-27)。

### 旧書き方(0.11〜0.13) vs 0.16.0 早見表

| 項目 | 古い書き方(0.11〜0.13) | 0.16.0 の正しい書き方 | 出典(確認日: 2026-11-27) |
|---|---|---|---|
| 実行ファイル作成 | `b.addExecutable(.{ .name = "app", .root_source_file = ..., .target = target, .optimize = optimize })` | `b.addExecutable(.{ .name = "app", .root_module = app_mod })` (`ExecutableOptions` は `name` と `root_module` が必須) | `std ソースで確認`: [Build.zig#L770-L800](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L770-L800) |
| 公開モジュール作成 | `b.addModule("core", .{ .source_file = ... })` | `b.addModule("core", .{ .root_source_file = b.path("src/core/root.zig"), .target = target, .optimize = optimize })` (他パッケージへ公開する場合) | `std ソースで確認`: [Build.zig#L908-L913](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L908-L913) |
| 非公開モジュール作成 | (なし / `addModule` のみ) | `b.createModule(.{ .root_source_file = b.path("..."), .target = target, .optimize = optimize, .imports = &.{} })` (パッケージ内部専用) | `std ソースで確認`: [Build.zig#L918-L920](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L918-L920), [Module.zig#L216-L230](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Module.zig#L216-L230) |
| モジュール依存追加 | `exe.addModule("core", core_mod)` | `app_mod.addImport("core", core_mod)` (または `createModule` の `.imports = &.{ .{ .name = "core", .module = core_mod } }`) | `std ソースで確認`: [Module.zig#L326-L329](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Module.zig#L326-L329) |
| 単体テスト作成 | `b.addTest(.{ .root_source_file = ..., .target = target, .optimize = optimize })` | `b.addTest(.{ .root_module = core_mod })` (`TestOptions` も `root_module: *Module` 必須) | `std ソースで確認`: [Build.zig#L858-L893](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L858-L893) |
| ターゲットと CPU 指定 | `b.standardTargetOptions(.{})` で `std.zig.CrossTarget` | `b.standardTargetOptions(.{ .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 } } })` (戻り値は `std.Build.ResolvedTarget`) | `std ソースで確認`: [Build.zig#L1407-L1417](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L1407-L1417), [Target/Query.zig#L16-L68](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Target/Query.zig#L16-L68), [Target/x86.zig#L4635](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Target/x86.zig#L4635) |
| 実行ステップ作成 | `exe.run()` | `const run_cmd = b.addRunArtifact(exe);` | `std ソースで確認`: [Build.zig#L936-L950](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L936-L950) |
| トップレベルステップ | `b.step("test", "Run unit tests")` | `const test_step = b.step("test", "Run unit tests"); test_step.dependOn(&run_tests.step);` (シグネチャ維持) | `std ソースで確認`: [Build.zig#L1355-L1370](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L1355-L1370) |
| C ヘッダ取り込み | ソース内で `@cImport({ @cInclude("foo.h"); })` (`0.16.0` で非推奨) | `build.zig` で `b.addTranslateC(.{ .root_source_file = b.path("src/c.h"), .target = target, .optimize = optimize })` → `translate_c.createModule()` を `addImport` | `std ソースで確認`: [Build.zig#L1115-L1117](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L1115-L1117), [TranslateC.zig#L22-L87](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Step/TranslateC.zig#L22-L87), [0.16.0 Release Notes (`@cImport Moving to Build System`)](https://ziglang.org/download/0.16.0/release-notes.html#cImport-Moving-to-Build-System) |

### Kestrel 向け `build.zig` 最小パターン(層依存の強制 + `x86_64_v3` + `addTranslateC`)

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
        },
    });
    const optimize = b.standardOptimizeOption(.{});

    const platform_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "platform", .module = platform_mod }},
    });
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "platform", .module = platform_mod },
            .{ .name = "core", .module = core_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "kestrel",
        .root_module = app_mod,
    });
    // 注意: exe.subsystem は既定(コンソール)のままにする。Kestrel はログを標準出力に書き CI でも読むため、
    // ここで .windows を設定するとログが見えなくなる。配布用ビルドのみオプションで .windows に切り替える。
    b.installArtifact(exe);

    const core_tests = b.addTest(.{ .root_module = core_mod });
    const run_core_tests = b.addRunArtifact(core_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_core_tests.step);
}
```

- `TranslateC.Options` は `root_source_file`、`target`、`optimize` に加え `link_libc: bool = true` を持つ(`std ソースで確認`: [TranslateC.zig#L22-L27](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Step/TranslateC.zig#L22-L27)、確認日: 2026-11-27)。
- `b.path("...")` は `std.Build.LazyPath` を返す。旧来の `.{ .path = "..." }` リテラルは廃止済み(0.13 以降)。

---

## 2. `std.mem.Allocator` の `VTable` と自作アロケータ

### 変更点(0.11〜0.13 → 0.16.0)
1. **アライメント引数の型が `u8` (`ptr_align` / `log2_buf_align`) から `std.mem.Alignment` に変更**(`std ソースで確認`: [lib/std/mem.zig#L22-L46](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/mem.zig#L22-L46)、[lib/std/mem/Allocator.zig#L22-L82](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/mem/Allocator.zig#L22-L82)、確認日: 2026-11-27)。
2. **`VTable` に `remap` が追加され、4 関数構成(`alloc` / `resize` / `remap` / `free`)になった**(`std ソースで確認`: [Allocator.zig#L22-L82](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/mem/Allocator.zig#L22-L82)、確認日: 2026-11-27)。
3. **標準の何もしないヘルパ** `Allocator.noAlloc` / `Allocator.noResize` / `Allocator.noRemap` / `Allocator.noFree` が提供されている(`std ソースで確認`: [Allocator.zig#L84-L137](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/mem/Allocator.zig#L84-L137)、確認日: 2026-11-27)。

### 正確な `VTable` シグネチャ(`std ソースで確認`)

```zig
// lib/std/mem/Allocator.zig L22-L82 (Zig 0.16.0)
pub const VTable = struct {
    alloc:  *const fn (*anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8,
    resize: *const fn (*anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool,
    remap:  *const fn (*anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8,
    free:   *const fn (*anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void,
};
```

### `std.mem.Alignment` の扱い(`std ソースで確認`: [lib/std/mem.zig#L22-L46](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/mem.zig#L22-L46))
- 定義: `pub const Alignment = enum(math.Log2Int(usize)) { @"1" = 0, @"2" = 1, @"4" = 2, @"8" = 3, @"16" = 4, @"32" = 5, @"64" = 6, _ };`
- バイト数への変換: `alignment.toByteUnits()`(`@as(usize, 1) << @intFromEnum(a)`)
- バイト数からの生成: `Alignment.fromByteUnits(n)` / 型から: `Alignment.of(T)`

### 自作アリーナアロケータの最小実装例(0.16.0)

```zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const BumpArena = struct {
    buf: []u8,
    offset: usize = 0,

    pub fn allocator(self: *BumpArena) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = Allocator.noFree,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        const align_bytes = alignment.toByteUnits();
        const aligned_off = std.mem.alignForward(usize, self.offset, align_bytes);
        const end = aligned_off + len;
        if (end > self.buf.len) return null;
        self.offset = end;
        return self.buf.ptr + aligned_off;
    }
};
```

- 補足: 標準の `std.heap.ArenaAllocator` は 0.16.0 でスレッドセーフかつロックフリーになり、`std.heap.ThreadSafeAllocator` は削除された([0.16.0 Release Notes](https://ziglang.org/download/0.16.0/release-notes.html#heapArenaAllocator-Becomes-Thread-Safe-and-Lock-Free), [ThreadSafe Allocator Removed](https://ziglang.org/download/0.16.0/release-notes.html#heapThreadSafe-Allocator-Removed)、確認日: 2026-11-27)。

---

## 3. `std.ArrayList` / `ArrayListUnmanaged`・`std.HashMap` 系の現行 API

0.16.0 では「アロケータを持たない Unmanaged 版」への一本化が大きく進んだ([0.16.0 Release Notes (`Migration to "Unmanaged" Containers`)](https://ziglang.org/download/0.16.0/release-notes.html#Migration-to-Unmanaged-Containers)、確認日: 2026-11-27)。

### `ArrayList` 系(`std ソースで確認`: [lib/std/std.zig#L49-L59](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/std.zig#L49-L59), [lib/std/array_list.zig#L569-L632](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/array_list.zig#L569-L632), [L902-L906](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/array_list.zig#L902-L906))

| 項目 | 古い書き方(0.11〜0.14) | 0.16.0 の正しい書き方 | 備考 |
|---|---|---|---|
| 型宣言 | `std.ArrayList(T)` (Managed) / `std.ArrayListUnmanaged(T)` | **`std.ArrayList(T)` が Unmanaged 本体**(`array_list.Aligned(T, null)`) | `std.ArrayListUnmanaged` は非推奨エイリアス(`std.zig` L59) |
| 空初期化 | `std.ArrayList(T).init(gpa)` または `.{}` | `var list: std.ArrayList(T) = .empty;` | `.{}` のデフォルト初期化は非推奨(`array_list.zig` L569) |
| 容量指定初期化 | `try std.ArrayList(T).initCapacity(gpa, n)` | `var list = try std.ArrayList(T).initCapacity(gpa, n);` | `initCapacity` は維持(`array_list.zig` L604) |
| 要素追加 | `try list.append(item)` | `try list.append(gpa, item);` | 毎回 `gpa: Allocator` を渡す(`array_list.zig` L903) |
| 解放 | `list.deinit()` | `list.deinit(gpa);` | `gpa` を渡す(`array_list.zig` L623) |

### `HashMap` / `ArrayHashMap` 系(`std ソースで確認`: [lib/std/std.zig#L1-L18](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/std.zig#L1-L18), [lib/std/hash_map.zig#L46-L52](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L46-L52), [L542-L547](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L542-L547), [L1020-L1024](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L1020-L1024))

| コンテナ | 0.16.0 での状態と現行 API | 出典(確認日: 2026-11-27) |
|---|---|---|
| `std.AutoHashMapUnmanaged(K, V)` / `std.HashMapUnmanaged(...)` | 推奨。初期化は `var m: std.AutoHashMapUnmanaged(K, V) = .empty;`(`. {}` は非推奨)、追加は `try m.put(gpa, k, v);`、解放は `m.deinit(gpa);` | `std ソースで確認`: [hash_map.zig#L50-L52](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L50-L52), [L542-L547](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L542-L547), [L1020-L1024](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L1020-L1024) |
| `std.AutoHashMap(K, V)` / `std.HashMap(...)` | 0.16.0 では Managed 版が残存(`init(gpa)` / `put(k, v)` / `deinit()`)。ただし将来の削減方針を考えると新規コードは Unmanaged 推奨 | `std ソースで確認`: [hash_map.zig#L46-L48](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L46-L48), [L322-L324](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/hash_map.zig#L322-L324) |
| `ArrayHashMap` / `AutoArrayHashMap` / `StringArrayHashMap` | **削除**。`std.array_hash_map.Custom` / `std.array_hash_map.Auto` / `std.array_hash_map.String`(いずれも Unmanaged)へ移行 | [0.16.0 Release Notes (`Migration to "Unmanaged" Containers`)](https://ziglang.org/download/0.16.0/release-notes.html#Migration-to-Unmanaged-Containers) |
| `PriorityQueue` / `PriorityDequeue` | Allocator フィールドを削除し Unmanaged 化 | [0.16.0 Release Notes](https://ziglang.org/download/0.16.0/release-notes.html#Migration-to-Unmanaged-Containers) |

---

## 4. `std.Io` の概要と「Kestrel で使ってはいけない `std` API」一覧

### `std.Io` の概要
0.16.0 では、ブロッキングや非決定性を伴う処理(ファイル I/O、ネットワーク、時刻、乱数エントロピー、プロセス、同期プリミティブ、非同期タスク)がすべて **`std.Io` インターフェース**の配下へ移設された([0.16.0 Release Notes (`I/O as an Interface`)](https://ziglang.org/download/0.16.0/release-notes.html#IO-as-an-Interface)、確認日: 2026-11-27)。

- 実装は `std.Io.Threaded`(スレッドベース、完成・テスト済み)、`std.Io.Evented`(スタックフルコルーチン、WIP・実験的)、`std.Io.Uring` など。
- `main` に `init: std.process.Init`("Juicy Main")または `init: std.process.Init.Minimal` を受け取る形が導入され、環境変数やプロセス引数もグローバルではなく `init` 経由のみになった([Juicy Main](https://ziglang.org/download/0.16.0/release-notes.html#Juicy-Main), [Environment Variables](https://ziglang.org/download/0.16.0/release-notes.html#Environment-Variables-and-Process-Arguments-Become-Non-Global)、確認日: 2026-11-27)。

### Kestrel で「使ってはいけない / 消えた・変わった」API 一覧
`AGENTS.md` の規約により、Kestrel はスレッド・I/O・ファイル・時間・仮想メモリ・Windows API をすべて `src/platform/` に自前実装する。以下は Codex が旧知識で呼び出しやすく、0.16.0 で削除・改名・`std.Io` 依存になった API である。

| 領域 | 旧 API(使用禁止・削除/移動済み) | 0.16.0 での状況 | Kestrel での扱い | 出典(確認日: 2026-11-27) |
|---|---|---|---|---|
| `std.fs` | `std.fs.cwd()`, `std.fs.Dir`, `std.fs.File`, `openFileAbsolute`, `getAppDataDir` | `lib/std/fs.zig` は 21 行のみに縮小(`path`/`max_path_bytes` 等も非推奨)。本体は `std.Io.Dir` / `std.Io.File` へ移動、`getAppDataDir` は削除 | 使わず `src/platform/` の Win32 API を使う | `std ソースで確認`: [lib/std/fs.zig#L1-L21](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/fs.zig#L1-L21), [Release Notes](https://ziglang.org/download/0.16.0/release-notes.html#fsgetAppDataDir-Removed) |
| `std.io` | `std.io.GenericReader`, `AnyReader`, `FixedBufferStream`, `std.io.getStdOut()` | `std.io` → `std.Io` に改名し旧 Reader/Writer/FixedBufferStream を削除(`std.Io.Reader.fixed` / `std.Io.Writer.fixed` へ) | メモリバッファ上の整形以外で `std.Io` を使わない | [Release Notes (`Io: delete GenericReader...`)](https://ziglang.org/download/0.16.0/release-notes.html#Io-delete-GenericReader-AnyReader-FixedBufferStream) |
| `std.Thread` | `std.Thread.Pool`, `Mutex`, `Condition`, `RwLock`, `ResetEvent`, `Semaphore`, `WaitGroup`, `Futex`, `std.once` | `Pool` と `std.once` は削除。同期プリミティブ 7 種は `std.Io` へ移動(一部は改名・関数化。下表参照)。残存する `Thread.setName(self, io, name)` も `io: std.Io` を要求 | スレッド・同期は `src/platform/` で Win32 API(または `std.atomic`)を直接使う | `std ソースで確認`: [lib/std/Thread.zig#L16-L380](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Thread.zig#L16-L380), [lib/std/Io.zig#L1552-L1576](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Io.zig#L1552-L1576), [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.posix` | 中間ラッパ全般(`mlock*` 等)、`PROT.READ \| PROT.WRITE` | 大半の中間関数を削除(`std.Io` か `std.posix.system` へ二分化)。`mlock*` は `std.process.lockMemory*` へ移動、`PROT` は構造体フラグ化 | Windows 向けでは使わない。将来 Linux 層でも `std.posix` の中間層には依存しない | [posix and os.windows removals](https://ziglang.org/download/0.16.0/release-notes.html#posix-and-oswindows-removals), [Memory Locking](https://ziglang.org/download/0.16.0/release-notes.html#Memory-Locking-and-Protection-API-Moved-to-process) |
| `std.os.windows` | `kernel32` ベースの各種ラッパ、`ws2_32.dll` 依存 API | 標準ライブラリ全体が `ntdll` 直接呼び出しに移行し、多くの中間ラッパを削除(`kernel32` 残存は `CreateProcessW` のみ) | `std.os.windows` に依存せず、`src/platform/` で必要な Win32 関数を `extern "kernel32"` / `"user32"` で自前宣言する | [Completed Migration to NtDll](https://ziglang.org/download/0.16.0/release-notes.html#Completed-Migration-to-NtDll), [Windows Networking](https://ziglang.org/download/0.16.0/release-notes.html#Windows-Networking-Without-ws2_32dll) |
| `std.process` / `std.os` | `std.os.environ`, `std.process.getCwd`, `std.process.getCwdAlloc` | `std.os.environ` 削除(グローバル環境変数廃止)。`getCwd*` は `std.process.currentPath*(io, ...)` に改名 | 必要なら `src/platform/` で Win32 API を呼ぶか `Init.Minimal` を受け取る | [Environment Variables](https://ziglang.org/download/0.16.0/release-notes.html#Environment-Variables-and-Process-Arguments-Become-Non-Global), [Current Directory API Renamed](https://ziglang.org/download/0.16.0/release-notes.html#Current-Directory-API-Renamed) |

#### 同期プリミティブの旧名 → 0.16.0 対応表(`std ソースで確認`)

リリースノートでは `std.Thread.Futex` → `std.Io.Futex` と記載されている箇所があるが、0.16.0 の `lib/std/Io.zig` 実ソースでは `Io` のメソッド群(`futexWait` / `futexWake` 等)になっている点に注意(確認日: 2026-11-27)。

| 旧 API (0.11〜0.15) | 0.16.0 での移行先 / 状態 | 変化の種類 | 出典 |
|---|---|---|---|
| `std.Thread.Mutex` | `std.Io.Mutex` | 名前空間移動(同名) | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.Condition` | `std.Io.Condition` | 名前空間移動(同名) | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.RwLock` | `std.Io.RwLock` | 名前空間移動(同名) | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.Semaphore` | `std.Io.Semaphore` | 名前空間移動(同名) | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.WaitGroup` | **`std.Io.Group`** | 移動 + **改名** | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.ResetEvent` | **`std.Io.Event`** | 移動 + **改名** | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |
| `std.Thread.Futex` | **`io.futexWait` / `io.futexWaitTimeout` / `io.futexWaitUncancelable` / `io.futexWake`** | 移動 + **関数化** | `std ソースで確認`: [lib/std/Io.zig#L1552-L1576](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Io.zig#L1552-L1576) |
| `std.Thread.Pool` | **削除**(`std.Io.Group.async` 等で代替) | 削除 | [Thread.Pool Removed](https://ziglang.org/download/0.16.0/release-notes.html#ThreadPool-Removed) |
| `std.once` | **削除** | 削除 | [Sync Primitives](https://ziglang.org/download/0.16.0/release-notes.html#Sync-Primitives) |

---

## 5. 言語の変更(0.15 → 0.16.0 の主要な破壊的変更)

出典はすべて [Zig 0.16.0 Release Notes (`Language Changes`)](https://ziglang.org/download/0.16.0/release-notes.html#Language-Changes)(確認日: 2026-11-27)。

### 5.1 `@Type` の削除と 8 つの個別組込み関数への置き換え
`@Type(comptime info: std.builtin.Type)` は削除され、既存の `@Vector` に加えて以下の 8 関数に置き換わった([Release Notes](https://ziglang.org/download/0.16.0/release-notes.html#Type-Replaced-with-Individual-Type-Creating-Builtin-Functions))。Kestrel の ECS チャンク生成・comptime リフレクションで直接影響する。

| 新組込み関数 | シグネチャ概要 | 主な用途 |
|---|---|---|
| `@Int` | `@Int(comptime signedness: std.builtin.Signedness, comptime bits: u16) type` | 任意ビット幅整数(`std.meta.Int` の代替) |
| `@Struct` | `@Struct(layout, BackingInt, field_names, field_types, field_attrs) type` | ECS チャンク SoA・Vulkan 記述子の自動生成 |
| `@Union` | `@Union(layout, ArgType, field_names, field_types, field_attrs) type` | タグ付き/packed union の生成 |
| `@Enum` | `@Enum(TagInt, mode, field_names, field_values) type` | コンポーネント ID・列挙型の生成 |
| `@Pointer` | `@Pointer(size, attrs, Element, sentinel) type` | ポインタ型の構築 |
| `@Fn` | `@Fn(param_types, param_attrs, ReturnType, attrs) type` | 関数型の構築 |
| `@Tuple` | `@Tuple(field_types) type` | タプル型の構築 |
| `@EnumLiteral` | `@EnumLiteral() type` | enum リテラル型 |

### 5.2 `packed struct` / `packed union` / `extern` の制約強化
- **`packed struct` / `packed union` 内のポインタフィールド禁止**: バイト境界外のポインタやメタデータ付きポインタを表現できないため禁止。必要なら `usize` に格納して `@intFromPtr` / `@ptrFromInt` を使う([Forbid Pointers in Packed Structs and Unions](https://ziglang.org/download/0.16.0/release-notes.html#Forbid-Pointers-in-Packed-Structs-and-Unions))。
- **`extern` 文脈での暗黙バッキング型・暗黙タグ型の禁止(重要)**: `enum { a, b }` や `packed struct { a: u4, b: u4 }` のように整数型を省略した型は、`extern struct` / `extern fn` / `export` に使えない。**必ず `enum(u32)`、`packed struct(u32)`、`packed union(u32)` のように明示する**([Forbid Enum and Packed Types with Implicit Backing Types in Extern Contexts](https://ziglang.org/download/0.16.0/release-notes.html#Forbid-Enum-and-Packed-Types-with-Implicit-Backing-Types-in-Extern-Contexts))。
- **`packed union` の未使用ビット禁止 & 明示バッキング整数許可**: `packed union(u16)` のようにバッキング整数を明示できるようになり、全フィールドの `@bitSizeOf` がバッキング整数と一致することが必須になった([Forbid Unused Bits in Packed Unions](https://ziglang.org/download/0.16.0/release-notes.html#Forbid-Unused-Bits-in-Packed-Unions), [Allow Explicit Backing Integers on Packed Unions](https://ziglang.org/download/0.16.0/release-notes.html#Allow-Explicit-Backing-Integers-on-Packed-Unions))。

### 5.3 `@Vector` の変更(数学ライブラリ・SIMD ホットパスに重要)
- **実行時インデックス禁止**: `vec[i]`(`i` が実行時値)はコンパイルエラー。配列へ暗黙変換してから添字アクセスする([Forbid Runtime Vector Indexes](https://ziglang.org/download/0.16.0/release-notes.html#Forbid-Runtime-Vector-Indexes))。
  ```zig
  // NG (0.16.0 でエラー): const x = vec[i];
  // OK:
  const arr: [4]f32 = vec;
  const x = arr[i];
  ```
- **配列とベクタ間のメモリ上強制変換の廃止**: `@ptrCast` による配列メモリ ↔ ベクタメモリの変換ではなく値変換(coercion)を使う。また `anyerror![4]i32` から `anyerror!@Vector(4, i32)` への変換は先にエラーをアンラップする必要がある([Vectors and Arrays No Longer Support In-Memory Coercion](https://ziglang.org/download/0.16.0/release-notes.html#Vectors-and-Arrays-No-Longer-Support-In-Memory-Coercion))。

### 5.4 その他 0.15 → 0.16.0 の主要な破壊的変更
- **ローカル変数アドレスの自明な返却を禁止**: `var x: i32 = 1234; return &x;` がコンパイルエラーになる([Forbid Trivial Local Address Returned from Functions](https://ziglang.org/download/0.16.0/release-notes.html#Forbid-Trivial-Local-Address-Returned-from-Functions))。
- **明示アライメントポインタと自然アライメントポインタの型区別**: `*align(1) u8` と `*u8` は別型として扱われる(相互に coercion は可能だが `@TypeOf` の同値比較では一致しない)([Explicitly-Aligned Pointer Types Now Distinct](https://ziglang.org/download/0.16.0/release-notes.html#Explicitly-Aligned-Pointer-Types-Now-Distinct))。
- **0 ビットタプルフィールドの暗黙 `comptime` 廃止**: `struct { void }` のフィールドの `is_comptime` が `false` になった([Zero-bit Tuple Fields No Longer Implicitly comptime](https://ziglang.org/download/0.16.0/release-notes.html#Zero-bit-Tuple-Fields-No-Longer-Implicitly-comptime))。
- **`std.builtin.subsystem` 削除・`std.zig.Subsystem` へ移動**: コンパイル時の `builtin.subsystem` は削除。`build.zig` での指定は `std.zig.Subsystem`(`.windows` / `.console` 等の小文字フィールド。旧 `Target.SubSystem` と `.Windows` 等は非推奨エイリアスとして残存)([Remove builtin.subsystem](https://ziglang.org/download/0.16.0/release-notes.html#Remove-builtinsubsystem), [Move Target.SubSystem](https://ziglang.org/download/0.16.0/release-notes.html#Move-TargetSubSystem-to-zigSubsystem-and-update-field-names))。
- **`std.mem` の `indexOf*` → `find*` 改名**: `indexOf` 系の多くが `find` 系へ改名され、`cut` 系関数が追加された([mem: introduce cut functions; rename "index of" to "find"](https://ziglang.org/download/0.16.0/release-notes.html#mem-introduce-cut-functions-rename-index-of-to-find))。

---

## 6. Windows 向けの書き方(Win32 API・呼び出し規約・エントリポイント)

### 6.1 `extern "kernel32"` 関数宣言と呼び出し規約(`callconv(.winapi)`)
0.15 以降、`std.builtin.CallingConvention` がタグ付き union に再設計され、古い `callconv(.C)`(大文字 C)や `callconv(std.os.windows.WINAPI)` は **`callconv(.c)`** / **`callconv(.winapi)`** に統一されている(`std ソースで確認`: [lib/std/builtin.zig#L125-L138](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/builtin.zig#L125-L138)、[lib/std/os/windows/kernel32.zig#L17-L28](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/os/windows/kernel32.zig#L17-L28)、確認日: 2026-11-27)。

- `.winapi` はターゲットアーキテクチャに応じて自動展開される(`x86_64` → `.x86_64_win`、`x86` → `.x86_stdcall`、`aarch64` → `.aarch64_aapcs_win`)。
- `extern "kernel32"` のように DLL 名を文字列リテラルで指定して直接宣言する(Kestrel の `src/platform/` では `VirtualAlloc` / `QueryPerformanceCounter` / `CreateWindowExW` 等をこの形式で宣言)。

```zig
// 0.16.0 の正しい Win32 関数宣言例(lib/std/os/windows/kernel32.zig L17 の形式に準拠)
pub extern "kernel32" fn VirtualAlloc(
    lpAddress: ?*anyopaque,
    dwSize: usize,
    flAllocationType: u32,
    flProtect: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn QueryPerformanceCounter(
    lpPerformanceCount: *i64,
) callconv(.winapi) i32;

// ウィンドウプロシージャ等のコールバック側も callconv(.winapi)
pub fn wndProc(hwnd: *anyopaque, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    // ...
}
```

### 6.2 `WinMain` / `wWinMain` なしでのエントリポイント
`lib/std/start.zig` の実装を確認したところ、Windows 向け(libc 未リンク)の挙動は次の通り(`std ソースで確認`: [lib/std/start.zig#L26-L50](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/start.zig#L26-L50), [L696-L702](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/start.zig#L696-L702)、確認日: 2026-11-27)。

1. **通常の `pub fn main() !void` を書くだけでよい**:
   - `WinMain` / `wWinMain` / `wWinMainCRTStartup` を宣言していない場合、`std.start` が自動的に `WinStartup` を `wWinMainCRTStartup` としてエクスポートし、そこから `root.main` を呼び出す(`start.zig` L38-L41)。
   - `main` の引数は「引数なし `pub fn main() !void`」「最小限の `pub fn main(init: std.process.Init.Minimal) !void`」「フル装備の `pub fn main(init: std.process.Init) !void`」の 3 形式が受理される(`start.zig` L696-L702)。Kestrel のように自前アロケータ・自前プラットフォーム層を使う場合は、不要な `DebugAllocator` や `Io.Threaded` を起動しない **`pub fn main() !void`** または **`pub fn main(init: std.process.Init.Minimal) !void`** が適している。
2. **`WinMain` は定義するとコンパイルエラー**:
   - `start.zig` L45 に `@compileError("WinMain not supported; declare wWinMain or main instead");` と明記されている。
3. **サブシステムの扱い(重要)**:
   - **開発・CI ビルドでは `exe.subsystem` を指定せず、既定(コンソール)のままにする**。Kestrel はログを標準出力に書き CI でもそれを読むため、既定で `.windows` にすると標準出力が見えなくなる。
   - **配布用ビルドのみ** `build.zig` のオプション等で `exe.subsystem = .windows;`(`std.zig.Subsystem`、旧 `.Windows` は非推奨エイリアス)へ切り替える(`std ソースで確認`: [lib/std/Build/Step/Compile.zig#L181](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Step/Compile.zig#L181)、確認日: 2026-11-27)。`hInstance` が必要な場合は `GetModuleHandleW(null)` で取得できる。

---

## 未確認事項

- **ReleaseFast ビルドの既定バックエンド(LLVM か x86 自前バックエンドか)**: 本調査では `build.zig` の `use_llvm: ?bool = null` のフィールド存在まで確認した([Build.zig#L776](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build.zig#L776))が、Windows x86_64 の `ReleaseFast` で既定値が `true` になるかはコンパイラ本体(`src/Compilation.zig`)の確認が必要。実機で `zig build -Doptimize=ReleaseFast` を実行するか `src/Compilation.zig` の `use_llvm` 既定値ロジックを参照して確かめること。
- **`std.Build.Step.TranslateC` の個別オプション(`defineCMacro` / `addIncludePath` 等)の全一覧**: `TranslateC.zig` の上部(`Options` と `createModule` / `addModule`)は確認したが、インクルードパスやマクロ定義メソッドの最新シグネチャは [lib/std/Build/Step/TranslateC.zig](https://codeberg.org/ziglang/zig/src/tag/0.16.0/lib/std/Build/Step/TranslateC.zig) 全体を参照して M1(VMA/Tracy 統合)前に確認すること。

---

## 設計文書への修正提案(本 PR では設計文書は未変更)

1. **`docs/DESIGN.md` §1.3 / `AGENTS.md` / `tasks/gemini/README.md`**: Zig 0.16.0 の公式リポジトリが GitHub ではなく **Codeberg (`https://codeberg.org/ziglang/zig`)** にある旨を明記する(GitHub タグは 0.15.2 まで)。
2. **`docs/ENGINE.md` §2.9**: 「ビットフラグは `packed struct`」とある箇所に、0.16.0 の規則に従い **`extern` 文脈では必ず `packed struct(u32)` / `enum(u32)` のようにバッキング型を明示する**旨を追記する。
3. **`docs/DESIGN.md` §3.1**: 自作アロケータが準拠する `std.mem.Allocator.VTable` に `remap` と `std.mem.Alignment` が必要な点、`pub fn main() !void` / `Init.Minimal` を使うことで `std.start` の暗黙 `DebugAllocator` / `Io.Threaded` 初期化を回避できる点を補足する。
