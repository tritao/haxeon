package compiler.ir;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.Ir;
import std.text.StringBuilder;

/** Source binding identity, lexical range, and SSA value after mutable stores vanish. */
typedef IrDebugBinding = {
	final identity:String;
	final name:String;
	final value:IrValue;

	/** The anchor (`SourceAnchor`) the scope's offsets count from, as `SourceLocation`'s do. */
	final anchor:Int;

	final scopeStart:Int;
	final scopeEnd:Int;
}

/** Whether a backend that drops uncalled functions must keep one, and whether it exports it to its host. */
enum abstract IrRetention(Int) from Int to Int {
	/** Kept only while something reaches it. */
	var Reachable = 0;

	/** Declared `@:keep`: kept even when nothing calls it. */
	var Keep = 1;

	/** Declared `@:expose`: kept and exported under its name so the host can call it. */
	var Expose = 2;
}

/** A generated value-array place operation and its logical operands. */
enum IrValueArraySlotOperation {
	Read(slot:Int, path:Array<String>, carrier:Bool);
	Write(slot:Int, path:Array<String>, carrier:Bool);
	Check(path:Array<String>, includeSelf:Bool);
	OptionalWrite(path:Array<String>, type:IrType);
	RequireScalar(type:IrType);
}

/**
 * What a HashLink scalar closure boundary helper (`IrScalarClosures`) does for the closure type its kind carries. `Erase` and `Restore`
 * also serve a nullable closure type, through the helper of its function type; the other roles serve a function type only.
 */
enum IrScalarClosureRole {
	/** `(Dynamic) -> Bool`: whether a Dynamic closure is the erased form of a closure of this type, so its original type holds. */
	SignatureCheck;

	/** `(closure) -> erased`: the closure as one taking and returning `Dynamic`, for a Dynamic escape. */
	Erase;

	/** `(Dynamic) -> closure`: a closure arriving from Dynamic, in this type's scalar call ABI. */
	Restore;

	/** The erased closure's call: its environment, then each argument as `Dynamic`, returning `Dynamic`. */
	ErasedCall;

	/** The restored closure's call: its environment, then the arguments in this type's scalar call ABI. */
	RestoredCall;
}

/**
 * What a portable lane-array runtime helper (`IrValueLaneRuntime`) does: the bounds, growth, overlap, validity and publication
 * policy shared between Wasm and the native-runtime C generator.
 */
enum IrValueLaneRole {
	CapacityFor;
	Reserve;
	PrepareWrite;
	ClearElement;
	ClearRange;
	Move;
	Resize;
	Insert;
	RemoveAt;
	Copy;
	Slice;
	Concat;
	Splice;
	Reverse;
}

/**
 * What an inline enum's case helper (`IrInlineEnumLowering.helper`) does with the enum's value record (its `inlineStorage`): the
 * lowering inlines it where it is one block, else calls it.
 */
enum IrInlineEnumCaseRole {
	/** `(payload...) -> record`: the record of case `constructor` holding its payload, in parameter order. */
	Construct(constructor:Int);

	/** `(record) -> payload`: payload `field` of case `constructor`, which the caller has checked is the active one. */
	Field(constructor:Int, field:Int);

	/** `() -> record`: the null value, tag zero. */
	NullValue;

	/** `(record) -> I32`: the case index, throwing on the null value. */
	Index;

	/** `(record) -> Bool`: whether the record is the null value. */
	IsNull;
}

/**
 * What a helper of an optional value field (`IrOptionalFieldStorage`) does at its place: the field its kind names, of the class
 * its kind names as the owner, and the path of value fields inside the field's value. Each takes the owner first.
 */
enum IrOptionalFieldRole {
	/** `(owner) -> T?`: the field read whole, as its optional value (the path is empty). */
	FieldRead;

	/** `(owner, T?) -> Void`: the field written whole (the path is empty). */
	FieldWrite;

	/**
	 * `(owner) -> type`: the value object at the place read whole, of the type declared there, or with `unwrapped` the value
	 * object a present optional value there is. The field's own place (the empty path) is read so, unwrapped.
	 */
	PlaceRead(unwrapped:Bool);

