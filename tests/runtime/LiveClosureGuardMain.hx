using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import runtime.ValueText;
import std.code.CodeError;
import std.code.LoadedModule;
import std.code.Patch;

/**
 * Closures the running program stored outlive the edit that changes or deletes their function:
 *
 * - A function whose signature changed leaves its old slot an adapter to the new code, when one can be built: a stored closure
 *   runs the new code with the defaults of the parameters it gained, across any number of edits (`HlModuleAssembler`).
 * - When none can be built (a required parameter was added), or the function was deleted, the patch names it as a guard and
 *   the runtime refuses the patch while a stored closure still reaches it, saying what holds it. A strict live host shows
 *   that refusal; the default host reloads instead. With no such closure the patch applies.
 */
class LiveClosureGuardMain {
	static function main():Void {
		adaptsStoredClosures();
		refusesIncompatibleSignatureWithStoredClosure();
		patchesIncompatibleSignatureWithoutStoredClosure();
		refusesDeletedStoredHandler();
		patchesDeletedHandlerNobodyStores();
		patchesDeletedHandlerTheUiRebuilds();
		rebuildsAfterAThrowingRelease();
		releasesAndRebuildsOnAnUnguardedPatch();
		refusesDeletingAHandlerAPatchStored();
		refusesDeletingManyStoredHandlers();
		refusesDeletingAHandlerANativeRootHolds();
		refusesDeletingAHandlerAThreadHolds();
		println("PASS: stored closures run adapted code, and a patch that would strand them is refused with what holds them");
	}

	/** A closure to `scale`, stored before two edits that each add a defaulted parameter, runs the latest code each time. */
	static function adaptsStoredClosures():Void {
		var versions = [
			"function scale(v:Int):Int return v * 2;\n",
			"function scale(v:Int, by:Int = 3):Int return v * by;\n",
			"function scale(v:Int, by:Int = 3, ?plus:Null<Int>):Int return v * by + (plus == null ? 1000 : plus);\n"
		];
		// Once `scale` has optional parameters it is no `Int->Int`: the edited source stores a lambda instead, but the closure
		// stored at the start is the one that keeps running.
		var session = start(storedScale(versions[0]));
		expect(session.live.callInt(session.mainId), 8, "the stored closure before the edits");
		patch(session, storedScale(versions[1], "v -> scale(v)"), "a defaulted parameter added");
		expect(session.live.callInt(session.mainId), 12,
			"the stored closure after a defaulted parameter was added");
		patch(session, storedScale(versions[2], "v -> scale(v)"), "a second defaulted parameter added");
		expect(session.live.callInt(session.mainId), 1012,
			"the stored closure after two edits, through one adapter");
		session.live.dispose();
	}

	static function refusesIncompatibleSignatureWithStoredClosure():Void {
		var session = start(storedScale("function scale(v:Int):Int return v * 2;\n"));
		expect(session.live.callInt(session.mainId), 8, "the stored closure before the edit");
		var message = refused(session,
			storedScale("function scale(v:Int, by:Int):Int return v * by;\n", "v -> scale(v, 2)"),
			"a required parameter added");
		mention(message, "Main.scale changed signature incompatibly", "the refusal");
		mention(message, "1 stored closure still references it", "the refusal");
		mention(message, "Holder.scaler", "the refusal");
		// Nothing applied: the stored closure still runs the code it had.
		expect(session.live.callInt(session.mainId), 8, "the stored closure after the refused patch");
		session.live.dispose();
	}

	static function patchesIncompatibleSignatureWithoutStoredClosure():Void {
		var program = (scale:String, call:String) -> scale + "function main():Int return " + call + ";\n";
		var session = start(program("function scale(v:Int):Int return v * 2;\n", "scale(4)"));
		expect(session.live.callInt(session.mainId), 8, "before the edit");
		patch(session, program("function scale(v:Int, by:Int):Int return v * by;\n", "scale(4, 5)"),
			"a required parameter added, nothing stored");
		expect(session.live.callInt(session.mainId), 20, "after a required parameter was added");
		session.live.dispose();
	}

