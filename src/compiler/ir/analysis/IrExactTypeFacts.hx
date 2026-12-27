package compiler.ir.analysis;

import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;

import compiler.ir.Ir;

/**
 * Where a value is known to be an object of exactly one class: in every block that the true side of a branch on
 * `ExactTypeTest(value, TypeValue(Obj(T)))` dominates, when that side is entered only from the branch. A branch on
 * `ClassId(value) == k` gives the same kind of fact about the class id k (`exactId`, the leaves of an interface dispatch entry): it
 * proves the class whose id is k only where ids are a function of the program (`IrClassIdState.ofProgram`, a build that keeps no running
 * objects, so no object of another layout carries an id), which the reader knows and the facts do not (`isExactly`).
 *
 * `IrOpcode.ExactTypeTest` holds for a plain object whose class is exactly T: not a subclass, not an object wrapped in a virtual, not
 * a boxed value, not null. Where it holds, a checked cast of the value to `Obj(T)` cannot fail, so a backend may cast without
 * checking (HlLower). It is the same kind of fact as IrNonNullFacts, about one class instead of non-null. Every backend lowers
 * `ExactTypeTest` inline: a type load and a compare (HlLower, CFunctionLower, WasmFunctionLower).
 */
class IrExactTypeFacts {
	/** The body's graph, while it has facts. */
	var graph:Null<IrBodyGraph> = null;

	/** The facts: in block `factBlocks[i]` and those it dominates, value `factValues[i]` is an object of class `factTypes[i]`. */
	final factBlocks:Array<Int> = [];

	final factValues:Array<Int> = [];
	final factTypes:Array<String> = [];

	/** For a fact from a class id compare, the id, with `factTypes` empty; -1 for a fact from a test. */
	final factIds:Array<Int> = [];

	/** Instance facts: in block `instanceBlocks[i]` and those it dominates, `instanceValues[i]` is an instance of `instanceTypes[i]` (or a subclass). */
	final instanceBlocks:Array<Int> = [];
	final instanceValues:Array<Int> = [];
	final instanceTypes:Array<String> = [];

	/** The rows of the body that test a class, and that name a class (`TypeValue` of an object type). */
	final testRows:Array<Int> = [];

	final instanceTestRows:Array<Int> = [];
	final instanceHelperRows:Array<Int> = [];

	final classRows:Array<Int> = [];

	/** The rows that read a value's class id. */
	final idRows:Array<Int> = [];

	/** Empty: `reset` makes it the facts of one body after another. */
	public function new() {}

