// The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language.
"use strict";

class Node {
  constructor(value, left, right) {
    this.value = value;
    this.left = left;
    this.right = right;
  }
}

let state = 1;
function next() {
  state = (state * 75 + 74) % 65537;
  return state;
}

function build(depth) {
  const value = next();
  return depth === 0 ? new Node(value, null, null) : new Node(value, build(depth - 1), build(depth - 1));
}

function total(node) {
  let sum = node.value;
  if (node.left !== null && node.right !== null) sum = (sum + total(node.left) + total(node.right)) % 1000003;
  return sum;
}

function update(map, count, keys) {
  for (let i = 0; i < count; i++) {
    const key = next() % keys;
    map.set(key, (map.get(key) ?? 0) + 1);
  }
}

function lookup(map, count, keys, start) {
  let checksum = start;
  for (let i = 0; i < count; i++) checksum = (checksum + (map.get(next() % keys) ?? 0)) % 1000003;
  return checksum;
}

// Alive until the program exits, so a heap profile of live objects has something to show.
let retained = null;

function main() {
  const [rounds, depth, operations, keys, retainedDepth] = process.argv.slice(2).map(Number);
  const started = process.hrtime.bigint();
  const map = new Map();
  let checksum = 0;
  retained = build(retainedDepth);
  for (let round = 0; round < rounds; round++) {
    checksum = (checksum * 31 + total(build(depth))) % 1000003;
    update(map, operations, keys);
    checksum = lookup(map, operations, keys, checksum);
  }
  console.log(`checksum=${(checksum + total(retained)) % 1000003}`);
  console.log(`work_ms=${Number(process.hrtime.bigint() - started) / 1e6}`);
}

main();
