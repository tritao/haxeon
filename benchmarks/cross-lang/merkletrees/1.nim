import std/[cmdline, options, strutils]

const minDepth = 4

type Node {.acyclic.} = ref object
  hash, value: Option[int64]
  left, right: Node

proc newTree(depth: int): Node =
  if depth == 0:
    Node(value: some(1'i64))
  else:
    Node(left: newTree(depth - 1), right: newTree(depth - 1))

proc calHash(node: Node): int64 =
  ## The node's hash, computed on first use.
  if node.hash.isSome:
    return node.hash.get
  result =
    if node.value.isSome:
      node.value.get
    else:
      (if node.left != nil: node.left.calHash() else: 0) +
        (if node.right != nil: node.right.calHash() else: 0)
  node.hash = some(result)

proc check(node: Node): bool =
  node.hash.isSome and
    (node.value.isSome or
      node.left != nil and node.left.check() and node.right != nil and node.right.check())

proc main() =
  let n = if paramCount() > 0: parseInt(paramStr(1)) else: 10
  let maxDepth = max(n, minDepth + 2)
  let stretchDepth = maxDepth + 1
  block:
    let stretch = newTree(stretchDepth)
    let hash = stretch.calHash()
    echo "stretch tree of depth ", stretchDepth, "\t root hash: ", hash, " check: ", stretch.check()
  let longLived = newTree(maxDepth)

  for depth in countup(minDepth, maxDepth, 2):
    let iterations = 1 shl (maxDepth - depth + minDepth)
    var sum = 0'i64
    for _ in 1 .. iterations:
      sum += newTree(depth).calHash()
    echo iterations, "\t trees of depth ", depth, "\t root hash sum: ", sum
  let hash = longLived.calHash()
  echo "long lived tree of depth ", maxDepth, "\t root hash: ", hash, " check: ", longLived.check()

main()
