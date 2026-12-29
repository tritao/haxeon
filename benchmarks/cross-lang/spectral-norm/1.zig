const std = @import("std");

fn evalA(i: usize, j: usize) f64 {
    return 1.0 / @as(f64, @floatFromInt((i + j) * (i + j + 1) / 2 + i + 1));
}

fn timesU(u: []const f64, au: []f64) void {
    for (au, 0..) |*out, i| {
        var sum: f64 = 0.0;
        for (u, 0..) |x, j| sum += evalA(i, j) * x;
        out.* = sum;
    }
}

fn transposeTimesU(u: []const f64, au: []f64) void {
    for (au, 0..) |*out, i| {
        var sum: f64 = 0.0;
        for (u, 0..) |x, j| sum += evalA(j, i) * x;
        out.* = sum;
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const n = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 100;

    const u = try arena.alloc(f64, n);
    const v = try arena.alloc(f64, n);
    const w = try arena.alloc(f64, n);
    @memset(u, 1.0);
    for (0..10) |_| {
        timesU(u, w);
        transposeTimesU(w, v);
        timesU(v, w);
        transposeTimesU(w, u);
    }
    var vbv: f64 = 0.0;
    var vv: f64 = 0.0;
    for (u, v) |a, b| {
        vbv += a * b;
        vv += b * b;
    }

    var buffer: [64]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try file_writer.interface.print("{d:.9}\n", .{@sqrt(vbv / vv)});
    try file_writer.interface.flush();
}
