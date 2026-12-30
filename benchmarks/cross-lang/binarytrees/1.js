class Node {
  constructor(left, right) {
    this.left = left;
    this.right = right;
  }

  check() {
    let sum = 1;
    if (this.left !== null && this.right !== null) {
      sum += this.left.check() + this.right.check();
    }
    return sum;
  }
}

function make(depth) {
  if (depth < 1) {
    return new Node(null, null);
  }
  depth -= 1;
  return new Node(make(depth), make(depth));
}

const MIN_DEPTH = 4;
const n = process.argv.length > 2 ? parseInt(process.argv[2], 10) : 10;
const maxDepth = MIN_DEPTH + 2 > n ? MIN_DEPTH + 2 : n;
const stretchDepth = maxDepth + 1;
const stretchTree = make(stretchDepth);
console.log(`stretch tree of depth ${stretchDepth}\t check: ${stretchTree.check()}`);
const longLivedTree = make(maxDepth);

for (let depth = MIN_DEPTH; depth <= maxDepth; depth += 2) {
  const iterations = 1 << (maxDepth - depth + MIN_DEPTH);
  let sum = 0;
  for (let i = 0; i < iterations; i++) {
    const tree = make(depth);
    sum += tree.check();
  }
  console.log(`${iterations}\t trees of depth ${depth}\t check: ${sum}`);
}

console.log(`long lived tree of depth ${maxDepth}\t check: ${longLivedTree.check()}`);
