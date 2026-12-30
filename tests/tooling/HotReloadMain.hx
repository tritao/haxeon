using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlSectionPatch;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.incremental.HlModuleAssembler;
import compiler.backend.hl.persistence.HlAssemblerStateCodec;
import compiler.backend.hl.persistence.HlFunctionCacheStateCodec;
import compiler.backend.hl.persistence.HlSymbolStateCodec;
import compiler.compilation.BackendArtifact;
import compiler.compilation.CompilerPublication.ReconnectDecision;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.codec.IrBodyCodec;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.bytes.Bytes;
import std.code.LoadedModule;
import std.code.Patch;
import std.code.RetirementStatus.RetirementFlag;
import std.process.Environment;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

class HotReloadMain {
	static final stdlib = TestStdlib.root();

	static function liveCompiler():Compiler {
		var compiler = new Compiler(stdlib);
		compiler.livePatching = true;
		return compiler;
	}

	static function main():Void {
		testPatchContract();
		testDecodedIrLifetime();
		testBackendStateLifetime();
		testJitSupportModuleRetirement();
		testIsolatedReloadAndPostReloadPatch();
		testLiveAbiPatchMatrix();
		testLiveReachability();
		testLivePrunedReach();
		testMovedLines();
		testEscapedException();
		testRetainedPatchedClosure();
		if (LoadedModule.retryRetirements() != 0)
			throw "released closure kept module retirement blocked after its frame unwound";
		testRetainedObject();
		if (LoadedModule.retryRetirements() != 0)
			throw "released object kept module retirement blocked after its frame unwound";
		testPhysicalModuleReclamation();
		testFailedInitializerRetirement();
		testCompilerRestart();
		var compiler = liveCompiler();
		compiler.update("Value.hx", "function value():Int { return 42; }");
		compiler.update("Probe.hx", "function read():Int { return Value.value(); }");
		compiler.update("Worker.hx",
			"function fib(n:Int):Int { if (n <= 1) return n; return fib(n - 1) + fib(n - 2); } function run():Int { return fib(38); }");
		compiler.update("Seed.hx",
			"function ratio():Float { return 1.0 + 0.5; } function label():String { return \"initial\"; }");
		compiler.update("ExceptionProbe.hx",
			"function probe():Int { var thrown:Dynamic = \"probe\"; try { throw thrown; } catch (error:Int) { return 0; } catch (error:String) { return 41; } }");
		compiler.update("Main.hx",
			"function main():Int { var result = Probe.read() + ExceptionProbe.probe() - 41; if (result < 0) return Worker.run(); return result; }");
		var initial = compiler.compile("Main");
		var liveRevision = initial.revision;

		var loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
			initial.artifact.hashLink().runtimeIdentity).unwrap();
		var valueIndex = loaded.requireFunctionId("Value.value"),
			readIndex = loaded.requireFunctionId("Probe.read"),
			exceptionIndex = loaded.requireFunctionId("ExceptionProbe.probe"),
			workIndex = loaded.requireFunctionId("Worker.run");
		if (loaded.callInt(valueIndex) != 42)
			throw "initial generation did not return 42";
		var initialLocation = loaded.jitLocation(valueIndex);
		if (initialLocation == null
			|| !initialLocation.contains("Value.value")
			|| !initialLocation.contains("function=")
			|| !initialLocation.contains(" opcode="))
			throw 'initial JIT target did not resolve to a function/opcode location: $initialLocation';
		if (loaded.callInt(readIndex) != 42)
			throw "initial internal call did not return 42";
		if (loaded.callInt(exceptionIndex) != 41)
			throw "initial exception handler returned the wrong value";

		compiler.update("Value.hx",
			"function value():Int { var ratio:Float = 2.75; var label:String = \"patched source\"; var result = 0; while (result < 43) { result = result + 1; } return (result * 2) >> 1; }");
		var changed = compiler.compile("Main");
		var patch = patchOf(changed.artifact);
		if (patch == null)
			throw "the edit made no patch";
		var decoded = HlSectionPatch.decode(patch);
		if (decoded.moduleId.compare(initial.artifact.hashLink().runtimeIdentity.sub(4, 16)) != 0)
			throw "HLP module identity does not match its load manifest";
		// Value.value and the two callers that inlined it, each in its home's section: `Main.main` is its module's.
		var replaced = [for (section in decoded.content.replaced) section.path];
		if (replaced.join(",") != "Main,Probe,Value" || decoded.content.removed.length != 0)
			throw 'HLP did not replace exactly the sections of the edited function and its inlining callers: $replaced';
		var nativeDecoded = Patch.inspect(patch).unwrap();
		if (nativeDecoded.baseRevision != decoded.baseRevision || nativeDecoded.revision != decoded.revision)
			throw 'native and Haxe HLP decoders disagree: ${nativeDecoded.baseRevision}/${nativeDecoded.revision} vs ${decoded.baseRevision}/${decoded.revision}';
		if (!Patch.inspect(patch.sub(0,
			patch.length - 1)).match(Err(BadFormat(_))))
			throw "native decoder accepted truncated HLP";
		// Inlined callers also need regeneration when Value.value changes.
		if (changed.changedFunctions.join(",") != "Main.main,Probe.read,Value.value")
			throw 'compiler reported unexpected changed functions: ${changed.changedFunctions}';
		// A section the loader cannot read refuses the whole patch, which leaves the module as it was.
		var unreadable = decoded.content.replaced[0].bytes.sub(0, decoded.content.replaced[0].bytes.length);
		unreadable.set(0, 9);
		var corrupt = HlSectionPatch.encode(decoded.moduleId, decoded.baseRevision, decoded.revision, {
			replaced: [{path: decoded.content.replaced[0].path, bytes: unreadable}],
			removed: [],
			renames: [],
			guards: [],
			migrations: []
		});
		if (!loaded.apply(new Patch(liveRevision, changed.revision, corrupt,
			changed.changedFunctions)).match(Err(Incompatible(_))))
			throw "a patch with an unreadable section unexpectedly succeeded";
		loaded.apply(new Patch(liveRevision, changed.revision, patch,
			changed.changedFunctions)).unwrap();
		liveRevision = changed.revision;
		if (loaded.stats().patchJits != changed.changedFunctions.length)
			throw "one-function patch did not JIT exactly one function";
		if (loaded.callInt(valueIndex) != 43)
			throw "patched generation did not return 43";
		var patchedLocation = loaded.jitLocation(valueIndex);
		if (patchedLocation == null
			|| !patchedLocation.contains("Value.value")
			|| !patchedLocation.contains("function=")
			|| !patchedLocation.contains(" opcode="))
			throw 'patched JIT target did not resolve to a function/opcode location: $patchedLocation';
		if (loaded.stats().debugRegions != 1)
			throw "HLD3 registry did not publish the active patch JIT region";
		if (loaded.callInt(readIndex) != 43)
			throw "existing caller did not dispatch through the patched slot";
		if (loaded.stats().codeAllocations != 2)
			throw "initial patch retained an unexpected number of code allocations";

