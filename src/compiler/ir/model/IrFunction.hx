package compiler.ir.model;

import compiler.core.InternalError;
import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.model.Ir;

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

	/** A generated function that serves no type: runtime, ABI or backend plumbing (the entry's wrappers). */
	GeneratedHelper;

	/** A copy of a function for the scalar call ABI, an optional-scalar copy (of the named function), or a nullable-scalar one. */
	ScalarArguments;

	OptionalScalar(original:Null<String>);
	NullableScalarArguments;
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
 * Verified SSA function: its body (`IrBody`, docs/design/IR_CORE_COLUMNS.md), with its name, arguments and result read out.
 *
 * Between the stages that read bodies a function's body is not frozen unless a cache holds the function (`freezeBody`): the
 * stage after the one that made it owns it (`ofOwnedBody`) and edits it in place, and a function made from the edited body
 * replaces this one, which is not read again. A stage given a frozen body edits a copy.
 */
@:nullSafety(Strict)
class IrFunction {
	public final name:String;
	/** Immutable after construction. A rewrite with the same signature can share this array. */
	public final arguments:Array<IrValue>;
	public final result:IrType;

	/**
	 * The body this function is. A function a query store loaded has its body as the store wrote it until the first read, which
	 * decodes it (`ofStored`): a restarted build reads the bodies of the functions it works on, not of every function it holds.
	 */
	public var body(get, never):IrBody;

	var knownBody:Null<IrBody>;

	var storedBody:Null<() -> IrBody>;

	inline function get_body():IrBody {
		var known = knownBody;
		return known != null ? known : decodeStored();
	}

	function decodeStored():IrBody {
		var decode = storedBody;
		if (decode == null)
			throw new InternalError('IR function $name has no body');
		var decoded = decode();
		knownBody = decoded;
		storedBody = null;
		return decoded;
	}

	/** Whether the body is decoded: false for a function a query store loaded whose body nothing has read yet. */
	public inline function bodyDecoded():Bool
		return knownBody != null;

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

	@:processWide("numbers function objects under a data-owning lock; a number is never given twice and names only the object it was given to")
	static final versions = new portable.Locked<{last:Int}>({last: 0});

	/** A number no function object has, for a memo that numbers what it made besides functions (`IrInliner`). */
	public static function newVersion():Int
		return versions.with(state -> ++state.last);

	/** The last number given (`version`): every function made after this call has a greater one. */
	public static function versionsGiven():Int
		return versions.with(state -> state.last);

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

	public inline function hasNonNullArgument(index:Int):Bool
		return index >= 0 && index < 30 && (nonNullMask & (1 << (index + 1))) != 0;

	function new(name:String, arguments:Array<IrValue>, result:IrType, inlineHint:Bool, retention:IrRetention,
			kind:IrFunctionKind, nonNullMask:Int,
			body:Null<IrBody>, stored:Null<() -> IrBody>) {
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
	 * `decode` gives the frozen body at the first read of `body`, with this name, signature and kind.
	 */
	public static function ofStored(name:String, arguments:Array<IrValue>, result:IrType, inlineHint:Bool,
			retention:IrRetention,
			kind:IrFunctionKind, @:escaping decode:() -> IrBody, nonNullMask:Int = 0):IrFunction
		return new IrFunction(name, arguments, result, inlineHint, retention, kind, nonNullMask, null, decode);

	/**
	 * The bodies only one of `functions` holds: what a backend that consumes them may edit in place (`IrBody.claim`) and let go once
	 * lowered (`IrBody.release`). A body two functions hold stays as it is.
	 */
	public static function soleBodies(functions:Array<IrFunction>):haxe.ds.ObjectMap<IrBody, Bool> {
		var sole = new haxe.ds.ObjectMap<IrBody, Bool>();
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
	public inline function mayContain(opcode:IrOpcode):Bool
		return body.mayContain(opcode);

	/** This function's body, marked read for the stage census. */
	public function encodedBody():IrBody {
		census |= CENSUS_READ;
		return body;
	}

	/**
	 * Freezes this function's body (`freezeBody`) for a cache that keeps the function past this compile. A body a query store holds
	 * and nothing read yet is frozen as the store holds it, and stays undecoded.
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
			default: None;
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
