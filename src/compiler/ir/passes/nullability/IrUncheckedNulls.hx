package compiler.ir.passes.nullability;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch.IrNonNullScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.analysis.IrNonNullFacts.IrNonNullFlowQuery;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * Drops the declared non-nullability (ADR 0041) that unchecked code can break. A body that is not null-checked
 * (`IrBody.UNCHECKED`) may make a null where a type says there is none, and strict code may then pass it on, unchecked, to a
 * parameter, result, field or static that the IR trusts. This follows such values through the whole program, from unchecked
 * bodies into what they reach, and clears the declaration of each place one can arrive, so the null checks there stay. A place
 * no unchecked value reaches keeps its declaration, and a program with no unchecked body is not looked at.
 *
 * It runs on the generated IR, before inlining joins unchecked bodies to checked ones. A value proven non-null where it is used
 * (a check, a `!= null` branch, the boundary check of an unchecked call of a strict function) carries nothing on. Elements of
 * arrays, maps and enums are not followed.
 */
class IrUncheckedNulls extends IrFunctionPass {
	public static inline final STAGE = "unchecked-nulls";

	/** Fact: the bits of `nonNullMask` to clear in the function named by the key. */
	static inline final DEMOTED = 0;

	final objects:Array<IrObject>;
	final staticFields:Array<IrStaticField>;
	final builder:IrBodyBuilder;

	/** The bits to clear, by function name. */
	final demoted:Map<String, Int> = [];

	/** The declarations without the non-nullness unchecked values break, or null when none does. */
	public var updatedObjects:Null<Array<IrObject>> = null;

	public var updatedStaticFields:Null<Array<IrStaticField>> = null;

	public function new(objects:Array<IrObject>, staticFields:Array<IrStaticField>, builder:IrBodyBuilder) {
		this.objects = objects;
		this.staticFields = staticFields;
		this.builder = builder;
	}

	/** Whether any of `functions` is unchecked, so there is anything to follow. */
	public static function applies(functions:Array<IrFunction>):Bool {
		for (fn in functions)
			if (fn.isUnchecked())
				return true;
		return false;
	}

	override public function hasSummary():Bool
		return false;

	/** Nothing per function: a session's run asks every pass, with summaries or without. */
	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var taint = new UncheckedNullTaint(functions, objects, staticFields);
		taint.solve();
		var arguments = 0, returns = 0;
		for (fn in functions) {
			var mask = 0;
			if (fn.hasNonNullReturn() && taint.isTainted(UncheckedNullTaint.returnKey(fn.name))) {
				mask |= IrBody.NON_NULL_RETURN;
				returns++;
			}
			for (index in 0...fn.arguments.length)
				if (fn.hasNonNullArgument(index)
					&& taint.isTainted(UncheckedNullTaint.argumentKey(fn.name, index))) {
					mask |= 1 << (index + 1);
					arguments++;
				}
			if (mask != 0)
				demoted.set(fn.name, mask);
		}
		var fields = demoteFields(taint), globals = demoteStaticFields(taint);
		if (HostEnv.variable("HAXEON_IR_NONNULL_STATS") == "1")
			ErrorStream.write('IR_UNCHECKED_NULLS arguments=$arguments returns=$returns fields=$fields globals=$globals\n');
	}

	function demoteFields(taint:UncheckedNullTaint):Int {
		var count = 0, updated:Null<Array<IrObject>> = null;
		for (index in 0...objects.length) {
			var object = objects[index], fields:Null<Array<IrObjectField>> = null;
			for (position in 0...object.fields.length) {
				var field = object.fields[position];
				if (field.nonNull != true || !taint.isTainted(UncheckedNullTaint.fieldKey(object.name, field.name)))
					continue;
				if (fields == null)
					fields = object.fields.copy();
				var layout = field.nativeLayout;
				fields[position] = {name: field.name, type: field.type, nativeLayout: layout};
				count++;
			}
			if (fields != null) {
				if (updated == null)
					updated = objects.copy();
				updated[index] = IrObjectTools.withFields(object, fields);
			}
		}
		updatedObjects = updated;
		return count;
	}

	function demoteStaticFields(taint:UncheckedNullTaint):Int {
		var count = 0, updated:Null<Array<IrStaticField>> = null;
		for (index in 0...staticFields.length) {
			var field = staticFields[index];
			if (field.nonNull != true || !taint.isTainted(UncheckedNullTaint.staticKey(field.name)))
				continue;
			if (updated == null)
				updated = staticFields.copy();
			updated[index] = {name: field.name, type: field.type};
			count++;
		}
		updatedStaticFields = updated;
		return count;
	}

	override public function fact(kind:Int, key:String):Int
		return demoted.get(key) ?? 0;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var mask = reader.read(DEMOTED, fn.name);
		if (mask == 0)
			return fn;
		var body = fn.encodedBody(),
			copy = IrBodyBuilder.copyAs(body, body.name, body.kind, body.result, body.inlineHint, body.retention,
				builder, body.nonNullMask & ~mask);
		return IrFunction.ofBody(copy.freeze(true, builder), fn);
	}
}

