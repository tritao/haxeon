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
	Provider(subject:TypeKey, operation:ProviderOperation);

	/** A generated value-array place operation: its element type, namespace and the operation with its logical operands. */
	ValueArraySlot(namespace:Int, element:IrType, operation:IrValueArraySlotOperation);

	/**
	 * The equality helpers of an enum, with the structured enum roles of the tag-storage passes: they carry the enum IR type they work on,
	 * and the provider table sees them as `Equals` / `ReflectEquals`, `DynamicUnbox`, and `EnumTagBox` / `EnumTagUnbox` of that enum.
	 */
	EnumEquality(reflective:Bool);

	EnumDynamicUnbox(type:IrType);
	EnumTagAdapter(type:IrType, box:Bool);

	/** A generated function that serves no type: runtime, ABI or backend plumbing (lane storage, word helpers, the entry's wrappers). */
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
	public final arguments:Array<IrValue>;
	public final result:IrType;

	/** The body this function is. */
	public var body(default, null):IrBody;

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
	static var lastVersion = 0;

	/** A number no function object has, for a memo that numbers what it made besides functions (`IrInliner`). */
	public static function newVersion():Int
		return ++lastVersion;

	/** The last number given (`version`): every function made after this call has a greater one. */
	public static inline function versionsGiven():Int
		return lastVersion;

	public static inline final CENSUS_INPUT = 1;
	public static inline final CENSUS_READ = 2;

	/** Declared `inline` in source; the inliner allows a larger body for such a function. */
	public final inlineHint:Bool;

	public final retention:IrRetention;

	/** What this function is; required, so a function made without saying what it is does not compile. */
	public final kind:IrFunctionKind;

	function new(body:IrBody) {
		this.body = body;
		name = body.name;
		arguments = body.decodeArguments();
		result = IrTypeIds.type(body.result);
		inlineHint = body.inlineHint;
		retention = body.retention;
		kind = body.kind;
		version = ++lastVersion;
	}

	/** The function `body` is, which must be frozen. */
	public static function ofBody(body:IrBody):IrFunction {
		if (!body.frozen)
			throw new InternalError('IR body ${body.name} is not frozen, so it is not a function yet');
		return new IrFunction(body);
	}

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
	public static function ofOwnedBody(body:IrBody):IrFunction
		return new IrFunction(body);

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
	 * Freezes this function's body, compacted when edits left garbage, for a cache that keeps the function past this compile: a
	 * stage that is given it then edits a copy (`IrBody.forEditing`).
	 */
	public function freezeBody(?builder:IrBodyBuilder):IrBody {
		var known = body;
		if (known.frozen)
			return known;
		var frozen = known.freeze(true, builder);
		body = frozen;
		return frozen;
	}

	/** The operation this function serves for a type, as a row of the provider table, or `None` when it is not a provider. */
	public var provides(get, never):Provides<TypeKey>;

	function get_provides():Provides<TypeKey>
		return switch kind {
			case Provider(subject, operation): Serves(subject, operation);
			case ValueArraySlot(_, element, _): Serves(TypeKey.of(element),
				ProviderOperations.detailed(ProviderOperation.ValueArraySlot, name));
			// Two source enums can lower to one IR type, each with its own helper, so the helper's name (a function of the source type) is the detail.
			case EnumEquality(reflective): arguments.length == 2 ? Serves(TypeKey.of(arguments[0].type),
				ProviderOperations.detailed(reflective ? ProviderOperation.ReflectEquals : ProviderOperation.Equals,
				name)) : None;
			case EnumDynamicUnbox(type): Serves(TypeKey.of(type), ProviderOperation.DynamicUnbox);
			case EnumTagAdapter(type, box): Serves(TypeKey.of(type),
				box ? ProviderOperation.EnumTagBox : ProviderOperation.EnumTagUnbox);
			default: None;
		};

	/**
	 * This function's code as the function `name`, of `kind` and returning `result` when given (else its own), sharing its
	 * body's columns until either is edited.
	 */
	public function copyAs(name:String, ?kind:IrFunctionKind, ?result:IrType):IrFunction {
		var source = encodedBody();
		return ofBody(source.thawAs(name, kind == null ? this.kind : kind,
			result == null ? source.result : IrTypeIds.id(result), inlineHint, retention)
			.freeze(true));
	}
}
