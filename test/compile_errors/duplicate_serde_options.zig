const std = @import("std");
const serde = @import("serde");

const T = struct {
    user_id: u64,

    pub const serde_options = .{ .rename = .{ .user_id = "id" } };
    pub const serde = .{ .rename = .{ .user_id = "legacy_id" } };
};

pub fn main() !void {
    _ = try serde.json.toSlice(std.heap.page_allocator, T{ .user_id = 1 });
}
