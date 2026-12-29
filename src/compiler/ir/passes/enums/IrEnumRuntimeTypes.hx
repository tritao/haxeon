package compiler.ir.passes.enums;

import compiler.core.Maps;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.reuse.IrStageMemos.IrContributionSummary;

import compiler.ir.Ir;

/**
 * Which enums need a boxed descriptor at run time.
 *
 * HashLink's runtime reads values by their descriptors: it prints the arguments of an enum, reads a field by name and calls a
 * closure with Dynamic arguments, and boxes a tag it finds there as the case the tag's type names. So an enum stored as a tag
 * needs its descriptor wherever a type of the program names the tag (`declarations`). A release build has already made plain
 * integers of the tags that reach no such place (`IrClosedEnumTagAbi`). Wasm reads values through generated functions, whose
 * adapters name the boxed enums they make, so there a tag alone needs none (`physical`).
 */
class IrEnumRuntimeTypes {
	/**
	 * The enums whose boxed descriptors HashLink's runtime needs. `uses`, a summary of `database`, keeps each function's part
	 * (`functionNames`) while the function is the same object; with `checks`, a kept part is read again and compared.
	 */
	public static function declarations(program:IrProgram, ?uses:IrContributionSummary<String>,
			?database:compiler.query.QueryDatabase, checks = false):Array<IrEnum>
		return named(program, descriptor,
			uses != null && database != null
			? uses.collect(database, program.functions, functionNames, name -> name, checks, "enum uses") : null);

	/** The enums of `program` with a payload, and those without one that `visit` finds in a type it names. */
	static function named(program:IrProgram, @:escaping visit:(IrType, String -> Void) -> Void,
			functionUses:Null<Iterable<String>>):Array<IrEnum> {
		var candidates:Map<String, Bool> = [
			for (entry in program.enums)
				if (IrEnumTagStorage.eligible(entry)) entry.name => true
		];
		if (Maps.isEmpty(candidates))
			return program.enums;
		var required:Map<String, Bool> = [];
		function note(name:String):Void
			if (candidates.exists(name))
				required.set(name, true);
		for (object in program.objects)
			for (field in object.fields)
				visit(IrTypeTools.valueType(field.type), note);
		for (field in program.staticFields)
			visit(IrTypeTools.valueType(field.type), note);
		for (entry in program.enums)
			for (constructor in entry.cases)
				for (parameter in constructor.params)
					visit(parameter, note);
		for (entry in program.interfaces)
			for (method in entry.methods) {
				for (argument in method.arguments)
					visit(argument, note);
				visit(method.result, note);
			}
		for (entry in program.natives) {
			for (argument in entry.arguments)
				visit(argument, note);
			visit(entry.result, note);
		}
		for (entry in program.cNatives) {
			for (argument in entry.arguments)
				visit(argument, note);
			visit(entry.result, note);
		}
		if (functionUses != null)
			for (name in functionUses)
				note(name);
		else
			for (names in usesByRange(program.functions, visit))
				for (name in names)
					note(name);
		return [
			for (entry in program.enums)
				if (!candidates.exists(entry.name) || required.exists(entry.name)) entry
		];
	}

	/**
	 * The enums `visit` finds in `functions`, a list per range of them, each name once in its range. A function is read by itself,
	 * so the ranges are read on the IR threads; which enums are named does not depend on the order they are met in.
	 */
	static function usesByRange(functions:Array<IrFunction>,
			@:escaping visit:(IrType, String -> Void) -> Void):Array<Array<String>> {
		var count = functions.length,
			threads = count < compiler.ir.pipeline.IrFunctionStages.PARALLEL_MIN_FUNCTIONS
				? 1 : compiler.ir.pipeline.IrFunctionStages.irThreads(),
			ranges = threads > 1 ? threads * 4 : 1;
		var found:Array<Array<String>> = [for (_ in 0...ranges) []];
		compiler.core.Parallel.forEach(ranges, threads, range -> {
			var names = found[range], seen:Map<String, Bool> = [];
			function note(name:String):Void
				if (!seen.exists(name)) {
					seen.set(name, true);
					names.push(name);
				}
			for (index in Std.int(count * range / ranges)...Std.int(count * (range + 1) / ranges)) {
				var fn = functions[index];
				visitFunction(fn, visit, note);
			}
		});
		return found;
	}

	/** The enums function `fn` may need a boxed descriptor of (`declarations`), which depends on nothing else: each once. */
	public static function functionNames(fn:IrFunction):Array<String> {
		var names:Array<String> = [], seen:Map<String, Bool> = [];
		visitFunction(fn, descriptor, name -> if (!seen.exists(name)) {
			seen.set(name, true);
			names.push(name);
		});
		return names;
	}

	/** Notes the enums `visit` finds in the types of `fn`; a type value describes its tags, whatever `visit` makes of one. */
	static function visitFunction(fn:IrFunction, visit:(IrType, String -> Void) -> Void, note:(String) -> Void):Void {
		switch fn.kind {
			case ClosureAdapter(source, target):
				descriptor(source, note);
				descriptor(target, note);
			case ClosureCast(target), ClosureVarargs(target):
				descriptor(target, note);
			default:
		}
		for (argument in fn.arguments)
			visit(argument.type, note);
		visit(fn.result, note);
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					visit(body.valueType(output), note);
				for (operand in 0...body.operandCount(row))
					visit(body.valueType(body.operand(row, operand)), note);
				if (body.opcode(row) == IrOpcode.TypeValue)
					descriptor(body.typeOperand(row), note);
				row = body.nextRow(row);
			}
		}
	}

	/** Notes each enum a value of `type` carries boxed. */
	static function boxed(type:IrType, note:(String) -> Void):Void
		switch type {
			case Enum(nameSym): var name = nameSym.name();
				note(name);
			case Array(inner), Iterator(inner), Nullable(inner):
				boxed(inner, note);
			case Function(arguments, result):
				for (argument in arguments)
					boxed(argument, note);
				boxed(result, note);
			default:
		}

	/** Notes each enum `type` names, its tags included. */
	static function descriptor(type:IrType, note:(String) -> Void):Void
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				note(name);
			case Array(inner), Iterator(inner), Nullable(inner):
				descriptor(inner, note);
			case Function(arguments, result):
				for (argument in arguments)
					descriptor(argument, note);
				descriptor(result, note);
			default:
				boxed(type, note);
		}

	/** This is a backend-only view, made after logical IR verification; the original keeps tag declarations for invariants. */
	public static function physical(program:IrProgram):IrProgram {
		var declarations = named(program, boxed, null);
		if (declarations.length == program.enums.length)
			return program;
		var result = new IrProgram(program.entryPoint);
		result.enums = declarations;
		result.functions = program.functions;
		result.objects = program.objects;
		result.interfaces = program.interfaces;
		result.staticFields = program.staticFields;
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.keepFacts(program);
		return result;
	}
}
