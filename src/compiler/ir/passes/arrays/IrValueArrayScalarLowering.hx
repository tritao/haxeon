package compiler.ir.passes.arrays;

import compiler.core.Maps;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProviders;
import compiler.ir.IrVerifier;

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

	/** A function's summary: it calls one of the helpers this lowering expands. */
	static inline final CALLS = 1;

	final part:String;

	/**
	 * By name, the element's helpers as the stage started: the function, whose body is read only where a call of it is expanded,
	 * so a restart that expands nothing decodes none (`copies` holds the ones the stage may edit in place).
	 */
	final helpers:SymbolMap<IrFunction>;

	final helperFunctions:Array<IrFunction>;

	/** By name, a copy of the body of each helper the stage may edit in place, taken before any expansion. */
	final copies:Map<String, IrBody>;

	final scratch:IrPassScratch;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;

	function new(part:String, helpers:SymbolMap<IrFunction>, helperFunctions:Array<IrFunction>,
			copies:Map<String, IrBody>,
			scratch:IrPassScratch, stageMemos:Null<compiler.ir.reuse.IrStageMemos>) {
		this.part = part;
		this.helpers = helpers;
		this.helperFunctions = helperFunctions;
		this.copies = copies;
		this.scratch = scratch;
		this.stageMemos = stageMemos;
	}

	/**
	 * Expands the calls of `element`'s boundary helpers (`IrValueArrayElements.isBoundary`) in `functions`, the helpers being among
	 * `generated`, the functions the element's rewrite made: all of them with `expandAll`, else only the optional components' and
	 * the iterator's next. Gives `functions` in the same places, the ones it changed replaced. In a session with `stageMemos`,
	 * reuses what it made of each function whose version and helpers are unchanged. A function that changes becomes its edited
	 * body, edited in place when the stage owns it, else on a copy.
	 */
	public static function rewrite(functions:Array<IrFunction>, generated:Array<IrFunction>, element:IrType,
			expandAll:Bool, scratch:IrPassScratch, ?stageMemos:compiler.ir.reuse.IrStageMemos):Array<IrFunction> {
		var builder = scratch.bodyBuilder;
		// The helpers as they are before any expansion: a helper's own body may be expanded below, in place unless it is frozen. A
		// body a store holds and nothing read yet is frozen once read.
		var helpers = new SymbolMap<IrFunction>(),
			helperFunctions:Array<IrFunction> = [],
			copies:Map<String, IrBody> = [];
		for (fn in generated)
			if (expands(fn, element, expandAll)) {
				helpers.set(fn.symbol.symbolId(), fn);
				helperFunctions.push(fn);
				if (fn.bodyDecoded() && !fn.encodedBody().frozen)
					copies.set(fn.name, IrBodyBuilder.copy(fn.encodedBody(), builder));
			}
		if (helpers.isEmpty())
			return functions;
		var part = compiler.ir.IrTypeIdentity.text(element);
		return compiler.ir.pipeline.IrFunctionStages.run(STAGE,
			new IrValueArrayScalarLowering(part, helpers, helperFunctions, copies, scratch, stageMemos), functions,
			stageMemos, builder, part);
	}

	/** Whether `fn` is a boundary helper of `element` this lowering expands. */
	static function expands(fn:IrFunction, element:IrType, expandAll:Bool):Bool
		return switch fn.kind {
			case Provider(subject, operation) if (IrVerifier.sameType(subject, element)):
				var base = IrProviders.base(operation);
				IrValueArrayElements.isBoundary(base)
					&& (expandAll || IrValueArrayElements.isOptionalBoundary(base)
					|| base == ProviderOperation.ValueArrayIteratorNext);
			default: false;
		};

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && helpers.exists(body.symbol(row).symbolId()))
					return CALLS;
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.samePartFunctions(part, helperFunctions);

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {}

	/** A helper's fact is the helper (0 outside a session), or -1 when the program has no helper of that name. */
	override public function fact(kind:Int, key:String):Int {
		var keyId = SymbolTable.known(key), fn = keyId.isNone() ? null : helpers.get(keyId);
		if (fn == null)
			return -1;
		return stageMemos == null ? 0 : functionValue(fn);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		if (summary != CALLS)
			return fn;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && helpers.exists(body.symbol(row).symbolId()))
					reader.read(HELPER, body.symbol(row).name);
				row = body.nextRow(row);
			}
		}
		var edited = rewriteBody(body);
		return edited == body ? fn : IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new compiler.core.InternalError("The value array scalar lowering asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	/** A call row of `body` to one of `helpers` other than itself, with as many operands as it takes arguments: the helper's body. */
	function helperCall(body:IrBody, row:Int):Null<IrBody> {
		if (body.opcode(row) != IrOpcode.Call)
			return null;
		var sym = body.symbol(row), name = sym.name;
		if (name == body.name)
			return null;
		var helper = helpers.get(sym.symbolId());
		if (helper == null || helper.arguments.length != body.operandCount(row))
			return null;
		return copies.get(name) ?? helper.encodedBody();
	}

	/** `body` with every helper call expanded: on `body` itself when no cache holds it, else on a copy; `body` when there is none. */
	function rewriteBody(body:IrBody):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (helperCall(body, row) != null)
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
				callee = helperCall(edited, row);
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
