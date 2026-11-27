comptime {
    // Analyze the layer roots even while the application has no runtime work.
    _ = @import("platform");
    _ = @import("core");
}

pub fn main() void {}

test "app main returns" {
    main();
}
