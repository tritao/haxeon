package compiler.compilation;

import compiler.CompilerBase;
import compiler.compilation.CompilationTransaction.DemandBodiesNeeded;
import compiler.compilation.CompilationTransaction.StaticInitializersNeeded;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Source.SourceFile;
import compiler.ir.Ir;
import compiler.ir.analysis.IrNoGcAudit;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleUnits.UnitVersion;
import compiler.semantic.LambdaName;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import std.time.Clock;

/** What a program lowered whole told. */
private typedef NoGcWhole = {
	final errors:Array<Diagnostic>;

	/** The enums with payloads it keeps unboxed, and those it keeps in objects; null when it failed before it told. */
	final unboxed:Null<Map<String, Bool>>;

	final boxed:Null<Map<String, Bool>>;
}

/**
 * The code around a program's islands, and what was found of it, by lowering the program or by a proof (`NoGcEnums`): it stays true
 * while only the islands' bodies change, as they call islands alone.
 */
@:access(compiler.Compiler)
private class NoGcSurroundings {
	/** The islands an error was found in, by name: the program reaches them. */
	public final reached:Map<String, Bool> = [];

	/** The enums with payloads the program keeps unboxed, or null while it was not lowered without an error. */
	public var unboxed:Null<Map<String, Bool>> = null;

	/** Whether an enum with payloads was proven unboxed: of one that was not, nothing is known. */
	public final proven:Map<String, Bool>;

	final program:String;
	final classes:Array<TypedClass>;
	final enums:Array<TypedEnum>;
	final interfaces:Array<TypedInterface>;
	/** The standard library's modules, whose code is the same while their text is: it names nothing of a project's. */
	final library:Map<String, SourceFile> = [];

	/** The other modules' units. */
	final versions:Map<String, UnitVersion> = [];

	/** The functions beside the islands in each of those modules that declares some. */
	final beside:Map<String, Map<String, TypedFunction>> = [];

	/** The islands in classes, whose signatures their classes' layouts tell. */
	final methods:Map<String, TypedFunction> = [];

	public function new(host:CompilerBase, moduleNames:Array<String>, program:String, proven:Map<String, Bool>) {
		this.program = program;
		this.proven = proven;
		var typed = host.state.lastTypedProgram;
		classes = typed == null ? [] : typed.classes;
		enums = typed == null ? [] : typed.enums;
		interfaces = typed == null ? [] : typed.interfaces;
		for (name in moduleNames) {
			var state = host.modules.get(name);
			if (state == null)
				continue;
			if (state.source.isStandardLibrarySource) {
				library.set(name, state.source);
				continue;
			}
			versions.set(name, state.units.versionStamp());
			var others:Map<String, TypedFunction> = [], has = false;
			for (unit => entry in state.units.all) {
				var fn = entry.typed;
				if (fn != null)
					if (fn.isNoGc == true) {
						has = true;
						if (fn.owner != null)
							methods.set(unit, fn);
					} else
						others.set(unit, fn);
			}
			if (has)
				beside.set(name, others);
		}
	}

	/** Whether the program of `moduleNames` is this one but for its islands' bodies. */
	public function holds(host:CompilerBase, moduleNames:Array<String>, program:String):Bool {
		if (this.program != program || !sameDeclarations(host.state.lastTypedProgram)
			|| moduleNames.length != Maps.size(versions) + Maps.size(library))
			return false;
		for (name in moduleNames) {
			var state = host.modules.get(name), version = versions.get(name);
			if (state != null && library.get(name) == state.source)
				continue;
			if (state == null || version == null)
				return false;
			if (state.units.versionStamp() == version)
				continue;
			var others = beside.get(name), left = 0;
			if (others == null)
				return false;
			for (unit => entry in state.units.all) {
				var fn = entry.typed;
				if (fn == null)
					continue;
				if (fn.isNoGc == true) {
					var before = fn.owner == null ? fn : methods.get(unit);
					if (before == null || !sameSignature(before, fn))
						return false;
					continue;
				}
				var before = others.get(unit);
				if (before == null || !sameFunction(before, fn))
					return false;
				left++;
			}
			if (left != Maps.size(others))
				return false;
		}
		return true;
	}

