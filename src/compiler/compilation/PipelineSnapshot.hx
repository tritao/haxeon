package compiler.compilation;

import compiler.compilation.BackendSession.BackendAssemblyResult;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.TargetProfile;
import std.bytes.Bytes;
import std.text.TextCursor;

/**
 * Everything the IR pipeline read for one build, outside the passes' own state: the typed functions' IR, the program tables, and the
 * environment (target, defines, the `IrGenerator` and `IrInliner` state the passes read, ...). The pipeline is a function of these.
 */
typedef PipelineInputs = {
	/** The frontend's IR of every typed function, in program order. */
	final functions:Array<IrFunction>;

	/** The static initializer functions generated for this build. */
	final initializers:Array<IrFunction>;

	/** The program tables, in a program of their own: natives, C natives, objects, interfaces, enums, static fields and the entry. */
	final tables:IrProgram;

	/** What the IR generator knows about the whole typed program, which the passes read through it; null when loaded from a store. */
	final facts:Null<ProgramFacts>;

	/** Canonical text of `facts` (`ProgramFacts.inputState`) when loaded from a query store; null for an in-memory snapshot. */
	final ?factsState:Null<String>;

	/** Everything else the passes read, as one comparable text. */
	final environment:String;
}

/**
 * What one plain build produced from its `PipelineInputs`: the final IR and, once assembled, the backend result and the
 * environment it was assembled in. A build whose inputs are equal gets the same final IR and the same module, and runs no
 * pass and no lowering.
 *
 * It is the pipeline's root query, kept by the state the build made rather than as a memo of the session's database: its reads are
 * its inputs, each compared by its parts with the one it was made from (an object the program kept is the same object), so a
 * build that returns to an earlier state after a rejected one finds the earlier state's root. The database's revisions cannot
 * say that, as the inputs the rejected build gave are not taken back.
 */
class PipelineSnapshot {
	public final inputs:PipelineInputs;
	public final ir:IrProgram;

	/** The target profile this snapshot was built for, used to render `inputs.facts` when persisting to a query store. */
	public final profile:Null<TargetProfile>;

	/** The backend's result for `ir`, set once the build has assembled it; null until then. */
	public var backend:Null<BackendAssemblyResult>;

	/** What the backend read besides `ir`. */
	public var backendEnvironment:String = "";

	public function new(inputs:PipelineInputs, ir:IrProgram, ?profile:TargetProfile) {
		this.inputs = inputs;
		this.ir = ir;
		this.profile = profile;
	}

	/** Why `next` cannot reuse a build made from `this.inputs`, or null when it can. */
	public function mismatch(next:PipelineInputs, ?profile:TargetProfile):Null<String>
		return inputsDifference(inputs, next, profile);

	/** What differs between two pipeline inputs, positions included, or null when the pipeline would read the same. */
	public static function inputsDifference(previous:PipelineInputs, next:PipelineInputs,
			?profile:TargetProfile):Null<String> {
		if (previous.environment != next.environment)
			return "environment: " + firstDifference(previous.environment, next.environment);
		var tables = tablesDifference(previous.tables, next.tables);
		if (tables != null)
			return 'program tables: $tables';
		var facts = factsDifference(previous, next, profile);
		if (facts != null)
			return 'generator facts: $facts';
		var function_ = differingFunction(previous.functions, next.functions);
		if (function_ != null)
			return 'function $function_';
		var initializer = differingFunction(previous.initializers, next.initializers);
		return initializer == null ? null : 'initializer $initializer';
	}

	static function factsDifference(previous:PipelineInputs, next:PipelineInputs,
			profile:Null<TargetProfile>):Null<String> {
		if (previous.facts != null && next.facts != null)
			return previous.facts.difference(next.facts);
		var before = factsStateOf(previous, profile), after = factsStateOf(next, profile);
		if (before == null || after == null)
			return "missing profile";
		return before == after ? null : firstDifference(before, after);
	}

	static function factsStateOf(inputs:PipelineInputs, profile:Null<TargetProfile>):Null<String> {
		if (inputs.factsState != null)
			return inputs.factsState;
		if (inputs.facts != null && profile != null)
			return inputs.facts.inputState(profile);
		return null;
	}

