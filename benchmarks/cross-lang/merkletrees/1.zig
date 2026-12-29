const std = @import("std");
const Allocator = std.mem.Allocator;

const min_depth = 4;

const Node = struct {
    hash: ?i64 = null,
    value: ?i64 = null,
    left: ?*Node = null,
    right: ?*Node = null,

    fn create(gpa: Allocator, depth: u32) Allocator.Error!*Node {
        const node = try gpa.create(Node);
        node.* = if (depth == 0)
            .{ .value = 1 }
        else
            .{ .left = try create(gpa, depth - 1), .right = try create(gpa, depth - 1) };
        return node;
    }

    fn destroy(node: *Node, gpa: Allocator) void {
        if (node.left) |left| left.destroy(gpa);
        if (node.right) |right| right.destroy(gpa);
        gpa.destroy(node);
    }

    /// The node's hash, computed on first use.
    fn calHash(node: *Node) i64 {
        if (node.hash) |hash| return hash;
        const hash = node.value orelse
            (if (node.left) |left| left.calHash() else 0) + (if (node.right) |right| right.calHash() else 0);
        node.hash = hash;
        return hash;
    }

    fn check(node: *const Node) bool {
        if (node.hash == null) return false;
        if (node.value != null) return true;
        const left = node.left orelse return false;
        const right = node.right orelse return false;
        return left.check() and right.check();
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const n = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 10;

    var buffer: [1024]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file_writer.interface;

    const max_depth = @max(n, min_depth + 2);
    const stretch_depth = max_depth + 1;
    {
        const stretch = try Node.create(gpa, stretch_depth);
        defer stretch.destroy(gpa);
        const hash = stretch.calHash();
        try out.print("stretch tree of depth {d}\t root hash: {d} check: {}\n", .{ stretch_depth, hash, stretch.check() });
    }
    const long_lived = try Node.create(gpa, max_depth);
    defer long_lived.destroy(gpa);

    var depth: u32 = min_depth;
    while (depth <= max_depth) : (depth += 2) {
        const iterations = @as(u32, 1) << @intCast(max_depth - depth + min_depth);
        var sum: i64 = 0;
        for (0..iterations) |_| {
            const tree = try Node.create(gpa, depth);
            defer tree.destroy(gpa);
            sum += tree.calHash();
        }
        try out.print("{d}\t trees of depth {d}\t root hash sum: {d}\n", .{ iterations, depth, sum });
    }
    const hash = long_lived.calHash();
    try out.print("long lived tree of depth {d}\t root hash: {d} check: {}\n", .{ max_depth, hash, long_lived.check() });
    try out.flush();
}