	function sameDeclarations(now:Null<TypedProgram>):Bool
		return now != null && same(classes, now.classes, sameClass) && same(enums, now.enums, sameEnum)
			&& same(interfaces, now.interfaces, (_, _) -> false);

	/** Whether two functions are typed alike at the same place: an edit of a file makes the others in it again. */
	static function sameFunction(left:TypedFunction, right:TypedFunction):Bool {
		return left == right || (sameSignature(left, right) && sameBody(left.body, right.body));
	}

	static function sameSignature(left:TypedFunction, right:TypedFunction):Bool {
		if (left == right)
			return true;
		if (left.arguments.length != right.arguments.length || !TypeRelations.equals(left.result, right.result))
			return false;
		for (index in 0...left.arguments.length)
			if (!TypeRelations.equals(left.arguments[index].type, right.arguments[index].type))
				return false;
		return true;
	}

	static function sameBody(left:Null<TypedBody>, right:Null<TypedBody>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null || left.cold != right.cold || left.exprCount != right.exprCount
			|| left.stmtBase != right.stmtBase
			|| left.poolBase != right.poolBase || left.rootStart != right.rootStart || left.rootCount != right.rootCount
			|| left.bytes.length != right.bytes.length || left.ints.length != right.ints.length)
			return false;
		for (index in 0...left.bytes.length)
			if (left.bytes[index] != right.bytes[index])
				return false;
		for (index in 0...left.ints.length)
			if (left.ints[index] != right.ints[index])
				return false;
		return same(left.strings, right.strings, (_, _) -> false) && same(left.floats, right.floats, (_, _) -> false)
			&& same(left.types, right.types, TypeRelations.equals)
			&& same(left.locals, right.locals, (one, another) -> one.text == another.text);
	}

	/** Whether two classes, one of a module that was edited, are declared alike; their methods are compared as functions. */
	static function sameClass(left:TypedClass, right:TypedClass):Bool
		return left.name == right.name && left.base == right.base && left.isValue == right.isValue
			&& left.isFlat == right.isFlat && left.isNullSafe == right.isNullSafe
			&& left.specializationOrigin == right.specializationOrigin
			&& same(left.interfaces, right.interfaces, (_, _) -> false)
			&& same(left.fields, right.fields, (field, other) -> field.name == other.name
			&& TypeRelations.equals(field.type, other.type) && field.isStatic == other.isStatic
			&& field.isInline == other.isInline && sameBody(field.initializer, other.initializer)
			&& field.isDynamicMethod == other.isDynamicMethod && field.nullSafetyOff == other.nullSafetyOff)
			&& same(left.methods, right.methods, (method, other) -> method.name == other.name
			&& method.dispatchEntry == other.dispatchEntry && method.isStatic == other.isStatic);

	static function sameEnum(left:TypedEnum, right:TypedEnum):Bool
		return left.name == right.name && left.isRecursive == right.isRecursive && left.equatable == right.equatable
			&& same(left.cases, right.cases, (one, other) -> one.name == other.name
			&& same(one.params, other.params, TypeRelations.equals));

	/** Whether the items of two lists are the same, or `alike`. */
	static function same<T>(left:Array<T>, right:Array<T>, alike:(T, T) -> Bool):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index] && !alike(left[index], right[index]))
				return false;
		return true;
	}
}

/**
 * The audit of `@:noGc` functions (`compiler.ir.analysis.IrNoGcAudit`) for a compiler that only analyses: `haxeon check` and an
 * editor report the `E1038` errors a build finds in the optimized code (docs/design/NO_GC_ISLANDS.md, section 4).
 *
 * It runs in the session that analysed, on the bodies it typed: on the islands alone where they tell (`NoGcScope`), else on the whole
 * program, lowered on a copy of the session's state that is dropped after (`wholeProgram`). The session keeps no code of either.
 */
@:access(compiler.Compiler)
class NoGcCheck {
	/** The module that stands for the entry of a program that has none, its islands compiled as if called from outside. */
	static inline final ENTRY = "haxeon_no_gc_entry";

	static inline final MARK = "@:noGc";

	final host:CompilerBase;