	static function refusesDeletedStoredHandler():Void {
		var session = start(handlers(["x -> x + 1", "x -> x * 10"], true));
		expect(session.live.callInt(session.mainId), 2 * 100 + 10, "the stored handlers before the edit");
		var message = refused(session, handlers(["x -> x * 10"], true), "the first stored handler deleted");
		mention(message, "a deleted lambda at Main.hx:", "the refusal");
		mention(message, "Ui.handlers[0]", "the refusal");
		expect(session.live.callInt(session.mainId), 2 * 100 + 10,
			"the stored handlers after the refused patch");
		session.live.dispose();
	}

	static function patchesDeletedHandlerNobodyStores():Void {
		var session = start(handlers(["x -> x + 1", "x -> x * 10"], false));
		expect(session.live.callInt(session.mainId), 2 * 100 + 10, "the handlers before the edit");
		patch(session, handlers(["x -> x * 10"], false), "a handler nobody stores deleted");
		expect(session.live.callInt(session.mainId), 10, "the handlers after the edit");
		keepsOnlyTheSlotsOfDropped(session);
		session.live.dispose();
	}

	/**
	 * The lambdas the last patch retired keep their slots, but the compiler lets their IR go: nothing the running module holds
	 * reaches them once the patch applied (`HlFunctionCache.vacate`). A deleted sibling is retired, as its name passes to the next.
	 */
	static function keepsOnlyTheSlotsOfDropped(session:{
		compiler:Compiler,
		build:Dynamic,
		live:std.code.LoadedModule,
		mainId:Int
	}):Void {
		var backend:Null<compiler.compilation.HashLinkBackendSession> =
			session.compiler.state.backend is compiler.compilation.HashLinkBackendSession
			? cast session.compiler.state.backend : null;
		if (backend == null)
			throw "the session has no HashLink backend";
		var cache = backend.assembler.cache, dropped = 0;
		for (name in cache.slots)
			if (compiler.abi.RetiredName.is(name)) {
				var retired = cache.functionOf(name);
				if (retired == null)
					throw 'the compiler has no IR for the dropped function $name';
				var body = retired.body,
					terminator = body.blockCount() == 1 ? body.terminatorRow(0) : -1,
					first = body.blockCount() == 1 ? body.firstRow(0) : -1;
				if (terminator < 0)
					throw 'the compiler still keeps the IR of the dropped function $name';
				if (first < 0 || body.nextRow(first) != terminator
					|| body.opcode(first) != compiler.ir.IrOpcode.ConstNull
					|| body.opcode(terminator) != compiler.ir.IrOpcode.Throw)
					throw 'the compiler still keeps the IR of the dropped function $name';
				dropped++;
			}
		if (dropped == 0)
			throw "the edit retired no lambda";
	}

