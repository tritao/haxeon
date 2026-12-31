-- The Computer Language Benchmarks Game
-- https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
--
-- Follows spectral-norm/1.hx, with the vectors in FFI arrays of doubles.

local ffi = require("ffi")

local function eval_a(i, j)
  return 1.0 / ((i + j) * (i + j + 1) / 2 + i + 1)
end

local function eval_a_times_u(n, u, au)
  for i = 0, n - 1 do
    local sum = 0.0
    for j = 0, n - 1 do
      sum = sum + eval_a(i, j) * u[j]
    end
    au[i] = sum
  end
end

local function eval_at_times_u(n, u, au)
  for i = 0, n - 1 do
    local sum = 0.0
    for j = 0, n - 1 do
      sum = sum + eval_a(j, i) * u[j]
    end
    au[i] = sum
  end
end

local n = tonumber(arg[1]) or 100
local vector = ffi.typeof("double[?]")
local u, v, w = vector(n), vector(n), vector(n)
for i = 0, n - 1 do
  u[i] = 1.0
end

for _ = 1, 10 do
  eval_a_times_u(n, u, w)
  eval_at_times_u(n, w, v)
  eval_a_times_u(n, v, w)
  eval_at_times_u(n, w, u)
end

local vbv, vv = 0.0, 0.0
for i = 0, n - 1 do
  vbv = vbv + u[i] * v[i]
  vv = vv + v[i] * v[i]
end
print(string.format("%.9f", math.sqrt(vbv / vv)))
