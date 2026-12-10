package compiler.ir.gen;

import compiler.ir.model.IrInstructionBuilder.IrInstructions;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.names.IrReferenceIdentity;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.verify.IrVerifier;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.model.TypeKey;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.runtime.RuntimeType;
import compiler.types.typing.ValueEqualityGenerator;
import compiler.types.analysis.ControlFlow;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.ValueCopyLayout;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.ir.gen.IrSsaVariables.IrLocalTypes;
import compiler.ir.gen.IrSsaVariables.IrSsaScratch;
import compiler.ir.model.IrBlockId;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrObjectField;
import compiler.core.StdlibNames;

/** Resolved key and value types of a map operation being lowered. */
private typedef MapTypes = {
	final key:CompilerType;
	final value:CompilerType;
}

private typedef OptionalFieldPlace = {
	final owner:TypedExpression;
	final field:String;
	final path:Array<String>;
	@:optional final checkedDepth:Int;
}
private typedef ArrayValuePath = {
	final name:String;
	final type:CompilerType;
}
private typedef ArrayValuePlace = {
	final array:TypedExpression;
	final index:TypedExpression;
	final root:TypedExpression;
	final elementType:CompilerType;
	final path:Array<ArrayValuePath>;
}
private typedef CleanupRegion = {
	final body:Null<Array<TypedStatement>>;
	@:optional final typedBody:compiler.types.TypedBody;
	@:optional final stmtsStart:Int;
	@:optional final stmtsCount:Int;
	final span:compiler.core.Source.SourceSpan;
	final trapDepth:Int;
	final loopDepth:Int;
	final scopedDisposal:Bool;
}

/** What generating one function keeps while it goes: the open cleanup regions, the optional places its locals name, and the counters that keep its temporaries apart. */
private class FunctionScratch {
	static final EMPTY_STRINGS:Map<String, String> = [];
	static final EMPTY_CELLS:Map<TypedLocal, String> = [];

	public var cleanupRegions:Array<CleanupRegion> = [];
	public var loweringScopedDisposal = false;
	public final localOptionalPlaces = new haxe.ds.ObjectMap<TypedLocal, OptionalFieldPlace>();
	public final bodyLocalOptionalPlaces = new haxe.ds.ObjectMap<TypedLocal, compiler.ir.gen.IrBodyLowering.BodyOptionalFieldPlace>();
	public var hasOptionalPlaces = false;
	public var arrayValuePlaceSerial = 0;

	public var observableAccessSerial = 0;
	public var observableConstructorInitialization:Bool;
	public var valueConstructor:Null<String>;

	/** The function's locals kept in a cell, and its captures that are cells, with the cell's class (`TypedFunction`). */
	public var cells:Map<TypedLocal, String> = EMPTY_CELLS;

	public var cellCaptures:Map<String, String> = EMPTY_STRINGS;

	/** The locals derived from another local (its cell, a tuple subject's elements), one object per local and spelling. */
	final derivedLocals = new haxe.ds.ObjectMap<TypedLocal, Map<String, TypedLocal>>();
	var hasDerivedLocals = false;

	public function new(isConstructor:Bool)
		observableConstructorInitialization = isConstructor;

	/** Resets every scratch field for the next top-level function without reallocating the scratch object or maps. */
	public function reset(isConstructor:Bool):Void {
		cleanupRegions.truncate(0);
		loweringScopedDisposal = false;
		if (hasOptionalPlaces) {
			localOptionalPlaces.clear();
			bodyLocalOptionalPlaces.clear();
			hasOptionalPlaces = false;
		}
		arrayValuePlaceSerial = 0;
		observableAccessSerial = 0;
		observableConstructorInitialization = isConstructor;
		valueConstructor = null;
		cells = EMPTY_CELLS;
		cellCaptures = EMPTY_STRINGS;
		if (hasDerivedLocals) {
			derivedLocals.clear();
			hasDerivedLocals = false;
		}
	}

	/** Releases references held by the scratch after a top-level function finishes. */
	public function release():Void {
		cleanupRegions.truncate(0);
		valueConstructor = null;
		cells = EMPTY_CELLS;
		cellCaptures = EMPTY_STRINGS;
		if (hasOptionalPlaces) {
			localOptionalPlaces.clear();
			bodyLocalOptionalPlaces.clear();
			hasOptionalPlaces = false;
		}
		if (hasDerivedLocals) {
			derivedLocals.clear();
			hasDerivedLocals = false;
		}
	}

	/** The local spelt `text` that `base` derives, the same object each time it is asked for. */
	public function derivedLocal(base:TypedLocal, text:String):TypedLocal {
		var derived = derivedLocals.get(base);
		if (derived == null) {
			derivedLocals.set(base, derived = []);
			hasDerivedLocals = true;
		}
		var local = derived.get(text);
		if (local == null)
			derived.set(text, local = new TypedLocal(text));
		return local;
	}

	/** The local holding `local`'s cell, when `local` is kept in one (`cells`). */
	public inline function cellLocal(local:TypedLocal):TypedLocal
		return derivedLocal(local, '$' + 'cell:${local.text}');
}

/**
 * Lowers typed syntax to SSA IR; `IrLocalsBuilder` turns the reads and writes of locals into SSA values (`DIRECT_SSA.md`).
 * When lowering control flow, a block whose predecessors are not all known when it is selected (loop headers, continue
 * targets, do-while bodies, shared case bodies) must come from `createOpenBlock` and be sealed when its last edge is in;
 * a missed one is an internal error, a crash for users rather than a miscompile.
 */
@:allow(compiler.ir.gen.IrBodyLowering)
class IrGenerator {
	/** What a loop over a map throws when its body added a key or cleared the map (ADR 0029). */

	public final facts:ProgramFacts;

	/** The IR type of a loop's walk record over a map (ADR 0029). */
	static final MAP_WALK_TYPE:IrType = Abstract(RuntimeType.MAP_WALK);
	public final profile:TargetProfile;

	/** Working storage of the SSA construction, reused from one function to the next. */
	var ssaScratch = new IrSsaScratch();

	/**
	 * The program's objects by name, and those with a selected native layout (flat records copied as RawPtr aggregates); see
	 * `withObjects`. A function's field accesses read its classes' layouts from them (`IrLocalsBuilder.fieldGet`).
	 */
	var inlineValueObjects:Map<String, IrObject> = [];

	var flatValueObjects:Map<String, IrObject> = [];

	/**
	 * `facts.genericOwnerAlias` by type, "" for none: generation asks per map operation and per type it lowers. The generator's own,
	 * so the facts stay read-only while functions are lowered (ADR 0036).
	 */
	var ownerAliases = new compiler.semantic.SemanticTypeMap<String>();

	/** The state of the function being generated; a fresh one per function (see `generateBody`). */
	var scratch = new FunctionScratch(false);

	/** A worker-local clone sharing read-only `facts`, `profile`, and object maps with fresh per-worker scratch. */
	public function workerClone():IrGenerator {
		var clone = new IrGenerator(facts, profile);
		clone.inlineValueObjects = inlineValueObjects;
		clone.flatValueObjects = flatValueObjects;
		return clone;
	}

	/** Releases ephemeral lowering scratch once all functions have been generated; `facts` and `profile` stay intact. */
	public function releaseScratch():Void {
		ssaScratch = new IrSsaScratch();
		scratch = new FunctionScratch(false);
		ownerAliases = new compiler.semantic.SemanticTypeMap<String>();
	}

	/** A generator for a typed program, for callers that need one outside a build (tests, tools). */
	public static function forProgram(typed:TypedProgram, profile:TargetProfile):IrGenerator
		return new IrGenerator(ProgramFacts.of(typed), profile);

	/** A generator for one build: the facts of its program and the target it generates for. */
	public function new(facts:ProgramFacts, profile:TargetProfile, ?objects:Array<IrObject>) {
		this.facts = facts;
		this.profile = profile;
		if (objects != null)
			add(objects);
	}

	function add(objects:Array<IrObject>):Void
		for (object in objects) {
			inlineValueObjects.set(object.name, object);
			if (object.isValue && object.nativeLayout != null)
				flatValueObjects.set(object.name, object);
		}

	/**
	 * The same generator once the program's objects are known. Generating the objects (`IrProgramAssembler.objectsFrom`) needs a
	 * generator that has none yet; generating functions reads them, as input. Generation creates no objects of its own.
	 */
	public function withObjects(objects:Array<IrObject>):IrGenerator {
		var result = new IrGenerator(facts, profile, objects);
		return result;
	}

	/** The specialized owner the program's generic owner aliases name for `type`, spelling each distinct type once. */
	function ownerAlias(type:CompilerType):Null<String> {
		var known = ownerAliases.get(type);
		if (known == null) {
			known = facts.genericOwnerAlias(type) ?? "";
			ownerAliases.set(type, known);
		}
		return known == "" ? null : known;
	}

	/** The same generator with `objects` known besides its own: those a build makes once it has pruned (`publishKeptStructures`). */
	public function withObjectsAdded(objects:Array<IrObject>):IrGenerator {
		var result = new IrGenerator(facts, profile);
		for (name => object in inlineValueObjects)
			result.inlineValueObjects.set(name, object);
		for (name => object in flatValueObjects)
			result.flatValueObjects.set(name, object);
		result.add(objects);
		return result;
	}

	static inline final ObservableStateField:String = "$haxeonObservableState";

	/** Field bit in the flattened, declaration-ordered observable layout. */
	public function observableFieldBit(type:CompilerType, fieldName:String):Null<Int> {
		var className = switch type {
			case TInstance(NominalKind.Class, name, _): name;
			default: return null;
		};
		var fields = facts.observableFieldBits.get(className.name);
		return fields == null ? null : fields.get(fieldName);
	}

	function usesDeclaredEquality(type:CompilerType):Bool
		return switch type {
			case TNullable(element): usesDeclaredEquality(element);
			case TInstance(_, name, _): facts.equatableTypes.exists(name.name);
			default: false;
		};

	function isValueClassType(type:CompilerType):Bool
		return switch type {
			case TNullable(element): isValueClassType(element);
			case TInstance(_, name, _): facts.valueClasses.exists(name.name);
			default: false;
		};

	/** Whether `source` is an object type extending the object type `target`, so the conversion cannot fail. */
	function isUpcast(source:IrType, target:IrType):Bool {
		var targetName = switch target {
			case Obj(name): name;
			default: return false;
		};
		var current = switch source {
			case Obj(name): facts.classBases.get(name);
			default: return false;
		};
		while (current != null) {
			if (current == targetName)
				return true;
			current = facts.classBases.get(current);
		}
		return false;
	}

	/** Consume the source Map representation selected by the typer. */
	function isSpecializedMap(key:CompilerType, value:CompilerType):Bool
		return ownerAlias(TMap(key, value)) != null;

	function specializedMapOwner(key:CompilerType, value:CompilerType):String {
		var owner = ownerAlias(TMap(key, value));
		if (owner == null)
			throw new InternalError('Missing specialized generic map owner for $key -> $value');
		return owner;
	}

	/** Operands of a chain of string `+`, in evaluation order, with adjacent literals folded into one. */
	function collectStringConcatOperands(expression:TypedExpression, into:Array<TypedExpression>):Void {
		switch expression.expression {
			case TAdd(left, right) if ((switch (lowerType(expression.type)) {
				case Bytes: true;
				default: false;
			})): collectStringConcatOperands(left, into);
			collectStringConcatOperands(right, into);
			case TStringLiteral(text):
				var folded = false;
				if (into.length > 0) {
					var last = into[into.length - 1];
					switch last.expression {
						case TStringLiteral(previous):
							into[into.length - 1] = new TypedExpression(TStringLiteral(previous + text), last.type,
								last.span);
							folded = true;
						default:
					}
				}
				if (!folded)
					into.push(expression);
			default:
				into.push(expression);
		}
	}

	function lowerStringConcat(expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var leaves:Array<TypedExpression> = [];
		collectStringConcatOperands(expression, leaves);
		if (leaves.length == 1)
			return lowerExpression(leaves[0], builder, localTypes);
		var values = lowerOperands(leaves, builder, localTypes);
		var accumulated:IrValue = values[0], index = 1;
		while (index < values.length) {
			// A concat native takes at most 8 operands, one of which is the running result.
			var take = profile.nativeStringFastPaths ? Std.int(Math.min(values.length - index, 7)) : 1;
			var group:Array<IrValue> = [accumulated];
			for (offset in 0...take)
				group.push(values[index + offset]);
			index += take;
			accumulated = group.length == 2 ? builder.call("__string_concat", group,
				Bytes) : builder.call('__string_concat${group.length}', group, Bytes);
		}
		return accumulated;
	}

	/** `array.iterator()`, `map.keys()`, `map.values()` and `map.iterator()` iterate an array through the boxing runtime
	 * iterator; iterating the array directly with an index loop is equivalent and allocates nothing per element.
	 */
	function arrayIteratorSource(iterable:TypedExpression):TypedExpression {
		switch iterable.expression {
			case TCall("__iterator_new", [source]):
				var array = switch source.expression {
					case TToDynamic(inner): inner;
					default: source;
				};
				switch array.type {
					case TArray(_): return array;
					default:
				}
			default:
		}
		return iterable;
	}

	/** The Int or Float inside `Std.string(value)`'s boxing conversion, so it can be formatted without the box. */
	function stringifiedPrimitive(argument:TypedExpression):Null<TypedExpression> {
		return switch argument.expression {
			case TToDynamic(inner):
				switch inner.type {
					case TInt | TFloat: inner;
					default: null;
				}
			default: null;
		};
	}

	static function lastSeparator(value:String):Int {
		var index = value.length - 1;
		while (index >= 0 && value.charCodeAt(index) != 46)
			index--;
		return index;
	}

	public function generateFunction(fn:TypedFunction):IrFunction {
		try {
			var retention:compiler.ir.model.IrFunction.IrRetention = fn.isExposed == true ? Expose : fn.isKept == true
				? Keep : Reachable;
			var kind:compiler.ir.model.IrFunction.IrFunctionKind = switch fn.role {
				case UserFunction: Ordinary;
				case GenericFunction:
					var generic = fn.origin;
					if (generic == null)
						throw new InternalError('Generic specialization ${fn.name} names no generic function');
					GenericSpecialization(generic);
				case LambdaFunction: SourceLambda;
				case IterationFunction: IterationAdapter;
				case OtherFunction: GeneratedHelper;
				case DefaultArgumentsFunction: DefaultArgumentsEntry;
				// Two source types can lower to one IR type (every Int-like hash key is i32), so the semantic type stays in the row as detail.
				case ProviderFunction(type, operation):
					switch lowerType(type) {
						// The enum equality helpers keep the structured role the tag-storage passes read.
						case Enum(_) if (operation == ProviderOperation.Equals
							|| operation == ProviderOperation.ReflectEquals): EnumEquality(operation
							== ProviderOperation.ReflectEquals);
						case lowered: Provider(TypeKey.of(lowered),
							ProviderOperations.detailed(operation, compiler.semantic.SemanticSignature.type(type)));
					}
			};
			return generateBody(fn, kind, retention);
		} catch (error:InternalError) {
			throw new InternalError('IR generation failed for ${fn.name}: ${error.message}', error.span);
		}
	}

	/**
	 * Every function is generated with scratch state of its own (`FunctionScratch`): its IR must not depend on how many functions were
	 * generated before it, or a function generated again would never equal its earlier IR.
	 */
	/** Per-function scratch reused across top-level `generateBody` calls; nested calls allocate their own. */
	final reusableScratch = new FunctionScratch(false);
	var reusableScratchInUse = false;

	function generateBody(fn:TypedFunction, kind:compiler.ir.model.IrFunction.IrFunctionKind,
			retention:compiler.ir.model.IrFunction.IrRetention):IrFunction {
		var outer = scratch,
			usingReusable = !reusableScratchInUse;
		if (usingReusable) {
			reusableScratchInUse = true;
			reusableScratch.reset(fn.isConstructor);
			scratch = reusableScratch;
		} else
			scratch = new FunctionScratch(fn.isConstructor);
		var owner = fn.physicalOwner == null ? fn.owner : fn.physicalOwner;
		if (fn.isConstructor && owner != null && facts.valueClasses.exists(owner))
			scratch.valueConstructor = owner;
		scratch.cells = fn.cells;
		scratch.cellCaptures = fn.cellCaptures;
		try {
			var body = generateFunctionBody(fn, kind, retention);
			scratch = outer;
			if (usingReusable) {
				reusableScratch.release();
				reusableScratchInUse = false;
			}
			return body;
		} catch (error:haxe.Exception) {
			scratch = outer;
			if (usingReusable) {
				reusableScratch.release();
				reusableScratchInUse = false;
			}
			throw error;
		}
	}

	function generateFunctionBody(fn:TypedFunction, kind:compiler.ir.model.IrFunction.IrFunctionKind,
			retention:compiler.ir.model.IrFunction.IrRetention):IrFunction {
		var localTypes:IrLocalTypes = new IrLocalTypes(),
			builder = new IrLocalsBuilder(ssaScratch, localTypes, inlineValueObjects);
		// Arguments are defined at entry, before anything the body emits.
		var receiverType = implicitReceiverType(fn),
			hasCells = !compiler.core.Maps.isEmpty(fn.cells),
			passed:Null<Array<TypedLocal>> = hasCells ? [] : null;
		if (receiverType != null) {
			localTypes.set(TypedLocal.RECEIVER, receiverType);
			builder.argument(TypedLocal.RECEIVER, receiverType);
		}
		var units:Null<Array<TypedLocal>> = null;
		for (argument in fn.arguments) {
			var type = lowerType(argument.type), local = argument.local;
			localTypes.set(local, type);
			builder.debugLocal(local, fn.span, fn.span.end);
			// A `Void` parameter takes no argument (`VoidArguments`): the body reads it as the unit value.
			if (type.match(Void)) {
				if (units == null)
					units = [];
				units.push(local);
			} else {
				builder.argument(local, type);
				if (passed != null)
					passed.push(local);
			}
		}
		if (units != null)
			for (local in units)
				builder.store(local, builder.constVoid());
		if (scratch.valueConstructor != null) {
			var valueType:IrType = Obj(scratch.valueConstructor);
			localTypes.set(TypedLocal.RECEIVER, valueType);
			builder.store(TypedLocal.RECEIVER, builder.valueInit(scratch.valueConstructor));
		}
		if (passed != null)
			for (local => cellClass in fn.cells)
				if (passed.contains(local)) {
					var cell = builder.newObject(cellClass);
					localTypes.set(scratch.cellLocal(local), Obj(cellClass));
					builder.fieldSet(cell, "value", builder.load(local, localTypes.get(local)));
					builder.store(scratch.cellLocal(local), cell);
				}
		var body = fn.body;
		if (body != null)
			IrBodyLowering.lowerRoot(this, body, builder, localTypes, fn.span.end);
		else
			lowerStatements(fn.statements, builder, localTypes, fn.span.end);
		if (!builder.isTerminated()) {
			if (scratch.valueConstructor != null)
				builder.returnValue(builder.load(TypedLocal.RECEIVER, Obj(scratch.valueConstructor)));
			else if ((switch (lowerType(fn.result)) {
				case Void: true;
				default: false;
			}))
				builder.returnVoid();
			else
				throw new InternalError('Function ${fn.name} does not return on every path');
		}
		return builder.finish(fn.name,
			scratch.valueConstructor == null ? lowerResult(fn.result) : Obj(scratch.valueConstructor),
			kind, fn.isInline == true, retention);
	}

	function initializeLocal(local:TypedLocal, value:IrValue, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		localTypes.set(local, value.type);
		if (builder.isTerminated())
			return;
		builder.store(local, value);
		var cellClass = scratch.cells.get(local);
		if (cellClass != null) {
			var cell = builder.newObject(cellClass);
			builder.fieldSet(cell, "value", value);
			localTypes.set(scratch.cellLocal(local), Obj(cellClass));
			builder.store(scratch.cellLocal(local), cell);
		}
	}

	/** Protect the remaining statements from the registration point through block exit. */
	function lowerCleanupBody(body:Null<Array<TypedStatement>>, span:compiler.core.Source.SourceSpan,
			scopedDisposal:Bool, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			?typedBody:compiler.types.TypedBody, stmtsStart:Int = 0, stmtsCount:Int = 0):Void {
		var previous = scratch.loweringScopedDisposal;
		scratch.loweringScopedDisposal = scopedDisposal;
		try {
			if (typedBody != null)
				IrBodyLowering.lowerStmts(this, typedBody, stmtsStart, stmtsCount, builder, localTypes, span.end);
			else if (body != null)
				lowerStatements(body, builder, localTypes, span.end);
		} catch (error:haxe.Exception) {
			scratch.loweringScopedDisposal = previous;
			throw error;
		}
		scratch.loweringScopedDisposal = previous;
	}

	function lowerCleanupRegion(body:Array<TypedStatement>, remainder:Array<TypedStatement>,
			span:compiler.core.Source.SourceSpan, scopedDisposal:Bool,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes, scopeEnd:Int):Void {
		var handler = builder.createBlock(), after = builder.createBlock();
		builder.beginTry(handler, after);
		var region:CleanupRegion = {
			body: body,
			span: span,
			trapDepth: builder.trapDepth(),
			loopDepth: builder.loopContexts.length,
			scopedDisposal: scopedDisposal
		};
		scratch.cleanupRegions.push(region);
		lowerStatements(remainder, builder, localTypes, scopeEnd);
		scratch.cleanupRegions.pop();
		var continues = !builder.isTerminated();
		if (continues) {
			builder.endTry();
			lowerCleanupBody(body, span, scopedDisposal, builder, localTypes);
			continues = !builder.isTerminated();
			if (continues)
				builder.jump(after);
		} else
			builder.discardTry();

		// Preserve the original exception even when cleanup itself throws. The nested handler deliberately discards
		// that later failure and rethrows the original after every outer cleanup has had its turn.
		builder.select(handler);
		var primary = new TypedLocal('$' + 'cleanup-exception:${handler.id}');
		localTypes.set(primary, Dyn);
		builder.store(primary, builder.catchValue());
		var suppressed = builder.createBlock(),
			rethrow = builder.createBlock();
		builder.beginTry(suppressed, rethrow, true);
		lowerCleanupBody(body, span, scopedDisposal, builder, localTypes);
		if (builder.isTerminated())
			builder.discardTry();
		else {
			builder.endTry();
			builder.jump(rethrow);
		}
		builder.select(suppressed);
		builder.catchValue();
		builder.jump(rethrow);
		builder.select(rethrow);
		builder.rethrowValue(builder.load(primary, Dyn));
		builder.select(after);
		if (!continues)
			builder.markUnreachable();
	}

	/** Emit the applicable cleanups on a return or loop exit, closing only traps crossed by that exit. */
	function emitExitCleanups(builder:IrLocalsBuilder, localTypes:IrLocalTypes, loopDepth:Int,
			destinationTrapDepth:Int):Void {
		var original = scratch.cleanupRegions,
			depth = builder.trapDepth(),
			index = original.length;
		while (index > 0) {
			index--;
			var region = original[index];
			if (loopDepth > 0 && region.loopDepth < loopDepth)
				break;
			builder.closeTrapsBetween(depth, region.trapDepth - 1);
			depth = region.trapDepth - 1;
			scratch.cleanupRegions = original.slice(0, index);
			lowerCleanupBody(region.body, region.span, region.scopedDisposal, builder, localTypes, region.typedBody,
				region.stmtsStart ?? 0, region.stmtsCount ?? 0);
			if (builder.isTerminated())
				break;
		}
		scratch.cleanupRegions = original;
		if (!builder.isTerminated())
			builder.closeTrapsBetween(depth, destinationTrapDepth);
	}

	/**
	 * Whether `catchClause` catches every exception (`Dynamic` or `haxe.Exception`) and only uses its bound local in a final
	 * `throw local` statement, so `Exception.caught` wrapping can be skipped in favor of direct `rethrowValue`.
	 */
	static function isRethrowOnlyCatch(catchClause:compiler.types.TypedAst.TypedCatch):Bool {
		var catchesAll = switch catchClause.type {
			case TDynamic: true;
			case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
			default: false;
		};
		if (!catchesAll || catchClause.statements.length == 0)
			return false;
		var target = catchClause.local,
			last = catchClause.statements[catchClause.statements.length - 1];
		var rethrowsTarget = switch last {
			case TThrow(expr, _): isCatchLocalRef(expr, target);
			default: false;
		};
		if (!rethrowsTarget)
			return false;
		var used = false;
		var checkExpr:TypedExpression->Void = null, checkStmts:Array<TypedStatement>->Void = null;
		checkExpr = (expr:TypedExpression) -> {
			if (used)
				return;
			switch expr.expression {
				case TLocal(local) | TPostfixLocal(local, _) if (local == target):
					used = true;
					return;
				case TLambda(_, _, captures):
					for (capture in captures)
						switch capture.source {
							case CaptureLocal(local) | CaptureCellLocal(local, _) if (local == target):
								used = true;
								return;
							default:
						}
				default:
			}
			compiler.types.TypedChildren.ofExpression(expr.expression, checkExpr, checkStmts);
		};
		checkStmts = (list:Array<TypedStatement>) -> {
			for (stmt in list) {
				if (used)
					return;
				switch stmt {
					case TAssign(local, _, _) | TIncrement(local, _, _, _) if (local == target):
						used = true;
						return;
					default:
				}
				compiler.types.TypedChildren.ofStatement(stmt, checkExpr, checkStmts);
			}
		};
		for (index in 0...catchClause.statements.length - 1) {
			if (used)
				return false;
			checkStmts([catchClause.statements[index]]);
		}
		return !used;
	}

	static function isCatchLocalRef(expr:TypedExpression, target:TypedLocal):Bool
		return switch expr.expression {
			case TLocal(local): local == target;
			case TToDynamic(inner) | TCast(inner) | TAbiCast(inner): isCatchLocalRef(inner, target);
			default: false;
		};

