fn eval_a(i: usize, j: usize) -> f64 {
    1.0 / ((i + j) * (i + j + 1) / 2 + i + 1) as f64
}

fn times_u(u: &[f64], au: &mut [f64]) {
    for (i, out) in au.iter_mut().enumerate() {
        *out = u.iter().enumerate().map(|(j, x)| eval_a(i, j) * x).sum();
    }
}

fn transpose_times_u(u: &[f64], au: &mut [f64]) {
    for (i, out) in au.iter_mut().enumerate() {
        *out = u.iter().enumerate().map(|(j, x)| eval_a(j, i) * x).sum();
    }
}

fn main() {
    let n = std::env::args().nth(1).map_or(100, |arg| arg.parse().unwrap());
    let mut u = vec![1.0; n];
    let mut v = vec![0.0; n];
    let mut w = vec![0.0; n];
    for _ in 0..10 {
        times_u(&u, &mut w);
        transpose_times_u(&w, &mut v);
        times_u(&v, &mut w);
        transpose_times_u(&w, &mut u);
    }
    let vbv: f64 = u.iter().zip(&v).map(|(a, b)| a * b).sum();
    let vv: f64 = v.iter().map(|b| b * b).sum();
    println!("{:.9}", (vbv / vv).sqrt());
}