	/** `(owner, type) -> Void`: a value object written whole at the place, of the type declared there. */
	PlaceWrite;

	/** `(owner, arguments...) -> result`: the value method whose function is `method`, run on the place as its receiver. */
	PlaceMethod(method:String);
}

/**
 * What a nullable scalar helper does for its scalar `T` (`IrNullableScalarFlow`, which splits a nullable scalar into a flag and a
 * payload, and `IrNullableScalarFields`).
 */
enum IrNullableScalarRole {
	/** `(present, payload) -> T`: the payload, throwing when it is absent. */
	Require;

	/** `(present, payload, present, payload) -> Bool`: whether two split values are equal. */
	Equal;

	/** `(present, payload) -> T?`: the nullable scalar a split one is. */
	Make;

	/** `(T?) -> T`: the payload, or zero when it is null, as a field stored split holds it. */
	Payload;

	/**
	 * `(T?) -> T?`: the value with its payload kept to `size` bytes, sign-extended when `signed`, as a field of that storage
	 * holds it (`IrNullableScalarFields`).
	 */
	Normalize(size:Int, signed:Bool);
}

/**
 * What a function is, declared by the generator that made it. A function that serves an operation on a type is a `Provider` (the
 * provider table, `IrProviders`, is an index over these); the others are copies or boundary functions of another function, and a
 * function with no declaration is `Ordinary`. Every `$`-named function in the final IR must be something other than `Ordinary`
 * (`IrProviders.check`), so a pass never recognizes a generated function by the shape of its name.
 */
enum IrFunctionKind {
	/** A user function, or one whose name needs no declaration. */
	Ordinary;

	/** A copy of the generic source function `generic` (its canonical name) for particular type arguments. */
	GenericSpecialization(generic:String);

	SourceLambda;
	IterationAdapter;

	/**
	 * A method's second entry, which fills the arguments a call leaves out with their defaults and calls the method: it takes the
	 * call ABI the method takes, not a boundary helper's.
	 */
	DefaultArgumentsEntry;

	/** Serves `operation` for `subject`; two functions never serve the same operation for the same subject (`IrProviders.check`). */
	Provider(subject:IrType, operation:ProviderOperation);

	/** A generated value-array place operation: its element type, namespace and the operation with its logical operands. */
	ValueArraySlot(namespace:Int, element:IrType, operation:IrValueArraySlotOperation);

	/**
	 * The equality helpers of an enum, with the structured enum roles of the tag-storage passes: they carry the enum IR type they work on,
	 * and the provider table sees them as `Equals` / `ReflectEquals`, `DynamicUnbox`, and `EnumTagBox` / `EnumTagUnbox` of that enum.
	 */
	EnumEquality(reflective:Bool);

	EnumDynamicUnbox(type:IrType);
	EnumTagAdapter(type:IrType, box:Bool);

	/**
	 * The helper that boxes a value of the enum `type` as `Dynamic` (`(type) -> Dynamic`) or, with `view`, views an array of it as
	 * `Array<Dynamic>` (`(Array<Dynamic>) -> Array<Dynamic>`): what a call of the helper's name asks for (`IrEnumDynamicDispatch`).
	 */
	EnumDynamicBox(type:IrType, view:Bool);

	/** `(Dynamic) -> Bool`: whether a `Dynamic` is of the enum `type`, or, with `exact`, of exactly it (`IrEnumDynamicDispatch`). */
	EnumDynamicTest(type:IrType, exact:Bool);

	/**
	 * `(Dynamic, Dynamic) -> Bool`: the Dynamic equality of two values, by each requested enum's equality helper, or with
	 * `reflective` its reflective one (`IrEnumDynamicDispatch`), and the runtime's for any other value.
	 */
	EnumDynamicEquality(reflective:Bool);

	/** A case helper of the inline-stored enum `type` (`IrInlineEnumCaseRole`). */
	InlineEnumCase(type:IrType, role:IrInlineEnumCaseRole);