	/** The sources searched for the mark, by module, and whether each has it. */
	final searched:Map<String, {source:SourceFile, marked:Bool}> = [];

	/** The last audit's inputs and errors, for an analysis of the same program. */
	var audited:Null<{revision:Int, program:String, errors:Array<Diagnostic>}> = null;

	/** What the last program lowered whole told of the code around its islands, which holds for a program with the same code there. */
	var around:Null<NoGcSurroundings> = null;

	/** How many of the audited programs were lowered whole (`wholeProgram`). */
	public var wholePrograms(default, null) = 0;

	/** Why the last program lowered whole was, or null when its islands told alone. */
	public var wholeFor(default, null):Null<String> = null;

	/** How many programs were audited: none while no program declared an island. */
	public var audits(default, null) = 0;

	public function new(host:CompilerBase)
		this.host = host;

	/**
	 * The audit's errors in the program of `entry` and `roots`, which `host` analysed without errors as `moduleNames`; none when it
	 * declares no island or its build has no audit (a live one, or one that does not inline).
	 */
	public function errors(entry:String, roots:Array<String>, moduleNames:Array<String>,
			?token:CancellationToken):Array<Diagnostic> {
		if (!host.options.inlining || host.livePatching || !declared(moduleNames)) {
			audited = null;
			around = null;
			return [];
		}
		var standalone = entry == ModuleReachability.NO_ENTRY || !hasMain(entry),
			main = standalone ? ENTRY : entry,
			rooted = host.rootModules.copy();
		if (standalone) {
			var described = entry == ModuleReachability.NO_ENTRY ? roots : [entry].concat(roots);
			for (name in described)
				if (rooted.indexOf(name) < 0)
					rooted.push(name);
		}
		var exports = standalone && !host.isWasmTarget() ? islands(moduleNames) : host.exportedFunctions.copy();
		exports.sort(Reflect.compare);
		var program = main + "\n" + rooted.join(",") + "\n" + exports.join(","),
			revision = host.state.queries.inputRevision,
			last = audited;
		if (last != null && last.revision == revision && last.program == program)
			return last.errors;
		audits++;
		var found = judged(main, rooted, exports, moduleNames, program, token);
		audited = {revision: revision, program: program, errors: found};
		return found;
	}

	/**
	 * The islands' errors, from the islands alone (`NoGcScope`) where they tell: that none allocates does, and that one does when
	 * the program is known to reach it. Else, and with `--check-reuse` always, from the whole program.
	 */
	function judged(main:String, rooted:Array<String>, exports:Array<String>, moduleNames:Array<String>,
			program:String, token:Null<CancellationToken>):Array<Diagnostic> {
		var before = around,
			held = before != null && before.holds(host, moduleNames, program) ? before : null,
			told = held?.unboxed,
			proven = held?.proven ?? new Map<String, Bool>(),
			proof = proofOf(main, exports, moduleNames, token);
		// Whether the program unboxes an enum, where a whole program told or it is proven; null where it is not known.
		function unboxes(name:String):Null<Bool> {
			var whole = told;
			if (whole != null)
				return whole.exists(name);
			var known = proven.get(name);
			if (known == null) {
				var active = proof;
				known = active != null && active.unboxes(name);
				proven.set(name, known);
			}
			return known ? true : null;
		}
		wholeFor = null;
		var alone:Null<Array<Diagnostic>> = switch NoGcScope.judge(host, moduleNames, startOf(main), exports, unboxes,
			token) {
				case Clean: [];
				case Fails(errors, true):
					var island = IrNoGcAudit.islandOf(errors[0]);
					exports.contains(island) || isRoot(island, moduleNames)
						|| (held != null && held.reached.exists(island))
						? errors : {wholeFor = '"$island" may not be reached';
					null;
					};
				case Fails(errors, false):
					wholeFor = 'an island that fails may not in its program: ${errors[0].format()}';
					null;
				case Depends(what):
					wholeFor = proof?.reason == null ? what : '$what: ${proof?.reason}';
					null;
			};
		var needsWhole = alone == null || host.options.checkReuse, known = held;
		if (known == null && (needsWhole || !Maps.isEmpty(proven)))
			around = known = new NoGcSurroundings(host, moduleNames, program, proven);
		if (alone != null && !needsWhole)
			return alone;
		wholePrograms++;
		var whole = wholeProgram(main, rooted, exports, token), boxed = whole.boxed;
		if (alone != null && [for (error in alone) error.format()].join("\n") != [
			for (error in whole.errors)
				error.format()
		].join("\n"))
			throw new InternalError("--check-reuse: the @:noGc functions judged alone and in their program differ");
		if (boxed != null)
			for (name => isProven in proven)
				if (isProven && boxed.exists(name))
					throw new InternalError('--check-reuse: "$name" was proven unboxed, and its program boxes it');
		if (known != null) {
			if (whole.unboxed != null)
				known.unboxed = whole.unboxed;
			for (error in whole.errors)
				known.reached.set(IrNoGcAudit.islandOf(error), true);
		}
		return whole.errors;
	}

