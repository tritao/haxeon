// The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language.
use std::collections::HashMap;
use std::time::Instant;

struct Node {
    value: u64,
    children: Option<(Box<Node>, Box<Node>)>,
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = (self.0 * 75 + 74) % 65537;
        self.0
    }
}

fn build(rng: &mut Rng, depth: u32) -> Box<Node> {
    let value = rng.next();
    let children = if depth == 0 { None } else { Some((build(rng, depth - 1), build(rng, depth - 1))) };
    Box::new(Node { value, children })
}

fn total(node: &Node) -> u64 {
    match &node.children {
        Some((left, right)) => (node.value + total(left) + total(right)) % 1000003,
        None => node.value,
    }
}

fn update(table: &mut HashMap<u64, u64>, rng: &mut Rng, count: u64, keys: u64) {
    for _ in 0..count {
        *table.entry(rng.next() % keys).or_insert(0) += 1;
    }
}

fn lookup(table: &HashMap<u64, u64>, rng: &mut Rng, count: u64, keys: u64, start: u64) -> u64 {
    let mut checksum = start;
    for _ in 0..count {
        checksum = (checksum + table.get(&(rng.next() % keys)).copied().unwrap_or(0)) % 1000003;
    }
    checksum
}

fn main() {
    let numbers: Vec<u64> = std::env::args().skip(1).map(|text| text.parse().expect("a number")).collect();
    let (rounds, depth, operations, keys) = (numbers[0], numbers[1] as u32, numbers[2], numbers[3]);
    let retained_depth = numbers[4] as u32;
    let started = Instant::now();
    let mut rng = Rng(1);
    let mut table = HashMap::new();
    let mut checksum = 0;
    let retained = build(&mut rng, retained_depth);
    for _ in 0..rounds {
        let tree = build(&mut rng, depth);
        checksum = (checksum * 31 + total(&tree)) % 1000003;
        update(&mut table, &mut rng, operations, keys);
        checksum = lookup(&table, &mut rng, operations, keys, checksum);
    }
    println!("checksum={}", (checksum + total(&retained)) % 1000003);
    println!("work_ms={}", started.elapsed().as_secs_f64() * 1000.0);
}
