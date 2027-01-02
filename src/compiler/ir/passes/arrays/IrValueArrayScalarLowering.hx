package compiler.ir.passes.arrays;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;

/**
 * Expand compiler-generated array element boundaries before scalar replacement on every target, on bodies: each call of a helper
 * is expanded as the inliner expands a call (`IrBodyCallExpansion`). Per function (`IrFunctionPass`): a function that calls a
 * helper of the element (directly or through an expanded helper) reads, for each, the version the helper had as the stage started
 * (`HELPER`), so it is expanded again only when it or a helper it expands changed.
 */
class IrValueArrayScalarLowering extends compiler.ir.pipeline.IrFunctionPass {
	public static inline final STAGE = "value-array-scalar";

	static inline final HELPER = 0;

	final part:String;

	/**
	 * By name, the element's helpers as the stage started: the function, whose body is read only where a call of it is expanded,
	 * so a restart that expands nothing decodes none (`copies` holds the ones the stage may edit in place).
	 */
	final helpers:SymbolMap<IrFunction>;

	/** Every boundary helper of `element`, whether or not `expandAll` expands it on this build. */
	final boundaries:SymbolMap<Bool>;

	final helperFunctions:Array<IrFunction>;

	/** By name, a copy of the body of each helper the stage may edit in place, taken before any expansion. */
	final copies:Map<String, IrBody>;

	final scratch:IrPassScratch;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;

	function new(part:String, helpers:SymbolMap<IrFunction>, boundaries:SymbolMap<Bool>,
			helperFunctions:Array<IrFunction>, copies:Map<String, IrBody>,
			scratch:IrPassScratch, stageMemos:Null<compiler.ir.reuse.IrStageMemos>) {
		this.part = part;
		this.helpers = helpers;
		this.boundaries = boundaries;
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
			boundaries = new SymbolMap<Bool>(),
			helperFunctions:Array<IrFunction> = [],
			copies:Map<String, IrBody> = [];
		for (fn in generated)
			if (isBoundaryOf(fn, element)) {
				var id = fn.symbol.symbolId();
				boundaries.set(id, true);
				if (expands(fn, element, expandAll)) {
					helpers.set(id, fn);
					helperFunctions.push(fn);
					if (fn.bodyDecoded() && !fn.encodedBody().frozen)
						copies.set(fn.name, IrBodyBuilder.copy(fn.encodedBody(), builder));
				}
			}
		if (helpers.isEmpty())
			return functions;
		var part = compiler.ir.IrTypeIdentity.text(element);
		return compiler.ir.pipeline.IrFunctionStages.run(STAGE,
			new IrValueArrayScalarLowering(part, helpers, boundaries, helperFunctions, copies, scratch, stageMemos),
			functions, stageMemos, builder, part);
	}

	/** Whether `fn` is any boundary helper of `element`. */
	static function isBoundaryOf(fn:IrFunction, element:IrType):Bool
		return switch fn.kind {
			case Provider(subject, operation) if (IrVerifier.sameType(subject, element)):
				IrValueArrayElements.isBoundary(IrProviders.base(operation));
			default: false;
		};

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

	override public function hasSummary():Bool
		return false;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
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
		var body = fn.encodedBody();
		var edited = rewriteBody(body, reader);
		return edited == body ? fn : IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new compiler.core.InternalError("The value array scalar lowering asks for no helper");

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	/** A call row of `body` to one of `helpers` other than itself, with as many operands as it takes arguments: the helper's body. */
	function expandableHelper(body:IrBody, row:Int, sym:IrSymbol):Null<IrBody> {
		var helper = helpers.get(sym.symbolId());
		if (helper == null || helper.arguments.length != body.operandCount(row))
			return null;
		return copies.get(sym.name) ?? helper.encodedBody();
	}

	/** `body` with every helper call expanded: on `body` itself when no cache holds it, else on a copy; `body` when there is none. */
	function rewriteBody(body:IrBody, reader:compiler.ir.reuse.IrFactReader):IrBody {
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var sym = body.symbol(row), name = sym.name;
					if (name != body.name && boundaries.exists(sym.symbolId())) {
						reader.read(HELPER, name);
						if (!found && expandableHelper(body, row, sym) != null)
							found = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		if (!found)
			return body;
		var edit = IrBodyEdit.open(body, scratch.bodyBuilder),
			edited = edit.acquire(scratch.bodyBuilder),
			nextBlock = 0;
		for (block in 0...edited.blockCount())
			if (edited.blockId(block) >= nextBlock)
				nextBlock = edited.blockId(block) + 1;
		var index = 0;
		while (index < edited.blockCount()) {
			var call = -1, callee:Null<IrBody> = null, row = edited.firstRow(index);
			while (row >= 0) {
				if (edited.opcode(row) == IrOpcode.Call) {
					var sym = edited.symbol(row), name = sym.name;
					if (name != edited.name && boundaries.exists(sym.symbolId())) {
						reader.read(HELPER, name);
						callee = expandableHelper(edited, row, sym);
						if (callee != null) {
							call = row;
							break;
						}
					}
				}
				row = edited.nextRow(row);
			}
			if (callee != null)
				nextBlock = scratch.callExpansion.expand(edited, index, call, callee, nextBlock, false, Unrecorded);
			// Scan the cloned body too: push, insert, and unshift helpers call other boundary helpers.
			index++;
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return body;
		}
		return edit.take();
	}
}
