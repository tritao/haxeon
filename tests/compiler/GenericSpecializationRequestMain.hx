import compiler.Compiler;
import compiler.query.QueryStore.StoredQueries;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;

using compiler.compilation.BackendArtifact;

/**
 * A generic function specialization's request holds the inputs its producer reads besides the caller's typing stack
 * (docs/adr/0042-results-are-owned-by-stable-identity.md). With request checks on, every caller of one emitted name must give
 * the same inputs, whatever their order and whichever worker typed them, and a disagreement fails the compile. In either mode,
 * the producer types each supported body from its request replayed against the current declarations, without the caller,
 * and the emitted module is the one an unchecked build emits.
 */
class GenericSpecializationRequestMain {
	static final LIBRARY = [
		"class Library {",
		"	public static function identity<T>(value:T):T return value;",
		"	public static function total<T>(values:Iterable<T>, weight:T->Int):Int {",
		"		var sum = 0;",
		"		for (value in values) sum += weight(value);",
		"		return sum;",
		"	}",
		"}"
	].join("\n");

	static final HOLDER = [
		"class Holder<T> {",
		"	final value:T;",
		"	public function new(value:T) this.value = value;",
		"	public function pair<U>(other:U):U return other;",
		"}"
	].join("\n");

	static final FIRST = "	static function first():Int return Library.identity(1) + Library.total([1, 2], v -> v)"
		+ " + new Holder(\"a\").pair(3);";
	static final SECOND = "	static function second():Int return Library.identity(2) + Library.total([3], v -> v)"
		+ " + new Holder(\"b\").pair(4);";

	static function main():Void {
		registryChecks();
		movedRequests(false);
		movedRequests(true);
		// Both callers share each key; the order they are typed in does not change any request.
		var forward = build([FIRST, SECOND], true), reversed = build([SECOND, FIRST], true);
		for (name => spelled in forward)
			if (name != EMITTED && reversed.get(name) != spelled)
				throw 'request of $name depends on caller order: $spelled; ${reversed.get(name)}';
		if (Lambda.count(forward) != Lambda.count(reversed))
			throw "caller order changed the specializations requested";
		var unchecked = build([FIRST, SECOND], false);
		if (unchecked.get(EMITTED) != forward.get(EMITTED))
			throw "replaying requests changed the emitted module";
		Sys.println("PASS: generic specialization requests agree across callers and workers");
	}

	/** Exercise both elaboration and concrete iteration without typing either caller a second time. */
	static function movedRequests(restart:Bool):Void {
		var identity = "specialization replay test";
		function setup(prefix:String, ?store:StoredQueries):Compiler {
			var compiler = new Compiler("stdlib", null, null, store);
			if (store != null && !compiler.storeLoaded)
				throw "could not restore specialization requests";
			compiler.livePatching = false;
			compiler.addSourceRoot("stdlib");
			compiler.update("Library.hx", prefix + LIBRARY);
			compiler.update("Holder.hx", prefix + HOLDER);
			compiler.update("Main.hx", [
				"class Main {",
				FIRST,
				SECOND,
				"	static function main():Int return first() + second();",
				"}"
			].join("\n"));
			return compiler;
		}
		var warm = setup("");
		@:privateAccess warm.state.genericSpecializations.beginRequestCheck();
		warm.compile("Main");
		var original = @:privateAccess warm.state.genericSpecializations;
		var expected = [for (name in @:privateAccess original.names)
			if (StringTools.startsWith(name, "$generic:Library.")
			|| StringTools.startsWith(name, "$generic:Holder.pair[")) name];
		if (expected.length != 3)
			throw 'expected static, iteration and instance specializations: $expected';
		var segments:Array<haxe.io.Bytes> = [];
		var previous = "";
		for (prefix in ["\n", ""]) {
			if (restart) {
				warm.state.storedModules.capture(warm.state);
				segments.push(warm.state.queries.save(identity, segments.length == 0).bytes());
				var restored = setup(previous, new StoredQueries(identity, segments, true));
				@:privateAccess restored.state.genericSpecializations.beginRequestCheck();
				var unchanged = restored.compile("Main");
				if (unchanged.retyped.length != 0)
					throw 'unchanged restart retyped ${unchanged.retyped}';
				restored.state.storedModules.capture(restored.state);
				if (restored.state.queries.changedSinceSave())
					throw 'unchanged restart would write ${restored.state.queries.changedKinds()}';
				// Edit immediately on reopening the base. On the delta restart edit the verified session.
				warm = segments.length == 1 ? setup(previous, new StoredQueries(identity, segments, true)) : restored;
				@:privateAccess warm.state.genericSpecializations.beginRequestCheck();
			}
			previous = prefix;
			warm.update("Library.hx", prefix + LIBRARY);
			warm.update("Holder.hx", prefix + HOLDER);
			var built = warm.compile("Main");
			for (caller in ["Main.first", "Main.second"])
				if (built.retyped.contains(caller))
					throw 'moving methods retyped $caller: ${built.retyped}';
			var registry = @:privateAccess warm.state.genericSpecializations;
			for (name in expected)
				if (registry.replayed(name) != true)
					throw 'missing independent replay of $name';
			var fresh = setup(prefix).compile("Main");
			if (built.artifact.hashLink().hashLinkBytes().flatten()
				.compare(fresh.artifact.hashLink().hashLinkBytes().flatten()) != 0)
				throw "moved requests produced different bytes from a fresh build";
		}
	}