	/**
	 * A helper of the optional value field `field` of the class `owner` (`Obj`), at `path` inside the field's value
	 * (`IrOptionalFieldRole`, `IrOptionalFieldStorage`).
	 */
	OptionalField(owner:IrType, field:String, path:Array<String>, role:IrOptionalFieldRole);

	/** A helper of the nullable scalar `Nullable(scalar)` (`IrNullableScalarRole`). */
	NullableScalar(scalar:IrType, role:IrNullableScalarRole);

	/** A generated function that serves no type: runtime, ABI or backend plumbing (the entry's wrappers). */
	GeneratedHelper;

	/**
	 * A copy of the function `original` (its name) in a target's scalar call ABI: `IrScalarArguments`'s, also the one that keeps a
	 * value method's receiver whole, or Wasm's (`WasmScalarAbi`). `declaration` is the kind of the original, what the copy stands
	 * for (`IrFunction.declarationOf`); a pass reads that, never the copy's name. A helper made in the ABI with no reference-ABI
	 * function declares the name it would have there and `GeneratedHelper`.
	 */
	ScalarArguments(original:String, declaration:IrFunctionKind);

	/**
	 * A specialization of the function `original` for calls that pass some arguments fresh, which it takes apart
	 * (`IrFreshArgumentClones`). Unlike a copy in another ABI it stands for no other function: no entry or dispatcher table
	 * reaches it, and call sites splice none.
	 */
	FreshArguments(original:String);

	/** A copy of the function `original` in the optional scalar flow's ABI (`IrOptionalScalarFlow`); as `ScalarArguments`. */
	OptionalScalar(original:String, declaration:IrFunctionKind);

	/**
	 * A nullable scalar flow's specialization of a function, taking the nullable scalars it splits as a flag and a payload. With
	 * `scalarAbi`, of a function already in the scalar call ABI (a scalar-arguments copy or a scalar closure's restored call),
	 * which it stays in.
	 */
	NullableScalarArguments(scalarAbi:Bool);

	WasmClosureRestore;

	/** Compiler-declared semantic signatures of closure boundary functions. */
	ClosureAdapter(source:IrType, target:IrType);

	ClosureCast(target:IrType);
	ClosureVarargs(target:IrType);

	/** A HashLink scalar closure boundary helper: the logical closure type it serves and what it does for it. */
	ScalarClosure(type:IrType, role:IrScalarClosureRole);

	/** A portable lane-array runtime policy helper (`IrValueLaneRuntime`). */
	ValueLaneRuntime(role:IrValueLaneRole);
}

/**
 * How a function holds a frozen body it has not decoded: as a query store wrote it, decoded at the first read and then shared, or
 * packed (`IrPackedBody`), decoded at each read. Either answers opcode queries without decoding.
 */
interface IrBodySource {
	function body():IrBody;
	function mayContain(opcode:IrOpcode):Bool;

	/** The number the store table of `epoch` gave the body (`IrBody.storeNumber`), or -1 when it gave none: asked without decoding. */
	function numberIn(epoch:Int):Int;

	/** Notes the number the store table of `epoch` gave the body, for a source whose decodes are each a new body to carry it. */
	function numberedIn(epoch:Int, number:Int):Void;

	/** Conservative header pre-check against a decoded `other` body, rejecting mismatches without decompressing. */
	function matchesHeader(other:IrBody):Bool;
}

/**
 * Verified SSA function: its body (`IrBody`, docs/design/IR_CORE_COLUMNS.md), with its name, arguments and result read out.
 *
 * Between the stages that read bodies a function's body is not frozen unless a cache holds the function (`freezeBody`): the
 * stage after the one that made it owns it (`ofOwnedBody`) and edits it in place, and a function made from the edited body
 * replaces this one, which is not read again. A stage given a frozen body edits a copy.
 *
 * A session keeps a function's body packed between builds (`holdPacked`), and a build's own thread may hold it decoded for the
 * stage about to read it (`unpack`). Only one thread at a time writes which form a function holds, and only while no other thread
 * reads functions: a build's thread before it starts a stage's workers, or the thread that packs between builds, after the build's
 * thread is joined and before the next one is started. The locks that start and end the workers, and the join and start of a
 * build's thread, order those writes before every read, so a reader sees one form whole. A read of a body only a source holds
 * asks the source each time, and changes nothing here.
 */
