import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.query.QueryStore.StoredQueries;

/** One step of a compile server's session: what it is asked to do with the program `main` and `Server`'s text. */
typedef SessionStep = {
	final main:String;
	final ?server:String;

	/** Types the program without building it, as `haxeon check` does. */
	final ?checks:Bool;

	/** The step runs in a session restarted from the store the last one saved. */
	final ?restarts:Bool;
};

/**
 * Closures static fields hold (a lambda, another class's static method) stay in the program over a compile server's restarts. A
 * restored static field has no initializer to compile, so the session takes the stored boot function for it: that has to be one made
 * from the fields this program initializes, as they are now, or it names a closure the program does not have (`Unknown IR closure
 * target`). Each build is compared with a fresh compiler's.
 */
class ClosureTargetRestartMain {
	static inline final IDENTITY = "closure target test";

	static final OTHER = "class Other { public static function twice(n:Int):Int return n * 2; "
		+ "public static function thrice(n:Int):Int return n * 3; }";

	static final SERVER = "class Server { static final settled:() -> Int = () -> 5; "
		+ "static final named:Int->Int = Other.twice; static var count:Int = Std.int(Math.floor(1.5)); "
		+ "public static function run():Int return settled() + named(count); }";

	static final USES = "function main():Int return Server.run();";
	static final LEAVES = "function main():Int return 1;";

	static final failures:Array<String> = [];

	static function main():Void {
		for (packageCode in [true, false])
			for (checkReuse in [false, true]) {
				// The store of a program without `Server`, whose text the session has, says nothing of what `Server` names.
				replay("a module loaded and never built", packageCode, checkReuse,
					[{main: LEAVES}, {main: USES, restarts: true}]);
				// Without `Server`, the program's first boot part is another one of the same name.
				replay("a module leaves after a restart", packageCode, checkReuse,
					[{main: USES}, {main: LEAVES, restarts: true}]);
				// `--check-reuse` finds that a module of the project's own that returns lacks a function nothing calls
				// (`ProgramUnits.extended`), with or without a restart.
				if (packageCode || !checkReuse) {
					replay("a module leaves a running session and returns", packageCode, checkReuse,
						[{main: USES}, {main: LEAVES}, {main: USES}]);
					replay("a module leaves a restarted session and returns", packageCode, checkReuse, [
						{main: USES},
						{main: USES, restarts: true},
						{main: LEAVES},
						{main: USES}
					]);
				}
				for (edit in [
					{from: "= Other.twice", to: "= Other.thrice"},
					{from: "() -> 5", to: "() -> 6"},
					{from: "floor(1.5)", to: "floor(4.5)"},
					{from: "static final settled", to: "static final first:() -> Int = () -> 9; static final settled"},
					{
						from: "static final named:Int->Int = Other.twice;",
						to: "static function named(n:Int):Int return n;"
					}
				]) {
					var server = StringTools.replace(SERVER, edit.from, edit.to), what = '"${edit.to}"';
					expect(server != SERVER, 'Server has "${edit.from}"');
					replay('$what checked, then built', packageCode, checkReuse, [
						{main: USES},
						{main: USES, server: server, checks: true, restarts: true},
						{main: USES, server: server}
					]);
					replay('$what checked, then built after a restart', packageCode, checkReuse, [
						{main: USES},
						{main: USES, server: server, checks: true, restarts: true},
						{main: USES, server: server, restarts: true}
					]);
					replay('$what checked and taken back, then built', packageCode, checkReuse, [
						{main: USES},
						{main: USES, server: server, checks: true, restarts: true},
						{main: USES, restarts: true}
					]);
				}
			}
		settledRestartStaysLazy();
		if (failures.length > 0)
			throw failures.join("\n");
		Sys.println("PASS: the closures static fields hold stay in the program over a compile server's restarts");
	}

	/** Taking the stored boot functions still types nothing again when nothing changed. */
	static function settledRestartStaysLazy():Void {
		var first = session([], false), built = step(first, {main: USES}, true);
		var again = step(session([save(first, true)], false), {main: USES}, true);
		if (built == null || again == null)
			throw "a build gives a result";
		expect(again.metrics.retypedFunctions == 0 && again.metrics.modulesParsed == 0,
			'an unchanged restart typed ${again.metrics.retypedFunctions} functions and parsed ${again.metrics.modulesParsed} modules');
		expect(sameBytes(built, again), "an unchanged restart wrote other bytes");
	}

	static function replay(what:String, packageCode:Bool, checkReuse:Bool, steps:Array<SessionStep>):Void {
		var target = session([], checkReuse), segments:Array<haxe.io.Bytes> = [];
		for (index in 0...steps.length) {
			var next = steps[index],
				label = '$what (package code: $packageCode, --check-reuse: $checkReuse), step ${index + 1}';
			if (next.restarts == true) {
				segments.push(save(target, segments.length == 0));
				target = session(segments, checkReuse);
			}
			var failure = try {
				var result = step(target, next, packageCode),
					fresh = result == null ? null : step(session([], false), next, packageCode);
				result == null || fresh == null || sameBytes(fresh, result) ? null
					: "wrote other bytes than a fresh build";
			} catch (error:haxe.Exception) error.message;
			if (failure != null) {
				failures.push('$label: $failure');
				return;
			}
		}
	}

	/** The build `next` asks for, or null when it only checks. The session has every module's text, used or not. */
	static function step(target:Compiler, next:SessionStep, packageCode:Bool):Null<CompileResult> {
		target.update("Other.hx", OTHER, null, null, packageCode);
		target.update("Server.hx", next.server ?? SERVER, null, null, packageCode);
		target.update("Main.hx", next.main);
		if (next.checks == true) {
			target.analyze("Main");
			return null;
		}
		return target.compile("Main", null, false);
	}

	static function session(segments:Array<haxe.io.Bytes>, checkReuse:Bool):Compiler {
		var result = segments.length == 0 ? new Compiler("stdlib") : new Compiler("stdlib", null, null,
			new StoredQueries(IDENTITY, segments.copy(), true));
		result.options = new CompileOptions({checkReuse: checkReuse, compatHaxe: true});
		result.livePatching = false;
		return result;
	}

	static function save(target:Compiler, whole:Bool):haxe.io.Bytes {
		target.state.storedModules.capture(target.state);
		return target.state.queries.save(IDENTITY, whole).bytes();
	}

	static function sameBytes(left:CompileResult, right:CompileResult):Bool
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.equals(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
