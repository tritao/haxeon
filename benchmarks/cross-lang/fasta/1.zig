// The Computer Language Benchmarks Game
// https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
//
// Follows fasta/1.hx: one generator, and lines collected in a byte buffer
const std = @import("std");
const Writer = std.Io.Writer;

const width = 60;
const buffer_size = (width + 1) * 1024;

const alu = "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG" ++
    "GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA" ++
    "CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT" ++
    "ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA" ++
    "GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG" ++
    "AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC" ++
    "AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA";

const Symbol = struct { code: u8, probability: f64 };

const iub = [_]Symbol{
    .{ .code = 'a', .probability = 0.27 },
    .{ .code = 'c', .probability = 0.12 },
    .{ .code = 'g', .probability = 0.12 },
    .{ .code = 't', .probability = 0.27 },
    .{ .code = 'B', .probability = 0.02 },
    .{ .code = 'D', .probability = 0.02 },
    .{ .code = 'H', .probability = 0.02 },
    .{ .code = 'K', .probability = 0.02 },
    .{ .code = 'M', .probability = 0.02 },
    .{ .code = 'N', .probability = 0.02 },
    .{ .code = 'R', .probability = 0.02 },
    .{ .code = 'S', .probability = 0.02 },
    .{ .code = 'V', .probability = 0.02 },
    .{ .code = 'W', .probability = 0.02 },
    .{ .code = 'Y', .probability = 0.02 },
};

const homo_sapiens = [_]Symbol{
    .{ .code = 'a', .probability = 0.3029549426680 },
    .{ .code = 'c', .probability = 0.1979883004921 },
    .{ .code = 'g', .probability = 0.1975473066391 },
    .{ .code = 't', .probability = 0.3015094502008 },
};

const Random = struct {
    seed: u32,

    fn next(random: *Random) f64 {
        const im = 139968;
        random.seed = (random.seed * 3877 + 29573) % im;
        return @as(f64, @floatFromInt(random.seed)) / im;
    }
};

/// Writes `n` symbols in lines; `source.fill` fills the next slice of them.
fn writeLines(out: *Writer, count: usize, source: anytype) Writer.Error!void {
    var buffer: [buffer_size]u8 = undefined;
    var len: usize = 0;
    var n = count;
    while (n > 0) {
        const line = @min(n, width);
        source.fill(buffer[len..][0..line]);
        len += line;
        buffer[len] = '\n';
        len += 1;
        if (len == buffer_size) {
            try out.writeAll(&buffer);
            len = 0;
        }
        n -= line;
    }
    try out.writeAll(buffer[0..len]);
}

const Repeat = struct {
    // The repeat is longer than a line. A second copy covers lines that wrap.
    doubled: []const u8,
    period: usize,
    offset: usize = 0,

    fn fill(repeat: *Repeat, line: []u8) void {
        @memcpy(line, repeat.doubled[repeat.offset..][0..line.len]);
        repeat.offset = (repeat.offset + line.len) % repeat.period;
    }
};

fn Choice(comptime len: usize) type {
    return struct {
        random: *Random,
        codes: [len]u8,
        limits: [len]f64,

        fn init(random: *Random, table: *const [len]Symbol) @This() {
            var choice: @This() = .{ .random = random, .codes = undefined, .limits = undefined };
            var sum: f64 = 0.0;
            for (table, &choice.codes, &choice.limits) |symbol, *code, *limit| {
                sum += symbol.probability;
                code.* = symbol.code;
                limit.* = sum;
            }
            return choice;
        }

        fn fill(choice: *@This(), line: []u8) void {
            for (line) |*out| {
                const r = choice.random.next();
                var pick: usize = 0;
                while (pick < len - 1 and r >= choice.limits[pick]) pick += 1;
                out.* = choice.codes[pick];
            }
        }
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const n = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 1000;

    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file_writer.interface;
    var random: Random = .{ .seed = 42 };

    try out.writeAll(">ONE Homo sapiens alu\n");
    var repeat: Repeat = .{ .doubled = alu ++ alu, .period = alu.len };
    try writeLines(out, n * 2, &repeat);
    try out.writeAll(">TWO IUB ambiguity codes\n");
    var ambiguity = Choice(iub.len).init(&random, &iub);
    try writeLines(out, n * 3, &ambiguity);
    try out.writeAll(">THREE Homo sapiens frequency\n");
    var frequency = Choice(homo_sapiens.len).init(&random, &homo_sapiens);
    try writeLines(out, n * 5, &frequency);
    try out.flush();
}
