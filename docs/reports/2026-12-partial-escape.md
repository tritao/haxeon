# Allocating only on the branch that saves an object

Release builds can delay allocating a fresh object until the branch that publishes it. The compiler keeps scalar initializer expressions in their original block. If the branches meet at a field read, the publishing path reloads the field after any calls. This preserves changes made through the published reference.

The first implementation requires a single-entry publishing arm, plain scalar stores and a complete account of all uses. It handles an early return or an immediate join with leading field reads. A later use of the object, a cast alias, exception handlers or preserved debug bindings prevent the rewrite.

## Focused measurement

Compare against `f87a69905` with HashLink `55613863` on both sides. Use a point with two `Int` fields and an inline constructor that assigns them. Keep the saved reference in a static field.

```haxe
@:noInline static function saveLast(x:Int, save:Bool):Int {
    var point = new Point(x, x + 1);
    if (save) last = point;
    return point.x + point.y;
}
```

Read a mask from the command line. Sum `saveLast(i & 255, (i & mask) == mask)` over `0...1000000`. Measure the difference in `std.memory.Collector.allocations()` across the loop. Check the sum (255987712) and last saved coordinate after the measurement.

| Mask | Saves | Allocations before → after on both targets | HashLink ms | AOT ms |
| --- | ---: | ---: | ---: | ---: |
| 1048575 | 0 | 1,000,000 → 0 | 22.55 → 9.91 | 19.81 → 8.09 |
| 1023 | 976 | 1,000,000 → 976 | 22.71 → 9.75 | 19.94 → 8.07 |
| 0 | 1,000,000 | 1,000,000 → 1,000,000 | 22.81 → 23.26 | 20.65 → 19.85 |

Times are whole-process medians of nine runs after one warm-up, alternating order on CPU 3. Both builds used release mode and IR verification. AOT used inline allocation. Load averaged about 19 on 16 logical CPUs, so small timing differences are inconclusive. The counts were identical across repetitions. This probe measures conditional publication only.

`IrEscapeSroaMain` checks allocation placement and rejection cases. The `partial-escape` program checks mutation and distinct saved objects across calls.

## Nested branches and read-only calls

The next comparison uses `7c43c8a27` as its baseline. A helper reads the point before two nested conditions. The compiler specializes the call while the point is private to the allocating block. It can then move the allocation down one branch at a time. At each join the compiler reloads fields on the incoming edge from the publishing region, which may contain several blocks.

Use the `score` function from `readers` in `tests/compiler/FreshArgumentClonesMain.hx` as a static function. It stays out of line. The generated C passes two scalar fields and the iteration count. The other helpers and loop are below.

```haxe
static var last:Point;

@:noInline static function sum(p:Point):Int return p.x + p.y;

@:noInline static function publish(p:Point):Void {
    last = p;
    p.x += 10;
}

@:noInline static function saveLast(x:Int, save:Bool, enabled:Bool):Int {
    var point = new Point(x, x + 1);
    var result = score(point, x & 1) & 255;
    if (enabled) {
        if (save) publish(point);
    }
    return sum(point) + result;
}

static function main() {
    var mask = Std.parseInt(Sys.args()[0]) ?? 0;
    var s = 0;
    var before = std.memory.Collector.allocations();
    for (i in 0...1000000)
        s += saveLast(i & 255, (i & mask) == mask, (i & 1) == 1 || mask == 0);
    var count = std.memory.Collector.allocations() - before;
    Sys.println(s);
    Sys.println(count);
    Sys.println(last == null ? -1 : last.x);
}
```

| Mask | Saves | Allocations before → after on both targets | HashLink ms | AOT ms |
| --- | ---: | ---: | ---: | ---: |
| 1048575 | 0 | 1,000,000 → 0 | 25.95 → 13.59 | 23.07 → 10.13 |
| 1023 | 976 | 1,000,000 → 976 | 26.43 → 13.65 | 23.17 → 10.21 |
| 0 | 1,000,000 | 1,000,000 → 1,000,000 | 26.95 → 28.20 | 23.99 → 24.07 |

These are medians of 31 alternating runs after one warm-up, with the same VM, CPU and build settings as above. The load average was about 18. Every run returned 443093040 plus ten times the save count and the expected last coordinate. Saving every object cost 4.6% more on the JIT in this run. An earlier nine-run sample also showed a slowdown in that case (26.47 to 27.91 ms). A quiet-machine run would help quantify that cost.

## Why saving every object slowed down

On the same nested-branch probe, specializing the helper exposed arithmetic on scalar arguments to loop-invariant code motion. The helper computes zero or one iterations. The JIT assembly showed nine arithmetic operations moved before the loop test, four stack values in place of one, and five saved general registers in place of one. In a separate randomized comparison of 41 runs, the original JIT took 27.16 ms, specialization with conditional allocation disabled took 28.21 ms, and enabling both took 28.47 ms.

