// The Computer Language Benchmarks Game
// https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
//
// Adapted from Christoph Bauer's nbody.c
use std::f64::consts::PI;

const SOLAR_MASS: f64 = 4.0 * PI * PI;
const DAYS_PER_YEAR: f64 = 365.24;
const DT: f64 = 0.01;
const BODIES: usize = 5;

struct Body {
    position: [f64; 3],
    velocity: [f64; 3],
    mass: f64,
}

fn dot(a: [f64; 3], b: [f64; 3]) -> f64 {
    a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
}

fn difference(a: [f64; 3], b: [f64; 3]) -> [f64; 3] {
    [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
}

fn advance(bodies: &mut [Body; BODIES]) {
    for i in 0..BODIES {
        let (head, rest) = bodies.split_at_mut(i + 1);
        let body = &mut head[i];
        let [mut vx, mut vy, mut vz] = body.velocity;
        for other in rest {
            let [dx, dy, dz] = difference(body.position, other.position);
            let dist2 = dx * dx + dy * dy + dz * dz;
            let mag = DT / (dist2 * dist2.sqrt());
            let (pull, push) = (other.mass * mag, body.mass * mag);
            vx -= dx * pull;
            vy -= dy * pull;
            vz -= dz * pull;
            other.velocity[0] += dx * push;
            other.velocity[1] += dy * push;
            other.velocity[2] += dz * push;
        }
        body.velocity = [vx, vy, vz];
        body.position[0] += vx * DT;
        body.position[1] += vy * DT;
        body.position[2] += vz * DT;
    }
}

fn energy(bodies: &[Body; BODIES]) -> f64 {
    let mut e = 0.0;
    for (i, body) in bodies.iter().enumerate() {
        e += 0.5 * body.mass * dot(body.velocity, body.velocity);
        for other in &bodies[i + 1..] {
            let d = difference(body.position, other.position);
            e -= body.mass * other.mass / dot(d, d).sqrt();
        }
    }
    e
}

fn offset_momentum(bodies: &mut [Body; BODIES]) {
    for axis in 0..3 {
        let momentum: f64 = bodies.iter().map(|body| body.velocity[axis] * body.mass).sum();
        bodies[0].velocity[axis] = -momentum / SOLAR_MASS;
    }
}

fn main() {
    let n = std::env::args().nth(1).map_or(1000, |arg| arg.parse().unwrap());
    let mut bodies = [
        // sun
        Body {
            position: [0.0; 3],
            velocity: [0.0; 3],
            mass: SOLAR_MASS,
        },
        // jupiter
        Body {
            position: [
                4.84143144246472090e+00,
                -1.16032004402742839e+00,
                -1.03622044471123109e-01,
            ],
            velocity: [
                1.66007664274403694e-03 * DAYS_PER_YEAR,
                7.69901118419740425e-03 * DAYS_PER_YEAR,
                -6.90460016972063023e-05 * DAYS_PER_YEAR,
            ],
            mass: 9.54791938424326609e-04 * SOLAR_MASS,
        },
        // saturn
        Body {
            position: [
                8.34336671824457987e+00,
                4.12479856412430479e+00,
                -4.03523417114321381e-01,
            ],
            velocity: [
                -2.76742510726862411e-03 * DAYS_PER_YEAR,
                4.99852801234917238e-03 * DAYS_PER_YEAR,
                2.30417297573763929e-05 * DAYS_PER_YEAR,
            ],
            mass: 2.85885980666130812e-04 * SOLAR_MASS,
        },
        // uranus
        Body {
            position: [
                1.28943695621391310e+01,
                -1.51111514016986312e+01,
                -2.23307578892655734e-01,
            ],
            velocity: [
                2.96460137564761618e-03 * DAYS_PER_YEAR,
                2.37847173959480950e-03 * DAYS_PER_YEAR,
                -2.96589568540237556e-05 * DAYS_PER_YEAR,
            ],
            mass: 4.36624404335156298e-05 * SOLAR_MASS,
        },
        // neptune
        Body {
            position: [
                1.53796971148509165e+01,
                -2.59193146099879641e+01,
                1.79258772950371181e-01,
            ],
            velocity: [
                2.68067772490389322e-03 * DAYS_PER_YEAR,
                1.62824170038242295e-03 * DAYS_PER_YEAR,
                -9.51592254519715870e-05 * DAYS_PER_YEAR,
            ],
            mass: 5.15138902046611451e-05 * SOLAR_MASS,
        },
    ];
    offset_momentum(&mut bodies);
    println!("{:.9}", energy(&bodies));
    for _ in 0..n {
        advance(&mut bodies);
    }
    println!("{:.9}", energy(&bodies));
}
