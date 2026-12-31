package compiler.ir.passes.cleanup;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.analysis.IrEdges.IrEdgeReader;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold.IrNullFoldFacts;

/** The one value a static holds from its initialization on. */
class IrStaticConstant {
	/** `IrWholeProgramNullFold.FOLD_BOOL`, `FOLD_INT` or `FOLD_FLOAT`. */
	public final kind:Int;

	public final intValue:Int;
	public final floatValue:Float;

	public function new(kind:Int, intValue:Int, floatValue:Float) {
		this.kind = kind;
		this.intValue = intValue;
		this.floatValue = floatValue;
	}

	/** By bits as far as they can be told apart: `-0.0` is not `0.0`, and NaN is NaN. */
	public function same(other:IrStaticConstant):Bool {
		if (kind != other.kind || intValue != other.intValue)
			return false;
		var a = floatValue, b = other.floatValue;
		return a == b ? a != 0.0 || 1.0 / a == 1.0 / b : a != a && b != b;
	}
}

/**
 * The statics of an `Int`, `Float` or `Bool` that hold one constant whenever something reads them: the program stores to each
 * in one place only, a constant, on the straight path from the entry through the boot functions, and nothing that may have run
 * before that store reads it. A read before the store would see zero, so such a static keeps its reads.
 */
class IrStaticConstants {
	public static function of(program:IrProgram, functions:Array<IrFunction>,
			facts:Array<IrNullFoldFacts>, exportedFunctions:Null<Array<String>>):SymbolMap<IrStaticConstant> {
		var result = new SymbolMap<IrStaticConstant>();
		var types = new SymbolMap<IrType>(), any = false;
		for (field in program.staticFields)
			switch IrTypeTools.valueType(field.type) {
				case I32, F64, Bool:
					types.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));
					any = true;
				default:
			}
		if (!any)
			return result;
		var writes = new SymbolMap<Int>(), zero = new SymbolMap<Bool>(), read = new SymbolMap<Bool>();
		for (fact in facts) {
			for (id in fact.globals)
				writes.set(id, (writes.get(id) ?? 0) + 1);
			for (id in fact.zeroGlobals)
				zero.set(id, true);
			var reads = fact.reads, at = 0;
			while (at < reads.length) {
				if (reads[at + 1] == IrNullFoldFacts.GLOBAL)
					read.set(SymbolId.fromInt(reads[at]), true);
				at += IrNullFoldFacts.READ_STRIDE;
			}
		}
		var candidates = new SymbolMap<IrType>();
		any = false;
		for (field in program.staticFields) {
			var id = SymbolTable.intern(field.name), type = types.get(id);
			if (type != null && writes.get(id) == 1 && !zero.exists(id) && read.exists(id)) {
				candidates.set(id, type);
				any = true;
			}
		}
		if (any)
			new IrStaticInitializationWalk(program, functions, facts, candidates, result).run(exportedFunctions);
		return result;
	}

	public static function sameConstants(left:SymbolMap<IrStaticConstant>, right:SymbolMap<IrStaticConstant>):Bool {
		var count = 0;
		for (id in right.keys()) {
			var a = left.get(id), b = right.get(id);
			if (a == null || b == null || !a.same(b))
				return false;
			count++;
		}
		for (_ in left.keys())
			count--;
		return count == 0;
	}
}

/**
 * Follows the program from its entry in the order it runs: the boot functions row by row, and everything else they can reach as a
 * whole, taking in what it may read before the walk goes on. It errs toward more code having run: a closure counts as called
 * where it is made, a method where its class is constructed or any call names it.
 */
private class IrStaticInitializationWalk {
	final program:IrProgram;
	final functions:Array<IrFunction>;
	final facts:Array<IrNullFoldFacts>;
	final candidates:SymbolMap<IrType>;
	final result:SymbolMap<IrStaticConstant>;
	final places = new SymbolMap<Int>();
	final objects:Map<String, IrObject> = [];
	final ran = new SymbolMap<Bool>();

