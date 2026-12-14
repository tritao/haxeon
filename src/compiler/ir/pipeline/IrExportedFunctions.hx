package compiler.ir.pipeline;

import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrRetention;
import compiler.ir.reuse.IrFactReader;

/**
 * Gives the functions the host calls by name (a live module's entry points) the `Expose` retention, so no later pass removes
 * or rewrites their signatures. Per function (`IrFunctionPass`): a rewrite reads whether its function is exported (`EXPORTED`),
 * so a session keeps last build's exposed function while its input is the same.
 */
@:nullSafety(Strict)
class IrExportedFunctions extends IrFunctionPass {
	/** The fact of a function: 1 when the host calls it by name. */
	static inline final EXPORTED = 0;

	final exported:Map<String, Bool>;

	public function new(names:Array<String>)
		exported = [for (name in names) name => true];

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function fact(kind:Int, key:String):Int
		return exported.exists(key) ? 1 : 0;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (reader.read(EXPORTED, fn.name) == 0 || fn.retention == IrRetention.Expose)
			return fn;
		var body = fn.encodedBody().withRetention(Expose);
		return body.frozen ? IrFunction.ofBody(body) : IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
