import compiler.ir.Ir.IrType;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QuerySummary;
import platform.Console;
import runtime.NumberText;
import std.io.BufferedReader;
import std.io.Stdio;
import std.process.Environment;

/**
 * What one per-function stage costs per function on a warm build, the stage driver (`IrFunctionStages.run`: a computed kind per
 * stage keyed by function symbol, its facts a kind of their own, `IrStageFacts`) against the bare engine loop (the same kind, its
 * whole-program step a summary over per-function contributions). See `docs/design/QUERY_ENGINE.md`, "Per-access costs", and `measure.py`,
 * which builds this with the checkout's compiler and counts main-thread instructions.
 *
 *     StageCostMain DRIVER CASE STAGES FUNCTIONS BUILDS
 *
 * DRIVER is `driver` or `engine`. CASE:
 *   held       every function held, the stage reads nothing but its input
 *   held1      held, each rewrite read one whole-program fact (driver: an `IrStageFacts` fact; engine: a summary key)
 *   held3      held, three facts each
 *   cutoff     every function rewritten (one fact it read changed) to a function equal to the one kept
 * DRIVER `access` measures one engine access per key instead (CASE: base, put, current, current2, contribute, holds,
 * recompute, has), each build doing what `base` does and then the access once per key; STAGES is ignored.
 * DRIVER `inliner` runs the inliner (`IrInliner.run`) as a compile server does, on a program whose callers each splice three
 * leaves (CASE: `held`, every function given as the object it was; `cutoff`, every function given as an equal copy, so each is
 * inlined again to the form it had); STAGES is ignored.
 * DRIVER `value-arrays` runs the value array rewrite (`IrValueArrayProgramRewrite.rewriteAll`) as a compile server's target stages do,
 * on a program a tenth of whose functions allocate and take an array of a value object (CASE: `held`, every function given as the
 * object it was; `edit`, a tenth of the other functions and a tenth of the array users given as equal copies); STAGES is ignored.
 * A cold build and a warm one run first; then it prints `ready`, waits for a line on standard input, runs BUILDS warm builds,
 * prints `done` and waits for another line, so that `measure.py` counts only the warm builds.
 */
class StageCostMain {
	static inline final FACT_KEYS = 64;

	static function main() {
		var args = Environment.arguments();
		if (args.length != 5) {
			println("usage: StageCostMain driver|engine|access CASE STAGES FUNCTIONS BUILDS");
			Environment.exit(2);
		}
		var driver = args[0],
			scenario = args[1],
			stages = NumberText.parseIntPrefix(args[2]) ?? 0,
			count = NumberText.parseIntPrefix(args[3]) ?? 0,
			builds = NumberText.parseIntPrefix(args[4]) ?? 0;
		var reads = switch scenario {
			case _ if (driver == "access" || driver == "inliner" || driver == "value-arrays"): 0;
			case "held": 0;
			case "held1": 1;
			case "held3": 3;
			case "cutoff": 1;
			case _: throw "unknown case " + scenario;
		}
		var cutoff = scenario == "cutoff";
		var functions = [for (index in 0...count) {
			var builder = new IrBuilder();
			builder.returnValue(builder.add(builder.constInt(index), builder.constInt(1)));
			new IrFunction("bench.F" + index + ".run", builder.arguments, IrType.I32, builder.blocks, Ordinary);
		}];
		var run:Int->Void = switch driver {
			case "driver": stageDriver(functions, stages, reads, cutoff);
			case "engine": engineDriver(functions, stages, reads, cutoff);
			case "access": accessDriver(functions, scenario);
			case "inliner": inlinerDriver(count, scenario == "cutoff");
			case "value-arrays": valueArrayDriver(count, scenario == "edit");
			case _: throw "unknown driver " + driver;
		}
		run(0);
		run(1);
		var input = new BufferedReader(Stdio.stdin());
		println("ready");
		Console.flush();
		_ = input.readLine().unwrap();
		for (build in 2...builds + 2)
			run(build);
		println("done");
		Console.flush();
		_ = input.readLine().unwrap();
	}

