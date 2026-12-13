package compiler.types.typing;

import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;

typedef WireCodecRequest = {
	final type:CompilerType;
	final origin:String;
	final span:SourceSpan;
}

typedef EqualityRequest = {
	final type:CompilerType;
	final origin:String;
	final span:SourceSpan;
}

typedef EnumMethodRequest = {
	final type:CompilerType;
	final method:String;

	/** The method's own type arguments, in its type parameters' order; empty when it declares none. */
	final typeArguments:Array<CompilerType>;

	final origin:String;
	final span:SourceSpan;
}

typedef EnumInterfaceAdapterRequest = {
	final type:CompilerType;
	final interfaceType:CompilerType;
	final origin:String;
	final span:SourceSpan;
}

/** A synthesized member of a `Flags` enum abstract or a raw-value enum. */
typedef MemberHelperRequest = {
	final owner:String;
	final method:String;
	final origin:String;
	final span:SourceSpan;
}

/** One request, as a unit's output records it in order. */
@:lifetime(typed)
enum HelperRequest {
	WireCodecHelper(name:String, request:WireCodecRequest);
	JsonCodecHelper(name:String, request:WireCodecRequest);
	ValueEqualityHelper(name:String, request:EqualityRequest);
	EnumEqualityHelper(name:String, request:EqualityRequest);

	/** A class's creator, which makes its objects for a class held as a value (`TypeReflection`). */
	ClassCreatorHelper(name:String, request:EqualityRequest);

	EnumTextHelper(name:String, request:EqualityRequest);
	EnumMethodHelper(name:String, request:EnumMethodRequest);
	EnumInterfaceAdapterHelper(name:String, request:EnumInterfaceAdapterRequest);
	HashHelper(name:String, request:EqualityRequest);
	CompareHelper(name:String, request:EqualityRequest);
	FlagsHelper(name:String, request:MemberHelperRequest);
	RawEnumHelper(name:String, request:MemberHelperRequest);
}

/**
 * The generated helpers typed code asks for, by helper name. The first request of a name decides its origin: the function
 * the helper is typed in the context of and emitted beside. A unit's output keeps the requests its unit made, in order; the
 * program's keeps them merged in unit order (see `TypingOutput`), and `ProgramTyper` generates them once the bodies are typed.
 */
@:lifetime(typed)
class HelperRequests {
	/** The requests made so far, made with the first one: most units ask for no helper. */
	var tables:Null<HelperRequestTables> = null;

	public function new() {}

	/**
	 * The unit whose reads are what helper `request` read (`TypingSession.requestHelper`): the helper function, or an interface
	 * adapter's constructor, the adapter being a class. A codec has none: one codec serves every root that reaches its type, so
	 * the code asking for a codec reads the wire shapes the codecs are made from itself (`WireCodecGenerator.readWireShape`).
	 */
	public static function unitOf(request:HelperRequest):Null<String>
		return switch request {
			case ValueEqualityHelper(name, _), EnumEqualityHelper(name, _), ClassCreatorHelper(name, _),
				EnumTextHelper(name, _), HashHelper(name, _),
				CompareHelper(name, _): name;
			case EnumMethodHelper(name, _), FlagsHelper(name, _), RawEnumHelper(name, _): name;
			case EnumInterfaceAdapterHelper(name, _): name + ".new";
			case WireCodecHelper(_, _), JsonCodecHelper(_, _): null;
		};

	/** The requests of each kind by helper name, which the generators read. */
	public function byKind():HelperRequestTables {
		var made = tables;
		if (made == null)
			tables = made = new HelperRequestTables();
		return made;
	}

	/** How many helpers have been requested; the generation loop runs until this stops growing. */
	public function count():Int {
		var made = tables;
		return made == null ? 0 : made.entries.length;
	}

	/** Records `request` unless a helper of its kind and name was requested before; returns whether it was new. */
	public function add(request:HelperRequest):Bool {
		var made = byKind();
		var added = switch request {
			case WireCodecHelper(name, value): addTo(made.wireCodecs, name, value);
			case JsonCodecHelper(name, value): addTo(made.jsonCodecs, name, value);
			case ValueEqualityHelper(name, value): addTo(made.valueEqualities, name, value);
			case EnumEqualityHelper(name, value): addTo(made.enumEqualities, name, value);
			case ClassCreatorHelper(name, value): addTo(made.classCreators, name, value);
			case EnumTextHelper(name, value): addTo(made.enumTexts, name, value);
			case EnumMethodHelper(name, value): addTo(made.enumMethods, name, value);
			case EnumInterfaceAdapterHelper(name, value): addTo(made.enumInterfaceAdapters, name, value);
			case HashHelper(name, value): addTo(made.hashes, name, value);
			case CompareHelper(name, value): addTo(made.compares, name, value);
			case FlagsHelper(name, value): addTo(made.flags, name, value);
			case RawEnumHelper(name, value): addTo(made.rawEnums, name, value);
		};
		if (added)
			made.entries.push(request);
		return added;
	}

