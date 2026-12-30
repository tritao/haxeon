class LCG {
  constructor(seed) {
    this.seed = seed;
  }

  next() {
    this.seed = (Math.imul(1103515245, this.seed) + 12345) & 0x7fffffff;
    return this.seed;
  }
}

class LRU {
  constructor(size) {
    this.size = size;
    this.map = new Map();
  }

  get(key) {
    const val = this.map.get(key);
    if (val === undefined) {
      return undefined;
    }
    this.map.delete(key);
    this.map.set(key, val);
    return val;
  }

  put(key, value) {
    if (this.map.has(key)) {
      this.map.delete(key);
    } else if (this.map.size === this.size) {
      const oldest = this.map.keys().next().value;
      this.map.delete(oldest);
    }
    this.map.set(key, value);
  }
}

const size = process.argv.length > 2 ? parseInt(process.argv[2], 10) : 100;
const n = process.argv.length > 3 ? parseInt(process.argv[3], 10) : 1000;
const mod = size * 10;
const rng0 = new LCG(0);
const rng1 = new LCG(1);
let hit = 0;
let missed = 0;
const lru = new LRU(size);

for (let i = 0; i < n; i++) {
  const n0 = rng0.next() % mod;
  lru.put(n0, n0);
  const n1 = rng1.next() % mod;
  if (lru.get(n1) === undefined) {
    missed++;
  } else {
    hit++;
  }
}

console.log(`${hit}\n${missed}`);