The compiler now estimates how many integers must stay live across loop iterations. It counts header phis and distinct integer inputs, excluding constants. At eight live values, a pure integer computation can still move out if it consumes the last loop use of an input and can reuse its register. This keeps chains eligible while limiting independent results. The estimate uses the SysV x86-64 JIT's scratch register count as a heuristic in the shared IR pass. Actual register availability varies by target. The specialized helper now has one stack value and emits 224 bytes of JIT code, down from 240.

### Nested-branch probe, median milliseconds

Each row compares the original compiler (`7c43c8a27`), nested allocation sinking and helper specialization (`48f00839c`), and the pressure check applied to that revision. The VM stayed at `55613863`. The same masks, output checks and build settings apply. Each case used one warm-up and 31 measured runs in randomized order on CPU 3. Load averaged about 5 on 16 logical CPUs.

| Target | Saves | Original | Nested and specialized | With pressure check |
| --- | ---: | ---: | ---: | ---: |
| JIT | 0 | 24.48 | 12.87 | 11.95 |
| JIT | 976 | 24.66 | 12.52 | 11.74 |
| JIT | 1,000,000 | 24.95 | 26.43 | 25.15 |
| AOT | 0 | 21.54 | 9.15 | 9.02 |
| AOT | 976 | 21.75 | 9.20 | 8.97 |
| AOT | 1,000,000 | 22.05 | 21.95 | 21.92 |

Allocation counts remained unchanged from the nested optimization. A longer JIT workload used 200,000 calls, mask zero, and `score(point, x & 63)`. Its 61-run medians were 57.51, 56.30 and 57.30 ms respectively. The pressure check cost 1.8% against the previous version here. Keeping arithmetic inside a loop can cost more as its iteration count rises.

All six cross-language programs and the register allocator microbenchmarks produced identical release HashLink bytecode with and without the pressure check. The measurements above apply only to the focused probes.

After rebasing onto `4c75acda8`, the JIT emitted identical machine code for the specialized helper. A fresh 41-run always-save comparison measured 27.17 ms for the original, 28.45 ms for nested specialization, 27.35 ms with the pressure check and 27.36 ms after rebasing.

## Choosing which operations to move

An integer multiply can cost more to repeat than an add, shift or bitwise operation. The compiler now considers invariant integer products first, using the same safety checks and register budget. It reuses the counted-loop analysis to skip code motion when an exclusive constant bound or a bit mask limits a unit-step loop to zero or one iterations. It handles both a direct header test and the separate guard generated for a range.

The helper in this probe takes its iteration count as an argument. The compiler cannot see the caller's mask inside the helper, so the change here comes from instruction priority. In the JIT assembly, three integer products replace three shifts before the loop. The helper still has one stack value and emits 224 bytes.

The following medians compare `0ccb4a9d6` with the revised pass on the same baseline. The short probe ran 31 times after warm-up in randomized order on CPU 3. The longer probe ran 61 times. The VM remained at `55613863`. Load averaged about 22 on 16 logical CPUs. Small differences in the short runs are inconclusive.

| Workload | Saves | JIT ms before → after | AOT ms before → after |
| --- | ---: | ---: | ---: |
| Short | 0 | 12.83 → 12.81 | 10.02 → 9.72 |
| Short | 976 | 13.04 → 12.88 | 9.93 → 9.68 |
| Short | 1,000,000 | 26.98 → 26.95 | 23.47 → 23.63 |
| Longer | 200,000 | 57.53 → 56.62 | 41.41 → 41.55 |

Every run preserved its expected checksum, last coordinate and allocation count. The six cross-language programs and the register allocator microbenchmarks produced identical release HashLink bytecode on both builds.

A separate 61-run JIT comparison after rebasing onto `3493aee50` measured 56.26 ms before the pressure limit (`48f00839c`), 57.37 ms with the original limit and 56.59 ms with product priority. That leaves a 0.6% gap on this longer loop.

## Nested guards with a shared join

When both guards skip directly to the same field read, the join has three predecessors. The previous two-predecessor check left the allocation at entry. The compiler now follows single-entry guard blocks to the publishing arm. Every skipped edge supplies the original field value. The publishing edge reloads the field after mutation. An object use in an intervening guard prevents this move.

The release HashLink probe below used IR verification and compared against `964106f99`. The point has the same inline constructor as in the first probe.

```haxe
static var last:Point;

@:noInline static function test(x:Int, enabled:Bool, save:Bool):Int {
    var p = new Point(x, x + 1);
    if (enabled) {
        if (save) {
            last = p;
            p.x += 10;
        }
    }
    return p.x + p.y;
}
```

For each mask, sum `test(i & 255, (i & mask) == 0, (i & mask) == mask || mask == 1023)` over `0...100000`. Measure the change in `std.memory.Collector.allocations()` across the loop.

| Mask | Objects saved | Allocations before | Allocations after | Sum on both builds |
| --- | ---: | ---: | ---: | ---: |
| 131071 | 0 | 100,000 | 0 | 25,584,640 |
| 1023 | 98 | 100,000 | 98 | 25,585,620 |
| 0 | 100,000 | 100,000 | 100,000 | 26,584,640 |