class IrFunction {
	public final name:String;
	/** Immutable after construction. A rewrite with the same signature can share this array. */
	public final arguments:Array<IrValue>;
	public final result:IrType;

	/**
	 * The body this function is. A function a query store loaded has its body as the store wrote it, which the first read decodes
	 * (`ofStored`): a restarted build reads the bodies of the functions it works on, not of every function it holds. A packed one
	 * (`holdPacked`) is decoded at each read, unless the build's thread holds it decoded (`unpack`).
	 */
	public var body(get, never):IrBody;

	/** The body decoded, or null while only `storedBody` holds it. */
	var knownBody:Null<IrBody>;

	/** The body as a store or a pack holds it, or null for a function made from a body and never packed. */
	var storedBody:Null<IrBodySource>;

	inline function get_body():IrBody {
		var known = knownBody;
		return known != null ? known : sourcedBody();
	}

	function sourcedBody():IrBody {
		var source = storedBody;
		if (source == null)
			throw new InternalError('IR function $name has no body');
		return source.body();
	}

	/** Whether the body is held decoded: false for one only a query store or a pack holds (`unpack`). */
	public inline function bodyDecoded():Bool
		return knownBody != null;

	/** Whether the body is frozen, without decoding it: a body held undecoded always is. */
	public inline function bodyFrozen():Bool {
		var known = knownBody;
		return known == null || known.frozen;
	}

	/**
	 * Conservative header pre-check against `other` before `IrFunctionStateEquality.same` decodes a packed body:
	 * returns false only when the two bodies cannot compare equal.
	 */
	public function matchesDecodedHeader(other:IrFunction):Bool {
		var leftKnown = knownBody, rightKnown = other.knownBody;
		if (leftKnown == null && rightKnown != null) {
			var src = storedBody;
			return src == null || src.matchesHeader(rightKnown);
		}
		if (rightKnown == null && leftKnown != null) {
			var src = other.storedBody;
			return src == null || src.matchesHeader(leftKnown);
		}
		return true;
	}

	/**
	 * Holds the body decoded until it is held packed again (`holdPacked`), for a stage whose workers are about to read it: they
	 * then share one decode. Only the build's thread calls it, before the workers start.
	 */
	public function unpack():Void
		if (knownBody == null)
			knownBody = sourcedBody();

	/**
	 * The body to make a packed form of (`IrPackedBody.packAll`), which `holdPacked` then takes: null when the function has a
	 * source for it already.
	 */
	public inline function bodyToPack():Null<IrBody>
		return storedBody != null ? null : knownBody;

	/**
	 * Holds the body as `packed` (`bodyToPack`) has it, or as the source it already has, until a build reads it again: for a
	 * session that keeps this function past its build. Called between builds (`IrStageMemos.pack`), when no other thread reads
	 * functions.
	 */
	public function holdPacked(packed:Null<IrPackedBody>):Void {
		if (packed != null && storedBody == null)
			storedBody = packed;
		if (storedBody != null)
			knownBody = null;
	}

	/**
	 * Holds the body as what `replacement` gives for the source this function has, unless that is null, and lets go of the source:
	 * for a session whose store holds the body too (`IrFunctionTable.evict`). Called between builds, as `holdPacked` is.
	 */
	public function replaceSource(replacement:(IrBodySource) -> Null<IrBodySource>):Void {
		var source = storedBody, next = source == null ? null : replacement(source);
		if (next != null) {
			storedBody = next;
			knownBody = null;
		}
	}

	/**
	 * Takes each argument from `shared`, so that equal arguments of many functions are one value. A value is immutable, so what
	 * reads the array reads what it did. Called between builds, as `holdPacked` is.
	 */
	public function shareArguments(shared:IrSharedValues):Void {
		for (index in 0...arguments.length)
			arguments[index] = shared.of(arguments[index]);
	}