	/**
	 * `--check-reuse` of the comparison by parts: inputs it found equal must have the same canonical encoding of their tables and the
	 * same text of their facts, which read every part. Throws otherwise.
	 */
	public static function checkEqualInputs(previous:PipelineInputs, next:PipelineInputs, profile:TargetProfile):Void {
		if (CanonicalIrCodec.encodeTables(previous.tables).compare(CanonicalIrCodec.encodeTables(next.tables)) != 0)
			throw new InternalError("--check-reuse: program tables compared equal by their parts encode otherwise");
		var before = factsStateOf(previous, profile), after = factsStateOf(next, profile);
		if (before == null || after == null || before != after)
			throw new InternalError("--check-reuse: generator facts compared equal by their parts render otherwise ("
				+ firstDifference(before ?? "", after ?? "") + ")");
	}

	/** The first table entry that differs between two programs' tables, by its kind and name, or null when they read the same. */
	static function tablesDifference(previous:IrProgram, next:IrProgram):Null<String> {
		if (previous.entryPoint != next.entryPoint)
			return "entry";
		return entriesDifference("native", previous.natives, next.natives, IrDeclarationEquality.sameNative,
			native -> native.name)
			?? entriesDifference("C native", previous.cNatives, next.cNatives, IrDeclarationEquality.sameCNative,
			native -> native.name)
			?? entriesDifference("object", previous.objects, next.objects, IrDeclarationEquality.sameObject,
			object -> object.name)
			?? entriesDifference("interface", previous.interfaces, next.interfaces, IrDeclarationEquality.sameInterface,
			interfaceDecl -> interfaceDecl.name)
			?? entriesDifference("enum", previous.enums, next.enums, IrDeclarationEquality.sameEnum,
			enumDecl -> enumDecl.name)
			?? entriesDifference("static field", previous.staticFields, next.staticFields,
			IrDeclarationEquality.sameStaticField, field -> field.name);
	}

	/** The first entry of `next` that differs from `previous`'s at its place, as `label` and its name, or null when none does. */
	static function entriesDifference<T>(label:String, previous:Array<T>, next:Array<T>, same:(T, T) -> Bool,
			name:(T) -> String):Null<String> {
		if (previous.length != next.length) {
			// The first few on each side: one name seldom tells which owner lost or gained them.
			var nextNames:Map<String, Bool> = [for (item in next) name(item) => true],
				prevNames:Map<String, Bool> = [for (item in previous) name(item) => true];
			var missing = [for (item in previous) if (!nextNames.exists(name(item))) name(item)],
				extra = [for (item in next) if (!prevNames.exists(name(item))) name(item)];
			return '$label count ${previous.length} -> ${next.length}'
				+ (missing.length > 0 ? ' (missing ${missing.length}: ${missing.slice(0, 8).join(", ")})' : "")
				+ (extra.length > 0 ? ' (extra ${extra.length}: ${extra.slice(0, 8).join(", ")})' : "");
		}
		for (index in 0...next.length)
			if (!same(previous[index], next[index]))
				return '$label ${name(next[index])}';
		return null;
	}

	/** What differs between two final programs, or null when they are equal: the first function that differs, or the tables. */
	public static function irDifference(previous:IrProgram, next:IrProgram):Null<String> {
		var byName:Map<String, IrFunction> = [for (fn in previous.functions) fn.name => fn];
		if (previous.functions.length != next.functions.length) {
			var nextNames = [for (fn in next.functions) fn.name => true],
				gone = [for (fn in previous.functions) if (!nextNames.exists(fn.name)) fn.name],
				added = [for (fn in next.functions) if (!byName.exists(fn.name)) fn.name];
			return "function count " + previous.functions.length + " -> " + next.functions.length
				+ (added.length > 0 ? ", added " + added.join(", ") : "")
				+ (gone.length > 0 ? ", gone " + gone.join(", ") : "");
		}
		for (fn in next.functions) {
			var old = byName.get(fn.name);
			if (old == null)
				return 'function ${fn.name} is new';
			if (!IrFunctionStateEquality.same(old, fn))
				return 'function ${fn.name} differs';
		}
		return tablesOf(previous).compare(tablesOf(next)) == 0 ? null : "program tables differ";
	}

