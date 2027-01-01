// The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
#![allow(unused_variables, non_snake_case)]

#[derive(Clone, Copy)]
struct Particle {
    id: i32,
    x: f64,
    y: f64,
    label: &'static str,
}

const ITERATIONS: i32 = 200;

fn clampValue(value: f64) -> f64 {
    let limit = 1000.0;
    if value > limit {
        return limit;
    }
    value
}

fn weigh(p: &Particle, samples: &[i32; 8], i: i32) -> f64 {
    let snapshot = *p;
    let window: [i32; 4] = [samples[0], samples[1], samples[2], samples[3]];
    let index = i % 4;
    let tag = "weigh";
    let raw = snapshot.x * 0.5 + window[index as usize] as f64;
    clampValue(raw) // BP_FRAME
}

fn advance(p: &mut Particle, samples: &[i32; 8], i: i32) -> f64 {
    let mut moved = *p;
    moved.x = moved.x + 0.25;
    moved.y = moved.y + 0.5;
    let gain = weigh(&moved, samples, i);
    p.x = moved.x;
    p.y = moved.y;
    gain
}

fn simulate(p: &mut Particle, samples: &[i32; 8], i: i32) -> f64 {
    let gain = advance(p, samples, i);
    let bonus = gain * 0.5;
    bonus
}

fn main() {
    let mut particle = Particle { id: 7, x: 1.0, y: 2.0, label: "probe" };
    let samples: [i32; 8] = [3, 1, 4, 1, 5, 9, 2, 6];
    let name = "debug-speed";
    let mut total = 0.0;
    let mut count: i32 = 0;
    for step in 0..ITERATIONS {
        let delta = simulate(&mut particle, &samples, step); // BP_LOOP
        total = total + delta;
        count = count + 1;
        let squared = count * count;
        let odd = squared % 2 == 1;
    }
    println!("{} {} {}", name, count, total);
}