	/** The key of the emitted module's bytes in what `build` returns. */
	static final EMITTED = "emitted";

	/**
	 * The emitted module (at `EMITTED`) of a program with `callers` and, when `check`, the recorded request of each generic
	 * function specialization it requests, which must have been typed by replay: an ordinary instance method (`Holder.pair`),
	 * a static method and one with an iteration parameter (`Library.total`) are supported.
	 */
	static function build(callers:Array<String>, check:Bool):Map<String, String> {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		var registry:GenericSpecializationRegistry = @:privateAccess compiler.state.genericSpecializations;
		if (check)
			registry.beginRequestCheck();
		compiler.update("Library.hx", LIBRARY);
		compiler.update("Holder.hx", HOLDER);
		compiler.update("Main.hx", ["class Main {"].concat(callers).concat([
			"	static function main():Int return first() + second();",
			"}"
		]).join("\n"));
		var emitted = compiler.compile("Main").artifact.hashLink().hashLinkBytes().flatten();
		var result:Map<String, String> = [EMITTED => emitted.toHex()];
		if (!check)
			return result;
		registry = @:privateAccess compiler.state.genericSpecializations;
		for (origin in ["Library.identity", "Library.total", "Holder.pair"]) {
			var found = false;
			for (name in @:privateAccess registry.names)
				if (StringTools.startsWith(name, "$generic:" + origin + "[")) {
					var spelled = registry.recordedRequest(name);
					if (spelled == null)
						throw 'no request recorded for $name';
					if (registry.replayed(name) != true)
						throw '$name was not typed from its replayed request: ${registry.replayed(name)}';
					result.set(name, spelled);
					found = true;
				}
			if (!found)
				throw 'no specialization of $origin';
		}
		return result;
	}

	/** Requests agree regardless of map order, conflicts fail, and a worker's conflicting request fails its merge. */
	static function registryChecks():Void {
		var registry = new GenericSpecializationRegistry();
		registry.beginRequestCheck();
		var made = registry.request("Library.identity", [TInt], ["layout"]);
		registry.recordRequest(request(made.name, ["T" => TInt, "U" => TString]));
		registry.recordRequest(request(made.name, ["U" => TString, "T" => TInt]));
		if (registry.recordedRequest(made.name) == null)
			throw "request not recorded";
		expectConflict("a different substitution", () -> registry.recordRequest(request(made.name, ["T" => TFloat])));
		var worker = registry.copy();
		worker.recordRequest(request("$generic:other", ["T" => TInt]));
		registry.recordRequest(request("$generic:other", ["T" => TString]));
		expectConflict("a worker's merge", () -> registry.mergeFrom(worker));
		registry.beginRequestCheck();
		registry.recordRequest(request(made.name, ["T" => TFloat]));
		registry.recordReplay(made.name, true);
		registry.recordReplay(made.name, false);
		if (registry.replayed(made.name) != true)
			throw "the first replay outcome was not kept";
		var replayWorker = registry.copy();
		replayWorker.recordReplay("$generic:fallback", false);
		registry.mergeFrom(replayWorker);
		if (registry.replayed("$generic:fallback") != false)
			throw "a worker's replay outcome was not merged";
		var unchecked = new GenericSpecializationRegistry();
		unchecked.recordRequest(request(made.name, ["T" => TInt]));
		unchecked.recordRequest(request(made.name, ["T" => TFloat]));
		unchecked.recordReplay(made.name, true);
		if (unchecked.recordedRequest(made.name) != null || unchecked.replayed(made.name) != null)
			throw "a request was kept with checks off";
	}

	static function request(name:String, substitutions:Map<String, CompilerType>):GenericSpecializationRequest
		return {
			name: name,
			origin: "Library.identity",
			representations: [TInt],
			policies: ["layout"],
			owner: "Library",
			functionName: "identity",
			isStatic: true,
			receiver: TInstance(Class, DeclarationId.of("Library"), []),
			substitutions: substitutions,
			constants: []
		};

	static function expectConflict(what:String, run:Void->Void):Void {
		var failure:Null<String> = null;
		try run() catch (error:Dynamic) failure = Std.string(error);
		if (failure == null || failure.indexOf("different inputs") < 0)
			throw '$what did not fail the request check: $failure';
	}
}