		compiler.update("ExceptionProbe.hx",
			"function probe():Int { var thrown:Dynamic = \"probe\"; try { throw thrown; } catch (error:Int) { return 0; } catch (error:String) { return 42; } }");
		var exceptionPatch = compiler.compile("Main"),
			exceptionModule = exceptionPatch.artifact.hashLink().module,
			hasTrap = false,
			hasThrow = false,
			hasSafeCast = false,
			hasRethrow = false,
			hasType = false;
		if ([for (section in HlSectionPatch.decode(patchOf(exceptionPatch.artifact)).content.replaced)
			section.path]
			.indexOf("ExceptionProbe") < 0)
			throw "typed exception HLP did not replace the edited section";
		for (instruction in exceptionModule.functions[exceptionModule.functionNames.indexOf("ExceptionProbe.probe")]
			.opcodes)
			switch instruction {
				case Trap(_, _, _): hasTrap = true;
				case Throw(_): hasThrow = true;
				case SafeCast(_, _): hasSafeCast = true;
				case Rethrow(_): hasRethrow = true;
				case LoadType(_, _): hasType = true;
				default:
			}
		if (!hasTrap || !hasThrow || !hasSafeCast || !hasRethrow || !hasType)
			throw "typed exception HLP omitted trap, throw, type, cast, or rethrow opcodes";
		loaded.apply(new Patch(liveRevision, exceptionPatch.revision, patchOf(exceptionPatch.artifact),
			exceptionPatch.changedFunctions)).unwrap();
		liveRevision = exceptionPatch.revision;
		if (loaded.callInt(exceptionIndex) != 42)
			throw "hot-patched exception handler did not execute";
		var retainedAllocations = loaded.stats().codeAllocations;

		for (i in 0...100) {
			var expected = 44 + (i & 1);
			compiler.update("Value.hx", 'function value():Int { return $expected; }');
			var iteration = compiler.compile("Main");
			loaded.apply(new Patch(liveRevision, iteration.revision, patchOf(iteration.artifact),
				iteration.changedFunctions)).unwrap();
			liveRevision = iteration.revision;
			if (loaded.callInt(readIndex) != expected)
				throw 'stress patch $i returned the wrong value';
			if (loaded.stats().codeAllocations != retainedAllocations)
				throw 'stress patch $i leaked a code allocation';
			if (loaded.stats().retiredCodeAllocations != 0)
				throw 'stress patch $i retained superseded JIT code';
		}

		var beforePair = loaded.stats().patchJits;
		compiler.update("Value.hx", "function value():Int { return 46; }");
		compiler.update("Probe.hx", "function read():Int { var result = Value.value(); return result; }");
		var pair = compiler.compile("Main");
		if (pair.changedFunctions.join(",") != "Main.main,Probe.read,Value.value")
			throw "two-function edit did not produce an atomic pair";
		loaded.apply(new Patch(liveRevision, pair.revision, patchOf(pair.artifact),
			pair.changedFunctions)).unwrap();
		liveRevision = pair.revision;
		if (loaded.stats().patchJits - beforePair != pair.changedFunctions.length)
			throw "patch did not JIT exactly the edited functions and their inlined caller";
		if (loaded.callInt(readIndex) != 46)
			throw "two-function patch was not committed together";

		var started = new Semaphore(), finished = new Semaphore();
		var workerResult = 0;
		Thread.spawn("test", () -> {
			started.release();
			workerResult = loaded.callInt(workIndex);
			finished.release();
		});
		started.acquire();
		Clock.sleep(0.01);
		compiler.update("Value.hx", "function value():Int { return 47; }");
		var concurrentPatch = compiler.compile("Main");
		loaded.apply(new Patch(liveRevision, concurrentPatch.revision, patchOf(concurrentPatch.artifact),
			concurrentPatch.changedFunctions)).unwrap();
		liveRevision = concurrentPatch.revision;
		if (!finished.tryAcquire(5.0) || workerResult != 39088169)
			throw "concurrent call did not finish safely";
		if (loaded.callInt(readIndex) != 47)
			throw "concurrent patch was not committed";

		compiler.update("Value.hx", "function value():Int { return 48; }");
		var competingPatch = compiler.compile("Main"),
			ready = new Semaphore(),
			gate = new Semaphore(),
			doneA = new Semaphore(),
			doneB = new Semaphore(),
			outcomeA = "",
			outcomeB = "";
		Thread.spawn("test", () -> {
			ready.release();
			gate.acquire();
			outcomeA = applyCompetingPatch(loaded, competingPatch, liveRevision);
			doneA.release();
		});
		Thread.spawn("test", () -> {
			ready.release();
			gate.acquire();
			outcomeB = applyCompetingPatch(loaded, competingPatch, liveRevision);
			doneB.release();
		});
		ready.acquire();
		ready.acquire();
		gate.release();
		gate.release();
		if (!doneA.tryAcquire(5.0) || !doneB.tryAcquire(5.0))
			throw "competing patch workers did not finish";
		if (!((outcomeA == "ok" && outcomeB == "stale") || (outcomeA == "stale" && outcomeB == "ok")))
			throw 'competing patches produced incoherent outcomes: $outcomeA/$outcomeB';
		liveRevision = competingPatch.revision;
		if (loaded.revision != liveRevision || loaded.callInt(readIndex) != 48)
			throw "competing patch publication was not atomic";

