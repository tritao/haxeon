import std/[cmdline, strutils]

const minDepth = 4

type Node {.acyclic.} = ref object
  left, right: Node

proc newTree(depth: int): Node =
  if depth > 0:
    Node(left: newTree(depth - 1), right: newTree(depth - 1))
  else:
    Node()

proc check(node: Node): int =
  if node.left == nil: 1
  else: 1 + node.left.check() + node.right.check()

proc main() =
  let n = if paramCount() > 0: parseInt(paramStr(1)) else: 10
  let maxDepth = max(n, minDepth + 2)
  let stretchDepth = maxDepth + 1
  echo "stretch tree of depth ", stretchDepth, "\t check: ", newTree(stretchDepth).check()
  let longLived = newTree(maxDepth)

  for depth in countup(minDepth, maxDepth, 2):
    let iterations = 1 shl (maxDepth - depth + minDepth)
    var sum = 0
    for _ in 1 .. iterations:
      sum += newTree(depth).check()
    echo iterations, "\t trees of depth ", depth, "\t check: ", sum
  echo "long lived tree of depth ", maxDepth, "\t check: ", longLived.check()

main()