	/** The stage driver: the input put into the session's database, then each stage run through its kind. */
	static function stageDriver(functions:Array<IrFunction>, stages:Int, reads:Int, cutoff:Bool):Int->Void {
		var database = new QueryDatabase();
		var memos = new IrStageMemos(database,
			database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)));
		var names = [for (stage in 0...stages) "stage" + stage];
		var passes = [for (_ in 0...stages) new BenchPass(reads, cutoff)];
		return (build:Int) -> {
			database.newRevision();
			var list = functions.copy();
			memos.startBuild(list, false);
			for (stage in 0...stages) {
				passes[stage].build = build;
				list = IrFunctionStages.run(names[stage], passes[stage], list, memos);
			}
		};
	}

	/**
	 * The engine's driver as slice 3 runs a stage: the contributions given to the stage's summary, then each function's memo
	 * verified, or computed with its reads recorded.
	 */
	static function engineDriver(functions:Array<IrFunction>, stages:Int, reads:Int, cutoff:Bool):Int->Void {
		var database = new QueryDatabase();
		var generation = database.register(new ComputedQueryKind<IrFunction>("ir-generation",
			IrFunctionStateEquality.same));
		var kinds = [for (stage in 0...stages)
			database.register(new ComputedQueryKind<IrFunction>("stage" + stage, IrFunctionStateEquality.same))];
		var summaries = [for (stage in 0...stages) database.register(new QuerySummary("stage" + stage + ":summary"))];
		var count = functions.length, keys = [for (fn in functions) fn.symbol.id];
		// What each function contributes: one key of the summary, the same array every build.
		var made:Array<Array<Int>> = [];
		for (index in 0...count)
			made.push([index % FACT_KEYS]);
		// One contributor beyond the functions names the key every rewrite reads in the cutoff case, every other build.
		var flipper = count + 1, flipKey = FACT_KEYS, flipped = [flipKey], none:Array<Int> = [];
		return (build:Int) -> {
			database.newRevision();
			for (index in 0...count)
				generation.put(database, keys[index], functions[index]);
			var output:Array<IrFunction> = [];
			for (stage in 0...stages) {
				var kind = kinds[stage], previous = stage == 0 ? generation : kinds[stage - 1];
				var summary = summaries[stage];
				if (reads > 0) {
					// Each contribution is made of the function alone: kept while the stage's input is.
					summary.open(database);
					for (index in 0...count) {
						var key = keys[index];
						if (!summary.holds(database, key, previous))
							summary.contribute(database, key, made[index]);
					}
					if (cutoff)
						summary.contribute(database, flipper, build % 2 == 0 ? flipped : none);
					summary.close(database);
				}
				output = [];
				output.resize(count);
				for (index in 0...count) {
					var key = keys[index], slot = kind.slotFor(key);
					if (kind.current(database, slot)) {
						output[index] = kind.value(slot);
						continue;
					}
					kind.begin(database, slot);
					var fn = previous.get(database, key), _ = 0;
					if (cutoff)
						summary.has(database, flipKey);
					else
						for (read in 0...reads)
							if (summary.has(database, (index + read) % FACT_KEYS))
								sum++;
					output[index] = kind.end(database, slot, cutoff ? fn.withBlocks(fn.blocks) : fn);
				}
			}
		};
	}

	/**
	 * The inliner on `count` functions, a quarter of them leaves of a few instructions that the others splice, three each: given the
	 * same objects every build, or with `copies` equal copies of them.
	 */
	static function inlinerDriver(count:Int, copies:Bool):Int->Void {
		var database = new QueryDatabase();
		var memos = new IrStageMemos(database,
			database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)));
		var leaves = count >> 2, functions:Array<IrFunction> = [];
		for (index in 0...count) {
			var builder = new IrBuilder(), value = builder.argument("value", IrType.I32);
			if (index < leaves)
				for (step in 0...4)
					value = builder.add(value, builder.constInt(index + step));
			else
				for (call in 0...3)
					value = builder.add(builder.call("bench.L" + ((index * 7 + call * 13) % leaves) + ".run",
						[value], IrType.I32),
						builder.constInt(call));
			builder.returnValue(value);
			functions.push(new IrFunction((index < leaves ? "bench.L" : "bench.F") + index + ".run", builder.arguments,
				IrType.I32,
				builder.blocks, Ordinary));
		}
		var entry = "bench.F" + (count - 1) + ".run";
		return (build:Int) -> {
			database.newRevision();
			var program = new compiler.ir.Ir.IrProgram(entry);
			program.functions = copies ? [for (fn in functions) fn.withBlocks(fn.blocks)] : functions.copy();
			memos.startBuild(program.functions, false);
			memos.bodies = true;
			compiler.ir.passes.IrInliner.run(program, compiler.ir.pipeline.TargetProfile.hashLink,
				new compiler.CompileOptions({keepSession: true}), null, memos);
		};
	}

	/**
	 * The value array rewrite on `count` functions, every tenth of which allocates an array of a value object and takes one, the rest
	 * arithmetic: given the same objects every build, or with `edits` a tenth of the others and a tenth of the array users as equal
	 * copies.
	 */
	static function valueArrayDriver(count:Int, edits:Bool):Int->Void {
		var database = new QueryDatabase();
		var memos = new IrStageMemos(database,
			database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)));
		var scratch = new compiler.ir.IrPassScratch();
		var element:IrType = Obj("bench.Record"), functions:Array<IrFunction> = [];
		for (index in 0...count) {
			var builder = new IrBuilder(), value = builder.argument("value", IrType.I32);
			if (index % 10 == 0) {
				builder.argument("items", Array(element));
				builder.call(compiler.ir.passes.arrays.IrArrayFactory.NAME, [value], Array(element));
			}
			for (step in 0...4)
				value = builder.add(value, builder.constInt(index + step));
			builder.returnValue(value);
			var fn = new IrFunction("bench.F" + index + ".run", builder.arguments, IrType.I32, builder.blocks,
				Ordinary);
			// Past the encode point a function's body is frozen, so a stage edits a copy.
			fn.encodedBody(scratch.bodyBuilder);
			fn.freezeBody(scratch.bodyBuilder);
			functions.push(fn);
		}
		return (build:Int) -> {
			database.newRevision();
			var program = new compiler.ir.Ir.IrProgram("bench.F0.run");
			program.objects.push({
				name: "bench.Record",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "x", type: IrType.I32}, {name: "y", type: IrType.F64}]
			});
			program.functions = [for (index in 0...count) {
				var fn = functions[index];
				edits && (index % 10 == 5 || index % 100 == 0) ? fn.withBlocks(fn.blocks) : fn;
			}];
			memos.startBuild(program.functions, false);
			memos.bodies = true;
			compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewriteAll(program, 64,
				compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget.HashLink, scratch, memos);
		};
	}

	/**
	 * One access per key and build, after the input is put (`base`, which puts each function again, the same object): `current`
	 * verifies a held key reading its input; `current2` one reading its input and a summary key; `contribute` gives a summary the
	 * contribution it holds; `holds` keeps it instead, as made of the input; `recompute` computes a key again to the value kept
	 * (begin, a read of the input, end); `has` reads a summary key in a frame.
	 */
	static function accessDriver(functions:Array<IrFunction>, access:String):Int->Void {
		var database = new QueryDatabase();
		var generation = database.register(new ComputedQueryKind<IrFunction>("ir-generation",
			IrFunctionStateEquality.same));
		var stage = database.register(new ComputedQueryKind<IrFunction>("stage", IrFunctionStateEquality.same));
		var summary = database.register(new QuerySummary("summary"));
		var count = functions.length, keys = [for (fn in functions) fn.symbol.id];
		var made:Array<Array<Int>> = [];
		for (index in 0...count)
			made.push([index % FACT_KEYS]);
		var reads = access == "current2" ? 1 : 0;
		return (build:Int) -> {
			database.newRevision();
			for (index in 0...count)
				generation.put(database, keys[index], functions[index]);
			if (build == 0) {
				summary.open(database);
				for (index in 0...count)
					summary.contribute(database, keys[index], made[index]);
				summary.close(database);
				for (index in 0...count) {
					var key = keys[index], slot = stage.slotFor(key);
					stage.begin(database, slot);
					var fn = generation.get(database, key);
					if (reads > 0)
						summary.has(database, index % FACT_KEYS);
					stage.end(database, slot, fn);
				}
				return;
			}
			switch access {
				case "base":
				case "current" | "current2":
					for (index in 0...count) {
						var slot = stage.slotOf(keys[index]);
						if (!stage.current(database, slot) || stage.value(slot) == null)
							throw "not held";
					}
				case "contribute":
					summary.open(database);
					for (index in 0...count)
						summary.contribute(database, keys[index], made[index]);
					summary.close(database);
				case "holds":
					summary.open(database);
					for (index in 0...count)
						if (!summary.holds(database, keys[index], generation))
							throw "not held";
					summary.close(database);
				case "recompute":
					for (index in 0...count) {
						var key = keys[index], slot = stage.slotOf(key);
						stage.begin(database, slot);
						stage.end(database, slot, generation.get(database, key));
					}
				case "has":
					database.beginRecording();
					for (index in 0...count)
						summary.has(database, index % FACT_KEYS);
					database.endRecording();
				case _:
					throw "unknown access " + access;
			}
		};
	}
}

/** A stage that leaves each function alone (or, in the cutoff case, makes an equal copy), reading `reads` facts per rewrite. */
class BenchPass extends IrFunctionPass {
	final reads:Int;
	final cutoff:Bool;
	final keys = [for (index in 0...65) "fact" + index];
	final counts:Array<Int> = [];

	public var build = 0;

	public function new(reads:Int, cutoff:Bool) {
		this.reads = reads;
		this.cutoff = cutoff;
	}

	override public function summarize(fn:IrFunction):Int
		return fn.symbol.id % 64;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		if (reads == 0)
			return;
		counts.truncate(0);
		for (_ in 0...64)
			counts.push(0);
		for (summary in summaries)
			counts[summary]++;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (cutoff) {
			reader.read(0, keys[64]);
			return fn.withBlocks(fn.blocks);
		}
		for (read in 0...reads)
			reader.read(0, keys[(fn.symbol.id + read) % 64]);
		return fn;
	}

	override public function fact(kind:Int, key:String):Int
		return key == keys[64] ? build % 2 : counts[NumberText.parseIntPrefix(key.utf8Bytes().drop(4)) ?? 0];

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