	static function tablesOf(program:IrProgram):Bytes {
		var tables = new IrProgram(program.entryPoint);
		tables.natives = program.natives;
		tables.cNatives = program.cNatives;
		tables.objects = program.objects;
		tables.interfaces = program.interfaces;
		tables.enums = program.enums;
		tables.staticFields = program.staticFields;
		return CanonicalIrCodec.encodeTables(tables);
	}

	/** The label of the first line of two environment texts that differ. */
	/** For two lists separated by ";" (names of types can hold commas), the first entry only one has (" +name" when added, " -name"
		when removed), " order" when they hold the same entries, and nothing when either is not a list. */
	static function listDifference(previous:String, next:String):String {
		if (!previous.contains(";") && !next.contains(";"))
			return "";
		var before:Map<String, Bool> = [for (entry in previous.split(";")) entry => true],
			after:Map<String, Bool> = [for (entry in next.split(";")) entry => true];
		for (entry in next.split(";"))
			if (!before.exists(entry))
				return ' +$entry';
		for (entry in previous.split(";"))
			if (!after.exists(entry))
				return ' -$entry';
		return " order";
	}

	/** `text` without its first `count` code points. */
	static function dropCodePoints(text:String, count:Int):String {
		var cursor = new TextCursor(text);
		for (_ in 0...count)
			cursor.advance();
		return text.slice(cursor.index());
	}

	static function firstDifference(previous:String, next:String):String {
		var left = previous.split("\n"), right = next.split("\n");
		for (index in 0...Math.trunc(Math.max(left.length, right.length))) {
			var a = index < left.length ? left[index] : "",
				b = index < right.length ? right[index] : "";
			if (a != b) {
				var label = a.isEmpty() ? b : a;
				var end = label.find(":");
				var brace = label.find("{");
				if (end == null || (brace != null && brace.isBefore(end)))
					end = brace;
				if (end == null) {
					var cursor = new TextCursor(label);
					for (_ in 0...40)
						cursor.advance();
					return cursor.sliceFrom(label.startIndex());
				}
				var head = label.slice(label.startIndex(), end), past = head.codePointCount() + 1;
				return head + listDifference(dropCodePoints(a, past), dropCodePoints(b, past));
			}
		}
		return "length";
	}

	/** How many of `functions` have each name, by its number (`IrSymbol.functionKey`). */
	static function listings(functions:Array<IrFunction>):Map<Int, Int> {
		var listed:Map<Int, Int> = [];
		for (fn in functions) {
			var key = fn.symbol.functionKey();
			listed.set(key, (listed.get(key) ?? 0) + 1);
		}
		return listed;
	}

	/** The names of the first few of `functions` whose name's number `matches`. */
	static function firstNames(functions:Array<IrFunction>, matches:(Int) -> Bool):String {
		var names:Array<String> = [];
		for (fn in functions) {
			if (names.length == 3)
				break;
			if (matches(fn.symbol.functionKey()) && names.indexOf(fn.name) < 0)
				names.push(fn.name);
		}
		return names.join(", ");
	}

	static function differingFunction(previous:Array<IrFunction>, next:Array<IrFunction>):Null<String> {
		if (previous.length != next.length) {
			var before = listings(previous), after = listings(next);
			return "count " + previous.length + " -> " + next.length + " (removed: "
				+ firstNames(previous, key -> !after.exists(key)) + "; added: "
				+ firstNames(next, key -> !before.exists(key)) + "; listed twice: "
				+ firstNames(previous.concat(next),
				key -> (before.get(key) ?? 0) > 1 || (after.get(key) ?? 0) > 1) + ")";
		}
		for (index in 0...previous.length)
			if (!IrFunctionStateEquality.same(previous[index], next[index]))
				return next[index].name;
		return null;
	}
}
