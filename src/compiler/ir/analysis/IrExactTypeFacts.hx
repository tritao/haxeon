package compiler.ir.analysis;

import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;

import compiler.ir.model.Ir;

/**
 * Where a value is known to be an object of exactly one class: in every block that the true side of a branch on
 * `__object_has_exact_type(value, Obj(T))` dominates, when that side is entered only from the branch.
 *
 * The test (TEST) holds for a plain object whose class is exactly T: not a subclass, not an object wrapped in a virtual, not
 * a boxed value, not null. Where it holds, a checked cast of the value to `Obj(T)` cannot fail, so a backend may cast without
 * checking (HlLower). It is the same kind of fact as IrNonNullFacts, about one class instead of non-null. The test itself is
 * a runtime function that every backend lowers inline: a type load and a compare (HlLower, WasmFunctionLower).
 */
@:nullSafety(Strict)
class IrExactTypeFacts {
	public static inline final TEST = "__object_has_exact_type";

	/** The body's graph, while it has facts. */
	var graph:Null<IrBodyGraph> = null;

	/** The facts: in block `factBlocks[i]` and those it dominates, value `factValues[i]` is an object of class `factTypes[i]`. */
	final factBlocks:Array<Int> = [];

	final factValues:Array<Int> = [];
	final factTypes:Array<String> = [];

	/** The rows of the body that test a class, and that name a class (`TypeValue` of an object type). */
	final testRows:Array<Int> = [];

	final classRows:Array<Int> = [];

	/** Empty: `reset` makes it the facts of one body after another. */
	public function new() {}

	/** Makes these the facts of `body`, whose graph is `graph` (shared with other analyses of the same body). */
	public function reset(body:IrBody, graph:IrBodyGraph):IrExactTypeFacts {
		this.graph = null;
		factBlocks.resize(0);
		factValues.resize(0);
		factTypes.truncate(0);
		testRows.resize(0);
		classRows.resize(0);
		// Only tests and the classes they name matter; most functions have no test, and then nothing else is looked at.
		var test = IrSymbol.of(TEST).id;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call if (body.aux(row) == test && body.operandCount(row) == 2):
						testRows.push(row);
					case IrOpcode.TypeValue if (namesClass(body.typeOperand(row))):
						classRows.push(row);
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (testRows.length == 0 || classRows.length == 0)
			return this;
		this.graph = graph;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block);
			if (terminator < 0 || body.opcode(terminator) != IrOpcode.Branch)
				continue;
			var yes = body.auxInt(terminator, 0), no = body.auxInt(terminator, 1);
			if (yes == no)
				continue;
			var test = definedBy(body, testRows, body.operand(terminator, 0));
			if (test < 0)
				continue;
			var named = definedBy(body, classRows, body.operand(test, 1));
			if (named >= 0 && graph.predecessorCount(yes) == 1)
				switch body.typeOperand(named) {
					case Obj(type):
						factBlocks.push(yes);
						factValues.push(body.operand(test, 0));
						factTypes.push(type);
					default:
				}
		}
		return this;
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

	/** The class `value` is known to have exactly in `block`, or null. */
	public function exactType(block:Int, value:Int):Null<String> {
		var known = graph;
		if (known != null)
			for (index in 0...factBlocks.length)
				if (factValues[index] == value && known.dominates(factBlocks[index], block))
					return factTypes[index];
		return null;
	}
}