	/** What proves enums unboxed in the program from `main`, or null while the session keeps no typed program. */
	function proofOf(main:String, exports:Array<String>, moduleNames:Array<String>,
			token:Null<CancellationToken>):Null<NoGcEnums> {
		var typed = host.state.lastTypedProgram, facts = host.state.lastProgramFacts;
		return typed == null || facts == null
			? null : new NoGcEnums(host, typed, facts, moduleNames,
			startOf(main), exports, token);
	}

	/** The function the program from `main` starts at, or null for one that has none. */
	function startOf(main:String):Null<String>
		return main == ENTRY ? null : host.state.executableEntryPoint(main);

	/** Whether every build has the island `name`, called or not: it is declared `@:keep` or `@:expose`. */
	function isRoot(name:String, moduleNames:Array<String>):Bool {
		for (module in moduleNames) {
			var state = host.modules.get(module), fn = state == null ? null : state.units.typed(name);
			if (fn != null)
				return fn.isKept == true || fn.isExposed == true;
		}
		return false;
	}

	/**
	 * The errors of the program from `main`, lowered and optimized whole as its build does it, on a copy of the host's state
	 * (`SessionState.copyForCandidate`): the bodies the analysis typed are lowered as they are, and what the lowering made is
	 * dropped with the copy, with what it wrote to the session's database.
	 */
	function wholeProgram(main:String, rooted:Array<String>, exports:Array<String>,
			token:Null<CancellationToken>):NoGcWhole {
		var forced:Null<Map<String, Bool>> = null,
			dropped = host.analysisOnly ? closureMakers() : [],
			lowered:Null<IrProgram> = null,
			typesStaticInitializers = false;
		while (true) {
			var candidate = main == ENTRY ? host.candidateWithSource(ENTRY + ".hx", "function main():Void {}", ENTRY)
				: host.state.copyForCandidate();
			// With the functions dropped, those that field initializers hold are typed again with their declarations.
			if (host.analysisOnly)
				candidate.typedDeclarations = null;
			for (unit in dropped) {
				var units = candidate.writableState(unit.module, host.state.modules).units;
				if (units.hasTyped(unit.name)) {
					units.removeFunction(unit.name);
					units.setIrPending(unit.name, true);
				}
			}
			var errors:Null<Array<Diagnostic>> = null;
			try {
				var context = new CompilationContext(host, candidate, false, false, true, false, null, false, false,
					false,
					host.options.withoutReuseChecks());
				context.exportsInstead = exports;
				context.keepsTypedBodies = true;
				context.forceDemandUnits = forced;
				context.typesStaticInitializers = typesStaticInitializers;
				context.rootModules.truncate(0);
				for (name in rooted)
					context.rootModules.push(name);
				lowered = lower(context, main, token);
				errors = [];
			} catch (needed:DemandBodiesNeeded) {
				// A query store restored these without the bodies the lowering reads: they are typed again.
				var known = forced ?? new Map<String, Bool>(), fresh = false;
				for (unit in needed.missing)
					if (!known.exists(unit.name)) {
						known.set(unit.name, true);
						dropped.push(unit);
						fresh = true;
					}
				forced = known;
				if (!fresh)
					throw new InternalError("The @:noGc audit asks again for bodies it was given");
			} catch (needed:StaticInitializersNeeded) {
				if (typesStaticInitializers)
					throw new InternalError(needed.message);
				typesStaticInitializers = true;
			} catch (error:CompileError) {
				// What else keeps this program from building is the build's to say.
				errors = [for (diagnostic in error.diagnostics) if (diagnostic.code == DiagnosticCode.NO_GC_ALLOCATION)
					diagnostic];
			} catch (error:Exception) {
				host.state.undoUntaken();
				throw error;
			}
			host.state.undoUntaken();
			if (errors != null)
				return wholeOf(errors, lowered);
		}
	}

