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
