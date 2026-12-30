import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import driver.NamedMains;
import std.process.Environment;

/**
 * Verifies ADR 0039 Step 2 (`ParallelSafetyChecker`):
 * - Valid `@:parallel` closures reading captured data, writing disjoint `out[index] = ...`, reading `static final`
 *   immutables, and using `@:threadSafe` types compile cleanly.
 * - Mutating captured locals, maps, or arrays (non-index writes / `push`) inside a `@:parallel` closure is rejected.
 * - Transitive writes/reads of unsynchronized `static var` or mutations of `static final` containers are rejected.
 */
class ParallelSafetyMain {
	static final PRELUDE =
		'
		@:threadSafe
		class SafeCounter {
			public var value = 0;
			public function new() {}
			public function bump():Void value++;
		}

		class Pool {
			public static function forEach(count:Int, @:parallel @:escaping work:Int->Void):Void {
				for (i in 0...count)
					work(i);
			}
		}
		';

	public static function main():Void {
		expectPass("valid parallel reads, disjoint out[i], static final, @:threadSafe", PRELUDE
			+ '
			class App {
				static final SCALE = 3;
				static final safeCounter = new SafeCounter();

				public static function main():Int {
					var input = [1, 2, 3, 4];
					var out = [0, 0, 0, 0];
					var lookup:Map<String, Int> = ["a" => 10];
					var counter = new SafeCounter();
					Pool.forEach(4, i -> {
						var base = lookup.get("a");
						out[i] = input[i] * SCALE + (base == null ? 0 : base);
						counter.bump();
						safeCounter.bump();
					});
					return out[0];
				}
			}
		');

		expectFail("captured scalar mutation", "captured", PRELUDE
			+ '
			class App {
				public static function main():Int {
					var total = 0;
					Pool.forEach(4, i -> {
						total += i;
					});
					return total;
				}
			}
		');

		expectFail("captured map mutation", 'captured "cache"', PRELUDE
			+ '
			class App {
				public static function main():Int {
					var cache:Map<String, Int> = [];
					Pool.forEach(4, i -> {
						cache.set("k", i);
					});
					return 0;
				}
			}
		');

		expectFail("captured array push", "captured array", PRELUDE
			+ '
			class App {
				public static function main():Int {
					var out:Array<Int> = [];
					Pool.forEach(4, i -> {
						out.push(i);
					});
					return out.length;
				}
			}
		');

		expectFail("captured array non-index write", "non-index offset", PRELUDE
			+ '
			class App {
				public static function main():Int {
					var out = [0, 0, 0, 0];
					Pool.forEach(4, i -> {
						out[0] = i;
					});
					return out[0];
				}
			}
		');

		expectFail("transitive static var write", "unsynchronized static field", PRELUDE
			+ '
			class App {
				static var lastVersion = 0;

				static function nextVersion():Int {
					lastVersion = lastVersion + 1;
					return lastVersion;
				}

				public static function main():Int {
					var out = [0, 0, 0, 0];
					Pool.forEach(4, i -> {
						out[i] = nextVersion();
					});
					return out[0];
				}
			}
		');

		expectFail("transitive static final array mutation", "static final", PRELUDE
			+ '
			class App {
				static final scratch:Array<Int> = [];

				static function record(v:Int):Void {
					scratch.push(v);
				}

				public static function main():Int {
					Pool.forEach(4, i -> {
						record(i);
					});
					return scratch.length;
				}
			}
		');

		expectFail("captured object mutating method", 'mutating method', PRELUDE
			+ '
			class UnsafeCounter {
				public var value = 0;
				public function new() {}
				public function bump():Void value++;
			}

			class App {
				public static function main():Int {
					var counter = new UnsafeCounter();
					Pool.forEach(4, i -> {
						counter.bump();
					});
					return counter.value;
				}
			}
		');

		expectFail("captured map passed to mutating helper", 'mutating parameter', PRELUDE
			+ '
			class App {
				static function put(target:Map<String, Int>, v:Int):Void {
					target.set("k", v);
				}

				static function forward(target:Map<String, Int>, v:Int):Void {
					put(target, v);
				}

				public static function main():Int {
					var cache:Map<String, Int> = [];
					Pool.forEach(4, i -> {
						forward(cache, i);
					});
					return 0;
				}
			}
		');

		expectFail("captured map iteration (ADR 0029 walk list)", "iterate captured map", PRELUDE
			+ '
			class App {
				public static function main():Int {
					var table:Map<String, Int> = ["a" => 1];
					Pool.forEach(4, i -> {
						for (k => v in table)
							if (v == i) break;
					});
					return 0;
				}
			}
		');

		expectPass("std.thread.Guarded<T> inside @:parallel closure", 'import std.thread.Guarded;\n' + PRELUDE
			+ '
			class App {
				public static function main():Int {
					var collected = new Guarded<Array<Int>>([]);
					Pool.forEach(4, i -> {
						collected.withVoid(items -> items.push(i));
					});
					return collected.with(items -> items.length);
				}
			}
		');

		checkDefaultThreadScaling();
		println("PASS: ParallelSafetyChecker enforces ADR 0039 capture and static-state rules");
	}

	static function checkDefaultThreadScaling():Void {
		function expectThreads(actual:Null<Int>, expected:Int, label:String):Void
			if (actual != expected)
				throw 'Parallel thread scaling "$label": expected $expected, got $actual';

		expectThreads(compiler.core.Parallel.countProcessorList("0-15"), 16, "a range of processors");
		expectThreads(compiler.core.Parallel.countProcessorList("0,2-3,8"), 4, "a list of processors");
		if (compiler.core.Parallel.countProcessorList("0-3-5") != null
			|| compiler.core.Parallel.countProcessorList("") != null)
			throw "a malformed processor list counts none";
		expectThreads(compiler.core.Parallel.computeDefaultThreads(null), 4, "null");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(-4), 4, "negative");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(0), 4, "zero");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(1), 1, "1 core");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(2), 2, "2 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(4), 4, "4 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(6), 4, "6 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(8), 4, "8 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(12), 6, "12 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(16), 8, "16 cores");
		expectThreads(compiler.core.Parallel.computeDefaultThreads(32), 8, "32 cores");
		var restore = NamedMains.keeping(["HAXEON_TEST_THREADS"]);
		Environment.setVariable("HAXEON_TEST_THREADS", "6");
		expectThreads(compiler.core.Parallel.configuredThreads("HAXEON_TEST_THREADS"), 6, "valid env override");
		Environment.setVariable("HAXEON_TEST_THREADS", "9999");
		expectThreads(compiler.core.Parallel.configuredThreads("HAXEON_TEST_THREADS"), 256, "clamped env override");
		var fallback = compiler.core.Parallel.defaultThreads();
		Environment.setVariable("HAXEON_TEST_THREADS", "8abc");
		expectThreads(compiler.core.Parallel.configuredThreads("HAXEON_TEST_THREADS"), fallback,
			"malformed env override");
		Environment.setVariable("HAXEON_TEST_THREADS", "");
		restore();
	}

	static function expectPass(label:String, source:String):Void {
		var session = new Compiler("stdlib");
		session.options = new CompileOptions();
		session.update("App.hx", source);
		session.compile("App");
	}

	static function expectFail(label:String, expectedSnippet:String, source:String):Void {
		var session = new Compiler("stdlib");
		session.options = new CompileOptions();
		session.update("App.hx", source);
		try {
			session.compile("App");
		} catch (error:CompileError) {
			for (diag in error.diagnostics)
				if (diag.message.contains(expectedSnippet))
					return;
			throw 'Case "$label" failed with unexpected diagnostics: ${[for (d in error.diagnostics) d.message].join("; ")}';
		}
		throw 'Case "$label" unexpectedly compiled without a @:parallel safety error';
	}
}
