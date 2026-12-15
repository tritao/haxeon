import compiler.Compiler;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;

/**
 * A generic function specialization's request holds the inputs its producer reads besides the caller's typing stack
 * (docs/design/INCREMENTAL_COMPILATION_PLAN.md, phase 1). With request checks on, every caller of one emitted name must give
 * the same inputs, whatever their order and whichever worker typed them, and a disagreement fails the compile.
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
		// Both callers share each key; the order they are typed in does not change any request.
		var forward = build([FIRST, SECOND]), reversed = build([SECOND, FIRST]);
		for (name => spelled in forward)
			if (reversed.get(name) != spelled)
				throw 'request of $name depends on caller order: $spelled; ${reversed.get(name)}';
		if (Lambda.count(forward) != Lambda.count(reversed))
			throw "caller order changed the specializations requested";
		Sys.println("PASS: generic specialization requests agree across callers and workers");
	}

	/** The recorded request of each generic function specialization a program with `callers` requests. */
	static function build(callers:Array<String>):Map<String, String> {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.addSourceRoot("stdlib");
		var registry:GenericSpecializationRegistry = @:privateAccess compiler.state.genericSpecializations;
		registry.beginRequestCheck();
		compiler.update("Library.hx", LIBRARY);
		compiler.update("Holder.hx", HOLDER);
		compiler.update("Main.hx", ["class Main {"].concat(callers).concat([
			"	static function main():Int return first() + second();",
			"}"
		]).join("\n"));
		compiler.compile("Main");
		registry = @:privateAccess compiler.state.genericSpecializations;
		var result:Map<String, String> = [];
		for (origin in ["Library.identity", "Library.total", "Holder.pair"]) {
			var found = false;
			for (name in @:privateAccess registry.names)
				if (StringTools.startsWith(name, "$generic:" + origin + "[")) {
					var spelled = registry.recordedRequest(name);
					if (spelled == null)
						throw 'no request recorded for $name';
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
		var unchecked = new GenericSpecializationRegistry();
		unchecked.recordRequest(request(made.name, ["T" => TInt]));
		unchecked.recordRequest(request(made.name, ["T" => TFloat]));
		if (unchecked.recordedRequest(made.name) != null)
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
