import std/[cmdline, strutils, tables]

type
  Lcg = object
    seed: uint32
  Entry = object
    key, value: uint32
    prev, next: int
  Lru = object
    ## The entries form a circular list by index, from the least to the most recently used; entry 0 is its sentinel.
    size: int
    lookup: Table[uint32, int]
    entries: seq[Entry]

proc next(lcg: var Lcg): uint32 =
  lcg.seed = (lcg.seed * 1103515245'u32 + 12345'u32) mod (1'u32 shl 31)
  lcg.seed

proc initLru(size: int): Lru =
  result = Lru(size: size, lookup: initTable[uint32, int](size), entries: newSeqOfCap[Entry](size + 1))
  result.entries.add(Entry())

proc unlink(lru: var Lru, index: int) =
  let prev = lru.entries[index].prev
  let next = lru.entries[index].next
  lru.entries[prev].next = next
  lru.entries[next].prev = prev

proc linkLast(lru: var Lru, index: int) =
  let last = lru.entries[0].prev
  lru.entries[index].prev = last
  lru.entries[index].next = 0
  lru.entries[last].next = index
  lru.entries[0].prev = index

proc moveToEnd(lru: var Lru, index: int) =
  lru.unlink(index)
  lru.linkLast(index)

proc get(lru: var Lru, key: uint32, value: var uint32): bool =
  let index = lru.lookup.getOrDefault(key, 0)
  if index == 0:
    return false
  lru.moveToEnd(index)
  value = lru.entries[index].value
  true

proc put(lru: var Lru, key, value: uint32) =
  var index = lru.lookup.getOrDefault(key, 0)
  if index != 0:
    lru.entries[index].value = value
    lru.moveToEnd(index)
  elif lru.lookup.len == lru.size:
    index = lru.entries[0].next
    lru.lookup.del(lru.entries[index].key)
    lru.entries[index].key = key
    lru.entries[index].value = value
    lru.lookup[key] = index
    lru.moveToEnd(index)
  else:
    index = lru.entries.len
    lru.entries.add(Entry(key: key, value: value))
    lru.lookup[key] = index
    lru.linkLast(index)

proc main() =
  let size = if paramCount() > 0: parseInt(paramStr(1)) else: 100
  let n = if paramCount() > 1: parseInt(paramStr(2)) else: 10000
  let modulus = uint32(size * 10)
  var rng0 = Lcg(seed: 0)
  var rng1 = Lcg(seed: 1)
  var lru = initLru(size)
  var hit, missed = 0
  var value: uint32
  for _ in 1 .. n:
    let n0 = rng0.next() mod modulus
    lru.put(n0, n0)
    let n1 = rng1.next() mod modulus
    if lru.get(n1, value):
      inc hit
    else:
      inc missed
  echo hit
  echo missed

main()
