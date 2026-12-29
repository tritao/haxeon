# The Computer Language Benchmarks Game
# https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
#
# Adapted from Christoph Bauer's nbody.c
import std/[cmdline, math, strutils]

const
  solarMass = 4.0 * PI * PI
  daysPerYear = 365.24
  dt = 0.01
  bodyCount = 5

type
  Vec = array[3, float]
  Body = object
    position, velocity: Vec
    mass: float
  System = array[bodyCount, Body]

func dot(a, b: Vec): float =
  a[0] * b[0] + a[1] * b[1] + a[2] * b[2]

func difference(a, b: Vec): Vec =
  [a[0] - b[0], a[1] - b[1], a[2] - b[2]]

proc advance(bodies: var System) =
  for i in 0 ..< bodyCount:
    template body: untyped = bodies[i]
    var (vx, vy, vz) = (body.velocity[0], body.velocity[1], body.velocity[2])
    for j in i + 1 ..< bodyCount:
      template other: untyped = bodies[j]
      let d = difference(body.position, other.position)
      let dist2 = d[0] * d[0] + d[1] * d[1] + d[2] * d[2]
      let mag = dt / (dist2 * sqrt(dist2))
      let pull = other.mass * mag
      let push = body.mass * mag
      vx -= d[0] * pull
      vy -= d[1] * pull
      vz -= d[2] * pull
      other.velocity[0] += d[0] * push
      other.velocity[1] += d[1] * push
      other.velocity[2] += d[2] * push
    body.velocity = [vx, vy, vz]
    body.position[0] += vx * dt
    body.position[1] += vy * dt
    body.position[2] += vz * dt

func energy(bodies: System): float =
  for i in 0 ..< bodyCount:
    result += 0.5 * bodies[i].mass * dot(bodies[i].velocity, bodies[i].velocity)
    for j in i + 1 ..< bodyCount:
      let d = difference(bodies[i].position, bodies[j].position)
      result -= bodies[i].mass * bodies[j].mass / sqrt(dot(d, d))

proc offsetMomentum(bodies: var System) =
  for axis in 0 ..< 3:
    var momentum = 0.0
    for body in bodies:
      momentum += body.velocity[axis] * body.mass
    bodies[0].velocity[axis] = -momentum / solarMass

proc main() =
  let n = if paramCount() > 0: parseInt(paramStr(1)) else: 1000
  var bodies: System = [
    # sun
    Body(
      position: [
        0.0,
        0.0,
        0.0,
      ],
      velocity: [
        0.0,
        0.0,
        0.0,
      ],
      mass: solarMass),
    # jupiter
    Body(
      position: [
        4.84143144246472090e+00,
        -1.16032004402742839e+00,
        -1.03622044471123109e-01,
      ],
      velocity: [
        1.66007664274403694e-03 * daysPerYear,
        7.69901118419740425e-03 * daysPerYear,
        -6.90460016972063023e-05 * daysPerYear,
      ],
      mass: 9.54791938424326609e-04 * solarMass),
    # saturn
    Body(
      position: [
        8.34336671824457987e+00,
        4.12479856412430479e+00,
        -4.03523417114321381e-01,
      ],
      velocity: [
        -2.76742510726862411e-03 * daysPerYear,
        4.99852801234917238e-03 * daysPerYear,
        2.30417297573763929e-05 * daysPerYear,
      ],
      mass: 2.85885980666130812e-04 * solarMass),
    # uranus
    Body(
      position: [
        1.28943695621391310e+01,
        -1.51111514016986312e+01,
        -2.23307578892655734e-01,
      ],
      velocity: [
        2.96460137564761618e-03 * daysPerYear,
        2.37847173959480950e-03 * daysPerYear,
        -2.96589568540237556e-05 * daysPerYear,
      ],
      mass: 4.36624404335156298e-05 * solarMass),
    # neptune
    Body(
      position: [
        1.53796971148509165e+01,
        -2.59193146099879641e+01,
        1.79258772950371181e-01,
      ],
      velocity: [
        2.68067772490389322e-03 * daysPerYear,
        1.62824170038242295e-03 * daysPerYear,
        -9.51592254519715870e-05 * daysPerYear,
      ],
      mass: 5.15138902046611451e-05 * solarMass),
  ]
  offsetMomentum(bodies)
  echo formatFloat(energy(bodies), ffDecimal, 9)
  for _ in 1 .. n:
    advance(bodies)
  echo formatFloat(energy(bodies), ffDecimal, 9)

main()
