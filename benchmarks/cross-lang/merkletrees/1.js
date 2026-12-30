class Node {
  constructor(value, left, right) {
    this.hash = null;
    this.value = value;
    this.left = left;
    this.right = right;
  }

  check() {
    if (this.hash === null) {
      return false;
    } else if (this.value !== null) {
      return true;
    } else {
      return this.left.check() && this.right.check();
    }
  }

  calHash() {
    if (this.hash === null) {
      if (this.value !== null) {
        this.hash = this.value;
      } else {
        this.left.calHash();
        this.right.calHash();
        if (this.left.hash !== null && this.right.hash !== null) {
          this.hash = this.left.hash + this.right.hash;
        }
      }
    }
  }
}

function make(depth) {
  if (depth < 1) {
    return new Node(1, null, null);
  }
  depth -= 1;
  return new Node(null, make(depth), make(depth));
}

const MIN_DEPTH = 4;
const n = process.argv.length > 2 ? parseInt(process.argv[2], 10) : 10;
const maxDepth = MIN_DEPTH + 2 > n ? MIN_DEPTH + 2 : n;
const stretchDepth = maxDepth + 1;
const stretchTree = make(stretchDepth);
stretchTree.calHash();
console.log(`stretch tree of depth ${stretchDepth}\t root hash: ${stretchTree.hash} check: ${stretchTree.check()}`);
const longLivedTree = make(maxDepth);

for (let depth = MIN_DEPTH; depth <= maxDepth; depth += 2) {
  const iterations = 1 << (maxDepth - depth + MIN_DEPTH);
  let sum = 0;
  for (let i = 0; i < iterations; i++) {
    const tree = make(depth);
    tree.calHash();
    if (tree.hash !== null) {
      sum += tree.hash;
    }
  }
  console.log(`${iterations}\t trees of depth ${depth}\t root hash sum: ${sum}`);
}

longLivedTree.calHash();
console.log(`long lived tree of depth ${maxDepth}\t root hash: ${longLivedTree.hash} check: ${longLivedTree.check()}`);