	/** Makes these the facts of `body`, whose graph is `graph` (shared with other analyses of the same body). */
	public function reset(body:IrBody, graph:IrBodyGraph):IrExactTypeFacts {
		this.graph = null;
		factBlocks.truncate(0);
		factValues.truncate(0);
		factTypes.truncate(0);
		factIds.truncate(0);
		instanceBlocks.truncate(0);
		instanceValues.truncate(0);
		instanceTypes.truncate(0);
		testRows.truncate(0);
		instanceTestRows.truncate(0);
		instanceHelperRows.truncate(0);
		classRows.truncate(0);
		idRows.truncate(0);
		// Only tests and the classes they name matter; most functions have no test, and then nothing else is looked at.
		var excMatch = IrSymbol.of("__exception_matches").id,
			isOfType = IrSymbol.of("__std_is_of_type").id,
			excRange = IrSymbol.of(compiler.ir.passes.objects.IrClassTypeTests.RANGE_PREFIX + "__exception_matches").id,
			isOfTypeRange =
				IrSymbol.of(compiler.ir.passes.objects.IrClassTypeTests.RANGE_PREFIX + "__std_is_of_type").id;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ExactTypeTest:
						testRows.push(row);
					case IrOpcode.Call:
						var argc = body.operandCount(row), sym = body.aux(row);
						if ((argc == 2 && (sym == excMatch || sym == isOfType))
							|| (argc == 4 && (sym == excRange || sym == isOfTypeRange)))
							instanceTestRows.push(row);
						else if (argc == 1
							&& compiler.ir.passes.objects.IrClassTypeTests.matchedClass(body.symbol(row).name) != null)
							instanceHelperRows.push(row);
					case IrOpcode.TypeValue if (namesClass(body.typeOperand(row))):
						classRows.push(row);
					case IrOpcode.ClassId:
						idRows.push(row);
					default:
				}
				row = body.nextRow(row);
			}
		}
		if ((testRows.length == 0 || classRows.length == 0) && idRows.length == 0
			&& (instanceTestRows.length == 0 || classRows.length == 0) && instanceHelperRows.length == 0)
			return this;
		this.graph = graph;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator < 0 || body.opcode(terminator) != IrOpcode.Branch)
				continue;
			var yes = body.auxInt(terminator, 0), no = body.auxInt(terminator, 1);
			if (yes == no || graph.predecessorCount(yes) != 1)
				continue;
			var condition = body.operand(terminator, 0), test = definedBy(body, testRows, condition);
			if (test >= 0) {
				var named = definedBy(body, classRows, body.operand(test, 1));
				if (named >= 0)
					switch body.typeOperand(named) {
						case Obj(typeSym): var type = typeSym.name();
							factBlocks.push(yes);
							factValues.push(body.operand(test, 0));
							factTypes.push(type);
							factIds.push(-1);
						default:
					}
			} else if (instanceTestRows.length > 0 && definedBy(body, instanceTestRows, condition) >= 0) {
				var matched = definedBy(body, instanceTestRows, condition);
				var named = definedBy(body, classRows, body.operand(matched, 1));
				if (named >= 0)
					switch body.typeOperand(named) {
						case Obj(typeSym): var type = typeSym.name();
							instanceBlocks.push(yes);
							instanceValues.push(body.operand(matched, 0));
							instanceTypes.push(type);
						default:
					}
			} else if (instanceHelperRows.length > 0 && definedBy(body, instanceHelperRows, condition) >= 0) {
				var helper = definedBy(body, instanceHelperRows, condition);
				var type = compiler.ir.passes.objects.IrClassTypeTests.matchedClass(body.symbol(helper).name);
				if (type != null) {
					instanceBlocks.push(yes);
					instanceValues.push(body.operand(helper, 0));
					instanceTypes.push(type);
				}
			} else if (idRows.length > 0)
				idFact(body, condition, yes);
		}
		return this;
	}

	/** A fact from `condition`, which the branch into `yes` tests, when it compares a value's class id with a constant. */
	function idFact(body:IrBody, condition:IrValueId, yes:Int):Void {
		var compare = body.definingRow(condition);
		if (compare < 0 || body.opcode(compare) != IrOpcode.Equal)
			return;
		for (side in 0...2) {
			var read = definedBy(body, idRows, body.operand(compare, side)),
				constant = body.definingRow(body.operand(compare, 1 - side));
			if (read >= 0 && constant >= 0 && body.opcode(constant) == IrOpcode.ConstInt) {
				factBlocks.push(yes);
				factValues.push(body.operand(read, 0));
				factTypes.push("");
				factIds.push(body.aux(constant));
				return;
			}
		}
	}

	static function namesClass(type:IrType):Bool
		return switch type {
			case Obj(_): true;
			default: false;
		};

	/** The one of `rows` that defines `value`, or -1. */
	static function definedBy(body:IrBody, rows:Array<Int>, value:IrValueId):Int {
		for (row in rows)
			if ((body.output(row):Int) == (value:Int))
				return row;
		return -1;
	}

	/** The class `value` is known by a test to have exactly in `block`, or null. */
	public function exactType(block:Int, value:Int):Null<String> {
		var known = graph;
		if (known != null)
			for (index in 0...factBlocks.length)
				if (factIds[index] < 0 && factValues[index] == value && known.dominates(factBlocks[index], block))
					return factTypes[index];
		return null;
	}

	/** The class id `value` is known by a compare to have in `block`, or -1. */
	public function exactId(block:Int, value:Int):Int {
		var known = graph;
		if (known != null)
			for (index in 0...factBlocks.length)
				if (factIds[index] >= 0 && factValues[index] == value && known.dominates(factBlocks[index], block))
					return factIds[index];
		return -1;
	}

	/** Whether `value` is known in `block` to be an instance of class `name` (or a subclass) from a dominating type test. */
	public function isInstance(block:Int, value:Int, name:String):Bool {
		var known = graph;
		if (known != null)
			for (index in 0...instanceBlocks.length)
				if (instanceValues[index] == value && instanceTypes[index] == name
					&& known.dominates(instanceBlocks[index], block))
					return true;
		return false;
	}

	/**
	 * Whether `value` is known in `block` to be an object of exactly the class `name`: by a test, or by a compare of its class id with
	 * the id `idOf` gives the class (null where ids do not prove a class, `IrClassIdState.ofProgram`).
	 */
	public function isExactly(block:Int, value:Int, name:String, idOf:Null<(String) -> Null<Int>>):Bool {
		if (exactType(block, value) == name)
			return true;
		if (idOf == null)
			return false;
		var id = exactId(block, value);
		return id >= 0 && idOf(name) == id;
	}
}
