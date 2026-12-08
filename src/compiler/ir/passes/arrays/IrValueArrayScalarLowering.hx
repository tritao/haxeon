package compiler.ir.passes.arrays;

import compiler.core.Maps;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;

/**
 * Expand compiler-generated array element boundaries before scalar replacement on every target, on bodies: each call of a helper
 * is expanded as the inliner expands a call (`IrBodyCallExpansion`). Per function (`IrFunctionPass`): a function that calls a
 * helper of the element reads, for each, the version the helper had as the stage started (`HELPER`), so it is expanded again
 * only when it or a helper it calls changed.
 */
@:nullSafety(Strict)
class IrValueArrayScalarLowering extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final STAGE = "value-array-scalar";

	static inline final HELPER = 0;

	/** A function's summary: it calls a function named as one of the element's helpers. */
	static inline final CALLS = 1;

	final prefix = IrValueArrayElements.PREFIX;
	final suffix:String;
	final helpers:Map<String, IrBody>;
	final scratch:IrPassScratch;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	/** By name, the helpers of the program, whose facts they are. */
	final made:Map<String, IrFunction>;

	function new(suffix:String, helpers:Map<String, IrBody>, made:Map<String, IrFunction>, scratch:IrPassScratch,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>) {
		this.suffix = suffix;
		this.helpers = helpers;
		this.made = made;
		this.scratch = scratch;
		this.stageMemos = stageMemos;
	}

	/**
	 * Expands the calls of `element`'s boundary helpers in `program`'s functions, the helpers being among `generated`, the functions
	 * the element's rewrite made; in a session with `stageMemos`, reusing what it made of each function whose version and helpers are
	 * unchanged. A function that changes becomes its edited body, edited in place when the stage owns it, else on a copy.
	 */
	public static function rewrite(program:IrProgram, generated:Array<IrFunction>, element:IrType, expandAll:Bool,
			scratch:IrPassScratch, ?stageMemos:compiler.ir.reuse.IrStageMemos):Void {
		var builder = scratch.bodyBuilder;
		// The helpers as they are before any expansion: a helper's own body may be expanded below.
		var helpers:Map<String, IrBody> = [], made:Map<String, IrFunction> = [];
		var suffix = ":" + haxe.crypto.Base64.encode(compiler.ir.codec.IrTypeCodec.encode(element));
		for (fn in generated)
			if (StringTools.startsWith(fn.name, IrValueArrayElements.PREFIX)
				&& StringTools.endsWith(fn.name, suffix)
				&& (expandAll
				|| StringTools.startsWith(fn.name, IrValueArrayElements.PREFIX + "optional-")
				|| StringTools.startsWith(fn.name, IrValueArrayElements.PREFIX + "iterator-next:"))) {
				var body = fn.encodedBody();
				helpers.set(fn.name, body.frozen ? body : IrBodyBuilder.copy(body, builder));
				if (stageMemos != null)
					made.set(fn.name, fn);
			}
		if (Maps.isEmpty(helpers))
			return;
		program.functions = compiler.ir.pipeline.IrFunctionStages.run(STAGE,
			new IrValueArrayScalarLowering(suffix, helpers, made, scratch, stageMemos), program.functions, stageMemos,
			builder, compiler.ir.model.IrTypeIdentity.text(element));
	}

	/** Whether `name` is named as one of the element's helpers, expanded or not. */
	inline function helperName(name:String):Bool
		return StringTools.startsWith(name, prefix) && StringTools.endsWith(name, suffix);

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && helperName(body.symbol(row).name))
					return CALLS;
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {}

	/** A helper's fact is the helper (0 outside a session), or -1 when the program has no helper of that name. */
	override public function fact(kind:Int, key:String):Int {
		if (!helpers.exists(key))
			return -1;
		var fn = made.get(key);
		return fn == null ? 0 : functionValue(fn);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		if (summary != CALLS)
			return fn;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && helperName(body.symbol(row).name))
					reader.read(HELPER, body.symbol(row).name);
				row = body.nextRow(row);
			}
		}
		var edited = rewriteBody(body, helpers, scratch);
		return edited == body ? fn : IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new compiler.core.InternalError("The value array scalar lowering asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	/** A call row of `body` to one of `helpers` other than itself, with as many operands as it takes arguments: the helper. */
	static function helperCall(body:IrBody, row:Int, helpers:Map<String, IrBody>):Null<IrBody> {
		if (body.opcode(row) != IrOpcode.Call)
			return null;
		var name = body.symbol(row).name;
		if (name == body.name)
			return null;
		var helper = helpers.get(name);
		return helper != null && helper.argumentCount() == body.operandCount(row) ? helper : null;
	}

	/** `body` with every helper call expanded: on `body` itself when no cache holds it, else on a copy; `body` when there is none. */
	static function rewriteBody(body:IrBody, helpers:Map<String, IrBody>, scratch:IrPassScratch):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (helperCall(body, row, helpers) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			return body;
		var edited = body.forEditing(scratch.bodyBuilder), nextBlock = 0;
		for (block in 0...edited.blockCount())
			if (edited.blockId(block) >= nextBlock)
				nextBlock = edited.blockId(block) + 1;
		var index = 0;
		while (index < edited.blockCount()) {
			var call = -1, callee:Null<IrBody> = null, row = edited.firstRow(index);
			while (row >= 0) {
				callee = helperCall(edited, row, helpers);
				if (callee != null) {
					call = row;
					break;
				}
				row = edited.nextRow(row);
			}
			if (callee != null)
				nextBlock = scratch.callExpansion.expand(edited, index, call, callee, nextBlock, false);
			// Scan the cloned body too: push and insert helpers call the element setter.
			index++;
		}
		return edited;
	}
}