	function lowerStatements(statements:Array<TypedStatement>, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			scopeEnd:Int):Void {
		var loops = builder.loopContexts;
		for (statementIndex in 0...statements.length) {
			var statement = statements[statementIndex];
			if (builder.isTerminated())
				break;
			builder.at(typedStatementSpan(statement));
			switch statement {
				case TDefer(body, span, scopedDisposal):
					lowerCleanupRegion(body, statements.slice(statementIndex + 1), span, scopedDisposal == true,
						builder, localTypes, scopeEnd);
					return;
				case TDeclare(local, type, span):
					localTypes.set(local, lowerType(type));
					builder.debugLocal(local, span, scopeEnd);
					var cellClass = scratch.cells.get(local);
					if (cellClass != null) {
						localTypes.set(scratch.cellLocal(local), Obj(cellClass));
						builder.store(scratch.cellLocal(local), builder.newObject(cellClass));
					}
				case TVar(local, initializer, span):
					builder.debugLocal(local, span, scopeEnd);
					var arrayPlace = switch initializer.expression {
						case TCall("$value.place", [inner]): arrayValuePlace(inner);
						default: null;
					};
					var place = switch initializer.expression {
						case TCall("$value.place", [inner]): optionalFieldPlace(inner);
						default: null;
					};
					if (arrayPlace != null && simpleArrayValuePath(arrayPlace)) {
						var inner = switch initializer.expression {
							case TCall(_, [value]): value;
							default: throw new InternalError("Invalid array place binding");
						};
						initializeLocal(local, lowerArrayValueReceiver(inner, arrayPlace, builder, localTypes), builder,
							localTypes);
					} else if (place == null)
						initializeLocal(local, lowerExpression(initializer, builder, localTypes), builder, localTypes);
					else {
						var owner = prepareOptionalFieldPlace(place, builder, localTypes),
							declaring = optionalFieldOwner(owner.type, place.field),
							receiver = builder.load(owner.local, owner.type);
						if (!sameIrType(owner.type, Obj(declaring)))
							receiver = builder.upcast(receiver, Obj(declaring));
						var getter = optionalPlaceGetter(place, declaring, lowerType(initializer.type));
						initializeLocal(local, builder.call(getter, [receiver], lowerType(initializer.type)), builder,
							localTypes);
						scratch.localOptionalPlaces.set(local, {
							owner: new TypedExpression(TLocal(owner.local), place.owner.type,
								place.owner.span),
							field: place.field,
							path: place.path,
							checkedDepth: place.path.length + 1
						});
						scratch.hasOptionalPlaces = true;
					}
				case TAssign(local, value, _):
					var loweredValue = lowerExpression(value, builder, localTypes),
						cellClass = scratch.cells.get(local);
					if (!builder.isTerminated())
						if (cellClass == null)
							builder.store(local, loweredValue);
						else
							builder.fieldSet(builder.load(scratch.cellLocal(local), Obj(cellClass)), "value",
								loweredValue);
				case TCapturedAssign(name, value, _):
					var owner = environmentType(localTypes, "Captured assignment", name),
						cellClass = captureCell(name);
					var loweredValue = lowerExpression(value, builder, localTypes);
					if (!builder.isTerminated()) {
						var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(cellClass));
						builder.fieldSet(cell, "value", loweredValue);
					}
				case TFieldAssign(object, name, value, _):
					var observableBit = observableFieldBit(object.type, name);
					if (isErasedGenericOwner(object.type) && observableBit == null) {
						var operands = lowerOperands([object, value], builder, localTypes, true);
						if (!builder.isTerminated()) {
							if ((switch (operands[0].type) {
								case Dyn: true;
								default: false;
							}))
								builder.call(erasedOwnerOperation(object.type, "set", name), operands, Void);
							else
								builder.fieldSet(operands[0], name, operands[1]);
						}
					} else if (observableBit != null) {
						var operands = lowerOperands([object, value], builder, localTypes);
						if (!builder.isTerminated()) {
							if (scratch.observableConstructorInitialization && isCurrentObject(object))
								builder.fieldSet(operands[0], name, operands[1]);
							else {
								var before = builder.fieldGet(operands[0], name, lowerType(value.type));
								lowerObservableFieldWrite(operands[0], name, observableBit, value.type, before,
									operands[1], builder, localTypes);
							}
						}
					} else {
						var arrayPlace = arrayValuePlace(object),
							projection = flatRawPointerProjection(object),
							optionalPlace = optionalFieldPlace(object),
							copy = optionalFieldCopy(value),
							targetOwner = optionalStoredFieldOwner(lowerType(object.type), name);
						if (arrayPlace != null && simpleArrayValuePath(arrayPlace)) {
							var operands = lowerOperands([arrayPlace.array, arrayPlace.index], builder, localTypes),
								arrayLocal =
									new TypedLocal('$' + 'array-value-place-array:${scratch.arrayValuePlaceSerial}'),
								indexLocal =
									new TypedLocal('$' + 'array-value-place-index:${scratch.arrayValuePlaceSerial}'),
								rootLocal =
									new TypedLocal('$' + 'array-value-place-value:${scratch.arrayValuePlaceSerial}'),
								rootObjectLocal =
									new TypedLocal('$' + 'array-value-place-object:${scratch.arrayValuePlaceSerial++}'),
								rootType = lowerType(arrayPlace.elementType),
								valueType = switch arrayPlace.elementType {
									case TNullable(inner): inner;
									default: arrayPlace.elementType;
								},
									rootClass = switch valueType {
								case TInstance(NominalKind.Class, className, _): className;
								default: throw new InternalError("Array value place requires a struct element");
							},
								rootObjectType = Obj(rootClass.name),
								rootCompilerType = valueType;
							localTypes.set(arrayLocal, operands[0].type);
							localTypes.set(indexLocal, operands[1].type);
							localTypes.set(rootLocal, rootType);
							localTypes.set(rootObjectLocal, rootObjectType);
							builder.store(arrayLocal, operands[0]);
							builder.store(indexLocal, operands[1]);
							var placeOrigin = builder.beginGenerated(ArrayValuePlaceReason);
							var rawRoot = elementGet(builder, builder.load(arrayLocal, operands[0].type),
								builder.load(indexLocal, operands[1].type), rootType);
							builder.restoreSource(placeOrigin);
							builder.store(rootLocal, rawRoot);
							switch rootType {
								case Nullable(_):
									var missing = builder.createBlock(),
										present = builder.createBlock();
									builder.branch(builder.equal(builder.load(rootLocal, rootType),
										builder.constNull(rootType)), missing, present);
									builder.select(missing);
									builder.throwValue(builder.toDyn(builder.constString("Null access")));
									builder.select(present);
									builder.store(rootObjectLocal,
										builder.safeCast(builder.load(rootLocal, rootType), rootObjectType));
								default:
									builder.store(rootObjectLocal, builder.load(rootLocal, rootType));
							}
							var replacement = new TypedExpression(TLocal(rootObjectLocal),
								rootCompilerType,
								arrayPlace.root.span),
								target = replaceArrayValueRoot(object, arrayPlace, replacement),
								receiver = lowerExpression(target, builder, localTypes),
								receiverLocal = new TypedLocal('$'
									+ 'array-value-place-receiver:${scratch.arrayValuePlaceSerial - 1}');
							localTypes.set(receiverLocal, receiver.type);
							builder.store(receiverLocal, receiver);
							var assigned = lowerExpression(value, builder, localTypes);
							if (!builder.isTerminated()) {
								builder.fieldSet(builder.load(receiverLocal, receiver.type), name, assigned);
								elementSet(builder, builder.load(arrayLocal, operands[0].type),
									builder.load(indexLocal, operands[1].type),
									sameIrType(rootType,
									rootObjectType) ? builder.load(rootObjectLocal,
									rootObjectType) : builder.toDyn(builder.load(rootObjectLocal, rootObjectType),
									rootType));
							}
						} else if (projection == null
							&& optionalPlace == null
							&& copy != null
							&& targetOwner != null
							&& sameIrType(lowerType(value.type), lowerType(copy.value.type))) {
							var sourceOwner = optionalStoredFieldOwner(lowerType(copy.owner.type), copy.field);
							if (sourceOwner != null
								&& optionalFieldPlace(copy.owner) == null
								&& flatRawPointerProjection(copy.owner) == null) {
								var operands = lowerOperands([object, copy.owner], builder, localTypes);
								if (!builder.isTerminated())
									builder.call(IrOptionalFieldStorage.copyName(targetOwner, name, sourceOwner,
										copy.field), operands, Void);
							} else {
								var operands = lowerOperands([object, value], builder, localTypes);
								if (!builder.isTerminated())
									builder.fieldSet(operands[0], name, operands[1]);
							}
						} else if (optionalPlace != null) {
							var owner = prepareOptionalFieldPlace(optionalPlace, builder, localTypes),
								assigned = lowerExpression(value, builder, localTypes);
							if (!builder.isTerminated()) {
								var path = optionalPlace.path.concat([name]),
									target = builder.load(owner.local, owner.type);
								if (isInlineAtomic(lowerType(value.type)))
									builder.fieldSet(target,
										IrInlineValueLayout.slotName(optionalPlace.field, path, false),
										assigned);
								else {
									var declaring = optionalFieldOwner(owner.type, optionalPlace.field);
									if (!sameIrType(owner.type, Obj(declaring)))
										target = builder.upcast(target, Obj(declaring));
									builder.call(IrOptionalFieldStorage.placeSetterName(declaring, optionalPlace.field,
										path), [
											target,
											assigned
										], Void);
								}
							}
						} else if (projection != null) {
							var field = flatFieldAtPath(projection.recordName, projection.path.concat([name])),
								layout = field.field.nativeLayout;
							if (layout == null)
								throw new InternalError('Missing Flat field layout for "${field.field.name}"');
							var operands = lowerOperands([projection.pointer, value], builder, localTypes);
							if (!builder.isTerminated()) {
								var address = flatFieldPointer(operands[0], field.offset, builder);
								if (layout.inlineRecord) {
									var nested = flatObjectName(field.field.type);
									if (nested == null)
										throw new InternalError('Flat inline field "${field.field.name}" has no Flat value type');
									lowerFlatValueStore(nested, address, operands[1], builder, []);
								} else {
									if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
										throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "${projection.recordName}"');
									builder.memoryStore(address, operands[1], layout.size);
								}
							}
						} else {
							var operands = lowerOperands([object, value], builder, localTypes);
							if (!builder.isTerminated())
								builder.fieldSet(operands[0], name, operands[1]);
						}
					}
				case TStaticFieldAssign(name, field, value, _):
					var loweredValue = lowerExpression(value, builder, localTypes);
					if (!builder.isTerminated())
						builder.globalSet(name + "." + field, loweredValue);
				case TIndexAssign(array, index, value, _):
					var operands = lowerOperands([array, index, value], builder, localTypes);
					if (!builder.isTerminated())
						elementSet(builder, operands[0], operands[1], operands[2]);
				case TMapAssign(map, key, value, _):
					var mapType = switch map.type {
						case TMap(keyType, valueType): {key: keyType, value: valueType};
						default: throw new InternalError("Map assignment requires a map value");
					};
					var operands = lowerOperands([map, key, value], builder, localTypes);
					if (!builder.isTerminated())
						lowerMapSet(builder, localTypes, operands[0], operands[1], operands[2], mapType.key,
							mapType.value);
				case TReturn(expression, _):
					var returnValue = lowerExpression(expression, builder, localTypes);
					if (!builder.isTerminated()) {
						// Cleanup can branch, so a CFG temporary from the return expression cannot be reused in its join block.
						var savedReturn:Null<TypedLocal> = null;
						if (scratch.cleanupRegions.length > 0) {
							savedReturn = new TypedLocal('$' + 'cleanup-return:${builder.currentBlock().id}');
							localTypes.set(savedReturn, returnValue.type);
							builder.store(savedReturn, returnValue);
						}
						emitExitCleanups(builder, localTypes, 0, 0);
						if (!builder.isTerminated())
							builder.returnValue(savedReturn == null ? returnValue : builder.load(savedReturn,
								returnValue.type));
					}
				case TReturnVoid(_):
					emitExitCleanups(builder, localTypes, 0, 0);
					if (!builder.isTerminated()) {
						if (scratch.valueConstructor == null)
							builder.returnVoid();
						else
							builder.returnValue(builder.load(TypedLocal.RECEIVER, Obj(scratch.valueConstructor)));
					}
				case TThrow(expression, _):
					builder.throwValue(builder.toDyn(lowerExpression(expression, builder, localTypes)));
				case TTry(tryBranch, catches, span):
					var catchBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.beginTry(catchBlock, afterBlock);
					lowerStatements(tryBranch, builder, localTypes, statementsScopeEnd(tryBranch, span.end));
					var tryActive = !builder.isTerminated();
					if (!tryActive)
						builder.discardTry();
					else {
						builder.endTry();
						builder.jump(afterBlock);
					}
					builder.select(catchBlock);
					var exception = builder.catchValue(),
						exceptionLocal = new TypedLocal('$' + 'exception:${catchBlock}'),
						catchActive = false,
						catchesEveryValue = false;
					var exceptionType:IrType = Dyn;
					localTypes.set(exceptionLocal, exceptionType);
					builder.store(exceptionLocal, exception);
					if (catches.length == 1 && isRethrowOnlyCatch(catches[0])) {
						// A single catch-all clause whose only use of the caught local is a final rethrow (`try { ... } catch (e) { cleanup(); throw e; }`,
						// e.g. `Locked.with`) does not need `Exception.caught` wrapping: run its cleanup and rethrow the original value directly.
						var catchClause = catches[0];
						if (catchClause.statements.length > 1)
							lowerStatements(catchClause.statements.slice(0, catchClause.statements.length - 1), builder,
								localTypes, catchClause.span.end);
						if (!builder.isTerminated())
							builder.rethrowValue(builder.load(exceptionLocal, Dyn));
						builder.select(afterBlock);
						if (!tryActive)
							builder.markUnreachable();
					} else {
						// What the catches test, made once from the thrown value: Exception.caught(thrown) for catches of
						// exceptions, and the value it unwraps to for catches of other types (TypedCatchSubject).
						var caughtLocal = new TypedLocal('$' + 'exception-caught:${catchBlock}'),
							unwrappedLocal = new TypedLocal('$' + 'exception-unwrapped:${catchBlock}'),
							madeCaught = false,
							madeUnwrapped = false;
						for (catchClause in catches)
							switch catchClause.subject {
								case Caught if (!madeCaught):
									madeCaught = true;
									localTypes.set(caughtLocal, Dyn);
									builder.store(caughtLocal,
										builder.toDyn(builder.call(StdlibNames.EXCEPTION_CAUGHT,
										[builder.load(exceptionLocal, Dyn)],
										lowerType(TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.EXCEPTION),
										[])))));
								case Unwrapped if (!madeUnwrapped):
									madeUnwrapped = true;
									localTypes.set(unwrappedLocal, Dyn);
									builder.store(unwrappedLocal,
										builder.call(StdlibNames.EXCEPTION_CAUGHT_VALUE,
										[builder.load(exceptionLocal, Dyn)], Dyn));
								default:
							}
						for (i in 0...catches.length) {
							var catchClause = catches[i],
								catchIrType = lowerType(catchClause.type),
								subjectLocal = switch catchClause.subject {
									case Thrown: exceptionLocal;
									case Caught: caughtLocal;
									case Unwrapped: unwrappedLocal;
								},
									nextDispatch:Null<IrBlockId> = null;
							// `catch (e:Dynamic)` and `catch (e:haxe.Exception)` catch every value.
							var catchesAll = switch catchClause.type {
								case TDynamic: true;
								case TInstance(_, name, _): name.name == StdlibNames.EXCEPTION;
								default: false;
							};
							if (!catchesAll) {
								var handlerBlock = builder.createBlock(),
									mismatchBlock = builder.createBlock();
								nextDispatch = mismatchBlock;
								builder.branch(builder.call("__exception_matches", [
									builder.load(subjectLocal, Dyn),
									builder.typeValue(catchIrType)
								], Bool),
									handlerBlock, mismatchBlock);
								builder.select(handlerBlock);
							} else
								catchesEveryValue = true;
							localTypes.set(catchClause.local, catchIrType);
							builder.debugLocal(catchClause.local, catchClause.span, catchClause.span.end);
							var caught = builder.load(subjectLocal, Dyn);
							initializeLocal(catchClause.local, (switch (catchClause.type) {
								case TDynamic: true;
								default: false;
							}) ? caught : builder.safeCast(caught, catchIrType), builder, localTypes);
							lowerStatements(catchClause.statements, builder, localTypes, catchClause.span.end);
							if (!builder.isTerminated()) {
								catchActive = true;
								builder.jump(afterBlock);
							}
							if (nextDispatch == null)
								break;
							builder.select(nextDispatch);
						}
						if (!catchesEveryValue && !builder.isTerminated())
							builder.rethrowValue(builder.load(exceptionLocal, Dyn));
						builder.select(afterBlock);
						if (!tryActive && !catchActive)
							builder.markUnreachable();
					}
				case TBreak(_):
					if (loops.length == 0)
						throw new InternalError("break outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					loop.breakUsed = true;
					builder.store(loop.breakFlag, builder.constBool(true));
					builder.jump(loop.continueBlock);
				case TContinue(_):
					if (loops.length == 0)
						throw new InternalError("continue outside loop");
					var loop = loops[loops.length - 1];
					emitExitCleanups(builder, localTypes, loops.length, loop.trapDepth);
					if (builder.isTerminated())
						break;
					builder.jump(loop.continueBlock);
				case TIncrement(local, valueType, delta, _) if (scratch.cells.exists(local)):
					var cell = builder.load(scratch.cellLocal(local), Obj(scratch.cells.get(local) ?? "")),
						value = builder.fieldGet(cell, "value", lowerType(valueType)),
						one = (switch (valueType) {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case TIncrement(local, _, delta, _):
					var type = localType(localTypes, local, "Missing increment local");
					var one = (switch (type) {
						case I32: true;
						default: false;
					}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.store(local, delta > 0 ? builder.add(builder.load(local, type),
						one) : builder.sub(builder.load(local, type), one));
				case TCapturedIncrement(name, valueType, delta, _):
					var owner = environmentType(localTypes, "Captured increment", name);
					var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(captureCell(name))),
						value = builder.fieldGet(cell, "value", lowerType(valueType)),
						one = (switch (valueType) {
							case TInt: true;
							default: false;
						}) ? builder.constInt(1) : builder.constFloat(1.0);
					builder.fieldSet(cell, "value", delta > 0 ? builder.add(value, one) : builder.sub(value, one));
				case TIf(condition, thenBranch, elseBranch, span) if (isBoolLiteral(condition)):
					// A bare block `{ ... }` is an `if (true)` without an `else`: only the branch that runs is lowered, so the
					// code after a block that returns stays unreachable.
					var taken = switch condition.expression {
						case TBoolLiteral(true): thenBranch;
						default: elseBranch;
					};
					lowerStatements(taken, builder, localTypes, statementsScopeEnd(taken, span.end));
				case TIf(condition, thenBranch, elseBranch, span):
					var thenBlock = builder.createBlock(),
						elseBlock = builder.createBlock();
					lowerBranch(condition, thenBlock, elseBlock, builder, localTypes);
					builder.select(thenBlock);
					lowerStatements(thenBranch, builder, localTypes, statementsScopeEnd(thenBranch, span.end));
					var thenActive = !builder.isTerminated(),
						thenExit = builder.currentBlock();
					builder.select(elseBlock);
					lowerStatements(elseBranch, builder, localTypes, statementsScopeEnd(elseBranch, span.end));
					var elseActive = !builder.isTerminated(),
						elseExit = builder.currentBlock(),
						joinBlock = builder.createBlock();
					if (thenActive)
						builder.jumpFrom(thenExit, joinBlock);
					if (elseActive)
						builder.jumpFrom(elseExit, joinBlock);
					if (thenActive || elseActive)
						builder.select(joinBlock);
				case TWhile(condition, body, span):
					var infinite = ControlFlow.isInfiniteLoop(condition, body);
					var breakFlag = builder.internalLocal('while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var conditionBlock = builder.createBlock(),
						checkBlock = builder.createOpenBlock(),
						bodyBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(conditionBlock);
					builder.select(checkBlock);
					lowerBranch(condition, bodyBlock, afterBlock, builder, localTypes);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(body, builder, localTypes, statementsScopeEnd(body, span.end));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					lowerLoopHeader(builder, span, conditionBlock, checkBlock, afterBlock, loop);
					builder.select(afterBlock);
					if (infinite)
						builder.markUnreachable();
				case TDoWhile(body, condition, span):
					// One copy of the body, entered first: body, then the condition block, which loops back or leaves. `break` and
					// `continue` jump to the condition block, as in the other loops, where the break flag is read first.
					var breakFlag = builder.internalLocal('do-while-break');
					localTypes.set(breakFlag, Bool);
					builder.store(breakFlag, builder.constBool(false));
					var bodyBlock = builder.createOpenBlock(),
						conditionBlock = builder.createBlock(),
						conditionCheck = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(bodyBlock);
					builder.select(bodyBlock);
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(body, builder, localTypes, statementsScopeEnd(body, span.end));
					loops.pop();
					if (!builder.isTerminated())
						builder.jump(conditionBlock);
					lowerLoopHeader(builder, span, conditionBlock, conditionCheck, afterBlock, loop);
					builder.select(conditionCheck);
					lowerBranch(condition, bodyBlock, afterBlock, builder, localTypes);
					builder.select(afterBlock);
				case TForIn(keyLocal, valueLocal, map, body, span) if (mapWalk(map) != null):
					lowerMapWalkLoop(keyLocal, valueLocal, mapWalk(map), body, span, builder,
						localTypes);
				case TForIn(itemLocal, _, sourceIterable, body, span):
					var item = itemLocal ?? throw new InternalError("A loop over items binds each item");
					var iterable = arrayIteratorSource(sourceIterable);
					var arrayLocal = builder.internalLocal('for-array'),
						indexLocal = builder.internalLocal('for-index'),
						breakFlag = builder.internalLocal('for-break'),
						iterator = switch iterable.type {
							case TIterator(_): true;
							default: false;
						};
					var arrayType:IrType = lowerType(iterable.type);
					var elementType = switch iterable.type {
						case TArray(element): lowerType(element);
						case TIterator(element): lowerType(element);
						case TRange: I32;
						default: throw new InternalError('For-in iterable is not an array');
					};
					// `a...b` counts directly instead of materializing an Array<Int>.
					var rangeEnd:Null<TypedExpression> = null,
						rangeEndLocal = builder.internalLocal('for-end');
					var rangeStart:Null<TypedExpression> = null;
					switch iterable.expression {
						case TRange(start, end):
							rangeStart = start;
							rangeEnd = end;
						default:
					}
					var counted = rangeEnd != null;
					if (!counted)
						localTypes.set(arrayLocal, arrayType);
					localTypes.set(indexLocal, I32);
					localTypes.set(breakFlag, Bool);
					localTypes.set(item, elementType);
					builder.debugLocal(item, span, statementsScopeEnd(body, span.end));
					if (counted) {
						localTypes.set(rangeEndLocal, I32);
						builder.store(indexLocal,
							builder.sub(lowerExpression(rangeStart, builder, localTypes), builder.constInt(1)));
						builder.store(rangeEndLocal, lowerExpression(rangeEnd, builder, localTypes));
					} else
						builder.store(arrayLocal, lowerExpression(iterable, builder, localTypes));
					if (!iterator && !counted)
						builder.store(indexLocal, builder.constInt(-1));
					builder.store(breakFlag, builder.constBool(false));
					var conditionBlock = builder.createBlock(),
						checkBlock = builder.createOpenBlock(),
						bodyBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					builder.jump(conditionBlock);
					builder.select(checkBlock);
					if (counted) {
						var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
						builder.store(indexLocal, indexValue);
						builder.branch(builder.less(indexValue, builder.load(rangeEndLocal, I32)), bodyBlock,
							afterBlock);
					} else if (iterator)
						builder.branch(builder.iteratorHasNext(builder.load(arrayLocal, arrayType)), bodyBlock,
							afterBlock);
					else {
						var indexValue = builder.add(builder.load(indexLocal, I32), builder.constInt(1));
						builder.store(indexLocal, indexValue);
						var arrayValue = builder.load(arrayLocal, arrayType);
						builder.branch(builder.less(indexValue, builder.arraySize(arrayValue)), bodyBlock, afterBlock);
					}
					builder.select(bodyBlock);
					if (counted)
						initializeLocal(item, builder.load(indexLocal, I32), builder, localTypes);
					else if (iterator) {
						var next = builder.iteratorNext(builder.load(arrayLocal, arrayType), elementType);
						initializeLocal(item, next, builder, localTypes);
					} else {
						var bodyArray = builder.load(arrayLocal, arrayType),
							bodyIndex = builder.load(indexLocal, I32);
						initializeLocal(item, elementGet(builder, bodyArray, bodyIndex, elementType), builder,
							localTypes);
					}
					var loop:IrLoopContext = {
						breakBlock: afterBlock,
						continueBlock: conditionBlock,
						breakFlag: breakFlag,
						trapDepth: builder.trapDepth(),
						breakUsed: false
					};
					loops.push(loop);
					lowerStatements(body, builder, localTypes, statementsScopeEnd(body, span.end));
					loops.pop();
					if (!builder.isTerminated()) {
						builder.jump(conditionBlock);
					}
					lowerLoopHeader(builder, span, conditionBlock, checkBlock, afterBlock, loop);
					builder.select(afterBlock);
				case TSwitch(expression, cases, defaultBranch, hasDefault, span):
					var switchLocal = builder.internalLocal('switch'),
						switchType = lowerType(expression.type),
						tuple = storeSwitchSubject(switchLocal, expression, builder, localTypes),
						exits:Array<IrBlockId> = [];
					// The arms of every case in order, one per pattern, and the case each belongs to.
					var arms = [for (switchCase in cases) for (arm in switchCase.arms) arm],
						caseOf = [for (index in 0...cases.length) for (_ in cases[index].arms) index];
					// A case's body is lowered once: with several patterns, in a block of its own the other patterns' arms jump to.
					var bodies:Array<Null<IrBlockId>> = [for (_ in cases) null];
					function lowerCaseBody(caseIndex:Int):Void {
						var shared = bodies[caseIndex], switchCase = cases[caseIndex];
						if (shared != null) {
							builder.jump(shared);
							return;
						}
						if (switchCase.arms.length > 1) {
							var block = builder.createOpenBlock();
							builder.jump(block);
							builder.select(block);
							bodies[caseIndex] = block;
						}
						lowerStatements(switchCase.statements, builder, localTypes, switchCase.arms[0].span.end);
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
					}
					var tablePlan = switchTablePlan(expression.type, arms, true);
					if (tablePlan != null) {
						// Arms that name constructors or integer constants: one jump table (`lowerTableSwitch`).
						var defaultBlock = builder.createBlock();
						lowerTableSwitch(tablePlan, arms, switchLocal, switchType,
							defaultBlock, true,
							builder, localTypes, armIndex -> lowerCaseBody(caseOf[armIndex]));
						builder.select(defaultBlock);
						if (!hasDefault && tablePlan.catchAll < 0 && isNullableEnumType(expression.type))
							throwUnmatchedNull(builder);
						else if (!hasDefault && (isEnumType(expression.type) || tablePlan.catchAll >= 0))
							builder.markUnreachable();
						else
							lowerStatements(defaultBranch, builder, localTypes,
								statementsScopeEnd(defaultBranch, span.end));
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
						if (exits.length > 0) {
							var joinBlock = builder.createBlock();
							for (exit in exits)
								builder.jumpFrom(exit, joinBlock);
							builder.select(joinBlock);
						}
					} else {
						var checkBlock = builder.currentBlock(), // An unguarded `case _:` or `case other:` matches every value, so nothing falls out of the arms.
							matchesEverything = false,
							nullAsFalse = readsNullAsFalse(expression.type, arms, hasDefault);
						for (armIndex in 0...arms.length) {
							var caseIndex = caseOf[armIndex], arm = arms[armIndex];
							if (arm.guard == null && arm.isCatchAll)
								matchesEverything = true;
							var matchBlock = builder.createBlock(),
								bodyBlock = arm.guard == null ? matchBlock : builder.createBlock(),
								nextBlock = builder.createBlock();
							if (arm.arrayPattern != null)
								lowerSwitchArrayPattern(arm.arrayPattern, switchLocal, switchType, tuple,
									armIndex,
									checkBlock, matchBlock, nextBlock, builder,
									localTypes);
							else if (tuple) {
								// `case _`, the one other tuple case.
								builder.select(checkBlock);
								builder.jump(matchBlock);
							} else {
								builder.select(checkBlock);
								var subjectValue = builder.load(switchLocal, switchType);
								if (isNullableEnumType(expression.type) && arm.constructorIndex >= 0) {
									var nonNullBlock = builder.createBlock();
									builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
										nextBlock,
										nonNullBlock);
									builder.select(nonNullBlock);
									subjectValue = builder.load(switchLocal, switchType);
								}
								var valueType = nullableSwitchValueType(expression.type),
									predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock(),
									boolPattern = boolLiteral(arm.value);
								if (valueType != null && !isNullExpression(arm.value)
									&& !arm.isCatchAll) {
									var nonNullBlock = builder.createBlock();
									// A null that reads as false matches `case false`; otherwise it matches no constant.
									builder.branch(builder.equal(subjectValue, builder.constNull(switchType)),
										nullAsFalse && boolPattern == false ? predicateBlock : nextBlock,
										nonNullBlock);
									builder.select(nonNullBlock);
									subjectValue = abiBoundaryCast(builder, builder.load(switchLocal, switchType),
										lowerType(valueType));
								}
								if (arm.isCatchAll)
									builder.jump(predicateBlock);
								else if (boolPattern != null)
									// `case true` and `case false` branch on the value itself.
									builder.branch(subjectValue, boolPattern ? predicateBlock : nextBlock,
										boolPattern ? nextBlock : predicateBlock);
								else {
									var switchValue = arm.constructorIndex >= 0
										&& isEnumType(expression.type) ? builder.enumIndex(subjectValue) : subjectValue;
									var caseValue = arm.constructorIndex >= 0
										? builder.constInt(arm.constructorIndex)
										: lowerExpression(arm.value,
										builder, localTypes);
									var matches = if (isNullExpression(arm.value)) builder.equal(switchValue,
										builder.constNull(switchType));
									else if ((switch (switchValue.type) {
										case Bytes: true;
										default: false;
									})) builder.call("__string_equal", [switchValue, caseValue], Bool);
									else builder.equal(switchValue, caseValue);
									builder.branch(matches, predicateBlock, nextBlock);
								}
								if (arm.predicates.length > 0)
									lowerEnumPredicates(switchLocal, switchType, arm.constructorIndex,
										arm.predicates, predicateBlock, matchBlock,
										nextBlock, builder, localTypes);
							}
							builder.select(matchBlock);
							var subjectBinding = arm.subjectBinding;
							if (subjectBinding != null) {
								localTypes.set(subjectBinding, switchType);
								initializeLocal(subjectBinding, builder.load(switchLocal, switchType), builder,
									localTypes);
								builder.debugLocal(subjectBinding, arm.span, arm.span.end);
							}
							if (arm.arrayPattern != null)
								lowerSwitchArrayPatternBindings(arm.arrayPattern, switchLocal, switchType, tuple,
									arm.span, builder, localTypes);
							else {
								if (arm.constructorIndex >= 0)
									for (binding in arm.bindings) {
										localTypes.set(binding.local, lowerType(binding.type));
										builder.debugLocal(binding.local, arm.span, arm.span.end);
									}
								for (binding in arm.bindings)
									initializeLocal(binding.local,
										lowerEnumBinding(builder, builder.load(switchLocal, switchType),
										arm.constructorIndex, binding), builder, localTypes);
							}
							var guard = arm.guard;
							if (guard != null) {
								builder.branch(lowerExpression(guard, builder, localTypes), bodyBlock, nextBlock);
								builder.select(bodyBlock);
							}
							lowerCaseBody(caseIndex);
							checkBlock = nextBlock;
						}
						builder.select(checkBlock);
						if (!hasDefault
							&& (tuple || nullReachesFallback(expression.type, nullAsFalse) && !matchesEverything))
							throwUnmatchedNull(builder);
						else if (!hasDefault && (isEnumType(expression.type) || isBoolType(expression.type)
							|| matchesEverything))
							builder.markUnreachable();
						else
							lowerStatements(defaultBranch, builder, localTypes,
								statementsScopeEnd(defaultBranch, span.end));
						if (!builder.isTerminated())
							exits.push(builder.currentBlock());
						if (exits.length > 0) {
							var joinBlock = builder.createBlock();
							for (exit in exits)
								builder.jumpFrom(exit, joinBlock);
							builder.select(joinBlock);
						}
					}
				case TExpression(expression, _):
					lowerExpression(expression, builder, localTypes);
					if ((switch (expression.type) {
						case TNever: true;
						default: false;
					}))
						builder.markUnreachable();
			}
		}
	}

	function isBoolLiteral(expression:TypedExpression):Bool
		return switch expression.expression {
			case TBoolLiteral(_): true;
			default: false;
		};

	function typedStatementSpan(statement:TypedStatement):compiler.core.Source.SourceSpan
		return switch statement {
			case TDeclare(_, _, span), TVar(_, _, span), TAssign(_, _, span), TCapturedAssign(_, _, span),
				TFieldAssign(_, _, _, span), TStaticFieldAssign(_, _, _, span), TIndexAssign(_, _, _, span),
				TMapAssign(_, _, _, span), TReturn(_, span),
				TReturnVoid(span), TThrow(_, span), TDefer(_, span, _), TTry(_, _, span), TIf(_, _, _, span),
				TWhile(_, _, span), TDoWhile(_, _, span),
				TForIn(_, _, _, _, span), TBreak(span), TContinue(span), TSwitch(_, _, _, _, span),
				TIncrement(_, _, _, span), TCapturedIncrement(_, _, _, span), TExpression(_, span):
				span;
		};

	function statementsScopeEnd(statements:Array<TypedStatement>, fallback:Int):Int
		return statements.length == 0 ? fallback : typedStatementSpan(statements[statements.length - 1]).end;

	static final EMPTY_VALUES:Array<IrValue> = [];

	function lowerOperands(expressions:Array<TypedExpression>, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			firstOwner:Bool = false):Array<IrValue> {
		if (expressions.length == 0)
			return EMPTY_VALUES;
		// An SSA value stays usable in every block its own block dominates, so each operand is kept as it is while the
		// next ones are lowered, whatever blocks they make.
		var values:Array<IrValue> = [];
		for (index in 0...expressions.length) {
			var expression = expressions[index],
				value = firstOwner
					&& index == 0 ? lowerOwnerReceiver(expression, builder, localTypes) : lowerExpression(expression,
					builder, localTypes);
			if (builder.isTerminated())
				return EMPTY_VALUES;
			values.push(value);
		}
		return values;
	}

	function lowerMapGet(builder:IrLocalsBuilder, localTypes:IrLocalTypes, map:IrValue, key:IrValue,
			keyType:CompilerType, valueType:CompilerType,
			?resultType:CompilerType):IrValue {
		if (isSpecializedMap(keyType, valueType)) {
			var nullable = lowerType(compiler.types.typing.CallResolver.nullableMapValue(valueType)),
				result = lowerSpecializedMapCall(builder, map, "get", [lowerMapKey(builder, key, keyType)], keyType,
					valueType, nullable),
				target = lowerType(resultType == null ? valueType : resultType);
			return abiBoundaryCast(builder, result, target);
		}
		var name = RuntimeType.requireMapName(keyType, valueType),
			target = lowerType(resultType == null ? valueType : resultType);
		if (RuntimeType.hasScalarValues(name))
			return lowerScalarMapGet(builder, localTypes, name, map, lowerMapKey(builder, key, keyType), target);
		var value = builder.call('__${name}_get', [map, lowerMapKey(builder, key, keyType)], Dyn);
		var box = mapValueBox(valueType);
		if (box == null)
			return abiBoundaryCast(builder, value, target);
		var storedLocal = new TypedLocal('$' + 'map-box:${value.id}'),
			resultLocal = new TypedLocal('$' + 'map-box-value:${value.id}'),
			presentBlock = builder.createBlock(),
			missingBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		localTypes.set(storedLocal, Dyn);
		localTypes.set(resultLocal, target);
		builder.store(storedLocal, value);
		builder.branch(builder.equal(builder.load(storedLocal, Dyn), builder.constNull(Dyn)), missingBlock,
			presentBlock);
		builder.select(missingBlock);
		builder.store(resultLocal, builder.constNull(target));
		builder.jump(afterBlock);
		builder.select(presentBlock);
		builder.store(resultLocal, unboxMapValue(builder, builder.load(storedLocal, Dyn), box, target));
		builder.jump(afterBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, target);
	}

	/**
	 * A lookup in a map of scalar values: the entry holding the key, then its value, so nothing is boxed. A missing key
	 * gives null, or zero for a target that cannot hold null. The result joins the two as a nullable scalar, which stays in
	 * presence/payload form where it does not escape (`IrNullableScalarFlow`).
	 */
	function lowerScalarMapGet(builder:IrLocalsBuilder, localTypes:IrLocalTypes, name:String, map:IrValue,
			key:IrValue, target:IrType):IrValue {
		var index = builder.call('__${name}_index', [map, key], I32),
			resultLocal = new TypedLocal('$' + 'map-value:${index.id}'),
			presentBlock = builder.createBlock(),
			missingBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		localTypes.set(resultLocal, target);
		builder.branch(builder.less(index, builder.constInt(0)), missingBlock, presentBlock);
		builder.select(missingBlock);
		builder.store(resultLocal, IrInstructions.zero(builder, target));
		builder.jump(afterBlock);
		builder.select(presentBlock);
		var payload = builder.call('__${name}_value', [map, index],
			lowerType(RuntimeType.mapValueType(name)));
		builder.store(resultLocal, abiBoundaryCast(builder, payload, target));
		builder.jump(afterBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, target);
	}

	function lowerMapSet(builder:IrLocalsBuilder, localTypes:IrLocalTypes, map:IrValue, key:IrValue,
			value:IrValue,
			keyType:CompilerType,
			valueType:CompilerType):IrValue {
		if (isSpecializedMap(keyType, valueType))
			return lowerSpecializedMapCall(builder, map, "set", [lowerMapKey(builder, key, keyType), value], keyType,
				valueType, Void);
		var name = RuntimeType.requireMapName(keyType, valueType);
		var stored = value;
		if (mapValueBox(valueType) != null)
			stored = boxMapValue(builder, value, valueType);
		else if (StringTools.endsWith(name, "_ref") && requiresDynamicBox(value.type))
			stored = abiBoundaryCast(builder, value, Dyn);
		return builder.call('__${name}_set', [map, lowerMapKey(builder, key, keyType), stored], Void);
	}

	function lowerSpecializedMapAllocation(builder:IrLocalsBuilder, key:CompilerType, value:CompilerType):IrValue {
		var owner = specializedMapOwner(key, value),
			map = builder.newObject(owner);
		builder.call(owner + ".new", [map], Void);
		return map;
	}

	function lowerMapAllocation(builder:IrLocalsBuilder, key:CompilerType, value:CompilerType, result:IrType):IrValue
		return isSpecializedMap(key, value) ? lowerSpecializedMapAllocation(builder, key, value)
			: builder.call(RuntimeType.mapNative(key, value, "alloc"), [], result);

	function lowerSpecializedMapCall(builder:IrLocalsBuilder, map:IrValue, operation:String, arguments:Array<IrValue>,
			key:CompilerType, value:CompilerType,
			result:IrType):IrValue {
		var owner = specializedMapOwner(key, value);
		// Collection lowering consumes snapshots, while ObjectMap.keys() returns an iterator.
		if (compiler.semantic.GeneratedNames.specializedFunction(owner)
			== compiler.semantic.GeneratedNames.ownerOrigin(StdlibNames.OBJECT_MAP))
			operation = switch operation {
				case "keys": "keyArray";
				case "values": "valueArray";
				default: operation;
			};
		return builder.call(owner + "." + operation, [map].concat(arguments), result);
	}

