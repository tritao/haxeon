import compiler.Compiler;
import compiler.Compiler.CompileMetrics;
import compiler.backend.hl.HlWriter;
import compiler.core.DynamicJson;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.DynamicAccess;
import runtime.NumberText;
import runtime.ValueText;
import std.bytes.Bytes;
import std.code.LoadedModule;
import std.code.Patch;
import std.memory.Collector;
import std.process.Child;
import std.process.Environment;
import std.time.Clock;
import std.time.DateTime;

typedef Sample = {
	final totalMs:Float;
	final compileMs:Float;
	final runtimeMs:Float;
	final artifactBytes:Int;
	final retyped:Int;
	final regenerated:Int;
	final transactionSnapshotMs:Float;
	final frontendMs:Float;
	final typingLoweringMs:Float;
	final typerSetupMs:Float;
	final typerNoReturnMs:Float;
	final typerMetadataMs:Float;
	final typerBodiesMs:Float;
	final typerAssemblyMs:Float;
	final irAssemblyMs:Float;
	final abiPlanningMs:Float;
	final backendAssemblyMs:Float;
	final patchEncodingMs:Float;
	final finalizeMs:Float;
}

typedef Summary = {
	final samples:Int;
	final totalMs:Percentiles;
	final compileMs:Percentiles;
	final runtimeMs:Percentiles;
	final artifactBytes:Percentiles;
	final retyped:Percentiles;
	final regenerated:Percentiles;
	final transactionSnapshotMs:Percentiles;
	final frontendMs:Percentiles;
	final typingLoweringMs:Percentiles;
	final typerSetupMs:Percentiles;
	final typerNoReturnMs:Percentiles;
	final typerMetadataMs:Percentiles;
	final typerBodiesMs:Percentiles;
	final typerAssemblyMs:Percentiles;
	final irAssemblyMs:Percentiles;
	final abiPlanningMs:Percentiles;
	final backendAssemblyMs:Percentiles;
	final patchEncodingMs:Percentiles;
	final finalizeMs:Percentiles;
}

typedef Percentiles = {
	final median:Float;
	final p95:Float;
	final p99:Float;
}

class BenchmarkMain {
	static final fixtureRoot = "tests/fixtures/pragtical/";
	static final fixturePaths = [
		"pragtical/api/Plugin.hx",
		"pragtical/api/Document.hx",
		"pragtical/api/Editor.hx",
		"pragtical/plugins/PluginState.hx",
		"pragtical/plugins/SearchPlugin.hx",
		"Main.hx"
	];