	/** The statics that code which may have run by now reads. */
	final read = new SymbolMap<Bool>();

	final reader:IrEdgeReader = IrEdges.scratch();
	var allMethods = false;

	public function new(program:IrProgram, functions:Array<IrFunction>, facts:Array<IrNullFoldFacts>,
			candidates:SymbolMap<IrType>, result:SymbolMap<IrStaticConstant>) {
		this.program = program;
		this.functions = functions;
		this.facts = facts;
		this.candidates = candidates;
		this.result = result;
		for (index in 0...functions.length)
			places.set(functions[index].symbol.symbolId(), index);
		for (object in program.objects)
			objects.set(object.name, object);
	}

	public function run(exportedFunctions:Null<Array<String>>):Void {
		// C code an initializer calls may call an exported function back, so each counts as run from the start.
		if (exportedFunctions != null)
			for (name in exportedFunctions)
				reach(SymbolTable.intern(name));
		var entry = places.get(SymbolTable.intern(program.entryPoint));
		if (entry != null)
			walk(entry, true);
	}

	/** Runs the boot function at `index` in order; `certain` when the call of it runs exactly once, whatever its values. */
	function walk(index:Int, certain:Bool):Void {
		var fn = functions[index], id = fn.symbol.symbolId();
		if (ran.exists(id))
			return;
		ran.set(id, true);
		var body = fn.encodedBody(),
			count = body.blockCount(),
			straight = certain && !body.mayContain(IrOpcode.BeginTry);
		if (count == 1) {
			walkBlock(body, 0, straight);
			return;
		}
		var successors = [for (block in 0...count) successorsOf(body, block)],
			predecessors:Array<Array<Int>> = [for (_ in 0...count) []];
		for (block in 0...count)
			for (next in successors[block])
				predecessors[next].push(block);
		var order = postorder(successors), walked = [for (_ in 0...count) false];
		var at = order.length;
		while (at-- > 0) {
			var block = order[at];
			if (walked[block])
				continue;
			// What can run before this block runs before its stores: a loop's body, which this order may give later.
			var pending = predecessors[block].copy();
			while (pending.length > 0) {
				var before = pending.pop();
				if (before == null || before == block || walked[before])
					continue;
				walked[before] = true;
				walkBlock(body, before, false);
				for (earlier in predecessors[before])
					pending.push(earlier);
			}
			walked[block] = true;
			walkBlock(body, block, straight && runsOnce(body, successors, block));
		}
	}

	static function successorsOf(body:IrBody, block:Int):Array<Int> {
		var row = body.terminatorRow(block);
		return row < 0 ? [] : [for (index in 0...body.successorCount(row)) body.blockIndex(body.successor(row, index))];
	}

	static function postorder(successors:Array<Array<Int>>):Array<Int> {
		var order:Array<Int> = [], seen = [for (_ in 0...successors.length) false], stack = [0], next = [0];
		seen[0] = true;
		while (stack.length > 0) {
			var top = stack.length - 1, block = stack[top], child = next[top];
			if (child < successors[block].length) {
				next[top] = child + 1;
				var target = successors[block][child];
				if (!seen[target]) {
					seen[target] = true;
					stack.push(target);
					next.push(0);
				}
			} else {
				order.push(block);
				stack.pop();
				next.pop();
			}
		}
		return order;
	}

	/** Whether every return passes through `block` and no path leads from it back to it. */
	static function runsOnce(body:IrBody, successors:Array<Array<Int>>, block:Int):Bool {
		var seen = [for (_ in 0...successors.length) false], pending = successors[block].copy();
		while (pending.length > 0) {
			var next = pending.pop();
			if (next == null || seen[next])
				continue;
			if (next == block)
				return false;
			seen[next] = true;
			for (after in successors[next])
				pending.push(after);
		}
		if (block == 0)
			return true;
		seen = [for (_ in 0...successors.length) false];
		pending = [0];
		while (pending.length > 0) {
			var next = pending.pop();
			if (next == null || next == block || seen[next])
				continue;
			seen[next] = true;
			var row = body.terminatorRow(next);
			if (row >= 0 && body.opcode(row) == IrOpcode.Return)
				return false;
			for (after in successors[next])
				pending.push(after);
		}
		return true;
	}