	/**
	 * A handler only the UI holds, which the app rebuilds around a patch (`liveRelease`, `liveRebuild`): deleting it patches,
	 * and the rebuilt UI runs the new handlers. The same edit without letting go first is refused.
	 */
	static function patchesDeletedHandlerTheUiRebuilds():Void {
		var ui = (bodies:Array<String>) -> "class Ui {\n  public static var handlers:Array<Int->Int> = [];\n"
			+ "  public static function build():Void {\n"
			+ [for (body in bodies) '    handlers.push($body);\n'].join("") + "  }\n}\n"
			+ "function liveRelease():Void Ui.handlers = [];\n" + "function liveRebuild():Void Ui.build();\n"
			+ "function main():Int {\n"
			+ "  if (Ui.handlers.length == 0) Ui.build();\n" + "  var value = 0;\n"
			+ "  for (handler in Ui.handlers) value = value * 100 + handler(1);\n"
			+ "  return value;\n}\n";
		var session = start(ui(["x -> x + 1", "x -> x * 10"]));
		expect(session.live.callInt(session.mainId), 2 * 100 + 10, "the UI's handlers before the edit");
		var changed = compileEdit(session, ui(["x -> x * 10"]), "a handler the UI holds deleted");
		var patch = new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions);
		// Without letting go first, the UI's closure strands the patch.
		mention(closuresHeld(session.live.apply(patch), "the UI still held the deleted handler"), "Ui.handlers[0]",
			"the refusal without the rebuild hooks");
		session.live.applyRebuilding(patch,
			session.live.requireFunctionId("Main.liveRelease"),
			session.live.requireFunctionId("Main.liveRebuild"),
			(_, error) -> throw 'a rebuild hook threw: $error').unwrap();
		expect(session.live.callInt(session.mainId), 10, "the rebuilt UI's handlers after the edit");
		session.live.dispose();
	}

	/**
	 * A `liveRelease` that throws before letting go of anything: the patch is still tried, and refused, since the UI still
	 * holds the deleted handler; `liveRebuild` runs anyway, so the UI is not left released. What is thrown is the patch's
	 * refusal; the hook's error goes to `hookFailed`.
	 */
	static function rebuildsAfterAThrowingRelease():Void {
		var ui =
			(bodies:Array<String>) -> "class Ui {\n  public static var handlers:Array<Int->Int> = [];\n  public static var rebuilds = 0;\n"
			+ "  public static function build():Void {\n    handlers = [];\n"
			+ [for (body in bodies) '    handlers.push($body);\n'].join("")
			+ "  }\n}\n" + "function liveRelease():Void throw \"release failed\";\n"
			+ "function liveRebuild():Void {\n  Ui.rebuilds++;\n  Ui.build();\n}\n" + "function main():Int {\n"
			+ "  if (Ui.handlers.length == 0) Ui.build();\n" + "  var value = Ui.rebuilds;\n"
			+ "  for (handler in Ui.handlers) value = value * 100 + handler(1);\n" + "  return value;\n}\n";
		var session = start(ui(["x -> x + 1", "x -> x * 10"]));
		expect(session.live.callInt(session.mainId), 2 * 100 + 10, "the UI's handlers before the edit");
		var changed = compileEdit(session, ui(["x -> x * 10"]), "a handler the UI holds deleted");
		var hookErrors:Array<String> = [];
		_ = closuresHeld(session.live.applyRebuilding(new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions),
			session.live.requireFunctionId("Main.liveRelease"),
			session.live.requireFunctionId("Main.liveRebuild"),
			(rebuilding, error) -> hookErrors.push((rebuilding ? "rebuild: " : "release: ") + error)),
			"the UI still held the deleted handler");
		// The module's exception names the module's frames under its message (module-exception-stack).
		if (hookErrors.length != 1 || hookErrors[0].split("\n")[0] != "release: release failed"
			|| !hookErrors[0].contains("Main.liveRelease(Main.hx:"))
			throw 'the throwing release was not reported once with its exception message and frames: $hookErrors';
		// The old code still runs, and `liveRebuild` ran once: the UI holds both handlers again.
		expect(session.live.callInt(session.mainId), (1 * 100 + 2) * 100 + 10,
			"the UI after the refused patch");
		session.live.dispose();
	}

	/**
	 * A patch that drops nothing (a handler's or custom painter's body edited) has no guards, yet still calls both
	 * `liveRelease` and `liveRebuild` so retained custom paint keys and caches are invalidated before the next frame.
	 */
	static function releasesAndRebuildsOnAnUnguardedPatch():Void {
		var ui = (body:String) -> "class Ui {
  public static var handlers:Array<Int->Int> = [];
"
			+ "  public static var releases = 0;
  public static var rebuilds = 0;
"
			+ "  public static function build():Void {
    handlers = [];
" + '    handlers.push($body);
' + "  }
}
"
			+ "function liveRelease():Void {
  Ui.releases++;
  Ui.handlers = [];
}
"
			+ "function liveRebuild():Void {
  Ui.rebuilds++;
  Ui.build();
}
" + "function main():Int {
"
			+ "  if (Ui.handlers.length == 0) Ui.build();
"
			+ "  return Ui.releases * 1000 + Ui.rebuilds * 100 + Ui.handlers[0](1);
}
";
		var session = start(ui("x -> x + 1"));
		expect(session.live.callInt(session.mainId), 2, "the UI before the edit");
		var changed = compileEdit(session, ui("x -> x + 5"), "a handler's body edited");
		var patch = new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions);
		if (patch.hasGuards())
			throw 'editing a handler body produced a patch with guards';
		session.live.applyRebuilding(patch,
			session.live.requireFunctionId("Main.liveRelease"),
			session.live.requireFunctionId("Main.liveRebuild"),
			(_, error) -> throw 'a rebuild hook threw: $error').unwrap();
		expect(session.live.callInt(session.mainId), 1000 + 100 + 6,
			"one release, one rebuild, and the new body");
		session.live.dispose();
	}

	/**
	 * A handler a patch starts storing (`Button.onClick = handleClick` added by an edit), which a later edit deletes: the
	 * patch is refused while the field holds it.
	 */
	static function refusesDeletingAHandlerAPatchStored():Void {
		var button = "class Button {\n  public static var onClick:Null<Int->Int> = null;\n}\n",
			click =
				"function click():Int {\n  var handler = Button.onClick;\n  return handler == null ? -1 : handler(1);\n}\n";
		var session = start(button + click + "function main():Int return click();\n");
		expect(session.live.callInt(session.mainId), -1, "before any handler");
		patch(session, button + click + "function handleClick(x:Int):Int return x + 41;\n"
			+ "function main():Int {\n  if (Button.onClick == null) Button.onClick = handleClick;\n  return click();\n}\n",
			"a stored handler added");
		expect(session.live.callInt(session.mainId), 42, "the handler the patch stored");
		var message = refused(session, button + click + "function main():Int return click();\n",
			"the stored handler deleted");
		mention(message, "handleClick", "the refusal");
		mention(message, "Button.onClick", "the refusal");
		expect(session.live.callInt(session.mainId), 42, "the stored handler after the refused patch");
		session.live.dispose();
	}

	/**
	 * More stored handlers than the module's first list of static closures holds (64): 70 the module stores from its first
	 * code, 40 more a patch stores. Deleting either kind is refused; deleting one nobody stores patches.
	 */
	static function refusesDeletingManyStoredHandlers():Void {
		// h0...h69 stored by the module's first code, h70...h109 by a patch's; `deleted` is left out, and pushed nowhere.
		function program(count:Int, deleted:Int, unused:Bool):String {
			var source =
				"class Ui {
  public static var handlers:Array<Int->Int> = [];
  public static var extra:Array<Int->Int> = [];
}
";
			for (i in 0...count)
				if (i != deleted)
					source += 'function h$i(x:Int):Int return x + $i;
';
			if (unused)
				source += "function unused(x:Int):Int return x;
";
			source += "function main():Int {
";
			// Code that only moves is not patched, so the edit that deletes `unused` also changes `main`: its patch carries the
			// guard of the deleted function.
			if (!unused)
				source += "  if (Ui.extra.length < 0) return -1;
";
			source += "  if (Ui.handlers.length == 0) {
";
			for (i in 0...70)
				if (i != deleted)
					source += '    Ui.handlers.push(h$i);
';
			source += "  }
";
			if (count > 70) {
				source += "  if (Ui.extra.length == 0) {
";
				for (i in 70...count)
					if (i != deleted)
						source += '    Ui.extra.push(h$i);
';
				source += "  }
";
			}
			return source + "  var total = 0;
  for (handler in Ui.handlers) total += handler(1);
"
				+ "  for (handler in Ui.extra) total += handler(1);
  return total;
}
";
		}
		function sum(count:Int):Int {
			var total = 0;
			for (i in 0...count)
				total += i + 1;
			return total;
		}
		// A refused edit stays the compiler's last build, so each refusal gets a session of its own.
		function stored():{compiler:Compiler, build:Dynamic, live:std.code.LoadedModule, mainId:Int} {
			var session = start(program(70, -1, true));
			expect(session.live.callInt(session.mainId), sum(70), "the 70 handlers the module stores");
			patch(session, program(110, -1, true), "40 stored handlers added");
			expect(session.live.callInt(session.mainId), sum(110), "the 110 stored handlers");
			return session;
		}
		var session = stored();
		var message = refused(session, program(110, 69, true), "the last handler the module stored deleted");
		mention(message, "h69", "the refusal");
		mention(message, "Ui.handlers[69]", "the refusal");
		session.live.dispose();
		session = stored();
		patch(session, program(110, -1, false), "a handler nobody stores deleted");
		expect(session.live.callInt(session.mainId), sum(110), "the stored handlers after the edit");
		message = refused(session, program(110, 109, false), "the last handler the patch stored deleted");
		mention(message, "h109", "the refusal");
		mention(message, "Ui.extra[39]", "the refusal");
		session.live.dispose();
	}

	/**
	 * A handler only a native root holds: deleting it is refused. HashLink's thread-local storage keeps its value in a root
	 * (`hl_tls_set`), as a native UI callback would.
	 */
	static function refusesDeletingAHandlerANativeRootHolds():Void {
		var holder =
			"@:hlNative(\"std\", \"tls_alloc\") extern function tlsAlloc(gcValue:Bool):runtime.NativeHandle<\"hl_tls\">;\n"
			+ "@:hlNative(\"std\", \"tls_get\") extern function tlsGet(tls:runtime.NativeHandle<\"hl_tls\">):Dynamic;\n"
			+ "@:hlNative(\"std\", \"tls_set\") extern function tlsSet(tls:runtime.NativeHandle<\"hl_tls\">, value:Dynamic):Void;\n"
			+ "class Holder {\n  public static var local:runtime.NativeHandle<\"hl_tls\"> = tlsAlloc(true);\n}\n";
		var session = start(holder + "function handleKey(x:Int):Int return x * 3;\n" + "function main():Int {\n"
			+ "  if (tlsGet(Holder.local) == null) tlsSet(Holder.local, handleKey);\n  var handler:Int->Int = tlsGet(Holder.local);\n"
			+ "  return handler(2);\n}\n");
		expect(session.live.callInt(session.mainId), 6, "the handler thread-local storage holds");
		var message = refused(session, holder + "function main():Int return tlsGet(Holder.local) == null ? -1 : 0;\n",
			"the handler deleted");
		mention(message, "handleKey", "the refusal");
		mention(message, "held by a native root", "the refusal");
		expect(session.live.callInt(session.mainId), 6, "the handler after the refused patch");
		session.live.dispose();
	}

	/** A handler only a waiting thread's local holds: deleting it is refused while the thread runs, and patches once it ended. */
	static function refusesDeletingAHandlerAThreadHolds():Void {
		function program(handler:Bool):String
			return "import std.thread.Thread;\nimport std.time.Clock;\n"
				+ "class Work {\n  public static var ready = false;\n  public static var stop = false;\n"
				+ "  public static var finished = false;\n  public static var result = 0;\n}\n"
				+ (handler ? "function handleTick(x:Int):Int return x + 5;\n" : "")
				+ "function start():Int {\n  Thread.spawn(\"work\", function() {\n"
				+ (handler ? "    var held:Int->Int = handleTick;\n" : "")
				+ "    Work.ready = true;\n    while (!Work.stop) Clock.sleep(0.001);\n"
				+ (handler ? "    Work.result = held(1);\n" : "")
				+ "    Work.finished = true;\n  });\n  while (!Work.ready) Clock.sleep(0.001);\n  return 0;\n}\n"
				+ "function finish():Int {\n  Work.stop = true;\n  while (!Work.finished) Clock.sleep(0.001);\n  return Work.result;\n}\n"
				+ "function main():Int return 0;\n";
		// Built without inlining: the inliner would turn the thread's call through `held` into the handler's body, and the
		// thread would hold no closure for the guard to find.
		var session = start(program(true), false);
		var finish:Int = session.live.requireFunctionId("Main.finish");
		expect(session.live.callInt(session.live.requireFunctionId("Main.start")), 0, "starting the thread");
		var changed = compileEdit(session, program(false), "the handler a thread holds deleted");
		var edit = new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions);
		var refusal = closuresHeld(session.live.apply(edit), "a running thread held the deleted handler");
		mention(refusal, "handleTick", "the refusal");
		mention(refusal, "held by a running thread", "the refusal");
		expect(session.live.callInt(finish), 6, "the thread's handler after the refused patch");
		switch session.live.apply(edit) {
			case Ok(_):
			case Err(error): throw 'the patch was refused once the thread ended: ${error.describe()}';
		}
		session.live.dispose();
	}

	/** A program that stores `store`, a closure to `scale` by default, once and calls it with 4. */
	static function storedScale(scale:String, store:String = "scale"):String
		return scale + "class Holder {\n  public static var scaler:Null<Int->Int> = null;\n}\n"
			+ "function main():Int {\n"
			+ "  if (Holder.scaler == null) Holder.scaler = " + store + ";\n"
			+ "  var stored:Int->Int = Holder.scaler;\n" + "  return stored(4);\n"
			+ "}\n";

	/** Handlers registered on each call (`stored` false) or once, kept in `Ui.handlers`, each run with 1. */
	static function handlers(bodies:Array<String>, stored:Bool):String {
		var pushes = [for (body in bodies) '    into.push($body);\n'].join("");
		return "class Ui {\n" + "  public static var handlers:Array<Int->Int> = [];\n"
			+ "  public static function register(into:Array<Int->Int>):Void {\n"
			+ pushes + "  }\n" + "}\n" + "function main():Int {\n"
			+ (stored ? "  if (Ui.handlers.length == 0) Ui.register(Ui.handlers);\n  var list = Ui.handlers;\n"
			: "  var list:Array<Int->Int> = [];\n  Ui.register(list);\n")
			+ "  var value = 0;\n" + "  for (handler in list) value = value * 100 + handler(1);\n" + "  return value;\n"
			+ "}\n";
	}

	/** The program `source` compiled and loaded; `stdlib` lets it use the standard library (`Sys`, threads). */
	static function start(source:String, inlining:Bool = true):{
		compiler:Compiler,
		build:Dynamic,
		live:std.code.LoadedModule,
		mainId:Int
	} {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		// The test calls these as the live host does, by name: nothing in the programs reaches them.
		compiler.setExportedFunctions(["Main.finish", "Main.liveRebuild", "Main.liveRelease", "Main.start"]);
		compiler.options = new CompileOptions({inlining: inlining});
		compiler.update("Main.hx", source);
		var build = compiler.compile("Main");
		var live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().toBytes(),
			build.artifact.hashLink().runtimeIdentity).unwrap();
		return {
			compiler: compiler,
			build: build,
			live: live,
			mainId: live.requireFunctionId("Main.main")
		};
	}

	static function compileEdit(session:{compiler:Compiler, build:Dynamic, live:std.code.LoadedModule, mainId:Int},
			source:String, label:String):Dynamic {
		session.compiler.update("Main.hx", source);
		var changed = session.compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw '$label: required a reload: ${[for (reason in changed.reloadReasons) ValueText.of(reason)].join(", ")}';
		return changed;
	}

	static function patch(session:{compiler:Compiler, build:Dynamic, live:std.code.LoadedModule, mainId:Int},
			source:String, label:String):Void {
		var changed = compileEdit(session, source, label);
		switch session.live.apply(new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions)) {
			case Ok(_):
			case Err(error): throw '$label: the runtime refused the patch: ${error.describe()}';
		}
		session.build = changed;
	}

	/** The edit compiles to a patch, which the runtime refuses because stored closures reach what it drops; its message. */
	static function refused(session:{compiler:Compiler, build:Dynamic, live:std.code.LoadedModule, mainId:Int},
			source:String, label:String):String {
		var changed = compileEdit(session, source, label);
		return closuresHeld(session.live.apply(new Patch(session.build.revision, changed.revision,
			Needed.present(BackendArtifacts.hashLink(changed.artifact).patchBytes, "patch bytes"),
			changed.changedFunctions)),
			'$label: a stored closure reaches what it drops');
	}

	/** The message of a patch refused because stored closures reach what it drops; throws for any other outcome. */
	static function closuresHeld(result:Result<Void, CodeError>, holder:String):String
		return switch result {
			case Err(ClosuresHeld(message)): message;
			case Ok(_): throw 'the patch applied though $holder';
			case Err(error): throw 'the patch was refused for another reason: ${error.describe()}';
		}

	static function mention(text:String, part:String, label:String):Void
		if (!text.contains(part))
			throw '$label does not say "$part": $text';

	static function expect(actual:Int, expected:Int, label:String):Void
		if (actual != expected)
			throw '$label: the program returned $actual instead of $expected';
}
