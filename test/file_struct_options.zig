const std = @import("std");
const serde = @import("serde");

user_id: u64,
first_name: []const u8,

pub const serde_options = .{
    .rename = .{ .user_id = "id" },
    .rename_all = serde.NamingConvention.camel_case,
    .deny_unknown_fields = true,
};

pub fn toJson(self: @This(), allocator: std.mem.Allocator) ![]u8 {
    return serde.json.toSlice(allocator, self);
}
