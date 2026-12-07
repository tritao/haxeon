package compiler.ir.passes.objects;

import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * A class method call that carries a value object (a struct, an inline enum) and that more than one class answers differently
 * calls a typed dispatcher (`IrTypedInterfaceDispatch`), as an interface call that carries one does. HashLink's method table
 * would take the value as a heap object at every call; the dispatcher and its entries take and return it by lanes, and the
 * backend finds the receiver's entry in the class's typed method table (`HlTypedInterfaceTables`). A call only one function
 * answers keeps its form: the scalar call ABI resolves it directly (`IrScalarArguments`).
 */
@:nullSafety(Strict)
class IrTypedClassCalls extends IrFunctionPass {
	public static inline final STAGE = "typed-class-calls";

	/** The fact of an object's name: 1 when it is a value object. */
	static inline final VALUE = 0;

	/** The fact of `class\u0001method`: 1 when the class is a reference class and its subclasses run different functions for it. */
	static inline final DISPATCHED = 1;

	final program:IrProgram;
	final declarations:IrProgramIndex;
	final objects:Map<String, IrObject>;
	final resolution:IrMethodResolution;
	final builder:Null<IrBodyBuilder>;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;

	public function new(program:IrProgram, ?builder:IrBodyBuilder, ?stageMemos:compiler.ir.reuse.IrStageMemos) {
		this.program = program;
		declarations = IrProgramIndex.of(program);
		objects = declarations.objectsByName();
		resolution = IrMethodResolution.of(declarations);
		this.builder = builder;
		this.stageMemos = stageMemos;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int {
		if (kind == VALUE) {
			var object = objects.get(key);
			return object != null && object.isValue ? 1 : 0;
		}
		var separator = key.indexOf("\u0001"), owner = objects.get(key.substr(0, separator));
		return owner != null && !owner.isValue
			&& resolution.uniqueImplementation(owner.name, key.substr(separator + 1)) == null ? 1 : 0;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody();
		if (!rewrite(source, reader, false))
			return fn;
		var body = source.forEditing(builder);
		rewrite(body, reader, true);
		return IrFunction.ofOwnedBody(body);
	}

	/** Whether `body` has a call to rewrite; the rows change in place only when `edit`. */
	static function rewrite(body:IrBody, reader:IrFactReader, edit:Bool):Bool {
		function isValue(type:IrType):Bool
			return switch type {
				case Obj(name): reader.read(VALUE, name) == 1;
				default: false;
			};
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.MethodCall)
					switch body.valueType(body.operand(row, 0)) {
						case Obj(owner) if (!isValue(Obj(owner))):
							var method = body.symbol(row).name,
								output = body.valueType(body.output(row)),
								carriesValue = isValue(output);
							for (index in 1...body.operandCount(row))
								if (isValue(body.valueType(body.operand(row, index))))
									carriesValue = true;
							if (carriesValue && reader.read(DISPATCHED, owner + "\u0001" + method) == 1) {
								changed = true;
								if (edit)
									body.setOperation(row, IrOpcode.Call,
										IrSymbol.of(IrTypedInterfaceDispatch.callName(owner, method,
										[for (index in 1...body.operandCount(row)) body.valueType(body.operand(row,
										index))],
										output)).id);
							}
						default:
					}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	/**
	 * The dispatchers the rewritten calls ask for, and their entries, made beside the functions. A dispatcher tests the receiver's
	 * class when the backend's table has no entry for it, so the program gets the type test it calls.
	 */
	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var all = functions.copy(), before = all.length;
		IrTypedInterfaceDispatch.generate(all, declarations, STAGE, stageMemos, builder);
		if (all.length > before && !Lambda.exists(program.natives, native -> native.name == TYPE_TEST))
			program.natives.push({
				name: TYPE_TEST,
				library: "haxeon_runtime",
				symbol: TYPE_TEST,
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		return all;
	}

	static inline final TYPE_TEST = "__std_is_of_type";
}