		compiler.update("Value.hx", "function value():Int { return 49; }");
		var failurePatch = compiler.compile("Main"),
			beforeFailureTypes = loaded.stats().types,
			beforeFailureCapacity = loaded.stats().typeCapacity,
			beforeFailureAllocations = loaded.stats().codeAllocations;
		for (stage in 1...4) {
			loaded.injectPatchFailure(stage);
			if (!loaded.apply(new Patch(liveRevision, failurePatch.revision,
				patchOf(failurePatch.artifact),
				failurePatch.changedFunctions)).match(Err(Incompatible(_))))
				throw 'injected patch failure $stage unexpectedly succeeded';
			if (loaded.revision != liveRevision
				|| loaded.stats().types != beforeFailureTypes
				|| loaded.stats().typeCapacity != beforeFailureCapacity
				|| loaded.stats().codeAllocations != beforeFailureAllocations
				|| loaded.callInt(readIndex) != 48)
				throw 'injected patch failure $stage changed published state';
		}
		loaded.apply(new Patch(liveRevision, failurePatch.revision, patchOf(failurePatch.artifact),
			failurePatch.changedFunctions)).unwrap();
		liveRevision = failurePatch.revision;
		if (loaded.revision != liveRevision || loaded.callInt(readIndex) != 49)
			throw "patch did not recover after injected staging failures";

		compiler.update("Value.hx", 'function value():Bool { return true; }');
		try {
			compiler.compile("Main");
			throw "incompatible source unexpectedly compiled";
		} catch (_:CompileError) {}
		if (loaded.callInt(valueIndex) != 49)
			throw "compile failure damaged the live generation";

		if (!loaded.apply(new Patch(liveRevision, liveRevision + 1, Bytes.ofString("not HLP"),
			["Value.value"])).match(Err(BadFormat(_))))
			throw "malformed patch unexpectedly succeeded";
		if (loaded.callInt(valueIndex) != 49)
			throw "rejected patch damaged the live generation";

		if (!loaded.apply(new Patch(liveRevision - 1, liveRevision, patchOf(failurePatch.artifact),
			failurePatch.changedFunctions)).match(Err(StalePatch(_))))
			throw "stale patch unexpectedly succeeded";
		if (loaded.callInt(valueIndex) != 49)
			throw "stale patch damaged the live generation";

