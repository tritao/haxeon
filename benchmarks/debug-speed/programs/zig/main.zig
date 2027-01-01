// The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
const std = @import("std");

const Particle = struct {
    id: i32,
    x: f64,
    y: f64,
    label: []const u8,
};

const iterations: i32 = 200;

fn clampValue(value: f64) f64 {
    const limit: f64 = 1000.0;
    if (value > limit)
        return limit;
    return value;
}

fn weigh(p: *const Particle, samples: *const [8]i32, i: i32) f64 {
    var snapshot = p.*;
    var window = [4]i32{ samples[0], samples[1], samples[2], samples[3] };
    var index: i32 = @mod(i, 4);
    const tag: []const u8 = "weigh";
    const raw = snapshot.x * 0.5 + @as(f64, @floatFromInt(window[@intCast(index)]));
    _ = &snapshot;
    _ = &window;
    _ = &index;
    _ = &tag;
    return clampValue(raw); // BP_FRAME
}

fn advance(p: *Particle, samples: *const [8]i32, i: i32) f64 {
    var moved = p.*;
    moved.x = moved.x + 0.25;
    moved.y = moved.y + 0.5;
    const gain = weigh(&moved, samples, i);
    p.x = moved.x;
    p.y = moved.y;
    return gain;
}

fn simulate(p: *Particle, samples: *const [8]i32, i: i32) f64 {
    const gain = advance(p, samples, i);
    const bonus = gain * 0.5;
    return bonus;
}

pub fn main() void {
    var particle = Particle{ .id = 7, .x = 1.0, .y = 2.0, .label = "probe" };
    const samples = [8]i32{ 3, 1, 4, 1, 5, 9, 2, 6 };
    const name: []const u8 = "debug-speed";
    var total: f64 = 0.0;
    var count: i32 = 0;
    var step: i32 = 0;
    while (step < iterations) : (step += 1) {
        const delta = simulate(&particle, &samples, step); // BP_LOOP
        total = total + delta;
        count = count + 1;
        const squared = count * count;
        const odd = @rem(squared, 2) == 1;
        _ = odd;
    }
    std.debug.print("{s} {d} {d}\n", .{ name, count, total });
}