	/**
	 * The number the store table of `epoch` gave this function's body, or -1 when it gave none, without decoding a body the
	 * function holds packed or stored.
	 */
	public function bodyNumberIn(epoch:Int):Int {
		var known = knownBody;
		if (known != null)
			return known.storeEpoch == epoch ? known.storeNumber : -1;
		var source = storedBody;
		return source == null ? -1 : source.numberIn(epoch);
	}

	/** Notes the number the store table of `epoch` gave this function's body with the form that holds it undecoded, if one does. */
	public function bodyNumberedIn(epoch:Int, number:Int):Void {
		var source = storedBody;
		if (source != null)
			source.numberedIn(epoch, number);
	}

	/**
	 * The stage census's marks (`IrPassMeter.census`): `CENSUS_INPUT` while the function is in the input of the stage being
	 * counted, `CENSUS_READ` once its body was read since the census cleared it. Diagnostics only: nothing decides on it.
	 */
	public var census = 0;

	/** The symbol of its name (`IrSymbol.of`), looked up once. */
	public var symbol(get, never):IrSymbol;

	var knownSymbol:Null<IrSymbol> = null;

	inline function get_symbol():IrSymbol {
		var known = knownSymbol;
		return known != null ? known : giveSymbol();
	}

	function giveSymbol():IrSymbol {
		var made = IrSymbol.of(name);
		knownSymbol = made;
		return made;
	}

	/**
	 * A number no other function object of the process has: what a memo of a whole-program step keeps a function's contribution
	 * by, since a function is never changed once a stage hands it on (`IrStageMemos`).
	 */
	public final version:Int;

	@:processWide("numbers function objects; a number is never given twice and names only the object it was given to")
	static final versions = new std.thread.AtomicInt();

	/** A number no function object has, for a memo that numbers what it made besides functions (`IrInliner`). */
	public static function newVersion():Int
		return versions.increment();

	/** The last number given (`version`): every function made after this call has a greater one. */
	public static function versionsGiven():Int
		return versions.load();

	public static inline final CENSUS_INPUT = 1;
	public static inline final CENSUS_READ = 2;

	/** Declared `inline` in source; the inliner allows a larger body for such a function. */
	public final inlineHint:Bool;

	public final retention:IrRetention;

	/** What this function is; required, so a function made without saying what it is does not compile. */
	public final kind:IrFunctionKind;

	/** Declared non-nullability bitmask (`IrBody.nonNullMask`, ADR 0041). */
	public final nonNullMask:Int;

	public inline function hasNonNullReturn():Bool
		return (nonNullMask & IrBody.NON_NULL_RETURN) != 0;

	/** Whether the function is a `@:noGc` one, or a copy of one (`IrBody.NO_GC`). */
	public inline function isNoGc():Bool
		return (nonNullMask & IrBody.NO_GC) != 0;

	public inline function hasNonNullArgument(index:Int):Bool
		return index >= 0 && index < IrBody.MASKED_ARGUMENTS && (nonNullMask & (1 << (index + 1))) != 0;

	/** Whether the body is not null-checked (`IrBody.UNCHECKED`). */
	public inline function isUnchecked():Bool
		return (nonNullMask & IrBody.UNCHECKED) != 0;

	function new(name:String, arguments:Array<IrValue>, result:IrType, inlineHint:Bool, retention:IrRetention,
			kind:IrFunctionKind, nonNullMask:Int,
			body:Null<IrBody>, stored:Null<IrBodySource>) {
		this.name = name;
		this.arguments = arguments;
		this.result = result;
		this.inlineHint = inlineHint;
		this.retention = retention;
		this.kind = kind;
		this.nonNullMask = nonNullMask;
		knownBody = body;
		storedBody = stored;
		version = newVersion();
	}

	static function of(body:IrBody, previous:Null<IrFunction>):IrFunction
		return new IrFunction(body.name, body.decodeArguments(previous == null ? null : previous.arguments),
			IrTypeIds.type(body.result), body.inlineHint,
			body.retention, body.kind, body.nonNullMask,
			body, null);

	/** The function `body` is, which must be frozen. */
	public static function ofBody(body:IrBody, ?previous:IrFunction):IrFunction {
		if (!body.frozen)
			throw new InternalError('IR body ${body.name} is not frozen, so it is not a function yet');
		return of(body, previous);
	}

