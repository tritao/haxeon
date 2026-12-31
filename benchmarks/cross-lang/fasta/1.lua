-- The Computer Language Benchmarks Game
-- https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
--
-- Follows fasta/1.hx: one generator, and lines collected in a byte buffer

local ffi = require("ffi")

local WIDTH = 60
local BUFFER_SIZE = (WIDTH + 1) * 1024
local IM, IA, IC = 139968, 3877, 29573

local ALU = "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG"
  .. "GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA"
  .. "CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT"
  .. "ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA"
  .. "GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG"
  .. "AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC"
  .. "AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA"

local IUB_CHARS = "acgtBDHKMNRSVWY"
local IUB_PROBS = {
  0.27, 0.12, 0.12, 0.27, 0.02, 0.02, 0.02, 0.02,
  0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02,
}

local HOMO_CHARS = "acgt"
local HOMO_PROBS = {
  0.3029549426680,
  0.1979883004921,
  0.1975473066391,
  0.3015094502008,
}

local buffer = ffi.new("uint8_t[?]", BUFFER_SIZE)
local used = 0
local rnd = 42

local function write_buffer()
  if used > 0 then
    io.write(ffi.string(buffer, used))
    used = 0
  end
end

local function end_line(count)
  used = used + count
  buffer[used] = 10
  used = used + 1
  if used == BUFFER_SIZE then
    write_buffer()
  end
end

local function repeat_fasta(src, n)
  local len = #src
  -- The repeat is longer than a line. A second copy covers lines that wrap.
  local doubled = src .. src
  local sequence = ffi.cast("const uint8_t *", doubled)
  local offset = 0
  while n > 0 do
    local count = n < WIDTH and n or WIDTH
    ffi.copy(buffer + used, sequence + offset, count)
    end_line(count)
    offset = (offset + count) % len
    n = n - count
  end
  write_buffer()
end

local function random_fasta(chars, probs, n)
  local len = #probs
  local cum = ffi.new("double[?]", len)
  local codes = ffi.new("uint8_t[?]", len)
  local sum = 0.0
  for i = 0, len - 1 do
    sum = sum + probs[i + 1]
    cum[i] = sum
    codes[i] = chars:byte(i + 1)
  end
  local last = len - 1
  while n > 0 do
    local count = n < WIDTH and n or WIDTH
    for i = 0, count - 1 do
      rnd = (rnd * IA + IC) % IM
      local item = rnd / IM
      local pick = 0
      while pick < last and item >= cum[pick] do
        pick = pick + 1
      end
      buffer[used + i] = codes[pick]
    end
    end_line(count)
    n = n - count
  end
  write_buffer()
end

local n = tonumber(arg[1]) or 1000
io.write(">ONE Homo sapiens alu\n")
repeat_fasta(ALU, n * 2)
io.write(">TWO IUB ambiguity codes\n")
random_fasta(IUB_CHARS, IUB_PROBS, n * 3)
io.write(">THREE Homo sapiens frequency\n")
random_fasta(HOMO_CHARS, HOMO_PROBS, n * 5)
