package compiler.compilation;

import compiler.core.Diagnostic;
import compiler.core.Maps;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.UnitKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;
import std.collections.ReadonlyArray;

/**
	Keeps the typer's warnings across incremental compiles. A compile types only what changed, so each module remembers its
	warnings by the source function or field initializer that raised them: what was typed again replaces its entry, what was
	reused keeps it, and what was deleted drops it. Every module's diagnostics then hold its errors and all its warnings, the
	parser's (`ModuleState.parseWarnings`) first.
 **/
class TypingWarnings {
	/**
	 * `defaultCopies` and `defaultUnits` are the program's interface default copies and defaults (`SemanticAssemblyResult`): a copy
	 * is written in its interface's file, so its warnings are that module's for as long as the class has the copy.
	 */
	public static function publish(context:CompilationContext, names:Array<String>,
			typed:TypedProgram,
			rollbackModules:Map<String, ModuleState>, defaultCopies:Map<String, String>,
			defaultUnits:Map<String, String>):Void {
		var anyStored = false;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && (!Maps.isEmpty(state.typingWarnings) || state.diagnostics.length > 0
				|| state.parseWarnings.length > 0 || state.generationWarnings.length > 0)) {
				anyStored = true;
				break;
			}
		}
		var anyFunctionWarnings = false;
		for (fn in typed.functions)
			if (fn.warnings != null && fn.warnings.length > 0) {
				anyFunctionWarnings = true;
				break;
			}
		var prevDecl = context.state.typedDeclarations,
			prevClasses = prevDecl == null ? null : prevDecl.classes,
			sameClassLen = prevClasses != null && prevClasses.length == typed.classes.length;
		var anyFieldWarnings = false;
		for (index in 0...typed.classes.length) {
			var classDecl = typed.classes[index];
			if (!anyStored && sameClassLen && prevClasses != null && prevClasses[index] == classDecl)
				continue;
			for (field in classDecl.fields)
				if (field.initializer != null && field.warnings != null && field.warnings.length > 0) {
					anyFieldWarnings = true;
					break;
				}
			if (anyFieldWarnings)
				break;
		}
		if (!anyStored && !anyFunctionWarnings && !anyFieldWarnings)
			return;
		var moduleByPath:Null<Map<String, String>> = null,
			pathLookups = 0,
			lastPath:Null<String> = null,
			lastModule:Null<String> = null;
		function moduleForPath(path:String):Null<String> {
			if (path == lastPath)
				return lastModule;
			var map = moduleByPath;
			if (map != null) {
				var found = map.get(path);
				lastPath = path;
				lastModule = found;
				return found;
			}
			pathLookups++;
			if (pathLookups > 8) {
				var built:Map<String, String> = [];
				for (name in names) {
					var state = context.state.modules.get(name);
					if (state != null)
						built.set(state.source.path, name);
				}
				moduleByPath = built;
				var found = built.get(path);
				lastPath = path;
				lastModule = found;
				return found;
			}
			for (name in names) {
				var state = context.state.modules.get(name);
				if (state != null && state.source.path == path) {
					lastPath = path;
					lastModule = name;
					return name;
				}
			}
			lastPath = path;
			lastModule = null;
			return null;
		}
		// What this compile typed, by source owner: a lambda or specialization adds to the function it was written in or made from.
		var typedNow:Map<String, Map<String, Array<Diagnostic>>> = [];
		function record(module:Null<String>, key:String, warnings:Null<Array<Diagnostic>>):Void {
			if (module == null)
				return;
			// Typed to no warnings, a function matters only when its module keeps some for it, which this then clears: most of
			// what a build types (every build types the generated helpers) has none, and costs no entry.
			if (warnings == null || warnings.length == 0) {
				var state = context.state.modules.get(module);
				if (state == null || !state.typingWarnings.exists(key))
					return;
			}
			var byKey = typedNow.get(module);
			if (byKey == null)
				typedNow.set(module, byKey = []);
			var entry = byKey.get(key);
			if (entry == null)
				byKey.set(key, entry = []);
			if (warnings != null)
				for (warning in warnings)
					entry.push(warning);
		}
		for (fn in typed.functions) {
			var module = moduleForPath(fn.span.file.path);
			if (module == null)
				continue;
			if (fn.warnings == null || fn.warnings.length == 0) {
				var state = context.state.modules.get(module);
				if (state == null || Maps.isEmpty(state.typingWarnings))
					continue;
			}
			record(module, ownerKey(fn), fn.warnings);
		}
		for (classDecl in typed.classes)
			for (field in classDecl.fields)
				if (field.initializer != null) {
					var module = moduleForPath(field.span.file.path);
					if (module == null)
						continue;
					if (field.warnings == null || field.warnings.length == 0) {
						var state = context.state.modules.get(module);
						if (state == null || Maps.isEmpty(state.typingWarnings))
							continue;
					}
					record(module, UnitKind.initializer(classDecl.name, field.name), field.warnings);
				}
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var stored = state.typingWarnings,
				byKey = typedNow.get(name);
			if (byKey == null && Maps.isEmpty(stored)) {
				if (state.diagnostics.length == 0 && state.parseWarnings.length == 0
					&& state.generationWarnings.length == 0)
					continue;
				if (listsWarnings(state.diagnostics, state.parseWarnings, [], state.generationWarnings))
					continue;
			}
			var next:Map<String, Array<Diagnostic>> = [],
				declared:Null<Map<String, Bool>> = null,
				pruned = false;
			for (key => warnings in stored) {
				if (state.ast == null && state.lastGoodRevision == state.revision) {
					next.set(key, warnings);
					continue;
				}
				if (declared == null)
					declared = declarations(state);
				var copied = defaultCopies.get(key);
				if (declared.exists(declarationOf(key)) || (copied != null && defaultUnits.get(copied) == name)
					|| heldHelper(state, key))
					next.set(key, warnings);
				else
					pruned = true;
			}
			if (byKey != null)
				for (key => warnings in byKey)
					if (warnings.length == 0)
						next.remove(key);
					else
						next.set(key, warnings);
			// Typed again to the warnings it had (every build types the generated helpers and the initializers of the classes
			// it refreshes), the stored ones stand for them.
			var kept = !pruned && (byKey == null || sameWarningsByKey(stored, next)),
				typing = typingWarnings(kept ? stored : next);
			// Nothing typed again to other warnings or deleted, and the diagnostics already list these: leave the module as it
			// is, so a build copies only the modules whose warnings changed.
			if (kept && listsWarnings(state.diagnostics, state.parseWarnings, typing, state.generationWarnings))
				continue;
			var diagnostics = [for (diagnostic in state.diagnostics) if (!isWarning(diagnostic)) diagnostic]
				.concat(state.parseWarnings);
			for (warning in typing)
				diagnostics.push(warning);
			state = context.state.writableState(name, rollbackModules);
			state.typingWarnings = next;
			state.diagnostics = diagnostics.concat(state.generationWarnings);
		}
	}

	/**
	 * The warnings generating the whole program raised (`warnings`), each into the module that declares where it is: they
	 * replace that module's earlier ones, and a module with none left drops its own.
	 */
	public static function publishGeneration(context:CompilationContext, names:Array<String>,
			warnings:Array<Diagnostic>,
			rollbackModules:Map<String, ModuleState>):Void {
		var byPath:Map<String, Array<Diagnostic>> = [];
		for (warning in warnings) {
			var list = byPath.get(warning.span.file.path);
			if (list == null)
				byPath.set(warning.span.file.path, list = []);
			list.push(warning);
		}
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var found = byPath.get(state.source.path);
			var next:Array<Diagnostic> = found == null ? [] : unique(["" => found]);
			if (equalWarnings(state.generationWarnings, next))
				continue;
			var previous = state.generationWarnings;
			state = context.state.writableState(name, rollbackModules);
			state.diagnostics =
				[for (diagnostic in state.diagnostics) if (previous.indexOf(diagnostic) < 0) diagnostic].concat(next);
			state.generationWarnings = next;
		}
	}

	/**
	 * The source function a typed function belongs to: its own name, or the function it was written in or specialized from. A
	 * shared helper is its own (its origin is its subject, `HelperRequests.subjectOrigin`): an enum's custom method typed from source
	 * warns as itself, whichever code asked for it.
	 */
	static function ownerKey(fn:TypedFunction):String {
		var origin = fn.origin;
		return (origin == null
			|| compiler.types.typing.HelperRequests.originSubject(origin) != null) ? fn.name : origin;
	}

	/** Whether `key` names a shared helper `state` still holds, whose warnings stand while it is kept (`ownerKey`). */
	static function heldHelper(state:ModuleState, key:String):Bool {
		var fn = state.units.typed(key);
		return fn != null && ModuleFunctionEdges.shared(fn);
	}

	/** The declaration a key names: the function itself, or the class of a field initializer. */
	static function declarationOf(key:String):String {
		var owner = UnitKind.initializedClass(key);
		return owner == null ? key : owner;
	}

	/** The canonical names of the functions, methods and classes the module declares now. */
	static function declarations(state:ModuleState):Map<String, Bool> {
		var declared:Map<String, Bool> = [], ast = state.parsedAst();
		function add(local:String):Void
			declared.set(ModuleCanonicalizer.canonicalName(state.name, local), true);
		for (fn in ast.functions)
			add(fn.name);
		for (decl in ast.classes) {
			var className = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			declared.set(className, true);
			for (method in decl.methods)
				add(className + "." + method.name);
		}
		for (decl in ast.abstracts) {
			var abstractName = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			for (method in decl.methods)
				add(abstractName + "." + method.name);
		}
		return declared;
	}

	/** One warning per code and place (a generic body typed for several type arguments warns once), in source order. */
	static function unique(byKey:Map<String, Array<Diagnostic>>):Array<Diagnostic> {
		var seen:Map<String, Bool> = [], result:Array<Diagnostic> = [];
		for (warnings in byKey)
			for (warning in warnings) {
				var identity = '${warning.code}@${warning.span.file.path}:${warning.span.start}:${warning.span.end}';
				if (seen.exists(identity))
					continue;
				seen.set(identity, true);
				result.push(warning);
			}
		result.sort((left, right) -> left.span.start - right.span.start);
		return result;
	}

	/** The same warnings, raised again: the same code and message at the same place. */
	static function equalWarnings(left:Array<Diagnostic>, right:Array<Diagnostic>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var a = left[index], b = right[index];
			if (a.code != b.code || a.message != b.message || a.span.file.path != b.span.file.path
				|| a.span.start != b.span.start || a.span.end != b.span.end)
				return false;
		}
		return true;
	}

	/** The typing warnings `byKey` holds (`unique`), without a new list when there are none: most modules have none. */
	static function typingWarnings(byKey:Map<String, Array<Diagnostic>>):ReadonlyArray<Diagnostic> {
		if (!hasWarnings(byKey))
			return [];
		return unique(byKey);
	}

	static function hasWarnings(byKey:Map<String, Array<Diagnostic>>):Bool {
		for (warnings in byKey)
			if (warnings.length > 0)
				return true;
		return false;
	}

	/** Whether the warnings among `diagnostics` are, in order, `parse`, then `typing`, then `generation`: the same objects. */
	static function listsWarnings(diagnostics:Array<Diagnostic>, parse:Array<Diagnostic>,
			typing:ReadonlyArray<Diagnostic>,
			generation:Array<Diagnostic>):Bool {
		var index = 0, count = parse.length + typing.length + generation.length;
		for (diagnostic in diagnostics)
			if (isWarning(diagnostic)) {
				if (index == count || diagnostic != warningAt(index, parse, typing, generation))
					return false;
				index++;
			}
		return index == count;
	}

	static function warningAt(index:Int, parse:Array<Diagnostic>, typing:ReadonlyArray<Diagnostic>,
			generation:Array<Diagnostic>):Diagnostic {
		if (index < parse.length)
			return parse[index];
		index -= parse.length;
		return index < typing.length ? typing[index] : generation[index - typing.length];
	}

	static function isWarning(diagnostic:Diagnostic):Bool
		return diagnostic.severity.match(Warning);

	/**
	 * Whether `next` holds the warnings `stored` does, key by key (a key without warnings is the same as no key), each raised again
	 * in the same text of its file: the module's diagnostics, made from `stored`, then already list them.
	 */
	static function sameWarningsByKey(stored:Map<String, Array<Diagnostic>>, next:Map<String, Array<Diagnostic>>):Bool {
		for (key => warnings in next)
			if (!sameInSameText(stored.get(key) ?? [], warnings))
				return false;
		for (key => warnings in stored)
			if (warnings.length > 0 && !next.exists(key))
				return false;
		return true;
	}

	static function sameInSameText(left:Array<Diagnostic>, right:Array<Diagnostic>):Bool {
		if (!equalWarnings(left, right))
			return false;
		for (index in 0...left.length) {
			var a = left[index].span.file, b = right[index].span.file;
			if (a != b && a.text != b.text)
				return false;
		}
		return true;
	}
}
