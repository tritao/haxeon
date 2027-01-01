# The debug-speed workload (see ../haxeon/src/Main.hx): the same functions, locals and statements in every language.
import copy
from dataclasses import dataclass


@dataclass
class Particle:
    id: int
    x: float
    y: float
    label: str


ITERATIONS = 200


def clamp_value(value):
    limit = 1000.0
    if value > limit:
        return limit
    return value


def weigh(p, samples, i):
    snapshot = copy.copy(p)
    window = [samples[0], samples[1], samples[2], samples[3]]
    index = i % 4
    tag = "weigh"
    raw = snapshot.x * 0.5 + window[index]
    return clamp_value(raw)  # BP_FRAME


def advance(p, samples, i):
    moved = copy.copy(p)
    moved.x = moved.x + 0.25
    moved.y = moved.y + 0.5
    gain = weigh(moved, samples, i)
    p.x = moved.x
    p.y = moved.y
    return gain


def simulate(p, samples, i):
    gain = advance(p, samples, i)
    bonus = gain * 0.5
    return bonus


def main():
    particle = Particle(7, 1.0, 2.0, "probe")
    samples = [3, 1, 4, 1, 5, 9, 2, 6]
    name = "debug-speed"
    total = 0.0
    count = 0
    for step in range(ITERATIONS):
        delta = simulate(particle, samples, step)  # BP_LOOP
        total = total + delta
        count = count + 1
        squared = count * count
        odd = squared % 2 == 1
    print(name, count, total)


main()
