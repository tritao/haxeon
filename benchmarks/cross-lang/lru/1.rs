use std::collections::HashMap;

struct Lcg(u32);

impl Lcg {
    fn next(&mut self) -> u32 {
        self.0 = self.0.wrapping_mul(1103515245).wrapping_add(12345) % (1 << 31);
        self.0
    }
}

struct Entry {
    key: u32,
    value: u32,
    prev: usize,
    next: usize,
}

/// The entries form a circular list by index, from the least to the most recently used; entry 0 is its sentinel.
struct Lru {
    size: usize,
    lookup: HashMap<u32, usize>,
    entries: Vec<Entry>,
}

impl Lru {
    fn new(size: usize) -> Lru {
        let mut entries = Vec::with_capacity(size + 1);
        entries.push(Entry {
            key: 0,
            value: 0,
            prev: 0,
            next: 0,
        });
        Lru {
            size,
            lookup: HashMap::with_capacity(size),
            entries,
        }
    }

    fn unlink(&mut self, index: usize) {
        let Entry { prev, next, .. } = self.entries[index];
        self.entries[prev].next = next;
        self.entries[next].prev = prev;
    }

    fn link_last(&mut self, index: usize) {
        let last = self.entries[0].prev;
        self.entries[index].prev = last;
        self.entries[index].next = 0;
        self.entries[last].next = index;
        self.entries[0].prev = index;
    }

    fn move_to_end(&mut self, index: usize) {
        self.unlink(index);
        self.link_last(index);
    }

    fn get(&mut self, key: u32) -> Option<u32> {
        let index = *self.lookup.get(&key)?;
        self.move_to_end(index);
        Some(self.entries[index].value)
    }

    fn put(&mut self, key: u32, value: u32) {
        if let Some(&index) = self.lookup.get(&key) {
            self.entries[index].value = value;
            self.move_to_end(index);
        } else if self.lookup.len() == self.size {
            let oldest = self.entries[0].next;
            self.lookup.remove(&self.entries[oldest].key);
            self.entries[oldest].key = key;
            self.entries[oldest].value = value;
            self.lookup.insert(key, oldest);
            self.move_to_end(oldest);
        } else {
            let index = self.entries.len();
            self.entries.push(Entry {
                key,
                value,
                prev: 0,
                next: 0,
            });
            self.lookup.insert(key, index);
            self.link_last(index);
        }
    }
}

fn main() {
    let mut args = std::env::args().skip(1).map(|arg| arg.parse::<u32>().unwrap());
    let size = args.next().unwrap_or(100);
    let n = args.next().unwrap_or(10000);
    let modulus = size * 10;
    let (mut rng0, mut rng1) = (Lcg(0), Lcg(1));
    let mut lru = Lru::new(size as usize);
    let (mut hit, mut missed) = (0, 0);
    for _ in 0..n {
        let n0 = rng0.next() % modulus;
        lru.put(n0, n0);
        let n1 = rng1.next() % modulus;
        if lru.get(n1).is_some() {
            hit += 1;
        } else {
            missed += 1;
        }
    }
    println!("{hit}\n{missed}");
}
