using compiler.compilation.BackendArtifacts;
import compiler.Compiler.CompileResult;
import compiler.core.FileVersion;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

class CompilerSessionMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/compiler-session-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx",
			value = root + "/Value.hx",
			output = root + "/main.hl",
			fresh = root + "/fresh.hl";
		HostFiles.writeText(main, "class Main { public static function main():Int { return Value.get(); } }");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 7; } }");
		var modeSession = new CompilerSession(),
			modeArgs = [
				"--target=hl",
				"--entry=Main",
				"--root=" + root,
				"--output=" + output,
				main,
				value
			];
		expect(CompilerArguments.parse(modeArgs.concat(["--live"])).buildMode == "development",
			"live builds must select development metadata");
		var rejectedReleaseLive = false;
		try CompilerArguments.parse(modeArgs.concat(["--live", "--build-mode=release"])) catch (_:Dynamic)
			rejectedReleaseLive = true;
		expect(rejectedReleaseLive, "live builds must reject an explicit release mode");
		expect(CompilerArguments.parse(modeArgs).buildMode == "development",
			"default builds must select development metadata");
		var release = CompilerDriver.compile(CompilerArguments.parse(modeArgs.concat(["--build-mode=release"])),
			_ -> {}, modeSession);
		expect(release.artifact.hashLink().module.debugSections.length == 0
			&& release.artifact.hashLink().module.sourceSnapshots.length == 0,
			"release artifacts must omit development spans and snapshots");
		var development = CompilerDriver.compile(CompilerArguments.parse(modeArgs), _ -> {}, modeSession);
		// besides which, a program that inlined a call has its inline frames
		var developmentSections = [for (section in development.artifact.hashLink().module.debugSections)
			if (section.kind != compiler.backend.hl.HlWriter.INLINE_FRAMES) section];
		expect(developmentSections.length == 2
			&& development.artifact.hashLink().module.sourceSnapshots.length > 0,
			"development artifacts must retain spans and source snapshots");
		var releaseAgain = CompilerDriver.compile(CompilerArguments.parse(modeArgs.concat(["--build-mode=release"])),
			_ -> {}, modeSession);
		expect(releaseAgain.artifact.hashLink().module.debugSections.length == 0
			&& releaseAgain.artifact.hashLink().module.sourceSnapshots.length == 0,
			"a persistent session must honor changes to build mode");

		// `--session=reuse` (the default) builds on the session; `--session=fresh` starts it over, so the compile owes nothing to
		// the requests before it and types everything again, to the same bytes.
		var sessionArgs = modeArgs.concat(["--build-mode=release"]);
		var reused = CompilerDriver.compile(CompilerArguments.parse(sessionArgs), _ -> {}, modeSession),
			freshStart = CompilerDriver.compile(CompilerArguments.parse(sessionArgs.concat(["--session=fresh"])),
				_ -> {},
				modeSession);
		expect(reused.metrics.retypedFunctions == 0, "a reused session types nothing again");
		expect(freshStart.metrics.retypedFunctions > 0, "a fresh session types everything again");
		expect(reused.artifact.hashLink().hashLinkBytes().toBytes()
			.compare(freshStart.artifact.hashLink().hashLinkBytes().toBytes()) == 0,
			"a fresh session builds the same module");
		if (HostSystem.systemName() != "Windows") {
			// Settle a regular file, then replace it with a link to a different file of the same size.
			function buildValue():CompileResult
				return CompilerDriver.compile(CompilerArguments.parse(sessionArgs), _ -> {}, modeSession);
			buildValue();
			expect(buildValue().unchanged, "the source version must be reusable before replacement");
			var original = HostFiles.readText(value), target = root + "/replacement.txt";
			HostFiles.writeText(target, original.replace("return 7;", "return 8;"));
			HostFiles.deleteFile(value);
			expect(ProcessStatus.run("ln", ["-s", target, value]) == 0, "could not link the replacement source");
			expect(!buildValue().unchanged, "a link replacing a settled source must be followed");
			HostFiles.deleteFile(value);
			HostFiles.writeText(value, original);
			expect(!buildValue().unchanged, "restoring a regular source must discard the link's text");
		}
		var rejectedMode = false;
		try CompilerArguments.parse(modeArgs.concat(["--session=sometimes"])) catch (_:Dynamic)
			rejectedMode = true;
		expect(rejectedMode, "an unknown session mode must be rejected");

		// Live mode: this block asserts that backend assembly reuses lowered functions between compiles, which only a
		// session that keeps its assembler history does. ArtifactBuildMain covers the default, history-free mode.
		var args = ["--target=hl", "--entry=Main", "--root=" + root, "--live", main, value],
			session = new CompilerSession();
		function compile()
			return CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + output])), _ -> {},
				session);
		function compareFresh(expected:Int):Void {
			CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + fresh])), _ -> {});
			var variable = HostSystem.systemName() == "Windows" ? "PATH" : HostSystem.systemName() == "Mac"
				? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH",
				separator = HostSystem.systemName() == "Windows" ? ";" : ":",
				previousPath = Environment.variable(variable),
				restorePath = NamedMains.keeping([variable]),
				runtime = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
					+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
			Environment.setVariable(variable,
				HostFiles.fullPath("out")
				+ separator
				+ HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin")
				+ (previousPath == null ? "" : separator + previousPath));
			expect(ProcessStatus.run(runtime, [output]) == expected,
				"incremental bytecode must execute the edited program");
			expect(ProcessStatus.run(runtime, [fresh]) == expected, "fresh bytecode must execute the same program");
			restorePath();
			expect(Environment.variable(variable) == previousPath, "runtime library path must be restored exactly");
			expect(HostFiles.readText(output + ".functions").contains("\tMain.main\n"),
				"incremental bytecode must publish its stable function map");
			expect(HostFiles.readText(fresh + ".functions").contains("\tMain.main\n"),
				"fresh bytecode must publish its function map");
		}
		var initial = compile();
		var initialManifest = HostFiles.readText(output + ".live.json"),
			initialStamp = HostFiles.readText(output + ".live.stamp");
		var unchanged = compile();
		expect(unchanged.retyped.length == 0, "unchanged compilation reuses semantic state");
		expect(unchanged.unchanged && unchanged.revision == initial.revision,
			"unchanged live compilation must not advance the runtime revision");
		expect(HostFiles.readText(output + ".live.json") == initialManifest
			&& HostFiles.readText(output + ".live.stamp") == initialStamp,
			"an unchanged build must preserve the last runtime publication");
		// Once the request has captured its inputs, even removing a file must not cause another lookup.
		var saved = HostFiles.readText(value), removed = false;
		var captured = CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + output])),
			message -> {
				if (message == "reusing compiler session" && !removed) {
					HostFiles.deleteFile(value);
					removed = true;
				}
			}, session);
		expect(removed && captured.unchanged, "a request must keep its source snapshot after a file disappears");
		HostFiles.writeText(value, saved);
		var modified = false;
		var snapshotBuild = CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + output])),
			message -> {
				if (message == "reusing compiler session" && !modified) {
					modified = true;
					HostFiles.writeText(value, "class Value { public static function get():Int { return 8; } }");
				}
			}, session);
		expect(modified && snapshotBuild.unchanged,
			"shape checks and compilation must use one source snapshot despite a mid-request write");
		var afterSnapshotWrite = compile();
		expect(!afterSnapshotWrite.unchanged
			&& afterSnapshotWrite.baseRevision == initial.revision, "the next request must see the mid-request write");
		compareFresh(8);
		var pendingPatch = HostFiles.readBytes(output + ".hlp"),
			patchManifest = HostFiles.readText(output + ".live.json");
		expect(compile().unchanged
			&& HostFiles.readBytes(output + ".hlp").compare(pendingPatch) == 0
			&& HostFiles.readText(output + ".live.json") == patchManifest,
			"an unchanged build must not delete a patch a live host has yet to consume");
		HostFiles.writeText(value, 'class Value { public static function get():Int { return "unterminated; } }');
		var invalidSnapshot = false;
		try
			compile()
		catch (error:compiler.core.Diagnostic.CompileError) {
			invalidSnapshot = true;
			expect(error.diagnostic.span.file.path == "Value.hx", "a syntax error must name the module's source");
		}
		expect(invalidSnapshot, "a malformed source snapshot must be reported");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 8; } }");
		expect(compile().unchanged, "a failed source read must not poison the next request");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 6; } }");
		// The compiler creates a missing output folder, so the write fails under a file, where none can be made.
		var writeFailed = false;
		try
			CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + value + "/result.hl"])),
				_ -> {}, session)
		catch (_:Dynamic)
			writeFailed = true;
		expect(writeFailed, "artifact-write errors must be reported");
		// The failed build changed no state the next one starts from: it builds the module for 6 again, and an identical rebuild
		// after the failure still writes the output.
		HostFiles.deleteFile(output);
		compile();
		expect(HostFiles.exists(output), "a rebuild after a failed write must write the output");
		compareFresh(6);

		HostFiles.writeText(value, "class Value { public static function get():Int { return 9; } }");
		var edited = compile();
		expect(edited.retyped.length > 0, "a source edit must retype affected modules");
		expect(edited.metrics.declarationMs == 0.0 && edited.metrics.shapeConnectionMs == 0.0
			&& edited.metrics.signatureTypingMs == 0.0,
			"an explicitly typed class-method body edit must reuse validated declarations");
		expect(HostFiles.readBytes(output).compare(edited.artifact.hashLink().hashLinkBytes().toBytes()) == 0,
			"cached HashLink function encoding must match canonical serialization");
		// With inlining, Main.main contains Value.get, so it must be rebuilt when Value.get changes.
		var mainReused = functionByName(initial, "Main.main") == functionByName(edited, "Main.main");
		expect(!mainReused,
			"backend assembly must reuse functions from unchanged source files, except callers that inlined an edited callee");
		compareFresh(9);
		var lazy = root + "/Lazy.hx";
		HostFiles.writeText(lazy, "class Lazy { public static function value():Int { return 23; } }");
		HostFiles.writeText(main, "class Main { public static function main():Int { return Lazy.value(); } }");
		compile();
		var beforeLazy = HostFiles.readBytes(output);
		HostFiles.writeText(lazy, "class Lazy { public static function value():Int { return 29; } }");
		compile();
		expect(beforeLazy.compare(HostFiles.readBytes(output)) != 0,
			"lazily loaded imports must be refreshed by module identity");
		compareFresh(29);
		// Removing a lazy import and its last reference together leaves the module out of the program in the same session.
		HostFiles.deleteFile(lazy);
		HostFiles.writeText(main, "class Main { public static function main():Int { return Value.get(); } }");
		HostFiles.writeText(value,
			"class Value { public static function extra():Int { return 3; } public static function get():Int { return extra(); } }");
		var reusedMissing = false;
		CompilerDriver.compile(CompilerArguments.parse(args.concat(["--output=" + output])), message -> {
			if (message == "reusing compiler session")
				reusedMissing = true;
		}, session);
		expect(reusedMissing, "a deleted lazy import must leave the program without starting the session over");
		compareFresh(3);
		HostFiles.writeText(value, "class Value { public static function get():Int { return missing; } }");
		var failed = false;
		try
			compile()
		catch (_:Dynamic) {
			failed = true;
			session.reset();
		}
		expect(failed, "compile errors must be reported");
		HostFiles.writeText(value, "class Value { public static function get():Int { return 11; } }");
		compile();
		compareFresh(11);
		HostFiles.deleteFile(value);
		args.remove(value);
		failed = false;
		try
			compile()
		catch (_:Dynamic) {
			failed = true;
			session.reset();
		}
		expect(failed, "removed sources must not survive in the session");
		HostFiles.writeText(main,
			"class Main { public static function main():Int { #if feature return 13; #else return 0; #end } }");
		args.push("--define=feature");
		compile();
		compareFresh(13);
		var hxi = root + "/fixture.hxi";
		HostFiles.writeText(hxi,
			'interface fixture @target("portable-abi64") @library("fixture") { const VALUE = 17; }');
		args.push("--ffi-interface=" + hxi);
		HostFiles.writeText(main,
			"import fixture; import fixture.FixtureConstants; class Main { public static function main():Int { return FixtureConstants.VALUE; } }");
		compile();
		var beforeFfi = HostFiles.readBytes(output);
		HostFiles.writeText(hxi,
			'interface fixture @target("portable-abi64") @library("fixture") { const VALUE = 19; }');
		compile();
		expect(beforeFfi.compare(HostFiles.readBytes(output)) != 0, "FFI edits must replace projected modules");
		compareFresh(19);
		var generic = root + "/Generic.hx";
		HostFiles.writeText(generic,
			"class Generic { static function identity<T>(v:T):Int { return 7; } public static function get():Int { var f = () -> identity(7); return f(); } }");
		args.push(generic);
		HostFiles.writeText(main, "class Main { public static function main():Int { return Generic.get(); } }");
		compile();
		HostFiles.writeText(main, "class Main { public static function main():Int { return Generic.get() + 1; } }");
		compile();
		compareFresh(8);
		HostFiles.writeText(generic, HostFiles.readText(generic).split("return 7;").join("return 11;"));
		compile();
		compareFresh(12);
		// A typedef, enum or abstract that changes shape changes the layout or the lowering of the classes that use it, though their
		// text is the same. The session keeps its compiler, and the warm build runs as a fresh build of the same sources does.
		var shape = root + "/Shape.hx",
			kind = root + "/Kind.hx",
			meters = root + "/Meters.hx",
			holder = root + "/Holder.hx",
			shapeMain = root + "/ShapeMain.hx";
		HostFiles.writeText(shape, "typedef Shape = { var x:Int; }");
		HostFiles.writeText(kind,
			"enum Kind { Small; Large; } class Kinds { public static function large():Kind return Large; }");
		HostFiles.writeText(meters,
			"abstract Meters(Int) { public inline function new(value:Int) this = value; public function toInt():Int return this; }");
		HostFiles.writeText(holder,
			"class Holder { public var values:Array<Shape> = []; public var kind:Kind = Kind.Kinds.large(); public var distance:Meters = new Meters(5); public function new() values.push({x: 3}); public function size():Int return values.length + values[0].x + distance.toInt() + switch kind { case Large: 20; case _: 10; }; }");
		HostFiles.writeText(shapeMain,
			"class ShapeMain { public static function main():Int return new Holder().size(); }");
		var shapeArgs = [
			"--target=hl",
			"--entry=ShapeMain",
			"--root=" + root,
			"--live",
			shapeMain,
			holder,
			shape,
			kind,
			meters
		],
			shapeSession = new CompilerSession(),
			shapeMessages:Array<String> = [];
		var runtime = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
		var variable = HostSystem.systemName() == "Windows" ? "PATH" : HostSystem.systemName() == "Mac"
			? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH";
		var previousPath = Environment.variable(variable),
			restorePath = NamedMains.keeping([variable]);
		Environment.setVariable(variable, HostFiles.fullPath("out")
			+ (HostSystem.systemName() == "Windows" ? ";" : ":")
			+ HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin")
			+ (previousPath == null ? "" : (HostSystem.systemName() == "Windows" ? ";" : ":") + previousPath));
		function shapeBuild(label:String):Void {
			shapeMessages = [];
			CompilerDriver.compile(CompilerArguments.parse(shapeArgs.concat(["--output=" + root + "/shape.hl"])),
				shapeMessages.push, shapeSession);
			CompilerDriver.compile(CompilerArguments.parse(shapeArgs.concat(["--output=" + root + "/shape-fresh.hl"])),
				_ -> {});
			expect(ProcessStatus.run(runtime, [root + "/shape-fresh.hl"]) == 29,
				'$label: the fresh program must execute');
			expect(ProcessStatus.run(runtime, [root + "/shape.hl"]) == 29,
				'$label: the warm program must run as the fresh one');
		}
		shapeBuild("the initial build");
		HostFiles.writeText(shape, "typedef Shape = { var x:Int; @:optional var y:Int; }");
		shapeBuild("a typedef shape edit");
		expect(shapeMessages.indexOf("reusing compiler session") >= 0,
			"a typedef shape edit must keep the compiler session");
		HostFiles.writeText(kind,
			"enum Kind { Tiny; Small; Large; } class Kinds { public static function large():Kind return Large; }");
		shapeBuild("an enum shape edit");
		expect(shapeMessages.indexOf("reusing compiler session") >= 0,
			"an enum shape edit must keep the compiler session");
		HostFiles.writeText(meters,
			"abstract Meters(Float) { public inline function new(value:Int) this = value; public function toInt():Int return Math.trunc(this); }");
		shapeBuild("an abstract shape edit");
		expect(shapeMessages.indexOf("reusing compiler session") >= 0,
			"an abstract shape edit must keep the compiler session");
		HostFiles.writeText(shape, "// enum in a comment\ntypedef Shape = { var x:Int; @:optional var y:Int; }");
		shapeBuild("a comment edit");
		expect(shapeMessages.indexOf("reusing compiler session") >= 0, "a comment edit must keep the compiler session");
		restorePath();
		checkReadGuard(root + "/Guarded-é.hx");
		checkPhaseCollectionOptions();
		checkColdMoves(root);
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: compiler session reuse, edits, failure recovery, source removal, FFI/lazy imports, generic invalidation, typedef, enum and abstract shape edits, and the source read guard");
	}

	/**
	 * A build that remade much of a large program leaves a host something to move out of the heap (`remadeMuch`), and a body
	 * edit does not; what was moved is still reused, and builds what a new session builds.
	 */
	static function checkColdMoves(root:String):Void {
		var directory = root + "/cold",
			main = directory + "/Main.hx",
			value = directory + "/Value.hx",
			output = directory + "/main.hl";
		HostFiles.createDirectory(directory);
		var many = ["class Main {"];
		for (index in 0...5000)
			many.push('	static function f$index():Int { return Value.get() + $index; }');
		many.push("	public static function main():Int { var sum = 0;");
		for (index in 0...5000)
			many.push('		sum += f$index();');
		many.push("		return sum; } }");
		HostFiles.writeText(main, many.join("\n"));
		var declared = "class Value { public static function get():Int { return 7; } }";
		HostFiles.writeText(value, declared);
		var session = new CompilerSession(),
			args = ["--target=hl", "--entry=Main", "--root=" + directory, "--output=" + output, main, value];
		function compile():CompileResult
			return CompilerDriver.compile(CompilerArguments.parse(args), _ -> {}, session);
		function move():Int {
			var before = session.coldBytes;
			session.betweenBuilds(directory);
			return session.coldBytes - before;
		}
		// Windows maps no scratch file: nothing moves there.
		var moves = HostSystem.systemName() != "Windows";
		expect(!session.remadeMuch(), "a session without a build has nothing to move");
		compile();
		expect(session.remadeMuch(), "a cold build of a large program remakes much");
		expect(!moves || move() > 0, "what a cold build kept must move");
		expect(!moves || !session.remadeMuch(), "what was moved is not moved again");
		var program = many.join("\n");
		HostFiles.writeText(main, program.replace("var sum = 0;", "var sum = 1;"));
		compile();
		expect(!session.remadeMuch(), "a body edit leaves too little to walk the session for");
		session.betweenBuilds();
		HostFiles.writeText(value, declared.replace("get()", "get(?unused:Int)"));
		var changed = compile();
		expect(session.remadeMuch(), "a declaration change its callers follow remakes much");
		var moved = move();
		expect(!moves || moved > 0, "what a declaration change replaced must leave the heap");
		expect(!moves || !session.remadeMuch(), "what a declaration change replaced is moved once");
		var unchanged = compile();
		expect(unchanged.retyped.length == 0 && !moves || !session.remadeMuch(),
			"a no-op reuses what was moved and gives nothing to move");
		HostFiles.writeText(main, program.replace("var sum = 0;", "var sum = 2;"));
		var edited = compile();
		expect(edited.retyped.length > 0 && edited.retyped.length < changed.retyped.length,
			"a body edit after a move types only what it changed");
		var editedBytes = edited.artifact.hashLink().hashLinkBytes().toBytes();
		var fresh = CompilerDriver.compile(CompilerArguments.parse(args), _ -> {}, new CompilerSession());
		expect(editedBytes.compare(fresh.artifact.hashLink().hashLinkBytes().toBytes()) == 0,
			"a build on moved data must match a new session's");
		session.reset();
		for (path in HostFiles.readDirectory(directory))
			HostFiles.deleteFile(directory + "/" + path);
		HostFiles.deleteDirectory(directory);
	}

	/** Phase-end collections are on for a compile that keeps no session, off for one that does, and either can be asked for. */
	static function checkPhaseCollectionOptions():Void {
		function options(flags:Array<String>)
			return compiler.CompileOptions.fromArguments(flags);
		expect(!options([]).phaseCollections, "a session keeps the byte trigger alone");
		expect(options([compiler.CompileOptions.NO_KEEP_SESSION]).phaseCollections,
			"a compile that keeps no session collects at phase ends");
		expect(!options([compiler.CompileOptions.NO_KEEP_SESSION,
			compiler.CompileOptions.NO_PHASE_COLLECTIONS]).phaseCollections,
			"--no-phase-collections turns them off");
		expect(options([compiler.CompileOptions.PHASE_COLLECTIONS]).phaseCollections,
			"--phase-collections turns them on");
		for (flags in [
			[],
			[compiler.CompileOptions.NO_KEEP_SESSION],
			[compiler.CompileOptions.PHASE_COLLECTIONS],
			[compiler.CompileOptions.NO_KEEP_SESSION, compiler.CompileOptions.NO_PHASE_COLLECTIONS]
		])
			expect(options(options(flags).arguments()).phaseCollections == options(flags).phaseCollections,
				"the phase-collection flags round-trip");
		expect(options([compiler.CompileOptions.PHASE_COLLECTIONS]).key() == "", "phase collections change no output");
	}

	/** A source read once is kept only when no write overlapped the read: the file's version must not move across it. */
	static function checkReadGuard(path:String):Void {
		HostFiles.writeText(path, "class Guarded {}");
		expect(FileVersion.readSource(path) == "class Guarded {}", "a source nothing writes is read once");
		var writes = 0;
		var settled = FileVersion.unchangedRead(path, file -> {
			var text = HostFiles.readText(file);
			if (writes++ == 0)
				HostFiles.writeText(file, "class Guarded { static var edited = 1; }");
			return text;
		}, 4);
		expect(writes == 2 && settled == "class Guarded { static var edited = 1; }",
			"a source written during its read must be read again");
		// The same size, written after the clock moved on: only a fine modification time tells the versions apart.
		var sameSize = FileVersion.unchangedRead(path, file -> {
			var text = HostFiles.readText(file);
			if (text == "class Guarded { static var edited = 1; }") {
				Clock.sleep(0.02);
				HostFiles.writeText(file, "class Guarded { static var edited = 2; }");
			}
			return text;
		}, 4);
		expect(sameSize == "class Guarded { static var edited = 2; }",
			"a same-size write during a read must be detected");
		var always = FileVersion.unchangedRead(path, file -> {
			var text = HostFiles.readText(file);
			HostFiles.writeText(file, text + " ");
			return text;
		}, 4);
		expect(always == null, "a source written during every read must be refused");
		var refused = false;
		try
			FileVersion.readSource(path + ".missing")
		catch (_:Dynamic)
			refused = true;
		expect(refused, "a missing source must fail its read");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function functionByName(result:CompileResult, name:String):compiler.backend.hl.HlFunction {
		var module = result.artifact.hashLink().module, position = module.functionNames.indexOf(name);
		if (position < 0)
			throw 'Missing lowered function "$name"';
		return module.functions[position];
	}
}
