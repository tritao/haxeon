-- The Computer Language Benchmarks Game
-- https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
--
-- Follows binarytrees/1.hx. A node is a table of two children; a leaf's are false.

local function make(depth)
  if depth < 1 then
    return { false, false }
  end
  depth = depth - 1
  return { make(depth), make(depth) }
end

local function check(node)
  local sum = 1
  local left, right = node[1], node[2]
  if left and right then
    sum = sum + check(left) + check(right)
  end
  return sum
end

local MIN_DEPTH = 4
local n = tonumber(arg[1]) or 10
local max_depth = math.max(MIN_DEPTH + 2, n)
local stretch_depth = max_depth + 1
local stretch_tree = make(stretch_depth)
io.write(string.format("stretch tree of depth %d\t check: %d\n", stretch_depth, check(stretch_tree)))
local long_lived_tree = make(max_depth)

for depth = MIN_DEPTH, max_depth, 2 do
  local iterations = 2 ^ (max_depth - depth + MIN_DEPTH)
  local sum = 0
  for _ = 1, iterations do
    sum = sum + check(make(depth))
  end
  io.write(string.format("%d\t trees of depth %d\t check: %d\n", iterations, depth, sum))
end

io.write(string.format("long lived tree of depth %d\t check: %d\n", max_depth, check(long_lived_tree)))
