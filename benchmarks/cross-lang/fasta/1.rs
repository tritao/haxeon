// The Computer Language Benchmarks Game
// https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
//
// Follows fasta/1.hx: one generator, and lines collected in a byte buffer
use std::io::{self, StdoutLock, Write};

const WIDTH: usize = 60;
const BUFFER_SIZE: usize = (WIDTH + 1) * 1024;

const ALU: &[u8] = b"GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG\
    GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA\
    CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT\
    ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA\
    GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG\
    AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC\
    AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA";

const IUB: [(u8, f64); 15] = [
    (b'a', 0.27),
    (b'c', 0.12),
    (b'g', 0.12),
    (b't', 0.27),
    (b'B', 0.02),
    (b'D', 0.02),
    (b'H', 0.02),
    (b'K', 0.02),
    (b'M', 0.02),
    (b'N', 0.02),
    (b'R', 0.02),
    (b'S', 0.02),
    (b'V', 0.02),
    (b'W', 0.02),
    (b'Y', 0.02),
];

const HOMO_SAPIENS: [(u8, f64); 4] = [
    (b'a', 0.3029549426680),
    (b'c', 0.1979883004921),
    (b'g', 0.1975473066391),
    (b't', 0.3015094502008),
];

struct Random(u32);

impl Random {
    fn next(&mut self) -> f64 {
        const IM: u32 = 139968;
        self.0 = (self.0 * 3877 + 29573) % IM;
        f64::from(self.0) / f64::from(IM)
    }
}

/// Writes `n` symbols in lines; `fill` appends the next `count` of them.
fn write_lines(out: &mut StdoutLock, mut n: usize, mut fill: impl FnMut(&mut Vec<u8>, usize)) -> io::Result<()> {
    let mut buffer = Vec::with_capacity(BUFFER_SIZE);
    while n > 0 {
        let count = n.min(WIDTH);
        fill(&mut buffer, count);
        buffer.push(b'\n');
        if buffer.len() == BUFFER_SIZE {
            out.write_all(&buffer)?;
            buffer.clear();
        }
        n -= count;
    }
    out.write_all(&buffer)
}

fn repeat_fasta(out: &mut StdoutLock, sequence: &[u8], n: usize) -> io::Result<()> {
    // The repeat is longer than a line. A second copy covers lines that wrap.
    let doubled = sequence.repeat(2);
    let mut offset = 0;
    write_lines(out, n, |line, count| {
        line.extend_from_slice(&doubled[offset..offset + count]);
        offset = (offset + count) % sequence.len();
    })
}

fn random_fasta(out: &mut StdoutLock, random: &mut Random, table: &[(u8, f64)], n: usize) -> io::Result<()> {
    let mut sum = 0.0;
    let cumulative: Vec<(u8, f64)> = table
        .iter()
        .map(|&(code, probability)| {
            sum += probability;
            (code, sum)
        })
        .collect();
    let last = cumulative.len() - 1;
    write_lines(out, n, |line, count| {
        for _ in 0..count {
            let r = random.next();
            let pick = cumulative[..last]
                .iter()
                .position(|&(_, limit)| r < limit)
                .unwrap_or(last);
            line.push(cumulative[pick].0);
        }
    })
}

fn main() -> io::Result<()> {
    let n = std::env::args().nth(1).map_or(1000, |arg| arg.parse().unwrap());
    let mut out = io::stdout().lock();
    let mut random = Random(42);
    out.write_all(b">ONE Homo sapiens alu\n")?;
    repeat_fasta(&mut out, ALU, n * 2)?;
    out.write_all(b">TWO IUB ambiguity codes\n")?;
    random_fasta(&mut out, &mut random, &IUB, n * 3)?;
    out.write_all(b">THREE Homo sapiens frequency\n")?;
    random_fasta(&mut out, &mut random, &HOMO_SAPIENS, n * 5)
}
