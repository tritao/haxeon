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
 * Where the walk of `IrStaticConstants` first reached each function and external name: after how many candidate stores, and
 * from which function.
 */
class IrStaticReach {
	public final epochs = new SymbolMap<Int>();
	public final givers = new SymbolMap<SymbolId>();

	/** How many candidate stores the walk passed. */
	public var stores = 0;

	public function new() {}
}

/** The result of `IrStaticConstants.of` together with the inputs a warm edit checks before reusing it. */
class IrStaticConstantResult {
	public final constants:SymbolMap<IrStaticConstant>;

	/** Functions whose bodies were inspected row-by-row (`entryPoint` and reachable `FLAG_BOOT_INIT` functions). */
	public final walkedBoots:SymbolMap<Bool>;

	/** How the walk reached each function, for `holdsForCalls`. */
	public final reach:IrStaticReach;

	public final entryPoint:String;
	public final exportedFunctions:Array<String>;
	public final scalarStaticTypes:SymbolMap<IrType>;
	public final objects:Array<IrObject>;

	public function new(constants:SymbolMap<IrStaticConstant>, walkedBoots:SymbolMap<Bool>,
			reach:IrStaticReach, entryPoint:String, exportedFunctions:Array<String>,
			scalarStaticTypes:SymbolMap<IrType>, objects:Array<IrObject>) {
		this.constants = constants;
		this.walkedBoots = walkedBoots;
		this.reach = reach;
		this.entryPoint = entryPoint;
		this.exportedFunctions = exportedFunctions;
		this.scalarStaticTypes = scalarStaticTypes;
		this.objects = objects;
	}

	/**
	 * Whether `constants` hold when `changed`, which is no boot function of the walk and reads the same statics, follows the
	 * edges `now` in place of `before`: the walk must reach every function after the same stores as it did. Only calls and
	 * closures may differ. One that is gone must not be how the walk first reached its target, and one that is new must go to a
	 * function reached by then.
	 */
	public function holdsForCalls(changed:SymbolId, before:IrEdges, now:IrEdges):Bool {
		var epoch = reach.epochs.get(changed);
		// Not reached, or only once every candidate had its value.
		if (epoch == null || epoch >= reach.stores)
			return true;
		var old = new std.collections.HashMap<Int, Bool>();
		for (index in 0...before.length)
			old.set(before.at(index), true);
		var kept = new std.collections.HashMap<Int, Bool>();
		for (index in 0...now.length) {
			var edge = now.at(index);
			kept.set(edge, true);
			if (old.exists(edge))
				continue;
			if (!isCall(edge))
				return false;
			var target = reach.epochs.get(SymbolId.fromInt(IrEdges.subject(edge)));
			if (target == null || target > epoch)
				return false;
		}
		for (index in 0...before.length) {
			var edge = before.at(index);
			if (!kept.exists(edge)
				&& (!isCall(edge) || reach.givers.get(SymbolId.fromInt(IrEdges.subject(edge))) == changed))
				return false;
		}
		return true;
	}

	static function isCall(edge:Int):Bool
		return switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Call, IrEdgeKind.StaticClosure, IrEdgeKind.InstanceClosure: true;
			default: false;
		};

	/** Whether `program`'s structure and exports match those `constants` was computed from. */
	public function sameProgramInputs(program:IrProgram, exported:Null<Array<String>>):Bool {
		if (program.entryPoint != entryPoint)
			return false;
		var expLen = exported == null ? 0 : exported.length;
		if (expLen != exportedFunctions.length)
			return false;
		if (exported != null)
			for (i in 0...expLen)
				if (exported[i] != exportedFunctions[i])
					return false;
		var count = 0;
		for (field in program.staticFields)
			switch IrTypeTools.valueType(field.type) {
				case I32, F64, Bool:
					var vt = IrTypeTools.valueType(field.type);
					var prev = scalarStaticTypes.get(SymbolTable.intern(field.name));
					if (prev == null || !sameScalarType(prev, vt))
						return false;
					count++;
				default:
			}
		var prevCount = 0;
		for (_ in scalarStaticTypes.keys())
			prevCount++;
		if (count != prevCount)
			return false;
		if (program.objects.length != objects.length)
			return false;
		for (i in 0...objects.length) {
			var a = objects[i], b = program.objects[i];
			if (a == b)
				continue;
			if (a.name != b.name || a.base != b.base || a.methods.length != b.methods.length)
				return false;
			for (m in 0...a.methods.length)
				if (a.methods[m].name != b.methods[m].name || a.methods[m].functionName != b.methods[m].functionName)
					return false;
		}
		return true;
	}

	static function sameScalarType(a:IrType, b:IrType):Bool
		return switch [a, b] {
			case [I32, I32] | [F64, F64] | [Bool, Bool]: true;
			default: false;
		};
}

