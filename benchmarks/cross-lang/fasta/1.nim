# The Computer Language Benchmarks Game
# https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
#
# Follows fasta/1.hx: one generator, and lines collected in a byte buffer
import std/[cmdline, strutils]

const
  width = 60
  bufferSize = (width + 1) * 1024

const alu = "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGG" &
  "GAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA" &
  "CCAGCCTGGCCAACATGGTGAAACCCCGTCTCTACTAAAAAT" &
  "ACAAAAATTAGCCGGGCGTGGTGGCGCGCGCCTGTAATCCCA" &
  "GCTACTCGGGAGGCTGAGGCAGGAGAATCGCTTGAACCCGGG" &
  "AGGCGGAGGTTGCAGTGAGCCGAGATCGCGCCACTGCACTCC" &
  "AGCCTGGGCGACAGAGCGAGACTCCGTCTCAAAAA"

const iub = [
  ('a', 0.27), ('c', 0.12), ('g', 0.12), ('t', 0.27), ('B', 0.02),
  ('D', 0.02), ('H', 0.02), ('K', 0.02), ('M', 0.02), ('N', 0.02),
  ('R', 0.02), ('S', 0.02), ('V', 0.02), ('W', 0.02), ('Y', 0.02),
]

const homoSapiens = [
  ('a', 0.3029549426680),
  ('c', 0.1979883004921),
  ('g', 0.1975473066391),
  ('t', 0.3015094502008),
]

type Random = object
  seed: uint32

proc next(random: var Random): float =
  const im = 139968'u32
  random.seed = (random.seed * 3877 + 29573) mod im
  float(random.seed) / float(im)

template writeLines(total: int, buffer: var string, lineLen, line: untyped) =
  ## Writes `total` symbols in lines; `line` appends the next `lineLen` of them.
  var n = total
  buffer.setLen(0)
  while n > 0:
    let lineLen = min(n, width)
    line
    buffer.add('\n')
    if buffer.len == bufferSize:
      stdout.write(buffer)
      buffer.setLen(0)
    n -= lineLen
  stdout.write(buffer)

proc repeatFasta(sequence: string, n: int) =
  # The repeat is longer than a line. A second copy covers lines that wrap.
  let doubled = sequence & sequence
  var buffer = newStringOfCap(bufferSize)
  var offset = 0
  writeLines(n, buffer, lineLen):
    let start = buffer.len
    buffer.setLen(start + lineLen)
    copyMem(addr buffer[start], unsafeAddr doubled[offset], lineLen)
    offset = (offset + lineLen) mod sequence.len

proc randomFasta[N: static int](random: var Random, table: array[N, (char, float)], n: int) =
  var cumulative = table
  var sum = 0.0
  for entry in cumulative.mitems:
    sum += entry[1]
    entry[1] = sum
  var buffer = newStringOfCap(bufferSize)
  writeLines(n, buffer, lineLen):
    for _ in 1 .. lineLen:
      let r = random.next()
      var pick = 0
      while pick < N - 1 and r >= cumulative[pick][1]:
        inc pick
      buffer.add(cumulative[pick][0])

proc main() =
  let n = if paramCount() > 0: parseInt(paramStr(1)) else: 1000
  var random = Random(seed: 42)
  stdout.write(">ONE Homo sapiens alu\n")
  repeatFasta(alu, n * 2)
  stdout.write(">TWO IUB ambiguity codes\n")
  randomFasta(random, iub, n * 3)
  stdout.write(">THREE Homo sapiens frequency\n")
  randomFasta(random, homoSapiens, n * 5)

main()
