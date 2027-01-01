import compiler.Compiler;
import compiler.compilation.SessionState;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.memory.Collector;

/**
 * A compile server compacts at its phase ends when the session's first build makes most of the program
 * (`SessionState.buildsMostOfProgram`, `PhaseCollections`). A unit cache restores the standard library into nearly every build,
 * which must not disqualify one whose own modules are the majority, or its peak is twice a one-shot's.
 *
 * Builds run through `CompilerDriver` with `--unit-cache=`, and the compaction is observed as collections: ballast holds the
 * heap past the size a server compacts from, and the trigger floor is raised past what any build here allocates, so a phase end
 * is the only thing that collects.
 */
class FirstBuildCompactionMain {
	static inline final COMPILER_VERSION = "first-build-compaction-test";

	/** More modules than the standard library gives a program that uses none of it. */
	static inline final MODULES = 300;

	/** Past `PhaseCollections`' smallest heap a server compacts (256 MB). */
	static inline final BALLAST_MEGABYTES = 300;

	static function main():Void {
		var work = HostFiles.fullPath(".") + "/out/first-build-compaction-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(work);
		defer std.fs.Files.removeTree(work).unwrap();
		var cache = Paths.join([work, "unit-cache"]),
			large = writeProgram(Paths.join([work, "large"]), MODULES),
			small = writeProgram(Paths.join([work, "small"]), 0);

		// Fills the unit cache with the standard library.
		var populate = new CompilerSession(COMPILER_VERSION);
		CompilerDriver.compile(request(work, large, cache, "populate.hl"), _ -> {}, populate);
		populate.reset();

		var ballast:Array<Bytes> = [for (_ in 0...BALLAST_MEGABYTES) Bytes.alloc(1024 * 1024)];
		var trigger = Collector.minimumTriggerBytes();
		Collector.setMinimumTriggerBytes((16:Int64) * 1024 * 1024 * 1024);
		defer Collector.setMinimumTriggerBytes(trigger);
		expect(Collector.heapBytes() >= (256:Int64) * 1024 * 1024, "the ballast did not grow the heap");

		// The standard library restored, the program's own modules the majority: compacts.
		var session = new CompilerSession(COMPILER_VERSION);
		var collections = build(session, request(work, large, cache, "large.hl"));
		inspect(session, state -> {
			var restored = state.storedModules.restoredCount();
			expect(restored > 0, "the unit cache seeded nothing");
			expect(restored * 2 < state.modules.size(), '$restored of ${state.modules.size()} modules were restored');
			expect(!state.buildsFromNothing(), "a seeded build is not one from nothing");
			expect(!state.buildsMostOfProgram(), "a session that has built once makes most of nothing");
			state.compiledOnce = false;
			expect(state.buildsMostOfProgram(), "the seeded first build made most of the program");
			state.compiledOnce = true;
		});
		expect(collections > 0, "the seeded first build did not compact at its phase ends");

		// A later build of the session does not compact.
		HostFiles.writeText(Paths.join([large, "Main.hx"]),
			mainSource(MODULES) + "// edited\nfunction added():Int return 1;\n");
		collections = build(session, request(work, large, cache, "large.hl"));
		expect(collections == 0, 'a warm build collected $collections times');
		session.reset();

		// The restored standard library is most of a small program: does not compact.
		session = new CompilerSession(COMPILER_VERSION);
		collections = build(session, request(work, small, cache, "small.hl"));
		inspect(session, state -> {
			var restored = state.storedModules.restoredCount();
			expect(restored * 2 >= state.modules.size(),
				'only $restored of ${state.modules.size()} modules were restored');
			state.compiledOnce = false;
			expect(!state.buildsMostOfProgram(), "a build mostly restored does not make most of the program");
			state.compiledOnce = true;
		});
		expect(collections == 0, 'a mostly restored first build collected $collections times');
		session.reset();

		expect(ballast.length == BALLAST_MEGABYTES, "the ballast must outlive the builds");
		println("PASS: a unit-cache-seeded first build compacts when it makes most of the program, and only then");
	}

	static function mainSource(modules:Int):String {
		var imports = "", sum = "0";
		for (index in 0...modules) {
			imports += 'import Part$index;\n';
			sum += ' + Part$index.value()';
		}
		return imports + 'function main():Int return $sum;\n';
	}

	static function writeProgram(directory:String, modules:Int):String {
		HostFiles.createDirectory(directory);
		for (index in 0...modules)
			HostFiles.writeText(Paths.join([directory, 'Part$index.hx']),
				'class Part$index { public static function value():Int return $index; }\n');
		HostFiles.writeText(Paths.join([directory, "Main.hx"]), mainSource(modules));
		return directory;
	}

	static function request(work:String, source:String, cache:String, output:String)
		return CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$source',
			"--entry=Main",
			'--output=${Paths.join([work, output])}',
			'--unit-cache=$cache',
			Paths.join([source, "Main.hx"])
		]);

	/** Builds `request` in `session` and returns how many collections that took. */
	static function build(session:CompilerSession, request:compiler.driver.CompilerRequest):Int64 {
		var before = Collector.collections();
		CompilerDriver.compile(request, _ -> {}, session);
		return Collector.collections() - before;
	}

	static function inspect(session:CompilerSession, check:(SessionState) -> Void):Void
		session.withOverlays([], (active:Compiler) -> check(active.state));

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