	function walkBlock(body:IrBody, block:Int, certain:Bool):Void {
		var row = body.firstRow(block);
		while (row >= 0) {
			switch body.opcode(row) {
				case IrOpcode.GlobalGet:
					read.set(body.symbol(row).symbolId(), true);
				case IrOpcode.GlobalSet:
					var id = body.symbol(row).symbolId(), type = candidates.get(id);
					if (certain && type != null && !read.exists(id))
						take(body, id, type, body.operand(row, 0));
				case IrOpcode.Call:
					var symbol = body.symbol(row), place = places.get(symbol.symbolId());
					if (place != null && symbol.hasFlag(IrSymbol.FLAG_BOOT_INIT))
						walk(place, certain);
					else
						reach(symbol.symbolId());
				case opcode:
					reader.empty();
					reader.addDispatchRow(body, row, opcode);
					var index = 0;
					while (index < reader.list.length)
						follow(reader.list[index++], null);
			}
			row = body.nextRow(row);
		}
	}

	function take(body:IrBody, id:SymbolId, type:IrType, value:Int):Void {
		var sccp = IrSccp.worker();
		sccp.analyze(body);
		switch type {
			case F64:
				var held = sccp.floatConstant(value);
				if (held != null)
					result.set(id, new IrStaticConstant(IrWholeProgramNullFold.FOLD_FLOAT, 0, held));
			case Bool:
				var held = sccp.boolConstant(value);
				if (held != null)
					result.set(id, new IrStaticConstant(IrWholeProgramNullFold.FOLD_BOOL, held ? 1 : 0, 0.0));
			default:
				var held = sccp.intConstant(value);
				if (held != null)
					result.set(id, new IrStaticConstant(IrWholeProgramNullFold.FOLD_INT, held, 0.0));
		}
	}

	/** Takes in `id` and all it can reach. */
	function reach(id:SymbolId):Void {
		var pending:Array<SymbolId> = [id];
		while (pending.length > 0) {
			var next = pending.pop();
			if (next == null || ran.exists(next))
				continue;
			ran.set(next, true);
			// Making an instance by its class runs methods no call names.
			if (!allMethods && next.name().contains("__type_class_create")) {
				allMethods = true;
				for (object in program.objects)
					for (method in object.methods)
						pending.push(method.functionName.symbolId());
			}
			var place = places.get(next);
			if (place == null)
				continue;
			var fact = facts[place], reads = fact.reads, at = 0;
			while (at < reads.length) {
				if (reads[at + 1] == IrNullFoldFacts.GLOBAL)
					read.set(SymbolId.fromInt(reads[at]), true);
				at += IrNullFoldFacts.READ_STRIDE;
			}
			var edges = fact.edges();
			for (index in 0...edges.length)
				follow(edges.at(index), pending);
		}
	}

	/** What `edge` can run, added to `pending`, or reached now without one. */
	function follow(edge:Int, pending:Null<Array<SymbolId>>):Void {
		function add(target:SymbolId):Void
			if (pending != null)
				pending.push(target);
			else
				reach(target);
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Call, IrEdgeKind.StaticClosure, IrEdgeKind.InstanceClosure:
				add(SymbolId.fromInt(IrEdges.subject(edge)));
			case IrEdgeKind.Construct:
				var object = objects.get(IrEdges.nameOf(edge));
				while (object != null) {
					for (method in object.methods)
						add(method.functionName.symbolId());
					var base = object.base;
					object = base == null ? null : objects.get(base);
				}
			case IrEdgeKind.ClassSite, IrEdgeKind.InterfaceSite:
				var name = IrEdges.siteMethod(edge);
				for (object in program.objects)
					for (method in object.methods)
						if (method.name == name)
							add(method.functionName.symbolId());
			default:
		}
	}
}
