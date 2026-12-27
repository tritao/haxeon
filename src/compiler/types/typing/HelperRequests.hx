package compiler.types.typing;

import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;

/**
 * A request for a shared helper of `type`. `span` is the use that asked, where an error generating the helper is reported; the helper
 * itself carries nothing of the use (its origin is its subject's, `HelperRequests.subjectOrigin`, its span its subject's declaration).
 */
typedef WireCodecRequest = {
	final type:CompilerType;
	final span:SourceSpan;
}

typedef EqualityRequest = {
	final type:CompilerType;
	final span:SourceSpan;
}

typedef EnumMethodRequest = {
	final type:CompilerType;
	final method:String;

	/** The method's own type arguments, in its type parameters' order; empty when it declares none. */
	final typeArguments:Array<CompilerType>;

	final span:SourceSpan;
}

typedef TypeInfoRequest = {
	final type:CompilerType;
	final span:SourceSpan;
}

/** An adapter is a class made for the code that converts the enum value, not a shared helper: it keeps its first requester. */
typedef EnumInterfaceAdapterRequest = {
	final type:CompilerType;
	final interfaceType:CompilerType;
	final span:SourceSpan;
}

/** A synthesized member of a `Flags` enum abstract or a raw-value enum. */
typedef MemberHelperRequest = {
	final owner:String;
	final method:String;
	final span:SourceSpan;
}

/** One request, as a unit's output records it in order. */
@:lifetime(typed)
enum HelperRequest {
	WireCodecHelper(name:String, request:WireCodecRequest);
	JsonCodecHelper(name:String, request:WireCodecRequest);
	PlainJsonCodecHelper(name:String, request:WireCodecRequest);
	TomlCodecHelper(name:String, request:WireCodecRequest);

	/** The JSON Schema of what the plain JSON codec writes for a type (`JsonSchemaGenerator`). */
	JsonSchemaHelper(name:String, request:WireCodecRequest);

	/** The descriptor `typeInfo` gives of a type (`TypeInfoGenerator`). */
	TypeInfoHelper(name:String, request:TypeInfoRequest);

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
 * The generated helpers typed code asks for, by helper name. A unit's output keeps the requests its unit made, in order; the
 * program's keeps them merged in unit order (see `TypingOutput`), and `ProgramTyper` generates them once the bodies are typed.
 * Which use asked first decides nothing a helper is made of: a shared helper's origin is its subject (`subjectOrigin`), so fresh and
 * warm builds, which see different requesters, make the same helper in the same module (docs/design/HELPER_OWNERSHIP.md).
 */
@:lifetime(typed)
class HelperRequests {
	/** The requests made so far, made with the first one: most units ask for no helper. */
	var tables:Null<HelperRequestTables> = null;

	public function new() {}

	/**
	 * The unit whose reads are what helper `request` read (`TypingSession.requestHelper`): the helper function, or an interface
	 * adapter's constructor, the adapter being a class. A wire or JSON codec request has two root units (`askUnits`).
	 */
	public static function unitOf(request:HelperRequest):Null<String>
		return switch request {
			case ValueEqualityHelper(name, _), EnumEqualityHelper(name, _), ClassCreatorHelper(name, _),
				EnumTextHelper(name, _), TypeInfoHelper(name, _), HashHelper(name, _),
				CompareHelper(name, _): name;
			case EnumMethodHelper(name, _), FlagsHelper(name, _), RawEnumHelper(name, _): name;
			case EnumInterfaceAdapterHelper(name, _): name + ".new";
			case WireCodecHelper(_, _), JsonCodecHelper(_, _), PlainJsonCodecHelper(_, _), TomlCodecHelper(_, _),
				JsonSchemaHelper(_, _): null;
		};

	/** Calls `ask` with every root helper unit `request` requires (both encode and decode for wire/JSON codecs). */
	public static function askUnits(request:HelperRequest, ask:(String) -> Void):Void
		switch request {
			case WireCodecHelper(key, _):
				ask(compiler.types.typing.generators.WireCodecGenerator.ENCODE_PREFIX + key);
				ask(compiler.types.typing.generators.WireCodecGenerator.DECODE_PREFIX + key);
			case JsonCodecHelper(key, _):
				ask(compiler.types.typing.generators.WireCodecGenerator.JSON_ENCODE_PREFIX + key);
				ask(compiler.types.typing.generators.WireCodecGenerator.JSON_DECODE_PREFIX + key);
			case PlainJsonCodecHelper(key, _):
				ask(compiler.types.typing.generators.WireCodecGenerator.PLAIN_JSON_ENCODE_PREFIX + key);
				ask(compiler.types.typing.generators.WireCodecGenerator.PLAIN_JSON_DECODE_PREFIX + key);
			case TomlCodecHelper(key, _):
				ask(compiler.types.typing.generators.WireCodecGenerator.TOML_DECODE_PREFIX + key);
			case JsonSchemaHelper(key, _):
				ask(compiler.types.typing.generators.WireCodecGenerator.SCHEMA_PREFIX + key);
			default:
				var unit = unitOf(request);
				if (unit != null)
					ask(unit);
		}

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
			case PlainJsonCodecHelper(name, value): addTo(made.plainJsonCodecs, name, value);
			case TomlCodecHelper(name, value): addTo(made.tomlCodecs, name, value);
			case JsonSchemaHelper(name, value): addTo(made.jsonSchemas, name, value);
			case TypeInfoHelper(name, value): addTo(made.typeInfos, name, value);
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

	/** What the origin of a shared helper starts with (`subjectOrigin`). */
	public static inline final SUBJECT_ORIGIN_PREFIX = "$helper-subject:";

	/**
	 * The origin of every shared helper of values of `type`, whichever code asks for it: its subject, the declaration of `type`
	 * (through `Nullable`), which decides the module the helper is emitted into (`originSubject`). A structural type (an array, a
	 * map, an anonymous structure, a function) or a builtin one has no declaration, and its helpers belong to the shared helper
	 * module (`FrontendBuild.subjectModule`). The rule is `TypingSession.helperSpan`'s, so a helper's span and module come from the same declaration.
	 */
	public static function subjectOrigin(type:CompilerType):String
		return declarationOrigin(subjectDeclaration(type) ?? "");

	/** The origin of the shared helpers whose subject is declaration `name` (`subjectOrigin`); "" for none. */
	public static inline function declarationOrigin(name:String):String
		return SUBJECT_ORIGIN_PREFIX + name;

	/**
	 * The declaration a shared helper's origin names (`subjectOrigin`): "" for a helper of a type with none, null when `origin` is
	 * no subject's (a function the helper was made for).
	 */
	public static function originSubject(origin:Null<String>):Null<String>
		return origin != null && StringTools.startsWith(origin, SUBJECT_ORIGIN_PREFIX)
			? origin.substr(SUBJECT_ORIGIN_PREFIX.length) : null;

	static function subjectDeclaration(type:CompilerType):Null<String>
		return switch type {
			case TNullable(element): subjectDeclaration(element);
			case TInstance(_, declaration, _), TAbstract(declaration, _, _): declaration.name;
			default: null;
		};

	/** Adds to `target` the requests from position `from` to `to` of this record, the first of each name kept. */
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
	public final plainJsonCodecs:Map<String, WireCodecRequest> = [];
	public final tomlCodecs:Map<String, WireCodecRequest> = [];
	public final jsonSchemas:Map<String, WireCodecRequest> = [];

	public final typeInfos:Map<String, TypeInfoRequest> = [];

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