	/**
	 * True for a value class compiled as a HashLink struct, which has no `hl_type *` header. Such a value never passes
	 * through a checked cast from `Dyn`: the cast would read the header it does not have. Runtime storage that holds it
	 * as a reference hands back the stored pointer, which is typed directly (`lowerArrayNativeCall`), and storage that
	 * holds dynamic values boxes it (`mapValueBox`).
	 */
	function isHeaderlessValueClass(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isHeaderlessValueClass(representation);
			case TInstance(NominalKind.Class, name, _): profile.headerlessValueClasses
				&& facts.valueClasses.exists(name.name);
			default: false;
		};

	/**
	 * The box a map stores `valueType` entries in, or null when they are stored directly. A headerless value class can
	 * neither be boxed into the map runtime's dynamic value slot nor cast back from it, so each entry is stored as a
	 * one-element array of the value class instead.
	 */
	function mapValueBox(valueType:CompilerType):Null<CompilerType>
		return switch valueType {
			case TAbstract(_, _, representation): mapValueBox(representation);
			default: isHeaderlessValueClass(valueType) ? TArray(valueType) : null;
		};

	function boxMapValue(builder:IrLocalsBuilder, value:IrValue, valueType:CompilerType):IrValue {
		var element = switch mapValueBox(valueType) {
			case TArray(element): element;
			default: throw new InternalError('Map value ${valueType} is not boxed');
		};
		var box = lowerArrayAllocation(builder, element, builder.constInt(1));
		elementSet(builder, box, builder.constInt(0), value);
		return builder.toDyn(box);
	}

	function unboxMapValue(builder:IrLocalsBuilder, stored:IrValue, box:CompilerType, target:IrType):IrValue {
		var array = abiBoundaryCast(builder, stored, lowerType(box));
		var elementType = switch box {
			case TArray(element): lowerType(element);
			default: throw new InternalError('Map value box $box is not an array');
		};
		var value = elementGet(builder, array, builder.constInt(0), elementType);
		return sameIrType(value.type, target) ? value : abiBoundaryCast(builder, value, target);
	}

	function mapEnumName(type:CompilerType):Null<String>
		return switch type {
			case TAbstract(_, _, representation): mapEnumName(representation);
			case TInstance(NominalKind.Enum, name, _): name.name;
			default: null;
		};

	function requireMapEnumName(type:CompilerType):String
		return switch mapEnumName(type) {
			case null: throw new InternalError("Expected an enum map key");
			case name: name;
		};

	function isPayloadEnumKey(type:CompilerType):Bool {
		var name = mapEnumName(type);
		return name != null && facts.enumPayloadTypes.exists(name);
	}

	function lowerMapKey(builder:IrLocalsBuilder, key:IrValue, keyType:CompilerType):IrValue
		return mapEnumName(keyType) == null || isPayloadEnumKey(keyType) ? key : builder.enumIndex(key);

	/** The walk over a map that a loop or comprehension over it is (ADR 0029), or null for any other iterable. */
	function mapWalk(iterable:TypedExpression):Null<MapWalk>
		return switch iterable.type {
			case TMap(key, value): {map: iterable, key: key, value: value};
			default: null;
		};

	/**
	 * One operation of a walk over a map: the walk record and the end of the entries it starts from, the next entry
	 * position, the key or value there, and the map's size. A map class has them as methods. After the map moved its
	 * entries, every map's loop translates its position through the record and takes the record's successor with the
	 * runtime's walk record operations.
	 */
	function lowerMapWalkCall(builder:IrLocalsBuilder, walk:MapWalk, operation:String, arguments:Array<IrValue>,
			result:IrType):IrValue
		return lowerMapWalkCallByTypes(builder, walk.key, walk.value, operation, arguments, result);

	function lowerMapWalkCallByTypes(builder:IrLocalsBuilder, key:CompilerType, value:CompilerType, operation:String,
			arguments:Array<IrValue>, result:IrType):IrValue {
		switch operation {
			case "translate": return builder.call(RuntimeType.WALK_TRANSLATE, arguments, result);
			case "successor": return builder.call(RuntimeType.WALK_SUCCESSOR, arguments, result);
			default:
		}
		if (isSpecializedMap(key, value))
			return builder.call(specializedMapOwner(key, value) + "." + switch operation {
				case "walk": "walkRecord";
				case "end": "walkEnd";
				case "next": "walkNext";
				case "key": "walkKey";
				case "value": "walkValue";
				case "size": "size";
				default: throw new InternalError('Unknown map walk operation "$operation"');
			}, arguments, result);
		return builder.call(RuntimeType.mapNative(key, value, operation), arguments, result);
	}

	/** The key at an entry position of a walk, as the source sees it: an int-backed enum key becomes its constructor. */
	function lowerMapWalkKey(builder:IrLocalsBuilder, localTypes:IrLocalTypes, walk:MapWalk, map:IrValue,
			position:IrValue):IrValue
		return lowerMapWalkKeyByTypes(builder, localTypes, walk.key, walk.value, map, position);

