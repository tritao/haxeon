"""The shared workload of benchmarks/profile-overhead (README.md): the same work, in the same order, in every language."""
import sys
import time


class Node:
    __slots__ = ("value", "left", "right")

    def __init__(self, value, left, right):
        self.value = value
        self.left = left
        self.right = right


state = 1
# Alive until the program exits, so a heap snapshot of live objects has something to show.
retained = None


def next_value():
    global state
    state = (state * 75 + 74) % 65537
    return state


def build(depth):
    value = next_value()
    return Node(value, None, None) if depth == 0 else Node(value, build(depth - 1), build(depth - 1))


def total(node):
    result = node.value
    if node.left is not None and node.right is not None:
        result = (result + total(node.left) + total(node.right)) % 1000003
    return result


def update(table, count, keys):
    for _ in range(count):
        key = next_value() % keys
        table[key] = table.get(key, 0) + 1


def lookup(table, count, keys, start):
    checksum = start
    for _ in range(count):
        checksum = (checksum + table.get(next_value() % keys, 0)) % 1000003
    return checksum


def main(arguments):
    global retained
    rounds, depth, operations, keys, retained_depth = map(int, arguments)
    started = time.perf_counter()
    table = {}
    checksum = 0
    retained = build(retained_depth)
    for _ in range(rounds):
        checksum = (checksum * 31 + total(build(depth))) % 1000003
        update(table, operations, keys)
        checksum = lookup(table, operations, keys, checksum)
    print(f"checksum={(checksum + total(retained)) % 1000003}")
    print(f"work_ms={(time.perf_counter() - started) * 1000}")


if __name__ == "__main__":
    main(sys.argv[1:])