	/** What the program `lowered` tells of its enums with `errors`; null for one that failed. */
	static function wholeOf(errors:Array<Diagnostic>, lowered:Null<IrProgram>):NoGcWhole {
		if (lowered == null)
			return {errors: errors, unboxed: null, boxed: null};
		var unboxed:Map<String, Bool> = [];
		for (object in lowered.objects) {
			var held = object.inlineEnum;
			if (held != null)
				unboxed.set(held, true);
		}
		return {
			errors: errors, unboxed: unboxed,
			boxed: [
				for (declaration in lowered.enums)
					if (declaration.inlineStorage == null && !unboxed.exists(declaration.name))
					declaration.name => true
			]
		};
	}

	/** Lowers and optimizes the program, which fails where the audit does: HashLink's is a pass, Wasm's is its backend's. */
	static function lower(context:CompilationContext, main:String, token:Null<CancellationToken>):IrProgram {
		var frontend = FrontendCompilation.run(context, main, token, context.state.modules.copy(),
			Clock.unixTime() * 1000.0,
			true, false),
			ir = frontend.ir;
		if (ir == null)
			throw new InternalError("The @:noGc audit's program was not lowered");
		if (context.isWasmTarget())
			context.state.backend.assemble(context, ir, frontend.regenerated, token);
		return ir;
	}

	/**
	 * The functions that hold closures or captured locals, whose objects a session that only analyses did not make
	 * (`Compiler.analysisOnly`): lowering its program types them again, on the copy it lowers.
	 */
	function closureMakers():Array<{module:String, name:String}> {
		var found:Array<{module:String, name:String}> = [], taken:Map<String, Bool> = [];
		for (module => state in host.modules)
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null || (Maps.isEmpty(fn.cells) && !LambdaName.is(name)))
					continue;
				var next:Null<String> = name;
				while (next != null && !taken.exists(next)) {
					taken.set(next, true);
					found.push({module: module, name: next});
					var origin = state.units.typed(next)?.origin;
					next = origin != null && state.units.hasTyped(origin) ? origin : null;
				}
			}
		return found;
	}

	/** Whether a module of `moduleNames` outside the standard library declares a `@:noGc` function: the standard library's islands are its tests'. */
	public function declared(moduleNames:Array<String>):Bool {
		var found = false;
		for (name in moduleNames) {
			var state = host.modules.get(name);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			var known = searched.get(name);
			if (known == null || known.source != state.source) {
				var marked = false;
				if (state.source.text.contains(MARK)) {
					for (unitName in state.units.typedNames()) {
						var typed = state.units.typed(unitName);
						if (typed != null && typed.isNoGc == true) {
							marked = true;
							break;
						}
					}
				}
				known = {source: state.source, marked: marked};
				searched.set(name, known);
			}
			if (known.marked)
				found = true;
		}
		return found;
	}

	/** Whether module `entry` has an entry point a build starts at. */
	function hasMain(entry:String):Bool {
		var name = host.state.executableEntryPoint(entry), semantic = host.state.semanticProgram;
		return name != null && semantic != null && semantic.signatures.exists(name);
	}

	/** The islands of a program no entry calls into, each compiled as it is written: a generic one is, for the types it is used at. */
	function islands(moduleNames:Array<String>):Array<String> {
		var names:Array<String> = [];
		for (module in moduleNames) {
			var state = host.modules.get(module);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			for (name in state.units.typedNames()) {
				var typed = state.units.typed(name);
				if (typed != null && typed.isNoGc == true && typed.typeArguments == null)
					names.push(name);
			}
		}
		return names;
	}
}
