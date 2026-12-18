package compiler.ir.passes.values;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.passes.objects.IrTypeHashDispatch;
import compiler.ir.pipeline.IrDerivedHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;

/**
 * Select a boxed struct's declared equality at a Dynamic boundary. Per function (`IrFunctionPass`): a function's summary says
 * whether it calls `__dynamic_equal`, and the rewrite of one that does reads whether any struct registers (`REGISTERED`). The
 * dispatcher is derived (`IrDerivedHelpers`): it reads what it dispatches over (`DISPATCH`), so a session keeps last build's
 * while that prints the same.
 */
class IrValueDynamicDispatch extends IrFunctionPass {
	public static inline final STAGE = "value-dynamic-dispatch";

	static inline final EQUAL = "$value-dynamic-equal";

	/** The summary of a function that calls `__dynamic_equal`. */
	static inline final CALLS_EQUAL = 1;

	/** The program-wide fact: 1 when a struct registers a Dynamic equality, so `__dynamic_equal` calls the dispatcher. */
	static inline final REGISTERED = 0;

	/** The dispatcher's fact (`IrDerivedHelpers`): each requested struct, and the equality it calls or the failure it throws. */
	static inline final DISPATCH = 0;

	final objects:Array<IrObject>;
	final unreached:Null<Map<String, Bool>>;
	final createdClasses:Null<Map<String, Bool>>;
	/** Each struct a Dynamic equality can meet, in type order, with the equality it declares. */
	var requested:Array<IrValueDynamicRequest> = [];
	var needsEqual = false;
	var names:Null<IrFunctionIndex> = null;
	var objectsByName:Null<IrObjectTable> = null;

	static function isValueEquality(fn:IrFunction):Bool
		return switch fn.provides {
			case Serves(type, operation): !type.match(Enum(_))
				&& IrProviders.base(operation) == ProviderOperation.Equals;
			case None: false;
		};

	/** With `unreached` (the functions a plain build's walk did not reach) and `createdClasses`, only reached equality helpers and structs that can exist register; otherwise every one does. */
	final declarations:IrProgramIndex;

	final builder:Null<IrBodyBuilder>;
	final helpers:Null<IrDerivedHelpers>;
	final stageMemos:Null<IrStageMemos>;
	var cacheHit:Null<IrValueDynamicDispatchCache> = null;
	var pendingCache:Null<IrValueDynamicDispatchCache> = null;