	/** The request at position `index`, in the order they were made. */
	public function entry(index:Int):HelperRequest
		return byKind().entries[index];

	/** `request` asked for from the function `origin` renames its origin to. */
	public static function withOrigin(request:HelperRequest, origin:String->String):HelperRequest
		return switch request {
			case WireCodecHelper(name, value): WireCodecHelper(name, {
				type: value.type,
				origin: origin(value.origin),
				span: value.span
			});
			case JsonCodecHelper(name, value): JsonCodecHelper(name, {
				type: value.type,
				origin: origin(value.origin),
				span: value.span
			});
			case ValueEqualityHelper(name, value): ValueEqualityHelper(name, equality(value, origin));
			case EnumEqualityHelper(name, value): EnumEqualityHelper(name, equality(value, origin));
			case ClassCreatorHelper(name, value): ClassCreatorHelper(name, equality(value, origin));
			case EnumTextHelper(name, value): EnumTextHelper(name, equality(value, origin));
			case EnumMethodHelper(name, value): EnumMethodHelper(name, {
				type: value.type,
				method: value.method,
				typeArguments: value.typeArguments,
				origin: origin(value.origin),
				span: value.span
			});
			case EnumInterfaceAdapterHelper(name, value): EnumInterfaceAdapterHelper(name, {
				type: value.type,
				interfaceType: value.interfaceType,
				origin: origin(value.origin),
				span: value.span
			});
			case HashHelper(name, value): HashHelper(name, equality(value, origin));
			case CompareHelper(name, value): CompareHelper(name, equality(value, origin));
			case FlagsHelper(name, value): FlagsHelper(name, member(value, origin));
			case RawEnumHelper(name, value): RawEnumHelper(name, member(value, origin));
		};

	static function equality(request:EqualityRequest, origin:String->String):EqualityRequest
		return {type: request.type, origin: origin(request.origin), span: request.span};

	static function member(request:MemberHelperRequest, origin:String->String):MemberHelperRequest
		return {
			owner: request.owner,
			method: request.method,
			origin: origin(request.origin),
			span: request.span
		};

	/** Adds to `target` the requests from position `from` to `to` of this record, the first of each name winning. */
	public function appendTo(target:HelperRequests, from:Int, to:Int):Void {
		var made = tables;
		if (made != null)
			for (index in from...to)
				target.add(made.entries[index]);
	}

	static function addTo<T>(requests:Map<String, T>, name:String, request:T):Bool {
		if (requests.exists(name))
			return false;
		requests.set(name, request);
		return true;
	}
}

/** The helper requests of a `HelperRequests`, by kind and helper name. */
@:lifetime(typed)
class HelperRequestTables {
	public final wireCodecs:Map<String, WireCodecRequest> = [];
	public final jsonCodecs:Map<String, WireCodecRequest> = [];

	/** Language `==` on declared values follows their one conformance equality. */
	public final valueEqualities:Map<String, EqualityRequest> = [];

	/** Static Type.enumEq comparisons use enum tags and payloads without declaring enum value conformance. */
	public final enumEqualities:Map<String, EqualityRequest> = [];

	/** What makes objects of a class held as a value (`Type.createInstance`, `Type.createEmptyInstance`), by class. */
	public final classCreators:Map<String, EqualityRequest> = [];

	/** The text of enum values whose enum is known, for string conversion (`EnumTextGenerator`). */
	public final enumTexts:Map<String, EqualityRequest> = [];

	/** Concrete enum interface methods requested by statically dispatched calls. */
	public final enumMethods:Map<String, EnumMethodRequest> = [];

	/** Real enum-to-interface conversions need an interface-dispatch object. */
	public final enumInterfaceAdapters:Map<String, EnumInterfaceAdapterRequest> = [];

	/** Hash implementations generated from declared `Hashable` conformance. */
	public final hashes:Map<String, EqualityRequest> = [];

	/** Orders generated from declared `Comparable` conformance. */
	public final compares:Map<String, EqualityRequest> = [];

	public final flags:Map<String, MemberHelperRequest> = [];
	public final rawEnums:Map<String, MemberHelperRequest> = [];

	/** The first request of each name, in the order they were made. */
	public final entries:Array<HelperRequest> = [];

	public function new() {}
}