/**
 * The values that may be null against their types, as facts named by a key: a function's argument or result, a field, a static,
 * or an argument or the result of some function a closure holds. The least solution from the unchecked bodies: a function is
 * walked again when a fact it read comes to hold.
 */
private class UncheckedNullTaint {
	static inline final CLOSURE_RETURN = "closure-return";

	final functions:Array<IrFunction>;
	final byName:Map<String, Int> = [];
	final objectsByName:Map<String, IrObject> = [];
	final statics:Map<String, Bool> = [];

	/** By method name, the classes declaring one and the function of each. */
	final methods:Map<String, Array<{owner:String, target:String}>> = [];

	/** By function name, how many leading arguments a closure of it has bound. */
	final closures:Map<String, Int> = [];

	final tainted:Map<String, Bool> = [];
	final readers:Map<String, Map<Int, Bool>> = [];
	final queued:Array<Bool> = [];
	var pending:Array<Int> = [];
	var current = 0;

	final graph = new IrBodyGraph();
	final scratch = new IrNonNullScratch();

	public static inline function argumentKey(name:String, index:Int):String
		return 'a:$name#$index';

	public static inline function returnKey(name:String):String
		return 'r:$name';

	public static inline function fieldKey(owner:String, field:String):String
		return 'f:$owner.$field';

	public static inline function staticKey(name:String):String
		return 'g:$name';

	static inline function closureKey(index:Int):String
		return 'c:$index';

