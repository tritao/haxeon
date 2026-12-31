import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.BuildRetentionPolicy;
import compiler.compilation.CompilationContext;

/** Verifies `BuildRetentionPolicy` invariants across all 128 flag combinations, key build modes, and `CompilationContext` wiring. */
class BuildRetentionPolicyMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		exhaustive();
		scenarios();
		contextWiring();
		checkRetention();
		println("PASS: BuildRetentionPolicy invariants, build modes, and CompilationContext wiring hold");
	}

	static function exhaustive():Void {
		var flags = [false, true];
		var checked = 0;
		for (keepSession in flags)
			for (releaseSyntaxAfterTyping in flags)
				for (livePatching in flags)
					for (checkReuse in flags)
						for (indexSemantics in flags)
							for (lowerToIr in flags)
								for (describesRuntimeAbi in flags) {
									var p = BuildRetentionPolicy.compute(keepSession, releaseSyntaxAfterTyping,
										livePatching, checkReuse, indexSemantics, lowerToIr, describesRuntimeAbi);
									var label =
										'keep=$keepSession relSyntax=$releaseSyntaxAfterTyping live=$livePatching reuse=$checkReuse index=$indexSemantics lower=$lowerToIr abi=$describesRuntimeAbi';
									// Analysis-only builds never drop syntax, typed AST, or IR.
									if (!lowerToIr) {
										expect(!p.releaseParsesAfterAssembly && !p.releaseBodiesAfterTyping
											&& !p.releaseExpressionsAfterTyping && !p.releaseSyntaxAfterTables
											&& !p.releaseAssemblySyntaxAfterTables && !p.releaseTypedAfterTables
											&& !p.releaseGeneratedIrBeforePipeline
											&& !p.releasePipelineTablesAfterAssemble
											&& !p.releaseCachedBeforeTargetPasses,
											'analysis build must retain everything ($label)');
									}
									// Kept sessions without explicit syntax release retain everything.
									if (keepSession && !releaseSyntaxAfterTyping) {
										expect(!p.releaseParsesAfterAssembly && !p.releaseBodiesAfterTyping
											&& !p.releaseExpressionsAfterTyping && !p.releaseSyntaxAfterTables
											&& !p.releaseAssemblySyntaxAfterTables && !p.releaseTypedAfterTables
											&& !p.releaseGeneratedIrBeforePipeline
											&& !p.releasePipelineTablesAfterAssemble
											&& !p.releaseCachedBeforeTargetPasses,
											'kept session without releaseSyntaxAfterTyping must retain everything ($label)');
									}
									// Guard invariants.
									if (indexSemantics)
										expect(!p.releaseParsesAfterAssembly,
											'indexSemantics keeps parses after assembly ($label)');
									if (livePatching)
										expect(!p.releaseExpressionsAfterTyping && !p.releaseGeneratedIrBeforePipeline
											&& !p.releasePipelineTablesAfterAssemble,
											'livePatching keeps expressions, pre-pipeline IR, and pipeline tables ($label)');
									if (checkReuse)
										expect(!p.releaseExpressionsAfterTyping && !p.releaseAssemblySyntaxAfterTables,
											'checkReuse keeps expressions and assembly syntax ($label)');
									if (describesRuntimeAbi)
										expect(!p.releaseGeneratedIrBeforePipeline,
											'describesRuntimeAbi keeps generated IR until fingerprints are computed ($label)');
									// Monotonic implications between phases.
									if (p.releaseParsesAfterAssembly)
										expect(p.releaseBodiesAfterTyping,
											'releaseParsesAfterAssembly implies releaseBodiesAfterTyping ($label)');
									if (p.releaseExpressionsAfterTyping)
										expect(p.releaseBodiesAfterTyping,
											'releaseExpressionsAfterTyping implies releaseBodiesAfterTyping ($label)');
									if (p.releaseBodiesAfterTyping)
										expect(p.releaseSyntaxAfterTables,
											'releaseBodiesAfterTyping implies releaseSyntaxAfterTables ($label)');
									if (p.releaseAssemblySyntaxAfterTables)
										expect(p.releaseSyntaxAfterTables,
											'releaseAssemblySyntaxAfterTables implies releaseSyntaxAfterTables ($label)');
									if (p.releaseGeneratedIrBeforePipeline)
										expect(p.releasePipelineTablesAfterAssemble,
											'releaseGeneratedIrBeforePipeline implies releasePipelineTablesAfterAssemble ($label)');
									if (p.releasePipelineTablesAfterAssemble)
										expect(p.releaseCachedBeforeTargetPasses,
											'releasePipelineTablesAfterAssemble implies releaseCachedBeforeTargetPasses ($label)');
									expect(p.releaseCachedBeforeTargetPasses == p.releaseTypedAfterTables,
										'releaseCachedBeforeTargetPasses matches releaseTypedAfterTables ($label)');
									checked++;
								}
		expect(checked == 128, 'expected 128 combinations, checked $checked');
	}

	static function scenarios():Void {
		// One-shot plain HashLink build: releases at every boundary.
		var oneShotPlain = BuildRetentionPolicy.compute(false, false, false, false, false, true, false);
		expect(oneShotPlain.releaseParsesAfterAssembly && oneShotPlain.releaseBodiesAfterTyping
			&& oneShotPlain.releaseExpressionsAfterTyping && oneShotPlain.releaseSyntaxAfterTables
			&& oneShotPlain.releaseAssemblySyntaxAfterTables && oneShotPlain.releaseTypedAfterTables
			&& oneShotPlain.releaseGeneratedIrBeforePipeline && oneShotPlain.releasePipelineTablesAfterAssemble
			&& oneShotPlain.releaseCachedBeforeTargetPasses,
			"one-shot plain HashLink build releases at every boundary");

		// One-shot `--query-store` build: keeps session & typed products, releases syntax after tables only.
		var oneShotStore = BuildRetentionPolicy.compute(true, true, false, false, false, true, false);
		expect(!oneShotStore.releaseParsesAfterAssembly && !oneShotStore.releaseBodiesAfterTyping
			&& !oneShotStore.releaseExpressionsAfterTyping && oneShotStore.releaseSyntaxAfterTables
			&& oneShotStore.releaseAssemblySyntaxAfterTables && !oneShotStore.releaseTypedAfterTables
			&& !oneShotStore.releaseGeneratedIrBeforePipeline && !oneShotStore.releasePipelineTablesAfterAssemble
			&& !oneShotStore.releaseCachedBeforeTargetPasses,
			"one-shot query-store build releases only syntax and assembly syntax after tables");

		// One-shot `--query-store --check-reuse`: keeps assembly syntax for fresh prune verification.
		var oneShotStoreReuse = BuildRetentionPolicy.compute(true, true, false, true, false, true, false);
		expect(oneShotStoreReuse.releaseSyntaxAfterTables && !oneShotStoreReuse.releaseAssemblySyntaxAfterTables,
			"one-shot query-store with --check-reuse keeps assembly syntax for fresh prune verification");

		// One-shot Wasm build (`describesRuntimeAbi = true`): keeps generated IR until fingerprints, releases tables & cached before target passes.
		var oneShotWasm = BuildRetentionPolicy.compute(false, false, false, false, false, true, true);
		expect(!oneShotWasm.releaseGeneratedIrBeforePipeline && oneShotWasm.releasePipelineTablesAfterAssemble
			&& oneShotWasm.releaseCachedBeforeTargetPasses,
			"one-shot Wasm build keeps generated IR for fingerprints then releases before target passes");
	}

	static function checkRetention():Void {
		for (mode in ["check", "session", "bodies", "description", "index", "audit"]) {
			var compiler = new Compiler("stdlib");
			compiler.options = new CompileOptions({keepSession: mode == "session"});
			var mark = mode == "audit" ? "@:noGc " : "";
			compiler.update("Main.hx", mark + "function value():Int return 1; "
				+ '@:nullSafety(Off) function main():Int { var unset; var m = ["a" => value()]; return m.get("a") + 1; }');
			var result = compiler.analyze("Main", null, {
				requireEntry: true,
				fastCheck: true,
				indexSemantics: mode == "index",
				readsBodies: mode == "bodies",
				describesDeclarations: mode == "description",
				auditsNoGc: true
			});
			var module = compiler.modules.get("Main"), program = compiler.state.lastTypedProgram;
			expect(module != null && (module.ast == null) == (mode == "check"), 'parse retention for $mode');
			expect(program != null && program.functions.length > 0, 'missing functions for $mode');
			if (program != null) {
				if (mode == "check")
					expect(!program.functions.any(fn -> fn.body != null), "one-shot check retained typed bodies");
				else
					expect(program.functions.any(fn -> fn.body != null && fn.span.file.path == "Main.hx"),
						'missing typed body for $mode');
			}
			expect(result.unboundLocals.length == 1, 'lost lint facts for $mode');
			expect(compiler.warnings(result.moduleNames).any(w -> w.code == "W1001"), 'lost warning for $mode');
		}
	}

	static function contextWiring():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({keepSession: false});
		var ctx = new CompilationContext(compiler, compiler.state, false, false, true);
		expect(ctx.retention.releaseParsesAfterAssembly && ctx.retention.releaseGeneratedIrBeforePipeline,
			"CompilationContext.retention reflects one-shot plain compiler configuration");
		expect(ctx.retentionPolicy(true, false) == ctx.retention,
			"retentionPolicy reuses cached instance when (lowerToIr, indexSemantics) matches defaults");
		var analysisPolicy = ctx.retentionPolicy(false, false);
		expect(!analysisPolicy.releaseParsesAfterAssembly && !analysisPolicy.releaseTypedAfterTables,
			"retentionPolicy(false, _) returns analysis-only policy that retains everything");

		compiler.options = new CompileOptions({keepSession: true});
		compiler.releaseSyntaxAfterTyping = true;
		var storeCtx = new CompilationContext(compiler, compiler.state, false, false, true);
		expect(storeCtx.retention.releaseSyntaxAfterTables && storeCtx.retention.releaseAssemblySyntaxAfterTables
			&& !storeCtx.retention.releaseTypedAfterTables && !storeCtx.retention.releaseBodiesAfterTyping,
			"CompilationContext.retention reflects one-shot query-store configuration");
	}
}