	/**
	 * A function a query store holds, made from its body's header (what `ofBody` reads of a body) without decoding the body:
	 * `source` gives the frozen body at the first read of `body`, with this name, signature and kind.
	 */
	public static function ofStored(name:String, arguments:Array<IrValue>, result:IrType, inlineHint:Bool,
			retention:IrRetention,
			kind:IrFunctionKind, source:IrBodySource, nonNullMask:Int = 0):IrFunction
		return new IrFunction(name, arguments, result, inlineHint, retention, kind, nonNullMask, null, source);

	/**
	 * The bodies only one of `functions` holds: what a backend that consumes them may edit in place (`IrBody.claim`) and let go once
	 * lowered (`IrBody.release`). A body two functions hold stays as it is.
	 */
	public static function soleBodies(functions:Array<IrFunction>):runtime.ObjectMap<IrBody, Bool> {
		var sole = new runtime.ObjectMap<IrBody, Bool>();
		for (fn in functions) {
			var body = fn.body;
			if (body != null)
				sole.set(body, !sole.exists(body));
		}
		return sole;
	}

	/** The function `body` is, which the stage after the one that made it owns and may edit in place (no cache holds it). */
	public static function ofOwnedBody(body:IrBody, ?previous:IrFunction):IrFunction
		return of(body, previous);

	/**
	 * Whether a row of this function may have `opcode`: false only when none of its body's rows has it. A pass that looks only at
	 * rows of some opcodes skips a function that cannot hold them unread.
	 */
	public inline function mayContain(opcode:IrOpcode):Bool {
		var known = knownBody, source = storedBody;
		return known != null || source == null ? body.mayContain(opcode) : source.mayContain(opcode);
	}

	/** This function's body, marked read for the stage census. */
	public function encodedBody():IrBody {
		census |= CENSUS_READ;
		return body;
	}

	/**
	 * Freezes this function's body (`freezeBody`) for a cache that keeps the function past this compile. A body a query store or a
	 * pack holds is frozen as it is held, and stays undecoded.
	 */
	public function freeze(?builder:IrBodyBuilder):Void
		if (knownBody != null)
			freezeBody(builder);

	/**
	 * Freezes this function's body, compacted when edits left garbage, for a cache that keeps the function past this compile: a
	 * stage that is given it then edits a copy (`IrBody.forEditing`).
	 */
	public function freezeBody(?builder:IrBodyBuilder):IrBody {
		var known = body;
		if (known.frozen)
			return known;
		var frozen = known.freeze(true, builder);
		knownBody = frozen;
		return frozen;
	}

	/**
	 * Whether `kind` is a private scalar call ABI function (taking flattened scalar arguments, value-lane carriers, or a
	 * HashLink result area): `ScalarArguments`, `ScalarClosure(_, RestoredCall)`, or `NullableScalarArguments(true)`.
	 */
	public static function isScalarAbiKind(kind:IrFunctionKind):Bool
		return switch kind {
			case ScalarArguments(_, _), ScalarClosure(_, RestoredCall), NullableScalarArguments(true): true;
			default: false;
		};

	/**
	 * What a function of `kind` stands for through every copy in another ABI it is of (`ScalarArguments`, `OptionalScalar`): the
	 * kind of the function first copied, or `kind` itself when it is no copy.
	 */
	public static function declarationOf(kind:IrFunctionKind):IrFunctionKind {
		while (true)
			switch kind {
				case ScalarArguments(_, declaration), OptionalScalar(_, declaration):
					kind = declaration;
				default:
					return kind;
			}
	}

	/** The name of the function a function named `name` of `kind` stands for through every copy (`declarationOf`). */
	public static function originalOf(name:String, kind:IrFunctionKind):String {
		while (true)
			switch kind {
				case ScalarArguments(original, declaration), OptionalScalar(original, declaration):
					name = original;
					kind = declaration;
				default:
					return name;
			}
	}