	static function main():Void {
		var args = Environment.arguments(),
			iterations = intArg(args, "--iterations", 100),
			warmup = intArg(args, "--warmup", 10),
			soakIterations = intArg(args, "--soak", 1000),
			output = stringArg(args, "--json", "out/benchmark.json"),
			soakMode = stringArg(args, "--soak-mode", "combined"),
			onlySoak = args.indexOf("--only-soak") >= 0,
			onlyScale = args.indexOf("--only-scale") >= 0,
			scaleIterations = intArg(args, "--scale-iterations", 10);
		if (iterations < 1 || warmup < 0 || soakIterations < 1)
			throw "benchmark counts must be positive (warmup may be zero)";
		if (["combined", "compiler", "runtime"].indexOf(soakMode) < 0)
			throw "--soak-mode must be combined, compiler, or runtime";

		var results:Dynamic = {},
			scenarios = [
				{name: "cold_compile_load", run: coldCompileLoad},
				{name: "noop_rebuild", run: noopRebuild},
				{name: "body_edit_patch", run: bodyEditPatch},
				{name: "signature_edit_reload", run: signatureEditReload},
				{name: "structural_edit_reload", run: structuralEditReload}
			];
		if (!onlySoak && !onlyScale)
			for (scenario in scenarios) {
				for (_ in 0...warmup)
					scenario.run();
				var samples = [for (_ in 0...iterations) scenario.run()];
				DynamicAccess.setField(results, scenario.name, summarize(samples));
			}
		if (!onlyScale)
			DynamicAccess.setField(results, soakMode + "_patch_soak", patchSoak(soakIterations, soakMode));
		if (onlyScale)
			for (size in parseSizes(stringArg(args, "--scales", "10,100,1000")))
				DynamicAccess.setField(results, "scale_" + size, scaleBenchmark(size, scaleIterations));
		var report = {
			version: 1,
			generatedAt: DateTime.now().toIso(),
			iterations: iterations,
			warmup: warmup,
			soakIterations: soakIterations,
			soakMode: soakMode,
			scaleIterations: onlyScale ? scaleIterations : 0,
			platform: HostSystem.systemName(),
			results: results
		};
		var slash = output.utf8Bytes().lastIndexOf("/");
		var directory = slash < 0 ? "." : output.utf8Bytes().take(slash);
		if (!HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
		HostFiles.writeText(output, DynamicJson.stringify(report, "  ") + "\n");
		printSummary(results);
		println('JSON: $output');
	}

	static function coldCompileLoad():Sample {
		var started = stamp(),
			compiler = fixtureCompiler(),
			build = compiler.compile("Main"),
			compileDone = stamp(),
			bytes = HlWriter.encode(build.module),
			module = LoadedModule.load(bytes, build.runtimeIdentity).unwrap();
		module.dispose();
		return sample(started, compileDone, stamp(), bytes.length, build.metrics.retypedFunctions,
			build.metrics.regeneratedFunctions, build.metrics);
	}

	static function noopRebuild():Sample {
		var compiler = fixtureCompiler();
		compiler.compile("Main");
		var started = stamp(), build = compiler.compile("Main"), done = stamp();
		return sample(started, done, done, 0, build.metrics.retypedFunctions, build.metrics.regeneratedFunctions,
			build.metrics);
	}

	static function bodyEditPatch():Sample {
		var compiler = fixtureCompiler(),
			initial = compiler.compile("Main"),
			module = LoadedModule.load(HlWriter.encode(initial.module), initial.runtimeIdentity).unwrap(),
			source = fixture("pragtical/plugins/SearchPlugin.hx");
		compiler.update("pragtical/plugins/SearchPlugin.hx",
			source.replace("state.cursor + 1", "state.cursor + 2"));
		var started = stamp(),
			build = compiler.compile("Main"),
			compileDone = stamp();
		module.apply(new Patch(initial.revision, build.revision, build.patchBytes, build.changedFunctions)).unwrap();
		var done = stamp();
		module.dispose();
		return sample(started, compileDone, done, build.patchBytes.length, build.metrics.retypedFunctions,
			build.metrics.regeneratedFunctions, build.metrics);
	}

	static function signatureEditReload():Sample {
		var compiler = fixtureCompiler(),
			initial = compiler.compile("Main"),
			module = LoadedModule.load(HlWriter.encode(initial.module), initial.runtimeIdentity).unwrap(),
			plugin = fixture("pragtical/plugins/SearchPlugin.hx");
		plugin = plugin.replace("public function find():Int", "public function find(step:Int):Int");
		plugin = plugin.replace("state.cursor + 1", "state.cursor + step");
		plugin = plugin.replace("this.find()", "this.find(1)");
		compiler.update("pragtical/plugins/SearchPlugin.hx", plugin);
		return compileReload(compiler, module);
	}

	static function structuralEditReload():Sample {
		var compiler = fixtureCompiler(),
			initial = compiler.compile("Main"),
			module = LoadedModule.load(HlWriter.encode(initial.module), initial.runtimeIdentity).unwrap(),
			editor = fixture("pragtical/api/Editor.hx");
		compiler.update("pragtical/api/Editor.hx",
			editor.replace("public var documents:Array<Document>;",
			"public var documents:Array<Document>; public var generation:Int;"));
		return compileReload(compiler, module);
	}

	static function compileReload(compiler:Compiler, oldModule:LoadedModule):Sample {
		var started = stamp(),
			build = compiler.compile("Main"),
			compileDone = stamp(),
			bytes = HlWriter.encode(build.module),
			module = LoadedModule.load(bytes, build.runtimeIdentity).unwrap(),
			done = stamp();
		oldModule.dispose();
		module.dispose();
		return sample(started, compileDone, done, bytes.length, build.metrics.retypedFunctions,
			build.metrics.regeneratedFunctions, build.metrics);
	}

	static function patchSoak(iterations:Int, mode:String):Dynamic {
		var compiler = fixtureCompiler(),
			initial = compiler.compile("Main"),
			module = LoadedModule.load(HlWriter.encode(initial.module), initial.runtimeIdentity).unwrap(),
			source = fixture("pragtical/plugins/SearchPlugin.hx"),
			revision = initial.revision,
			samples:Array<Sample> = [];
		Collector.collectFully();
		var rssBefore = residentKb(), heapBefore = Collector.heapBytes().toFloat();
		if (mode == "runtime") {
			var patches:Array<{
				base:Int,
				revision:Int,
				bytes:Bytes,
				functions:Array<Int>
			}> = [];
			for (i in 0...iterations) {
				var replacement = i % 2 == 0 ? "state.cursor + 2" : "state.cursor + 3";
				compiler.update("pragtical/plugins/SearchPlugin.hx",
					source.replace("state.cursor + 1", replacement));
				var build = compiler.compile("Main");
				patches.push({
					base: revision,
					revision: build.revision,
					bytes: build.patchBytes,
					functions: build.changedFunctions
				});
				revision = build.revision;
			}
			Collector.collectFully();
			rssBefore = residentKb();
			heapBefore = Collector.heapBytes().toFloat();
			for (patch in patches) {
				var started = stamp();
				module.apply(new Patch(patch.base, patch.revision, patch.bytes, patch.functions)).unwrap();
				samples.push(sample(started, started, stamp(), patch.bytes.length, 0, 0));
			}
			return finishSoak(samples, module, rssBefore, heapBefore);
		}
		for (i in 0...iterations) {
			var replacement = i % 2 == 0 ? "state.cursor + 2" : "state.cursor + 3";
			compiler.update("pragtical/plugins/SearchPlugin.hx",
				source.replace("state.cursor + 1", replacement));
			var started = stamp(),
				build = compiler.compile("Main"),
				compileDone = stamp();
			if (mode == "combined")
				module.apply(new Patch(revision, build.revision, build.patchBytes, build.changedFunctions)).unwrap();
			samples.push(sample(started, compileDone, stamp(), build.patchBytes.length, build.metrics.retypedFunctions,
				build.metrics.regeneratedFunctions,
				build.metrics));
			revision = build.revision;
		}
		return finishSoak(samples, module, rssBefore, heapBefore);
	}

	static function finishSoak(samples:Array<Sample>, module:LoadedModule, rssBefore:Int, heapBefore:Float):Dynamic {
		Collector.collectFully();
		var rssAfter = residentKb(), result:Dynamic = summarize(samples);
		DynamicAccess.setField(result, "rssBeforeKb", rssBefore);
		DynamicAccess.setField(result, "rssAfterKb", rssAfter);
		DynamicAccess.setField(result, "rssGrowthKb", rssAfter - rssBefore);
		DynamicAccess.setField(result, "heapBeforeBytes", heapBefore);
		DynamicAccess.setField(result, "heapAfterBytes", Collector.heapBytes().toFloat());
		DynamicAccess.setField(result, "heapGrowthBytes", Collector.heapBytes().toFloat() - heapBefore);
		DynamicAccess.setField(result, "patchJitCount", module.stats().patchJits);
		DynamicAccess.setField(result, "liveCodeAllocations", module.stats().liveAllocations);
		DynamicAccess.setField(result, "retiredCodeAllocations", module.stats().retiredCodeAllocations);
		module.dispose();
		return result;
	}

	static function fixtureCompiler():Compiler {
		var compiler = new Compiler("stdlib");
		for (path in fixturePaths)
			compiler.update(path, fixture(path));
		return compiler;
	}

	static function scaleBenchmark(size:Int, iterations:Int):Dynamic {
		if (size < 3)
			throw "scale sizes must contain at least three modules";
		var result:Dynamic = {};
		for (scenario in [
			"cold_compile",
			"noop_rebuild",
			"leaf_body_edit",
			"central_body_edit",
			"broad_signature_edit"
		])
			DynamicAccess.setField(result, scenario,
				summarize([for (_ in 0...iterations) scaleSample(size, scenario)]));
		DynamicAccess.setField(result, "memory", scaleMemory(size));
		return result;
	}

	static function scaleMemory(size:Int):Dynamic {
		Collector.collectFully();
		var rssBefore = residentKb(),
			heapBefore = Collector.heapBytes().toFloat(),
			compiler = generatedCompiler(size);
		compiler.compile("Main");
		Collector.collectFully();
		var rssAfter = residentKb(), heapAfter = Collector.heapBytes().toFloat();
		return {
			rssBeforeKb: rssBefore,
			rssAfterKb: rssAfter,
			rssGrowthKb: rssAfter - rssBefore,
			heapBeforeBytes: heapBefore,
			heapAfterBytes: heapAfter,
			heapGrowthBytes: heapAfter - heapBefore
		};
	}

	static function scaleSample(size:Int, scenario:String):Sample {
		var compiler = generatedCompiler(size), started = stamp();
		if (scenario != "cold_compile") {
			compiler.compile("Main");
			started = stamp();
			switch scenario {
				case "noop_rebuild":
				case "leaf_body_edit":
					compiler.update(nodePath(size - 3), "function value():Int { return Core.value() + 1; }");
				case "central_body_edit":
					compiler.update(nodePath(0), nodeSource(0, size - 2, true));
				case "broad_signature_edit":
					compiler.update("Core.hx", "function value(offset:Int):Int { return 1 + offset; }");
					for (index in 0...(size - 2))
						if (isLeaf(index, size - 2))
							compiler.update(nodePath(index), "function value():Int { return Core.value(0); }");
				default:
			}
		}
		var build = compiler.compile("Main"),
			compileDone = stamp(),
			artifactBytes = scenario == "cold_compile" ? HlWriter.encode(build.module)
				.length : build.patchBytes != null ? build.patchBytes.length : build.changedFunctions.length == 0
				&& !build.requiresReload ? 0 : HlWriter.encode(build.module).length;
		return sample(started, compileDone, compileDone, artifactBytes, build.metrics.retypedFunctions,
			build.metrics.regeneratedFunctions, build.metrics);
	}

	static function generatedCompiler(size:Int):Compiler {
		var compiler = new Compiler("stdlib"), nodes = size - 2;
		compiler.update("Core.hx", "function value():Int { return 1; }");
		for (index in 0...nodes)
			compiler.update(nodePath(index), nodeSource(index, nodes, false));
		compiler.update("Main.hx", "function main():Int { return Node0.value(); }");
		return compiler;
	}

	static function nodeSource(index:Int, nodes:Int, changed:Bool):String {
		var left = index * 2 + 1, right = left + 1;
		if (left >= nodes)
			return "function value():Int { return Core.value(); }";
		var expression = "Node" + left + ".value()";
		if (right < nodes)
			expression += " + Node" + right + ".value()";
		if (changed)
			expression += " + 1";
		return "function value():Int { return " + expression + "; }";
	}

	static function isLeaf(index:Int, nodes:Int):Bool
		return index * 2 + 1 >= nodes;

	static function nodePath(index:Int):String
		return "Node" + index + ".hx";

	static function parseSizes(value:String):Array<Int> {
		var result:Array<Int> = [];
		for (part in value.split(",")) {
			var size = NumberText.parseIntPrefix(part.trim());
			if (size == null || size < 3)
				throw 'invalid scale size "$part"';
			result.push(size);
		}
		return result;
	}

	static function fixture(path:String):String {
		var diskPath = path == "Main.hx" ? fixtureRoot + "pragtical/app/Main.hx" : fixtureRoot + path;
		return HostFiles.readText(diskPath);
	}

	static function sample(started:Float, compileDone:Float, done:Float, bytes:Int, retyped:Int, regenerated:Int,
			?metrics:CompileMetrics):Sample
		return {
			totalMs: (done - started) * 1000.0,
			compileMs: (compileDone - started) * 1000.0,
			runtimeMs: (done - compileDone) * 1000.0,
			artifactBytes: bytes,
			retyped: retyped,
			regenerated: regenerated,
			transactionSnapshotMs: metrics == null ? 0.0 : metrics.transactionSnapshotMs,
			frontendMs: metrics == null ? 0.0 : metrics.frontendMs,
			typingLoweringMs: metrics == null ? 0.0 : metrics.typingLoweringMs,
			typerSetupMs: metrics == null ? 0.0 : metrics.typerSetupMs,
			typerNoReturnMs: metrics == null ? 0.0 : metrics.typerNoReturnMs,
			typerMetadataMs: metrics == null ? 0.0 : metrics.typerMetadataMs,
			// The compiler reports class bodies, function bodies and generated code apart; this report keeps their sum.
			typerBodiesMs: metrics == null
				? 0.0 : metrics.typerClassBodiesMs + metrics.typerFunctionBodiesMs + metrics.typerGeneratedMs,
			typerAssemblyMs: metrics == null ? 0.0 : metrics.typerAssemblyMs,
			irAssemblyMs: metrics == null ? 0.0 : metrics.irAssemblyMs,
			abiPlanningMs: metrics == null ? 0.0 : metrics.abiPlanningMs,
			backendAssemblyMs: metrics == null ? 0.0 : metrics.backendAssemblyMs,
			patchEncodingMs: metrics == null ? 0.0 : metrics.patchEncodingMs,
			finalizeMs: metrics == null ? 0.0 : metrics.finalizeMs
		};

	static function summarize(samples:Array<Sample>):Summary
		return {
			samples: samples.length,
			totalMs: percentiles([for (value in samples) value.totalMs]),
			compileMs: percentiles([for (value in samples) value.compileMs]),
			runtimeMs: percentiles([for (value in samples) value.runtimeMs]),
			artifactBytes: percentiles([for (value in samples) value.artifactBytes]),
			retyped: percentiles([for (value in samples) value.retyped]),
			regenerated: percentiles([for (value in samples) value.regenerated]),
			transactionSnapshotMs: percentiles([for (value in samples) value.transactionSnapshotMs]),
			frontendMs: percentiles([for (value in samples) value.frontendMs]),
			typingLoweringMs: percentiles([for (value in samples) value.typingLoweringMs]),
			typerSetupMs: percentiles([for (value in samples) value.typerSetupMs]),
			typerNoReturnMs: percentiles([for (value in samples) value.typerNoReturnMs]),
			typerMetadataMs: percentiles([for (value in samples) value.typerMetadataMs]),
			typerBodiesMs: percentiles([for (value in samples) value.typerBodiesMs]),
			typerAssemblyMs: percentiles([for (value in samples) value.typerAssemblyMs]),
			irAssemblyMs: percentiles([for (value in samples) value.irAssemblyMs]),
			abiPlanningMs: percentiles([for (value in samples) value.abiPlanningMs]),
			backendAssemblyMs: percentiles([for (value in samples) value.backendAssemblyMs]),
			patchEncodingMs: percentiles([for (value in samples) value.patchEncodingMs]),
			finalizeMs: percentiles([for (value in samples) value.finalizeMs])
		};

	static function percentiles(values:Array<Float>):Percentiles {
		values.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		return {median: percentile(values, 0.50), p95: percentile(values, 0.95), p99: percentile(values, 0.99)};
	}

	static function percentile(values:Array<Float>, quantile:Float):Float
		return values[Math.ceil(quantile * values.length) - 1];

	static function printSummary(results:Dynamic):Void {
		println("scenario                    median ms    p95 ms    p99 ms    bytes");
		for (name in DynamicAccess.fields(results)) {
			var result:Dynamic = DynamicAccess.field(results, name),
				total:Dynamic = DynamicAccess.field(result, "totalMs"),
				bytes:Dynamic = DynamicAccess.field(result, "artifactBytes");
			if (total == null) {
				for (scenario in DynamicAccess.fields(result))
					if (DynamicAccess.hasField(DynamicAccess.field(result, scenario), "totalMs"))
						printSummaryRow(name + "/" + scenario, DynamicAccess.field(result, scenario));
				continue;
			}
			printSummaryRow(name, result);
		}
	}

	static function printSummaryRow(name:String, result:Dynamic):Void {
		var total:Dynamic = DynamicAccess.field(result, "totalMs"),
			bytes:Dynamic = DynamicAccess.field(result, "artifactBytes");
		println(name.padEnd(28, " ") + format(total.median).padStart(10, " ") + format(total.p95).padStart(10, " ")
			+ format(total.p99).padStart(10, " ") + format(bytes.median).padStart(9, " "));
	}

	static function format(value:Float):String
		return ValueText.of(Math.round(value * 100.0) / 100.0);

	static function stamp():Float
		return Clock.unixTime();

	static function residentKb():Int {
		var process:Null<Child> = null;
		try {
			var started = ProcessStatus.start("sh", ["-c", "ps -o rss= -p $PPID"]);
			process = started;
			var value =
				NumberText.parseIntPrefix(ProcessStatus.readAll(ProcessStatus.output(started)).toString().trim());
			started.close();
			return value == null ? -1 : value;
		} catch (_:Exception) {
			process?.close();
			return -1;
		}
	}

	static function intArg(args:Array<String>, name:String, fallback:Int):Int {
		var value = stringArg(args, name, null);
		return value == null ? fallback : NumberText.parseIntPrefix(value);
	}

	static function stringArg(args:Array<String>, name:String, fallback:String):String {
		var index = args.indexOf(name);
		return index < 0 || index + 1 >= args.length ? fallback : args[index + 1];
	}
}