/**
 * The statics of an `Int`, `Float` or `Bool` that hold one constant whenever something reads them: the program stores to each
 * in one place only, a constant, on the straight path from the entry through the boot functions, and nothing that may have run
 * before that store reads it. A read before the store would see zero, so such a static keeps its reads.
 */
class IrStaticConstants {
	public static function of(program:IrProgram, functions:Array<IrFunction>,
			facts:Array<IrNullFoldFacts>, exportedFunctions:Null<Array<String>>):IrStaticConstantResult {
		var result = new SymbolMap<IrStaticConstant>();
		var walkedBoots = new SymbolMap<Bool>(), reach = new IrStaticReach();
		var types = new SymbolMap<IrType>(), any = false;
		for (field in program.staticFields)
			switch IrTypeTools.valueType(field.type) {
				case I32, F64, Bool:
					types.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));
					any = true;
				default:
			}
		var exportedCopy = exportedFunctions == null ? [] : exportedFunctions.copy();
		if (!any)
			return new IrStaticConstantResult(result, walkedBoots, reach, program.entryPoint, exportedCopy, types,
				program.objects.copy());
		var writes = new SymbolMap<Int>(), zero = new SymbolMap<Bool>(), read = new SymbolMap<Bool>();
		for (fact in facts) {
			for (i in 0...fact.globalsCount()) {
				var id = fact.globalAt(i);
				writes.set(id, (writes.get(id) ?? 0) + 1);
			}
			for (i in 0...fact.zeroGlobalsCount())
				zero.set(fact.zeroGlobalAt(i), true);
			var col = fact.rawData(), rLen = fact.readsCount();
			if (col != null && rLen > 0) {
				var off = fact.readsOffset(), at = 0;
				while (at < rLen) {
					if (col[off + at + 1] == IrNullFoldFacts.GLOBAL)
						read.set(SymbolId.fromInt(col[off + at]), true);
					at += IrNullFoldFacts.READ_STRIDE;
				}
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
			new IrStaticInitializationWalk(program, functions, facts, candidates, result, walkedBoots,
				reach).run(exportedFunctions);
		return new IrStaticConstantResult(result, walkedBoots, reach, program.entryPoint, exportedCopy, types,
			program.objects.copy());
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
	final walkedBoots:SymbolMap<Bool>;
	final reach:IrStaticReach;

	/** The function whose calls are being followed; `NONE` for the exports. */
	var giver:SymbolId = SymbolId.NONE;
	// Function index until reached, then -1. Mark on enqueue so shared callees enter the worklist once.
	final places = new std.collections.HashMap<Int, Int>();
	final pendingFunctions:Array<Int> = [];
	final objects:Map<String, IrObject> = [];

	/** The statics that code which may have run by now reads. */
	final read = new SymbolMap<Bool>();

	final reader:IrEdgeReader = IrEdges.scratch();
	var sccpBody:Null<IrBody> = null;
	var allMethods = false;

	/** The method names called and classes constructed so far: following one again would enqueue nothing new. */
	final followedSites:Map<String, Bool> = [];

	final followedClasses:Map<String, Bool> = [];

	public function new(program:IrProgram, functions:Array<IrFunction>, facts:Array<IrNullFoldFacts>,
			candidates:SymbolMap<IrType>, result:SymbolMap<IrStaticConstant>, walkedBoots:SymbolMap<Bool>,
			reach:IrStaticReach) {
		this.program = program;
		this.functions = functions;
		this.facts = facts;
		this.candidates = candidates;
		this.result = result;
		this.walkedBoots = walkedBoots;
		this.reach = reach;
		places.reserve(functions.length);
		for (index in 0...functions.length)
			places.set(functions[index].symbol.symbolId().toInt(), index);
		for (object in program.objects)
			objects.set(object.name, object);
	}

	public function run(exportedFunctions:Null<Array<String>>):Void {
		// C code an initializer calls may call an exported function back, so each counts as run from the start.
		if (exportedFunctions != null)
			for (name in exportedFunctions)
				enqueue(SymbolTable.intern(name));
		drain();
		var entry = places.get(SymbolTable.intern(program.entryPoint).toInt());
		if (entry != null && entry >= 0)
			walk(entry, true);
	}

	/** Runs the boot function at `index` in order; `certain` when the call of it runs exactly once, whatever its values. */
	function walk(index:Int, certain:Bool):Void {
		var fn = functions[index], id = fn.symbol.symbolId();
		places.set(id.toInt(), -1);
		walkedBoots.set(id, true);
		var body = fn.encodedBody(),
			count = body.blockCount(),
			straight = certain && !body.mayContain(IrOpcode.BeginTry);
		if (count == 1) {
			walkBlock(id, body, 0, straight);
			return;
		}
		var successors = [for (block in 0...count) successorsOf(body, block)],
			predecessors:Array<Array<Int>> = [for (_ in 0...count) []];
		for (block in 0...count)
			for (next in successors[block])
				predecessors[next].push(block);
		var order = postorder(successors), walked = [for (_ in 0...count) false];
		var once = straight ? runsOnce(body, successors, predecessors, order) : null;
		var pending:Array<Int> = [];
		var at = order.length;
		while (at-- > 0) {
			var block = order[at];
			if (walked[block])
				continue;
			// What can run before this block runs before its stores: a loop's body, which this order may give later.
			for (before in predecessors[block])
				pending.push(before);
			while (pending.length > 0) {
				var before = pending.pop();
				if (before == null || before == block || walked[before])
					continue;
				walked[before] = true;
				walkBlock(id, body, before, false);
				for (earlier in predecessors[before])
					pending.push(earlier);
			}
			walked[block] = true;
			walkBlock(id, body, block, once != null && once[block]);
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

	/** Mark acyclic blocks on every path from entry to a return, in linear time and space. */
	static function runsOnce(body:IrBody, successors:Array<Array<Int>>, predecessors:Array<Array<Int>>,
			order:Array<Int>):Array<Bool> {
		var count = successors.length;
		var component = [for (_ in 0...count) -1], once = [for (_ in 0...count) false];
		for (block in order)
			component[block] = 0; // Reachable, unassigned. Ignore unreachable predecessors.

		// Kosaraju's second pass numbers reachable components in topological order.
		var pending:Array<Int> = [], roots:Array<Int> = [];
		var at = order.length;
		while (at-- > 0) {
			var root = order[at];
			if (component[root] != 0)
				continue;
			roots.push(root);
			var id = roots.length;
			component[root] = id;
			once[root] = true;
			pending.push(root);
			while (pending.length > 0) {
				var block = pending[pending.length - 1];
				pending.pop();
				for (pred in predecessors[block]) {
					if (component[pred] == 0) {
						component[pred] = id;
						pending.push(pred);
					}
					if (component[pred] == id)
						once[root] = false; // Internal edge, including a self-loop.
				}
			}
		}

		// Treat returns as edges to a common exit. Only edges that can reach it can bypass a required block.
		var exit = roots.length + 1, farthest = [for (_ in 0...exit) 0];
		for (block in order) {
			var row = body.terminatorRow(block);
			if (row >= 0 && body.opcode(row) == IrOpcode.Return) {
				farthest[component[block]] = exit;
				pending.push(block);
			}
		}
		// With no reachable return the original all-returns condition holds vacuously.
		if (pending.length == 0)
			return once;
		var reachesReturn = [for (_ in 0...count) false];
		while (pending.length > 0) {
			var block = pending[pending.length - 1];
			pending.pop();
			for (pred in predecessors[block]) {
				var id = component[pred];
				if (id < 0)
					continue;
				if (component[block] > farthest[id])
					farthest[id] = component[block];
				if (!reachesReturn[pred]) {
					reachesReturn[pred] = true;
					pending.push(pred);
				}
			}
		}

		// A path avoids a singleton exactly when an edge from an earlier component jumps past it.
		var limit = 0;
		for (id in 1...exit) {
			if (limit > id)
				once[roots[id - 1]] = false;
			if (farthest[id] > limit)
				limit = farthest[id];
		}
		return once;
	}

	function walkBlock(boot:SymbolId, body:IrBody, block:Int, certain:Bool):Void {
		var row = body.firstRow(block);
		while (row >= 0) {
			switch body.opcode(row) {
				case IrOpcode.GlobalGet:
					read.set(body.symbol(row).symbolId(), true);
				case IrOpcode.GlobalSet:
					var id = body.symbol(row).symbolId(), type = candidates.get(id);
					if (certain && type != null && !read.exists(id))
						take(body, id, type, body.operand(row, 0));
					if (type != null)
						reach.stores++;
				case IrOpcode.Call:
					var symbol = body.symbol(row), place = places.get(symbol.symbolId().toInt());
					if (place != null && place >= 0 && symbol.hasFlag(IrSymbol.FLAG_BOOT_INIT))
						walk(place, certain);
					else {
						giver = boot;
						enqueue(symbol.symbolId());
						drain();
					}
				case opcode:
					reader.empty();
					reader.addDispatchRow(body, row, opcode);
					var index = 0;
					giver = boot;
					while (index < reader.list.length)
						follow(reader.list[index++]);
					drain();
			}
			row = body.nextRow(row);
		}
	}

	function take(body:IrBody, id:SymbolId, type:IrType, value:Int):Void {
		var sccp = IrSccp.worker();
		if (sccpBody != body) {
			sccp.analyze(body);
			sccpBody = body;
		}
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
	function enqueue(id:SymbolId):Void {
		if (!reach.epochs.exists(id)) {
			reach.epochs.set(id, reach.stores);
			reach.givers.set(id, giver);
		}
		var place = places.get(id.toInt());
		if (place != null) {
			if (place < 0)
				return;
			places.set(id.toInt(), -1);
			pendingFunctions.push(place);
		}
		// Making an instance by its class runs methods no call names, even for an external factory.
		if (!allMethods && id.name().contains("__type_class_create")) {
			allMethods = true;
			for (object in program.objects)
				for (method in object.methods)
					enqueue(method.functionName.symbolId());
		}
	}

	/** Finish every possible call before the boot walk moves on to the next store. */
	function drain():Void {
		while (pendingFunctions.length > 0) {
			var place = pendingFunctions.pop();
			if (place == null)
				break;
			giver = functions[place].symbol.symbolId();
			var fact = facts[place], col = fact.rawData(), rLen = fact.readsCount();
			if (col != null && rLen > 0) {
				var off = fact.readsOffset(), at = 0;
				while (at < rLen) {
					if (col[off + at + 1] == IrNullFoldFacts.GLOBAL)
						read.set(SymbolId.fromInt(col[off + at]), true);
					at += IrNullFoldFacts.READ_STRIDE;
				}
			}
			var edges = fact.edges();
			for (index in 0...edges.length)
				follow(edges.at(index));
		}
	}

	function follow(edge:Int):Void {
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Call, IrEdgeKind.StaticClosure, IrEdgeKind.InstanceClosure:
				enqueue(SymbolId.fromInt(IrEdges.subject(edge)));
			case IrEdgeKind.Construct:
				var object = objects.get(IrEdges.nameOf(edge));
				// A class followed before has had its bases followed too.
				while (object != null && !followedClasses.exists(object.name)) {
					followedClasses.set(object.name, true);
					for (method in object.methods)
						enqueue(method.functionName.symbolId());
					var base = object.base;
					object = base == null ? null : objects.get(base);
				}
			case IrEdgeKind.ClassSite, IrEdgeKind.InterfaceSite:
				var name = IrEdges.siteMethod(edge);
				if (!followedSites.exists(name)) {
					followedSites.set(name, true);
					for (object in program.objects)
						for (method in object.methods)
							if (method.name == name)
								enqueue(method.functionName.symbolId());
				}
			default:
		}
	}
}