		var foreign = liveCompiler();
		foreign.update("Value.hx", "function value():Int { return 47; }");
		foreign.update("Probe.hx", "function read():Int { return Value.value(); }");
		foreign.update("Main.hx", "function main():Int { return Probe.read(); }");
		foreign.compile("Main");
		foreign.update("Value.hx", "function value():Int { return 99; }");
		var foreignPatch = foreign.compile("Main");
		if (!loaded.apply(new Patch(liveRevision, liveRevision + 1, patchOf(foreignPatch.artifact),
			foreignPatch.changedFunctions)).match(Err(Incompatible(_))))
			throw "foreign-module patch unexpectedly succeeded";
		if (loaded.callInt(valueIndex) != 49)
			throw "foreign patch damaged the live generation";
		var threw = false;
		try
			loaded.callString(valueIndex)
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "runtime accepted a call with the wrong result shape";
		var threw = false;
		try
			loaded.callInt(0x6FFFFFFF)
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "runtime accepted an unknown stable function ID";
		loaded.dispose();
		loaded.dispose();
		var threw = false;
		try
			loaded.revision
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "disposed runtime module remained callable";
		testAppendedFloatAndStringSymbols();
		testNonMovingTypeArena();
		println("PASS: selective HLP patches are atomic and retain bounded JIT code");
	}

	static function applyCompetingPatch(loaded:LoadedModule, patch:CompileResult, baseRevision:Int):String {
		try {
			return switch loaded.apply(new Patch(baseRevision, patch.revision, patchOf(patch.artifact),
				patch.changedFunctions)) {
					case Ok(_): "ok";
					case Err(StalePatch(_)): "stale";
					case Err(error): 'runtime-$error';
				}
		} catch (error:Dynamic) {
			return 'error-$error';
		}
		LoadedModule.drainRetirements().unwrap();
		if (LoadedModule.pendingRetirementCount != 0)
			throw "retirement backlog metric remained nonzero after drain";
	}

	static function testRetainedObject():Void {
		var compiler = liveCompiler();
		// The test calls `fail` as a host does, by name: nothing in the program reaches it.
		compiler.setExportedFunctions(["Main.fail"]);
		compiler.update("Main.hx",
			"class Box { public var value:Int; public function new(value:Int):Void { this.value = value; } } function make():Box { return new Box(40); } function read(box:Box):Int { return box.value; } function fail():Int { throw new Box(1); } function main():Int { return read(make()); }");
		var initial = compiler.compile("Main"),
			loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap();
		var retained = loaded.retainObject(loaded.requireFunctionId("Main.make"));
		var retirement = loaded.retirementStatus();
		if (retirement.ownedNativeRoots == 0 || !retirement.has(OwnedNativeRoots))
			throw "loaded module globals were not attributed to their native owner";
		if (retirement.liveManagedAllocations == 0 || !retirement.has(LiveManagedAllocations))
			throw "retained object was not attributed to its module";
		if (!retirement.hasKnownBorrowers())
			throw "retirement status did not report the retained object borrower";
		if (retirement.registryReaders != 0 || retirement.has(RegistryReaders))
			throw "retirement status leaked an inactive registry reader";
		var threw = false;
		try
			loaded.callInt(loaded.requireFunctionId("Main.fail"))
		catch (_:Dynamic)
			threw = true;
		if (!threw)
			throw "module exception unexpectedly returned";
		compiler.update("Main.hx",
			"class Box { public var value:Int; public function new(value:Int):Void { this.value = value; } } function make():Box { return new Box(40); } function read(box:Box):Int { return box.value + 2; } function fail():Int { throw new Box(1); } function main():Int { return read(make()); }");
		var changed = compiler.compile("Main");
		loaded.apply(new Patch(initial.revision, changed.revision, patchOf(changed.artifact),
			changed.changedFunctions)).unwrap();
		if (loaded.callIntObject(loaded.requireFunctionId("Main.read"), retained) != 42)
			throw "patched code could not consume a retained object with the same layout";
		retained.release();
		loaded.dispose();
	}

	static function testRetainedPatchedClosure():Void {
		var compiler = liveCompiler();
		// The test calls `make` as a host does, by name: nothing in the program reaches it.
		compiler.setExportedFunctions(["Main.make"]);
		compiler.update("Main.hx",
			"function value():Int { return 40; } function make():() -> Int { return value; } function main():Int { return value(); }");
		var initial = compiler.compile("Main"),
			loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap();
		var makeId = loaded.requireFunctionId("Main.make");
		var initialClosure = loaded.retainClosure(makeId);
		if (initialClosure.callInt() != 40)
			throw "initial static closure returned the wrong value";
		compiler.update("Main.hx",
			"function value():Int { return 41; } function make():() -> Int { var marker = 1; return value; } function main():Int { return value(); }");
		var first = compiler.compile("Main");
		loaded.apply(new Patch(initial.revision, first.revision, patchOf(first.artifact),
			first.changedFunctions)).unwrap();
		if (initialClosure.callInt() != 41)
			throw "initial static closure did not follow its stable function slot";
		var retained = loaded.retainClosure(makeId);
		if (loaded.stats().liveAllocations == 0)
			throw "retained closure was not attributed to its module";
		if (retained.callInt() != 41)
			throw "patched closure did not capture the published function";
		compiler.update("Main.hx",
			"function value():Int { return 42; } function make():() -> Int { var marker = 2; return value; } function main():Int { return value(); }");
		var second = compiler.compile("Main");
		loaded.apply(new Patch(first.revision, second.revision, patchOf(second.artifact),
			second.changedFunctions)).unwrap();
		if (initialClosure.callInt() != 42 || retained.callInt() != 42)
			throw "retained closure did not follow its stable function slot";
		if (loaded.stats().retiredCodeAllocations != 0)
			throw "stable closure dispatch retained superseded JIT code";
		loaded.dispose();
		if (initialClosure.callInt() != 42 || retained.callInt() != 42)
			throw "module disposal invalidated a retained closure";
		initialClosure.release();
		retained.release();
		loaded.dispose();
	}

	static function testJitSupportModuleRetirement():Void {
		var test = Environment.variable("HAXEON_SDK") + "/bin/haxeon-jit-support-lifetime";
		#if windows
		test += ".exe";
		#end
		if (!HostFiles.exists(test))
			return;
		var owner = liveCompiler();
		owner.update("Main.hx", "function main():Int { return 41; }");
		var ownerResult = owner.compile("Main");
		var survivor = liveCompiler();
		survivor.update("Main.hx", "function main():Int { return 42; }");
		var survivorResult = survivor.compile("Main");
		var tmp = Environment.variable("TMPDIR"),
			directory = (tmp == null || tmp == "" ? "/tmp" : tmp)
				+ "/haxeon-jit-support-lifetime-"
				+ Math.trunc(Clock.unixTime() * 1000)
				+ "-"
				+ SystemRandom.next(1000000);
		HostFiles.createDirectory(directory);
		var prefix = directory + "/jit-support-lifetime";
		HostFiles.writeBytes(prefix + "-owner.hl", ownerResult.artifact.hashLink().hashLinkBytes().toBytes());
		HostFiles.writeBytes(prefix + "-owner.hli", ownerResult.artifact.hashLink().runtimeIdentity);
		HostFiles.writeBytes(prefix + "-survivor.hl", survivorResult.artifact.hashLink().hashLinkBytes().toBytes());
		HostFiles.writeBytes(prefix + "-survivor.hli", survivorResult.artifact.hashLink().runtimeIdentity);
		var status = ProcessStatus.run(test, [prefix + "-owner", prefix + "-survivor"]);
		for (name in HostFiles.readDirectory(directory))
			HostFiles.deleteFile(directory + "/" + name);
		HostFiles.deleteDirectory(directory);
		if (status != 0)
			throw 'JIT support trampoline did not survive owner-module retirement (exit $status)';
	}

	static function testIsolatedReloadAndPostReloadPatch():Void {
		var test = Environment.variable("HAXEON_SDK") + "/bin/haxeon-jit-support-lifetime";
		#if windows
		test += ".exe";
		#end
		if (!HostFiles.exists(test))
			return;
		var initial = liveCompiler();
		initial.update("Main.hx",
			"var kept:String = ''; function main():Int { kept = '${1.5}'; var parts = 'ab'.split(''); return kept.byteLength() + parts.length + 6; }");
		var initialResult = initial.compile("Main");

		var reloaded = liveCompiler();
		reloaded.update("Main.hx",
			"var kept:String = ''; function main():Int { kept = '${2.5}'; var parts = 'cd'.split(''); return kept.byteLength() + parts.length + 16; }");
		var reloadedResult = reloaded.compile("Main");

		reloaded.update("Main.hx",
			"var kept:String = ''; function main():Int { kept = '${3.5}'; var parts = 'ef'.split(''); return kept.byteLength() + parts.length + 26; }");
		var patchedResult = reloaded.compile("Main");
		var patchBytes = patchOf(patchedResult.artifact);
		if (patchBytes == null)
			throw "expected body patch for isolated reload test";

		var failing = liveCompiler();
		failing.update("Main.hx",
			"function main():Int { var s = '${4.5}'; throw s; }");
		var failingResult = failing.compile("Main");

		var tmp = Environment.variable("TMPDIR"),
			directory = (tmp == null || tmp == "" ? "/tmp" : tmp)
				+ "/haxeon-isolated-reload-patch-"
				+ Math.trunc(Clock.unixTime() * 1000)
				+ "-"
				+ SystemRandom.next(1000000);
		HostFiles.createDirectory(directory);
		var prefix = directory + "/reload-patch";
		HostFiles.writeBytes(prefix + "-initial.hl", initialResult.artifact.hashLink().hashLinkBytes().toBytes());
		HostFiles.writeBytes(prefix + "-initial.hli", initialResult.artifact.hashLink().runtimeIdentity);
		HostFiles.writeBytes(prefix + "-reloaded.hl", reloadedResult.artifact.hashLink().hashLinkBytes().toBytes());
		HostFiles.writeBytes(prefix + "-reloaded.hli", reloadedResult.artifact.hashLink().runtimeIdentity);
		HostFiles.writeBytes(prefix + "-patch.hlp", patchBytes);
		HostFiles.writeBytes(prefix + "-failing.hl", failingResult.artifact.hashLink().hashLinkBytes().toBytes());
		HostFiles.writeBytes(prefix + "-failing.hli", failingResult.artifact.hashLink().runtimeIdentity);
		var status = ProcessStatus.run(test, [
			"--reload-patch",
			prefix + "-initial",
			prefix + "-reloaded",
			prefix + "-patch.hlp",
			prefix + "-failing"
		]);
		for (name in HostFiles.readDirectory(directory))
			HostFiles.deleteFile(directory + "/" + name);
		HostFiles.deleteDirectory(directory);
		if (status != 0)
			throw 'isolated domain reload + post-reload patch failed (exit $status)';
	}

	static function testPhysicalModuleReclamation():Void {
		var compiler = liveCompiler();
		compiler.update("Main.hx", "function main():Int { return 42; }");
		var result = compiler.compile("Main"),
			bytes = result.artifact.hashLink().hashLinkBytes().toBytes(),
			identity = result.artifact.hashLink().runtimeIdentity;
		for (i in 0...100) {
			runDisposableGeneration(bytes, identity);
			if (LoadedModule.retryRetirements() != 0)
				throw 'physical module retirement remained blocked at iteration $i';
		}
	}

	static function runDisposableGeneration(bytes:Bytes, identity:Bytes):Void {
		var loaded = LoadedModule.load(bytes, identity).unwrap();
		if (loaded.callInt(loaded.requireFunctionId("Main.main")) != 42)
			throw "disposable generation returned the wrong value";
		loaded.dispose();
	}

	static function testFailedInitializerRetirement():Void {
		produceFailedInitializer();
		LoadedModule.drainRetirements().unwrap();
		if (LoadedModule.pendingRetirementCount != 0)
			throw "failed initializer lost or retained its internally owned module";
	}

	static function produceFailedInitializer():Void {
		var moduleId = Bytes.alloc(16), code = new HlCode();
		moduleId.set(0, 37);
		code.types = [Simple(HlType.Void), Simple(HlType.Dyn), Function([], 0)];
		code.functions = [new HlFunction(2, 0, [1], [LoadNull(0), Throw(0)])];
		code.entryPoint = 0;
		// The identity names the initializer `__init`.
		var identity = compiler.backend.hl.persistence.HlRuntimeIdentity.encode(moduleId, 1, true);
		code.functionNames = ["other"];
		if (!LoadedModule.load(HlWriter.encode(code), identity).match(Err(BadFormat(_))))
			throw "runtime identity accepted an initializer the module does not have";
		// A module whose initializer throws does not load: the runtime retires it once the initializer's frames are gone.
		code.functionNames = ["__init"];
		if (!LoadedModule.load(HlWriter.encode(code), identity).match(Err(BadFormat(_))))
			throw "throwing module initializer unexpectedly loaded";
	}

	static function testPatchContract():Void {
		var names = ["main"], patch = new Patch(1, 2, Bytes.ofString("HLP"), names);
		names[0] = "other";
		if (patch.changedFunctions[0] != "main")
			throw "patch contract retained caller-owned function identities";
		var threw = false;
		try
			new Patch(2, 2, Bytes.ofString("HLP"), ["main"])
		catch (_:Exception)
			threw = true;
		if (!threw)
			throw "patch contract accepted a non-advancing revision";
	}

	/**
	 * A live module keeps every function, reachable or not: its host can call any function by id, and an edit that makes a class used
	 * or unused must patch like any other edit and not move the module's layout.
	 */
	static function testLiveReachability():Void {
		var unused =
			"class Spare { public function new() {} public function read():Int { return 40; } public function more():Int { return 2; } } "
			+ "function main():Int { return 42; }",
			used =
				"class Spare { public function new() {} public function read():Int { return 40; } public function more():Int { return 2; } } "
				+ "function main():Int { var s = new Spare(); return s.read() + s.more(); }";
		var compiler = liveCompiler();
		compiler.update("Main.hx", unused);
		var first = compiler.compile("Main");
		var loaded = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().toBytes(),
			first.artifact.hashLink().runtimeIdentity).unwrap();
		if (!first.artifact.hashLink().functionIndices.exists("Spare.read")
			|| !first.artifact.hashLink().functionIndices.exists("Spare.more"))
			throw "a live module must keep the methods of a class nothing uses";
		var step = 0, baseRevision = first.revision;
		for (source in [used, unused, used, unused]) {
			step++;
			compiler.update("Main.hx", source);
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw 'step $step: making a class used or unused must patch, not reload: ${[for (reason in changed.reloadReasons) ValueText.of(reason)]}';
			loaded.apply(new Patch(baseRevision, changed.revision, patchOf(changed.artifact),
				changed.changedFunctions)).unwrap();
			baseRevision = changed.revision;
			if (loaded.callInt(loaded.requireFunctionId("Main.main")) != 42)
				throw 'step $step: the patched module does not run the edited program';
		}
		loaded.dispose();
	}

	/** An exception nothing in the module catches reaches the host with its text, though nothing in the module prints it. */
	static function testEscapedException():Void {
		for (thrown in ["new Exception(\"boom\")", "new Odd()"]) {
			var compiler = liveCompiler();
			compiler.update("Main.hx",
				"class Odd { public function new() {} public function toString():String return \"boom\"; } "
				+ 'function fail():Int { throw $thrown; } function main():Int { return fail(); }');
			var result = compiler.compile("Main").artifact.hashLink(),
				loaded = LoadedModule.load(result.hashLinkBytes().toBytes(), result.runtimeIdentity).unwrap(),
				text = "";
			try
				loaded.callInt(loaded.requireFunctionId("Main.fail"))
			catch (error:Exception)
				text = error.message;
			if (!text.contains("boom"))
				throw 'the host got "$text" for an escaped $thrown';
			loaded.dispose();
		}
	}

	/**
	 * A function that runs on shows where its code is in the file as the last patch left it, though its own code is not compiled
	 * again: a comment above it makes no patch of its own, and the next edit's brings the lines.
	 */
	static function testMovedLines():Void {
		var shift =
			"import std.StackTrace;\nclass Shift {\n\tpublic static function line():Int {\n\t\tvar trace = StackTrace.callStack();\n"
			+ "\t\treturn trace[0].line ?? -1;\n\t}\n}\n",
			compiler = liveCompiler();
		compiler.update("Shift.hx", shift);
		compiler.update("Main.hx", "function main():Int { return Shift.line(); }");
		var first = compiler.compile("Main"),
			loaded = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().toBytes(),
				first.artifact.hashLink().runtimeIdentity).unwrap();
		function expectLine(expected:Int, step:String):Void {
			var line = loaded.callInt(loaded.requireFunctionId("Main.main"));
			if (line != expected)
				throw '$step: the running function shows line $line, not $expected';
		}
		expectLine(4, "at load");
		compiler.update("Shift.hx", "// One.\n// Two.\n// Three.\n" + shift);
		var moved = compiler.compile("Main");
		if (!moved.unchanged || moved.artifact.hashLink().patchBytes != null)
			throw "a comment made a patch";
		compiler.update("Main.hx", "function main():Int { return Shift.line() + 100; }");
		var edited = compiler.compile("Main"), jits = loaded.stats().patchJits;
		loaded.apply(new Patch(first.revision, edited.revision, patchOf(edited.artifact),
			edited.changedFunctions)).unwrap();
		if (loaded.stats().patchJits != jits + 1)
			throw "a moved function was compiled again";
		expectLine(107, "after a patch of another module");
		loaded.dispose();
	}

	/**
	 * A live build prunes as a one-shot build does (docs/design/LIVE_PRUNING.md), and every edit below patches: one that reaches a
	 * function of a loaded standard-library module no code of the module came from, one that first creates a class whose method overrides one (its
	 * slot holds a declaration stub until then), and one after which nothing creates a class the running program holds an
	 * instance of, whose method keeps the code it had.
	 */
	static function testLivePrunedReach():Void {
		// std.text.Format is loaded from the start, as a module the program imports and does not call.
		var shapes =
			"import std.text.Format;\nclass Shape { public function new() {} public function area():Int return 1; }\n"
			+ "class Square extends Shape { public function new() super(); override public function area():Int return 4; }\n"
			+ "class Keep { public static var shape:Null<Shape> = null; }\n";
		function program(body:String):String
			return shapes + "function main():Int { " + body + " }";
		var compiler = liveCompiler();
		// The test runs in out/.
		compiler.update("Main.hx",
			program("if (Keep.shape == null) Keep.shape = new Shape(); return Keep.shape.area();"));
		var first = compiler.compile("Main"),
			hashLink = first.artifact.hashLink(),
			loaded = LoadedModule.load(hashLink.hashLinkBytes().toBytes(), hashLink.runtimeIdentity).unwrap(),
			main = loaded.requireFunctionId("Main.main"),
			areaSlot = hashLink.functionIndices.get("Shape.area");
		if (hashLink.functionIndices.exists("std.text.Format.hex"))
			throw "a live build kept a standard-library function nothing calls";
		if (!hashLink.functionIndices.exists("Square.area")
			|| !first.ir.stubbedFunctions.exists(SymbolTable.intern("Square.area")))
			throw "a live layout must keep the override of a class nothing creates, as a stub";
		if (loaded.callInt(main) != 1)
			throw "the pruned live module does not run";
		var revision = first.revision;
		for (step in [
			{
				label: "reaching Format.hex",
				body: "if (Keep.shape == null) Keep.shape = new Shape(); return Keep.shape.area() + Format.hex(255).byteLength();",
				expected: 3
			},
			{
				label: "creating Square",
				body: "if (Keep.shape == null) Keep.shape = new Shape(); var square:Shape = new Square(); return Keep.shape.area() + square.area();",
				expected: 5
			},
			{
				label: "no longer creating Shape",
				body: "if (Keep.shape == null) Keep.shape = new Square(); return Keep.shape.area();",
				expected: 1
			}
		]) {
			compiler.update("Main.hx", program(step.body));
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw '${step.label}: a reach change must patch, not reload: ${[for (reason in changed.reloadReasons) ValueText.of(reason)]}';
			if (step.expected == 3 && !changed.artifact.hashLink().functionIndices.exists("std.text.Format.hex"))
				throw '${step.label}: the patched module has no std.text.Format.hex';
			if (changed.artifact.hashLink().functionIndices.get("Shape.area") != areaSlot)
				throw '${step.label}: Shape.area moved';
			loaded.apply(new Patch(revision, changed.revision, patchOf(changed.artifact),
				changed.changedFunctions)).unwrap();
			revision = changed.revision;
			var actual = loaded.callInt(main);
			if (actual != step.expected)
				throw '${step.label}: the patched module returned $actual, not ${step.expected}';
		}
		loaded.dispose();
	}

	static function testLiveAbiPatchMatrix():Void {
		var fixtures = [
			{
				name: "enum payload patch operands",
				before: "enum Value { Number(n:Int); } function main():Int { var v = Value.Number(40); return switch v { case Number(n): n; }; }",
				after: "enum Value { Number(n:Int); } function main():Int { var v = Value.Number(42); return switch v { case Number(n): n; }; }"
			},
			{
				name: "integer patch opcodes",
				before: "function main():Int { return 40; }",
				after: "function main():Int { var n = 85; return ((((n % 86) << 1) >> 1) >>> 1) | ((n & 1) ^ 1); }"
			},
			{
				name: "integer to float conversion",
				before: "function main():Int { var n = 40; var f:Float = n; return f == 42.0 ? 42 : 40; }",
				after: "function main():Int { var n = 42; var f:Float = n; return f == 42.0 ? 42 : 40; }"
			},
			{
				name: "null patch operand",
				before: "function main():Int { var s:Null<String> = null; return s == null ? 40 : 0; }",
				after: "function main():Int { var s:Null<String> = null; return s == null ? 42 : 0; }"
			},
			{
				name: "global reads and writes",
				before: "class State { public static var value:Int = 40; } function main():Int { State.value = 40; return State.value; }",
				after: "class State { public static var value:Int = 40; } function main():Int { State.value = 42; return State.value; }"
			},
			{
				name: "top-level body",
				before: "function main():Int { return 40; }",
				after: "function main():Int { return 42; }"
			},
			{
				name: "callee body",
				before: "function value():Int { return 40; } function main():Int { return value(); }",
				after: "function value():Int { return 42; } function main():Int { return value(); }"
			},
			{
				name: "method body",
				before: "class Value { public function new():Void {} public function read():Int { return 40; } } function main():Int { return new Value().read(); }",
				after: "class Value { public function new():Void {} public function read():Int { return 42; } } function main():Int { return new Value().read(); }"
			},
			{
				name: "constructor body",
				before: "class Value { public var data:Int; public function new():Void { this.data = 40; } } function main():Int { return new Value().data; }",
				after: "class Value { public var data:Int; public function new():Void { this.data = 42; } } function main():Int { return new Value().data; }"
			},
			{
				name: "fixed-layout closure body",
				before: "function main():Int { var offset = 20; var f = (value:Int) -> { return value + offset; }; return f(20); }",
				after: "function main():Int { var offset = 20; var f = (value:Int) -> { return value + offset + 2; }; return f(20); }"
			}
		];
		for (fixture in fixtures) {
			var compiler = liveCompiler();
			compiler.update("Main.hx", fixture.before);
			var initial = compiler.compile("Main");
			var loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap(),
				mainId = loaded.requireFunctionId("Main.main");
			compiler.update("Main.hx", fixture.after);
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null
				|| changed.changedFunctions.length == 0)
				throw '${fixture.name}: compiler did not emit a body patch';
			loaded.apply(new Patch(initial.revision, changed.revision, patchOf(changed.artifact),
				changed.changedFunctions)).unwrap();
			if (loaded.callInt(mainId) != 42)
				throw '${fixture.name}: live runtime did not execute the patched behavior';
			loaded.dispose();
		}
	}

	static function testCompilerRestart():Void {
		var compiler = liveCompiler();
		compiler.enablePublicationTracking();
		compiler.update("Main.hx",
			"function helper():Int { return 1; } function main():Int { return 40 + helper() - 1; }");
		var initial = compiler.compile("Main"),
			loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap(),
			runningMain = loaded.requireFunctionId("Main.main");
		compiler.acknowledgePublication(initial.revision);
		var state = compiler.exportIdentityState();
		if (state.compare(compiler.exportIdentityState()) != 0)
			throw "Acknowledged compiler state was not deterministic";
		var resumed = new Compiler(stdlib, state);
		switch resumed.reconcileRuntime(initial.artifact.hashLink().runtimeIdentity.sub(4, 16), initial.revision) {
			case ContinuePatching:
			case ReloadDomain(reason):
				throw 'Restored compiler required reload: $reason';
		}
		resumed.update("Main.hx",
			"function helper():Int { return 1; } function main():Int { return 42 + helper() - 1; }");
		// `helper` is the code it was at the place it was (its positions count from its declaration), so only `main` is patched.
		var changed = resumed.compile("Main");
		if (changed.revision != initial.revision + 1
			|| changed.changedFunctions.length != 1
			|| changed.changedFunctions.indexOf("Main.main") < 0
			|| changed.changedFunctions.indexOf("Main.helper") >= 0
			|| changed.artifact.hashLink().patchBytes == null)
			throw 'Restarted compiler did not emit the revision-2 patch of main alone: ${changed.changedFunctions}';
		loaded.apply(new Patch(initial.revision, changed.revision, patchOf(changed.artifact),
			changed.changedFunctions)).unwrap();
		resumed.acknowledgePublication(changed.revision);
		if (loaded.callInt(runningMain) != 42)
			throw "Surviving runtime did not execute the restarted compiler patch";
		loaded.dispose();
	}

	static function testBackendStateLifetime():Void {
		var compiler = liveCompiler();
		compiler.update("Main.hx",
			"function add(a:Int, b:Int):Int { return a + b; } function main():Int { return add(20, 22); }");
		var program = compiler.compile("Main").ir,
			assembler = new HlModuleAssembler();
		assembler.livePatching = true;
		assembler.sources = compiler.sourceAnchors();
		assembler.assemble(program, [for (fn in program.functions) fn.name], Patch);
		var cacheBytes = HlFunctionCacheStateCodec.encode(assembler.cache.exportState());
		for (_ in 0...100)
			HlFunctionCacheStateCodec.restore(cacheBytes);
		probeCompiler("function cache");
		var symbolBytes = HlSymbolStateCodec.encode(assembler.symbols.exportState());
		for (_ in 0...100)
			HlSymbolStateCodec.restore(symbolBytes);
		probeCompiler("symbol table");
		var assemblerBytes = HlAssemblerStateCodec.encode(assembler);
		for (_ in 0...100)
			HlAssemblerStateCodec.decode(assemblerBytes);
		probeCompiler("assembler");
		// A baseline of another version has no section digests to patch against, so it does not resume.
		var legacyBytes = assemblerBytes.sub(0, assemblerBytes.length);
		legacyBytes.set(3, 5);
		var legacyRejected = false;
		try
			HlAssemblerStateCodec.decode(legacyBytes)
		catch (error:Dynamic)
			legacyRejected = ValueText.of(error).contains("Unsupported HashLink assembler state version");
		if (!legacyRejected)
			throw "An assembler baseline of another version was accepted";
		var uninterruptedAssembler = assembler.copy(),
			restoredAssembler = HlAssemblerStateCodec.decode(assemblerBytes),
			editedCompiler = liveCompiler();
		editedCompiler.update("Main.hx",
			"function add(a:Int, b:Int):Int { return a + b; } function main():Int { return add(21, 22); }");
		var edited = editedCompiler.compile("Main").ir;
		// Both functions name the edited source snapshot, including the unchanged body.
		restoredAssembler.livePatching = true;
		uninterruptedAssembler.sources = restoredAssembler.sources = editedCompiler.sourceAnchors();
		var uninterrupted = uninterruptedAssembler.assemble(edited, ["Main.add", "Main.main"], Patch),
			restored = restoredAssembler.assemble(edited, ["Main.add", "Main.main"], Patch);
		if (uninterrupted.revision != restored.revision
			|| uninterrupted.changedFunctions.join(",") != restored.changedFunctions.join(",")
			|| encodedFunctions(uninterrupted.module) != encodedFunctions(restored.module)
			|| ValueText.of(uninterrupted.module.types) != ValueText.of(restored.module.types))
			throw "Restored assembler output disagreed with uninterrupted assembly";
		probeCompiler("mutated restored assembler");
	}

	static function encodedFunctions(module:compiler.backend.hl.HlCode):String
		return [for (fn in module.functions) HlWriter.encodeFunction(fn).toHex()].join(",");

	static function probeCompiler(after:String):Void {
		var compiler = liveCompiler();
		compiler.update("Main.hx", "function main():Int { return 42; }");
		if (compiler.compile("Main").ir.functions.length == 0)
			throw 'Compiler failed after restored $after lifetime stress';
	}

	static function testDecodedIrLifetime():Void {
		for (iteration in 0...100) {
			var compiler = liveCompiler();
			compiler.update("Main.hx",
				'function add(a:Int, b:Int):Int { return a + b; } function main():Int { return add($iteration, 1); }');
			var program = compiler.compile("Main").ir, decoded = [];
			for (fn in program.functions)
				decoded.push(IrBodyCodec.decode(IrBodyCodec.encode(fn)));
			compiler.ir.IrVerifier.verifyIn(program, decoded);
		}
		var probe = liveCompiler();
		probe.update("Main.hx", "function main():Int { return 42; }");
		if (probe.compile("Main").ir.functions.length == 0)
			throw "Compiler failed after decoded IR lifetime stress";
	}

	/**
	 * Patches add types into the type table's fixed reserve, so the types loaded code points at never move: the table's capacity
	 * stays what the load gave it while each patch appends a function type.
	 */
	static function testNonMovingTypeArena():Void {
		var compiler = liveCompiler();
		function source(arity:Int):String {
			var parameters = [for (index in 0...arity) 'a$index:Int'].join(", "),
				arguments = [for (index in 0...arity) '$index'].join(", ");
			return 'function main():Int { var f = function($parameters):Int { return 42; }; return f($arguments); }';
		}
		compiler.update("Main.hx", source(0));
		var initial = compiler.compile("Main"),
			loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = loaded.requireFunctionId("Main.main"),
			capacity = loaded.stats().typeCapacity,
			types = loaded.stats().types;
		// At least the reserve: a sectioned load sizes the table before it merges the types its sections share.
		if (capacity - types < 65536)
			throw "type arena did not expose its fixed append reserve";
		var revision = initial.revision;
		for (arity in 1...8) {
			compiler.update("Main.hx", source(arity));
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw 'arity $arity: a new function type must patch, not reload';
			loaded.apply(new Patch(revision, changed.revision, patchOf(changed.artifact),
				changed.changedFunctions)).unwrap();
			revision = changed.revision;
			if (loaded.callInt(mainId) != 42)
				throw 'arity $arity: the type arena patch damaged the live function';
		}
		if (loaded.stats().typeCapacity != capacity || loaded.stats().types <= types)
			throw "patches did not append their types into the fixed reserve";
		loaded.dispose();
	}

	/** Patches that add Int, Float and String constants extend the running module's tables, edit after edit. */
	static function testAppendedFloatAndStringSymbols():Void {
		var compiler = liveCompiler();
		function source(step:Int):String
			return 'function main():Int { var f:Float = ${step}.25; var s = "symbol-$step"; return (f > $step ? $step : 0) + s.byteLength() + ${1000 + step}; }';
		compiler.update("Main.hx", source(0));
		var initial = compiler.compile("Main"),
			loaded = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().toBytes(),
				initial.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = loaded.requireFunctionId("Main.main"),
			revision = initial.revision;
		for (step in 1...21) {
			compiler.update("Main.hx", source(step));
			var changed = compiler.compile("Main");
			if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
				throw 'step $step: new constants must patch, not reload';
			loaded.apply(new Patch(revision, changed.revision, patchOf(changed.artifact),
				changed.changedFunctions)).unwrap();
			revision = changed.revision;
			if (loaded.callInt(mainId) != step + 'symbol-$step'.byteLength() + 1000 + step)
				throw 'step $step: a patch using appended constants returned the wrong value';
		}
		loaded.dispose();
	}

	/** The HLP patch a live revision's artifact holds; a revision that changed something has one. */
	static function patchOf(artifact:BackendArtifact):Bytes
		return artifact.hashLink().patchBytes ?? throw new Exception("the revision has no patch");
}