	/**
	 * The copies a function of `kind` went through from its declaration (`declarationOf`), outermost first, as text: two functions
	 * copied the same way from their declarations have the same, and a function that is no copy the empty text.
	 */
	public static function copyPath(kind:IrFunctionKind):String {
		var path = new StringBuilder();
		while (true)
			switch kind {
				case ScalarArguments(_, declaration):
					path.append("scalar-arguments/");
					kind = declaration;
				case OptionalScalar(_, declaration):
					path.append("optional-scalar/");
					kind = declaration;
				default:
					return path.toString();
			}
	}

	/** The operation this function serves for a type, as a row of the provider table, or `None` when it is not a provider. */
	public var provides(get, never):Provides<IrType>;

	function get_provides():Provides<IrType>
		return switch kind {
			case Provider(subject, operation): Serves(subject, operation);
			case ValueArraySlot(_, element, _): Serves(element,
				ProviderOperations.detailed(ProviderOperation.ValueArraySlot, name));
			// Two source enums can lower to one IR type, each with its own helper, so the helper's name (a function of the source type) is the detail.
			case EnumEquality(reflective): arguments.length == 2 ? Serves(arguments[0].type,
				ProviderOperations.detailed(reflective ? ProviderOperation.ReflectEquals : ProviderOperation.Equals,
				name)) : None;
			case EnumDynamicUnbox(type): Serves(type, ProviderOperation.DynamicUnbox);
			case EnumTagAdapter(type, box): Serves(type,
				box ? ProviderOperation.EnumTagBox : ProviderOperation.EnumTagUnbox);
			// A call of a box or view helper's name asks the type-aware walk for this operation of its enum.
			case EnumDynamicBox(type, view): Serves(type,
				view ? ProviderOperation.ViewDynamic : ProviderOperation.BoxDynamic);
			case InlineEnumCase(type, role): Serves(type,
				ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, inlineEnumCaseDetail(role)));
			case OptionalField(owner, field, path, role): Serves(owner,
				ProviderOperations.detailed(ProviderOperation.OptionalFieldHelper,
				optionalFieldDetail(field, path, role)));
			case NullableScalar(scalar, role): Serves(scalar,
				ProviderOperations.detailed(ProviderOperation.NullableScalarHelper, nullableScalarDetail(role)));
			default: None;
		};

	/** The detail words of an optional field helper's operation: its role, then its field, method and path. */
	public static function optionalFieldDetail(field:String, path:Array<String>, role:IrOptionalFieldRole):String
		return switch role {
			case FieldRead: "read:" + JsonText.strings([field].concat(path));
			case FieldWrite: "write:" + JsonText.strings([field].concat(path));
			case PlaceRead(unwrapped): (unwrapped ? "place-read-unwrapped:" : "place-read:")
				+ JsonText.strings([field].concat(path));
			case PlaceWrite: "place-write:" + JsonText.strings([field].concat(path));
			case PlaceMethod(method): "method:" + JsonText.strings([field, method].concat(path));
		};

	/** The detail word of a nullable scalar helper's operation: its role, and a normalizer's storage. */
	public static function nullableScalarDetail(role:IrNullableScalarRole):String
		return switch role {
			case Require: "require";
			case Equal: "equal";
			case Make: "make";
			case Payload: "payload";
			case Normalize(size, signed): 'normalize:$size:$signed';
		};

	/** The detail word of an inline enum case helper's operation: its role and the case and field it reads. */
	public static function inlineEnumCaseDetail(role:IrInlineEnumCaseRole):String
		return switch role {
			case Construct(constructor): 'construct:$constructor';
			case Field(constructor, field): 'field:$constructor:$field';
			case NullValue: "null";
			case Index: "index";
			case IsNull: "is-null";
		};

	/**
	 * This function's code as the function `name`, of `kind` and returning `result` when given (else its own), sharing its
	 * body's columns until either is edited.
	 */
	public function copyAs(name:String, ?kind:IrFunctionKind, ?result:IrType):IrFunction {
		var source = encodedBody();
		return ofBody(source.thawAs(name, kind == null ? this.kind : kind,
			result == null ? source.result : IrTypeIds.id(result), inlineHint, retention)
			.freeze(true), this);
	}
}
