-- Follows merkletrees/1.hx. A missing hash, value or child is false.

local function make(depth)
  if depth < 1 then
    return { hash = false, value = 1, left = false, right = false }
  end
  depth = depth - 1
  return { hash = false, value = false, left = make(depth), right = make(depth) }
end

local function check(node)
  if not node.hash then
    return false
  elseif node.value then
    return true
  end
  return check(node.left) and check(node.right)
end

local function cal_hash(node)
  if not node.hash then
    if node.value then
      node.hash = node.value
    else
      local left, right = node.left, node.right
      cal_hash(left)
      cal_hash(right)
      if left.hash and right.hash then
        node.hash = left.hash + right.hash
      end
    end
  end
end

local MIN_DEPTH = 4
local n = tonumber(arg[1]) or 10
local max_depth = math.max(MIN_DEPTH + 2, n)
local stretch_depth = max_depth + 1
local stretch_tree = make(stretch_depth)
cal_hash(stretch_tree)
io.write(string.format("stretch tree of depth %d\t root hash: %d check: %s\n",
  stretch_depth, stretch_tree.hash, tostring(check(stretch_tree))))
local long_lived_tree = make(max_depth)

for depth = MIN_DEPTH, max_depth, 2 do
  local iterations = 2 ^ (max_depth - depth + MIN_DEPTH)
  local sum = 0
  for _ = 1, iterations do
    local tree = make(depth)
    cal_hash(tree)
    if tree.hash then
      sum = sum + tree.hash
    end
  end
  io.write(string.format("%d\t trees of depth %d\t root hash sum: %d\n", iterations, depth, sum))
end

cal_hash(long_lived_tree)
io.write(string.format("long lived tree of depth %d\t root hash: %d check: %s\n",
  max_depth, long_lived_tree.hash, tostring(check(long_lived_tree))))
