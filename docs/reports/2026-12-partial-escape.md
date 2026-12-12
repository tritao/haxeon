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
