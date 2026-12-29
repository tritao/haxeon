const std = @import("std");
const Allocator = std.mem.Allocator;

const Lcg = struct {
    seed: u32,

    fn next(lcg: *Lcg) u32 {
        lcg.seed = (lcg.seed *% 1103515245 +% 12345) % (1 << 31);
        return lcg.seed;
    }
};

const Entry = struct { key: u32, value: u32, prev: usize, next: usize };

/// The entries form a circular list by index, from the least to the most recently used; entry 0 is its sentinel.
const Lru = struct {
    size: usize,
    // The array hash map removes without tombstones, which would pile up in `AutoHashMap` under steady eviction.
    lookup: std.AutoArrayHashMapUnmanaged(u32, usize) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    fn init(gpa: Allocator, size: usize) Allocator.Error!Lru {
        var lru: Lru = .{ .size = size };
        try lru.lookup.ensureTotalCapacity(gpa, size);
        try lru.entries.ensureTotalCapacityPrecise(gpa, size + 1);
        lru.entries.appendAssumeCapacity(.{ .key = 0, .value = 0, .prev = 0, .next = 0 });
        return lru;
    }

    fn deinit(lru: *Lru, gpa: Allocator) void {
        lru.lookup.deinit(gpa);
        lru.entries.deinit(gpa);
    }

    fn unlink(lru: *Lru, index: usize) void {
        const entry = lru.entries.items[index];
        lru.entries.items[entry.prev].next = entry.next;
        lru.entries.items[entry.next].prev = entry.prev;
    }

    fn linkLast(lru: *Lru, index: usize) void {
        const last = lru.entries.items[0].prev;
        lru.entries.items[index].prev = last;
        lru.entries.items[index].next = 0;
        lru.entries.items[last].next = index;
        lru.entries.items[0].prev = index;
    }

    fn moveToEnd(lru: *Lru, index: usize) void {
        lru.unlink(index);
        lru.linkLast(index);
    }

    fn get(lru: *Lru, key: u32) ?u32 {
        const index = lru.lookup.get(key) orelse return null;
        lru.moveToEnd(index);
        return lru.entries.items[index].value;
    }

    fn put(lru: *Lru, gpa: Allocator, key: u32, value: u32) Allocator.Error!void {
        if (lru.lookup.get(key)) |index| {
            lru.entries.items[index].value = value;
            lru.moveToEnd(index);
        } else if (lru.lookup.count() == lru.size) {
            const oldest = lru.entries.items[0].next;
            _ = lru.lookup.swapRemove(lru.entries.items[oldest].key);
            lru.entries.items[oldest].key = key;
            lru.entries.items[oldest].value = value;
            try lru.lookup.put(gpa, key, oldest);
            lru.moveToEnd(oldest);
        } else {
            const index = lru.entries.items.len;
            lru.entries.appendAssumeCapacity(.{ .key = key, .value = value, .prev = 0, .next = 0 });
            try lru.lookup.put(gpa, key, index);
            lru.linkLast(index);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const size = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 100;
    const n = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else 10000;

    const modulus = size * 10;
    var rng0: Lcg = .{ .seed = 0 };
    var rng1: Lcg = .{ .seed = 1 };
    var lru = try Lru.init(gpa, size);
    defer lru.deinit(gpa);
    var hit: u32 = 0;
    var missed: u32 = 0;
    for (0..n) |_| {
        const n0 = rng0.next() % modulus;
        try lru.put(gpa, n0, n0);
        const n1 = rng1.next() % modulus;
        if (lru.get(n1) != null) hit += 1 else missed += 1;
    }

    var buffer: [64]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try file_writer.interface.print("{d}\n{d}\n", .{ hit, missed });
    try file_writer.interface.flush();
}
