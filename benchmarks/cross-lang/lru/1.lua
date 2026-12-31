-- Follows lru/1.hx: a hash map into a doubly linked list, whose oldest node is reused once the cache is full.

local floor = math.floor

-- (1103515245 * seed + 12345) mod 2^31. The product can need 62 bits and a Lua number holds 53, so the seed is
-- multiplied in two 16-bit halves; of the high one's product, only the low 15 bits stay below 2^31.
local function next_seed(seed)
  local low = seed % 65536
  local high = floor(seed / 65536)
  return (1103515245 * low + (1103515245 * high) % 32768 * 65536 + 12345) % 2147483648
end

local size = tonumber(arg[1]) or 100
local n = tonumber(arg[2]) or 1000

local lookup = {}
local head, tail = false, false
local len = 0

local function append(node)
  if not head then
    head = node
  elseif tail then
    node.prev = tail
    tail.next = node
  end
  tail = node
  node.next = false
end

local function remove(node)
  if head == node then
    head = node.next
  end
  if tail == node then
    tail = node.prev
  end
  if node.prev then
    node.prev.next = node.next
  end
  if node.next then
    node.next.prev = node.prev
  end
end

local function move_to_end(node)
  remove(node)
  append(node)
end

local function get(key)
  local node = lookup[key]
  if not node then
    return nil
  end
  move_to_end(node)
  return node.value
end

local function put(key, value)
  local node = lookup[key]
  if node then
    node.value = value
    move_to_end(node)
  elseif len == size then
    local oldest = head
    lookup[oldest.key] = nil
    oldest.key = key
    oldest.value = value
    lookup[key] = oldest
    move_to_end(oldest)
  else
    node = { key = key, value = value, prev = false, next = false }
    append(node)
    len = len + 1
    lookup[key] = node
  end
end

local mod = size * 10
local seed0, seed1 = 0, 1
local hit, missed = 0, 0
for _ = 1, n do
  seed0 = next_seed(seed0)
  local n0 = seed0 % mod
  put(n0, n0)
  seed1 = next_seed(seed1)
  local n1 = seed1 % mod
  if get(n1) == nil then
    missed = missed + 1
  else
    hit = hit + 1
  end
end

print(string.format("%d\n%d", hit, missed))