	/** In a session `stageMemos` derives the dispatcher (`IrDerivedHelpers`) lazily; without, it is made. */
	public function new(declarations:IrProgramIndex, ?unreached:Map<String, Bool>, ?createdClasses:Map<String, Bool>,
			?builder:IrBodyBuilder, ?helpers:IrDerivedHelpers, ?stageMemos:IrStageMemos) {
		this.declarations = declarations;
		this.builder = builder;
		this.helpers = helpers;
		this.stageMemos = stageMemos;
		objects = declarations.objects();
		this.unreached = unreached;
		this.createdClasses = createdClasses;
	}

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		if (!fn.mayContain(IrOpcode.Call))
			return 0;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (callsEqual(body, row))
					return CALLS_EQUAL;
				row = body.nextRow(row);
			}
		}
		return 0;
	}

	static inline function callsEqual(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.symbol(row).name == "__dynamic_equal";

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		this.names = names;
		var memos = stageMemos,
			cache = memos != null && !memos.checks ? memos.valueDynamicDispatchCache.value(0) : null;
		if (cache != null && memos != null
			&& cache.functionsIn.length == functions.length
			&& IrWalkTables.sameObjectList(cache.objectsIn, objects)
			&& IrDeclarationEquality.sameNameSet(cache.unreached, unreached)
			&& IrDeclarationEquality.sameNameSet(cache.createdClasses, createdClasses)) {
			var ok = true, dirty:Null<Array<Int>> = null;
			for (i in 0...functions.length) {
				var fn = functions[i], prev = cache.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| summaries[i] != cache.summariesIn[i]
						|| !IrWalkTables.sameDeclaration(fn, prev)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				memos.valueDynamicDispatchCache.changeInPlace(0);
				if (dirty != null)
					for (idx in dirty)
						cache.functionsIn[idx] = functions[idx];
				requested = cache.requested;
				needsEqual = cache.needsEqual;
				cacheHit = cache;
				return;
			}
		}
		var values:Map<String, Bool> = [for (object in objects) if (object.isValue) object.name => true];
		var registeredValues:Map<String, Bool> = [];
		function valueType(type:IrType):Null<IrType> return switch type {
			case Nullable(inner): valueType(inner);
			case Obj(nameSym) if (values.exists(nameSym.name())): type;
			default: null;
		};
		// A request per equality a struct declares (`isValueEquality`; two source types can lower to one struct), or one with none,
		// for a struct only reflection boxes.
		var found:Array<IrValueDynamicRequest> = [];
		function register(type:IrType, equality:Null<String>):Void {
			var name = switch valueType(type) {
				case Obj(nameSym): var name = nameSym.name();
					name;
				default: throw new InternalError('Dynamic struct boundary "${IrTypeIdentity.text(type)}" has no value type');
			};
			found.push({type: Obj(SymbolTable.intern(name)), equality: equality});
			registeredValues.set(name, true);
		}
		// Reflection can box a field without a source-level conversion. Its requested
		// equality function still carries the concrete value type in its signature.
		for (fn in functions) if ((unreached == null || !unreached.exists(fn.name)) && isValueEquality(fn)
			&& fn.arguments.length == 2
			&& (switch fn.arguments[0].type {
				case Obj(nameSym): var name = nameSym.name();
					values.exists(name);
				default: false;
			}))
				register(fn.arguments[0].type, fn.name);
		for (index in 0...functions.length)
			if (summaries[index] == CALLS_EQUAL && (unreached == null || !unreached.exists(functions[index].name)))
				needsEqual = true;
		// A reflected value need not appear in any explicit Dynamic conversion.
		// Still reject equality for a nonconforming reflected struct.
		for (object in objects) if (object.isValue && !registeredValues.exists(object.name)
			&& (createdClasses == null || createdClasses.exists(object.name)))
			register(Obj(SymbolTable.intern(object.name)), null);
		// In type order; a struct's equalities in the order of their names, which only keeps the order fixed (the first is called).
		found.sort((a, b) -> {
			var order = Reflect.compare(IrTypeIdentity.text(a.type), IrTypeIdentity.text(b.type));
			return order != 0 ? order : Reflect.compare(a.equality ?? "", b.equality ?? "");
		});
		requested = found;
		if (memos != null && !memos.checks) {
			pendingCache = {
				objectsIn: objects.copy(),
				unreached: unreached,
				createdClasses: createdClasses,
				functionsIn: functions.copy(),
				summariesIn: summaries.copy(),
				requested: requested,
				needsEqual: needsEqual,
				hasEqualOut: false,
				generatedEqual: null,
				derivedSlot: -1
			};
			memos.valueDynamicDispatchCache.write(0, pendingCache);
		}
	}

	override public function fact(kind:Int, key:String):Int
		return requested.length > 0 ? 1 : 0;

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameFlag(requested.length > 0);

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary != CALLS_EQUAL || reader.read(REGISTERED, "") == 0)
			return fn;
		var body = fn.encodedBody().forEditing(IrBodyBuilder.worker());
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (callsEqual(body, row))
					body.setOperation(row, IrOpcode.Call, IrSymbol.of(EQUAL).id);
				row = body.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(body);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction> {
		var memos = stageMemos, cached = cacheHit;
		if (cached != null && cached.hasEqualOut && memos != null) {
			var equalFn = cached.generatedEqual;
			if (equalFn == null)
				return functions;
			if (cached.derivedSlot >= 0)
				memos.sharedStage("ir-derived", true).functions.hold(memos.database, cached.derivedSlot);
			memos.stageFacts.markStageLive(memos.database, STAGE + ":helpers");
			var result = functions.copy();
			result.push(equalFn);
			return result;
		}
		if (needsEqual && requested.length > 0 && names != null) {
			var helperSet = helpers ?? new IrDerivedHelpers(STAGE, memos, builder);
			helperSet.print = (_, _) -> [
				for (request in requested)
					'${IrTypeIdentity.text(request.type)} ${request.equality ?? "-"} ${declaredEquatable(request.type)}'
			].join("\n");
			// The array may be the one the stage was given.
			var result = functions.copy();
			var equalFn = helperSet.make(EQUAL, reader -> {
				reader.read(DISPATCH, "");
				dispatcher(requested, declaredEquatable);
			});
			result.push(equalFn);
			var pending = pendingCache;
			if (pending != null && memos != null && !memos.checks) {
				var derivedQueries = memos.sharedStage("ir-derived", true);
				pending.derivedSlot = derivedQueries.functions.slotOf(derivedQueries.sharedKey(STAGE,
					equalFn.symbol.functionKey()));
				pending.generatedEqual = equalFn;
				pending.hasEqualOut = true;
			}
			return result;
		}
		var pending = pendingCache;
		if (pending != null)
			pending.hasEqualOut = true;
		return functions;
	}

	function objectsMap():IrObjectTable {
		var known = objectsByName;
		if (known == null) {
			known = IrObjectTable.ofIndex(declarations);
			objectsByName = known;
		}
		return known;
	}

	/** A struct that declares Equatable has an equality provider; one that does not must still throw at run time when compared. */
	function declaredEquatable(type:IrType):Bool {
		var map = objectsMap();
		var current = switch type {
			case Obj(nameSym): var name = nameSym.name();
				map.get(name);
			default: null;
		};
		while (current != null) {
			if (current.interfaces.indexOf(StdlibNames.EQUATABLE) >= 0)
				return true;
			current = current.base == null ? null : map.get(current.base);
		}
		return false;
	}

	static function dispatcher(requested:Array<IrValueDynamicRequest>, declaredEquatable:IrType->Bool):IrFunction {
		var builder = new IrBuilder(), left = builder.argument("left", Dyn), right = builder.argument("right", Dyn);
		var byId:Map<Int, Array<IrValueDynamicRequest>> = [];
		for (request in requested) {
			var id = IrTypeIdentity.id(request.type), group = byId.get(id);
			if (group == null) byId.set(id, group = []);
			group.push(request);
		}
		var ids = [for (id in byId.keys()) id];
		var actual = builder.call("__dynamic_object_type_id", [left], I32),
			fallback = builder.createBlock(),
			returnFalse = builder.createBlock(),
			nonEquatable:Null<compiler.ir.IrBlockId> = null;
		IrTypeHashDispatch.emit(builder, actual, ids, id -> {
			// Every id is one of byId's.
			for (request in byId.get(id) ?? []) {
				var type = request.type,
					matched = builder.createBlock(),
					next = builder.createBlock(),
					equality = request.equality;
				builder.branch(builder.call("__std_is_exact_type", [left, builder.typeValue(type)], Bool), matched,
					next);
				builder.select(matched);
				if (equality != null) {
					var same = builder.createBlock();
					builder.branch(builder.call("__std_is_exact_type", [right, builder.typeValue(type)], Bool), same,
						returnFalse);
					builder.select(same);
					builder.returnValue(builder.call(equality, [
						builder.safeCast(left, type),
						builder.safeCast(right, type)
					], Bool));
				} else if (declaredEquatable(type)) {
					throw new InternalError('internal error: struct "${compiler.ir.IrTypeIdentity.text(type)}" declares Equatable but has no reached equality provider');
				} else {
					var failBlock = nonEquatable;
					if (failBlock == null) {
						failBlock = builder.createBlock();
						nonEquatable = failBlock;
					}
					builder.branch(builder.call("__std_is_exact_type", [right, builder.typeValue(type)], Bool),
						failBlock, returnFalse);
				}
				builder.select(next);
			}
			builder.jump(fallback);
		}, fallback);
		builder.select(returnFalse);
		builder.returnValue(builder.constBool(false));
		if (nonEquatable != null) {
			builder.select(nonEquatable);
			builder.throwValue(builder.toDyn(builder.constString("Struct value does not conform to Equatable")));
		}
		builder.select(fallback);
		builder.returnValue(builder.call("__dynamic_equal", [left, right], Bool));
		return builder.finish(EQUAL, Bool, GeneratedHelper);
	}
}

/** A struct a Dynamic equality can meet (`IrValueDynamicDispatch`): its type, and the equality it declares, or null for none. */
typedef IrValueDynamicRequest = {
	final type:IrType;
	final equality:Null<String>;
}
