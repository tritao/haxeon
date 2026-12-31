const WIDTH = 60;
const BUFFER_SIZE = (WIDTH + 1) * 1024;
const IM = 139968;
const IA = 3877;
const IC = 29573;

const ALU =
  "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG" +
  "GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA" +
  "CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT" +
  "ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA" +
  "GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG" +
  "AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC" +
  "AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA";

const IUB_CHARS = "acgtBDHKMNRSVWY";
const IUB_PROBS = [
  0.27, 0.12, 0.12, 0.27, 0.02, 0.02, 0.02, 0.02,
  0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02,
];

const HOMO_CHARS = "acgt";
const HOMO_PROBS = [
  0.3029549426680,
  0.1979883004921,
  0.1975473066391,
  0.3015094502008,
];

const buffer = new Uint8Array(BUFFER_SIZE);
let used = 0;
let rnd = 42;

function writeBuffer() {
  if (used > 0) {
    // A copy: a write to a pipe can finish later (Node, Bun), after the buffer has been refilled.
    process.stdout.write(buffer.slice(0, used));
    used = 0;
  }
}

function endLine(count) {
  used += count;
  buffer[used++] = 10;
  if (used === BUFFER_SIZE) {
    writeBuffer();
  }
}

function repeatFasta(src, n) {
  const len = src.length;
  const seq = new Uint8Array(len * 2);
  for (let i = 0; i < len; i++) {
    const c = src.charCodeAt(i);
    seq[i] = c;
    seq[len + i] = c;
  }
  let offset = 0;
  while (n > 0) {
    const count = n < WIDTH ? n : WIDTH;
    for (let i = 0; i < count; i++) {
      buffer[used + i] = seq[offset + i];
    }
    endLine(count);
    offset = (offset + count) % len;
    n -= count;
  }
  writeBuffer();
}

function randomFasta(chars, probs, n) {
  const len = probs.length;
  const cum = new Float64Array(len);
  const codes = new Uint8Array(len);
  let sum = 0.0;
  for (let i = 0; i < len; i++) {
    sum += probs[i];
    cum[i] = sum;
    codes[i] = chars.charCodeAt(i);
  }
  const last = len - 1;
  while (n > 0) {
    const count = n < WIDTH ? n : WIDTH;
    for (let i = 0; i < count; i++) {
      rnd = (rnd * IA + IC) % IM;
      const item = rnd / IM;
      let pick = 0;
      while (pick < last && item >= cum[pick]) {
        pick++;
      }
      buffer[used + i] = codes[pick];
    }
    endLine(count);
    n -= count;
  }
  writeBuffer();
}

const n = process.argv.length > 2 ? parseInt(process.argv[2], 10) : 1000;
process.stdout.write(">ONE Homo sapiens alu\n");
repeatFasta(ALU, n * 2);
process.stdout.write(">TWO IUB ambiguity codes\n");
randomFasta(IUB_CHARS, IUB_PROBS, n * 3);
process.stdout.write(">THREE Homo sapiens frequency\n");
randomFasta(HOMO_CHARS, HOMO_PROBS, n * 5);