	function lowerMapWalkKeyByTypes(builder:IrLocalsBuilder, localTypes:IrLocalTypes, keyType:CompilerType,
			valueType:CompilerType, map:IrValue, position:IrValue):IrValue {
		if (mapEnumName(keyType) == null || isPayloadEnumKey(keyType))
			return lowerMapWalkCallByTypes(builder, keyType, valueType, "key", [map, position],
				lowerArrayElement(keyType));
		var enumName = requireMapEnumName(keyType),
			runtimeName = compiler.types.typing.EnumRuntimeType.name(keyType),
			enumConstructorCount = facts.enumConstructorCounts.get(enumName);
		if (enumConstructorCount == null || enumConstructorCount == 0)
			throw new InternalError('Missing non-empty enum layout for map key "$enumName"');
		var sourceKeyType = lowerType(keyType),
			raw = lowerMapWalkCallByTypes(builder, keyType, valueType, "key", [map, position], I32),
			rawLocal = new TypedLocal('$' + 'map-walk-key-raw:${raw.id}'),
			keyLocal = new TypedLocal('$' + 'map-walk-key:${raw.id}'),
			joinBlock = builder.createBlock();
		localTypes.set(rawLocal, I32);
		localTypes.set(keyLocal, sourceKeyType);
		builder.store(rawLocal, raw);
		for (constructor in 0...enumConstructorCount) {
			var constructorBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(rawLocal, I32), builder.constInt(constructor)), constructorBlock,
				nextBlock);
			builder.select(constructorBlock);
			builder.store(keyLocal, builder.makeEnum(runtimeName, constructor, []));
			builder.jump(joinBlock);
			builder.select(nextBlock);
		}
		builder.markUnreachable();
		builder.select(joinBlock);
		return builder.load(keyLocal, sourceKeyType);
	}

	/** The value at an entry position of a walk. */
	function lowerMapWalkValue(builder:IrLocalsBuilder, walk:MapWalk, map:IrValue, position:IrValue):IrValue
		return lowerMapWalkValueByTypes(builder, walk.key, walk.value, map, position);

	function lowerMapWalkValueByTypes(builder:IrLocalsBuilder, keyType:CompilerType, valueType:CompilerType,
			map:IrValue, position:IrValue):IrValue {
		var target = lowerType(valueType);
		if (isSpecializedMap(keyType, valueType))
			return abiBoundaryCast(builder,
				lowerMapWalkCallByTypes(builder, keyType, valueType, "value", [map, position], target), target);
		var name = RuntimeType.requireMapName(keyType, valueType);
		if (StringTools.endsWith(name, "_ref")) {
			var stored = lowerMapWalkCallByTypes(builder, keyType, valueType, "value", [map, position], Dyn),
				box = mapValueBox(valueType);
			return box == null ? abiBoundaryCast(builder, stored, target) : unboxMapValue(builder, stored, box, target);
		}
		var payload = lowerMapWalkCallByTypes(builder, keyType, valueType, "value", [map, position],
			lowerType(RuntimeType.mapValueType(name)));
		return sameIrType(payload.type, target) ? payload : abiBoundaryCast(builder, payload, target);
	}

	/**
	 * Starts a walk over `walk.map`: stores the map, its walk record, the end of its entries and the first position to
	 * look at.
	 */
	function startMapWalk(walk:MapWalk, names:MapWalkLocals, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Void {
		startMapWalkValue(walk.key, walk.value, lowerType(walk.map.type), lowerExpression(walk.map, builder, localTypes),
			names, builder, localTypes);
	}

	function startMapWalkValue(keyType:CompilerType, valueType:CompilerType, mapType:IrType, mapValue:IrValue,
			names:MapWalkLocals, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		localTypes.set(names.map, mapType);
		localTypes.set(names.record, MAP_WALK_TYPE);
		localTypes.set(names.end, I32);
		localTypes.set(names.position, I32);
		localTypes.set(names.entry, I32);
		builder.store(names.map, mapValue);
		builder.store(names.record,
			lowerMapWalkCallByTypes(builder, keyType, valueType, "walk", [builder.load(names.map, mapType)],
				MAP_WALK_TYPE));
		builder.store(names.end,
			lowerMapWalkCallByTypes(builder, keyType, valueType, "end", [builder.load(names.map, mapType)], I32));
		builder.store(names.position, builder.constInt(0));
	}

	/**
	 * One step of a walk: finds the next live entry before the end and branches to `body` at it, or to `after` when none
	 * is left. When the map moved its entries since the walk took its record, the position and the end are translated
	 * through the record, the walk moves on to the record's successor, and the step looks again.
	 */
	function stepMapWalk(walk:MapWalk, names:MapWalkLocals, body:IrBlockId, after:IrBlockId,
			builder:IrLocalsBuilder):Void
		stepMapWalkByTypes(walk.key, walk.value, lowerType(walk.map.type), names, body, after, builder);

	function stepMapWalkByTypes(keyType:CompilerType, valueType:CompilerType, mapType:IrType, names:MapWalkLocals,
			body:IrBlockId, after:IrBlockId, builder:IrLocalsBuilder):Void {
		var lookBlock = builder.createOpenBlock(),
			foundBlock = builder.createBlock(),
			endedBlock = builder.createBlock(),
			movedBlock = builder.createBlock();
		builder.jump(lookBlock);
		builder.select(lookBlock);
		var entry = lowerMapWalkCallByTypes(builder, keyType, valueType, "next", [
			builder.load(names.map, mapType),
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.position, I32),
			builder.load(names.end, I32)
		], I32);
		builder.store(names.entry, entry);
		builder.branch(builder.less(entry, builder.constInt(0)), endedBlock, foundBlock);
		builder.select(foundBlock);
		builder.store(names.position, builder.add(builder.load(names.entry, I32), builder.constInt(1)));
		builder.jump(body);
		builder.select(endedBlock);
		builder.branch(builder.equal(builder.load(names.entry, I32), builder.constInt(-1)), after, movedBlock);
		builder.select(movedBlock);
		builder.store(names.position, lowerMapWalkCallByTypes(builder, keyType, valueType, "translate", [
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.position, I32)
		], I32));
		builder.store(names.end, lowerMapWalkCallByTypes(builder, keyType, valueType, "translate", [
			builder.load(names.record, MAP_WALK_TYPE),
			builder.load(names.end, I32)
		], I32));
		builder.store(names.record,
			lowerMapWalkCallByTypes(builder, keyType, valueType, "successor",
				[builder.load(names.record, MAP_WALK_TYPE)], MAP_WALK_TYPE));
		builder.jump(lookBlock);
		builder.seal(lookBlock);
	}

	/** Binds the key and the value a walk's loop binds at the current entry. */
	function bindMapWalkEntry(walk:MapWalk, names:MapWalkLocals, keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void
		bindMapWalkEntryByTypes(walk.key, walk.value, lowerType(walk.map.type), names, keyLocal, valueLocal, builder,
			localTypes);

	function bindMapWalkEntryByTypes(keyType:CompilerType, valueType:CompilerType, mapType:IrType, names:MapWalkLocals,
			keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Void {
		if (keyLocal != null)
			initializeLocal(keyLocal,
				lowerMapWalkKeyByTypes(builder, localTypes, keyType, valueType, builder.load(names.map, mapType),
				builder.load(names.entry, I32)),
				builder, localTypes);
		if (valueLocal != null)
			initializeLocal(valueLocal,
				lowerMapWalkValueByTypes(builder, keyType, valueType, builder.load(names.map, mapType),
				builder.load(names.entry, I32)),
				builder, localTypes);
	}

	function mapWalkNames(builder:IrLocalsBuilder):MapWalkLocals
		return {
			map: builder.internalLocal('walk-map'),
			record: builder.internalLocal('walk-record'),
			end: builder.internalLocal('walk-end'),
			position: builder.internalLocal('walk-position'),
			entry: builder.internalLocal('walk-entry')
		};

	/**
	 * A loop over a map, walking its entries in place in insertion order (ADR 0029). The body may change the map: a key
	 * removed before the loop reaches it is skipped, a key added is not visited, and a clear ends the loop.
	 */
	function lowerMapWalkLoop(keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, walk:MapWalk,
			body:Array<TypedStatement>,
			span:compiler.core.Source.SourceSpan, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		var names = mapWalkNames(builder),
			breakFlag = builder.internalLocal('for-break'),
			scopeEnd = statementsScopeEnd(body, span.end);
		localTypes.set(breakFlag, Bool);
		if (keyLocal != null) {
			localTypes.set(keyLocal, lowerType(walk.key));
			builder.debugLocal(keyLocal, span, scopeEnd);
		}
		if (valueLocal != null) {
			localTypes.set(valueLocal, lowerType(walk.value));
			builder.debugLocal(valueLocal, span, scopeEnd);
		}
		startMapWalk(walk, names, builder, localTypes);
		builder.store(breakFlag, builder.constBool(false));
		var conditionBlock = builder.createBlock(),
			checkBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(checkBlock);
		stepMapWalk(walk, names, bodyBlock, afterBlock, builder);
		builder.select(bodyBlock);
		bindMapWalkEntry(walk, names, keyLocal, valueLocal, builder, localTypes);
		var loop:IrLoopContext = {
			breakBlock: afterBlock,
			continueBlock: conditionBlock,
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
		builder.loopContexts.push(loop);
		lowerStatements(body, builder, localTypes, scopeEnd);
		builder.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(conditionBlock);
		lowerLoopHeader(builder, span, conditionBlock, checkBlock, afterBlock, loop);
		builder.select(afterBlock);
	}

	/** Convert an int-backed enum key array back to source-level enum values. */
	function lowerMapKeys(builder:IrLocalsBuilder, localTypes:IrLocalTypes, map:IrValue, keyType:CompilerType,
			valueType:CompilerType):IrValue {
		var specialized = isSpecializedMap(keyType, valueType),
			nativeKeyArrayType:IrType = Array(I32),
			sourceKeyArrayType:IrType = Array(lowerArrayElement(keyType));
		if (mapEnumName(keyType) == null || isPayloadEnumKey(keyType))
			return specialized ? lowerSpecializedMapCall(builder, map, "keys", [], keyType, valueType,
				sourceKeyArrayType) : builder.call(RuntimeType.mapNative(keyType, valueType, "keys"), [map],
				sourceKeyArrayType);

		var enumName = requireMapEnumName(keyType),
			runtimeName = compiler.types.typing.EnumRuntimeType.name(keyType),
			enumConstructorCount = facts.enumConstructorCounts.get(enumName);
		if (enumConstructorCount == null || enumConstructorCount == 0)
			throw new InternalError('Missing non-empty enum layout for map key "$enumName"');
		var sourceKeyType = lowerType(keyType),
			rawArray = specialized ? lowerSpecializedMapCall(builder, map, "keys", [], keyType, valueType,
				nativeKeyArrayType) : builder.call(RuntimeType.mapNative(keyType, valueType, "keys"), [map],
				nativeKeyArrayType),
			rawLocal = new TypedLocal('$' + 'map-enum-keys-raw:${rawArray.id}'),
			resultLocal = new TypedLocal('$' + 'map-enum-keys-result:${rawArray.id}'),
			indexLocal = new TypedLocal('$' + 'map-enum-keys-index:${rawArray.id}'),
			rawKeyLocal = new TypedLocal('$' + 'map-enum-key-raw:${rawArray.id}');
		localTypes.set(rawLocal, nativeKeyArrayType);
		localTypes.set(resultLocal, sourceKeyArrayType);
		localTypes.set(indexLocal, I32);
		localTypes.set(rawKeyLocal, I32);
		builder.store(rawLocal, rawArray);
		builder.store(resultLocal,
			lowerArrayAllocation(builder, keyType, builder.arraySize(builder.load(rawLocal, nativeKeyArrayType))));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(rawLocal, nativeKeyArrayType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var index = builder.load(indexLocal, I32),
			enumKeyLocal = new TypedLocal('$' + 'map-enum-key:${rawArray.id}'),
			enumJoinBlock = builder.createBlock(),
			nextCheckBlock = bodyBlock;
		localTypes.set(enumKeyLocal, sourceKeyType);
		builder.store(rawKeyLocal, builder.arrayGet(builder.load(rawLocal, nativeKeyArrayType), index, I32));
		for (constructor in 0...enumConstructorCount) {
			builder.select(nextCheckBlock);
			var constructorBlock = builder.createBlock(),
				nextBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(rawKeyLocal, I32), builder.constInt(constructor)),
				constructorBlock, nextBlock);
			builder.select(constructorBlock);
			builder.store(enumKeyLocal, builder.makeEnum(runtimeName, constructor, []));
			builder.jump(enumJoinBlock);
			nextCheckBlock = nextBlock;
		}
		builder.select(nextCheckBlock);
		builder.markUnreachable();
		builder.select(enumJoinBlock);
		var resultIndex = builder.load(indexLocal, I32);
		builder.arraySet(builder.load(resultLocal, sourceKeyArrayType), resultIndex,
			builder.load(enumKeyLocal, sourceKeyType));
		builder.store(indexLocal, builder.add(resultIndex, builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
		return builder.load(resultLocal, sourceKeyArrayType);
	}

	/**
	 * Values whose HashLink representation does not begin with an `hl_type *`
	 * must be boxed before crossing a native `_DYN` parameter. GC-managed
	 * references already have the dynamic header and must retain their identity.
	 */
	function requiresDynamicBox(type:IrType):Bool
		return switch type {
			case Abstract(_), Bytes, ManagedBytes, TypeRef, Iterator(_): true;
			default: false;
		};

	function referenceCastType(type:IrType):Bool
		return switch type {
			case Obj(_), Virtual(_), Function(_, _), Array(_), Abstract(_), ManagedBytes: true;
			default: false;
		};

	function checkedCast(builder:IrLocalsBuilder, value:IrValue, target:IrType):IrValue {
		var casted = builder.safeCast(value, target);
		return switch target {
			case Array(Dyn), Array(Nullable(_)): casted;
			case Array(element) if (profile.nativeArrayChecks):
				var checked = builder.call("__array_check_cast", [
					builder.safeCast(builder.toDyn(casted), Array(Dyn)),
					builder.typeValue(element)
				], Array(Dyn));
				builder.safeCast(builder.toDyn(checked), target);
			default: casted;
		};
	}

	/**
	 * A `Null` of the sized integer type `width` as a Dynamic: null, or a box of its width, as the sized value boxes (ADR
	 * 0024 decision 5). Its own box is its compute type's.
	 */
	function boxNullableSized(value:IrValue, width:IrType, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var result = builder.internalLocal('sized-box');
		localTypes.set(result, Dyn);
		builder.store(result, builder.constNull(Dyn));
		var present = builder.createBlock(), after = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(value.type)), after, present);
		builder.select(present);
		builder.store(result, IrInstructions.toDynSized(builder, abiBoundaryCast(builder, value,
			IrTypeTools.valueType(width)), width));
		builder.jump(after);
		builder.select(after);
		return builder.load(result, Dyn);
	}

	function abiBoundaryCast(builder:IrLocalsBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		if ((switch (target) {
			case Dyn: true;
			default: false;
		}))
			return builder.toDyn(value);
		var nullableTarget = IrTypeTools.nullableElement(target);
		if (nullableTarget != null) {
			// A primitive boxes straight into its nullable type; any other dynamic value is cast, which converts a box of
			// another kind, so that a Null<Int> holds an Int box or null.
			if (sameIrType(value.type, nullableTarget))
				return builder.toDyn(value, target);
			return builder.safeCast(IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
		}
		if (IrTypeTools.isDynamic(value.type))
			return checkedCast(builder, value, target);
		if (referenceCastType(value.type) && referenceCastType(target))
			return checkedCast(builder, builder.toDyn(value), target);
		throw new InternalError('Unsupported ABI boundary cast from ${value.type} to $target');
	}

	function referenceResultCast(builder:IrLocalsBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		return abiBoundaryCast(builder, IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
	}

	function sameIrType(left:IrType, right:IrType):Bool
		return switch left {
			case Obj(name): switch right {
					case Obj(other): name == other;
					default: false;
				};
			case Enum(name): switch right {
					case Enum(other): name == other;
					default: false;
				};
			case Abstract(name): switch right {
					case Abstract(other): name == other;
					default: false;
				};
			case Virtual(name): switch right {
					case Virtual(other): name == other;
					default: false;
				};
			case Nullable(element): switch right {
					case Nullable(other): sameIrType(element, other);
					default: false;
				};
			case Array(element): switch right {
					case Array(other): sameIrType(element, other);
					default: false;
				};
			case Iterator(element): switch right {
					case Iterator(other): sameIrType(element, other);
					default: false;
				};
			case Function(arguments, result): switch right {
					case Function(otherArguments, otherResult):
						if (arguments.length != otherArguments.length || !sameIrType(result, otherResult)) false;
						else {
							var same = true;
							for (index in 0...arguments.length)
								if (!sameIrType(arguments[index], otherArguments[index]))
									same = false;
							same;
						}
					default: false;
				};
			default: IrTypeIdentity.same(left, right);
		};

	function flatValueObjectName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class, name, []) if (flatValueObjects.exists(name.name)): name.name;
			case TAbstract(_, _, representation): flatValueObjectName(representation);
			case _: null;
		};

	function flatObjectName(type:IrType):Null<String>
		return switch type {
			case Obj(name) if (flatValueObjects.exists(name)): name;
			case _: null;
		};

	function flatRawPointerProjection(expression:TypedExpression):Null<{
		pointer:TypedExpression,
		recordName:String,
		path:Array<String>
	}> {
		return switch expression.expression {
			case TCall("$rawptr.ref.flat", [pointer]):
				var recordName = flatValueObjectName(expression.type);
				recordName == null ? null : {pointer: pointer, recordName: recordName, path: []};
			case TField(object, name):
				var projection = flatRawPointerProjection(object);
				projection == null ? null : {
					pointer: projection.pointer,
					recordName: projection.recordName,
					path: projection.path.concat([name])
				};
			case TCast(inner), TAbiCast(inner): flatRawPointerProjection(inner);
			case _: null;
		};
	}

	/** Find a field place inside a nullable value field without materializing an independent value copy. */
	function optionalFieldPlace(expression:TypedExpression):Null<OptionalFieldPlace> {
		return switch expression.expression {
			case TLocal(local) if (scratch.localOptionalPlaces.exists(local))
				: scratch.localOptionalPlaces.get(local);
			case TLocal(local) if (scratch.cells.exists(local) && expression.storageType != null
				&& isNullableValueType(expression.storageType)):
				optionalCellPlace(local, scratch.cells.get(local) ?? "", false, expression.span);
			case TCaptured(name) if (scratch.cellCaptures.exists(name) && expression.storageType != null
				&& isNullableValueType(expression.storageType)):
				optionalCellPlace(new TypedLocal(name), captureCell(name), true, expression.span);
			case TCall("$value.place", [inner]): optionalFieldPlace(inner);
			case TCast(inner), TAbiCast(inner):
				switch inner.expression {
					case TLocal(local) if (scratch.cells.exists(local) && isNullableValueType(inner.type)):
						optionalCellPlace(local, scratch.cells.get(local) ?? "", false, inner.span);
					case TCaptured(name) if (scratch.cellCaptures.exists(name) && isNullableValueType(inner.type)):
						optionalCellPlace(new TypedLocal(name), captureCell(name), true, inner.span);
					case TField(owner, field) if (isNullableValueType(inner.type)):
						var parent = optionalFieldPlace(owner);
						parent == null ? {
							owner: owner, field: field, path: []
						} : {
							owner: parent.owner,
							field: parent.field,
							path: parent.path.concat([field]),
							checkedDepth: parent.checkedDepth
						};
					default: optionalFieldPlace(inner);
				}
			case TField(parent, field) if (isValueType(expression.type) || isNullableValueType(expression.type)):
				var place = optionalFieldPlace(parent);
				place == null ? null : {
					owner: place.owner,
					field: place.field,
					path: place.path.concat([field]),
					checkedDepth: place.checkedDepth
				};
			default: null;
		};
	}

	/** A nested value reached from an array slot needs the changed value written back to that slot. */
	function arrayValuePlace(expression:TypedExpression):Null<ArrayValuePlace>
		return switch expression.expression {
			case TIndex(array, index): var element = switch array.type {
					case TArray(value): value;
					default: null;
				};
				element != null && (isValueType(element) || isNullableValueType(element)) ? {
					array: array,
					index: index,
					root: expression,
					elementType: element,
					path: []
				} : null;
			case TField(parent, field) if (isValueType(expression.type)):
				var parentPlace = arrayValuePlace(parent);
				parentPlace == null ? null : {
					array: parentPlace.array,
					index: parentPlace.index,
					root: parentPlace.root,
					elementType: parentPlace.elementType,
					path: parentPlace.path.concat([
						{
							name: field,
							type: expression.type
						}
					])
				};
			case TCast(inner), TAbiCast(inner): arrayValuePlace(inner);
			case TCall("$value.place", [inner]): arrayValuePlace(inner);
			default: null;
		};

	function simpleArrayValuePath(place:ArrayValuePlace):Bool {
		for (part in place.path) {
			var valid = switch part.type {
				case TInstance(NominalKind.Class, name, _): facts.valueClasses.exists(name.name);
				default: false;
			};
			if (!valid)
				return false;
		}
		return switch place.elementType {
			case TNullable(TInstance(NominalKind.Class, name, _)),
				TInstance(NominalKind.Class, name, _): facts.valueClasses.exists(name.name);
			default: false;
		};
	}

	function replaceArrayValueRoot(expression:TypedExpression, place:ArrayValuePlace,
			replacement:TypedExpression):TypedExpression
		return switch expression.expression {
			case TIndex(array, index) if (array == place.array && index == place.index): replacement;
			case TField(parent, field): new TypedExpression(TField(replaceArrayValueRoot(parent, place, replacement),
				field), expression.type, expression.span);
			case TCast(inner): new TypedExpression(TCast(replaceArrayValueRoot(inner, place, replacement)),
				expression.type, expression.span);
			case TAbiCast(inner): new TypedExpression(TAbiCast(replaceArrayValueRoot(inner, place, replacement)),
				expression.type, expression.span);
			case TCall("$value.place",
				[inner]): new TypedExpression(TCall("$value.place", [replaceArrayValueRoot(inner, place, replacement)]),
				expression.type, expression.span);
			default: expression;
		};

	/** Evaluate an array-backed receiver once and keep its root marked as a writable place. */
	function lowerArrayValueReceiver(expression:TypedExpression, place:ArrayValuePlace, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var operands = lowerOperands([place.array, place.index], builder, localTypes),
			rootType = lowerType(place.elementType),
			valueType = switch place.elementType {
				case TNullable(inner): inner;
				default: place.elementType;
			},
				rootLocal = new TypedLocal('$' + 'array-place-binding:${scratch.arrayValuePlaceSerial++}');
		var previous = builder.beginGenerated(ArrayValuePlaceReason);
		var root = elementGet(builder, operands[0], operands[1], rootType);
		builder.restoreSource(previous);
		if (!sameIrType(rootType, lowerType(valueType))) {
			var missing = builder.createBlock(),
				present = builder.createBlock(),
				rawLocal = new TypedLocal(rootLocal.text + ":nullable");
			localTypes.set(rawLocal, rootType);
			builder.store(rawLocal, root);
			builder.branch(builder.equal(builder.load(rawLocal, rootType), builder.constNull(rootType)), missing,
				present);
			builder.select(missing);
			builder.throwValue(builder.toDyn(builder.constString("Null access")));
			builder.select(present);
			root = builder.safeCast(builder.load(rawLocal, rootType), lowerType(valueType));
		}
		localTypes.set(rootLocal, root.type);
		builder.store(rootLocal, root);
		var replacement = new TypedExpression(TLocal(rootLocal), valueType, place.root.span);
		return lowerExpression(replaceArrayValueRoot(expression, place, replacement), builder, localTypes);
	}

	/** The cell class of capture `name`, which the function's environment must hold in a cell. */
	function captureCell(name:String):String {
		var cellClass = scratch.cellCaptures.get(name);
		if (cellClass == null)
			throw new InternalError('Captured variable "$name" is written but not held in a cell');
		return cellClass;
	}

	/** The place of a cell's value: of `local`'s cell, or with `captured` of the cell the environment's field `local` holds. */
	function optionalCellPlace(local:TypedLocal, cellClass:String, captured:Bool,
			span:compiler.core.Source.SourceSpan):OptionalFieldPlace {
		var marker = new TypedExpression(TLocal(local), TDynamic, span),
			owner = new TypedExpression(TCall(captured ? "$optional-cell-captured" : "$optional-cell-local", [marker]),
				TInstance(NominalKind.Class, DeclarationId.of(cellClass), []), span);
		return {owner: owner, field: "value", path: []};
	}

	function valueRepresentationName(type:CompilerType):Null<String>
		return switch TypeRelations.abstractRepresentation(type) {
			case TInstance(NominalKind.Class, name, _) if (facts.valueClasses.exists(name.name)): name.name;
			default: null;
		};

	function isNullableValueType(type:CompilerType):Bool
		return switch type {
			case TNullable(element): valueRepresentationName(element) != null;
			default: false;
		};

	function isValueType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _): facts.valueClasses.exists(name.name);
			default: false;
		};

	function optionalFieldCopy(expression:TypedExpression):Null<{
		owner:TypedExpression,
		field:String,
		value:TypedExpression
	}> {
		return switch expression.expression {
			case TCopy(value, _) if (isNullableValueType(value.type)):
				switch value.expression {
					case TField(owner, field): {owner: owner, field: field, value: value};
					default: null;
				}
			default: null;
		};
	}

	/** A logical optional field that will be represented by inline slots. */
	function optionalStoredFieldOwner(type:IrType, field:String):Null<String> {
		var name = switch type {
			case Obj(value): value;
			default: return null;
		};
		while (name != null) {
			var object = inlineValueObjects.get(name);
			if (object == null)
				return null;
			for (candidate in object.fields)
				if (candidate.name == field)
					return switch candidate.type {
						case Nullable(Obj(value)) if (facts.valueClasses.exists(value)): name;
						default: null;
					};
			name = object.base;
		}
		return null;
	}

	function nullableFieldComparedWithNull(left:TypedExpression, right:TypedExpression):Null<{
		owner:TypedExpression,
		field:String
	}> {
		var candidate = isNullExpression(left) ? right : isNullExpression(right) ? left : null;
		if (candidate == null || !isNullableValueType(candidate.type))
			return null;
		return switch candidate.expression {
			// Only a field stored inline has a presence slot to test: a generic class's erased object stores it as a
			// reference, which the ordinary null comparison tests.
			case TField(owner, field) if (optionalFieldPlace(owner) != null
				|| optionalStoredFieldOwner(lowerType(owner.type), field) != null): {
					owner: owner,
					field: field
				};
			default: null;
		};
	}

	function isInlineAtomic(type:IrType):Bool
		return switch type {
			case Obj(name): !facts.valueClasses.exists(name);
			case Nullable(Obj(name)): !facts.valueClasses.exists(name);
			default: true;
		};

	function optionalFieldOwner(type:IrType, field:String):String {
		var name = switch type {
			case Obj(value): value;
			default: throw new InternalError('Optional field owner must be an object');
		};
		while (name != null) {
			var object = inlineValueObjects.get(name);
			if (object == null)
				break;
			for (candidate in object.fields)
				if (candidate.name == field)
					return name;
			name = object.base;
		}
		throw new InternalError('Unknown optional field "$field"');
	}

	function optionalPlaceGetter(place:OptionalFieldPlace, declaring:String, requested:IrType):String
		return optionalPlaceGetterByPath(place.field, place.path, declaring, requested);

	function optionalPlaceGetterByPath(fieldName:String, path:Array<String>, declaring:String, requested:IrType):String {
		if (path.length == 0)
			return IrOptionalFieldStorage.placeGetterName(declaring, fieldName, []);
		var owner = inlineValueObjects.get(declaring),
			type:Null<IrType> = null;
		if (owner == null)
			throw new InternalError('Missing optional field owner "$declaring"');
		for (field in owner.fields)
			if (field.name == fieldName)
				type = field.type;
		for (part in path) {
			var name = switch type {
				case Obj(value), Nullable(Obj(value)): value;
				default: throw new InternalError('Invalid optional place path');
			}, object = inlineValueObjects.get(name), next:Null<IrType> = null;
			if (object == null)
				throw new InternalError('Missing optional place value "$name"');
			for (field in object.fields)
				if (field.name == part)
					next = field.type;
			if (next == null)
				throw new InternalError('Missing optional place field "$name.$part"');
			type = next;
		}
		return switch [type, requested] {
			case [Nullable(Obj(name)), Obj(other)] if (name == other):
				IrOptionalFieldStorage.placeUnwrappedGetterName(declaring, fieldName, path);
			default: IrOptionalFieldStorage.placeGetterName(declaring, fieldName, path);
		};
	}

	/** Evaluate and validate the receiver before evaluating a write's right-hand side. */
	function prepareOptionalFieldPlace(place:OptionalFieldPlace, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		return prepareOptionalFieldPlaceFromOwner(lowerExpression(place.owner, builder, localTypes), place.field,
			place.path, place.checkedDepth ?? -1, builder, localTypes);
	}

	function prepareOptionalFieldPlaceFromOwner(owner:IrValue, field:String, pathParts:Array<String>,
			checkedDepth:Int, builder:IrLocalsBuilder, localTypes:IrLocalTypes):{
				local:TypedLocal,
				type:IrType
			} {
		var ownerLocal = new TypedLocal('$' + 'optional-place-owner:${owner.id}');
		localTypes.set(ownerLocal, owner.type);
		builder.store(ownerLocal, owner);
		var declaring = inlineValueObjects.get(optionalFieldOwner(owner.type, field)),
			fieldType:Null<IrType> = null;
		if (declaring == null)
			throw new InternalError('Missing optional field owner');
		for (candidate in declaring.fields)
			if (candidate.name == field)
				fieldType = candidate.type;
		if (fieldType == null)
			throw new InternalError('Missing optional field "$field"');
		var path:Array<String> = [];
		for (index in 0...pathParts.length + 1) {
			switch fieldType {
				case Nullable(Obj(name)) if (facts.valueClasses.exists(name)):
					if (checkedDepth < 0 || index >= checkedDepth) {
						var flag = builder.fieldGet(builder.load(ownerLocal, owner.type),
							IrInlineValueLayout.slotName(field, path, true), Bool),
							present = builder.createBlock(),
							missing = builder.createBlock();
						builder.branch(flag, present, missing);
						builder.select(missing);
						builder.throwValue(builder.toDyn(builder.constString("Null access")));
						builder.select(present);
					}
					fieldType = Obj(name);
				default:
			}
			if (index < pathParts.length) {
				var name = switch fieldType {
					case Obj(value): value;
					default: throw new InternalError("Invalid optional field path");
				}, object = inlineValueObjects.get(name), component = pathParts[index], next:Null<IrType> = null;
				if (object == null || !object.isValue)
					throw new InternalError('Invalid optional value path through "$name"');
				for (candidate in object.fields)
					if (candidate.name == component)
						next = candidate.type;
				if (next == null)
					throw new InternalError('Unknown optional value field "$name.$component"');
				path.push(component);
				fieldType = next;
			}
		}
		return {local: ownerLocal, type: owner.type};
	}

	function flatFieldAtPath(recordName:String, path:Array<String>):{offset:Int, field:IrObjectField} {
		if (path.length == 0)
			throw new InternalError('Empty Flat field path for "$recordName"');
		var currentName = recordName, offset = 0, selected:Null<IrObjectField> = null;
		for (index in 0...path.length) {
			var object = flatValueObjects.get(currentName);
			if (object == null)
				throw new InternalError('Missing Flat value layout for "$currentName"');
			var field:Null<IrObjectField> = null;
			for (candidate in object.fields)
				if (candidate.name == path[index]) {
					field = candidate;
					break;
				}
			if (field == null)
				throw new InternalError('Missing Flat field "$currentName.${path[index]}"');
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$currentName.${field.name}"');
			offset += layout.offset;
			selected = field;
			if (index + 1 < path.length) {
				if (!layout.inlineRecord)
					throw new InternalError('Flat field path traverses non-record field "$currentName.${field.name}"');
				var nested = flatObjectName(field.type);
				if (nested == null)
					throw new InternalError('Flat inline field "$currentName.${field.name}" has no Flat value type');
				currentName = nested;
			}
		}
		if (selected == null)
			throw new InternalError('Empty Flat field path for "$recordName"');
		return {offset: offset, field: selected};
	}

	function flatFieldPointer(pointer:IrValue, offset:Int, builder:IrLocalsBuilder):IrValue
		return offset == 0 ? pointer : builder.pointerOffset(pointer, builder.constInt(offset));

	function lowerFlatValueLoad(name:String, pointer:IrValue, builder:IrLocalsBuilder, visiting:Array<String>):IrValue {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while loading "$name"');
		var object = flatValueObjects.get(name);
		if (object == null)
			throw new InternalError('Missing Flat value layout for "$name"');
		var result = builder.valueInit(name),
			nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$name.${field.name}"');
			var fieldPointer = flatFieldPointer(pointer, layout.offset, builder),
				value = if (layout.inlineRecord) {
					var nested = flatObjectName(field.type);
					if (nested == null)
						throw new InternalError('Flat inline field "$name.${field.name}" has no Flat value type');
					lowerFlatValueLoad(nested, fieldPointer, builder, nextVisiting);
				} else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				builder.memoryLoad(fieldPointer, IrTypeTools.valueType(field.type), layout.size, layout.signed);
			};
			builder.fieldSet(result, field.name, value);
		}
		return result;
	}

	function lowerFlatValueStore(name:String, pointer:IrValue, value:IrValue, builder:IrLocalsBuilder,
			visiting:Array<String>):Void {
		if (visiting.indexOf(name) >= 0)
			throw new InternalError('Recursive Flat value layout while storing "$name"');
		var object = flatValueObjects.get(name);
		if (object == null)
			throw new InternalError('Missing Flat value layout for "$name"');
		var nextVisiting = visiting.concat([name]);
		for (field in object.fields) {
			var layout = field.nativeLayout;
			if (layout == null)
				throw new InternalError('Missing Flat field layout for "$name.${field.name}"');
			var fieldPointer = flatFieldPointer(pointer, layout.offset, builder),
				fieldValue = builder.fieldGet(value, field.name, IrTypeTools.valueType(field.type));
			if (layout.inlineRecord) {
				var nested = flatObjectName(field.type);
				if (nested == null)
					throw new InternalError('Flat inline field "$name.${field.name}" has no Flat value type');
				lowerFlatValueStore(nested, fieldPointer, fieldValue, builder, nextVisiting);
			} else {
				if (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8)
					throw new InternalError('Unsupported scalar field width ${layout.size} in Flat value "$name.${field.name}"');
				builder.memoryStore(fieldPointer, fieldValue, layout.size);
			}
		}
	}

	function lowerExpression(expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var previous = builder.enterSource(expression.span);
		try {
			var result = lowerExpressionAt(expression, builder, localTypes);
			builder.restoreSource(previous);
			return result;
		} catch (error:haxe.Exception) {
			builder.restoreSource(previous);
			throw error;
		}
	}

	/** A new instance with the same field values; nested value classes that need copying are copied in turn. */
	/** Origin reason on the instructions of a value copy, so a later pass can recognize and drop unneeded ones. */
	public static inline var ValueCopyReason = "value-copy";

	/** Distinguishes a mutable element receiver from a value copied out of an array. */
	public static inline var ArrayValuePlaceReason = "array-value-place";

	function copyValue(builder:IrLocalsBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue {
		var previous = builder.beginGenerated(ValueCopyReason);
		var copy = copyFields(builder, source, layout, localTypes);
		builder.restoreSource(previous);
		return copy;
	}

	function copyFields(builder:IrLocalsBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue {
		if (!copyMayBranch(layout)) {
			var direct = builder.valueInit(layout.name);
			for (field in layout.fields) {
				var value = builder.fieldGet(source, field.name, lowerType(field.type));
				if (field.nested != null)
					value = copyFields(builder, value, field.nested, localTypes);
				builder.fieldSet(direct, field.name, value);
			}
			return direct;
		}
		var copy = builder.valueInit(layout.name),
			sourceLocal = new TypedLocal('$' + 'copy-source:${source.id}'),
			copyLocal = new TypedLocal('$' + 'copy-result:${copy.id}'),
			objectType:IrType = Obj(layout.name);
		localTypes.set(sourceLocal, objectType);
		localTypes.set(copyLocal, objectType);
		builder.store(sourceLocal, source);
		builder.store(copyLocal, copy);
		for (field in layout.fields) {
			var fieldType = lowerType(field.type),
				value = builder.fieldGet(builder.load(sourceLocal, objectType), field.name, fieldType),
				nested = field.nested;
			if (nested != null) {
				var nullable = switch field.type {
					case TNullable(_): true;
					default: false;
				};
				if (nullable) {
					var valueLocal = new TypedLocal('$' + 'copy-nullable:${value.id}'),
						missing = builder.createBlock(),
						present = builder.createBlock(),
						done = builder.createBlock();
					localTypes.set(valueLocal, fieldType);
					builder.store(valueLocal, value);
					builder.branch(builder.equal(value, builder.constNull(fieldType)), missing, present);
					builder.select(missing);
					builder.fieldSet(builder.load(copyLocal, objectType), field.name, builder.constNull(fieldType));
					builder.jump(done);
					builder.select(present);
					var unwrapped = abiBoundaryCast(builder, builder.load(valueLocal, fieldType), Obj(nested.name)),
						copied = copyFields(builder, unwrapped, nested, localTypes);
					builder.fieldSet(builder.load(copyLocal, objectType), field.name,
						abiBoundaryCast(builder, copied, fieldType));
					builder.jump(done);
					builder.select(done);
					continue;
				}
				value = copyFields(builder, value, nested, localTypes);
			}
			builder.fieldSet(builder.load(copyLocal, objectType), field.name, value);
		}
		return builder.load(copyLocal, objectType);
	}

	function copyMayBranch(layout:ValueCopyLayout):Bool {
		for (field in layout.fields)
			if (field.nested != null) {
				switch field.type {
					case TNullable(_):
						return true;
					default:
				}
				if (copyMayBranch(field.nested))
					return true;
			}
		return false;
	}

	/**
	 * An arithmetic operator and the ones nested in its left operand (`a * b + c - d`), lowered left to right in a loop. Each
	 * operator is lowered as `lowerOperands` would lower its two operands, under its own source span; recursing into each left
	 * operand instead took a few large frames per operator, and a generated sum of a thousand terms overflowed the stack.
	 */
	function lowerArithmeticChain(expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var chain:Array<TypedExpression> = [], leftmost = expression;
		while (true) {
			var operands = arithmeticOperands(leftmost);
			if (operands == null)
				break;
			chain.push(leftmost);
			leftmost = operands[0];
		}
		var value = lowerExpression(leftmost, builder, localTypes);
		var index = chain.length;
		while (--index >= 0) {
			var node = chain[index], previous = builder.enterSource(node.span);
			try {
				value = lowerArithmeticStep(node, value, arithmeticOperands(node)[1], builder, localTypes);
			} catch (error:haxe.Exception) {
				builder.restoreSource(previous);
				throw error;
			}
			builder.restoreSource(previous);
		}
		return value;
	}

	/** The operands of an arithmetic operator `lowerArithmeticChain` lowers, or null for any other expression. */
	function arithmeticOperands(expression:TypedExpression):Null<Array<TypedExpression>>
		return switch expression.expression {
			case TAdd(a, b): switch lowerType(expression.type) {
					case Bytes: null; // string concatenation
					default: [a, b];
				}
			case TSub(a, b): [a, b];
			case TMul(a, b): [a, b];
			case TDiv(a, b): [a, b];
			case TMod(a, b): [a, b];
			case TBitAnd(a, b): [a, b];
			case TBitXor(a, b): [a, b];
			case TBitOr(a, b): [a, b];
			case TShiftLeft(a, b): [a, b];
			case TShiftRight(a, b): [a, b];
			case TUnsignedShiftRight(a, b): [a, b];
			default: null;
		};

	/** `node`, an arithmetic operator, applied to its lowered left operand and `right`, as `lowerOperands` keeps operands. */
	function lowerArithmeticStep(node:TypedExpression, left:IrValue, right:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var values:Array<IrValue> = [];
		if (!builder.isTerminated()) {
			var rightValue = lowerExpression(right, builder, localTypes);
			if (!builder.isTerminated())
				values = [left, rightValue];
		}
		// UInt32 and UInt64 divide, take the remainder and shift right as unsigned (ADR 0024).
		var unsigned = TypeRelations.isUnsignedInteger(node.type);
		return wrapNarrow(switch node.expression {
			case TDiv(_, _) if (unsigned): builder.unsignedDiv(values[0], values[1]);
			case TMod(_, _) if (unsigned): builder.unsignedMod(values[0], values[1]);
			case TShiftRight(_, _) if (unsigned): builder.unsignedShiftRight(values[0], values[1]);
			case TAdd(_, _): builder.add(values[0], values[1]);
			case TSub(_, _): builder.sub(values[0], values[1]);
			case TMul(_, _): builder.mul(values[0], values[1]);
			case TDiv(_, _): builder.div(values[0], values[1]);
			case TMod(_, _): builder.mod(values[0], values[1]);
			case TBitAnd(_, _): builder.bitAnd(values[0], values[1]);
			case TBitXor(_, _): builder.bitXor(values[0], values[1]);
			case TBitOr(_, _): builder.bitOr(values[0], values[1]);
			case TShiftLeft(_, _): builder.shiftLeft(values[0], values[1]);
			case TShiftRight(_, _): builder.shiftRight(values[0], values[1]);
			case TUnsignedShiftRight(_, _): builder.unsignedShiftRight(values[0], values[1]);
			default: throw new InternalError('Not an arithmetic operator: ${node.expression}');
		}, node.type, builder);
	}

	function lowerExpressionAt(expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue
		return switch expression.expression {
			case TParameterConversion(_, _), TParameterOperation(_, _):
				throw new InternalError("A type parameter's conversion or operation reached IR generation without being elaborated");
			case TCopy(value, layout):
				switch expression.type {
					case TNullable(_):
						builder.call(IrOptionalValueFlow.copyName(layout.name),
							[lowerExpression(value, builder, localTypes)], lowerType(expression.type));
					default: copyValue(builder, lowerExpression(value, builder, localTypes), layout, localTypes);
				}
			case TIntLiteral(value): builder.constInt(value, lowerType(expression.type));
			case TInt64Literal(high, low): builder.constInt64(high, low);
			case TFloatLiteral(value): builder.constFloat(value, lowerType(expression.type));
			case TStringLiteral(value): builder.constString(value);
			case TRuntimeDataAddress(bytes): builder.staticDataAddress(bytes);
			case TBoolLiteral(value): builder.constBool(value);
			case TEnumLiteral(_,
				index): builder.makeEnum(compiler.types.typing.EnumRuntimeType.name(expression.type), index, []);
			case TEnumConstruct(_, index,
				arguments): builder.makeEnum(compiler.types.typing.EnumRuntimeType.name(expression.type), index, [
					for (operand in lowerOperands(arguments, builder, localTypes))
						if (!operand.type.match(Void)) operand
				]);
			case TEnumIndex(value): builder.enumIndex(lowerExpression(value, builder, localTypes));
			case TEnumField(value, constructor,
				field): enumPayload(builder, lowerExpression(value, builder, localTypes), constructor, field,
				lowerType(expression.type));
			case TNullLiteral: throw new InternalError('Uncoerced null literal typed as ${expression.type} at ${expression.span.file.path}:${expression.span.start}');
			case TVoidLiteral: builder.constVoid();
			case TUnreachable:
				var placeholder = unreachableValue(lowerType(expression.type), builder);
				builder.markUnreachable();
				placeholder;
			case TNoReturn(value):
				var result = lowerExpression(value, builder, localTypes);
				switch expression.type {
					// Nothing takes the value: statement context seals the CFG after the call.
					case TNever: result;
					// A value of the type the call was given where one is expected (`ConversionResolver.neverAs`), not of its
					// declared result: as after a throw, the block ends and the expression around the call is lowered on in a
					// block nothing reaches, with a placeholder of that type.
					default:
						builder.markUnreachable();
						builder.select(builder.createBlock());
						unreachableValue(lowerType(expression.type), builder);
				}
			// A class reference left after typing is a value: its static members' receivers were typed away.
			case TClassRef(name): builder.typeDescriptor(name);
			case TStaticField(name, field): builder.globalGet(name + "." + field, lowerType(expression.type));
			case TNullableWrap(value):
				switch value.expression {
					case TNullLiteral: builder.constNull(lowerType(expression.type));
					// A narrowed read (`if (x != null) y = x`) is a cast of the nullable down to its value, and the
					// assignment wraps it back up: reuse the existing box instead of unboxing and allocating a new one.
					case TCast(inner) if (TypeRelations.equals(inner.type, expression.type)
						&& IrTypeTools.isDynamic(lowerType(expression.type))):
						lowerExpression(inner, builder, localTypes);
					default:
						var lowered = lowerExpression(value, builder, localTypes),
							target = lowerType(expression.type);
						sameIrType(lowered.type, target) ? lowered : abiBoundaryCast(builder, lowered, target);
				}
			case TIntToFloat(value):
				switch value.expression {
					// An Int literal used as a Float is a Float constant, not a conversion at every execution.
					case TIntLiteral(literal): builder.constFloat(literal);
					default: builder.intToFloat(lowerExpression(value, builder, localTypes));
				}
			case TIntToInt64(value): builder.intToInt64(lowerExpression(value, builder, localTypes));
			case TFloatToInt(value): builder.floatToInt(lowerExpression(value, builder, localTypes));
			case TToDynamic(value): switch value.expression {
					case TNullLiteral: builder.constNull(Dyn);
					default:
						boxTyped(value.type, lowerExpression(value, builder, localTypes), builder, localTypes);
				}
			case TEnumDynamicBox(value, enumType):
				builder.intrinsic(compiler.ir.model.Ir.IrIntrinsic.EnumDynamicBox(lowerType(enumType)),
					[lowerExpression(value, builder, localTypes)], Dyn);
			case TEnumDynamicView(array, enumType):
				builder.intrinsic(compiler.ir.model.Ir.IrIntrinsic.EnumDynamicView(lowerType(enumType)),
					[lowerExpression(array, builder, localTypes)],
					lowerType(expression.type));
			case TLocal(local) if (!scratch.cells.exists(local)):
				var type = localType(localTypes, local, "Missing typed local");
				abiBoundaryCast(builder, builder.load(local, type), lowerType(expression.type));
			case TLocal(local):
				var cell = builder.load(scratch.cellLocal(local), Obj(scratch.cells.get(local) ?? ""));
				abiBoundaryCast(builder,
					builder.fieldGet(cell, "value",
					lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					lowerType(expression.type));
			case TCaptured(name) if (!scratch.cellCaptures.exists(name)):
				var owner = environmentType(localTypes, "Captured value", name);
				abiBoundaryCast(builder,
					builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name,
					lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					lowerType(expression.type));
			case TCaptured(name):
				var owner = environmentType(localTypes, "Captured value", name);
				var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(captureCell(name)));
				abiBoundaryCast(builder,
					builder.fieldGet(cell, "value",
					lowerType(expression.storageType == null ? expression.type : expression.storageType)),
					lowerType(expression.type));
			case TFunctionRef(name): builder.staticClosure(name, lowerType(expression.type));
			case TMethodRef(object, name, dynamicImplementation):
				// A method with a dispatch entry is referenced through it; its owner and member are the method's.
				var dispatched = compiler.types.typing.DefaultArguments.dispatchTarget(name),
					method = dispatched == null ? name : dispatched,
					separator = lastSeparator(method),
					owner = method.substring(0, separator),
					member = method.substring(separator + 1),
					closureType = lowerType(expression.type);
				var typedDispatch:Null<String> = null;
				switch closureType {
					case Function(arguments, result):
						var interfaceName = typedInterfaceForCall(object.type, member, result, arguments);
						if (interfaceName != null) typedDispatch = IrTypedDispatch.callName(interfaceName,
							member, arguments, result);
					default:
				}
				// A method value binds the method of the receiver's class, as in Haxe (IrMethodReferences); a value type has no
				// subclasses, so its method is bound directly.
				var target = typedDispatch != null ? typedDispatch : dispatchesVirtually(object.type)
					? IrMethodReferences.name(owner,
					dynamicImplementation == true ? IrMethodReferences.dynamicSlot(member) : member,
					compiler.semantic.SemanticSignature.type(object.type),
					compiler.semantic.SemanticSignature.type(expression.type)) : name;
				builder.instanceClosure(target, lowerExpression(object, builder, localTypes),
					lowerType(expression.type));
			case TLambda(name, environment, captures):
				if (environment == null) builder.staticClosure(name, lowerType(expression.type));
				else {
					var object = builder.newObject(environment);
					for (capture in captures) {
						var storageType = lowerType(capture.storageType),
							fieldType = switch capture.source {
								case CaptureCellLocal(_, cellClass),
									CaptureCellEnvironmentField(_, cellClass): Obj(cellClass);
								default: storageType;
							};
						var value = switch capture.source {
							case CaptureExpression(expression): abiBoundaryCast(builder,
								lowerExpression(expression, builder, localTypes), storageType);
							case CaptureLocal(local):
								abiBoundaryCast(builder,
									builder.load(local, localType(localTypes, local, "Missing captured binding")),
									storageType);
							case CaptureReceiver:
								abiBoundaryCast(builder, builder.load(TypedLocal.RECEIVER,
									requireLocalType(localTypes, TypedLocal.RECEIVER,
									"Captured receiver has no ABI local")),
									storageType);
							case CaptureCellLocal(local, cellClass):
								builder.load(scratch.cellLocal(local), Obj(cellClass));
							case CaptureEnvironmentField(field):
								abiBoundaryCast(builder,
									builder.fieldGet(builder.load(TypedLocal.RECEIVER,
									requireLocalType(localTypes, TypedLocal.RECEIVER, "Capture has no environment")),
									field,
									storageType),
									lowerType(capture.type));
							case CaptureCellEnvironmentField(field, cellClass):
								builder.fieldGet(builder.load(TypedLocal.RECEIVER,
									requireLocalType(localTypes, TypedLocal.RECEIVER, "Capture has no environment")),
									field,
									Obj(cellClass));
						};
						builder.fieldSet(object, capture.field,
							sameIrType(fieldType, value.type) ? value : abiBoundaryCast(builder, value, fieldType));
					}
					builder.instanceClosure(name, object, lowerType(expression.type));
				}
			case TAdd(_, _) if ((switch (lowerType(expression.type)) {
				case Bytes: true;
				default: false;
			})): lowerStringConcat(expression, builder, localTypes);
			case TAdd(_, _) | TSub(_, _) | TMul(_, _) | TDiv(_, _) | TMod(_, _) | TBitAnd(_, _) | TBitXor(_,
				_) | TBitOr(_, _) | TShiftLeft(_, _) | TShiftRight(_, _) | TUnsignedShiftRight(_, _):
				lowerArithmeticChain(expression, builder, localTypes);
			case TNegate(value):
				var typed = lowerExpression(value, builder, localTypes);
				switch value.type {
					case TInt, TInt64, TNativeScalar("u32" | "u64"): builder.sub(builder.constInt(0,
						lowerType(value.type)), typed);
					// `0.0 - x` is +0.0 for x = 0.0, where negation is -0.0: multiplying by -1 flips the sign of every value.
					case TFloat: builder.mul(typed, builder.constFloat(-1.0));
					case TNativeScalar("f32"): builder.mul(typed, builder.constFloat(-1.0, F32));
					case TNativeScalar("i8" | "u8" | "i16" | "u16"): wrapNarrow(builder.sub(builder.constInt(0), typed),
						value.type,
						builder);
					default: throw new InternalError('Cannot lower numeric negation for ${value.type}');
				}
			case TLess(a, b):
				var left = lowerExpression(a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(a.type) ? builder.unsignedLess(left, right) : builder.less(left, right);
			case TLessEqual(a, b):
				var left = lowerExpression(a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				TypeRelations.isUnsignedInteger(a.type) ? builder.unsignedLessEqual(left,
					right) : builder.lessEqual(left, right);
			case TNot(value): builder.equal(lowerExpression(value, builder, localTypes), builder.constBool(false));
			case TAnd(left, right): lowerLogical(left, right, true, builder, localTypes);
			case TOr(left, right): lowerLogical(left, right, false, builder, localTypes);
			case TEqual(a, b) if (nullableFieldComparedWithNull(a, b) != null):
				var field = nullableFieldComparedWithNull(a, b);
				if (field == null)
					throw new InternalError("Missing nullable field comparison");
				var place = optionalFieldPlace(field.owner), present:IrValue;
				if (place == null) {
					var owner = lowerExpression(field.owner, builder, localTypes);
					present = builder.fieldGet(owner, IrInlineValueLayout.slotName(field.field, [], true), Bool);
				} else {
					var owner = prepareOptionalFieldPlace(place, builder, localTypes);
					present = builder.fieldGet(builder.load(owner.local, owner.type),
						IrInlineValueLayout.slotName(place.field, place.path.concat([field.field]), true),
						Bool);
				}
				builder.equal(present, builder.constBool(false));
			case TEqual(a, b) if (nullableScalarEquality(a, b)):
				var left = lowerExpression(a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				lowerNullableScalarEquality(left, right, builder, localTypes);
			case TEqual(a, b):
				var left = lowerExpression(a, builder, localTypes);
				if (builder.isTerminated())
					return left;
				var right = lowerExpression(b, builder, localTypes);
				if (builder.isTerminated())
					return right;
				if (isNullableEnumExpression(a) || isNullableEnumExpression(b)) return lowerNullableEnumEquality(a, b,
					left, right,
					builder, localTypes);
				var isEnum = isDirectEnumType(a.type) && !isNullExpression(a) && !isNullExpression(b);
				if (isEnum) {
					left = builder.enumIndex(left);
					right = builder.enumIndex(right);
				} // A test against a literal null is a pointer test, not a call into the runtime's equality: it lowers to one
				// OJNull whatever the other side's reference type (a boxed Null<Int>, a Dynamic, a String).
				if (!isNullExpression(a) && !isNullExpression(b) && isIdentityReference(a.type)
					&& isIdentityReference(b.type)) return builder.call(IrReferenceIdentity.NAME,
					[
						left,
						right
					],
					Bool);
				isNullExpression(a) || isNullExpression(b) ? builder.equal(left, right) : (switch (lowerType(a.type)) {
					case Bytes: true;
					default: false;
				}) ? builder.call("__string_equal", [left, right],
					Bool) : IrTypeTools.isDynamic(lowerType(a.type))
					|| IrTypeTools.isDynamic(lowerType(b.type)) ? builder.call("__dynamic_equal", [
						left,
						right
					], Bool) : builder.equal(left, right);
			case TCall("$reactive.changeEquals", [left, right]):
				var operands = lowerOperands([left, right], builder, localTypes);
				if (IrTypeTools.isDynamic(operands[0].type)) lowerDynamicChangeEquality(operands[0], operands[1],
					builder,
					localTypes);
				else builder.equal(observableFieldChanged(left.type, operands[0], operands[1], builder, localTypes),
					builder.constBool(false));
			case TCall("$receiver.checked", [value]):
				// The value, checked as a receiver is before a field read (`BodyTyper.typedMember` on a Dynamic value).
				var checked = lowerExpression(value, builder, localTypes);
				if (!builder.isTerminated())
					builder.call(compiler.ir.names.IrReceiverCheck.NAME, [checked], Void);
				checked;
			case TCall("$rawptr.isNull", [pointer]):
				var value = lowerExpression(pointer, builder, localTypes);
				builder.equal(value, builder.constNull(RawPtr));
			case TCall("$rawptr.load", [pointer, size, signed]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.load width must be constant");
				}, isSigned = switch signed.expression {
					case TBoolLiteral(value): value;
					default: throw new InternalError("RawPtr.load signedness must be constant");
				};
				builder.memoryLoad(lowerExpression(pointer, builder, localTypes), lowerType(expression.type), width,
					isSigned);
			case TCall("$span.element", [span, index, size, signed]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("Span element width must be constant");
				}, isSigned = switch signed.expression {
					case TBoolLiteral(value): value;
					default: throw new InternalError("Span element signedness must be constant");
				}, operands = lowerOperands([span, index], builder, localTypes);
				builder.spanGet(operands[0], operands[1], lowerType(expression.type), width, isSigned);
			case TCall("$optional-cell-local", [marker]):
				var local = switch marker.expression {
					case TLocal(value): value;
					default: throw new InternalError("Invalid local cell place");
				}, type = lowerType(expression.type);
				builder.load(scratch.cellLocal(local), type);
			case TCall("$optional-cell-captured", [marker]):
				var name = switch marker.expression {
					case TLocal(value): value.text;
					default: throw new InternalError("Invalid captured cell place");
				}, owner = environmentType(localTypes, "Captured cell", name);
				builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, lowerType(expression.type));
			case TCall("$value.place", [value]):
				lowerExpression(value, builder, localTypes);
			case TCall("$rawptr.load.flat", [pointer]), TCall("$rawptr.ref.flat", [pointer]):
				var name = flatValueObjectName(expression.type);
				if (name == null)
					throw new InternalError('RawPtr flat load lost its concrete value record type: ${expression.type}');
				lowerFlatValueLoad(name, lowerExpression(pointer, builder, localTypes), builder, []);
			case TCall("$rawptr.store", [pointer, value, size]):
				var width = switch size.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.store width must be constant");
				};
				{
					var operands = lowerOperands([pointer, value], builder, localTypes);
					builder.memoryStore(operands[0], operands[1], width);
					builder.constVoid();
				}
			case TCall("$rawptr.store.flat", [pointer, value]):
				var name = flatValueObjectName(value.type);
				if (name == null)
					throw new InternalError('RawPtr flat store lost its concrete value record type: ${value.type}');
				var operands = lowerOperands([pointer, value], builder, localTypes);
				lowerFlatValueStore(name, operands[0], operands[1], builder, []);
				builder.constVoid();
			case TCall("$rawptr.offset", [pointer, count, stride]):
				var elementSize = switch stride.expression {
					case TIntLiteral(value): value;
					default: throw new InternalError("RawPtr.offset stride must be constant");
				}, operands = lowerOperands([pointer, count], builder, localTypes);
				builder.pointerOffset(operands[0], builder.mul(operands[1], builder.constInt(elementSize)));
			case TCall("$rawptr.frameBytes", [size]):
				builder.call(compiler.ir.passes.scalars.IrHlFrameStorage.FRAME_BYTES,
					[lowerExpression(size, builder, localTypes)], RawPtr);
			case TCall("$rawptr.byteOffset", [pointer, count]):
				var operands = lowerOperands([pointer, count], builder, localTypes);
				builder.pointerOffset(operands[0], operands[1]);
			// The conversions are the target's own instructions, not runtime calls.
			case TCall(StdlibNames.INT64_TO_INT,
				[value]): builder.int64ToInt(lowerExpression(value, builder, localTypes));
			case TCall(StdlibNames.INT64_TO_FLOAT, [value]):
				builder.int64ToFloat(lowerExpression(value, builder, localTypes));
			case TCall("__iterator_new",
				[source]): builder.iteratorNew(lowerExpression(iteratorArraySource(source), builder, localTypes));
			case TCall("__iterator_has_next",
				[iterator]): builder.iteratorHasNext(lowerExpression(iterator, builder, localTypes));
			case TCall("__iterator_next", [iterator]): builder.iteratorNext(lowerExpression(iterator, builder,
				localTypes), lowerType(expression.type));
			case TCall("__std_string" | StdlibNames.VALUE_TEXT_OF,
				[argument]) if (profile.nativeStringFastPaths && stringifiedPrimitive(argument) != null):
				var primitive = stringifiedPrimitive(argument);
				if (primitive == null)
					throw new InternalError("The text conversion fast path lost its primitive operand");
				builder.call((switch (primitive.type) {
					case TInt: true;
					default: false;
				}) ? "__string_from_int" : "__string_from_f64", [lowerExpression(primitive, builder, localTypes)],
					Bytes);
			case TCall("$map.floatKeyEquals", [left, right]):
				var operands = lowerOperands([left, right], builder, localTypes);
				lowerFloatMapKeyEquality(operands[0], operands[1], builder, localTypes);
			case TCall("__array_clear_slot", [array, index]):
				var operands = lowerOperands([array, index], builder, localTypes),
					element = arrayElementType(operands[0]);
				if (element == null)
					throw new InternalError("An array slot clear lost its array operand");
				// A struct has no zero value to store: its value array (`arrayValueElement`) clears the element instead.
				if (arrayValueElement(element))
					builder.call("__value_array_clear", operands, Void);
				else
					elementSet(builder, operands[0], operands[1], IrInstructions.zero(builder, element));
				builder.constVoid();
			case TCall("__reference_equal", [left, right]):
				var operands = lowerOperands([left, right], builder, localTypes);
				builder.call(IrReferenceIdentity.NAME, operands, Bool);
			case TTypeTest(value, target, kind): typeTest(builder, lowerExpression(value, builder, localTypes), target,
				kind);
			case TCall(name, args) if (compiler.semantic.GeneratedNames.isSpecialization(name)
				&& args.length > 0
				&& optionalFieldPlace(args[0]) != null):
				var place = optionalFieldPlace(args[0]);
				if (place == null)
					throw new InternalError("Missing optional generic receiver");
				var owner = prepareOptionalFieldPlace(place, builder, localTypes),
					arguments = lowerOperands(args.slice(1), builder, localTypes),
					declaring = optionalFieldOwner(owner.type, place.field),
					receiver = builder.load(owner.local, owner.type);
				if (!sameIrType(owner.type, Obj(declaring)))
					receiver = builder.upcast(receiver, Obj(declaring));
				builder.call(IrOptionalFieldStorage.placeMethodName(declaring, place.field, place.path, name),
					[receiver].concat(arguments),
					lowerType(expression.type));
			case TCall(name, args):
				var directBase = args.length > 0 && isCurrentObject(args[0]) && directBaseMethod(name, localTypes);
				builder.call(name, lowerOperands(args, builder, localTypes, directBase), lowerType(expression.type));
			case TCNativeCall(name, args): builder.cNativeCall(name, lowerOperands(args, builder, localTypes),
				lowerType(expression.type));
			case TCollectionCall(receiver, written, args):
				// A map's `keyArray()` and `valueArray()` are the copies its `keys()` and `values()` give outside a loop.
				var operation = switch written {
					case "keyArray": "keys";
					case "valueArray": "values";
					default: written;
				};
				var customMap = switch receiver.type {
					case TMap(key, value): isSpecializedMap(key, value);
					default: false;
				}, nativeName = switch receiver.type {
					case TArray(element): RuntimeType.arrayNative(element, operation);
					case TMap(key, value) if (!customMap): RuntimeType.mapNative(key, value, operation);
					case TMap(_, _): "";
					default: throw new InternalError("Collection operation requires an Array or Map receiver");
				};
				var operands:Array<TypedExpression> = [receiver];
				for (argument in args)
					operands.push(argument);
				var lowered = lowerOperands(operands, builder, localTypes);
				switch receiver.type {
					case TArray(element) if ((operation == "value_index_of" || operation == "index_of")
						&& usesArraySearchEquality(element)):
						lowerValueArrayIndexOf(builder, localTypes, element, lowered);
					case TArray(element) if (operation == "remove" && usesArraySearchEquality(element)):
						lowerValueArrayRemove(builder, localTypes, element, lowered);
					case TArray(element): lowerArrayNativeCall(builder, element, operation, lowered,
						lowerType(expression.type));
					case TMap(key, value) if (operation == "set"): lowerMapSet(builder, localTypes, lowered[0],
						lowered[1], lowered[2], key, value);
					case TMap(key, value) if (operation == "keys"):
						lowerMapKeys(builder, localTypes, lowered[0], key, value);
					case TMap(key, value)
						if (operation == "values"
						&& !customMap
						&& StringTools.endsWith(RuntimeType.requireMapName(key, value), "_ref")
						&& requiresDynamicBox(lowerType(value))):
						// Reference maps box headerless native values. Retype their Dynamic snapshot before
						// indexed iteration reads those values as native references.
						var element = lowerType(value),
							raw = builder.call(nativeName, lowered, Array(Dyn));
						var checked = builder.call("__array_check_cast", [raw, builder.typeValue(element)], Array(Dyn));
						builder.safeCast(builder.toDyn(checked), Array(element));
					case TMap(key, value) if (customMap):
						var arguments = lowered.slice(1);
						if ((operation == "exists" || operation == "remove") && arguments.length > 0)
							arguments[0] = lowerMapKey(builder, arguments[0], key);
						lowerSpecializedMapCall(builder, lowered[0], operation, arguments, key, value,
							lowerType(expression.type));
					case TMap(key, _) if (operation == "exists" || operation == "remove"):
						lowered[1] = lowerMapKey(builder, lowered[1], key);
						builder.call(nativeName, lowered, lowerType(expression.type));
					default:
						var resultType = lowerType(expression.type);
						builder.call(nativeName, lowered, resultType);
				}
			case TConditional(condition, whenTrue, whenFalse):
				var yesBlock = builder.createBlock(),
					noBlock = builder.createBlock(),
					afterBlock = builder.createBlock(),
					conditionalLocal = builder.internalLocal('conditional'),
					resultType = lowerType(expression.type);
				localTypes.set(conditionalLocal, resultType);
				lowerBranch(condition, yesBlock, noBlock, builder, localTypes);
				builder.select(yesBlock);
				var yesValue = lowerExpression(whenTrue, builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, yesValue);
					builder.jump(afterBlock);
				}
				builder.select(noBlock);
				var noValue = lowerExpression(whenFalse, builder, localTypes);
				if (!builder.isTerminated()) {
					builder.store(conditionalLocal, noValue);
					builder.jump(afterBlock);
				}
				builder.select(afterBlock);
				builder.load(conditionalLocal, resultType);
			case TBlockExpression(statements, result):
				var placeholder = unreachableValue(lowerType(expression.type), builder);
				lowerStatements(statements, builder, localTypes, expression.span.end);
				if (builder.isTerminated()) placeholder;
				else lowerExpression(result, builder, localTypes);
			case TThrowExpression(value):
				builder.throwValue(builder.toDyn(lowerExpression(value, builder, localTypes)));
				// The expression around the throw (a call it is an argument of, an array it is an element of) is lowered on, in a
				// block nothing reaches, with a value of the throw's type standing for the one it never gives.
				builder.select(builder.createBlock());
				unreachableValue(lowerType(expression.type), builder);
			case TBreakExpression:
				lowerJumpExpression(TBreak(expression.span), expression, builder, localTypes);
			case TContinueExpression:
				lowerJumpExpression(TContinue(expression.span), expression, builder, localTypes);
			// A cast into a narrow integer type converts to an Int and wraps it at the type's width (ADR 0024).
			case TCast(value) if (TypeRelations.narrowIntegerRange(expression.type) != null
				&& !TypeRelations.equals(switch value.type {
					case TNullable(element): element;
					default: value.type;
				}, expression.type)): wrapNarrow(lowerExpression(new TypedExpression(TCast(value), TInt,
					expression.span), builder, localTypes),
					expression.type, builder);
			// A cast into a C long narrower than its I64 converts to an Int64 and wraps it at the ABI's width.
			case TCast(value) if ((switch expression.type {
				case TNativeScalar(name): cLongBits(name) == 32;
				default: false;
			}) && !TypeRelations.equals(value.type, expression.type))
				: wrapNarrow(lowerExpression(new TypedExpression(TCast(value), TInt64, expression.span), builder,
				localTypes),
				expression.type, builder);
			// A non-null value cast into a `Null` C long goes through the C long, so it wraps there.
			case TCast(value) if ((switch expression.type {
				case TNullable(TNativeScalar(name)): cLongBits(name) == 32;
				default: false;
			}) && !value.type.match(TNullable(_))): var element = switch expression.type {
				case TNullable(inner): inner;
				default: expression.type;
			};
			abiBoundaryCast(builder,
				lowerExpression(new TypedExpression(TCast(value), element, expression.span), builder, localTypes),
				lowerType(expression.type));
			// A sized value cast to Dynamic boxes from its width, as an implicit conversion does.
			case TCast(value) if (lowerType(expression.type).match(Dyn) && boxesByWidth(value.type)):
				boxTyped(value.type, lowerExpression(value, builder, localTypes), builder, localTypes);
			// An empty `[]` literal coerced to `haxe.ds.ReadOnlyArray<T>` lowers to a lazy-initialized singleton per element type
			// (`IrArrayFactory`), avoiding heap allocation on every evaluation while preserving exact runtime element types.
			case TCast(value), TAbiCast(value) if (emptyReadOnlyArrayElement(value, expression.type) != null):
				var element = emptyReadOnlyArrayElement(value, expression.type);
				if (element == null)
					throw new InternalError("Empty ReadOnlyArray element was unexpectedly null");
				lowerEmptyReadOnlyArray(builder, element);
			case TCast(value), TAbiCast(value):
				var source = lowerExpression(value, builder, localTypes),
					target = lowerType(expression.type);
				// A nullable value class is currently represented as a nullable payload pointer. A cast to the
				// non-null value must raise a language exception before reading it: linear memory address zero
				// can be readable and a Wasm GC null dereference is an uncatchable engine trap.
				var unwrapValue = switch value.type {
					case TNullable(element): var name = valueRepresentationName(element);
						name != null && sameIrType(target, Obj(name));
					default: false;
				};
				if (unwrapValue) {
					var sourceLocal = new TypedLocal('$' + 'nullable-unwrapped:${source.id}'),
						sourceType = source.type,
						missing = builder.createBlock(),
						present = builder.createBlock();
					localTypes.set(sourceLocal, sourceType);
					builder.store(sourceLocal, source);
					builder.branch(builder.equal(source, builder.constNull(source.type)), missing, present);
					builder.select(missing);
					builder.throwValue(builder.toDyn(builder.constString("Null access")));
					builder.select(present);
					source = builder.load(sourceLocal, sourceType);
				}
				if (sameIrType(source.type,
					target)) source;
				else if (IrTypeTools.nullableElement(source.type) != null
					|| IrTypeTools.nullableElement(target) != null) abiBoundaryCast(builder, source, target);
				else if ((switch (source.type) {
					case Dyn: true;
					default: false;
				})) checkedCast(builder, source, target);
				else if ((switch (target) {
					case Dyn: true;
					default: false;
				})) builder.toDyn(source);
				else if (isUpcast(source.type,
					target)) builder.upcast(source,
					target);
				else if (referenceCastType(source.type) && referenceCastType(target)) checkedCast(builder,
					builder.toDyn(source),
					target);
				else if ((switch (source.type) {
					case I64: true;
					default: false;
				}) && (switch (target) {
					case I32: true;
					default: false;
				})) builder.int64ToInt(source);
				else if ((switch (source.type) {
					case I32: true;
					default: false;
				}) && (switch (target) {
					case I64: true;
					default: false;
				})) {
					var extended = builder.intToInt64(source);
					if (isUnsigned32(value.type))
						builder.bitAnd(extended,
							builder.unsignedShiftRight(builder.constInt(-1, I64), builder.constInt(32)));
					else
						extended;
				} else if ((switch (source.type) {
					case F64: true;
					default: false;
				}) && (switch (target) {
					case I32: true;
					default: false;
				})) builder.floatToInt(source);
				else if (source.type.match(F32) && target.match(I32))
					builder.floatToInt(builder.floatToFloat(source, F64));
				else if ((switch (source.type) {
					case I32: true;
					default: false;
				}) && (switch (target) {
					case F64: true;
					default: false;
				})) isUnsigned32(value.type) ? builder.unsignedToFloat(source) : builder.intToFloat(source);
				else if (source.type.match(I32) && target.match(F32))
					builder.floatToFloat(isUnsigned32(value.type)
						? builder.unsignedToFloat(source) : builder.intToFloat(source),
						F32);
				else if (source.type.match(I64) && (target.match(F64) || target.match(F32))) {
					var wide = TypeRelations.isUnsignedInteger(value.type)
						? builder.unsignedToFloat(source) : builder.int64ToFloat(source);
					target.match(F32) ? builder.floatToFloat(wide, F32) : wide;
				}
					else if (((switch (source.type) {
						case F64: true;
						default: false;
					}) && (switch (target) {
					case F32: true;
					default: false;
				})) || ((switch (source.type) {
					case F32: true;
					default: false;
				}) && (switch (target) {
					case F64: true;
					default: false;
				}))) builder.floatToFloat(source,
					target);
				else {
					var span = expression.span, position = span.file.lineColumnAt(span.start);
					throw new InternalError('Unsupported cast from ${source.type} to $target at ${span.file.path}:${position.line}:${position.column}',
						span);
				}
			case TSwitchExpression(subject, cases, defaultExpression):
				var subjectLocal = builder.internalLocal('switch-expression-subject'),
					resultLocal = builder.internalLocal('switch-expression-result'),
					subjectType = lowerType(subject.type),
					resultType = lowerType(expression.type);
				localTypes.set(resultLocal, resultType);
				var tuple = storeSwitchSubject(subjectLocal, subject, builder, localTypes);
				// The arms of every case in order, one per pattern, and the case each belongs to.
				var arms = [for (switchCase in cases) for (arm in switchCase.arms) arm],
					caseOf = [for (index in 0...cases.length) for (_ in cases[index].arms) index];
				// A case's result is lowered once: with several patterns, in a block of its own the other patterns' arms jump to.
				var results:Array<Null<IrBlockId>> = [for (_ in cases) null];
				function lowerCaseResult(caseIndex:Int, afterBlock:IrBlockId):Void {
					var shared = results[caseIndex], switchCase = cases[caseIndex];
					if (shared != null) {
						builder.jump(shared);
						return;
					}
					if (switchCase.arms.length > 1) {
						var block = builder.createOpenBlock();
						builder.jump(block);
						builder.select(block);
						results[caseIndex] = block;
					}
					var caseResult = abiBoundaryCast(builder, lowerExpression(switchCase.result, builder, localTypes),
						resultType);
					if (!builder.isTerminated()) {
						builder.store(resultLocal, caseResult);
						builder.jump(afterBlock);
					}
				}
				var tablePlan = switchTablePlan(subject.type, arms, defaultExpression != null);
				if (tablePlan != null) {
					// Arms that name constructors or integer constants: one jump table (`lowerTableSwitch`). Without a default an enum
					// switch's arms are exhaustive, and an integer one has a catch-all, so no value reaches the fallback.
					var afterBlock = builder.createBlock(), fallbackBlock = builder.createBlock();
					lowerTableSwitch(tablePlan, arms, subjectLocal, subjectType,
						fallbackBlock, false,
						builder, localTypes, armIndex -> lowerCaseResult(caseOf[armIndex], afterBlock));
					var fallback = defaultExpression;
					builder.select(fallbackBlock);
					if (fallback == null && tablePlan.catchAll < 0 && isNullableEnumType(subject.type))
						throwUnmatchedNull(builder);
					else if (fallback == null)
						builder.markUnreachable();
					else {
						var fallbackResult = abiBoundaryCast(builder, lowerExpression(fallback, builder, localTypes),
							resultType);
						if (!builder.isTerminated()) {
							builder.store(resultLocal, fallbackResult);
							builder.jump(afterBlock);
						}
					}
					builder.select(afterBlock);
					builder.load(resultLocal, resultType);
				} else {
					var entryBlock = builder.currentBlock(),
						nullAsFalse = readsNullAsFalse(subject.type, arms, defaultExpression != null),
						throwsAtFallback = defaultExpression == null
							&& (tuple || nullReachesFallback(subject.type, nullAsFalse));
					var bodyBlocks:Array<IrBlockId> = [];
					var matchBlocks:Array<IrBlockId> = [];
					var checkBlocks:Array<IrBlockId> = [entryBlock];
					for (armIndex in 0...arms.length) {
						var matchBlock = builder.createBlock();
						matchBlocks.push(matchBlock);
						bodyBlocks.push(arms[armIndex].guard == null ? matchBlock : builder.createBlock());
						if (armIndex + 1 < arms.length)
							checkBlocks.push(builder.createBlock());
					}
					// Keep all case and fallback blocks before their shared join. HashLink
					// treats a backward branch as a loop edge and requires its target to
					// dominate the branch.
					var fallbackBlock = builder.createBlock(),
						afterBlock = builder.createBlock();
					if (arms.length == 0)
						builder.jumpFrom(entryBlock, fallbackBlock);
					for (armIndex in 0...arms.length) {
						var arm = arms[armIndex],
							isExhaustiveFinalCase = defaultExpression == null && armIndex == arms.length - 1
								&& arm.guard == null,
							bodyBlock = bodyBlocks[armIndex],
							nextBlock = armIndex + 1 < arms.length
								? checkBlocks[armIndex + 1]
								: (defaultExpression == null && !throwsAtFallback ? afterBlock : fallbackBlock);
						var matchBlock = matchBlocks[armIndex];
						if (arm.arrayPattern != null)
							lowerSwitchArrayPattern(arm.arrayPattern, subjectLocal, subjectType, tuple, armIndex,
								checkBlocks[armIndex], matchBlocks[armIndex],
								nextBlock, builder, localTypes);
						else if (tuple) {
							// `case _`, the one other tuple case.
							builder.select(checkBlocks[armIndex]);
							builder.jump(matchBlock);
						} else {
							builder.select(checkBlocks[armIndex]);
							var subjectValue = builder.load(subjectLocal, subjectType);
							if (isNullableEnumType(subject.type) && arm.constructorIndex >= 0
								&& !isExhaustiveFinalCase) {
								var nonNullBlock = builder.createBlock();
								builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)), nextBlock,
									nonNullBlock);
								builder.select(nonNullBlock);
								subjectValue = builder.load(subjectLocal, subjectType);
							}
							var valueType = nullableSwitchValueType(subject.type),
								boolPattern = boolLiteral(arm.value);
							if (valueType != null && !isNullExpression(arm.value) && !arm.isCatchAll
								&& !isExhaustiveFinalCase) {
								var nonNullBlock = builder.createBlock();
								// A null that reads as false matches `case false`; otherwise it matches no constant.
								builder.branch(builder.equal(subjectValue, builder.constNull(subjectType)),
									nullAsFalse && boolPattern == false ? matchBlock : nextBlock,
									nonNullBlock);
								builder.select(nonNullBlock);
								subjectValue = abiBoundaryCast(builder, builder.load(subjectLocal, subjectType),
									lowerType(valueType));
							}
							// A catch-all binds and tests its guard in its match block, as every arm does.
							if (arm.isCatchAll)
								builder.jump(matchBlock);
							else if (isExhaustiveFinalCase) {
								// The last arm of an exhaustive switch takes what reaches it, but an enum subject is still read, so
								// a null one fails with a null access as Haxe's does.
								if (arm.constructorIndex >= 0 && isEnumType(subject.type)) {
									builder.enumIndex(subjectValue);
								}
								builder.jump(matchBlock);
							} else if (boolPattern != null)
								// `case true` and `case false` branch on the value itself.
								builder.branch(subjectValue, boolPattern ? matchBlock : nextBlock,
									boolPattern ? nextBlock : matchBlock);
							else {
								var comparisonValue = arm.constructorIndex >= 0
									&& isEnumType(subject.type) ? builder.enumIndex(subjectValue) : subjectValue;
								var caseValue = arm.constructorIndex >= 0
									? builder.constInt(arm.constructorIndex) : lowerExpression(arm.value,
									builder, localTypes);
								var matches = if (isNullExpression(arm.value)) builder.equal(comparisonValue,
									builder.constNull(subjectType));
								else if ((switch (comparisonValue.type) {
									case Bytes: true;
									default: false;
								})) builder.call("__string_equal", [comparisonValue, caseValue], Bool);
								else builder.equal(comparisonValue, caseValue);
								var predicateBlock = arm.predicates.length == 0 ? matchBlock : builder.createBlock();
								builder.branch(matches, predicateBlock, nextBlock);
								if (arm.predicates.length > 0)
									lowerEnumPredicates(subjectLocal, subjectType, arm.constructorIndex,
										arm.predicates, predicateBlock, matchBlock,
										nextBlock, builder, localTypes);
							}
						}
						builder.select(matchBlock);
						var subjectBinding = arm.subjectBinding;
						if (subjectBinding != null) {
							localTypes.set(subjectBinding, subjectType);
							initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder,
								localTypes);
						}
						if (arm.arrayPattern != null)
							lowerSwitchArrayPatternBindings(arm.arrayPattern, subjectLocal, subjectType, tuple,
								arm.span, builder, localTypes);
						else {
							for (binding in arm.bindings) {
								localTypes.set(binding.local, lowerType(binding.type));
								initializeLocal(binding.local,
									lowerEnumBinding(builder, builder.load(subjectLocal, subjectType),
									arm.constructorIndex, binding), builder, localTypes);
							}
						}
						var guard = arm.guard;
						if (guard != null) {
							builder.branch(lowerExpression(guard, builder, localTypes), bodyBlock, nextBlock);
							builder.select(bodyBlock);
						}
						lowerCaseResult(caseOf[armIndex], afterBlock);
					}
					var fallback = defaultExpression;
					if (throwsAtFallback) {
						builder.select(fallbackBlock);
						throwUnmatchedNull(builder);
					} else if (fallback != null) {
						builder.select(fallbackBlock);
						var fallbackResult = abiBoundaryCast(builder, lowerExpression(fallback, builder, localTypes),
							resultType);
						if (!builder.isTerminated()) {
							builder.store(resultLocal, fallbackResult);
							builder.jump(afterBlock);
						}
					}
					builder.select(afterBlock);
					builder.load(resultLocal, resultType);
				}
			case TClosureCall(callee, args):
				var operands:Array<TypedExpression> = [callee];
				for (argument in args)
					operands.push(argument);
				var loweredOperands = lowerOperands(operands, builder, localTypes),
					loweredArguments:Array<IrValue> = [];
				for (index in 1...loweredOperands.length)
					loweredArguments.push(loweredOperands[index]);
				builder.callClosure(loweredOperands[0], loweredArguments, lowerType(expression.type));
			case TToInterface(value, name):
				builder.toVirtual(lowerExpression(value, builder, localTypes), Virtual(name));
			case TNew(typeName, args, hasConstructor):
				var resultType = lowerType(expression.type),
					physicalName = switch resultType {
						case Obj(name): name;
						default: typeName;
					};
				if (facts.valueClasses.exists(physicalName)) {
					var constructed = hasConstructor ? builder.call('$physicalName.new',
						lowerOperands(args, builder, localTypes),
						Obj(physicalName)) : builder.valueInit(physicalName);
					switch resultType {
						case Dyn: builder.toDyn(constructed);
						default: constructed;
					}
				} else {
					var object = builder.newObject(physicalName),
						objectType:IrType = Obj(physicalName),
						objectLocal = builder.internalLocal('new-object');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					if (facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					if (hasConstructor) {
						var loweredArguments = lowerOperands(args, builder, localTypes),
							constructorArgs:Array<IrValue> = [builder.load(objectLocal, objectType)];
						for (argument in loweredArguments)
							constructorArgs.push(argument);
						builder.call('$physicalName.new', constructorArgs, Void);
					}
					var constructed = builder.load(objectLocal, objectType);
					(switch (resultType) {
						case Dyn: true;
						default: false;
					}) ? builder.toDyn(constructed) : constructed;
				}
			case TObjectLiteral(typeName, fields, isDynamic):
				if (isDynamic && profile.dynamicObjectLiterals) {
					var object = builder.call("__reflect_dynamic_object", [], IrType.Dyn),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, IrType.Dyn);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(field.value, builder, localTypes);
						builder.call("__reflect_set_field", [
							builder.load(objectLocal, IrType.Dyn),
							builder.constString(field.name),
							boxTyped(field.value.type, fieldValue, builder, localTypes)
						], Void);
					}
					builder.load(objectLocal, IrType.Dyn);
				} else if (isDynamic) {
					// Targets without native dynamic objects (Wasm) use the stdlib's runtime.DynamicObject.
					var objectType:IrType = Obj(StdlibNames.DYNAMIC_OBJECT),
						object = builder.call(StdlibNames.DYNAMIC_OBJECT_CREATE, [], objectType),
						objectLocal = builder.internalLocal('dynamic-object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(field.value, builder, localTypes);
						builder.call(StdlibNames.DYNAMIC_OBJECT_INITIALIZE, [
							builder.load(objectLocal, objectType),
							builder.constString(field.name),
							boxTyped(field.value.type, fieldValue, builder, localTypes)
						], Void);
					}
					builder.toDyn(builder.load(objectLocal, objectType));
				} else {
					var physicalName = switch expression.type {
						case TAnonymous(name, _): name;
						default: typeName;
					}, object = facts.valueClasses.exists(physicalName) ? builder.valueInit(physicalName)
						: builder.newObject(physicalName), objectType:IrType = Obj(physicalName),
						objectLocal = builder.internalLocal('object-literal');
					localTypes.set(objectLocal, objectType);
					builder.store(objectLocal, object);
					for (field in fields) {
						var fieldValue = lowerExpression(field.value, builder, localTypes);
						builder.fieldSet(builder.load(objectLocal, objectType), field.name, fieldValue);
					}
					if (facts.observableStateOwner(physicalName) != null)
						builder.call(StdlibNames.RECORD_OBSERVABLE_CREATION,
							[builder.toDyn(builder.load(objectLocal, objectType))], Void);
					builder.load(objectLocal, objectType);
				}
			case TTuple(_):
				throw new InternalError('A tuple is only a switch subject, at ${expression.span.file.path}:${expression.span.start}');
			case TArrayLiteral(values):
				var element = switch expression.type {
					case TArray(element): element;
					default: throw new InternalError("Array literal requires an array type");
				};
				if (values.length == 0)
					lowerArrayAllocation(builder, element, builder.constInt(0));
				else {
					var arrayType:IrType = Array(lowerArrayElement(element)),
						array = lowerArrayAllocation(builder,
							element, builder.constInt(values.length)),
						arrayLocal = builder.internalLocal('array-literal');
					localTypes.set(arrayLocal, arrayType);
					builder.store(arrayLocal, array);
					for (index in 0...values.length) {
						var elementValue = lowerExpression(values[index], builder, localTypes);
						builder.arraySet(builder.load(arrayLocal, arrayType), builder.constInt(index), elementValue);
					}
					builder.load(arrayLocal, arrayType);
				}
			case TMapLiteral(entries):
				var types = switch expression.type {
					case TMap(key, value): {key: key, value: value};
					default: throw new InternalError("Map literal requires a map type");
				}, resultType = lowerType(expression.type), map = lowerMapAllocation(builder, types.key, types.value,
					resultType), mapLocal = builder.internalLocal('map-literal');
				localTypes.set(mapLocal, resultType);
				builder.store(mapLocal, map);
				for (entry in entries) {
					var entryValues = lowerOperands([entry.key, entry.value], builder, localTypes),
						callArguments:Array<IrValue> = [builder.load(mapLocal, resultType)];
					for (entryValue in entryValues)
						callArguments.push(entryValue);
					lowerMapSet(builder, localTypes, callArguments[0], callArguments[1], callArguments[2], types.key,
						types.value);
				}
				builder.load(mapLocal, resultType);
			case TArrayComprehension(keyLocal, valueLocal, sourceIterable, condition, value, _):
				var iterable = arrayIteratorSource(sourceIterable);
				var walk = mapWalk(iterable),
					walkNames = mapWalkNames(builder),
					// The item of a comprehension over anything but a map, which always binds it.
					itemLocal = keyLocal ?? new TypedLocal('$' + 'comprehension-item:${expression.span.start}');
				var inputLocal = builder.internalLocal('comprehension-input'),
					resultLocal = builder.internalLocal('comprehension-result'),
					indexLocal = builder.internalLocal('comprehension-index'),
					iterator = switch iterable.type {
						case TIterator(_): true;
						default: false;
					},
						keyType = walk != null ? walk.key : switch iterable.type {
					case TArray(element): element;
					case TIterator(element): element;
					case TRange: TInt;
					default: throw new InternalError("Array comprehension requires an array or iterator iterable");
				},
					inputType:IrType = iterator ? lowerType(iterable.type) : Array(lowerArrayElement(keyType)),
					resultElement = switch expression.type {
					case TArray(element): element;
					default: throw new InternalError("Array comprehension requires an array result");
				},
					resultType:IrType = Array(lowerArrayElement(resultElement));
				localTypes.set(inputLocal, inputType);
				localTypes.set(resultLocal, resultType);
				localTypes.set(indexLocal, I32);
				if (walk == null)
					localTypes.set(itemLocal, lowerType(keyType));
				// `a...b` counts from the start value instead of materializing an Array<Int>.
				var rangeBounds:Null<{start:TypedExpression, end:TypedExpression}> = null;
				if (walk == null)
					switch iterable.expression {
						case TRange(start, end): rangeBounds = {start: start, end: end};
						default:
					}
				var rangeStartLocal = builder.internalLocal('comprehension-range-start'),
					rangeLengthLocal = builder.internalLocal('comprehension-range-length');
				if (rangeBounds != null) {
					var endLocal = builder.internalLocal('comprehension-range-end');
					for (name in [rangeStartLocal, rangeLengthLocal, endLocal])
						localTypes.set(name, I32);
					builder.store(rangeStartLocal, lowerExpression(rangeBounds.start, builder, localTypes));
					builder.store(endLocal, lowerExpression(rangeBounds.end, builder, localTypes));
					var positiveLength = builder.createBlock(),
						emptyLength = builder.createBlock(),
						lengthKnown = builder.createBlock();
					var difference = builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32));
					builder.branch(builder.less(difference, builder.constInt(0)), emptyLength, positiveLength);
					builder.select(emptyLength);
					builder.store(rangeLengthLocal, builder.constInt(0));
					builder.jump(lengthKnown);
					builder.select(positiveLength);
					builder.store(rangeLengthLocal,
						builder.sub(builder.load(endLocal, I32), builder.load(rangeStartLocal, I32)));
					builder.jump(lengthKnown);
					builder.select(lengthKnown);
				} else if (walk != null)
					startMapWalk(walk, walkNames, builder, localTypes);
				else
					builder.store(inputLocal, lowerExpression(iterable, builder, localTypes));
				var flattened = switch value.expression {
					case TArrayComprehension(_, _, _, _, _, true): true;
					case _: false;
				};
				// A body that can `break` or `continue` gives fewer values than the input has: they are appended.
				var jumps = ControlFlow.containsLoopJump(value)
					|| (condition != null && ControlFlow.containsLoopJump(condition));
				var capacity = !iterator
					&& condition == null
					&& !flattened
					&& !jumps ? (rangeBounds != null ? builder.load(rangeLengthLocal,
					I32) : walk != null ? lowerMapWalkCall(builder, walk, "size",
					[builder.load(walkNames.map, lowerType(walk.map.type))],
					I32) : builder.arraySize(builder.load(inputLocal, inputType))) : builder.constInt(0);
				builder.store(resultLocal, lowerArrayAllocation(builder, resultElement, capacity));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				var loop = jumps
					? comprehensionLoop(new TypedLocal('$' + 'comprehension-break:${expression.span.start}'),
					afterBlock,
					builder, localTypes) : null;
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				var index = builder.load(indexLocal, I32);
				if (rangeBounds != null)
					builder.branch(builder.less(index, builder.load(rangeLengthLocal, I32)), bodyBlock, afterBlock);
				else if (walk != null)
					stepMapWalk(walk, walkNames, bodyBlock, afterBlock, builder);
				else if (iterator)
					builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
				else
					builder.branch(builder.less(index, builder.arraySize(builder.load(inputLocal, inputType))),
						bodyBlock, afterBlock);
				builder.select(bodyBlock);
				if (rangeBounds != null)
					builder.store(itemLocal,
						builder.add(builder.load(rangeStartLocal, I32), builder.load(indexLocal, I32)));
				else if (walk != null)
					bindMapWalkEntry(walk, walkNames, keyLocal, valueLocal, builder, localTypes);
				else if (iterator) {
					var next = builder.iteratorNext(builder.load(inputLocal, inputType), lowerType(keyType));
					builder.store(itemLocal, next);
				} else
					builder.store(itemLocal, elementGet(builder, builder.load(inputLocal, inputType),
						builder.load(indexLocal, I32), lowerType(keyType)));
				if (loop != null)
					builder.loopContexts.push(loop);
				var conditionValue = condition;
				if (conditionValue == null) {
					if (flattened)
						appendFlattenedComprehension(value, resultLocal, resultType, resultElement, builder,
							localTypes);
					else if (jumps) {
						var loweredValue = lowerExpression(value, builder, localTypes);
						lowerArrayNativeCall(builder, resultElement, "push", [
							builder.load(resultLocal, resultType),
							loweredValue
						], I32);
					} else {
						var loweredValue = lowerExpression(value, builder, localTypes);
						builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
							loweredValue);
					}
				} else {
					var includeBlock = builder.createBlock(),
						excludeBlock = builder.createBlock(),
						nextBlock = builder.createBlock();
					builder.branch(lowerExpression(conditionValue, builder, localTypes), includeBlock, excludeBlock);
					builder.select(excludeBlock);
					builder.jump(nextBlock);
					builder.select(includeBlock);
					if (flattened)
						appendFlattenedComprehension(value, resultLocal, resultType, resultElement, builder,
							localTypes);
					else {
						var loweredValue = lowerExpression(value, builder, localTypes);
						lowerArrayNativeCall(builder, resultElement, "push", [
							builder.load(resultLocal, resultType),
							loweredValue
						], I32);
					}
					builder.jump(nextBlock);
					builder.select(nextBlock);
				}
				if (loop != null)
					endComprehensionLoop(loop, expression.span, builder);
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TMapComprehension(keyLocal, valueLocal, sourceIterable, condition, key, value):
				var iterable = arrayIteratorSource(sourceIterable);
				var walk = mapWalk(iterable),
					walkNames = mapWalkNames(builder),
					// The item of a comprehension over anything but a map, which always binds it.
					itemLocal = keyLocal ?? new TypedLocal('$' + 'map-comprehension-item:${expression.span.start}');
				var inputLocal = builder.internalLocal('map-comprehension-input'),
					resultLocal = builder.internalLocal('map-comprehension-result'),
					indexLocal = builder.internalLocal('map-comprehension-index'),
					iterator = switch iterable.type {
						case TIterator(_): true;
						default: false;
					},
						itemType = walk != null ? walk.key : switch iterable.type {
					case TArray(element): element;
					case TIterator(element): element;
					case TRange: TInt;
					default: throw new InternalError("Map comprehension requires an array or iterator iterable");
				},
					inputType:IrType = iterator ? lowerType(iterable.type) : Array(lowerArrayElement(itemType)),
					resultTypes:MapTypes = switch expression.type {
					case TMap(mapKey, mapValue): {key: mapKey, value: mapValue};
					default: throw new InternalError("Map comprehension requires a map result");
				},
					resultType = lowerType(expression.type);
				localTypes.set(inputLocal, inputType);
				localTypes.set(resultLocal, resultType);
				localTypes.set(indexLocal, I32);
				if (walk == null)
					localTypes.set(itemLocal, lowerType(itemType));
				if (walk != null)
					startMapWalk(walk, walkNames, builder, localTypes);
				else
					builder.store(inputLocal, lowerExpression(iterable, builder, localTypes));
				builder.store(resultLocal, lowerMapAllocation(builder, resultTypes.key, resultTypes.value, resultType));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				var loop = ControlFlow.containsLoopJump(key) || ControlFlow.containsLoopJump(value)
					|| (condition != null && ControlFlow.containsLoopJump(condition))
					? comprehensionLoop(new TypedLocal('$' + 'map-comprehension-break:${expression.span.start}'),
					afterBlock, builder,
					localTypes) : null;
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				if (walk != null)
					stepMapWalk(walk, walkNames, bodyBlock, afterBlock, builder);
				else if (iterator)
					builder.branch(builder.iteratorHasNext(builder.load(inputLocal, inputType)), bodyBlock, afterBlock);
				else
					builder.branch(builder.less(builder.load(indexLocal, I32),
						builder.arraySize(builder.load(inputLocal, inputType))), bodyBlock, afterBlock);
				builder.select(bodyBlock);
				if (walk != null)
					bindMapWalkEntry(walk, walkNames, keyLocal, valueLocal, builder, localTypes);
				else if (iterator) {
					var next = builder.iteratorNext(builder.load(inputLocal, inputType), lowerType(itemType));
					builder.store(itemLocal, next);
				} else
					builder.store(itemLocal, elementGet(builder, builder.load(inputLocal, inputType),
						builder.load(indexLocal, I32), lowerType(itemType)));
				if (loop != null)
					builder.loopContexts.push(loop);
				var conditionValue = condition;
				if (conditionValue == null) {
					setComprehensionMapEntry(builder, localTypes, resultTypes, resultLocal, resultType, key, value);
				} else {
					var includeBlock = builder.createBlock(),
						excludeBlock = builder.createBlock(),
						nextBlock = builder.createBlock();
					builder.branch(lowerExpression(conditionValue, builder, localTypes), includeBlock, excludeBlock);
					builder.select(excludeBlock);
					builder.jump(nextBlock);
					builder.select(includeBlock);
					setComprehensionMapEntry(builder, localTypes, resultTypes, resultLocal, resultType, key, value);
					builder.jump(nextBlock);
					builder.select(nextBlock);
				}
				if (loop != null)
					endComprehensionLoop(loop, expression.span, builder);
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TRange(start, end):
				var startLocal = builder.internalLocal('range-start'),
					endLocal = builder.internalLocal('range-end'),
					differenceLocal = builder.internalLocal('range-difference'),
					lengthLocal = builder.internalLocal('range-length'),
					resultLocal = builder.internalLocal('range-result'),
					indexLocal = builder.internalLocal('range-index'),
					resultType:IrType = Array(I32);
				for (name in [startLocal, endLocal, differenceLocal, lengthLocal, indexLocal])
					localTypes.set(name, I32);
				localTypes.set(resultLocal, resultType);
				builder.store(startLocal, lowerExpression(start, builder, localTypes));
				builder.store(endLocal, lowerExpression(end, builder, localTypes));
				builder.store(differenceLocal, builder.sub(builder.load(endLocal, I32), builder.load(startLocal, I32)));
				var positiveLength = builder.createBlock(),
					emptyLength = builder.createBlock(),
					allocateBlock = builder.createBlock();
				builder.branch(builder.less(builder.load(differenceLocal, I32), builder.constInt(0)), emptyLength,
					positiveLength);
				builder.select(emptyLength);
				builder.store(lengthLocal, builder.constInt(0));
				builder.jump(allocateBlock);
				builder.select(positiveLength);
				builder.store(lengthLocal, builder.load(differenceLocal, I32));
				builder.jump(allocateBlock);
				builder.select(allocateBlock);
				builder.store(resultLocal, lowerArrayAllocation(builder, TInt, builder.load(lengthLocal, I32)));
				builder.store(indexLocal, builder.constInt(0));
				var conditionBlock = builder.createOpenBlock(),
					bodyBlock = builder.createBlock(),
					afterBlock = builder.createBlock();
				builder.jump(conditionBlock);
				builder.select(conditionBlock);
				builder.branch(builder.less(builder.load(indexLocal, I32), builder.load(lengthLocal, I32)), bodyBlock,
					afterBlock);
				builder.select(bodyBlock);
				builder.arraySet(builder.load(resultLocal, resultType), builder.load(indexLocal, I32),
					builder.add(builder.load(startLocal, I32), builder.load(indexLocal, I32)));
				builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
				builder.jump(conditionBlock);
				builder.select(afterBlock);
				builder.load(resultLocal, resultType);
			case TNewArray(element, length):
				lowerArrayAllocation(builder, element, lowerExpression(length, builder, localTypes));
			case TNewMap(key, value):
				lowerMapAllocation(builder, key, value, lowerType(expression.type));
			case TField(object, name):
				var observableBit = observableFieldBit(object.type, name);
				if (observableBit != null) lowerObservableFieldRead(object, name, observableBit,
					lowerType(expression.type), builder, localTypes);
				else {
					var receiver = lowerOwnerReceiver(object, builder, localTypes);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}) && isErasedGenericOwner(object.type))
						builder.call(erasedOwnerOperation(object.type, "get", name), [receiver],
						lowerType(expression.type));
					else
						builder.fieldGet(receiver, name, lowerType(expression.type));
				}
			case TMethodCall(object, name, args):
				var place = optionalFieldPlace(object),
					arrayPlace = arrayValuePlace(object);
				if (place != null) {
					var owner = prepareOptionalFieldPlace(place, builder, localTypes),
						arguments = lowerOperands(args, builder, localTypes),
						declaring = optionalFieldOwner(owner.type, place.field),
						receiver = builder.load(owner.local, owner.type);
					if (!sameIrType(owner.type, Obj(declaring)))
						receiver = builder.upcast(receiver, Obj(declaring));
					builder.call(IrOptionalFieldStorage.placeMethodName(declaring, place.field, place.path, name),
						[receiver].concat(arguments),
						lowerType(expression.type));
				} else if (arrayPlace != null && simpleArrayValuePath(arrayPlace)) {
					// Preserve the evaluated array and index as the receiver's place, before evaluating method arguments.
					var operands = lowerOperands([arrayPlace.array, arrayPlace.index], builder, localTypes),
						rootType = lowerType(arrayPlace.root.type),
						rootLocal = new TypedLocal('$' + 'array-method-place-root:${scratch.arrayValuePlaceSerial++}'),
						receiverLocal =
							new TypedLocal('$' + 'array-method-place-receiver:${scratch.arrayValuePlaceSerial - 1}');
					var previous = builder.beginGenerated(ArrayValuePlaceReason);
					var root = elementGet(builder, operands[0], operands[1], rootType);
					builder.restoreSource(previous);
					localTypes.set(rootLocal, rootType);
					builder.store(rootLocal, root);
					var replacement = new TypedExpression(TLocal(rootLocal), arrayPlace.root.type,
						arrayPlace.root.span),
						receiver = lowerExpression(replaceArrayValueRoot(object, arrayPlace, replacement), builder,
							localTypes);
					localTypes.set(receiverLocal, receiver.type);
					builder.store(receiverLocal, receiver);
					var arguments = lowerOperands(args, builder, localTypes),
						separator = IrGenerator.lastSeparator(name);
					builder.methodCall(builder.load(receiverLocal, receiver.type),
						name.substring(separator + 1, name.length), arguments,
						lowerType(expression.type));
				} else {
					var receiver = lowerOwnerReceiver(object, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var callArgs = lowerOperands(args, builder, localTypes);
					if (builder.isTerminated())
						return receiver;
					var separator = IrGenerator.lastSeparator(name);
					var method = name.substring(separator + 1, name.length);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}) && isErasedGenericOwner(object.type))
						builder.call(erasedOwnerOperation(object.type, "call", method), [receiver].concat(callArgs),
						lowerType(expression.type));
					else {
						var typedInterface = typedInterfaceForCall(object.type, method, lowerType(expression.type),
							[for (argument in callArgs) argument.type]);
						if (typedInterface == null)
							builder.methodCall(receiver, method, callArgs,
								lowerType(expression.type),
								scratch.loweringScopedDisposal || temporaryValueCopy(object));
						else
							builder.call(IrTypedDispatch.callName(typedInterface, method,
								[for (argument in callArgs) argument.type],
								lowerType(expression.type)),
								[receiver].concat(callArgs), lowerType(expression.type));
					}
				}
			case TSuperCall(owner, args):
				// Arguments may branch; load `this` in the block that performs the call.
				var loweredArguments = lowerOperands(args, builder, localTypes);
				var receiverType = localTypes.get(TypedLocal.RECEIVER),
					physicalBase = switch receiverType {
						case Obj(name) if (facts.classBases.exists(name)): facts.classBases.get(name);
						default: owner;
					};
				builder.call(physicalBase + ".new",
					[builder.load(TypedLocal.RECEIVER, receiverType)].concat(loweredArguments),
					Void);
			case TIndex(array, index):
				var operands = lowerOperands([array, index], builder, localTypes);
				elementGet(builder, operands[0], operands[1], lowerType(expression.type));
			case TPostfixLocal(local, delta) if (!scratch.cells.exists(local)):
				var type = lowerType(expression.type),
					oldValue = builder.load(local, type),
					one = incrementOne(expression.type, builder);
				builder.store(local, stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixLocal(local, delta):
				var cell = builder.load(scratch.cellLocal(local), Obj(scratch.cells.get(local) ?? "")),
					oldValue = builder.fieldGet(cell, "value", lowerType(expression.type)),
					one = incrementOne(expression.type, builder);
				builder.fieldSet(cell, "value", stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixCaptured(name, delta):
				var owner = environmentType(localTypes, "Captured increment", name);
				var cell = builder.fieldGet(builder.load(TypedLocal.RECEIVER, owner), name, Obj(captureCell(name))),
					oldValue = builder.fieldGet(cell, "value", lowerType(expression.type)),
					one = incrementOne(expression.type, builder);
				builder.fieldSet(cell, "value", stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixStaticField(owner, name, delta):
				var oldValue = builder.globalGet(owner + "." + name, lowerType(expression.type)),
					one = incrementOne(expression.type, builder);
				builder.globalSet(owner + "." + name,
					stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TPostfixField(object, name, delta):
				var observableBit = observableFieldBit(object.type, name),
					projection = flatRawPointerProjection(object),
					optionalPlace = optionalFieldPlace(object),
					arrayPlace = arrayValuePlace(object);
				if (isErasedGenericOwner(object.type) && observableBit == null) {
					var receiver = lowerOwnerReceiver(object, builder, localTypes),
						type = lowerType(expression.type),
						oldValue = (switch (receiver.type) {
							case Dyn: true;
							default: false;
						}) ? builder.call(erasedOwnerOperation(object.type, "get", name), [receiver],
							type) : builder.fieldGet(receiver, name, type),
							one = incrementOne(expression.type, builder),
							after = stepped(expression.type, oldValue, one, delta, builder);
					if ((switch (receiver.type) {
						case Dyn: true;
						default: false;
					}))
						builder.call(erasedOwnerOperation(object.type, "set", name), [receiver, after], Void);
					else
						builder.fieldSet(receiver, name, after);
					oldValue;
				} else if (observableBit != null) {
					var receiver = lowerExpression(object, builder, localTypes),
						before = builder.fieldGet(receiver, name, lowerType(expression.type)),
						one = incrementOne(expression.type, builder),
						after = stepped(expression.type, before, one, delta, builder);
					lowerObservableFieldWrite(receiver, name, observableBit, expression.type, before, after, builder,
						localTypes);
				} else if (optionalPlace != null) {
					var owner = prepareOptionalFieldPlace(optionalPlace, builder, localTypes),
						field = IrInlineValueLayout.slotName(optionalPlace.field, optionalPlace.path.concat([name]),
							false),
						oldValue = builder.fieldGet(builder.load(owner.local, owner.type), field,
							lowerType(expression.type)),
						one = incrementOne(expression.type, builder);
					builder.fieldSet(builder.load(owner.local, owner.type), field,
						stepped(expression.type, oldValue, one, delta, builder));
					oldValue;
				} else if (projection != null) {
					var field = flatFieldAtPath(projection.recordName, projection.path.concat([name])),
						layout = field.field.nativeLayout;
					if (layout == null
						|| layout.inlineRecord
						|| (layout.size != 1 && layout.size != 2 && layout.size != 4 && layout.size != 8))
						throw new InternalError('Unsupported Flat increment field "${projection.recordName}.${name}"');
					var pointer = lowerExpression(projection.pointer, builder, localTypes),
						address = flatFieldPointer(pointer, field.offset, builder),
						oldValue = builder.memoryLoad(address, IrTypeTools.valueType(field.field.type), layout.size,
							layout.signed),
						one = incrementOne(expression.type, builder);
					builder.memoryStore(address, stepped(expression.type, oldValue, one, delta, builder),
						layout.size);
					oldValue;
				} else {
					var receiver = arrayPlace != null
						&& simpleArrayValuePath(arrayPlace) ? lowerArrayValueReceiver(object, arrayPlace, builder,
						localTypes) : lowerExpression(object, builder, localTypes),
						oldValue = builder.fieldGet(receiver, name, lowerType(expression.type)),
						one = incrementOne(expression.type, builder);
					builder.fieldSet(receiver, name,
						stepped(expression.type, oldValue, one, delta, builder));
					oldValue;
				}
			case TPostfixIndex(array, index, delta):
				var operands = lowerOperands([array, index], builder, localTypes),
					receiver = operands[0],
					offset = operands[1],
					oldValue = elementGet(builder, receiver, offset, lowerType(expression.type)),
					one = incrementOne(expression.type, builder);
				elementSet(builder, receiver, offset,
					stepped(expression.type, oldValue, one, delta, builder));
				oldValue;
			case TMapGet(map, key):
				var mapType = switch map.type {
					case TMap(keyType, valueType): {key: keyType, value: valueType};
					default: throw new InternalError("Map read requires a map value");
				};
				var operands = lowerOperands([map, key], builder, localTypes);
				lowerMapGet(builder, localTypes, operands[0], operands[1], mapType.key, mapType.value, expression.type);
			case TArrayLength(array):
				builder.arraySize(lowerExpression(array, builder, localTypes));
			case TStringLength(value):
				builder.call("__string_length", [lowerExpression(value, builder, localTypes)], I32);
			case TStringIndexOf(value, needle):
				builder.call("__string_index_of", lowerOperands([value, needle], builder, localTypes), I32);
			case TStringCharCodeAt(value, index):
				builder.call("__string_char_code_at", lowerOperands([value, index], builder, localTypes), I32);
			case TStringCharAt(value, index):
				builder.call("__string_char_at", lowerOperands([value, index], builder, localTypes), Bytes);
			case TStringFromCharCode(code):
				builder.call("__string_from_char_code", [lowerExpression(code, builder, localTypes)], Bytes);
			case TStringSubstring(value, start, end):
				var operands = lowerOperands(end == null ? [value, start] : [value, start, end], builder, localTypes);
				if (end == null)
					operands.push(builder.call("__string_length", [operands[0]], I32));
				builder.call("__string_substring", operands, Bytes);
			case TArrayPush(array, value):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.push requires an array value");
				}, operands = lowerOperands([array, value], builder, localTypes);
				lowerArrayNativeCall(builder, element, "push", operands, I32);
			case TArrayUnshift(array, value):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.unshift requires an array value");
				}, operands = lowerOperands([array, value], builder, localTypes);
				lowerArrayNativeCall(builder, element, "unshift", operands, I32);
			case TArrayPop(array):
				var element = switch array.type {
					case TArray(valueType): valueType;
					default: throw new InternalError("Array.pop requires an array value");
				}, resultType = lowerType(element), loweredArray = lowerExpression(array, builder, localTypes);
				lowerArrayNativeCall(builder, element, "pop", [loweredArray], resultType);
			case TArraySort(array, comparator): lowerArraySort(array, comparator, expression.span, builder, localTypes);
		}

	/** Insertion-sorted runs of this length seed the merge passes of `Array.sort`. */
	static inline final arraySortRun = 8;

	/**
	 * Lowers `Array.sort` to a stable bottom-up merge sort: insertion sort over runs of `arraySortRun` elements, then
	 * passes that merge neighbouring runs of doubling width. A merge copies its left run into one scratch array of the
	 * element type and merges it with the right run back into the array, so the right run's tail is already in place
	 * when the left run empties; a pair whose left run already ends at or before its right run's head is skipped. Ties
	 * take the left element, so equal elements keep their order. Elements stay typed: the comparator receives them through
	 * the ABI boundary casts it declares, and the scratch array has the element's own storage, so nothing is boxed.
	 */
	function lowerArraySort(array:TypedExpression, comparator:TypedExpression, span:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var element = switch array.type {
			case TArray(value): value;
			default: throw new InternalError("Array.sort requires an array");
		};
		return lowerArraySortValues(element, lowerType(comparator.type), span.start,
			lowerExpression(array, builder, localTypes), lowerExpression(comparator, builder, localTypes), builder,
			localTypes);
	}

	function lowerArraySortValues(element:CompilerType, comparatorType:IrType, spanStart:Int, arrayValue:IrValue,
			comparatorValue:IrValue, builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var elementType = lowerType(element),
			suffix = Std.string(spanStart);
		var arrayType:IrType = Array(lowerArrayElement(element));
		var comparatorArguments = switch comparatorType {
			case Function(arguments, _): arguments;
			default: throw new InternalError("Array.sort comparator must be a function");
		};
		function local(role:String, type:IrType):TypedLocal {
			var name = new TypedLocal('$' + 'sort-$role:$suffix');
			localTypes.set(name, type);
			return name;
		}
		var arrayLocal = local("array", arrayType),
			comparatorLocal = local("comparator", comparatorType),
			scratchLocal = local("scratch", arrayType),
			lengthLocal = local("length", I32),
			widthLocal = local("width", I32),
			lowLocal = local("low", I32),
			middleLocal = local("middle", I32),
			highLocal = local("high", I32),
			leftLocal = local("left", I32),
			rightLocal = local("right", I32),
			outLocal = local("out", I32),
			keyLocal = local("key", elementType);
		inline function int(name:TypedLocal):IrValue
			return builder.load(name, I32);
		inline function sorted():IrValue
			return builder.load(arrayLocal, arrayType);
		inline function scratch():IrValue
			return builder.load(scratchLocal, arrayType);
		inline function increment(name:TypedLocal):Void
			builder.store(name, builder.add(int(name), builder.constInt(1)));
		// Whether `cmp(a, b) > 0`, that is `a` sorts after `b`.
		function after(a:IrValue, b:IrValue):IrValue {
			var order = builder.callClosure(builder.load(comparatorLocal, comparatorType), [
				abiBoundaryCast(builder, a, comparatorArguments[0]),
				abiBoundaryCast(builder, b, comparatorArguments[1])
			], I32);
			return builder.less(builder.constInt(0), order);
		}
		function at(array:IrValue, index:IrValue):IrValue
			return elementGet(builder, array, index, elementType);
		builder.store(arrayLocal, arrayValue);
		builder.store(comparatorLocal, comparatorValue);
		builder.store(lengthLocal, builder.arraySize(sorted()));

		// Insertion sort over each run [low, high).
		var runCondition = builder.createOpenBlock(),
			runBody = builder.createBlock(),
			runShortEnd = builder.createBlock(),
			runFullEnd = builder.createBlock(),
			insertCondition = builder.createOpenBlock(),
			insertBody = builder.createBlock(),
			scanCondition = builder.createOpenBlock(),
			scanCompare = builder.createBlock(),
			shift = builder.createBlock(),
			insert = builder.createBlock(),
			runNext = builder.createBlock(),
			mergeEntry = builder.createBlock(),
			done = builder.createBlock();
		builder.store(lowLocal, builder.constInt(0));
		builder.jump(runCondition);
		builder.select(runCondition);
		builder.branch(builder.less(int(lowLocal), int(lengthLocal)), runBody, mergeEntry);
		builder.select(runBody);
		builder.branch(builder.less(builder.constInt(arraySortRun), builder.sub(int(lengthLocal), int(lowLocal))),
			runFullEnd, runShortEnd);
		builder.select(runFullEnd);
		builder.store(highLocal, builder.add(int(lowLocal), builder.constInt(arraySortRun)));
		builder.store(leftLocal, builder.add(int(lowLocal), builder.constInt(1)));
		builder.jump(insertCondition);
		builder.select(runShortEnd);
		builder.store(highLocal, int(lengthLocal));
		builder.store(leftLocal, builder.add(int(lowLocal), builder.constInt(1)));
		builder.jump(insertCondition);
		builder.select(insertCondition);
		builder.branch(builder.less(int(leftLocal), int(highLocal)), insertBody, runNext);
		builder.select(insertBody);
		builder.store(keyLocal, at(sorted(), int(leftLocal)));
		builder.store(rightLocal, builder.sub(int(leftLocal), builder.constInt(1)));
		builder.jump(scanCondition);
		builder.select(scanCondition);
		builder.branch(builder.lessEqual(int(lowLocal), int(rightLocal)), scanCompare, insert);
		builder.select(scanCompare);
		builder.branch(after(at(sorted(), int(rightLocal)), builder.load(keyLocal, elementType)), shift, insert);
		builder.select(shift);
		var scan = int(rightLocal);
		elementSet(builder, sorted(), builder.add(scan, builder.constInt(1)), at(sorted(), scan));
		builder.store(rightLocal, builder.sub(scan, builder.constInt(1)));
		builder.jump(scanCondition);
		builder.select(insert);
		elementSet(builder, sorted(), builder.add(int(rightLocal), builder.constInt(1)),
			builder.load(keyLocal, elementType));
		increment(leftLocal);
		builder.jump(insertCondition);
		builder.select(runNext);
		builder.store(lowLocal, int(highLocal));
		builder.jump(runCondition);

		// Merge passes; the scratch array holds one left run, which is shorter than the array.
		var mergeSetup = builder.createBlock(),
			passBody = builder.createOpenBlock(),
			pairCondition = builder.createOpenBlock(),
			pairBody = builder.createBlock(),
			pairFullEnd = builder.createBlock(),
			pairShortEnd = builder.createBlock(),
			pairCheck = builder.createBlock(),
			copyStart = builder.createBlock(),
			copyCondition = builder.createOpenBlock(),
			copyBody = builder.createBlock(),
			mergeStart = builder.createBlock(),
			mergeCondition = builder.createOpenBlock(),
			mergeRight = builder.createBlock(),
			mergeCompare = builder.createBlock(),
			takeRight = builder.createBlock(),
			takeLeft = builder.createBlock(),
			pairNext = builder.createBlock(),
			passNext = builder.createBlock();
		builder.select(mergeEntry);
		builder.branch(builder.less(builder.constInt(arraySortRun), int(lengthLocal)), mergeSetup, done);
		builder.select(mergeSetup);
		builder.store(scratchLocal, lowerArrayAllocation(builder, element, int(lengthLocal)));
		builder.store(widthLocal, builder.constInt(arraySortRun));
		builder.jump(passBody);
		builder.select(passBody);
		builder.store(lowLocal, builder.constInt(0));
		builder.jump(pairCondition);
		// A pair exists while a right run starts before the end: width < length - low.
		builder.select(pairCondition);
		builder.branch(builder.less(int(widthLocal), builder.sub(int(lengthLocal), int(lowLocal))), pairBody, passNext);
		builder.select(pairBody);
		builder.store(middleLocal, builder.add(int(lowLocal), int(widthLocal)));
		builder.branch(builder.less(int(widthLocal), builder.sub(int(lengthLocal), int(middleLocal))), pairFullEnd,
			pairShortEnd);
		builder.select(pairFullEnd);
		builder.store(highLocal, builder.add(int(middleLocal), int(widthLocal)));
		builder.jump(pairCheck);
		builder.select(pairShortEnd);
		builder.store(highLocal, int(lengthLocal));
		builder.jump(pairCheck);
		builder.select(pairCheck);
		builder.branch(after(at(sorted(), builder.sub(int(middleLocal), builder.constInt(1))),
			at(sorted(), int(middleLocal))), copyStart, pairNext);
		builder.select(copyStart);
		builder.store(leftLocal, builder.constInt(0));
		builder.jump(copyCondition);
		builder.select(copyCondition);
		builder.branch(builder.less(builder.add(int(lowLocal), int(leftLocal)), int(middleLocal)), copyBody,
			mergeStart);
		builder.select(copyBody);
		elementSet(builder, scratch(), int(leftLocal), at(sorted(), builder.add(int(lowLocal), int(leftLocal))));
		increment(leftLocal);
		builder.jump(copyCondition);
		builder.select(mergeStart);
		builder.store(leftLocal, builder.constInt(0));
		builder.store(rightLocal, int(middleLocal));
		builder.store(outLocal, int(lowLocal));
		builder.jump(mergeCondition);
		// Once the left run is empty the rest of the right run is already in place.
		builder.select(mergeCondition);
		builder.branch(builder.less(int(leftLocal), int(widthLocal)), mergeRight, pairNext);
		builder.select(mergeRight);
		builder.branch(builder.less(int(rightLocal), int(highLocal)), mergeCompare, takeLeft);
		builder.select(mergeCompare);
		builder.branch(after(at(scratch(), int(leftLocal)), at(sorted(), int(rightLocal))), takeRight, takeLeft);
		builder.select(takeRight);
		elementSet(builder, sorted(), int(outLocal), at(sorted(), int(rightLocal)));
		increment(rightLocal);
		increment(outLocal);
		builder.jump(mergeCondition);
		builder.select(takeLeft);
		elementSet(builder, sorted(), int(outLocal), at(scratch(), int(leftLocal)));
		increment(leftLocal);
		increment(outLocal);
		builder.jump(mergeCondition);
		builder.select(pairNext);
		builder.store(lowLocal, int(highLocal));
		builder.jump(pairCondition);
		builder.select(passNext);
		builder.store(widthLocal, builder.add(int(widthLocal), int(widthLocal)));
		builder.branch(builder.less(int(widthLocal), int(lengthLocal)), passBody, done);
		builder.select(done);
		return builder.constVoid();
	}

	/** The type of the receiver `fn` takes as its first argument, if it takes one. */
	function implicitReceiverType(fn:TypedFunction):Null<IrType> {
		var owner = fn.owner;
		if (owner == null || fn.isStatic || scratch.valueConstructor != null)
			return null;
		return Obj(fn.physicalOwner == null ? owner : fn.physicalOwner);
	}

	function requireLocalType(localTypes:IrLocalTypes, name:TypedLocal, message:String):IrType {
		if (!localTypes.exists(name))
			throw new InternalError(message);
		return localTypes.get(name);
	}

	/** The type of `local`. The error names it only when it is missing: these run for every local read. */
	function localType(localTypes:IrLocalTypes, local:TypedLocal, missing:String):IrType {
		var type = localTypes.get(local);
		if (type == null)
			throw new InternalError('$missing "${local.text}"');
		return type;
	}

	/** The type of `this`, the environment a closure reads `captured` from (`use` says how). */
	function environmentType(localTypes:IrLocalTypes, use:String, captured:String):IrType {
		var type = localTypes.get(TypedLocal.RECEIVER);
		if (type == null)
			throw new InternalError('$use "$captured" has no environment');
		return type;
	}

	function setComprehensionMapEntry(builder:IrLocalsBuilder, localTypes:IrLocalTypes, types:MapTypes,
			resultLocal:TypedLocal, resultType:IrType,
			key:TypedExpression, value:TypedExpression):Void {
		var operands = lowerOperands([key, value], builder, localTypes);
		lowerMapSet(builder, localTypes, builder.load(resultLocal, resultType), operands[0], operands[1], types.key,
			types.value);
	}

	function appendFlattenedComprehension(value:TypedExpression, resultLocal:TypedLocal, resultType:IrType,
			resultElement:CompilerType, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Void {
		var sourceType = lowerType(value.type),
			sourceLocal = builder.internalLocal('flattened-comprehension'),
			indexLocal = new TypedLocal(sourceLocal.text + ":index");
		localTypes.set(sourceLocal, sourceType);
		localTypes.set(indexLocal, I32);
		builder.store(sourceLocal, lowerExpression(value, builder, localTypes));
		builder.store(indexLocal, builder.constInt(0));
		var conditionBlock = builder.createOpenBlock(),
			bodyBlock = builder.createBlock(),
			afterBlock = builder.createBlock();
		builder.jump(conditionBlock);
		builder.select(conditionBlock);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(sourceLocal, sourceType))), bodyBlock, afterBlock);
		builder.select(bodyBlock);
		var element = elementGet(builder, builder.load(sourceLocal, sourceType), builder.load(indexLocal, I32),
			lowerType(resultElement));
		lowerArrayNativeCall(builder, resultElement, "push", [builder.load(resultLocal, resultType), element], I32);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(conditionBlock);
		builder.select(afterBlock);
	}

	function lowerSwitchArrayPattern(pattern:TypedSwitchArrayPattern, subjectLocal:TypedLocal, subjectType:IrType,
			tuple:Bool, caseIndex:Int, checkBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		builder.select(checkBlock);
		var firstElement = pattern.elements.length == 0 ? matchBlock : builder.createBlock();
		// A tuple pattern has the subject's length by typing, so only an array's length is tested.
		if (tuple)
			builder.jump(firstElement);
		else
			builder.branch(builder.equal(builder.arraySize(builder.load(subjectLocal, subjectType)),
				builder.constInt(pattern.elements.length)), firstElement,
				nextBlock);
		var elementCheck = firstElement;
		for (index in 0...pattern.elements.length) {
			var elementPattern = pattern.elements[index],
				successBlock = index + 1 == pattern.elements.length ? matchBlock : builder.createBlock();
			builder.select(elementCheck);
			if (elementPattern.isCatchAll)
				builder.jump(successBlock);
			else {
				var elementType = lowerType(elementPattern.type),
					elementValue = switchElement(builder, subjectLocal, subjectType, tuple, index, elementType);
				if (elementPattern.constructorIndex >= 0) {
					// Include the subject local in the compiler-generated name.  Case and
					// element indices restart for every switch, so using only those indices
					// lets two array-pattern switches in one function alias the same mutable
					// local.  The final local type then depends on whichever switch was
					// lowered last, and CFG verification quite correctly rejects an earlier
					// store with the wrong type.
					var elementLocal =
						new TypedLocal('$' + 'switch-array-pattern:${subjectLocal.text}:$caseIndex:$index');
					localTypes.set(elementLocal, elementType);
					builder.store(elementLocal, elementValue);
					// A constructor pattern does not match null, including inside a tuple/array.
					if (isNullableEnumType(elementPattern.type)) {
						var nonNullBlock = builder.createBlock();
						builder.branch(builder.equal(elementValue, builder.constNull(elementType)), nextBlock,
							nonNullBlock);
						builder.select(nonNullBlock);
						elementValue = builder.load(elementLocal, elementType);
					}
					var matches = builder.equal(builder.enumIndex(elementValue),
						builder.constInt(elementPattern.constructorIndex));
					if (elementPattern.predicates.length == 0)
						builder.branch(matches, successBlock, nextBlock);
					else {
						var predicateBlock = builder.createBlock();
						builder.branch(matches, predicateBlock, nextBlock);
						lowerEnumPredicates(elementLocal, elementType, elementPattern.constructorIndex,
							elementPattern.predicates, predicateBlock,
							successBlock, nextBlock, builder, localTypes);
					}
				} else {
					var value = elementPattern.value;
					if (value == null)
						throw new InternalError("Array switch pattern has neither a binding nor a value");
					var expected = lowerExpression(value, builder, localTypes),
						matches = if (isNullExpression(value)) builder.equal(elementValue,
							builder.constNull(elementType));
					else if (isStringPatternType(value.type)) builder.call("__string_equal",
						[elementValue, expected],
						Bool);
					else builder.equal(elementValue, expected);
					builder.branch(matches, successBlock, nextBlock);
				}
			}
			elementCheck = successBlock;
		}
	}

	/**
	 * Stores a switch subject in `name` and says whether it is a tuple. A tuple subject (`switch [a, b]`) is never built:
	 * its elements are evaluated in order, each into its own local (`tupleElementLocal`).
	 */
	function storeSwitchSubject(name:TypedLocal, subject:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Bool {
		switch subject.expression {
			case TTuple(values):
				for (index in 0...values.length) {
					var elementLocal = tupleElementLocal(name, index);
					localTypes.set(elementLocal, lowerType(values[index].type));
					builder.store(elementLocal, lowerExpression(values[index], builder, localTypes));
				}
				return true;
			default:
				localTypes.set(name, lowerType(subject.type));
				builder.store(name, lowerExpression(subject, builder, localTypes));
				return false;
		}
	}

	/**
	 * Where a switch without a default over a nullable enum, or over a tuple, runs out of arms. Typing checked that the arms
	 * cover every non-null value and every null below the subject (SwitchNullCoverage), so only a null subject, or a null
	 * tuple element the decision starts from, gets here. Haxe's matcher reads its enum index, which fails with a null access,
	 * so this throws the same.
	 */
	function throwUnmatchedNull(builder:IrLocalsBuilder):Void
		builder.throwValue(builder.toDyn(builder.constString("Null access")));

	/** The local a tuple subject's element `index` is evaluated into. */
	function tupleElementLocal(subject:TypedLocal, index:Int):TypedLocal
		return scratch.derivedLocal(subject, '${subject.text}:$index');

	/** Element `index` of an array pattern's subject: read from the array, or from its local for a tuple. */
	function switchElement(builder:IrLocalsBuilder, subjectLocal:TypedLocal, subjectType:IrType, tuple:Bool, index:Int,
			type:IrType):IrValue
		return tuple ? builder.load(tupleElementLocal(subjectLocal, index), type) : elementGet(builder,
			builder.load(subjectLocal, subjectType), builder.constInt(index), type);

	function lowerSwitchArrayPatternBindings(pattern:TypedSwitchArrayPattern, subjectLocal:TypedLocal,
			subjectType:IrType,
			tuple:Bool, caseSpan:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		for (index in 0...pattern.elements.length) {
			var elementPattern = pattern.elements[index],
				elementValue = switchElement(builder, subjectLocal, subjectType, tuple, index,
					lowerType(elementPattern.type));
			var elementSubject = elementPattern.subjectBinding;
			if (elementSubject != null) {
				localTypes.set(elementSubject, elementValue.type);
				builder.debugLocal(elementSubject, caseSpan, caseSpan.end);
				initializeLocal(elementSubject, elementValue, builder, localTypes);
			}
			for (binding in elementPattern.bindings) {
				localTypes.set(binding.local, lowerType(binding.type));
				builder.debugLocal(binding.local, caseSpan, caseSpan.end);
				initializeLocal(binding.local,
					lowerEnumBinding(builder, elementValue, elementPattern.constructorIndex,
					binding), builder, localTypes);
			}
		}
	}

	/**
	 * How a switch on an enum is a jump table on the constructor index, or null when it is not one: every arm names one
	 * constructor (with any argument patterns, bindings and guard) or `null`, and a catch-all, if any, is the last arm and
	 * unguarded. Arms run in source order: an arm whose patterns or guard fail hands over to the next arm that can match the same
	 * value, since no arm naming another constructor can.
	 */
	function switchTablePlan(subject:CompilerType, arms:Array<TypedSwitchArm>, hasFallback:Bool):Null<SwitchTablePlan> {
		if (!isEnumType(subject))
			return intSwitchTablePlan(subject, arms, hasFallback);
		if (arms.length < 2)
			return null;
		var nullable = isNullableEnumType(subject), catchAll = -1;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null)
				return null;
			if (arm.isCatchAll) {
				if (arm.guard != null || index != arms.length - 1)
					return null;
				catchAll = index;
			} else if (isNullExpression(arm.value)) {
				if (!nullable)
					return null;
			} else if (arm.constructorIndex < 0)
				return null;
		}
		var fallbacks:Array<Int> = [], entries:Array<Int> = [], nullArm = -1;
		for (index in 0...arms.length) {
			var arm = arms[index], isNull = !arm.isCatchAll && isNullExpression(arm.value), next = -1;
			if (!arm.isCatchAll)
				for (later in index + 1...arms.length) {
					var other = arms[later];
					if (other.isCatchAll
						|| (isNull ? !other.isCatchAll && isNullExpression(other.value) : !isNullExpression(other.value)
						&& other.constructorIndex == arm.constructorIndex)) {
						next = later;
						break;
					}
				}
			fallbacks.push(next);
			if (isNull) {
				if (nullArm < 0)
					nullArm = index;
			} else if (!arm.isCatchAll) {
				while (entries.length <= arm.constructorIndex)
					entries.push(-1);
				if (entries[arm.constructorIndex] < 0)
					entries[arm.constructorIndex] = index;
			}
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: nullArm >= 0 ? nullArm : catchAll,
			catchAll: catchAll,
			nullable: nullable,
			offset: null
		};
	}

	/**
	 * How a switch on an `Int` is a jump table on the value less the smallest case, or null when it is not one: every arm is an
	 * integer constant, with any guard, or a last unguarded catch-all, and the constants are dense enough that the table stays
	 * small. Without a default or a catch-all, a switch expression's arms are not known to cover every value, so it keeps the
	 * chain of comparisons.
	 */
	function intSwitchTablePlan(subject:CompilerType, arms:Array<TypedSwitchArm>,
			hasFallback:Bool):Null<SwitchTablePlan> {
		switch subject {
			case TInt:
			default:
				return null;
		}
		var catchAll = -1, keys:Array<Int> = [], low = 0, high = 0, constants = 0;
		for (index in 0...arms.length) {
			var arm = arms[index];
			if (arm.arrayPattern != null || arm.predicates.length > 0 || arm.bindings.length > 0
				|| arm.constructorIndex >= 0)
				return null;
			if (arm.isCatchAll) {
				if (arm.guard != null || index != arms.length - 1)
					return null;
				catchAll = index;
				keys.push(0);
				continue;
			}
			var value = intLiteral(arm.value);
			if (value == null)
				return null;
			if (constants == 0 || value < low)
				low = value;
			if (constants == 0 || value > high)
				high = value;
			constants++;
			keys.push(value);
		}
		if (constants < MIN_INT_TABLE_CASES || catchAll < 0 && !hasFallback)
			return null;
		var size = high - low + 1;
		if (size <= 0 || size > MAX_INT_TABLE_SIZE || size > constants * INT_TABLE_SPREAD)
			return null;
		var fallbacks:Array<Int> = [], entries = [for (_ in 0...size) -1];
		for (index in 0...arms.length) {
			var next = -1;
			if (index != catchAll)
				for (later in index + 1...arms.length)
					if (later == catchAll || keys[later] == keys[index]) {
						next = later;
						break;
					}
			fallbacks.push(next);
			if (index != catchAll && entries[keys[index] - low] < 0)
				entries[keys[index] - low] = index;
		}
		return {
			fallbacks: fallbacks,
			entries: entries,
			nullArm: catchAll,
			catchAll: catchAll,
			nullable: false,
			offset: low
		};
	}

	// An integer switch becomes a table from this many constants, spanning at most this many values per constant and in all.
	static inline final MIN_INT_TABLE_CASES = 3;
	static inline final INT_TABLE_SPREAD = 4;
	static inline final MAX_INT_TABLE_SIZE = 4096;

	/** The value of an integer constant pattern, or null for any other. */
	static function intLiteral(expression:TypedExpression):Null<Int>
		return switch expression.expression {
			case TIntLiteral(value): value;
			case TCast(value), TAbiCast(value): intLiteral(value);
			default: null;
		};

	/**
	 * Lowers the arms of a switch planned by `switchTablePlan`: a null subject goes to the null arm, any other to the arm the
	 * table names for its constructor; each arm tests its argument patterns, binds, tests its guard and runs `lowerArm`, and on a
	 * failed pattern or guard goes to its fallback arm. A value no arm takes goes to `defaultBlock`.
	 */
	function lowerTableSwitch(plan:SwitchTablePlan, arms:Array<TypedSwitchArm>, subjectLocal:TypedLocal,
			subjectType:IrType,
			defaultBlock:IrBlockId, debugBindings:Bool, builder:IrLocalsBuilder, localTypes:IrLocalTypes,
			lowerArm:Int->Void):Void {
		var entryBlocks = [for (_ in arms) builder.createBlock()],
			matchBlocks = [for (index in 0...arms.length) arms[index].predicates.length == 0
				? entryBlocks[index] : builder.createBlock()];
		function blockOf(arm:Int):IrBlockId
			return arm >= 0 ? entryBlocks[arm] : defaultBlock;
		var otherwise = blockOf(plan.catchAll);
		if (plan.nullable) {
			var tableBlock = builder.createBlock();
			builder.branch(builder.equal(builder.load(subjectLocal, subjectType), builder.constNull(subjectType)),
				blockOf(plan.nullArm), tableBlock);
			builder.select(tableBlock);
		}
		// A switch whose only arms are `null` and a catch-all has no case to dispatch on: it goes to the catch-all.
		if (plan.entries.filter(arm -> arm >= 0).length == 0)
			builder.jump(otherwise);
		else {
			var subject = builder.load(subjectLocal, subjectType), offset = plan.offset;
			builder.switchOn(offset == null ? builder.enumIndex(subject) : offset == 0 ? subject : builder.sub(subject,
				builder.constInt(offset)), [for (arm in plan.entries) arm >= 0 ? entryBlocks[arm] : otherwise],
				otherwise);
		}
		for (index in 0...arms.length) {
			var arm = arms[index], failure = blockOf(plan.fallbacks[index]);
			if (arm.predicates.length > 0)
				lowerEnumPredicates(subjectLocal, subjectType, arm.constructorIndex, arm.predicates, entryBlocks[index],
					matchBlocks[index], failure, builder, localTypes);
			builder.select(matchBlocks[index]);
			var subjectBinding = arm.subjectBinding;
			if (subjectBinding != null) {
				localTypes.set(subjectBinding, subjectType);
				initializeLocal(subjectBinding, builder.load(subjectLocal, subjectType), builder, localTypes);
				if (debugBindings)
					builder.debugLocal(subjectBinding, arm.span, arm.span.end);
			}
			if (arm.constructorIndex >= 0) {
				for (binding in arm.bindings) {
					localTypes.set(binding.local, lowerType(binding.type));
					if (debugBindings)
						builder.debugLocal(binding.local, arm.span, arm.span.end);
				}
				for (binding in arm.bindings)
					initializeLocal(binding.local,
						lowerEnumBinding(builder, builder.load(subjectLocal, subjectType), arm.constructorIndex,
						binding),
						builder, localTypes);
			}
			var guard = arm.guard;
			if (guard != null) {
				var bodyBlock = builder.createBlock();
				builder.branch(lowerExpression(guard, builder, localTypes), bodyBlock, failure);
				builder.select(bodyBlock);
			}
			lowerArm(index);
		}
	}

	function lowerEnumPredicates(subjectLocal:TypedLocal, subjectType:IrType, constructorIndex:Int,
			predicates:Array<TypedSwitchPredicate>, firstBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrLocalsBuilder, localTypes:IrLocalTypes):Void {
		var checkBlock = firstBlock;
		for (index in 0...predicates.length) {
			var predicate = predicates[index];
			builder.select(checkBlock);
			var field = abiBoundaryCast(builder, switchStepsValue(builder,
				enumPayload(builder, builder.load(subjectLocal, subjectType), constructorIndex, predicate.index,
				lowerType(predicate.fieldStorageType)), predicate.path), lowerType(predicate.type));
			var nestedConstructorIndex = predicate.nestedConstructorIndex,
				patternValue = predicate.value;
			// Nested payload constructors, enum constants and string constants need the same null rejection.
			if ((isNullableEnumType(predicate.type) || isNullableStringType(predicate.type))
				&& (nestedConstructorIndex != null || (patternValue != null && !isNullExpression(patternValue)))) {
				var nonNullLocal = new TypedLocal('$' + 'enum-pattern-nonnull:${builder.currentBlock().id}:$index'),
					fieldType = field.type,
					nonNullBlock = builder.createBlock();
				localTypes.set(nonNullLocal, fieldType);
				builder.store(nonNullLocal, field);
				builder.branch(builder.equal(field, builder.constNull(fieldType)), nextBlock, nonNullBlock);
				builder.select(nonNullBlock);
				field = builder.load(nonNullLocal, fieldType);
			}
			var matches = if (nestedConstructorIndex != null) builder.equal(builder.enumIndex(field),
				builder.constInt(nestedConstructorIndex));
			else if (predicate.arrayLength >= 0) builder.equal(builder.arraySize(field),
				builder.constInt(predicate.arrayLength));
			else {
				var predicateValue = predicate.value;
				if (predicateValue == null)
					throw new InternalError("Equality payload predicate has no value");
				var expected = lowerExpression(predicateValue, builder, localTypes);
				if (isStringPatternType(predicate.type) && !isNullExpression(predicateValue))
					builder.call("__string_equal", [field, expected], Bool);
				else if (isEnumType(predicate.type) && !isNullExpression(predicateValue))
					builder.equal(builder.enumIndex(field), builder.enumIndex(expected));
				else
					builder.equal(field, expected);
			}
			checkBlock = index + 1 == predicates.length ? matchBlock : builder.createBlock();
			builder.branch(matches, checkBlock, nextBlock);
		}
	}

	function lowerEnumBinding(builder:IrLocalsBuilder, subject:IrValue, constructorIndex:Int,
			binding:TypedSwitchBinding):IrValue {
		var field = enumPayload(builder, subject, constructorIndex, binding.index, lowerType(binding.fieldStorageType));
		return abiBoundaryCast(builder, switchStepsValue(builder, field, binding.path), lowerType(binding.type));
	}

	/**
		Follows a nested pattern's `path` from the payload `value` read before it. Each value along it is in its storage type,
		which a recursive generic enum erases to Dynamic, so it is cast back to the type the step reads from first.
	**/
	function switchStepsValue(builder:IrLocalsBuilder, value:IrValue, path:Array<TypedSwitchStep>):IrValue {
		for (step in path)
			value = switch step {
				case EnumField(enumType, constructorIndex, fieldIndex, storageType):
					enumPayload(builder, abiBoundaryCast(builder, value, lowerType(enumType)), constructorIndex,
						fieldIndex,
						lowerType(storageType));
				case ObjectField(objectType, name, storageType):
					builder.fieldGet(abiBoundaryCast(builder, value, lowerType(objectType)), name,
						lowerType(storageType));
				case ArrayElement(arrayType, index, storageType):
					elementGet(builder, abiBoundaryCast(builder, value, lowerType(arrayType)), builder.constInt(index),
						lowerType(storageType));
			};
		return value;
	}

	/**
	 * Payload `field` of `constructor` of the enum value `subject`. A payload of type `Void` has no storage
	 * (`ProgramFacts.enumVoidPayloads`): it reads as the unit value, and the payloads after it are stored one place earlier.
	 */
	function enumPayload(builder:IrLocalsBuilder, subject:IrValue, constructor:Int, field:Int, type:IrType):IrValue {
		var units = switch subject.type {
			case Enum(name): facts.enumVoidPayloads.get(name);
			default: null;
		};
		if (units == null)
			return builder.enumField(subject, constructor, field, type);
		var payloads = units[constructor];
		if (payloads[field])
			return builder.constVoid();
		var stored = 0;
		for (index in 0...field)
			if (!payloads[index])
				stored++;
		return builder.enumField(subject, constructor, stored, type);
	}

	/** Whether a constant pattern of `type` compares text: a String, an abstract over one, or a nullable of either. */
	function isStringPatternType(type:CompilerType):Bool
		return switch type {
			case TString: true;
			case TAbstract(_, _, representation), TNullable(representation): isStringPatternType(representation);
			default: false;
		};

	function isNullableStringType(type:CompilerType):Bool
		return switch type {
			case TNullable(element): isStringPatternType(element);
			default: false;
		};

	function isNullableEnumType(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isDirectEnumType(inner);
			default: false;
		};

	/**
	 * The value type a nullable switch subject compares its constant cases as (`Null<Int>`, `Null<String>`, or a nullable enum
	 * abstract over one), or null for any other subject. A constant case first rules out null, then compares the value.
	 */
	function nullableSwitchValueType(type:CompilerType):Null<CompilerType>
		return switch type {
			case TNullable(inner = TInt | TString | TBool | TAbstract(_, _, TInt | TString)): inner;
			default: null;
		};

	/**
	 * Whether a switch over `subject` reads a null subject as `false` rather than testing it apart. Haxe compiles a switch over
	 * `Null<Bool>` without `case null`, a default or an unguarded catch-all to `if (subject)`, where null is false; otherwise
	 * null skips the `true` and `false` arms and reaches `case null`, a catch-all or the default.
	 */
	function readsNullAsFalse(subject:CompilerType, arms:Array<TypedSwitchArm>, hasDefault:Bool):Bool {
		switch subject {
			case TNullable(TBool):
			default:
				return false;
		}
		if (hasDefault)
			return false;
		for (arm in arms)
			if (isNullExpression(arm.value) || arm.isCatchAll && arm.guard == null)
				return false;
		return true;
	}

	/**
	 * Whether a null subject can fall out of the arms of a switch without a default: one over a nullable enum, or over
	 * `Null<Bool>` unless null reads as false. It fails with a null access there, as in Haxe.
	 */
	function nullReachesFallback(subject:CompilerType, nullAsFalse:Bool):Bool
		return isNullableEnumType(subject) || !nullAsFalse && (switch subject {
			case TNullable(TBool): true;
			default: false;
		});

	static function isBoolType(type:CompilerType):Bool
		return switch type {
			case TBool | TNullable(TBool): true;
			default: false;
		};

	/** The value of a `case true` or `case false` pattern, or null for any other. */
	static function boolLiteral(expression:TypedExpression):Null<Bool>
		return switch expression.expression {
			case TBoolLiteral(value): value;
			case TNullableWrap(value), TCast(value), TAbiCast(value): boolLiteral(value);
			default: null;
		};

	function isEnumType(type:CompilerType):Bool
		return isDirectEnumType(type) || isNullableEnumType(type);

	function isDirectEnumType(type:CompilerType):Bool
		return switch type {
			case TInstance(Enum, _, _): true;
			case TAbstract(_, _, representation): isDirectEnumType(representation);
			default: false;
		};

	function isNullExpression(expression:TypedExpression):Bool
		return switch expression.expression {
			case TNullLiteral: true;
			case TNullableWrap(value), TCast(value), TAbiCast(value): isNullExpression(value);
			default: false;
		};

	function isNullableEnumExpression(expression:TypedExpression):Bool
		return if (isNullableEnumType(expression.type)) true;
	else switch expression.expression {
		case TCast(value), TAbiCast(value): isNullableEnumExpression(value);
		default: false;
	};

	function lowerNullableEnumEquality(a:TypedExpression, b:TypedExpression, left:IrValue, right:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue
		return lowerNullableEnumEqualityFlags(isNullableEnumExpression(a), isNullableEnumExpression(b), left, right,
			builder, localTypes);

	function lowerNullableEnumEqualityFlags(leftNull:Bool, rightNull:Bool, left:IrValue, right:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var leftLocal = new TypedLocal('$' + 'nullable-enum-left:${left.id}'),
			rightLocal = new TypedLocal('$' + 'nullable-enum-right:${right.id}'),
			resultLocal = new TypedLocal('$' + 'nullable-enum-equal:${left.id}'),
			nullBlock = builder.createBlock(),
			nonNullBlock = builder.createBlock();
		var otherNullBlock = leftNull && rightNull ? builder.createBlock() : null,
			bothNonNullBlock = leftNull && rightNull ? builder.createBlock() : null,
			joinBlock = builder.createBlock();
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		localTypes.set(resultLocal, Bool);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		var nullableValue = leftNull ? builder.load(leftLocal, left.type) : builder.load(rightLocal, right.type);
		builder.branch(builder.equal(nullableValue, builder.constNull(nullableValue.type)), nullBlock, nonNullBlock);
		builder.select(nullBlock);
		var nullResult = if (leftNull && rightNull) {
			var other = leftNull ? builder.load(rightLocal, right.type) : builder.load(leftLocal, left.type);
			builder.equal(other, builder.constNull(other.type));
		} else builder.constBool(false);
		builder.store(resultLocal, nullResult);
		builder.jump(joinBlock);
		builder.select(nonNullBlock);
		if (leftNull && rightNull) {
			var other = builder.load(rightLocal, right.type),
				otherNull = otherNullBlock ?? throw new InternalError("No block for a null right side"),
				bothNonNull = bothNonNullBlock ?? throw new InternalError("No block for two non-null sides");
			builder.branch(builder.equal(other, builder.constNull(other.type)), otherNull, bothNonNull);
			builder.select(otherNull);
			builder.store(resultLocal, builder.constBool(false));
			builder.jump(joinBlock);
			builder.select(bothNonNull);
			builder.store(resultLocal,
				builder.equal(builder.enumIndex(builder.load(leftLocal, left.type)),
				builder.enumIndex(builder.load(rightLocal, right.type))));
			builder.jump(joinBlock);
		} else {
			builder.store(resultLocal,
				builder.equal(builder.enumIndex(builder.load(leftLocal, left.type)),
				builder.enumIndex(builder.load(rightLocal, right.type))));
			builder.jump(joinBlock);
		}
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
	}

	/** A copy used directly as a receiver has no surviving place to receive its writes. */
	function temporaryValueCopy(value:TypedExpression):Bool
		return switch value.expression {
			case TCopy(_, _): true;
			case TCast(inner), TAbiCast(inner): temporaryValueCopy(inner);
			default: false;
		};

	function iteratorArraySource(source:TypedExpression):TypedExpression {
		var array = innermostArray(source);
		if (array == null)
			throw new InternalError('Iterator source must be an Array, got ${source.type}');
		return array;
	}

	/**
	 * The innermost Array under `source`'s conversions, whose element type is the most precise (an enum array, not its
	 * erased view), or null when there is none. A conversion stops the search when nothing under it is an Array: inside an
	 * abstract over an Array, the cast of `this` to its representation is the Array, and `this` itself is the abstract.
	 */
	function innermostArray(source:TypedExpression):Null<TypedExpression> {
		var inner = switch source.expression {
			case TToDynamic(value), TCast(value), TAbiCast(value), TNullableWrap(value): innermostArray(value);
			default: null;
		};
		return inner != null ? inner : switch source.type {
			case TArray(_): source;
			default: null;
		};
	}

	/**
	 * `lowered`, the value of an expression of type `type`, as a Dynamic. A sized value boxes from its width, not its
	 * register's type (ADR 0024 step 6).
	 */
	function boxTyped(type:CompilerType, lowered:IrValue, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var nullable = nullableWidth(type);
		return nullable != null ? boxNullableSized(lowered, nullable, builder,
			localTypes) : IrInstructions.toDynSized(builder, lowered, lowerArrayElement(type));
	}

	/** Whether a value of `type` boxes differently from its register's type: a sized integer, or a `Null` of one. */
	function boxesByWidth(type:CompilerType):Bool
		return nullableWidth(type) != null || IrTypeTools.isIntegerStorage(lowerArrayElement(type));

	/** The sized integer type a `Null` of `type` holds, or null when `type` is no `Null` of one. */
	function nullableWidth(type:CompilerType):Null<IrType>
		return switch type {
			case TNullable(inner) if (IrTypeTools.isIntegerStorage(lowerArrayElement(inner))): lowerArrayElement(inner);
			default: null;
		};

	function isUnsigned32(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isUnsigned32(representation);
			case TNativeScalar("u32" | "c_uint"): true;
			default: false;
		};

	/** Use a typed dispatch ABI only when the instantiated interface signature differs from its erased contract. */
	function typedInterfaceForCall(type:CompilerType, method:String, result:IrType,
			arguments:Array<IrType>):Null<String> {
		var name:Null<String> = switch type {
			case TInstance(NominalKind.Interface, interfaceName, _): interfaceName.name;
			case TNullable(inner),
				TAbstract(_, _, inner): return typedInterfaceForCall(inner, method, result, arguments);
			default: null;
		};
		if (name == null)
			return null;
		function find(current:String, visited:Map<String, Bool>):Null<compiler.types.TypedAst.TypedInterfaceMethod> {
			if (visited.exists(current))
				return null;
			visited.set(current, true);
			var declaration = facts.typedInterfaceContracts.get(current);
			if (declaration == null)
				return null;
			for (candidate in declaration.methods)
				if (candidate.name == method)
					return candidate;
			for (base in declaration.bases) {
				var candidate = find(base, visited);
				if (candidate != null)
					return candidate;
			}
			return null;
		}
		var contract = find(name, []);
		if (contract == null || contract.arguments.length != arguments.length)
			return null;
		if (!IrVerifier.sameType(lowerResult(contract.result), result))
			return name;
		for (index in 0...arguments.length)
			if (!IrVerifier.sameType(lowerType(contract.arguments[index]), arguments[index]))
				return name;
		return null;
	}

	/** Whether a method of a value of `type` can run a subclass's or an implementing class's method: a class (not a value type) or an interface. */
	function dispatchesVirtually(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): dispatchesVirtually(inner);
			case TInstance(NominalKind.Class, name, _): !facts.valueClasses.exists(name.name);
			case TInstance(NominalKind.Interface, _, _): true;
			default: false;
		};

	function isIdentityReference(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isIdentityReference(inner);
			case TInstance(NominalKind.Class, name, _): !facts.valueClasses.exists(name.name);
			case TInstance(NominalKind.Interface, _, _): true;
			default: false;
		};

	/**
	 * Whether `input`, a `Dynamic`, is of the runtime type `target` as `kind` tests: what `TTypeTest` lowers to, and each arm of
	 * the test against a type held as a value (`IrTypeDescriptors.isInstance`), so the two agree.
	 */
	public function typeTest(builder:compiler.ir.model.IrInstructionBuilder, input:IrValue, target:CompilerType,
			kind:TypeTestKind):IrValue {
		var intrinsic = switch kind {
			case Instance: "__std_is_of_type";
			case Exact: "__std_is_exact_type";
			case ExactObject: IrExactTypeFacts.TEST;
		};
		var origin = switch target {
			case TInstance(NominalKind.Class, name, _) if (facts.genericClasses.exists(name.name)): name.name;
			default: null;
		};
		if (origin != null)
			return builder.call(IrGenericOwnerErasure.typeTestName(origin, kind == Exact), [input], Bool);
		var tested = switch target {
			case TInstance(NominalKind.Enum, name, _): Enum(name.name);
			// A number type of a width tests as that width's runtime type, which its boxes have (ADR 0024 decision 5).
			default: lowerArrayElement(target);
		};
		return builder.call(intrinsic, [input, builder.typeValue(tested)], Bool);
	}

	public function lowerType(type:CompilerType):IrType
		return switch type {
			// The typer replaces every type variable before a body leaves it (Monomorphs).
			case TMonomorph(cell): throw new InternalError('Internal error: the type of ${cell.origin} reached IR generation unresolved');
			case TAbstract(declaration, _, _) if (isRawPointer(declaration)): RawPtr;
			case TAbstract(_, _, representation): lowerType(representation);
			case TInt: I32;
			case TInt64: I64;
			case TBool: Bool;
			case TFloat: F64;
			case TNativeScalar("f32"): F32;
			case TNativeScalar("i64" | "u64" | "c_long" | "c_ulong" | "c_long_long" | "c_ulong_long" | "c_size"): I64;
			case TNativeScalar("c_bool"): Bool;
			case TNativeScalar(_): I32;
			case TString: Bytes;
			case TBytes: ManagedBytes;
			case THlBytes: RawPtr;
			case TDynamic: Dyn;
			case TNativeAbstract(name): Abstract(name);
			case TNever: throw new InternalError("Never must be coerced before lowering");
			case TRange: Array(I32);
			case TVoid: Void;
			case TTypeParameter(owner,
				name): throw new InternalError('Unsubstituted type parameter "$owner.$name" reached IR lowering');
			case TInstance(kind, name, arguments):
				switch kind {
					case NominalKind.Class:
						// An owner alias is made only for a generic class with type arguments, so a class without any needs no signature string.
						var physical = arguments.length == 0
							? null : ownerAlias(type);
						physical == null
							&& isErasedGenericOwner(type) ? Dyn : Obj(physical == null ? name.name : physical);
					case NominalKind.Interface: Virtual(name.name);
					case NominalKind.Enum: Enum(compiler.types.typing.EnumRuntimeType.name(type));
					case NominalKind.NativeValue: throw new InternalError('Native value record "$name" cannot be lowered as a managed value');
					default: throw new InternalError('Unknown nominal kind $kind');
				}
			case TMap(key, value) if (isSpecializedMap(key, value)):
				Obj(specializedMapOwner(key, value));
			case TMap(key, value): Abstract(RuntimeType.requireMapName(key, value));
			case TKeyPath(root, value, _): Obj(compiler.types.KeyPathType.descriptorName(root, value));
			case TNull: Void;
			// Preserve the payload type in IR so stored optionals can acquire a flag and inline layout. The
			// existing backends still use the boxed dynamic representation until that lowering is implemented.
			case TNullable(element):
				var representation = TypeRelations.abstractRepresentation(element);
				switch representation {
					case TInstance(NominalKind.Class, name,
						_) if (facts.valueClasses.exists(name.name)): Nullable(Obj(name.name));
					default: TypeRelations.isReference(element)
						? lowerType(element) : nullablePrimitive(lowerType(element));
				}
			case TArray(element): Array(lowerArrayElement(element));
			case TIterator(element): Iterator(lowerArrayElement(element));
			case TFunction(arguments, result, _): Function([
				for (argument in arguments)
					if (!argument.match(TVoid)) lowerType(argument)
			],
				lowerResult(result));
			case TAnonymous(name, _): Obj(name);
		};

	/**
	 * The IR type a function's result is declared with: a sized integer keeps its width, as an array element does, so a box
	 * made from the result (a dynamic call, a closure called through `Dynamic`) holds the value (ADR 0024 step 6); a call's
	 * value is held in the compute type (`IrTypeTools.valueType`).
	 */
	public function lowerResult(result:CompilerType):IrType
		return lowerArrayElement(result);

	/** The IR type an array keeps `element` as: a sized integer keeps its width and signedness (ADR 0024 decision 7). */
	function lowerArrayElement(element:CompilerType):IrType
		return switch TypeRelations.abstractRepresentation(element) {
			case TNativeScalar("i8"): I8;
			case TNativeScalar("u8"): U8;
			case TNativeScalar("i16"): I16;
			case TNativeScalar("u16"): U16;
			case TNativeScalar("u32"): U32;
			case TNativeScalar("u64"): U64;
			default: lowerType(element);
		};

	/** An erased generic owner can reference any of its concrete specialized layouts. */
	/** Whether `type` reaches its members through the erased owner: a generic class at `Dynamic`; never a generic struct, whose one layout serves every instantiation. */
	function isErasedGenericOwner(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, arguments) if (facts.genericClasses.exists(name.name)
				&& !facts.valueClasses.exists(name.name)):
				var erased = false;
				for (argument in arguments)
					if ((switch (argument) {
						case TDynamic: true;
						default: false;
					}))
						erased = true;
				erased;
			default: false;
		};

	function erasedOwnerOperation(type:CompilerType, operation:String, member:String):String
		return switch type {
			case TInstance(NominalKind.Class, name, _): compiler.semantic.GeneratedNames.erasedOperation(name.name,
				operation, member);
			default: throw new InternalError("Erased generic operation requires a class owner");
		};

	function directBaseMethod(name:String, localTypes:IrLocalTypes):Bool {
		var current = switch localTypes.get(TypedLocal.RECEIVER) {
			case Obj(value): value;
			default: null;
		};
		while (current != null && facts.classBases.exists(current)) {
			current = facts.classBases.get(current);
			if (StringTools.startsWith(name, current + "."))
				return true;
		}
		return false;
	}

	/** Instance bodies keep their concrete receiver even when their shared parameters are Dynamic. */
	function lowerOwnerReceiver(expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue
		return switch expression.expression {
			case TLocal(local) if (local == TypedLocal.RECEIVER && isErasedGenericOwner(expression.type)
				&& localTypes.exists(TypedLocal.RECEIVER)):
				builder.load(TypedLocal.RECEIVER, localTypes.get(TypedLocal.RECEIVER));
			default: lowerExpression(expression, builder, localTypes);
		};

	/** `Nullable` of a boxed primitive, `Dyn` for anything else a nullable can hold. */
	function nullablePrimitive(element:IrType):IrType
		return switch element {
			case I32, I64, F64, F32, Bool: Nullable(element);
			default: Dyn;
		};

	function isRawPointer(declaration:compiler.types.DeclarationIndex.DeclarationId):Bool
		return StringTools.endsWith(declaration.name, "RawPtr");

	function unreachableValue(type:IrType, builder:IrLocalsBuilder):IrValue
		return switch type {
			case I32: builder.constInt(0);
			case Bool: builder.constBool(false);
			case F64: builder.constFloat(0.0);
			case Void: builder.constVoid();
			default: builder.constNull(type);
		};

	/** `value` after an increment (`delta` > 0) or a decrement by `one`, wrapped at the width of a narrow `type`. */
	function stepped(type:CompilerType, value:IrValue, one:IrValue, delta:Int, builder:IrLocalsBuilder):IrValue
		return wrapNarrow(delta > 0 ? builder.add(value, one) : builder.sub(value, one), type, builder);

	/**
	 * `value`, an Int that a narrow integer type's operation computed, wrapped at its width: sign-extended for Int8 and
	 * Int16, masked for UInt8 and UInt16 (ADR 0024). Any other type's value is returned as it is.
	 */
	function wrapNarrow(value:IrValue, type:CompilerType, builder:IrLocalsBuilder):IrValue
		return switch type {
			case TNativeScalar("i8"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(24)),
				builder.constInt(24));
			case TNativeScalar("i16"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(16)),
				builder.constInt(16));
			case TNativeScalar("u8"): builder.bitAnd(value, builder.constInt(0xff));
			case TNativeScalar("u16"): builder.bitAnd(value, builder.constInt(0xffff));
			case TNativeScalar(name) if (cLongBits(name) == 32):
				var shifted = builder.shiftLeft(value, builder.constInt(32));
				name == "c_long" ? builder.shiftRight(shifted,
					builder.constInt(32)) : builder.unsignedShiftRight(shifted,
					builder.constInt(32));
			default: value;
		};

	/**
	 * The bits of a C type held in an I64 (`c_long`, `c_ulong`, `c_size`) on the program's native ABI, 0 for any other type.
	 * Where they are 32, a value of the type is wrapped to them, as a narrow integer's is to its width: a C record would store
	 * no more, and the value is the same in a local, a field and a C call.
	 */
	function cLongBits(name:String):Int {
		if ((name != "c_long" && name != "c_ulong" && name != "c_size") || facts.nativeAbiTarget == "")
			return 0;
		var abi = nativeAbi;
		if (abi == null)
			nativeAbi = abi = compiler.ffi.HxiAbi.forTarget(facts.nativeAbiTarget);
		return name == "c_size" ? abi.pointerBits : abi.longBits;
	}

	/** The program's native ABI, made the first time a C long asks for it. */
	var nativeAbi:Null<compiler.ffi.HxiAbi> = null;

	function incrementOne(type:CompilerType, builder:IrLocalsBuilder):IrValue
		return switch type {
			case TInt, TNativeScalar("i8" | "u8" | "i16" | "u16" | "u32"): builder.constInt(1);
			case TInt64, TNativeScalar("u64"): builder.constInt(1, I64);
			case TNativeScalar("f32"): builder.constFloat(1.0, F32);
			default: builder.constFloat(1.0);
		};

	function lowerObservableFieldRead(object:TypedExpression, field:String, fieldBit:Int, resultType:IrType,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue
		return lowerObservableFieldReadValue(lowerExpression(object, builder, localTypes), field, fieldBit, resultType,
			builder, localTypes);

	function lowerObservableFieldReadValue(receiverValue:IrValue, field:String, fieldBit:Int, resultType:IrType,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var serial = scratch.observableAccessSerial++,
			receiverLocal = new TypedLocal('$' + 'observable-read-owner:$serial'),
			sourceLocal = new TypedLocal('$' + 'observable-read-source:$serial'),
			sourceType:IrType = Obj(StdlibNames.OBSERVABLE_SOURCE);
		localTypes.set(receiverLocal, receiverValue.type);
		localTypes.set(sourceLocal, sourceType);
		builder.store(receiverLocal, receiverValue);
		var trackingBlock = builder.createBlock(),
			readBlock = builder.createBlock();
		builder.branch(builder.call(StdlibNames.IS_TRACKING, [], Bool), trackingBlock, readBlock);
		builder.select(trackingBlock);
		builder.store(sourceLocal,
			builder.fieldGet(builder.load(receiverLocal, receiverValue.type), ObservableStateField, sourceType));
		var initializeBlock = builder.createBlock(),
			recordBlock = builder.createBlock();
		builder.branch(builder.equal(builder.load(sourceLocal, sourceType), builder.constNull(sourceType)),
			initializeBlock, recordBlock);
		builder.select(initializeBlock);
		var count = builder.methodCall(builder.load(receiverLocal, receiverValue.type), "$haxeonObservableFieldCount",
			[], I32);
		builder.store(sourceLocal,
			builder.call(StdlibNames.CREATE_OBSERVABLE_SOURCE, [count], sourceType));
		builder.fieldSet(builder.load(receiverLocal, receiverValue.type), ObservableStateField,
			builder.load(sourceLocal, sourceType));
		builder.jump(recordBlock);
		builder.select(recordBlock);
		builder.call(StdlibNames.RECORD_OBSERVABLE_READ, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit)
		], Void);
		builder.jump(readBlock);
		builder.select(readBlock);
		return builder.fieldGet(builder.load(receiverLocal, receiverValue.type), field, resultType);
	}

	function isCurrentObject(expression:TypedExpression):Bool
		return switch expression.expression {
			case TLocal(local) if (local == TypedLocal.RECEIVER): true;
			case TCast(inner), TAbiCast(inner): isCurrentObject(inner);
			default: false;
		};

	function observableFieldChanged(type:CompilerType, before:IrValue, after:IrValue, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		if (switch before.type {
			case F32 | F64 | Nullable(F32 | F64): true;
			default: false;
		})
			return builder.equal(lowerFloatMapKeyEquality(before, after, builder, localTypes),
			builder.constBool(false));
		if (usesDeclaredEquality(type))
			return builder.equal(builder.call(ValueEqualityGenerator.equalsName(type), [before, after], Bool),
				builder.constBool(false));
		if (isValueClassType(type))
			return builder.constBool(true);
		return switch type {
			case TDynamic:
				builder.equal(builder.call("__dynamic_equal", [builder.toDyn(before), builder.toDyn(after)], Bool),
					builder.constBool(false));
			case TInstance(NominalKind.Enum, name, _) | TNullable(TInstance(NominalKind.Enum, name, _)):
				if (facts.enumEquatableTypes.exists(name.name))
					builder.equal(builder.call(compiler.types.typing.EnumEqualityGenerator.equalsName(type),
						[
							before,
							after
						], Bool),
						builder.constBool(false));
				else builder.constBool(true);
			case TString, TNullable(TString):
				builder.equal(builder.call("__string_equal", [before, after], Bool), builder.constBool(false));
			case _:
				builder.equal(builder.equal(before, after), builder.constBool(false));
		};
	}

	function lowerObservableFieldWrite(receiver:IrValue, field:String, fieldBit:Int, fieldType:CompilerType,
			before:IrValue, after:IrValue,
			builder:IrLocalsBuilder, localTypes:IrLocalTypes):IrValue {
		var serial = scratch.observableAccessSerial++,
			receiverLocal = new TypedLocal('$' + 'observable-write-owner:$serial'),
			beforeLocal = new TypedLocal('$' + 'observable-write-before:$serial'),
			afterLocal = new TypedLocal('$' + 'observable-write-after:$serial'),
			beforeType = before.type,
			afterType = after.type;
		localTypes.set(receiverLocal, receiver.type);
		localTypes.set(beforeLocal, beforeType);
		localTypes.set(afterLocal, afterType);
		builder.store(receiverLocal, receiver);
		builder.store(beforeLocal, before);
		builder.store(afterLocal, after);
		var changed = observableFieldChanged(fieldType, builder.load(beforeLocal, beforeType),
			builder.load(afterLocal, afterType), builder, localTypes),
			changedLocal = new TypedLocal('$' + 'observable-write-changed:$serial'),
			doneBlock = builder.createBlock();
		localTypes.set(changedLocal, Bool);
		builder.store(changedLocal, changed);
		var sourceType:IrType = Obj(StdlibNames.OBSERVABLE_SOURCE),
			sourceLocal = new TypedLocal('$' + 'observable-write-source:$serial');
		localTypes.set(sourceLocal, sourceType);
		builder.store(sourceLocal,
			builder.fieldGet(builder.load(receiverLocal, receiver.type), ObservableStateField, sourceType));
		var statusLocal = new TypedLocal('$' + 'observable-write-status:$serial');
		localTypes.set(statusLocal, I32);
		builder.store(statusLocal, builder.call(StdlibNames.OBSERVABLE_WRITE_STATUS, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit),
			builder.toDyn(builder.load(receiverLocal, receiver.type))
		], I32));
		var blockedBlock = builder.createBlock(),
			allowedBlock = builder.createBlock(),
			wrongThreadBlock = builder.createBlock(),
			trackingBlock = builder.createBlock();
		builder.branch(builder.equal(builder.load(statusLocal, I32), builder.constInt(0)), allowedBlock, blockedBlock);
		builder.select(blockedBlock);
		builder.branch(builder.equal(builder.load(statusLocal, I32), builder.constInt(2)), wrongThreadBlock,
			trackingBlock);
		builder.select(wrongThreadBlock);
		var sourceLabel = switch receiver.type {
			case Obj(name): name + "." + field;
			default: field;
		};
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + sourceLabel
			+ " from a non-owner thread")));
		builder.select(trackingBlock);
		builder.throwValue(builder.toDyn(builder.constString("Cannot write Observable field " + field
			+ " inside a reactive tracking scope")));
		builder.select(allowedBlock);
		builder.fieldSet(builder.load(receiverLocal, receiver.type), field, builder.load(afterLocal, afterType));
		var invalidateBlock = builder.createBlock();
		builder.branch(builder.load(changedLocal, Bool), invalidateBlock, doneBlock);
		builder.select(invalidateBlock);
		builder.call(StdlibNames.INVALIDATE_OBSERVABLE, [
			builder.load(sourceLocal, sourceType),
			builder.constInt(fieldBit)
		], Void);
		builder.jump(doneBlock);
		builder.select(doneBlock);
		return builder.load(beforeLocal, beforeType);
	}

	/**
	 * Branches on a condition, lowering `&&`, `||` and `!` as control flow instead of building a Bool: each operand
	 * jumps straight to the right target, and a comparison that ends its block becomes the branch itself. Returns
	 * false when an operand diverged before the branch, so nothing after it is reachable.
	 */
	function lowerBranch(condition:TypedExpression, whenTrue:IrBlockId, whenFalse:IrBlockId, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):Bool {
		switch condition.expression {
			case TNot(value):
				return lowerBranch(value, whenFalse, whenTrue, builder, localTypes);
			case TAnd(left, right):
				var middle = builder.createBlock();
				if (!lowerBranch(left, middle, whenFalse, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(right, whenTrue, whenFalse, builder, localTypes);
			case TOr(left, right):
				var middle = builder.createBlock();
				if (!lowerBranch(left, whenTrue, middle, builder, localTypes))
					return false;
				builder.select(middle);
				return lowerBranch(right, whenTrue, whenFalse, builder, localTypes);
			default:
				var value = lowerExpression(condition, builder, localTypes);
				if (builder.isTerminated())
					return false;
				builder.branch(value, whenTrue, whenFalse);
				return true;
		}
	}

	function lowerLogical(left:TypedExpression, right:TypedExpression, and:Bool, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var resultLocal = builder.internalLocal('logical');
		localTypes.set(resultLocal, Bool);
		var operands:Array<TypedExpression> = [],
			pending:Array<TypedExpression> = [right, left];
		while (pending.length > 0) {
			var current:TypedExpression = cast pending.pop();
			switch current.expression {
				case TAnd(nestedLeft, nestedRight) if (and):
					pending.push(nestedRight);
					pending.push(nestedLeft);
				case TOr(nestedLeft, nestedRight) if (!and):
					pending.push(nestedRight);
					pending.push(nestedLeft);
				default:
					operands.push(current);
			}
		}
		var shortBlock = builder.createBlock(),
			joinBlock = builder.createBlock(),
			valueActive = true,
			valueExit:IrBlockId = builder.currentBlock();
		for (index in 0...operands.length) {
			var value = lowerExpression(operands[index], builder, localTypes);
			valueActive = !builder.isTerminated();
			valueExit = builder.currentBlock();
			if (!valueActive)
				break;
			if (index == operands.length - 1)
				builder.store(resultLocal, value);
			else {
				var nextBlock = builder.createBlock();
				if (and)
					builder.branch(value, nextBlock, shortBlock);
				else
					builder.branch(value, shortBlock, nextBlock);
				builder.select(nextBlock);
			}
		}
		if (valueActive)
			builder.jumpFrom(valueExit, joinBlock);
		builder.select(shortBlock);
		builder.store(resultLocal, builder.constBool(and ? false : true));
		var shortActive = !builder.isTerminated(),
			shortExit = builder.currentBlock();
		if (shortActive)
			builder.jumpFrom(shortExit, joinBlock);
		builder.select(joinBlock);
		return builder.load(resultLocal, Bool);
	}

	function arrayAllocatorName(element:CompilerType):String
		return "__array_alloc_" + RuntimeType.requireArrayName(element);

	/** Whether an array of `type` is a value array, whose operations need the element's declared value semantics. */
	function arrayValueElement(type:IrType):Bool
		return IrValueArrayProgramRewrite.holdsValueObjects(type, name -> {
			var object = inlineValueObjects.get(name);
			object != null && object.isValue;
		});

	function emptyReadOnlyArrayElement(value:TypedExpression, target:CompilerType):Null<CompilerType> {
		switch value.expression {
			case TArrayLiteral(values) if (values.length == 0):
			default:
				return null;
		}
		var element = switch target {
			case TAbstract(id, _, TArray(element)) if (id.name == "haxe.ds.ReadOnlyArray"): element;
			default: return null;
		};
		return arrayValueElement(lowerArrayElement(element)) ? null : element;
	}

	function lowerEmptyReadOnlyArray(builder:IrLocalsBuilder, element:CompilerType):IrValue {
		var elementType = lowerType(element),
			elementIr = lowerArrayElement(element),
			arrayType:IrType = Array(elementIr),
			allocator = profile.nativeArrayChecks && RuntimeType.requireArrayName(element) == "ref"
				&& !IrTypeTools.isDynamic(elementType) ? IrArrayFactory.NAME : arrayAllocatorName(element);
		return builder.call(IrArrayFactory.emptyHelperName(allocator, elementIr), [], arrayType);
	}

	function lowerArrayAllocation(builder:IrLocalsBuilder, element:CompilerType, length:IrValue):IrValue {
		var elementType = lowerType(element),
			arrayType:IrType = Array(lowerArrayElement(element));
		if (profile.nativeArrayChecks && RuntimeType.requireArrayName(element) == "ref"
			&& !IrTypeTools.isDynamic(elementType))
			return builder.call(IrArrayFactory.NAME, [length], arrayType);
		return builder.call(arrayAllocatorName(element), [length], arrayType);
	}

	/**
	 * `break` or `continue` as an expression: the jump its statement makes, then, as after a throw, the rest of the expression
	 * around it lowered on in a block nothing reaches, with a value of its type standing for the one it never gives.
	 */
	function lowerJumpExpression(jump:TypedStatement, expression:TypedExpression, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		lowerStatements([jump], builder, localTypes, expression.span.end);
		builder.select(builder.createBlock());
		return unreachableValue(lowerType(expression.type), builder);
	}

	/**
	 * The loop a comprehension whose body can `break` or `continue` is to them: a round's end is a block of its own,
	 * `continueBlock`, which `endComprehensionLoop` closes; the comprehension goes on with its step from there.
	 */
	function comprehensionLoop(breakFlag:TypedLocal, afterBlock:IrBlockId, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrLoopContext {
		localTypes.set(breakFlag, Bool);
		builder.store(breakFlag, builder.constBool(false));
		return {
			breakBlock: afterBlock,
			continueBlock: builder.createBlock(),
			breakFlag: breakFlag,
			trapDepth: builder.trapDepth(),
			breakUsed: false
		};
	}

	/**
	 * Ends a round of `loop`'s body (the comprehension at `span`): on to its end block, which leaves after a `break` and
	 * otherwise takes the step.
	 */
	function endComprehensionLoop(loop:IrLoopContext, span:compiler.core.Source.SourceSpan,
			builder:IrLocalsBuilder):Void {
		builder.loopContexts.pop();
		if (!builder.isTerminated())
			builder.jump(loop.continueBlock);
		var step = builder.createBlock();
		lowerLoopHeader(builder, span, loop.continueBlock, step, loop.breakBlock, loop);
		builder.select(step);
	}

	/**
	 * Closes a loop's header once its body has been lowered, so a loop that never breaks tests nothing: its
	 * `break` flag is only read when some `break` stored to it.
	 */
	/**
	 * Fills `header`, where a round of `loop` (the loop at `span`) ends: it is lowered after the body, but belongs to the loop
	 * itself, so a breakpoint on the body's last line does not bind to it.
	 */
	function lowerLoopHeader(builder:IrLocalsBuilder, span:compiler.core.Source.SourceSpan, header:IrBlockId,
			check:IrBlockId, after:IrBlockId,
			loop:IrLoopContext):Void {
		var previous = builder.enterSource(span);
		builder.select(header);
		if (loop.breakUsed)
			builder.branch(builder.load(loop.breakFlag, Bool), after, check);
		else
			builder.jump(check);
		builder.restoreSource(previous);
	}

	function arrayElementType(array:IrValue):Null<IrType>
		return switch array.type {
			case Array(element): element;
			default: null;
		};

	/** Reads one element. Array<Dynamic> views dispatch on the storage element type; a nested
	 * array is checked unless the target's storage records the element type of the arrays it holds
	 * (`TargetProfile.typedNestedArrayStorage`).
	 */
	function elementGet(builder:IrLocalsBuilder, array:IrValue, index:IrValue, type:IrType):IrValue {
		var element = arrayElementType(array);
		if (!profile.nativeArrayChecks || element == null)
			return builder.arrayGet(array, index, type);
		if (IrTypeTools.isDynamic(element)) {
			var value = builder.call("__array_get_any", [array, index], Dyn);
			return (switch (type) {
				case Dyn: true;
				default: false;
			}) ? value : abiBoundaryCast(builder, value, type);
		}
		var value = builder.arrayGet(array, index, type);
		return switch type {
			case Array(inner) if (!IrTypeTools.isDynamic(inner) && !profile.typedNestedArrayStorage):
				checkedCast(builder, builder.toDyn(value), type);
			default: value;
		};
	}

	/** Writes one element; Array<Dynamic> writes convert to the storage element type. */
	function elementSet(builder:IrLocalsBuilder, array:IrValue, index:IrValue, value:IrValue):Void {
		if (profile.nativeArrayChecks && IrTypeTools.isDynamic(arrayElementType(array)))
			builder.call("__array_set_any", [array, index, builder.toDyn(value)], Void);
		else
			builder.arraySet(array, index, value);
	}

	function arrayNativeName(element:CompilerType, operation:String):String
		return profile.nativeArrayChecks
			&& IrTypeTools.isDynamic(lowerType(element)) ? '__array_${operation}_any' : RuntimeType.arrayNative(element,
			operation);

	function nullableScalarEquality(left:TypedExpression, right:TypedExpression):Bool {
		if (isNullExpression(left) || isNullExpression(right))
			return false;
		var leftType = lowerType(left.type), rightType = lowerType(right.type);
		if (!IrTypeIdentity.same(leftType, rightType))
			return false;
		return isNullableScalar(leftType);
	}

	static function isNullableScalar(type:IrType):Bool
		return switch type {
			case Nullable(I32 | I64 | F32 | F64 | Bool): true;
			default: false;
		};

	/** Dynamic reactive values use ordinary dynamic equality, with a reflexive Float NaN case. */
	function lowerDynamicChangeEquality(left:IrValue, right:IrValue, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var id = scratch.arrayValuePlaceSerial++,
			leftLocal = new TypedLocal('$' + 'change-left:$id'),
			rightLocal = new TypedLocal('$' + 'change-right:$id'),
			resultLocal = new TypedLocal('$' + 'change-result:$id'),
			equalBlock = builder.createBlock(),
			leftTypeBlock = builder.createBlock(),
			rightTypeBlock = builder.createBlock(),
			leftNanBlock = builder.createBlock(),
			rightNanBlock = builder.createBlock(),
			unequalBlock = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		localTypes.set(resultLocal, Bool);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		function eq(a:TypedLocal, b:TypedLocal):IrValue
			return builder.call("__dynamic_equal", [builder.load(a, left.type), builder.load(b, right.type)], Bool);
		builder.branch(eq(leftLocal, rightLocal), equalBlock, leftTypeBlock);
		builder.select(leftTypeBlock);
		builder.branch(builder.call("__std_is_of_type", [builder.load(leftLocal, left.type), builder.typeValue(F64)],
			Bool), rightTypeBlock, unequalBlock);
		builder.select(rightTypeBlock);
		builder.branch(builder.call("__std_is_of_type", [builder.load(rightLocal, right.type), builder.typeValue(F64)],
			Bool), leftNanBlock, unequalBlock);
		builder.select(leftNanBlock);
		var leftFloat = builder.safeCast(builder.load(leftLocal, left.type), F64);
		builder.branch(builder.equal(leftFloat, leftFloat), unequalBlock, rightNanBlock);
		builder.select(rightNanBlock);
		var rightFloat = builder.safeCast(builder.load(rightLocal, right.type), F64);
		builder.branch(builder.equal(rightFloat, rightFloat), unequalBlock, equalBlock);
		builder.select(equalBlock);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(unequalBlock);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	/** Map Float equivalence includes NaNs while preserving null and signed-zero behavior. */
	function lowerFloatMapKeyEquality(left:IrValue, right:IrValue, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var id = scratch.arrayValuePlaceSerial++,
			resultLocal = new TypedLocal('$' + 'float-map-key-equality:$id'),
			leftLocal = new TypedLocal('$' + 'float-map-key-left:$id'),
			rightLocal = new TypedLocal('$' + 'float-map-key-right:$id'),
			equalBlock = builder.createBlock(),
			checkLeft = builder.createBlock(),
			checkRight = builder.createBlock(),
			unequalBlock = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(resultLocal, Bool);
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		function equal(a:TypedLocal, b:TypedLocal):IrValue {
			var first = builder.load(a, left.type),
				second = builder.load(b, right.type);
			return switch first.type {
				case Nullable(_): lowerNullableScalarEquality(first, second, builder, localTypes);
				default: builder.equal(first, second);
			};
		}
		builder.branch(equal(leftLocal, rightLocal), equalBlock, checkLeft);
		builder.select(checkLeft);
		builder.branch(equal(leftLocal, leftLocal), unequalBlock, checkRight);
		builder.select(checkRight);
		builder.branch(equal(rightLocal, rightLocal), unequalBlock, equalBlock);
		builder.select(equalBlock);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(unequalBlock);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	/** Typed nullable scalar equality compares payloads, preserving IEEE float equality and null semantics. */
	function lowerNullableScalarEquality(left:IrValue, right:IrValue, builder:IrLocalsBuilder,
			localTypes:IrLocalTypes):IrValue {
		var inner = switch left.type {
			case Nullable(value): value;
			default: throw new InternalError("Expected nullable scalar");
		}, id = scratch.arrayValuePlaceSerial++, resultLocal = new TypedLocal('$' + 'nullable-equality:$id'),
			leftLocal = new TypedLocal('$' + 'nullable-equality-left:$id'), rightLocal = new TypedLocal('$'
			+ 'nullable-equality-right:$id'), absent = builder.createBlock(), present = builder.createBlock(),
			compare = builder.createBlock(), missing = builder.createBlock(), done = builder.createBlock();
		localTypes.set(resultLocal, Bool);
		localTypes.set(leftLocal, left.type);
		localTypes.set(rightLocal, right.type);
		builder.store(leftLocal, left);
		builder.store(rightLocal, right);
		builder.branch(builder.equal(builder.load(leftLocal, left.type), builder.constNull(left.type)), absent,
			present);
		builder.select(absent);
		builder.store(resultLocal, builder.equal(builder.load(rightLocal, right.type), builder.constNull(right.type)));
		builder.jump(done);
		builder.select(present);
		builder.branch(builder.equal(builder.load(rightLocal, right.type), builder.constNull(right.type)), missing,
			compare);
		builder.select(missing);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(compare);
		builder.store(resultLocal,
			builder.equal(builder.safeCast(builder.load(leftLocal, left.type), inner),
			builder.safeCast(builder.load(rightLocal, right.type), inner)));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	function usesArraySearchEquality(element:CompilerType):Bool {
		var type = lowerType(element);
		return type.match(Dyn) || isNullableScalar(type) || arrayValueElement(type) || isEnumType(element);
	}

	/** Use the element's equality when its storage does not support a direct comparison. */
	function lowerValueArrayIndexOf(builder:IrLocalsBuilder, localTypes:IrLocalTypes, element:CompilerType,
			arguments:Array<IrValue>):IrValue {
		var array = arguments[0],
			needle = arguments[1],
			id = scratch.arrayValuePlaceSerial++,
			arrayLocal = new TypedLocal('$' + 'value-index-array:$id'),
			needleLocal = new TypedLocal('$' + 'value-index-needle:$id'),
			indexLocal = new TypedLocal('$' + 'value-index-position:$id'),
			resultLocal = new TypedLocal('$' + 'value-index-result:$id'),
			check = builder.createOpenBlock(),
			body = builder.createBlock(),
			found = builder.createBlock(),
			next = builder.createBlock(),
			done = builder.createBlock(),
			valueType = lowerType(element);
		localTypes.set(arrayLocal, array.type);
		localTypes.set(needleLocal, needle.type);
		localTypes.set(indexLocal, I32);
		localTypes.set(resultLocal, I32);
		builder.store(arrayLocal, array);
		builder.store(needleLocal, needle);
		builder.store(indexLocal, builder.constInt(0));
		builder.store(resultLocal, builder.constInt(-1));
		builder.jump(check);
		builder.select(check);
		builder.branch(builder.less(builder.load(indexLocal, I32),
			builder.arraySize(builder.load(arrayLocal, array.type))), body, done);
		builder.select(body);
		var source = builder.load(arrayLocal, array.type),
			index = builder.load(indexLocal, I32),
			value = valueType.match(Dyn) ? builder.call("__array_get_any", [source, index],
				Dyn) : elementGet(builder, source, index, valueType),
			needleValue = builder.load(needleLocal, needle.type),
			previous = builder.beginGenerated("value-array-index-equality"),
			equal = switch valueType {
				case Nullable(_) if (isNullableScalar(valueType)): lowerNullableScalarEquality(value, needleValue,
					builder, localTypes);
				case Dyn: builder.call("__dynamic_equal", [value, needleValue], Bool);
				default:
					builder.call(isEnumType(element) ? compiler.types.typing.EnumEqualityGenerator.equalsName(element)
						: ValueEqualityGenerator.equalsName(element), [value, needleValue], Bool);
			};
		builder.restoreSource(previous);
		builder.branch(equal, found, next);
		builder.select(found);
		builder.store(resultLocal, builder.load(indexLocal, I32));
		builder.jump(done);
		builder.select(next);
		builder.store(indexLocal, builder.add(builder.load(indexLocal, I32), builder.constInt(1)));
		builder.jump(check);
		builder.select(done);
		return builder.load(resultLocal, I32);
	}

	function lowerValueArrayRemove(builder:IrLocalsBuilder, localTypes:IrLocalTypes, element:CompilerType,
			arguments:Array<IrValue>):IrValue {
		var array = arguments[0],
			id = scratch.arrayValuePlaceSerial++,
			arrayLocal = new TypedLocal('$' + 'value-remove-array:$id'),
			foundLocal = new TypedLocal('$' + 'value-remove-position:$id'),
			resultLocal = new TypedLocal('$' + 'value-remove-result:$id'),
			found = builder.createBlock(),
			inBounds = builder.createBlock(),
			missing = builder.createBlock(),
			done = builder.createBlock();
		localTypes.set(arrayLocal, array.type);
		localTypes.set(foundLocal, I32);
		localTypes.set(resultLocal, Bool);
		builder.store(arrayLocal, array);
		builder.store(foundLocal, lowerValueArrayIndexOf(builder, localTypes, element, arguments));
		builder.branch(builder.less(builder.constInt(-1), builder.load(foundLocal, I32)), found, missing);
		builder.select(found);
		// User equality can change the array. Never pass a stale index to a lane
		// operation after the matching comparison returns.
		builder.branch(builder.less(builder.load(foundLocal, I32),
			builder.arraySize(builder.load(arrayLocal, array.type))), inBounds, missing);
		builder.select(inBounds);
		var valueType = lowerType(element);
		if (valueType.match(Dyn) || isNullableScalar(valueType)) {
			// Keep the storage representation and uninitialized value-array slots intact.
			builder.call("__array_remove_at_any", [builder.load(arrayLocal, array.type), builder.load(foundLocal, I32)],
				Void);
		} else if (isEnumType(element))
			lowerArrayNativeCall(builder, element, "splice", [
				builder.load(arrayLocal, array.type),
				builder.load(foundLocal, I32),
				builder.constInt(1)
			], lowerType(TArray(element)));
		else
			builder.call("__value_array_remove_at", [
				builder.load(arrayLocal, array.type),
				builder.load(foundLocal, I32)
			],
				Void);
		builder.store(resultLocal, builder.constBool(true));
		builder.jump(done);
		builder.select(missing);
		builder.store(resultLocal, builder.constBool(false));
		builder.jump(done);
		builder.select(done);
		return builder.load(resultLocal, Bool);
	}

	function lowerArrayNativeCall(builder:IrLocalsBuilder, element:CompilerType, operation:String,
			arguments:Array<IrValue>,
			resultType:IrType):IrValue {
		var nativeName = arrayNativeName(element, operation);
		// The any-array natives return Array<Dynamic>, even when the source array has a nullable element type.
		// Preserve that ABI in IR, then restore the semantic type at the call boundary.
		switch resultType {
			case Array(Nullable(_)) if (profile.nativeArrayChecks && IrTypeTools.isDynamic(lowerType(element))):
				var value = builder.call(nativeName, arguments, Array(Dyn));
				return referenceResultCast(builder, value, resultType);
			default:
		}
		var nativeResult = RuntimeType.requireArrayName(element) == "ref" ? switch resultType {
			case Array(_): return builder.call(nativeName, arguments, resultType);
			// The runtime hands back the stored element pointer, which a headerless value class cannot be cast from.
			case Obj(_) if (isHeaderlessValueClass(element)): return builder.call(nativeName, arguments, resultType);
			case Obj(_), Enum(_), ManagedBytes, Abstract(_), Virtual(_), Function(_, _), Nullable(_): Dyn;
			default: resultType;
		} : resultType;
		return referenceResultCast(builder, builder.call(nativeName, arguments, nativeResult), resultType);
	}
}

/** What `IrGenerator.switchTablePlan` and `lowerTableSwitch` read of a statement's or an expression's switch arm. */
/** A switch on an enum as a jump table (`IrGenerator.switchTablePlan`). Arms are by index; -1 is none (the default). */
typedef SwitchTablePlan = {
	/** Per arm, the arm to run when its argument patterns or guard fail. */
	final fallbacks:Array<Int>;

	/** Per constructor index, the first arm naming it. */
	final entries:Array<Int>;

	/** The arm a null subject goes to: the first `case null`, else the catch-all. */
	final nullArm:Int;

	final catchAll:Int;
	final nullable:Bool;

	/** Null for a switch on an enum's constructor index; for an `Int` switch, the smallest case, which is entry 0. */
	final offset:Null<Int>;
}

/** A loop over a map that walks its entries in place: the map, and its key and value types. */
private typedef MapWalk = {
	final map:TypedExpression;
	final key:CompilerType;
	final value:CompilerType;
}

/**
 * The locals of a walk over a map: the map, the walk record, the end of the entries the walk visits, the next position
 * to look at, and the current entry.
 */
private typedef MapWalkLocals = {
	final map:TypedLocal;
	final record:TypedLocal;
	final end:TypedLocal;
	final position:TypedLocal;
	final entry:TypedLocal;
}
