const std = @import("std");
const Allocator = std.mem.Allocator;

const min_depth = 4;

const Node = struct {
    children: ?[2]*Node,

    fn create(gpa: Allocator, depth: u32) Allocator.Error!*Node {
        const node = try gpa.create(Node);
        node.children = if (depth > 0) .{ try create(gpa, depth - 1), try create(gpa, depth - 1) } else null;
        return node;
    }

    fn destroy(node: *Node, gpa: Allocator) void {
        if (node.children) |children| {
            for (children) |child| child.destroy(gpa);
        }
        gpa.destroy(node);
    }

    fn check(node: *const Node) u32 {
        const children = node.children orelse return 1;
        return 1 + children[0].check() + children[1].check();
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
        try out.print("stretch tree of depth {d}\t check: {d}\n", .{ stretch_depth, stretch.check() });
    }
    const long_lived = try Node.create(gpa, max_depth);
    defer long_lived.destroy(gpa);

    var depth: u32 = min_depth;
    while (depth <= max_depth) : (depth += 2) {
        const iterations = @as(u32, 1) << @intCast(max_depth - depth + min_depth);
        var sum: u32 = 0;
        for (0..iterations) |_| {
            const tree = try Node.create(gpa, depth);
            defer tree.destroy(gpa);
            sum += tree.check();
        }
        try out.print("{d}\t trees of depth {d}\t check: {d}\n", .{ iterations, depth, sum });
    }
    try out.print("long lived tree of depth {d}\t check: {d}\n", .{ max_depth, long_lived.check() });
    try out.flush();
}