	public function new(functions:Array<IrFunction>, objects:Array<IrObject>, staticFields:Array<IrStaticField>) {
		this.functions = functions;
		for (index in 0...functions.length)
			byName.set(functions[index].name, index);
		for (object in objects) {
			objectsByName.set(object.name, object);
			for (method in object.methods) {
				var list = methods.get(method.name);
				if (list == null)
					methods.set(method.name, list = []);
				list.push({owner: object.name, target: method.functionName.name});
			}
		}
		for (field in staticFields)
			if (field.nonNull == true)
				statics.set(field.name, true);
		for (fn in functions) {
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.StaticClosure:
							closures.set(body.symbol(row).name, 0);
						case IrOpcode.InstanceClosure:
							closures.set(body.symbol(row).name, 1);
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
	}

	public inline function isTainted(key:String):Bool
		return tainted.exists(key);

	public function solve():Void {
		// Unchecked bodies are where a null comes from; the others have nothing to say until one of them reaches them.
		for (index in 0...functions.length) {
			queued.push(true);
			pending.push(index);
		}
		var at = 0;
		while (at < pending.length) {
			current = pending[at++];
			queued[current] = false;
			walk(functions[current]);
		}
		pending = [];
	}

	function read(key:String):Bool {
		var list = readers.get(key);
		if (list == null)
			readers.set(key, list = []);
		list.set(current, true);
		return tainted.exists(key);
	}

	function mark(key:String):Void {
		if (tainted.exists(key))
			return;
		tainted.set(key, true);
		var list = readers.get(key);
		if (list == null)
			return;
		for (index in list.keys())
			if (!queued[index]) {
				queued[index] = true;
				pending.push(index);
			}
	}

	function walk(fn:IrFunction):Void {
		var body = fn.encodedBody(),
			unchecked = fn.isUnchecked(),
			values = [for (_ in 0...body.valueLimit()) false],
			any = false;
		var bound = closures.get(fn.name),
			receiver = IrNonNullFacts.receiverClass(body),
			hasReceiver = receiver != null && IrNonNullFacts.isMethodReceiver(body, objectsByName.get(receiver));
		for (index in 0...body.argumentCount()) {
			var value = body.argument(index);
			if (IrTypeIds.isScalarId(body.valueTypeId(value)))
				continue;
			// An unchecked body's parameters say nothing of null, whoever calls it.
			var reached = read(argumentKey(fn.name, index)) || (unchecked && !(hasReceiver && index == 0));
			if (bound != null && index >= bound && read(closureKey(index - bound)))
				reached = true;
			if (reached) {
				values[value] = true;
				any = true;
			}
		}
		// Phis take values around loops, so rows are walked until nothing more is tainted.
		var changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					var out = body.output(row);
					if (out.exists() && !values[out] && !IrTypeIds.isScalarId(body.valueTypeId(out))
						&& makesNull(body, row, unchecked, values)) {
						values[out] = true;
						changed = true;
						any = true;
					}
					row = body.nextRow(row);
				}
			}
		}
		if (!any)
			return;
		IrNonNullFacts.walkFlow(body, graph.reset(body), scratch, hasReceiver,
			(block, row, flow) -> sinks(fn, body, row, values, flow));
	}

	/** Whether the value `row` makes, a reference, may be null against its type. */
	function makesNull(body:IrBody, row:Int, unchecked:Bool, values:Array<Bool>):Bool {
		switch body.opcode(row) {
			case IrOpcode.ConstNull:
				return unchecked;
			case IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.SafeCast, IrOpcode.ToVirtual:
				return values[body.operand(row, 0)];
			case IrOpcode.ToDyn:
				return !IrTypeIds.isScalarId(body.valueTypeId(body.operand(row, 0))) && values[body.operand(row, 0)];
			case IrOpcode.Phi:
				var found = false;
				for (input in 0...body.operandCount(row))
					if (values[body.operand(row, input)])
						found = true;
				return found;
			case IrOpcode.Select:
				return values[body.operand(row, 1)] || values[body.operand(row, 2)];
			case IrOpcode.Call:
				var symbol = body.symbol(row);
				if (byName.exists(symbol.name))
					return returnsNull(symbol.name, unchecked);
				return unchecked && !symbol.hasFlag(IrSymbol.FLAG_NON_NULL_RETURN);
			case IrOpcode.MethodCall:
				var targets = targetsOf(body, row), found = targets.length == 0 && unchecked;
				for (target in targets)
					if (returnsNull(target, unchecked))
						found = true;
				return found;
			case IrOpcode.CallClosure:
				return read(CLOSURE_RETURN) || unchecked;
			case IrOpcode.FieldGet:
				var object = body.valueType(body.operand(row, 0));
				switch object {
					case Obj(nameSym):
						var declaration = declaring(nameSym.name(), body.symbol(row).name);
						if (declaration == null)
							return unchecked;
						return read(fieldKey(declaration.owner, body.symbol(row).name))
							|| (unchecked && !declaration.nonNull);
					default:
						return unchecked;
				}
			case IrOpcode.GlobalGet:
				var name = body.symbol(row).name;
				return read(staticKey(name)) || (unchecked && !statics.exists(name));
			case IrOpcode.ArrayGet:
				return unchecked && !IrBody.nonNullElement(body.aux(row));
			case IrOpcode.CNativeCall, IrOpcode.StructureGet, IrOpcode.EnumField, IrOpcode.IteratorNext,
				IrOpcode.MemoryLoad, IrOpcode.SpanGet:
				return unchecked;
			default:
				return false;
		}
	}

	/**
	 * Whether a call of `name` may give null against the type it is used as: one broken by unchecked code, or, in an unchecked
	 * body, any the function does not declare non-null, such as a `Null<T>` lookup.
	 */
	function returnsNull(name:String, unchecked:Bool):Bool {
		var tainted = read(returnKey(name));
		if (tainted || !unchecked)
			return tainted;
		var index = byName.get(name);
		return index == null || !functions[index].hasNonNullReturn();
	}

	/** The places `row` puts a value in, marked for each that may be null and is not proven otherwise there. */
	function sinks(fn:IrFunction, body:IrBody, row:Int, values:Array<Bool>, flow:IrNonNullFlowQuery):Void {
		inline function reaches(value:IrValueId):Bool
			return values[value] && !flow.isNonNull(value);
		switch body.opcode(row) {
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (byName.exists(name))
					for (index in 0...body.operandCount(row))
						if (reaches(body.operand(row, index)))
							mark(argumentKey(name, index));
			case IrOpcode.MethodCall:
				var targets:Null<Array<String>> = null;
				// A null receiver traps at the call, so only the other arguments arrive.
				for (index in 1...body.operandCount(row))
					if (reaches(body.operand(row, index))) {
						if (targets == null)
							targets = targetsOf(body, row);
						for (target in targets)
							mark(argumentKey(target, index));
					}
			case IrOpcode.CallClosure:
				for (index in 1...body.operandCount(row))
					if (reaches(body.operand(row, index)))
						mark(closureKey(index - 1));
			case IrOpcode.Return if (body.operandCount(row) > 0):
				if (reaches(body.operand(row, 0))) {
					mark(returnKey(fn.name));
					if (closures.exists(fn.name))
						mark(CLOSURE_RETURN);
				}
			case IrOpcode.FieldSet:
				if (reaches(body.operand(row, 1)))
					switch body.valueType(body.operand(row, 0)) {
						case Obj(nameSym):
							var declaration = declaring(nameSym.name(), body.symbol(row).name);
							if (declaration != null)
								mark(fieldKey(declaration.owner, body.symbol(row).name));
						default:
					}
			case IrOpcode.GlobalSet:
				if (reaches(body.operand(row, 0)))
					mark(staticKey(body.symbol(row).name));
			default:
		}
	}

	/** The class among `name` and its bases that declares `field`, and whether it declares it non-null. */
	function declaring(name:String, field:String):Null<{owner:String, nonNull:Bool}> {
		var object = objectsByName.get(name), depth = 0;
		while (object != null && depth++ < 256) {
			for (declared in object.fields)
				if (declared.name == field)
					return {owner: object.name, nonNull: declared.nonNull == true};
			var base = object.base;
			object = base == null ? null : objectsByName.get(base);
		}
		return null;
	}

	/** The functions a method call may run: those of the receiver's class, its bases and subclasses, else every one so named. */
	function targetsOf(body:IrBody, row:Int):Array<String> {
		var list = methods.get(body.symbol(row).name);
		if (list == null)
			return [];
		switch body.valueType(body.operand(row, 0)) {
			case Obj(nameSym) if (objectsByName.exists(nameSym.name())):
				var receiver = nameSym.name();
				return [
					for (method in list)
						if (extendsClass(receiver, method.owner) || extendsClass(method.owner, receiver))
						method.target
				];
			default:
				return [for (method in list) method.target];
		}
	}

	function extendsClass(name:String, base:String):Bool {
		var current:Null<String> = name, depth = 0;
		while (current != null && depth++ < 256) {
			if (current == base)
				return true;
			var object = objectsByName.get(current);
			current = object == null ? null : object.base;
		}
		return false;
	}
}
