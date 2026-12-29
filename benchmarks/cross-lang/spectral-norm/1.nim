import std/[cmdline, math, strutils]

func evalA(i, j: int): float =
  1.0 / float((i + j) * (i + j + 1) div 2 + i + 1)

proc timesU(u: seq[float], au: var seq[float]) =
  for i in 0 ..< au.len:
    var sum = 0.0
    for j, x in u:
      sum += evalA(i, j) * x
    au[i] = sum

proc transposeTimesU(u: seq[float], au: var seq[float]) =
  for i in 0 ..< au.len:
    var sum = 0.0
    for j, x in u:
      sum += evalA(j, i) * x
    au[i] = sum

proc main() =
  let n = if paramCount() > 0: parseInt(paramStr(1)) else: 100
  var u = newSeq[float](n)
  var v = newSeq[float](n)
  var w = newSeq[float](n)
  for x in u.mitems:
    x = 1.0
  for _ in 1 .. 10:
    timesU(u, w)
    transposeTimesU(w, v)
    timesU(v, w)
    transposeTimesU(w, u)
  var vbv, vv = 0.0
  for i in 0 ..< n:
    vbv += u[i] * v[i]
    vv += v[i] * v[i]
  echo formatFloat(sqrt(vbv / vv), ffDecimal, 9)

main()
