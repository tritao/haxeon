package compiler.backend.hl.lower;

import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlLoweringDecisions.ValueArrayAccessSymbols;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.passes.scalars.IrScalarClosures;

/** Which natives a program needs, and their declarations in the module. */
@:allow(compiler.backend.hl.lower)
class HlNativeLower {
	/**
	 * The natives ordinary C calls need, in first-use order: each function called directly (`HlLoweringDecisions.directCNative`)
	 * as a plain C native, with the native that puts the thread in the GC's blocking mode around the calls of those that are
	 * blocking (`IrCNative.blocking`); and the runtime
	 * natives the others dispatch through, one per call shape. A module's layout places them with the other natives, before
	 * every function, so functions a later build appends never move them.
	 */
	public static function discoverCNatives(program:IrProgram):Array<IrNative> {
		var result:Array<IrNative> = [],
			dispatchArities:Map<Int, Bool> = [];
		for (native in program.cNatives) {
			var direct = HlLoweringDecisions.directCNative(native);
			if (direct != null) {
				if (native.blocking && !dispatchArities.exists(-1)) {
					dispatchArities.set(-1, true);
					result.push({
						name: HlLoweringDecisions.BLOCKING_NATIVE,
						library: "std",
						symbol: "blocking",
						arguments: [IrType.Bool],
						result: IrType.Void
					});
				}
				result.push(HlLoweringDecisions.directCNativeEntry(native, direct));
				continue;
			}
			var arity = native.arguments.length;
			var pointerResult = HlLoweringDecisions.isNativePointer(native.result),
				bytesResult = HlLoweringDecisions.isManagedPointerBytes(native),
				aggregateResult = HlLoweringDecisions.isAggregateResult(native),
				utf8Result = HlLoweringDecisions.isUtf8Result(native),
				dispatchKey = (arity << 4) | (pointerResult ? 1 : 0) | (bytesResult ? 2 : 0)
					| (aggregateResult ? 4 : 0) | (utf8Result ? 8 : 0);
			if (!dispatchArities.exists(dispatchKey)) {
				dispatchArities.set(dispatchKey, true);
				result.push({
					name: pointerResult ? '__c_native_pointer_invoke_$arity' : bytesResult
						? '__c_native_bytes_invoke_$arity' : aggregateResult ? '__c_native_aggregate_invoke_$arity'
						: utf8Result ? '__c_native_utf8_invoke_$arity' : '__c_native_invoke_$arity',
					library: "haxeon_runtime",
					symbol: pointerResult ? 'native_pointer_invoke_$arity' : bytesResult
						? 'native_bytes_invoke_$arity' : aggregateResult ? 'native_aggregate_invoke_$arity' : utf8Result
						? 'native_utf8_invoke_$arity' : 'native_invoke_$arity',
					arguments: ((pointerResult || utf8Result) ? [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.Bool
					] : bytesResult ? [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.Bool
					] : [
						IrType.RawPtr,
						IrType.RawPtr,
						IrType.RawPtr
					]).concat([for (_ in 0...arity) IrType.Dyn]),
					result: pointerResult
						? IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_POINTER) : (bytesResult || aggregateResult)
						? IrType.Abstract(compiler.ir.IrTypeTools.HX_BYTES) : utf8Result
						? IrType.Bytes : IrType.Dyn
				});
			}
		}
		return result;
	}

	/**
	 * The runtime natives lowering `program` calls, in the order lowering meets them: the program's own, then those its functions'
	 * rows need. `memo` keeps each function's own list (`functionNatives`) while the function is the same object.
	 */
	public static function discoverRuntimeNatives(program:IrProgram,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):Array<IrNative> {
		var runtimeNatives = program.natives.copy();
		var byId = new SymbolMap<IrNative>();
		for (native in runtimeNatives)
			byId.set(SymbolTable.intern(native.name), native);
		addRuntimeNatives(runtimeNatives, byId, null, program, null, memo);
		return runtimeNatives;
	}

	/**
	 * Whether `byName` (the previous warm build's runtime natives) already covers every runtime native required by `changed`,
	 * the functions whose `IrFunction` identity changed since that build. When true, the caller can carry forward the previous
	 * `runtimeNatives` without scanning the unchanged functions; when false, the caller falls back to `discoverRuntimeNatives`.
	 */
	public static function carryRuntimeNatives(byName:Map<String, IrNative>, changed:Array<IrFunction>,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):Bool {
		var accesses = new ValueArrayAccessSymbols();
		for (fn in changed) {
			if (compiler.ir.passes.objects.IrTypedDispatch.isDispatcher(fn.kind))
				if (!byName.exists(HlTypedMethodTables.SLOT_NATIVE)
					|| !byName.exists(HlTypedMethodTables.ENTRY_NATIVE))
					return false;
			if ((compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(fn.kind)
				|| fn.mayContain(IrOpcode.ClassId)) && !byName.exists(HlLoweringDecisions.CLASS_ID))
				return false;
			var own = memo == null ? null : memo.of(fn);
			if (own == null) {
				own = functionNatives(fn, accesses);
				if (memo != null)
					own = memo.keep(fn, own);
			}
			for (native in own) {
				var known = byName.get(native.name);
				if (known == null
					|| (known != native
					&& !sameNative(known, native.arguments, native.result, native.library, native.symbol)))
					return false;
			}
		}
		return true;
	}

	/**
	 * `baseline`, the natives a module was published with, followed by those `program` and its `selected` functions call that it
	 * lacks, as `discoverRuntimeNatives` finds them. `changed` names the baseline's natives the program declares with another
	 * library, symbol or signature: the published module's code calls them as they were, so they cannot be kept.
	 */
	public static function extendRuntimeNatives(baseline:Array<IrNative>, program:IrProgram, selected:Array<String>,
			?memo:compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>):{
				natives:Array<IrNative>,
				changed:Array<String>
			} {
		var runtimeNatives = baseline.copy(), changed:Array<String> = [];
		var byId = new SymbolMap<IrNative>();
		for (native in runtimeNatives)
			byId.set(SymbolTable.intern(native.name), native);
		for (native in program.natives)
			addNative(runtimeNatives, byId, native, changed);
		addRuntimeNatives(runtimeNatives, byId, changed, program, selected, memo);
		return {natives: runtimeNatives, changed: changed};
	}

	/** The natives the typed interface tables and the rows of `program`'s functions (all, or only `selected`) call, added. */
	static function addRuntimeNatives(runtimeNatives:Array<IrNative>, byName:SymbolMap<IrNative>,
			changed:Null<Array<String>>,
			program:IrProgram, selected:Null<Array<String>>,
			memo:Null<compiler.ir.reuse.IrFunctionValues<std.collections.ReadonlyArray<IrNative>>>):Void {
		if (program.functions.any(fn -> compiler.ir.passes.objects.IrTypedDispatch.isDispatcher(fn.kind))) {
			addNative(runtimeNatives, byName, {
				name: HlTypedMethodTables.SLOT_NATIVE,
				library: "std",
				symbol: "typed_method_slot",
				arguments: [IrType.TypeRef],
				result: IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE))
			}, changed);
			addNative(runtimeNatives, byName, {
				name: HlTypedMethodTables.ENTRY_NATIVE,
				library: "std",
				symbol: "typed_method_entry",
				arguments: [IrType.Dyn, IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE))],
				result: IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.ENTRY_TYPE))
			}, changed);
		}
		// Every interface dispatch entry may read class ids, also one that has a single class to call today: a live edit that adds a
		// second then needs no new native, which would take a reload. So does a function an entry was spliced into, and the type
		// tests' guarded read (`ObjectClassId`).
		if (byName.exists(SymbolTable.intern(compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID))
			|| program.functions.any(fn -> compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(fn.kind)
			|| fn.mayContain(IrOpcode.ClassId)))
			addNative(runtimeNatives, byName, {
				name: HlLoweringDecisions.CLASS_ID,
				library: "std",
				symbol: "class_id",
				arguments: [IrType.Dyn],
				result: IrType.I32
			}, changed);
		var selectedNames = new SymbolMap<Bool>();
		if (selected != null)
			for (name in selected)
				selectedNames.set(SymbolTable.intern(name), true);
		// Each function's natives are its own: those the memo has not are read on the IR threads, then added in program order.
		var functions = selected == null ? program.functions : [
			for (fn in program.functions)
				if (selectedNames.exists(fn.symbol.symbolId())) fn
		];
		var found:Array<Null<std.collections.ReadonlyArray<IrNative>>> = [
			for (fn in functions)
				memo == null ? null : memo.of(fn)
		];
		var unread = [
			for (index in 0...functions.length)
				if (found[index] == null) index
		];
		var made:Array<Null<std.collections.ReadonlyArray<IrNative>>> = [];
		made.resize(unread.length);
		var threads = unread.length < HlLower.PARALLEL_MIN_FUNCTIONS
			? 1 : compiler.ir.pipeline.IrFunctionStages.irThreads();
		compiler.core.Parallel.forEachWith(unread.length, threads, () -> new ValueArrayAccessSymbols(),
			(index, accesses) -> made[index] = functionNatives(functions[unread[index]], accesses));
		for (index in 0...unread.length) {
			var position = unread[index], own = made[index];
			if (own != null && memo != null)
				own = memo.keep(functions[position], own);
			found[position] = own;
		}
		for (own in found)
			if (own != null)
				for (native in own)
					addNative(runtimeNatives, byName, native, changed);
	}

	/** The runtime natives lowering the rows of `fn` calls, each once, in the order they come; they depend on nothing else. */
	static function functionNatives(fn:IrFunction,
			accesses:ValueArrayAccessSymbols):std.collections.ReadonlyArray<IrNative> {
		var own:Array<IrNative> = [], body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				discoverRowNatives(own, body, row, accesses);
				row = body.nextRow(row);
			}
		}
		if (own.length == 0)
			return [];
		return own;
	}

	/** The runtime natives lowering row `row` of `body` calls, added to `runtimeNatives`. */
	static function discoverRowNatives(runtimeNatives:Array<IrNative>, body:IrBody, row:Int,
			accesses:ValueArrayAccessSymbols):Void
		switch body.opcode(row) {
			case IrOpcode.CallClosure if ((switch (body.valueType(body.operand(row, 0))) {
				case IrType.Dyn: true;
				default: false;
			})): ensureNative(runtimeNatives, "__reflect_is_function", [IrType.Dyn], IrType.Bool);
			case IrOpcode.TypeValue:
				discoverTypeValueNatives(runtimeNatives, body.typeOperand(row));
			case IrOpcode.NewArray:
				var element = switch body.valueType(body.output(row)) {
					case Array(e): e;
					default: IrType.Dyn;
				};
				var kind = compiler.ir.IrArrayNatives.kindOf(element);
				if (kind == "ref" && !compiler.ir.IrTypeTools.isDynamic(element)) {
					discoverTypeValueNatives(runtimeNatives, element);
					ensureNative(runtimeNatives, "__array_alloc_typed_ref", [IrType.I32, IrType.TypeRef],
						IrType.Array(IrType.Dyn));
				} else
					ensureNative(runtimeNatives, "__array_alloc_" + kind, [IrType.I32],
						IrType.Array(kind == "ref" ? IrType.Dyn : element));
			case IrOpcode.IteratorNew:
				ensureNative(runtimeNatives, "__iterator_new", [IrType.Dyn],
					IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR));
			case IrOpcode.IteratorHasNext:
				ensureNative(runtimeNatives, "__iterator_has_next",
					[IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR)],
					IrType.Bool);
			case IrOpcode.Call if (accesses.isInline(body, row)):
				ensureNative(runtimeNatives, HlLoweringDecisions.VALUE_ARRAY_HEADER_TYPE, [], IrType.TypeRef);
				ensureNative(runtimeNatives, HlLoweringDecisions.VALUE_ARRAY_FORWARD_TYPE, [], IrType.TypeRef);
			case IrOpcode.SpanGet:
				var native = spanNative(body, row);
				ensureNative(runtimeNatives, '__hl_${native.symbol}', [IrType.RawPtr, IrType.I32], native.result, "std",
					native.symbol);
			case IrOpcode.IteratorNext:
				var nextNative = HlLoweringDecisions.iteratorNextNative(body.valueType(body.output(row)));
				ensureNative(runtimeNatives, nextNative.name,
					[IrType.Abstract(compiler.ir.IrTypeTools.HX_ITERATOR)],
					nextNative.result);
			default:
		}

	static function discoverTypeValueNatives(runtimeNatives:Array<IrNative>, type:IrType):Void {
		var nested = HlLoweringDecisions.nestedArrayElement(type);
		while (nested != null) {
			ensureNative(runtimeNatives, HlLoweringDecisions.ARRAY_TYPE_OF, [IrType.TypeRef], IrType.TypeRef);
			type = nested;
			nested = HlLoweringDecisions.nestedArrayElement(type);
		}
		var sizedNative = HlLoweringDecisions.sizedElementTypeNative(type);
		if (sizedNative != null)
			ensureNative(runtimeNatives, sizedNative, [], IrType.TypeRef);
	}

	static function ensureNative(natives:Array<IrNative>, name:String, arguments:Array<IrType>, result:IrType,
			?library:String, ?symbol:String):Void {
		var nativeLibrary = library ?? "haxeon_runtime", nativeSymbol = symbol ?? name;
		for (native in natives)
			if (native.name == name) {
				checkSameNative(native, arguments, result, nativeLibrary, nativeSymbol);
				return;
			}
		natives.push({
			name: name,
			library: nativeLibrary,
			symbol: nativeSymbol,
			arguments: arguments,
			result: result
		});
	}

	/**
	 * `ensureNative` of `native` on a list whose natives `byName` has by name: a program's whole list is too long to search. A
	 * native already there with another signature goes into `changed` when there is one (the list began as a published
	 * module's), and is an internal error when there is not.
	 */
	static function addNative(natives:Array<IrNative>, byName:SymbolMap<IrNative>, native:IrNative,
			changed:Null<Array<String>>):Void {
		var nameId = SymbolTable.intern(native.name);
		var known = byName.get(nameId);
		if (known != null) {
			if (known == native)
				return;
			if (changed == null)
				checkSameNative(known, native.arguments, native.result, native.library, native.symbol);
			else if (!sameNative(known, native.arguments, native.result, native.library, native.symbol)
				&& !changed.contains(native.name))
				changed.push(native.name);
			return;
		}
		var added:IrNative = {
			name: native.name,
			library: native.library,
			symbol: native.symbol,
			arguments: native.arguments,
			result: native.result
		};
		natives.push(added);
		byName.set(nameId, added);
	}

	static function sameNative(native:IrNative, arguments:Array<IrType>, result:IrType, library:String,
			symbol:String):Bool
		return native.library == library && native.symbol == symbol && IrTypeIdentity.same(native.result, result)
			&& IrTypeIdentity.sameList(native.arguments, arguments);

	static function checkSameNative(native:IrNative, arguments:Array<IrType>, result:IrType, library:String,
			symbol:String):Void
		if (!sameNative(native, arguments, result, library, symbol))
			throw new InternalError('Conflicting HashLink runtime native signature for "${native.name}": ${native.arguments} -> ${native.result}, expected $arguments -> $result');

	static function lowerNatives(lower:HlLower, runtimeNatives:Array<IrNative>, includeTypes:Bool):Void {
		for (native in runtimeNatives)
			lowerNative(lower, native, includeTypes);
		for (native in lower.cCallNatives)
			lowerNative(lower, native, includeTypes);
	}

	static function lowerNative(lower:HlLower, native:IrNative, includeTypes:Bool):Void {
		lower.code.natives.push({
			library: HlSymbolLower.internString(lower, native.library),
			name: HlSymbolLower.internString(lower, native.symbol),
			type: includeTypes
				? HlSymbolLower.internFunctionType(lower, isReceiverQuery(native) ? [Dyn, Dyn] : native.arguments,
				native.result) : 0,
			functionIndex: HlCallLower.requireFunction(lower, native.name)
		});
	}

	/**
	 * Whether `native` is a closure receiver query: each closure type declares one with its own argument types, but HashLink
	 * calls the runtime function with its closures as `dynamic`.
	 */
	static inline function isReceiverQuery(native:IrNative):Bool
		return native.library == "haxeon_runtime" && native.symbol == IrScalarClosures.RECEIVER_QUERY;

	/**
	 * The native that reads a `SpanGet`'s element (HashLink's `span_get_*`), by its size and signedness and the type the
	 * value is held in. HashLink's x86-64 JIT reads a 32-bit or double element inline, as it does an array's.
	 */
	static function spanNative(body:IrBody, row:Int):{symbol:String, result:IrType} {
		var size = body.aux(row) >> 1, signed = body.aux(row) & 1 == 1, type = body.valueType(body.output(row));
		return switch size {
			case 1: {symbol: signed ? "span_get_i8" : "span_get_u8", result: IrType.I32};
			case 2: {symbol: signed ? "span_get_i16" : "span_get_u16", result: IrType.I32};
			case 4 if (type.match(F32)): {symbol: "span_get_f32", result: IrType.F32};
			case 4: {symbol: "span_get_i32", result: IrType.I32};
			case 8 if (type.match(F64)): {symbol: "span_get_f64", result: IrType.F64};
			case 8: {symbol: "span_get_i64", result: IrType.I64};
			default: throw new InternalError('Unsupported span element size $size');
		};
	}
}
