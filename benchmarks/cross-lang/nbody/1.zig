// The Computer Language Benchmarks Game
// https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
//
// Adapted from Christoph Bauer's nbody.c
const std = @import("std");

const solar_mass = 4.0 * std.math.pi * std.math.pi;
const days_per_year = 365.24;
const dt = 0.01;

const Body = struct {
    position: [3]f64,
    velocity: [3]f64,
    mass: f64,
};

fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn difference(a: [3]f64, b: [3]f64) [3]f64 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn advance(bodies: []Body) void {
    for (bodies, 0..) |*body, i| {
        var vx, var vy, var vz = body.velocity;
        for (bodies[i + 1 ..]) |*other| {
            const dx, const dy, const dz = difference(body.position, other.position);
            const dist2 = dx * dx + dy * dy + dz * dz;
            const mag = dt / (dist2 * @sqrt(dist2));
            const pull = other.mass * mag;
            const push = body.mass * mag;
            vx -= dx * pull;
            vy -= dy * pull;
            vz -= dz * pull;
            other.velocity[0] += dx * push;
            other.velocity[1] += dy * push;
            other.velocity[2] += dz * push;
        }
        body.velocity = .{ vx, vy, vz };
        body.position[0] += vx * dt;
        body.position[1] += vy * dt;
        body.position[2] += vz * dt;
    }
}

fn energy(bodies: []const Body) f64 {
    var e: f64 = 0.0;
    for (bodies, 0..) |body, i| {
        e += 0.5 * body.mass * dot(body.velocity, body.velocity);
        for (bodies[i + 1 ..]) |other| {
            const d = difference(body.position, other.position);
            e -= body.mass * other.mass / @sqrt(dot(d, d));
        }
    }
    return e;
}

fn offsetMomentum(bodies: []Body) void {
    for (0..3) |axis| {
        var momentum: f64 = 0.0;
        for (bodies) |body| momentum += body.velocity[axis] * body.mass;
        bodies[0].velocity[axis] = -momentum / solar_mass;
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const n = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 1000;

    var buffer: [256]u8 = undefined;
    var file_writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file_writer.interface;

    var bodies = [_]Body{
        // sun
        .{
            .position = .{
                0.0,
                0.0,
                0.0,
            },
            .velocity = .{
                0.0,
                0.0,
                0.0,
            },
            .mass = solar_mass,
        },
        // jupiter
        .{
            .position = .{
                4.84143144246472090e+00,
                -1.16032004402742839e+00,
                -1.03622044471123109e-01,
            },
            .velocity = .{
                1.66007664274403694e-03 * days_per_year,
                7.69901118419740425e-03 * days_per_year,
                -6.90460016972063023e-05 * days_per_year,
            },
            .mass = 9.54791938424326609e-04 * solar_mass,
        },
        // saturn
        .{
            .position = .{
                8.34336671824457987e+00,
                4.12479856412430479e+00,
                -4.03523417114321381e-01,
            },
            .velocity = .{
                -2.76742510726862411e-03 * days_per_year,
                4.99852801234917238e-03 * days_per_year,
                2.30417297573763929e-05 * days_per_year,
            },
            .mass = 2.85885980666130812e-04 * solar_mass,
        },
        // uranus
        .{
            .position = .{
                1.28943695621391310e+01,
                -1.51111514016986312e+01,
                -2.23307578892655734e-01,
            },
            .velocity = .{
                2.96460137564761618e-03 * days_per_year,
                2.37847173959480950e-03 * days_per_year,
                -2.96589568540237556e-05 * days_per_year,
            },
            .mass = 4.36624404335156298e-05 * solar_mass,
        },
        // neptune
        .{
            .position = .{
                1.53796971148509165e+01,
                -2.59193146099879641e+01,
                1.79258772950371181e-01,
            },
            .velocity = .{
                2.68067772490389322e-03 * days_per_year,
                1.62824170038242295e-03 * days_per_year,
                -9.51592254519715870e-05 * days_per_year,
            },
            .mass = 5.15138902046611451e-05 * solar_mass,
        },
    };
    offsetMomentum(&bodies);
    try out.print("{d:.9}\n", .{energy(&bodies)});
    for (0..n) |_| advance(&bodies);
    try out.print("{d:.9}\n", .{energy(&bodies)});
    try out.flush();
}
