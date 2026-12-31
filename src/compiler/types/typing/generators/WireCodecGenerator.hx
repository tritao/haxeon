package compiler.types.typing.generators;

import compiler.core.DynamicJson;
import compiler.semantic.UnitKind;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationReads;
import compiler.types.typing.HelperRequests.HelperRequest;
import compiler.types.TypedAst.TypedArgument;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedEnumCase;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedField;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Provides;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.TypedTypeMap;
import compiler.types.TypeRelations;
import compiler.runtime.RuntimeType;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.typing.HelperRequests.WireCodecRequest;
import compiler.core.StdlibNames;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.BodyTyper;
import runtime.NumberText;

/** Which serialization format a generated codec targets. */
enum CodecFormat {
	MessagePack;
	JsonWire;
	Json;
	Toml;
}

private typedef WireField = {
	final field:TypedField;
	// Zero denotes a name key. Numeric IDs only come from metadata.
	final id:Int;
	final wireName:String;
	final omitNull:Bool;
	final constraints:Array<WireConstraint>;
}

/** A JSON Schema keyword an annotation such as `@:min(1)` gives a record field or service parameter, and its value as JSON. */
typedef WireConstraint = {
	final keyword:String;
	final json:String;
}

/** The literal a constraint annotation takes: `text` as JSON, and what compares it with the other bound. */
private typedef WireBound = {
	final text:String;
	final integer:Null<Int64>;
	final number:Float;
}

/** What `@:wire(...)` makes of an enum, in place of an object that names the constructor. */
private enum WireEnumStyle {
	/** `@:wire(tag = "field")`: in plain formats, an object with the constructor's name in `field` beside the payload. */
	Tagged(field:String);

	/** `@:wire(string)`: the constructor's name alone. */
	Text;
}

private typedef WireEnumCase = {
	final caseDecl:TypedEnumCase;
	final index:Int;
	final id:Int;
	final wireName:String;
}

/**
 * One payload field of an enum case as the wire carries it: its type for the enum's type arguments, and the type its
 * storage has. A `Void` field (the unit value, as `Ok()` of `Result<Void, E>`) is not written; `type` is null for it.
 */
private typedef WirePayloadField = {
	final index:Int;
	final name:Null<String>;
	final type:Null<CompilerType>;
	final storage:CompilerType;
	final span:SourceSpan;
}

/** Emits the first compiler-owned MessagePack codec profile. */
class WireCodecGenerator {
	/** What every name of a codec's helpers starts with, by format. */
	public static inline final WIRE_PREFIX:String = "$wire:";

	public static inline final JSON_PREFIX:String = "$json:";
	public static inline final PLAIN_JSON_PREFIX:String = "$plain-json:";
	public static inline final TOML_PREFIX:String = "$toml:";

	/** The names of the JSON Schema helpers (`JsonSchemaGenerator`), which describe what the plain JSON codec writes. */
	public static inline final SCHEMA_PREFIX:String = "$json-schema:";

	public static inline final ENCODE_PREFIX:String = "$wire:encode:";
	public static inline final DECODE_PREFIX:String = "$wire:decode:";
	public static inline final JSON_ENCODE_PREFIX:String = "$json:encode:";
	public static inline final JSON_DECODE_PREFIX:String = "$json:decode:";
	public static inline final PLAIN_JSON_ENCODE_PREFIX:String = "$plain-json:encode:";
	public static inline final PLAIN_JSON_DECODE_PREFIX:String = "$plain-json:decode:";
	public static inline final TOML_DECODE_PREFIX:String = "$toml:decode:";
	static inline final VALUE_ENCODE_PREFIX:String = "$wire:value-encode:";
	static inline final VALUE_DECODE_PREFIX:String = "$wire:value-decode:";
	static inline final INT_COMPARE_NAME:String = "$wire:map-int-compare";
	static inline final STRING_COMPARE_NAME:String = "$wire:map-string-compare";
	static inline final ENUM_COMPARE_PREFIX:String = "$wire:map-enum-compare:";

	/** Which format this generator instance produces codecs for. */
	final format:CodecFormat;

	final b:TypedBodyBuilder = new TypedBodyBuilder();

	/** The locals of the function being made, by text (`localNamed`). */
	var locals:Map<String, TypedLocal> = [];

	/** Value-decoder types actually called by a root decoder or another reachable value decoder. */
	final decodeNeeded:Map<String, CompilerType> = [];

	/** What an error about a type's schema calls the generator. */
	final label:String;

	function new(format:CodecFormat, label:String = "MessagePack") {
		this.format = format;
		this.label = label;
	}

	inline function isPlainFormat():Bool
		return format == Json || format == Toml;

	inline function isTextFormat():Bool
		return format != MessagePack;

	inline function supportsEncode():Bool
		return format != Toml;

	inline function formatPrefix():String
		return switch format {
			case MessagePack: WIRE_PREFIX;
			case JsonWire: JSON_PREFIX;
			case Json: PLAIN_JSON_PREFIX;
			case Toml: TOML_PREFIX;
		};

	inline function writerClassName():String
		return switch format {
			case MessagePack: StdlibNames.MESSAGE_PACK_WRITER;
			case JsonWire: StdlibNames.JSON_WIRE_WRITER;
			case Json: StdlibNames.JSON_CODEC_WRITER;
			case Toml: throw new InternalError("TOML codec is decode-only");
		};

	inline function readerClassName():String
		return switch format {
			case MessagePack: StdlibNames.MESSAGE_PACK_READER;
			case JsonWire: StdlibNames.JSON_WIRE_READER;
			case Json: StdlibNames.JSON_CODEC_READER;
			case Toml: StdlibNames.TOML_CODEC_READER;
		};

	static inline final DEFAULT_MAX_BYTES:Int = 16 * 1024 * 1024;
	static inline final DEFAULT_MAX_CONTAINER:Int = 1000000;
	static inline final DEFAULT_MAX_DEPTH:Int = 64;

	/**
	 * Register one source-level encode/decode request for later code generation, and return the type it is keyed by (see
	 * `ValueEqualityGenerator.request`): name the codec from that type.
	 */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		return requestForFormat(session, type, span, MessagePack);
	}

	public static function requestJson(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		return requestForFormat(session, type, span, JsonWire);
	}

	public static function requestForFormat(session:TypingSession, type:CompilerType, span:SourceSpan,
			format:CodecFormat):CompilerType {
		type = session.helperType(type);
		var abstractError = abstractWireViolation(session, type, format);
		if (abstractError != null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, abstractError, span);
		if (!isRequestType(session, type, format)) {
			var label = switch format {
				case MessagePack: "MessagePack";
				case JsonWire: "JSON";
				case Json: "Json";
				case Toml: "Toml";
			};
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'$label does not support type "$type" in the current wire profile', span);
		}
		var key = typeKey(type), request:WireCodecRequest = {type: type, span: span};
		var helper:HelperRequest = switch format {
			case MessagePack: WireCodecHelper(key, request);
			case JsonWire: JsonCodecHelper(key, request);
			case Json: PlainJsonCodecHelper(key, request);
			case Toml: TomlCodecHelper(key, request);
		};
		var added = session.requestHelper(helper);
		// Helpers are emitted after the requesting unit's read sink has closed.
		var reads = session.declarations.reads;
		if (added && reads != null && reads.recording)
			switch type {
				case TInt, TInt64, TFloat, TBool, TString, TBytes:
				default: readWireShape(session, reads, type, format, new Map());
			}
		return type;
	}

	/**
	 * Requests the JSON Schema helper of `type` (`JsonSchemaGenerator`) and returns its name. The types with a schema are those
	 * with a plain JSON codec.
	 */
	public static function requestSchema(session:TypingSession, type:CompilerType, span:SourceSpan):String {
		type = session.helperType(type);
		var error = abstractWireViolation(session, type, Json);
		if (error == null && !isRequestType(session, type, Json))
			error = 'JsonSchema does not support type "$type" in the current wire profile';
		if (error != null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, error, span);
		var key = typeKey(type), added = session.requestHelper(JsonSchemaHelper(key, {type: type, span: span}));
		var reads = session.declarations.reads;
		if (added && reads != null && reads.recording)
			readWireShape(session, reads, type, Json, new Map());
		return SCHEMA_PREFIX + key;
	}

	/** Generate wrappers and value codecs requested while typing source bodies. */
	public static function generate(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().wireCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(MessagePack)
			.generateRequested(session, classes, enums, requested, generated);
	}

	public static function generateJson(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().jsonCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(JsonWire)
			.generateRequested(session, classes, enums, requested, generated);
	}

	public static function generatePlainJson(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().plainJsonCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(Json)
			.generateRequested(session, classes, enums, requested, generated);
	}

	public static function generateToml(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().tomlCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(Toml)
			.generateRequested(session, classes, enums, requested, generated);
	}

	function generateRequested(session:TypingSession, classes:Array<TypedClass>, enums:Array<TypedEnum>,
			requested:Map<String, WireCodecRequest>,
			?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		// A codec placed at its type's declaration holds positions in it (its span, its members'), so it reads where the declaration
		// is (`FactAspect.Location`), not the whole file's text.
		function addIfAbsent(name:String, span:SourceSpan, make:() -> TypedFunction, result:Array<TypedFunction>,
				?type:CompilerType):Bool {
			final declared:String = (type == null ? null : declarationName(type)) ?? "";
			var cache = generated;
			if (cache != null && cache.exists(name))
				return false;
			var kept = session.keptHelper(name, span);
			if (kept != null) {
				if (cache != null)
					cache.set(name, kept);
				result.push(kept);
				return false;
			}
			var fn = session.typeHelper(name, () -> {
				var built = try {
					make();
				} catch (error:Exception) {
					b.abort();
					throw error;
				};
				var reads = session.declarations.reads;
				if (reads != null && built.span.generatedReason == null) {
					if (declared == "")
						reads.read(Snapshot, built.span.file.path);
					else
						reads.read(Location, declared);
				}
				return built;
			}, true);
			if (cache != null)
				cache.set(name, fn);
			result.push(fn);
			return true;
		}
		var classesByName:Map<String, TypedClass> = [];
		for (classDecl in classes)
			classesByName.set(classDecl.name, classDecl);
		var enumsByName:Map<String, TypedEnum> = [];
		for (enumDecl in enums)
			enumsByName.set(enumDecl.name, enumDecl);
		function codecRequest(type:CompilerType):WireCodecRequest
			return {
				type: type,
				span: canonicalSpan(session, type, classesByName, enumsByName)
			};
		var roots:Array<WireCodecRequest> = [
			for (key in requested.keys())
				cast requested.get(key)
		];
		if (roots.length == 0)
			return [];
		roots.sort((left, right) -> std.Comparison.compare(typeKey(left.type), typeKey(right.type)));
		var reachable:Map<String, WireCodecRequest> = [],
			visiting:Map<String, Bool> = [],
			path:Array<String> = [];
		for (request in roots)
			collectType(session, request.type, classesByName, enumsByName, reachable, visiting, path,
				request.span, format == Json);
		var keys = [for (key in reachable.keys()) key];
		std.Comparison.sort(keys);
		var result:Array<TypedFunction> = [];
		var needsIntComparator = false,
			needsStringComparator = false,
			enumComparatorTypes:Map<String, CompilerType> = [];
		for (key in keys) {
			var reached = reachable.get(key), root = requested.get(key);
			if (reached == null)
				throw new InternalError('Missing reachable wire codec "$key"');
			var type = reached.type;
			if (supportsEncode()) {
				switch type {
					case TMap(keyType, _):
						var keyRep = TypeRelations.abstractRepresentation(keyType);
						switch keyRep {
							case TInt: needsIntComparator = true;
							case TString: needsStringComparator = true;
							case TInstance(NominalKind.Enum, _, _):
								enumComparatorTypes.set(typeKey(keyRep), keyRep);
							default:
						}
					default:
				}
			}
			// A codec is its type's: its span and its origin (`generatedFunction`) are the type's, whichever caller was typed first.
			var span = codecRequest(type).span;
			if (supportsEncode())
				addIfAbsent(valueEncodeName(type), span,
					() -> valueEncoder(session, type, classesByName, enumsByName, codecRequest(type)), result, type);
			if (root != null) {
				decodeNeeded.set(key, type);
				if (supportsEncode())
					addIfAbsent(rootEncodeName(type), span, () -> encoder(session, type, codecRequest(type)), result,
						type);
				addIfAbsent(rootDecodeName(type), span, () -> decoder(session, type, codecRequest(type)), result, type);
			}
		}
		var processedDecode:Map<String, Bool> = [];
		while (true) {
			var pending = [for (key in decodeNeeded.keys()) if (!processedDecode.exists(key)) key];
			if (pending.length == 0)
				break;
			std.Comparison.sort(pending);
			for (key in pending) {
				processedDecode.set(key, true);
				var type = decodeNeeded.get(key);
				if (type == null)
					continue;
				final resolvedType:CompilerType = type;
				var span = codecRequest(resolvedType).span;
				if (!addIfAbsent(valueDecodeName(resolvedType), span,
					() -> valueDecoder(session, resolvedType, classesByName, enumsByName, codecRequest(resolvedType)),
					result, resolvedType))
					enqueueDecodeChildren(session, resolvedType, classesByName, enumsByName, span);
			}
		}
		// The comparators are shared by every codec, so nothing in which codecs a run happened to request may reach them.
		var shared:WireCodecRequest = {
			type: TInt,
			span: syntheticSpan
		};
		if (needsIntComparator)
			addIfAbsent(intCompareName(), shared.span, () -> intComparator(shared), result);
		if (needsStringComparator)
			addIfAbsent(stringCompareName(), shared.span, () -> stringComparator(shared), result);
		var enumComparatorKeys = [for (key in enumComparatorTypes.keys()) key];
		std.Comparison.sort(enumComparatorKeys);
		for (key in enumComparatorKeys) {
			var enumType = enumComparatorTypes.get(key);
			if (enumType == null)
				throw new InternalError("Enum comparator requires an enum map key");
			final resolvedEnumType:CompilerType = enumType;
			var enumName = switch resolvedEnumType {
				case TInstance(NominalKind.Enum, name, _): name;
				default: throw new InternalError("Enum comparator requires an enum map key");
			};
			addIfAbsent(enumComparatorName(resolvedEnumType), shared.span,
				() -> enumComparator(session, resolvedEnumType, requiredEnum(enumsByName, enumName.name, shared.span),
				shared),
				result);
		}
		b.release();
		return result;
	}

	static function askCodec(session:TypingSession, callee:String):String {
		var reads = session.declarations.reads;
		if (reads != null)
			reads.askHelper(callee);
		return callee;
	}

	static function recordDirectWireReads(session:TypingSession, type:CompilerType, includeInitializers:Bool):Void {
		var reads = session.declarations.reads;
		if (reads == null || !reads.recording)
			return;
		switch type {
			case TAbstract(name, _, _):
				reads.read(WireShape, name.name);
			case TInstance(NominalKind.Class, name, _):
				reads.read(WireShape, name.name);
				var declaration = session.classDecls.headerById(name.symbol);
				if (declaration != null)
					for (field in declaration.fields)
						if (!field.isStatic && field.initializer != null && (includeInitializers || field.type == null))
							session.readUnit(UnitKind.initializer(name.name, field.name));
			case TInstance(NominalKind.Enum, name, _):
				reads.read(WireShape, name.name);
			case TMap(TInstance(NominalKind.Enum, name, _), _):
				reads.read(WireShape, name.name);
			case TMap(TAbstract(name, _, _), _):
				reads.read(WireShape, name.name);
			default:
		}
	}

	/** The span of a codec for a type with no declaration of its own. */
	static final syntheticSpan = SourceSpan.generated("wire-codec");

	/** The span of what the codec is for: a wire typedef, class or enum declaration, or a fixed one for types without. */
	function canonicalSpan(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>):SourceSpan {
		var declared:Null<SourceSpan> = declarationSpan(session, type, classes, enums);
		if (declared != null)
			return declared;
		return syntheticSpan;
	}

	/** The declaration `declarationSpan` places a codec for `type` at, or null for a type with none. */
	static function declarationName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Enum, name, _), TAbstract(name, _, _): name.name;
			case TNullable(element): declarationName(element);
			default: null;
		};

	function declarationSpan(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>):Null<SourceSpan>
		return switch type {
			case TInstance(NominalKind.Class, name, _):
				var entry = classes.get(name.name);
				entry == null ? null : entry.span;
			case TInstance(NominalKind.Enum, name, _):
				var entry = enums.get(name.name);
				entry == null ? null : entry.span;
			case TAbstract(name, _, _):
				var entry = session.declarations.abstracts.entryById(name.symbol);
				entry == null ? null : entry.span;
			case TNullable(element):
				declarationSpan(session, element, classes, enums);
			default: null;
		};

	public static function encodeName(type:CompilerType):String
		return ENCODE_PREFIX + typeKey(type);

	public static function decodeName(type:CompilerType):String
		return DECODE_PREFIX + typeKey(type);

	public static function jsonEncodeName(type:CompilerType):String
		return JSON_ENCODE_PREFIX + typeKey(type);

	public static function jsonDecodeName(type:CompilerType):String
		return JSON_DECODE_PREFIX + typeKey(type);

	public static function encodeNameFor(type:CompilerType, format:CodecFormat):String
		return switch format {
			case MessagePack: ENCODE_PREFIX + typeKey(type);
			case JsonWire: JSON_ENCODE_PREFIX + typeKey(type);
			case Json: PLAIN_JSON_ENCODE_PREFIX + typeKey(type);
			case Toml: throw new InternalError("TOML codec is decode-only");
		};

	public static function decodeNameFor(type:CompilerType, format:CodecFormat):String
		return switch format {
			case MessagePack: DECODE_PREFIX + typeKey(type);
			case JsonWire: JSON_DECODE_PREFIX + typeKey(type);
			case Json: PLAIN_JSON_DECODE_PREFIX + typeKey(type);
			case Toml: TOML_DECODE_PREFIX + typeKey(type);
		};

	function rootEncodeName(type:CompilerType):String
		return encodeNameFor(type, format);

	function rootDecodeName(type:CompilerType):String
		return decodeNameFor(type, format);

	function valueEncodeName(type:CompilerType):String
		return formatPrefix() + "value-encode:" + typeKey(type);

	function valueDecodeName(type:CompilerType):String
		return formatPrefix() + "value-decode:" + typeKey(type);

	static function isJsonValue(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Enum, name, arguments):
				arguments.length == 0 && name.name == StdlibNames.JSON_VALUE;
			default: false;
		};

	static function isRawEnum(session:TypingSession, name:String):Bool {
		var declaration = session.enumAbstractDecls.get(name);
		return declaration != null && compiler.types.typing.enums.RawEnumGenerator.conforms(session, declaration);
	}

	static function nonNull(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): element;
			default: type;
		};

	static function isNullableType(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			default: false;
		};

	/**
	 * Whether `type` is `std.collections.ReadonlyArray` or `ReadonlyMap`, which the wire has as the `Array` or `Map` it is a view of,
	 * not as an abstract.
	 */
	static function isReadonlyView(type:CompilerType):Bool
		return switch type {
			case TAbstract(name, _, _): name.name == StdlibNames.READONLY_ARRAY
				|| name.name == StdlibNames.READONLY_MAP;
			default: false;
		};

	/** The collection `type` is or is a read-only view of, null aside; any other type itself. */
	static function viewedCollection(type:CompilerType):CompilerType {
		var value = nonNull(type);
		return switch value {
			case TAbstract(_, _, representation) if (isReadonlyView(value)): representation;
			default: value;
		};
	}

	static function isWireScalarRepresentation(type:CompilerType):Bool
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TBytes: true;
			default: false;
		};

	/**
	 * Returns a clear diagnostic when `type` is (or directly wraps in `Null`/`Array`/`Map`) an `abstract` whose
	 * underlying type is multi-field anonymous (not an explicit `@:wire` typedef) or unsupported by the wire profile.
	 */
	static function abstractWireViolation(session:TypingSession, type:CompilerType, format:CodecFormat):Null<String> {
		return switch type {
			case TAbstract(name, _, _):
				var rep = TypeRelations.abstractRepresentation(type);
				switch rep {
					case TAnonymous(_, fields) if (fields.length != 1):
						var alias = wireAlias(session, rep);
						var explicitlyWired = alias != null && alias.metadata.any(m -> m.name == "wire");
						if (!explicitlyWired)
							return 'Wire abstract "${name.name}" cannot wrap multi-field anonymous type "${compiler.semantic.SemanticSignature.display(rep)}"; use a scalar underlying type or a @:wire record';
						null;
					default:
						if (!isRequestType(session, rep, format))
							return 'Wire abstract "${name.name}" has unsupported underlying type "${compiler.semantic.SemanticSignature.display(rep)}"';
						null;
				}
			case TNullable(element), TArray(element):
				abstractWireViolation(session, element, format);
			case TMap(key, value):
				abstractWireViolation(session, key, format) ?? abstractWireViolation(session, value, format);
			default: null;
		};
	}

	static function isRequestType(session:TypingSession, type:CompilerType, format:CodecFormat):Bool {
		if (format == Json && isJsonValue(type))
			return true;
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TBytes: true;
			case TNullable(element): isRequestType(session, element, format);
			case TArray(element): isRequestType(session, element, format) && RuntimeType.arrayName(element) != null;
			case TMap(key, value): isMapKeyType(session, key) && isRequestType(session, value, format);
			case TAbstract(_, _, representation):
				abstractWireViolation(session, type, format) == null && isRequestType(session, representation, format);
			case TAnonymous(_, _): true;
			case TInstance(NominalKind.Class, name, arguments): arguments.length == 0
				&& session.classDecls.existsById(name.symbol);
			// A generic enum is a wire type for wire-typed arguments, `Void` among them: `Result<Answer, E>`.
			case TInstance(NominalKind.Enum, name, arguments): session.enumDecls.existsById(name.symbol)
				&& arguments.all(argument -> VoidArguments.isVoid(argument)
				|| isRequestType(session, argument, format));
			default: false;
		};
	}

	/**
	 * Whether `type` has a codec for `format`, its members included, as their declarations say; what a caller asks that does
	 * without a codec for a type that has none. A field default is supported as `isWireDefaultExpression` has it, told from its
	 * syntax: a literal, a constructor or an inline function of a scalar abstract, and arrays and maps of them, or for
	 * `Json` a scalar expression of literals and operators. Errors in a
	 * type's annotations are left for the codec to report.
	 */
	public static function hasCodec(session:TypingSession, type:CompilerType, format:CodecFormat):Bool {
		var visiting:Map<String, Bool> = [];
		function readShape(name:String):Void {
			var reads = session.declarations.reads;
			if (reads != null)
				reads.read(WireShape, name);
		}
		function supported(type:CompilerType):Bool {
			if (abstractWireViolation(session, type, format) != null || !isRequestType(session, type, format))
				return false;
			if (format == Json && isJsonValue(type))
				return true;
			var key = typeKey(type);
			if (visiting.exists(key))
				return format == Json;
			visiting.set(key, true);
			var result = switch type {
				case TNullable(element), TArray(element), TAbstract(_, _, element): supported(element);
				case TMap(key, value): supported(key) && supported(value);
				case TAnonymous(_, fields): fields.all(field -> supported(field.type));
				case TInstance(NominalKind.Class, name, _):
					var declaration = session.classDecls.headerById(name.symbol);
					readShape(name.name);
					declaration.base == null && declaration.fields.all(field -> {
						if (field.isStatic)
							return true;
						var fieldType = session.declarations.types.fieldType(name.name, field);
						return isDirect(field.readAccess, field.writeAccess) && supported(fieldType)
							&& (isPlainDefault(session, field.initializer, fieldType)
							|| format == Json && isConstantScalarDefault(field.initializer, fieldType));
					});
				case TInstance(NominalKind.Enum, name, _):
					var declaration = session.enumDecls.headerById(name.symbol);
					readShape(name.name);
					declaration.cases.length > 0
						&& declaration.cases.all(constructor -> constructor.params.all(parameter -> {
							var payload = session.representation.enumParameterType(declaration.typeParameters,
								parameter,
								type);
							VoidArguments.isVoid(payload) || supported(payload);
						}));
				default: true;
			};
			visiting.remove(key);
			return result;
		}
		return !VoidArguments.isVoid(type) && supported(type);
	}

	/**
	 * Whether `value`, the whole default of a scalar field, is constant: literals and operators (`3 + 4`). `Json` takes one;
	 * the defaults of MessagePack and JsonWire records are part of a contract with their peers, and stay literals.
	 */
	static function isConstantScalarDefault(value:Null<compiler.syntax.Ast.AstExpression>, type:CompilerType):Bool
		return switch type {
			case TNullable(element): isConstantScalarDefault(value, element);
			case TInt, TFloat, TBool,
				TString: value != null && compiler.types.typing.ConstantDefaults.fold(value) != null;
			default: false;
		};

	/** Whether `value`, the default of a field of `type`, is one `isWireDefaultExpression` accepts whatever its names mean. */
	static function isPlainDefault(session:TypingSession, value:Null<compiler.syntax.Ast.AstExpression>,
			type:CompilerType):Bool
		return switch value {
			case null, IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				QuantityLiteral(_, _, _), StringLiteral(_, _), BoolLiteral(_, _), NullLiteral(_): true;
			case Negate(inner, _): isPlainDefault(session, inner, type);
			case ArrayLiteral(values, _):
				var element = switch viewedCollection(type) {
					case TArray(element): element;
					default: type;
				};
				values.all(value -> isPlainDefault(session, value, element));
			case MapLiteral(entries, _):
				switch viewedCollection(type) {
					case TMap(key, element):
						entries.all(entry -> isPlainDefault(session, entry.key, key)
							&& isPlainDefault(session, entry.value, element));
					default: entries.length == 0;
				}
			case Call(name, arguments, _): isPlainCall(session, name, arguments, type);
			case MethodCall(Variable(owner, _), name, arguments, _), MethodCall(Member(_, owner, _), name, arguments,
				_): isPlainCall(session, owner + "." + name, arguments, type);
			case Variable(name, _), Member(_, name, _):
				var last = compiler.core.QualifiedName.last(name);
				switch type {
					case TNullable(TInstance(NominalKind.Enum, owner, _)), TInstance(NominalKind.Enum, owner, _):
						session.enumDecls.headerById(owner.symbol).cases.any(entry -> entry.name == last);
					case TNullable(TAbstract(owner, _, _)), TAbstract(owner, _, _):
						var declaration = session.enumAbstractDecls.get(owner.name),
							values = declaration == null ? null : declaration.values;
						values != null && values.any(entry -> entry.name == last);
					default: false;
				}
			default: false;
		};

	/**
	 * Whether a call of `name`, the default of a field of `type`, constructs a case of its enum, or is one of its scalar
	 * abstract's inline functions, from plain defaults.
	 */
	static function isPlainCall(session:TypingSession, name:String, arguments:Array<compiler.syntax.Ast.AstExpression>,
			type:CompilerType):Bool {
		var called = compiler.core.QualifiedName.last(name), target = nonNull(type);
		return switch target {
			case TInstance(NominalKind.Enum, owner, _):
				var declaration = session.enumDecls.headerById(owner.symbol),
					constructor = declaration.cases.find(entry -> entry.name == called);
				if (constructor == null)
					return false;
				for (index => argument in arguments) {
					var label:Null<String> = null, value = argument;
					switch argument {
						case NamedArgument(name, named, _):
							label = name;
							value = named;
						default:
					}
					for (at => parameter in constructor.params)
						if ((label == null ? at == index : parameter.name == label)
							&& !isPlainDefault(session, value,
							session.representation.enumParameterType(declaration.typeParameters, parameter, target)))
							return false;
				}
				true;
			case TAbstract(owner, _, _) if (isWireScalarRepresentation(TypeRelations.abstractRepresentation(target))):
				var signature = session.signatureOf(owner.name + "." + called);
				("." + owner.name + "." + called).endsWith("." + name) && signature != null
					&& signature.isInline == true
					&& arguments.all(argument -> isPlainDefault(session, argument, target));
			default: false;
		};
	}

	static function isMapKeyType(session:TypingSession, type:CompilerType):Bool
		return switch TypeRelations.abstractRepresentation(type) {
			case TString, TInt: true;
			case TInstance(NominalKind.Enum, name, arguments): arguments.length == 0
				&& isNullaryWireEnum(session, name.name);
			default: false;
		};

	static function readWireShape(session:TypingSession, reads:DeclarationReads, type:CompilerType,
			format:CodecFormat, seen:Map<String, Bool>):Void {
		if (!isRequestType(session, type, format))
			return;
		if (format == Json && isJsonValue(type))
			return;
		switch type {
			case TInt, TInt64, TFloat, TBool, TString, TBytes: return;
			default:
		}
		var key = typeKey(type);
		if (seen.exists(key))
			return;
		seen.set(key, true);
		function visit(child:CompilerType, span:SourceSpan):Void
			readWireShape(session, reads, child, format, seen);
		switch type {
			case TAbstract(name, _, _):
				reads.read(WireShape, name.name);
			case TAnonymous(_, fields):
				session.declarations.wireAliasCandidates([for (field in fields) field.name]);
			case TInstance(NominalKind.Class, name, arguments) if (arguments.length == 0):
				var declaration = session.classDecls.headerById(name.symbol);
				reads.read(WireShape, name.name);
				if (declaration != null)
					for (field in declaration.fields)
						if (!field.isStatic) {
							if (field.initializer != null)
								session.readUnit(UnitKind.initializer(name.name, field.name));
							visit(session.declarations.types.fieldType(name.name, field), field.span);
						}
			case TInstance(NominalKind.Enum, name, _):
				var declaration = session.enumDecls.entryById(name.symbol);
				reads.read(WireShape, name.name);
				if (declaration != null)
					for (enumCase in declaration.cases)
						for (parameter in enumCase.params) {
							var parameterType = session.representation.enumParameterType(declaration.typeParameters,
								parameter, type);
							if (!VoidArguments.isVoid(parameterType))
								visit(parameterType, parameter.span);
						}
			default:
		}
		walkStructuralChildren(type, syntheticSpan, visit);
	}

	static function walkStructuralChildren(type:CompilerType, span:SourceSpan,
			visit:(CompilerType, SourceSpan) -> Void):Void {
		switch type {
			case TAbstract(_, _, element), TNullable(element), TArray(element):
				visit(element, span);
			case TAnonymous(_, fields):
				for (field in fields)
					visit(field.type, span);
			case TMap(key, value):
				switch key {
					case TInstance(NominalKind.Enum, _, _), TAbstract(_, _, _): visit(key, span);
					default:
				}
				visit(value, span);
			default:
		}
	}

	static function wireAlias(session:TypingSession, type:CompilerType):Null<AstTypeAlias> {
		var fields = switch type {
			case TAnonymous(_, fields): fields;
			default: throw new InternalError("Expected a structural wire type");
		};
		var explicit:Null<AstTypeAlias> = null, inferred:Null<AstTypeAlias> = null;
		for (alias in session.declarations.wireAliasCandidates([for (field in fields) field.name])) {
			var annotated = annotatedAlias(alias);
			if (!annotated && inferred != null)
				continue;
			var resolved:CompilerType;
			try {
				resolved = session.declarations.resolve(AstType.NamedType(alias.name), alias.span);
			} catch (error:CompileError) {
				// An unused typedef with the same field names may have an unresolved type.
				if (annotated)
					throw error;
				continue;
			}
			if (!TypeRelations.equals(resolved, type))
				continue;
			if (annotated) {
				validateWireMarker(alias.metadata);
				if (explicit != null)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Wire typedefs "${explicit.name}" and "${alias.name}" have the same structural type',
						alias.span);
				explicit = alias;
			} else
				inferred = alias;
		}
		return explicit ?? inferred;
	}

	/** Whether typedef `alias` or one of its fields has a wire annotation. */
	static function annotatedAlias(alias:AstTypeAlias):Bool {
		var source = switch alias.type {
			case AnonymousType(fields): fields;
			default: throw new InternalError("Wire alias must be anonymous");
		};
		return alias.metadata.any(meta -> meta.name == "wire" || meta.name == "omitNull")
			|| source.any(field -> field.metadata.any(meta -> meta.name == "id" || isRename(meta)
			|| meta.name == "omitNull" || isConstraint(meta.name)));
	}

	function anonymousWireFields(session:TypingSession, type:CompilerType, span:SourceSpan):Array<WireField> {
		var alias = wireAlias(session, type);
		var sourceFields = alias == null ? [] : switch alias.type {
			case AnonymousType(fields): fields;
			default: throw new InternalError("Wire alias must be anonymous");
		};
		var resolvedFields = switch type {
			case TAnonymous(_, fields): fields;
			default: throw new InternalError("Wire type must be anonymous");
		};
		var owner = alias == null ? "record" : alias.name;
		var typeOmitNull = alias != null && hasOmitNull(alias.metadata);
		// The fields are placed at the typedef's members.
		var reads = session.declarations.reads;
		if (alias != null && reads != null && reads.recording)
			reads.read(Location, alias.name);
		var result:Array<WireField> = [], ids:Map<Int, String> = [], wireNames:Map<String, String> = [];
		var resolvedByName = [for (field in resolvedFields) field.name => field];
		var names = alias == null
			? [for (field in resolvedFields) field.name] : [for (field in sourceFields) field.name];
		for (index in 0...names.length) {
			var resolved = resolvedByName.get(names[index]),
				metadata:Array<AstMetadata> = alias == null ? [] : sourceFields[index].metadata,
				position = alias == null ? span : sourceFields[index].span;
			if (resolved == null)
				throw new InternalError('Missing resolved field "${names[index]}" in wire record "$owner"');
			var field:TypedField = {
				name: resolved.name,
				metadata: metadata,
				type: resolved.type,
				initializer: null,
				inlineValue: null,
				readAccess: null,
				writeAccess: null,
				isStatic: false,
				isInline: false,
				isFinal: resolved.isFinal,
				span: position,
				nullSafetyOff: compiler.types.typing.NullSafety.turnsOff(metadata)
			};
			var id = memberId(metadata, owner + "." + field.name, position);
			if (id != 0 && ids.exists(id))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate @:id($id) in $owner', position);
			ids.set(id, field.name);
			var renamed = memberRename(metadata, owner + "." + field.name, position),
				wireName = renamed == null ? field.name : renamed;
			if (wireNames.exists(wireName))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Duplicate serialized field name "$wireName" in $owner', position);
			wireNames.set(wireName, field.name);
			var fieldOmitNull = hasOmitNull(metadata);
			if (fieldOmitNull && !isNullableType(field.type))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'@:omitNull on "$owner.${field.name}" requires a Null<T> field', position);
			var abstractError = abstractWireViolation(session, field.type, format);
			if (abstractError != null)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, abstractError, position);
			if (!isRequestType(session, field.type, format))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire record field "$owner.${field.name}" has unsupported type "${field.type}"',
					position);
			result.push({
				field: field,
				id: id,
				wireName: wireName,
				omitNull: isNullableType(field.type) && (typeOmitNull || fieldOmitNull),
				constraints: memberConstraints(metadata, field.type, owner + "." + field.name)
			});
		}
		return orderFields(result, owner);
	}

	function orderFields(fields:Array<WireField>, owner:String):Array<WireField> {
		if (fields.length > 0) {
			var named = !fields.any(member -> member.id != 0);
			for (member in fields)
				checkKeyMode(named, member.id, owner + "." + member.field.name, member.field.span);
			if (!named)
				fields.sort((left, right) -> std.Comparison.compare(left.id, right.id));
			else if (format == MessagePack)
				fields.sort((left, right) -> std.Comparison.compare(left.wireName, right.wireName));
		}
		return fields;
	}

	function checkKeyMode(named:Bool, id:Int, member:String, span:SourceSpan):Void {
		if (!named && id == 0)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Wire member "$member" needs @:id(n): cannot mix named and numbered members', span);
	}

	function collectType(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>,
			reachable:Map<String, WireCodecRequest>, visiting:Map<String, Bool>, path:Array<String>, span:SourceSpan,
			recursion:Bool = false):Void {
		var abstractError = abstractWireViolation(session, type, format);
		if (abstractError != null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, abstractError, span);
		if (!isRequestType(session, type, format))
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'$label does not support type "$type" in the current wire profile', span);
		var key = typeKey(type);
		if (reachable.exists(key))
			return;
		if (format == Json && isJsonValue(type)) {
			reachable.set(key, {type: type, span: span});
			return;
		}
		if (visiting.exists(key)) {
			// `Json` reads and writes a type that holds itself with functions that call each other. A MessagePack or JSON
			// schema spells its whole shape, which has to end.
			if (recursion)
				return;
			var schemaKind = switch type {
				case TInstance(NominalKind.Enum, _, _): "enum";
				default: "record";
			};
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'$label $schemaKind schema cannot be recursive (${path.concat([key]).join(" -> ")})', span);
		}
		visiting.set(key, true);
		path.push(key);
		function visit(child:CompilerType, childSpan:SourceSpan):Void
			collectType(session, child, classes, enums, reachable, visiting, path, childSpan, recursion);
		switch type {
			case TAnonymous(_, _):
				for (wireField in anonymousWireFields(session, type, span))
					visit(wireField.field.type, wireField.field.span);
			case TInstance(NominalKind.Class, name, _):
				var declaration = classes.get(name.name);
				if (declaration == null)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'MessagePack record "$name" is not available in the typed program', span);
				else {
					if (declaration.base != null)
						BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'MessagePack record "$name" cannot extend another class yet',
							declaration.span);
					validateWireMarker(session.classDecls.getById(name.symbol).metadata);
					if (declaration.isNativeValue)
						BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Wire record "$name" requires managed storage',
							span);
					for (wireField in serializableFields(session, declaration))
						visit(wireField.field.type, wireField.field.span);
				}
			case TInstance(NominalKind.Enum, name, _):
				var tagField = tagOf(enumStyle(session.enumDecls.getById(name.symbol)));
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span);
				if (cases.length == 0)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'MessagePack enum "$name" must declare at least one constructor',
						declaration.span);
				for (wireCase in cases)
					for (field in wirePayload(session, type, name.name, wireCase.index)) {
						var fieldType = field.type;
						if (fieldType != null) {
							if (tagField != null && isPlainFormat()) {
								if (field.name == null)
									BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
										'Internally-tagged enum "$name.${wireCase.caseDecl.name}" requires named parameters',
										field.span);
								if (field.name == tagField)
									BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
										'Internally-tagged enum "$name.${wireCase.caseDecl.name}" parameter "${field.name}" collides with tag "$tagField"',
										field.span);
							}
							visit(fieldType, wireCase.caseDecl.span);
						}
					}
			case TMap(keyType, valueType):
				switch keyType {
					case TAbstract(_, _, _):
						visit(keyType, span);
					default:
				}
				switch TypeRelations.abstractRepresentation(keyType) {
					case TInstance(NominalKind.Enum, name, _):
						enumStyle(session.enumDecls.getById(name.symbol));
						var declaration = requiredEnum(enums, name.name, span),
							cases = wireEnumCases(declaration, span);
						if (cases.length == 0)
							BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'MessagePack enum "$name" must declare at least one constructor',
								declaration.span);
					default:
				}
				visit(valueType, span);
			default:
				walkStructuralChildren(type, span, visit);
		}
		path.pop();
		visiting.remove(key);
		reachable.set(key, {type: type, span: span});
	}

	function serializableFields(session:TypingSession, declaration:TypedClass):Array<WireField> {
		var result:Array<WireField> = [], ids:Map<Int, TypedField> = [], wireNames:Map<String, TypedField> = [];
		var classDecl = session.classDecls.get(declaration.name),
			typeOmitNull = classDecl != null && hasOmitNull(classDecl.metadata);
		for (field in declaration.fields) {
			if (field.isStatic)
				continue;
			var wireField = field;
			for (metadata in field.metadata)
				if (metadata.name == "optional") {
					wireField = {
						name: field.name, metadata: field.metadata, type: CompilerTypes.nullable(field.type),
						initializer: field.initializer, inlineValue: field.inlineValue,
						readAccess: field.readAccess, writeAccess: field.writeAccess,
						isStatic: field.isStatic, isInline: field.isInline, isFinal: field.isFinal,
						span: field.span, nullSafetyOff: field.nullSafetyOff
					};
					break;
				}
			if (!hasDirectStorage(field))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record field "${declaration.name}.${field.name}" must have direct storage',
					field.span);
			var abstractError = abstractWireViolation(session, field.type, format);
			if (abstractError != null)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, abstractError, field.span);
			if (!isRequestType(session, field.type, format))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record field "${declaration.name}.${field.name}" has unsupported type "${field.type}"',
					field.span);
			if (field.initializer != null && !isWireDefaultExpression(session, field.initializer))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record field "${declaration.name}.${field.name}" has an unsupported wire default; use a literal, null, enum constructor, or simple array/map literal',
					field.span);
			var id = memberId(field.metadata, declaration.name + "." + field.name, field.span);
			if (id != 0 && ids.exists(id)) {
				var previous = ids.get(id);
				if (previous == null)
					throw new InternalError('Missing MessagePack record field for @:id($id)');
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record fields "${declaration.name}.${previous.name}" and "${declaration.name}.${field.name}" use duplicate @:id($id)',
					field.span);
			}
			ids.set(id, field);
			var renamed = memberRename(field.metadata, declaration.name + "." + field.name, field.span),
				wireName = renamed == null ? field.name : renamed;
			if (wireNames.exists(wireName)) {
				var previous = wireNames.get(wireName);
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire record fields "${declaration.name}.${previous == null ? "" : previous.name}" and "${declaration.name}.${field.name}" use duplicate serialized name "$wireName"',
					field.span);
			}
			wireNames.set(wireName, field);
			var fieldOmitNull = hasOmitNull(field.metadata);
			if (fieldOmitNull && !isNullableType(wireField.type))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'@:omitNull on "${declaration.name}.${field.name}" requires a Null<T> field', field.span);
			result.push({
				field: wireField,
				id: id,
				wireName: wireName,
				omitNull: isNullableType(wireField.type) && (typeOmitNull || fieldOmitNull),
				constraints: memberConstraints(field.metadata, wireField.type, declaration.name + "." + field.name)
			});
		}
		return orderFields(result, declaration.name);
	}

	function recordFields(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			span:SourceSpan):Array<WireField>
		return switch type {
			case TInstance(NominalKind.Class, name, _): serializableFields(session,
				requiredClass(classes, name.name, span));
			case TAnonymous(_, _): anonymousWireFields(session, type, span);
			default: throw new InternalError('No wire record fields for "$type"');
		};

	public static function memberId(metadata:Array<AstMetadata>, name:String, span:SourceSpan):Int {
		var id = 0;
		for (annotation in metadata) {
			if (annotation.name != "id")
				continue;
			if (id != 0)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire member "$name" cannot declare @:id more than once', annotation.span);
			if (annotation.arguments.length != 1)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:id requires exactly one integer argument',
					annotation.span);
			switch annotation.arguments[0] {
				case compiler.syntax.Ast.AstExpression.IntegerLiteral(value, _),
					compiler.syntax.Ast.AstExpression.HexBitsLiteral(value, _):
					id = value;
				default:
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:id requires an integer literal argument',
						annotation.span);
			}
			if (id <= 0)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:id must be a positive integer', span);
		}
		return id;
	}

	/** `@:rename("name")`, or `@:name("name")`: the name a member has outside the program. */
	static function isRename(annotation:AstMetadata):Bool
		return annotation.name == "rename" || annotation.name == "name";

	public static function memberRename(metadata:Array<AstMetadata>, name:String, span:SourceSpan):Null<String> {
		var renamed:Null<String> = null;
		for (annotation in metadata) {
			if (!isRename(annotation))
				continue;
			if (renamed != null)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire member "$name" cannot declare @:${annotation.name} more than once', annotation.span);
			if (annotation.arguments.length != 1)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'@:${annotation.name} requires exactly one string argument',
					annotation.span);
			switch annotation.arguments[0] {
				case compiler.syntax.Ast.AstExpression.StringLiteral(value, _):
					renamed = value;
				default:
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:${annotation.name} requires a string literal argument',
						annotation.span);
			}
		}
		return renamed;
	}

	/** Whether annotation `name` constrains a wire field or service parameter (`memberConstraints`). */
	public static function isConstraint(name:String):Bool
		return switch name {
			case "min" | "max" | "minLength" | "maxLength" | "pattern" | "minItems" | "maxItems": true;
			default: false;
		};

	/**
	 * What the constraint annotations in `metadata` allow of the member `name` of `type`, in the order written. Each fits one kind
	 * of type, which may be nullable: `@:min` and `@:max` a number, `@:minLength`, `@:maxLength` and `@:pattern` a string,
	 * `@:minItems` and `@:maxItems` an array.
	 */
	public static function memberConstraints(metadata:Array<AstMetadata>, type:CompilerType,
			name:String):Array<WireConstraint> {
		var result:Array<WireConstraint> = [], bounds:Map<String, WireBound> = [];
		for (annotation in metadata) {
			if (!isConstraint(annotation.name))
				continue;
			var shown = "@:" + annotation.name, span = annotation.span;
			function reject(message:String):Void
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, message, span);
			if (metadata.any(other -> other != annotation && other.name == annotation.name))
				reject('"$name" cannot declare $shown more than once');
			var value = switch type {
				case TNullable(element): TypeRelations.abstractRepresentation(element);
				default: TypeRelations.abstractRepresentation(type);
			}, argument = annotation.arguments.length == 1 ? annotation.arguments[0] : null;
			switch annotation.name {
				case "min", "max":
					if (!value.match(TInt | TInt64 | TFloat))
						reject('$shown on "$name" requires a numeric type');
					var bound = argument == null ? null : numericBound(argument);
					if (bound == null)
						reject('$shown requires exactly one numeric literal argument');
					else {
						bounds.set(annotation.name, bound);
						result.push({keyword: annotation.name == "min" ? "minimum" : "maximum", json: bound.text});
					}
				case "pattern":
					if (!value.match(TString))
						reject('$shown on "$name" requires a String type');
					switch argument {
						case StringLiteral(pattern, _): result.push({
							keyword: "pattern",
							json: DynamicJson.stringify(pattern)
						});
						default: reject('$shown requires exactly one string literal argument');
					}
				default:
					var items = annotation.name.endsWith("Items");
					if (items ? !value.match(TArray(_)) : !value.match(TString))
						reject('$shown on "$name" requires ${items ? "an Array" : "a String"} type');
					switch argument {
						case IntegerLiteral(count, _) if (count >= 0):
							var bound = integerBound(count);
							bounds.set(annotation.name, bound);
							result.push({keyword: annotation.name, json: bound.text});
						default: reject('$shown requires exactly one non-negative integer literal argument');
					}
			}
			for (suffix in ["", "Length", "Items"]) {
				var low = bounds.get("min" + suffix), high = bounds.get("max" + suffix);
				if (low != null && high != null && above(low, high))
					reject('@:min$suffix(${low.text}) on "$name" is greater than @:max$suffix(${high.text})');
			}
		}
		return result;
	}

	static function integerBound(value:Int64):WireBound {
		var text = std.Int64.toStr(value);
		return {text: text, integer: value, number: NumberText.parseFloat(text)};
	}

	/** Formats a finite `Float` as a canonical JSON number (`5` for `5.0`), or null if non-finite. */
	public static function floatJson(value:Float):Null<String> {
		if (!Math.isFinite(value))
			return null;
		// A whole number is written alike by every build of the compiler, `5` for `5.0`.
		if (value == Math.ffloor(value) && Math.abs(value) < 9007199254740992.0)
			return std.Int64.toStr(std.Int64.fromFloat(value));
		return DynamicJson.stringify(value);
	}

	/** The bound the numeric literal `value`, negated or not, writes; null for any other expression. */
	static function numericBound(value:compiler.syntax.Ast.AstExpression, negated:Bool = false):Null<WireBound>
		return switch value {
			case IntegerLiteral(number, _), HexBitsLiteral(number, _):
				var wide:Int64 = number;
				integerBound(negated ? std.Int64.neg(wide) : wide);
			case Int64Literal(number, _): integerBound(negated ? std.Int64.neg(number) : number);
			case FloatLiteral(number, _):
				var signed = negated ? -number : number;
				// A whole number is written alike by every build of the compiler, `5` for `5.0`.
				if (signed == Math.ffloor(signed) && Math.abs(signed) < 9007199254740992.0)
					integerBound(std.Int64.fromFloat(signed));
				else if (Math.isFinite(signed))
					{text: DynamicJson.stringify(signed), integer: null, number: signed};
				else
					null;
			case Negate(inner, _) if (!negated): numericBound(inner, true);
			default: null;
		};

	/**
	 * The JSON of `value`, the default of a record field or service parameter of `type`. Null when there is none, or it is not a
	 * literal the type holds as written: an expression, or a literal a `@:from` function converts.
	 */
	public static function literalDefault(session:TypingSession, value:Null<compiler.syntax.Ast.AstExpression>,
			type:CompilerType, ?typer:compiler.types.typing.BodyTyping):Null<String> {
		if (value == null)
			return null;
		var target = switch type {
			case TNullable(element): element;
			default: type;
		};
		switch value {
			case QuantityLiteral(spelling, suffix, span) if (typer != null && target.match(TAbstract(_, _, TFloat))):
				var resolved = compiler.types.typing.AbstractUnits.resolveQuantityLiteral(session, typer, spelling,
					suffix, target, span);
				return TypeRelations.equals(resolved.type, target) ? floatJson(resolved.value) : null;
			case Negate(QuantityLiteral(spelling, suffix, span), _)
				if (typer != null && target.match(TAbstract(_, _, TFloat))):
				var resolved = compiler.types.typing.AbstractUnits.resolveQuantityLiteral(session, typer, spelling,
					suffix, target, span);
				return TypeRelations.equals(resolved.type, target) ? floatJson(-resolved.value) : null;
			default:
		}
		var literal = switch value {
			case Negate(inner, _): inner;
			default: value;
		}, written = switch literal {
			case NullLiteral(_): return isNullableType(type) ? "null" : null;
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case Int64Literal(_, _): TInt64;
			case FloatLiteral(_, _): TFloat;
			case StringLiteral(_, _): TString;
			case BoolLiteral(_, _): TBool;
			default: return null;
		};
		if (target.match(TAbstract(_, _, _)))
			switch session.declarations.conversions.route(written, target) {
				case FromType(_):
				case null, _: return null;
			}
		return switch [TypeRelations.abstractRepresentation(target), value] {
			case [TString, StringLiteral(text, _)]: DynamicJson.stringify(text);
			case [TBool, BoolLiteral(flag, _)]: flag ? "true" : "false";
			// There the literal is the value its digits write, not the Int of its bits.
			case [TInt64, HexBitsLiteral(bits, _)]: std.Int64.toStr(std.Int64.make(0, bits));
			case [TInt64,
				Negate(HexBitsLiteral(bits, _), _)]: std.Int64.toStr(std.Int64.neg(std.Int64.make(0, bits)));
			case [TInt | TInt64 | TFloat, _]: var number = numericBound(value);
				number == null ? null : number.text;
			default: null;
		};
	}

	static function above(left:WireBound, right:WireBound):Bool {
		var low = left.integer, high = right.integer;
		return low != null && high != null ? std.Int64.compare(low, high) > 0 : left.number > right.number;
	}

	static function hasOmitNull(metadata:Array<AstMetadata>):Bool {
		var found = false;
		for (annotation in metadata) {
			if (annotation.name != "omitNull")
				continue;
			if (annotation.arguments.length != 0)
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:omitNull does not accept arguments',
					annotation.span);
			found = true;
		}
		return found;
	}

	function wireEnumCases(declaration:TypedEnum, span:SourceSpan):Array<WireEnumCase> {
		var result:Array<WireEnumCase> = [],
			ids:Map<Int, TypedEnumCase> = [],
			wireNames:Map<String, TypedEnumCase> = [];
		for (index in 0...declaration.cases.length) {
			var caseDecl = declaration.cases[index];
			var id = memberId(caseDecl.metadata, declaration.name + "." + caseDecl.name, caseDecl.span);
			if (id != 0 && ids.exists(id)) {
				var previous = ids.get(id);
				if (previous == null)
					throw new InternalError('Missing MessagePack enum constructor for @:id($id)');
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack enum "${declaration.name}" constructors "${previous.name}" and "${caseDecl.name}" use duplicate @:id($id)',
					caseDecl.span);
			}
			ids.set(id, caseDecl);
			var renamed = memberRename(caseDecl.metadata, declaration.name + "." + caseDecl.name, caseDecl.span),
				wireName = renamed == null ? caseDecl.name : renamed;
			if (wireNames.exists(wireName)) {
				var previous = wireNames.get(wireName);
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire enum "${declaration.name}" constructors "${previous == null ? "" : previous.name}" and "${caseDecl.name}" use duplicate serialized name "$wireName"',
					caseDecl.span);
			}
			wireNames.set(wireName, caseDecl);
			result.push({caseDecl: caseDecl, index: index, id: id, wireName: wireName});
		}
		if (result.length > 0) {
			var named = !result.any(member -> member.id != 0);
			for (member in result)
				checkKeyMode(named, member.id, declaration.name + "." + member.caseDecl.name, member.caseDecl.span);
		}
		return result;
	}

	function intComparator(request:WireCodecRequest):TypedFunction {
		b.begin();
		var rootMark = b.markStmts(),
			left = local(localNamed("left"), TInt, request.span),
			right = local(localNamed("right"), TInt, request.span),
			result = b.emitConditional(b.emitBinary(KLess, left, right, TBool, request.span),
				intLiteral(-1, request.span),
				b.emitConditional(b.emitBinary(KLess, right, left, TBool, request.span), intLiteral(1, request.span),
				intLiteral(0, request.span), TInt, request.span),
				TInt, request.span);
		b.pushStmt(b.emitReturnId(result, request.span));
		return generatedFunction(intCompareName(), [
			{local: localNamed("left"), type: TInt},
			{local: localNamed("right"), type: TInt}
		], TInt, rootMark, request, "map-int-compare", TInt);
	}

	function intCompareName():String
		return formatPrefix() + "map-int-compare";

	function stringCompareName():String
		return formatPrefix() + "map-string-compare";

	function stringComparator(request:WireCodecRequest):TypedFunction {
		b.begin();
		var rootMark = b.markStmts(),
			left = local(localNamed("left"), TString, request.span),
			right = local(localNamed("right"), TString, request.span),
			result = b.emitCall2(compareUtf8Name(), left, right, TInt, request.span);
		b.pushStmt(b.emitReturnId(result, request.span));
		return generatedFunction(stringCompareName(), [
			{local: localNamed("left"), type: TString},
			{local: localNamed("right"), type: TString}
		], TInt, rootMark, request, "map-string-compare", TString);
	}

	/** The UTF-8 order of this format's writer, which every encoding codec loads: it constructs one. */
	inline function compareUtf8Name():String
		return writerClassName() + ".compareUtf8";

	function enumComparatorName(type:CompilerType):String
		return formatPrefix() + "map-enum-compare:" + typeKey(type);

	function enumKeyExpression(valueId:TypedExprId, cases:Array<WireEnumCase>, span:SourceSpan):TypedExprId {
		var named = isPlainFormat() || cases[0].id == 0,
			resultType:CompilerType = named ? TString : TInt,
			result = named ? stringLiteral("", span) : intLiteral(0, span);
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				condition = b.emitBinary(KEqual, b.emitEnumIndexId(valueId, span), intLiteral(wireCase.index, span),
					TBool, span);
			result = b.emitConditional(condition, keyLiteral(named ? 0 : wireCase.id, wireCase.wireName, span), result,
				resultType, span);
		}
		return result;
	}

	function enumComparator(session:TypingSession, type:CompilerType, declaration:TypedEnum,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, false);
		b.begin();
		var rootMark = b.markStmts(),
			cases = wireEnumCases(declaration, request.span),
			left = local(localNamed("left"), type, request.span),
			right = local(localNamed("right"), type, request.span),
			leftKey = enumKeyExpression(left, cases, request.span),
			rightKey = enumKeyExpression(right, cases, request.span),
			result = (isPlainFormat() || cases[0].id == 0)
				? b.emitCall2(compareUtf8Name(), leftKey, rightKey, TInt, request.span)
				: b.emitConditional(b.emitBinary(KLess, leftKey, rightKey, TBool, request.span),
				intLiteral(-1, request.span),
				b.emitConditional(b.emitBinary(KLess, rightKey, leftKey, TBool, request.span),
				intLiteral(1, request.span), intLiteral(0, request.span), TInt, request.span),
				TInt, request.span);
		b.pushStmt(b.emitReturnId(result, request.span));
		return generatedFunction(enumComparatorName(type), [
			{local: localNamed("left"), type: type},
			{local: localNamed("right"), type: type}
		], TInt, rootMark, request, "map-enum-compare", type);
	}

	function mapKeyComparator(session:TypingSession, type:CompilerType, span:SourceSpan):TypedExprId {
		var rep = TypeRelations.abstractRepresentation(type);
		return switch rep {
			case TString: b.emitFunctionRef(askCodec(session, stringCompareName()),
				TFunction([type, type], TInt, []), span);
			case TInt: b.emitFunctionRef(askCodec(session, intCompareName()),
				TFunction([type, type], TInt, []), span);
			case TInstance(NominalKind.Enum, _, _): b.emitFunctionRef(askCodec(session, enumComparatorName(rep)),
				TFunction([type, type], TInt, []), span);
			default: throw new InternalError('No MessagePack map key comparator for "$type"');
		};
	}

	function valueEncoder(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, false);
		b.begin();
		var rootMark = b.markStmts(),
			writerType = classType(writerClassName()),
			valueType = type,
			writer = local(localNamed("writer"), writerType, request.span),
			value = local(localNamed("value"), valueType, request.span);
		emitEncodeValueStatements(session, classes, enums, writer, value, type, request.span);
		return generatedFunction(valueEncodeName(type), [
			{local: localNamed("writer"), type: writerType},
			{local: localNamed("value"), type: valueType}
		], TVoid, rootMark, request, "value-encode", type);
	}

	function emitEncodeValueStatements(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, writerId:TypedExprId, valueId:TypedExprId, type:CompilerType,
			span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				var castVal = session.representation.boundaryCastId(b, valueId, representation);
				switch representation {
					case TArray(_), TMap(_, _), TAnonymous(_, _), TInstance(_, _, _) if (!isReadonlyView(type)):
						var thenStart = b.commitStmtIds([
							b.emitExpressionStmtId(writerCall0(writerId, "writeNil", TVoid, span), span)
						]);
						var elseMark = b.markStmts();
						emitEncodeNestedValueStatements(session, writerId, castVal, representation, span);
						var elseCount = b.stmtStack.length - elseMark,
							elseStart = b.commitStmts(elseMark);
						b.pushStmt(b.emitIfId(isNullValue(valueId, type, span), thenStart, 1, elseStart, elseCount,
							span));
					default:
						emitEncodeNestedValueStatements(session, writerId, castVal, representation, span);
				}
			case TNullable(element):
				var nonNullValue = b.emitCastId(valueId, element, span),
					thenStart = b.commitStmtIds([
						b.emitExpressionStmtId(writerCall0(writerId, "writeNil", TVoid, span), span)
					]),
					elseMark = b.markStmts();
				emitEncodeNestedValueStatements(session, writerId, nonNullValue, element, span);
				var elseCount = b.stmtStack.length - elseMark,
					elseStart = b.commitStmts(elseMark);
				b.pushStmt(b.emitIfId(isNullValue(valueId, type, span), thenStart, 1, elseStart, elseCount, span));
			case TArray(element):
				var indexName = localNamed("__wire_array_index"),
					arrayLength = b.emitArrayLength(valueId, span),
					index = local(indexName, TInt, span);
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeArrayHeader", arrayLength, TVoid, span),
					span));
				b.pushStmt(b.emitVarId(indexName, intLiteral(0, span), span));
				var loopMark = b.markStmts();
				b.pushStmt(b.emitExpressionStmtId(b.emitCall2(askCodec(session, valueEncodeName(element)), writerId,
					b.emitIndexIds(valueId, index, element, span), TVoid, span), span));
				b.pushStmt(b.emitAssignId(indexName, b.emitBinary(KAdd, index, intLiteral(1, span), TInt, span), span));
				var loopCount = b.stmtStack.length - loopMark,
					loopStart = b.commitStmts(loopMark);
				b.pushStmt(b.emitWhileId(b.emitBinary(KLess, index, arrayLength, TBool, span), loopStart, loopCount,
					span));
			case TMap(keyType, valueType):
				var keysType = TArray(keyType),
					keysName = localNamed("__wire_map_keys"),
					keyName = localNamed("__wire_map_key"),
					indexName = localNamed("__wire_map_index"),
					keys = local(keysName, keysType, span),
					key = local(keyName, keyType, span),
					index = local(indexName, TInt, span),
					keysExpression = b.emitCollectionCallIds(valueId, "keys", 0, 0, keysType, span),
					comparator = mapKeyComparator(session, keyType, span);
				b.pushStmt(b.emitVarId(keysName, b.emitNewArrayId(keyType, intLiteral(0, span), keysType, span), span));
				var forMark = b.markStmts();
				b.pushStmt(b.emitExpressionStmtId(b.emitBinary(KArrayPush, keys, key, TInt, span), span));
				var forCount = b.stmtStack.length - forMark,
					forStart = b.commitStmts(forMark);
				b.pushStmt(b.emitForInId(keyName, null, keysExpression, forStart, forCount, span));
				b.pushStmt(b.emitExpressionStmtId(b.emitBinary(KArraySort, keys, comparator, TVoid, span), span));
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeMapHeader",
					b.emitArrayLength(keys, span), TVoid, span), span));
				b.pushStmt(b.emitVarId(indexName, intLiteral(0, span), span));
				var mapMark = b.markStmts(),
					mapKey = b.emitIndexIds(keys, index, keyType, span);
				emitMapKeyEncodeStatements(session, writerId, mapKey, keyType, enums, span);
				b.pushStmt(b.emitExpressionStmtId(b.emitCall2(askCodec(session, valueEncodeName(valueType)), writerId,
					b.emitMapGetIds(valueId, mapKey, valueType, span), TVoid, span), span));
				b.pushStmt(b.emitAssignId(indexName, b.emitBinary(KAdd, index, intLiteral(1, span), TInt, span), span));
				var mapCount = b.stmtStack.length - mapMark,
					mapStart = b.commitStmts(mapMark);
				b.pushStmt(b.emitWhileId(b.emitBinary(KLess, index, b.emitArrayLength(keys, span), TBool, span),
					mapStart, mapCount, span));
			case TInstance(NominalKind.Class, _, _), TAnonymous(_, _):
				var fields = recordFields(session, type, classes, span);
				function readFieldValue(wireField:WireField):TypedExprId {
					var field = wireField.field,
						storageType = field.type;
					if (switch type {
						case TInstance(NominalKind.Class, _, _): true;
						default: false;
					})
						for (declaredField in requiredClass(classes, switch type {
						case TInstance(_, name, _): name.name;
						default: "";
					}, span).fields)
						if (declaredField.name == field.name) {
						storageType = declaredField.type;
						break;
					}
					var storedValue = b.emitField(valueId, field.name, storageType, field.span);
					return b.emitCastId(storedValue, field.type, field.span);
				}
				var hasOmit = fields.any(wf -> wf.omitNull),
					headerMethod = recordHeader(true, isPlainFormat() || fields.length == 0 || fields[0].id == 0);
				if (hasOmit) {
					var fixedCount = 0;
					for (wireField in fields)
						if (!wireField.omitNull)
							fixedCount++;
					var countName = localNamed("__wire_count"),
						countExpr = local(countName, TInt, span);
					b.pushStmt(b.emitVarId(countName, intLiteral(fixedCount, span), span));
					for (wireField in fields)
						if (wireField.omitNull) {
							var fieldValue = readFieldValue(wireField),
								nonNull = b.emitUnary(KNot, isNullValue(fieldValue, wireField.field.type,
									wireField.field.span), TBool, wireField.field.span);
							b.pushStmt(b.emitIfSingle(nonNull,
								b.emitAssignId(countName,
								b.emitBinary(KAdd, countExpr, intLiteral(1, wireField.field.span), TInt,
								wireField.field.span),
								wireField.field.span),
								wireField.field.span));
						}
					b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, headerMethod, countExpr, TVoid, span),
						span));
				} else
					b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, headerMethod,
						intLiteral(fields.length, span), TVoid, span), span));
				for (wireField in fields) {
					var field = wireField.field,
						fieldValue = readFieldValue(wireField);
					if (wireField.omitNull) {
						var thenMark = b.markStmts();
						b.pushStmt(writeMemberKey(writerId, wireField.id, wireField.wireName, span));
						emitEncodeNestedValueStatements(session, writerId, fieldValue, field.type, field.span);
						var thenCount = b.stmtStack.length - thenMark,
							thenStart = b.commitStmts(thenMark),
							nonNull = b.emitUnary(KNot, isNullValue(fieldValue, field.type, field.span), TBool,
								field.span);
						b.pushStmt(b.emitIfId(nonNull, thenStart, thenCount, 0, 0, field.span));
					} else {
						b.pushStmt(writeMemberKey(writerId, wireField.id, wireField.wireName, span));
						emitEncodeNestedValueStatements(session, writerId, fieldValue, field.type, field.span);
					}
				}
			case TInstance(NominalKind.Enum, _, _) if (format == Json && isJsonValue(type)):
				var printed = b.emitCall2(StdlibNames.JSON_PRINT, valueId, stringLiteral("", span), TString, span);
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeRawJson", printed, TVoid, span), span));
			case TInstance(NominalKind.Enum, name, _):
				var enumAst = session.enumDecls.get(name.name),
					style = enumAst == null ? null : enumStyle(enumAst),
					tagField = tagOf(style),
					declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span);
				if (style == Text)
					b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeString",
						enumKeyExpression(valueId, cases, span), TVoid, span), span));
				else if (tagField != null && format == Json) {
					var enumOmitNull = enumAst != null && hasOmitNull(enumAst.metadata);
					var fallbackStmt = b.emitThrowId(stringLiteral('Unknown JSON constructor for enum "$name"', span),
						span);
					for (caseIndex in 0...cases.length) {
						var wireCase = cases[cases.length - caseIndex - 1],
							caseOmitNull = enumOmitNull || hasOmitNull(wireCase.caseDecl.metadata),
							payload = [for (field in wirePayload(session, type, name.name, wireCase.index))
								if (field.type != null) field],
							hasOmit = caseOmitNull && payload.any(f -> isNullableType(cast f.type)),
							branchMark = b.markStmts();
						if (hasOmit) {
							var fixedCount = 1;
							for (field in payload)
								if (!isNullableType(cast field.type))
									fixedCount++;
							var countName = localNamed("__wire_count"),
								countExpr = local(countName, TInt, span);
							b.pushStmt(b.emitVarId(countName, intLiteral(fixedCount, span), span));
							for (field in payload) {
								var parameterType:CompilerType = cast field.type;
								if (isNullableType(parameterType)) {
									var fieldValue = session.representation.boundaryCastId(b,
										b.emitEnumFieldId(valueId, wireCase.index, field.index, field.storage, span),
										parameterType);
									var nonNull = b.emitUnary(KNot, isNullValue(fieldValue, parameterType, span),
										TBool, span);
									b.pushStmt(b.emitIfSingle(nonNull,
										b.emitAssignId(countName,
										b.emitBinary(KAdd, countExpr, intLiteral(1, span), TInt, span), span),
										span));
								}
							}
							b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeObjectHeader", countExpr,
								TVoid, span), span));
						} else
							b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeObjectHeader",
								intLiteral(1 + payload.length, span), TVoid, span), span));
						b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeString",
							stringLiteral(tagField, span), TVoid, span), span));
						b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeString",
							stringLiteral(wireCase.wireName, span), TVoid, span), span));
						for (field in payload) {
							var parameterType:CompilerType = cast field.type,
								fieldName:String = field.name == null ? "" : field.name,
								fieldValue = session.representation.boundaryCastId(b,
									b.emitEnumFieldId(valueId, wireCase.index, field.index, field.storage, span),
									parameterType);
							if (caseOmitNull && isNullableType(parameterType)) {
								var thenMark = b.markStmts();
								b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeString",
									stringLiteral(fieldName, span), TVoid, span), span));
								emitEncodeNestedValueStatements(session, writerId, fieldValue, parameterType, span);
								var thenCount = b.stmtStack.length - thenMark,
									thenStart = b.commitStmts(thenMark),
									nonNull = b.emitUnary(KNot, isNullValue(fieldValue, parameterType, span), TBool,
										span);
								b.pushStmt(b.emitIfId(nonNull, thenStart, thenCount, 0, 0, span));
							} else {
								b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeString",
									stringLiteral(fieldName, span), TVoid, span), span));
								emitEncodeNestedValueStatements(session, writerId, fieldValue, parameterType, span);
							}
						}
						var branchCount = b.stmtStack.length - branchMark,
							branchStart = b.commitStmts(branchMark),
							elseStart = b.commitStmtIds([fallbackStmt]),
							condition = b.emitBinary(KEqual, b.emitEnumIndexId(valueId, span),
								intLiteral(wireCase.index, span), TBool, span);
						fallbackStmt = b.emitIfId(condition, branchStart, branchCount, elseStart, 1, span);
					}
					b.pushStmt(fallbackStmt);
				} else {
					b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId,
						recordHeader(true, isPlainFormat() || cases[0].id == 0), intLiteral(1, span), TVoid, span),
						span));
					var fallbackStmt = b.emitThrowId(stringLiteral('Unknown MessagePack constructor for enum "$name"',
						span), span);
					for (caseIndex in 0...cases.length) {
						var wireCase = cases[cases.length - caseIndex - 1],
							payload = [for (field in wirePayload(session, type, name.name, wireCase.index))
								if (field.type != null) field],
							branchMark = b.markStmts();
						b.pushStmt(writeMemberKey(writerId, wireCase.id, wireCase.wireName, span));
						b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeArrayHeader",
							intLiteral(payload.length, span), TVoid, span), span));
						for (field in payload) {
							var parameterType:CompilerType = cast field.type,
								fieldValue = session.representation.boundaryCastId(b,
									b.emitEnumFieldId(valueId, wireCase.index, field.index, field.storage, span),
									parameterType);
							emitEncodeNestedValueStatements(session, writerId, fieldValue, parameterType, span);
						}
						var branchCount = b.stmtStack.length - branchMark,
							branchStart = b.commitStmts(branchMark),
							elseStart = b.commitStmtIds([fallbackStmt]),
							condition = b.emitBinary(KEqual, b.emitEnumIndexId(valueId, span),
								intLiteral(wireCase.index, span), TBool, span);
						fallbackStmt = b.emitIfId(condition, branchStart, branchCount, elseStart, 1, span);
					}
					b.pushStmt(fallbackStmt);
				}
			default:
				var methodName = primitiveMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack encoder for "$type"');
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, methodName, valueId, TVoid, span), span));
		}
	}

	function emitEncodeNestedValueStatements(session:TypingSession, writerId:TypedExprId, valueId:TypedExprId,
			type:CompilerType, span:SourceSpan):Void {
		b.pushStmt(b.emitExpressionStmtId(b.emitCall2(askCodec(session, valueEncodeName(type)), writerId, valueId,
			TVoid, span), span));
	}

	function valueDecoder(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, true);
		b.begin();
		var rootMark = b.markStmts(),
			readerType = classType(readerClassName()),
			reader = local(localNamed("reader"), readerType, request.span);
		switch type {
			case TAbstract(name, _, representation):
				if (isRawEnum(session, name.name)) {
					var rawName = localNamed("__wire_raw"),
						parsedName = localNamed("__wire_parsed"),
						nullableType = TNullable(type),
						decoded = decodeValueExpression(session, classes, enums, reader, representation, request.span),
						fromRaw = compiler.types.typing.enums.RawEnumGenerator.request(session, name.name, "fromRaw",
							request.span);
					b.pushStmt(b.emitVarId(rawName, decoded, request.span));
					b.pushStmt(b.emitVarId(parsedName,
						b.emitCall1(askCodec(session, fromRaw), local(rawName, representation, request.span),
						nullableType, request.span),
						request.span));
					b.pushStmt(b.emitIfSingle(isNullValue(local(parsedName, nullableType, request.span), nullableType,
						request.span),
						malformed('Unknown raw value for enum "${name.name}"', request.span), request.span));
					b.pushStmt(b.emitReturnId(b.emitCastId(local(parsedName, nullableType, request.span), type,
						request.span), request.span));
				} else {
					var decoded = decodeValueExpression(session, classes, enums, reader, representation, request.span),
						resultStmt = b.emitReturnId(session.representation.boundaryCastId(b, decoded, type),
							request.span);
					switch representation {
						case TArray(_), TMap(_, _), TAnonymous(_, _), TInstance(_, _, _) if (!isReadonlyView(type)):
							var thenStart = b.commitStmtIds([
								b.emitExpressionStmtId(readerCall0(reader, "readNil", TVoid, request.span),
									request.span),
								b.emitReturnId(nullValue(type, request.span), request.span)
							]);
							var elseStart = b.commitStmtIds([resultStmt]);
							b.pushStmt(b.emitIfId(readerCall0(reader, "isNil", TBool, request.span), thenStart, 2,
								elseStart, 1, request.span));
						default: b.pushStmt(resultStmt);
					}
				}
			case TNullable(element):
				var decoded = decodeValueExpression(session, classes, enums, reader, element, request.span),
					wrapped = b.emitNullableWrapId(decoded, type, request.span),
					thenStart = b.commitStmtIds([
						b.emitExpressionStmtId(readerCall0(reader, "readNil", TVoid, request.span), request.span),
						b.emitReturnId(nullValue(type, request.span), request.span)
					]),
					elseStart = b.commitStmtIds([b.emitReturnId(wrapped, request.span)]);
				b.pushStmt(b.emitIfId(readerCall0(reader, "isNil", TBool, request.span), thenStart, 2, elseStart, 1,
					request.span));
			case TInstance(NominalKind.Class, _, _), TAnonymous(_, _):
				var fields = recordFields(session, type, classes, request.span),
					name = switch type {
						case TInstance(_, value, _): value.name;
						case TAnonymous(value, _): value;
						default: "record";
					},
						named = isPlainFormat() || fields.length == 0 || fields[0].id == 0;
				emitReadRecordHeader(reader, named, request.span);
				for (index in 0...fields.length) {
					var field = fields[index].field,
						initializer = field.initializer;
					if (initializer != null)
						b.pushStmt(b.emitVarId(fieldLocal(index),
							TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b),
							request.span));
					else if (requiresWirePresence(field.type))
						b.pushStmt(b.emitVarId(fieldLocal(index),
							nullableValueField(session, field) ? nullValue(TNullable(field.type), request.span)
							: missingFieldSentinel(field.type, request.span), request.span));
					else
						b.pushStmt(b.emitVarId(fieldLocal(index), defaultValue(field.type, request.span),
							request.span));
					if (mustBePresent(field))
						b.pushStmt(b.emitVarId(fieldSeenLocal(index), b.emitBoolLiteral(false, TBool, request.span),
							request.span));
				}
				var whileMark = b.markStmts();
				emitDecodeMapBody(session, classes, enums, fields, reader, named, request.span);
				var whileCount = b.stmtStack.length - whileMark,
					whileStart = b.commitStmts(whileMark);
				b.pushStmt(b.emitWhileId(readerCall0(reader, "hasItem", TBool, request.span), whileStart, whileCount,
					request.span));
				for (index in 0...fields.length) {
					var field = fields[index].field;
					if (mustBePresent(field))
						b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, local(fieldSeenLocal(index), TBool, request.span),
							TBool, request.span),
							missingField(reader, name + "." + field.name, request.span), request.span));
				}
				var declaration = switch type {
					case TAnonymous(_, _): null;
					default: requiredClass(classes, name, request.span);
				};
				var initialized:Map<String, Bool> = [],
					fieldNames:Array<String> = [],
					valMark = b.markExprs();
				for (index in 0...fields.length) {
					var wireField = fields[index].field;
					if (initialized.exists(wireField.name))
						throw new InternalError('Wire decoder initializes "${name}.${wireField.name}" twice');
					initialized.set(wireField.name, true);
					var storedType = wireField.type;
					if (declaration != null) {
						var found = false;
						for (declaredField in declaration.fields)
							if (!declaredField.isStatic && declaredField.name == wireField.name) {
								storedType = declaredField.type;
								found = true;
								break;
							}
						if (!found)
							throw new InternalError('Wire decoder has no field "${name}.${wireField.name}"');
					}
					var decoded = nullableValueField(session, wireField)
						? b.emitCastId(local(fieldLocal(index), TNullable(wireField.type), request.span),
						wireField.type, request.span)
						: local(fieldLocal(index), wireField.type, request.span);
					fieldNames.push(wireField.name);
					b.pushExpr(declaration == null ? decoded : b.emitCastId(decoded, storedType, request.span));
				}
				if (declaration != null)
					for (field in declaration.fields)
						if (!field.isStatic && !initialized.exists(field.name))
							throw new InternalError('Wire decoder does not initialize "${name}.${field.name}"');
				var fieldValsStart = b.commitExprs(valMark);
				b.pushStmt(b.emitReturnId(b.emitObjectLiteralIds(name, fieldNames, fieldValsStart, false, type,
					request.span), request.span));
			case TArray(element):
				var resultName = localNamed("__wire_result"), resultType = TArray(element);
				// The header's count (MessagePack's; 0 where the format writes none) is not trusted as a length: each element is
				// pushed as it is decoded, so the array never holds one that was not.
				b.pushStmt(b.emitExpressionStmtId(readerCall0(reader, "readArrayHeader", TInt, request.span),
					request.span));
				b.pushStmt(b.emitVarId(resultName, b.emitNewArrayId(element, intLiteral(0, request.span), resultType,
					request.span), request.span));
				var whileMark = b.markStmts();
				emitDecodeArrayBody(session, classes, enums, resultName, resultType, element, reader, request.span);
				var whileCount = b.stmtStack.length - whileMark,
					whileStart = b.commitStmts(whileMark);
				b.pushStmt(b.emitWhileId(readerCall0(reader, "hasItem", TBool, request.span), whileStart, whileCount,
					request.span));
				b.pushStmt(b.emitReturnId(local(resultName, resultType, request.span), request.span));
			case TMap(keyType, valueType):
				var keyName = localNamed("__wire_key"),
					resultName = localNamed("__wire_result"),
					resultType = TMap(keyType, valueType);
				b.pushStmt(b.emitExpressionStmtId(readerCall0(reader, "readMapHeader", TInt, request.span),
					request.span));
				b.pushStmt(b.emitVarId(resultName, b.emitNewMapId(keyType, valueType, resultType, request.span),
					request.span));
				b.pushStmt(b.emitDeclare(keyName, keyType, request.span));
				var whileMark = b.markStmts();
				emitDecodeMapValueBody(session, classes, enums, resultName, resultType, keyType, valueType, reader,
					keyName, request.span);
				var whileCount = b.stmtStack.length - whileMark,
					whileStart = b.commitStmts(whileMark);
				b.pushStmt(b.emitWhileId(readerCall0(reader, "hasItem", TBool, request.span), whileStart, whileCount,
					request.span));
				b.pushStmt(b.emitReturnId(local(resultName, resultType, request.span), request.span));
			case TInstance(NominalKind.Enum, _, _) if (format == Json && isJsonValue(type)):
				b.pushStmt(b.emitReturnId(readerCall0(reader, "readJsonValue", type, request.span), request.span));
			case TInstance(NominalKind.Enum, name, _):
				var enumAst = session.enumDecls.get(name.name),
					style = enumAst == null ? null : enumStyle(enumAst),
					tagField = tagOf(style);
				if (style == Text)
					emitReadEnumName(name.name, type, reader, requiredEnum(enums, name.name, request.span),
						caseId -> b.emitReturnId(caseId, request.span), 'Unknown constructor for enum "$name"',
						request.span);
				else if (tagField != null && isPlainFormat())
					emitDecodeInternallyTaggedEnum(session, classes, enums, name.name, type, reader, tagField,
						request.span);
				else
					emitDecodeEnumValueStatements(session, classes, enums, name.name, type, reader, request.span);
			default:
				var methodName = primitiveReadMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack decoder for "$type"');
				b.pushStmt(b.emitReturnId(readerCall0(reader, methodName, type, request.span), request.span));
		}
		return generatedFunction(valueDecodeName(type), [{local: localNamed("reader"), type: readerType}], type,
			rootMark, request, "value-decode", type);
	}

	function emitDecodeInternallyTaggedEnum(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, name:String, type:CompilerType, readerId:TypedExprId, tagField:String,
			span:SourceSpan):Void {
		var declaration = requiredEnum(enums, name, span),
			cases = wireEnumCases(declaration, span),
			tagName = localNamed("__wire_tag"),
			tagExpr = local(tagName, TString, span);
		b.pushStmt(b.emitVarId(tagName, readerCall1(readerId, "peekTag", stringLiteral(tagField, span), TString, span),
			span));
		b.pushStmt(b.emitExpressionStmtId(readerCall0(readerId, "readObjectHeader", TInt, span), span));
		var fallbackStmt = malformed('Unknown constructor for enum "$name"', span);
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				payload = wirePayload(session, type, name, wireCase.index),
				branchMark = b.markStmts(),
				argIds:Array<TypedExprId> = [];
			for (field in payload) {
				if (field.type == null) {
					argIds.push(b.emitVoidLiteral(TVoid, span));
					continue;
				}
				var parameterType:CompilerType = cast field.type,
					parameterName = enumParameterLocal(wireCase.index, field.index),
					isValueMissing = requiresWirePresence(parameterType)
						&& session.relations.isValueClass(TypeRelations.abstractRepresentation(parameterType));
				if (requiresWirePresence(parameterType)) {
					b.pushStmt(b.emitVarId(parameterName,
						isValueMissing ? nullValue(TNullable(parameterType), span)
						: missingFieldSentinel(parameterType, span), span));
					b.pushStmt(b.emitVarId(enumParameterSeenLocal(wireCase.index, field.index),
						b.emitBoolLiteral(false, TBool, span), span));
				} else
					b.pushStmt(b.emitVarId(parameterName, defaultValue(parameterType, span), span));
				var parameterExpr = isValueMissing
					? b.emitCastId(local(parameterName, TNullable(parameterType), span), parameterType, span)
					: local(parameterName, parameterType, span);
				argIds.push(session.representation.boundaryCastId(b, parameterExpr, field.storage));
			}
			var whileMark = b.markStmts();
			b.pushStmt(b.emitVarId(localNamed("__wire_name"), readerCall0(readerId, "readString", TString, span),
				span));
			var fieldFallback = b.emitExpressionStmtId(readerCall0(readerId, "skip", TVoid, span), span);
			for (pIndex in 0...payload.length) {
				var field = payload[payload.length - pIndex - 1];
				if (field.type == null)
					continue;
				var parameterType:CompilerType = cast field.type,
					parameterName = enumParameterLocal(wireCase.index, field.index),
					fieldName:String = field.name == null ? "" : field.name,
					isValueMissing = requiresWirePresence(parameterType)
						&& session.relations.isValueClass(TypeRelations.abstractRepresentation(parameterType)),
					thenMark = b.markStmts();
				if (isValueMissing) {
					var nullable = TNullable(parameterType),
						decoded = decodeValueExpression(session, classes, enums, readerId, parameterType, span);
					b.pushStmt(b.emitAssignId(parameterName, b.emitNullableWrapId(decoded, nullable, span), span));
				} else
					emitDecodeValueAssignment(session, classes, enums,
						valId -> b.emitAssignId(parameterName, valId, span), parameterType, readerId, span);
				if (requiresWirePresence(parameterType))
					b.pushStmt(b.emitAssignId(enumParameterSeenLocal(wireCase.index, field.index),
						b.emitBoolLiteral(true, TBool, span), span));
				var thenCount = b.stmtStack.length - thenMark,
					thenStart = b.commitStmts(thenMark),
					elseStart = b.commitStmtIds([fieldFallback]),
					fieldCond = b.emitBinary(KEqual, local(localNamed("__wire_name"), TString, span),
						stringLiteral(fieldName, span), TBool, span);
				fieldFallback = b.emitIfId(fieldCond, thenStart, thenCount, elseStart, 1, span);
			}
			var skipTagStart = b.commitStmtIds([b.emitExpressionStmtId(readerCall0(readerId, "skip", TVoid, span),
				span)]),
				elseFieldStart = b.commitStmtIds([fieldFallback]),
				isTagCond = b.emitBinary(KEqual, local(localNamed("__wire_name"), TString, span),
					stringLiteral(tagField, span), TBool, span);
			b.pushStmt(b.emitIfId(isTagCond, skipTagStart, 1, elseFieldStart, 1, span));
			var whileCount = b.stmtStack.length - whileMark,
				whileStart = b.commitStmts(whileMark);
			b.pushStmt(b.emitWhileId(readerCall0(readerId, "hasItem", TBool, span), whileStart, whileCount, span));
			for (field in payload) {
				if (field.type == null)
					continue;
				var parameterType:CompilerType = cast field.type;
				if (requiresWirePresence(parameterType))
					b.pushStmt(b.emitIfSingle(b.emitUnary(KNot,
						local(enumParameterSeenLocal(wireCase.index, field.index), TBool, span), TBool, span),
						malformed('Missing required field "${field.name}" for enum "$name.${wireCase.caseDecl.name}"',
						span),
						span));
			}
			var argStart = b.commitExprIds(argIds);
			b.pushStmt(b.emitReturnId(b.emitEnumConstructIds(name, wireCase.index, argStart, argIds.length, type,
				span), span));
			var branchCount = b.stmtStack.length - branchMark,
				branchStart = b.commitStmts(branchMark),
				elseStart = b.commitStmtIds([fallbackStmt]),
				condition = b.emitBinary(KEqual, tagExpr, stringLiteral(wireCase.wireName, span), TBool, span);
			fallbackStmt = b.emitIfId(condition, branchStart, branchCount, elseStart, 1, span);
		}
		b.pushStmt(fallbackStmt);
	}

	function emitDecodeEnumValueStatements(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, name:String, type:CompilerType, readerId:TypedExprId,
			span:SourceSpan):Void {
		var declaration = requiredEnum(enums, name, span),
			cases = wireEnumCases(declaration, span),
			named = isPlainFormat() || cases[0].id == 0,
			hasItem = readerCall0(readerId, "hasItem", TBool, span),
			invalidShapeStmt = malformed('Invalid MessagePack shape for enum "$name"', span);
		emitReadRecordHeader(readerId, named, span);
		b.pushStmt(b.emitIfSingle(b.emitUnary(KNot, hasItem, TBool, span), invalidShapeStmt, span));
		emitReadMemberKey(readerId, named, span, format == JsonWire);
		b.pushStmt(b.emitExpressionStmtId(readerCall0(readerId, "readArrayHeader", TInt, span), span));
		var fallbackStmt = malformed('Unknown MessagePack constructor for enum "$name"', span);
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				payload = wirePayload(session, type, name, wireCase.index),
				branchMark = b.markStmts(),
				argIds:Array<TypedExprId> = [];
			for (field in payload) {
				if (field.type == null) {
					argIds.push(b.emitVoidLiteral(TVoid, span));
					continue;
				}
				var parameterType:CompilerType = cast field.type,
					parameterName = enumParameterLocal(wireCase.index, field.index),
					parameter = local(parameterName, parameterType, span);
				argIds.push(session.representation.boundaryCastId(b, parameter, field.storage));
				b.pushStmt(b.emitDeclare(parameterName, parameterType, span));
				emitDecodeValueAssignment(session, classes, enums,
					valId -> b.emitAssignId(parameterName, valId, span), parameterType, readerId, span);
			}
			// A payload with fewer fields fails its reads; one with more, or a second entry, fails here.
			b.pushStmt(b.emitIfSingle(hasItem,
				malformed('Invalid MessagePack payload for enum "$name.${wireCase.caseDecl.name}"', span), span));
			b.pushStmt(b.emitIfSingle(hasItem, invalidShapeStmt, span));
			var argStart = b.commitExprIds(argIds);
			b.pushStmt(b.emitReturnId(b.emitEnumConstructIds(name, wireCase.index, argStart, argIds.length, type,
				span), span));
			var branchCount = b.stmtStack.length - branchMark,
				branchStart = b.commitStmts(branchMark),
				elseStart = b.commitStmtIds([fallbackStmt]),
				condition = matchesMemberKey(named ? 0 : wireCase.id, wireCase.wireName, span);
			fallbackStmt = b.emitIfId(condition, branchStart, branchCount, elseStart, 1, span);
		}
		b.pushStmt(fallbackStmt);
	}

	function encoder(session:TypingSession, type:CompilerType, request:WireCodecRequest):TypedFunction {
		b.begin();
		var rootMark = b.markStmts(),
			writerType = classType(writerClassName()),
			writerName = localNamed("__wire_writer"),
			value = local(localNamed("value"), type, request.span),
			writer = local(writerName, writerType, request.span),
			ctorArgsStart = b.commitExprIds([limit(DEFAULT_MAX_BYTES, request.span)]);
		b.pushStmt(b.emitVarId(writerName, b.emitNewIds(writerClassName(), true, ctorArgsStart, 1, writerType,
			request.span), request.span));
		b.pushStmt(b.emitExpressionStmtId(b.emitCall2(askCodec(session, valueEncodeName(type)), writer, value, TVoid,
			request.span), request.span));
		b.pushStmt(b.emitReturnId(writerCall0(writer, isTextFormat() ? "getString" : "getBytes",
			isTextFormat() ? TString : TBytes, request.span), request.span));
		return generatedFunction(rootEncodeName(type), [{local: localNamed("value"), type: type}],
			isTextFormat() ? TString : TBytes, rootMark, request, "encode", type);
	}

	/** A reader's or writer's limit argument: they declare them `?maxDepth:Int = 64`, which is `Null<Int>`. */
	function limit(value:Int, span:SourceSpan):TypedExprId
		return b.emitNullableWrapId(intLiteral(value, span), TNullable(TInt), span);

	function decoder(session:TypingSession, type:CompilerType, request:WireCodecRequest):TypedFunction {
		b.begin();
		var rootMark = b.markStmts(),
			readerType = classType(readerClassName()),
			readerName = localNamed("__wire_reader"),
			resultName = localNamed("__wire_result"),
			bytes = local(localNamed("bytes"), isTextFormat() ? TString : TBytes, request.span),
			reader = local(readerName, readerType, request.span),
			ctorArgsStart = b.commitExprIds([
				bytes, limit(DEFAULT_MAX_CONTAINER, request.span), limit(DEFAULT_MAX_DEPTH, request.span),
				limit(DEFAULT_MAX_BYTES, request.span)
			]);
		b.pushStmt(b.emitVarId(readerName, b.emitNewIds(readerClassName(), true, ctorArgsStart, 4, readerType,
			request.span), request.span));
		b.pushStmt(b.emitVarId(resultName, b.emitCall1(askCodec(session, valueDecodeName(type)), reader, type,
			request.span), request.span));
		// A trailing value fails the decode (`WireFailure`).
		b.pushStmt(b.emitExpressionStmtId(readerCall0(reader, "requireEnd", TVoid, request.span), request.span));
		b.pushStmt(b.emitReturnId(local(resultName, type, request.span), request.span));
		return generatedFunction(rootDecodeName(type),
			[{local: localNamed("bytes"), type: isTextFormat() ? TString : TBytes}], type, rootMark, request, "decode",
			type);
	}

	function emitDecodeMapBody(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			fields:Array<WireField>, readerId:TypedExprId, named:Bool, span:SourceSpan):Void {
		emitReadMemberKey(readerId, named, span, format == JsonWire);
		var fallbackStmt = b.emitExpressionStmtId(readerCall0(readerId, "skip", TVoid, span), span);
		for (index in 0...fields.length) {
			var wireField = fields[fields.length - index - 1],
				field = wireField.field,
				fieldIndex = fields.length - index - 1,
				condition = matchesMemberKey(named ? 0 : wireField.id, wireField.wireName, span),
				thenMark = b.markStmts();
			emitDecodeFieldAssignment(session, classes, enums, field, fieldIndex, readerId, span);
			if (mustBePresent(field))
				b.pushStmt(b.emitAssignId(fieldSeenLocal(fieldIndex), b.emitBoolLiteral(true, TBool, span), span));
			var thenCount = b.stmtStack.length - thenMark,
				thenStart = b.commitStmts(thenMark),
				elseStart = b.commitStmtIds([fallbackStmt]);
			fallbackStmt = b.emitIfId(condition, thenStart, thenCount, elseStart, 1, span);
		}
		b.pushStmt(fallbackStmt);
	}

	function emitDecodeArrayBody(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			resultName:TypedLocal, resultType:CompilerType, element:CompilerType, readerId:TypedExprId,
			span:SourceSpan):Void {
		var itemName = localNamed("__wire_item"),
			item = local(itemName, element, span);
		b.pushStmt(b.emitDeclare(itemName, element, span));
		emitDecodeValueAssignment(session, classes, enums, valId -> b.emitAssignId(itemName, valId, span), element,
			readerId, span);
		b.pushStmt(b.emitExpressionStmtId(b.emitBinary(KArrayPush, local(resultName, resultType, span), item, TInt,
			span), span));
	}

	function emitDecodeMapValueBody(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, resultName:TypedLocal, resultType:CompilerType, keyType:CompilerType,
			valueType:CompilerType, readerId:TypedExprId, keyName:TypedLocal, span:SourceSpan):Void {
		var key = local(keyName, keyType, span),
			map = local(resultName, resultType, span);
		emitMapKeyDecodeStatements(session, classes, enums, readerId, keyName, keyType, span);
		emitDecodeValueAssignment(session, classes, enums, valId -> b.emitMapAssignId(map, key, valId, span),
			valueType, readerId, span);
	}

	function emitDecodeFieldAssignment(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, field:TypedField, fieldIndex:Int, readerId:TypedExprId,
			span:SourceSpan):Void {
		if (nullableValueField(session, field)) {
			var nullable = TNullable(field.type),
				decoded = decodeValueExpression(session, classes, enums, readerId, field.type, span);
			b.pushStmt(b.emitAssignId(fieldLocal(fieldIndex), b.emitNullableWrapId(decoded, nullable, span), span));
			return;
		}
		emitDecodeValueAssignment(session, classes, enums,
			valId -> b.emitAssignId(fieldLocal(fieldIndex), valId, span), field.type, readerId, span);
	}

	/**
	 * Whether decoding a record fails when `field` is absent. A declared initializer is the field's value then, in every
	 * format. JsonWire requires every other field that cannot hold null (`@:optional` ones can, see `serializableFields`);
	 * the other formats give scalars, strings and containers their empty value instead.
	 */
	function mustBePresent(field:TypedField):Bool
		return field.initializer == null
			&& (requiresWirePresence(field.type) || (format == JsonWire && !isNullableType(field.type)));

	/** Fails the decode of a record that lacks `name`; a JsonWire reader adds where in the input the record is. */
	function missingField(readerId:TypedExprId, name:String, span:SourceSpan):TypedStmtId
		return format == JsonWire
			? b.emitExpressionStmtId(readerCall1(readerId, "failMissingField", stringLiteral(name, span), TVoid, span),
			span)
			: malformed('Missing required MessagePack field "$name"', span);

	function nullableValueField(session:TypingSession, field:TypedField):Bool
		return field.initializer == null && requiresWirePresence(field.type)
			&& session.relations.isValueClass(TypeRelations.abstractRepresentation(field.type));

	function emitDecodeValueAssignment(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, assign:(TypedExprId) -> TypedStmtId, type:CompilerType, readerId:TypedExprId,
			span:SourceSpan):Void {
		switch type {
			case TNullable(element):
				var decoded = decodeValueExpression(session, classes, enums, readerId, element, span),
					wrapped = b.emitNullableWrapId(decoded, type, span),
					thenStart = b.commitStmtIds([
						b.emitExpressionStmtId(readerCall0(readerId, "readNil", TVoid, span), span),
						assign(nullValue(type, span))
					]),
					elseStart = b.commitStmtIds([assign(wrapped)]);
				b.pushStmt(b.emitIfId(readerCall0(readerId, "isNil", TBool, span), thenStart, 2, elseStart, 1, span));
			default:
				b.pushStmt(assign(decodeValueExpression(session, classes, enums, readerId, type, span)));
		}
	}

	static function needsValueDecoder(type:CompilerType):Bool
		return switch type {
			case TNullable(_), TArray(_), TMap(_, _), TAnonymous(_, _), TAbstract(_, _, _),
				TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Enum, _, _): true;
			default: false;
		};

	function enqueueDecodeValue(type:CompilerType):Void
		if (needsValueDecoder(type))
			decodeNeeded.set(typeKey(type), type);

	function enqueueDecodeAssignment(type:CompilerType):Void
		switch type {
			case TNullable(element):
				enqueueDecodeValue(element);
			default:
				enqueueDecodeValue(type);
		}

	/**
	 * Enqueues child value-decoders that `valueDecoder(type)` calls when `addIfAbsent` kept or already cached `type`'s decoder
	 * without re-running `valueDecoder`, so missing/invalidated nested decoders (e.g. `Array<{...}>`) are still generated.
	 */
	function enqueueDecodeChildren(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, span:SourceSpan):Void {
		switch type {
			case TAbstract(name, _, representation):
				if (isRawEnum(session, name.name))
					compiler.types.typing.enums.RawEnumGenerator.request(session, name.name, "fromRaw", span);
				enqueueDecodeValue(representation);
			case TNullable(element):
				enqueueDecodeValue(element);
			case TAnonymous(_, fields):
				for (field in fields)
					enqueueDecodeAssignment(field.type);
			case TInstance(NominalKind.Class, name, _):
				for (wireField in serializableFields(session, requiredClass(classes, name.name, span)))
					enqueueDecodeAssignment(wireField.field.type);
			case TArray(element):
				enqueueDecodeAssignment(element);
			case TMap(keyType, valueType):
				switch keyType {
					case TAbstract(_, _, _):
						enqueueDecodeValue(keyType);
					default:
				}
				enqueueDecodeAssignment(valueType);
			case TInstance(NominalKind.Enum, _, _) if (format == Json && isJsonValue(type)):
			case TInstance(NominalKind.Enum, name, _):
				var enumAst = session.enumDecls.get(name.name),
					style = enumAst == null ? null : enumStyle(enumAst);
				if (style != Text) {
					var declaration = requiredEnum(enums, name.name, span),
						cases = wireEnumCases(declaration, span);
					for (wireCase in cases)
						for (field in wirePayload(session, type, name.name, wireCase.index))
							if (field.type != null)
								enqueueDecodeAssignment(cast field.type);
				}
			default:
		}
	}

	function decodeValueExpression(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			readerId:TypedExprId, type:CompilerType, span:SourceSpan):TypedExprId {
		return switch type {
			case TNullable(_), TArray(_), TMap(_, _), TAnonymous(_, _), TAbstract(_, _, _),
				TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Enum, _, _):
				decodeNeeded.set(typeKey(type), type);
				b.emitCall1(askCodec(session, valueDecodeName(type)), readerId, type, span);
			default:
				var methodName = primitiveReadMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack decoder for "$type"');
				readerCall0(readerId, methodName, type, span);
		};
	}

	function defaultValue(type:CompilerType, span:SourceSpan):TypedExprId
		return switch type {
			case TInt: intLiteral(0, span);
			case TInt64: b.emitIntLiteral(0, TInt64, span);
			case TFloat: b.emitFloatLiteral(0.0, TFloat, span);
			case TBool: b.emitBoolLiteral(false, TBool, span);
			case TString: stringLiteral("", span);
			case TBytes: b.emitCall1(StdlibNames.BYTES_ALLOC, intLiteral(0, span), TBytes, span);
			case TNullable(_): nullValue(type, span);
			case TArray(element): b.emitNewArrayId(element, intLiteral(0, span), type, span);
			case TMap(key, value): b.emitNewMapId(key, value, type, span);
			case TAbstract(_, _, representation) if (isReadonlyView(type)):
				b.emitCastId(defaultValue(representation, span), type, span);
			default: throw new InternalError('No MessagePack default for "$type"');
		};

	function missingFieldSentinel(type:CompilerType, span:SourceSpan):TypedExprId {
		var rep = TypeRelations.abstractRepresentation(type);
		return switch rep {
			case TInt, TInt64, TFloat, TBool:
				b.emitCastId(defaultValue(rep, span), type, span);
			default:
				b.emitCastId(nullValue(TNullable(type), span), type, span);
		};
	}

	function requiresWirePresence(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Enum, _, _), TAnonymous(_, _): true;
			case TAbstract(_, _, _): !isReadonlyView(type);
			default: false;
		};

	function isWireDefaultExpression(session:TypingSession, body:TypedBody):Bool {
		var root = TypedBody.initializerExpr(body);
		return format == Json && isConstantExprId(body, root) || isWireDefaultExprId(session, body, root);
	}

	/** Whether the typed default `id` is a scalar of literals and operators, as `isConstantScalarDefault` accepts. */
	static function isConstantExprId(body:TypedBody, id:TypedExprId):Bool
		return switch body.exprKindAt(id) {
			case KIntLiteral | KFloatLiteral | KStringLiteral | KBoolLiteral: true;
			case KNegate | KNot | KIntToFloat | KNullableWrap: isConstantExprId(body, body.exprArg0At(id));
			case KAdd | KSub | KMul | KDiv | KAnd | KOr:
				isConstantExprId(body, body.exprArg0At(id)) && isConstantExprId(body, body.exprArg1At(id));
			default: false;
		};

	function isWireDefaultExprId(session:TypingSession, body:TypedBody, id:TypedExprId):Bool
		return switch body.exprKindAt(id) {
			case KIntLiteral | KInt64Literal | KFloatLiteral | KStringLiteral | KBoolLiteral | KNullLiteral
				| KEnumLiteral: true;
			case KNullableWrap | KCast | KAbiCast | KParameterConversion | KIntToFloat | KIntToInt64 | KFloatToInt
				| KNegate:
				isWireDefaultExprId(session, body, body.exprArg0At(id));
			case KCall:
				// Accept zero-cost inline scalar-abstract constructors/factories (e.g. `Metres.of(1.5)`, `Metres.zero()`, `new Metres(0.0)`).
				var rawType = body.types[body.exprTypeAt(id)],
					exprType = switch rawType {
						case TNullable(inner): inner;
						default: rawType;
					};
				switch exprType {
					case TAbstract(name, _,
						_) if (isWireScalarRepresentation(TypeRelations.abstractRepresentation(exprType))):
						var callee = body.strings[body.exprArg0At(id)],
							argsStart = body.exprArg1At(id),
							argsCount = body.exprAuxAt(id),
							signature = session.signatureOf(callee);
						var ok = callee.startsWith(name.name + ".") && signature != null
							&& signature.isInline == true;
						if (ok)
							for (i in 0...argsCount)
								if (!isWireDefaultExprId(session, body, body.poolAt(argsStart + i))) {
									ok = false;
									break;
								}
						ok;
					default: false;
				}
			case KEnumConstruct:
				var meta = body.exprAuxAt(id), ok = true;
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						if (!isWireDefaultExprId(session, body, body.poolAt(start + i))) {
							ok = false;
							break;
						}
				}
				ok;
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id), ok = true;
				for (i in 0...count)
					if (!isWireDefaultExprId(session, body, body.poolAt(start + i))) {
						ok = false;
						break;
					}
				ok;
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id), ok = true;
				for (i in 0...count)
					if (!isWireDefaultExprId(session, body, body.poolAt(start + i * 2))
						|| !isWireDefaultExprId(session, body, body.poolAt(start + i * 2 + 1))) {
						ok = false;
						break;
					}
				ok;
			default: false;
		};

	function isNullValue(valueId:TypedExprId, type:CompilerType, span:SourceSpan):TypedExprId
		return b.emitBinary(KEqual, valueId, nullValue(type, span), TBool, span);

	function nullValue(type:CompilerType, span:SourceSpan):TypedExprId
		return b.emitNullableWrapId(b.emitNullLiteral(TNull, span), type, span);

	/**
	 * The payload of case `constructor` of the enum `type` (named `name`), for its type arguments: each field's type, an
	 * optional one nullable, and its storage type, which a read from or a construction of the case casts across.
	 */
	function wirePayload(session:TypingSession, type:CompilerType, name:String,
			constructor:Int):Array<WirePayloadField> {
		var declaration = session.enumDecls.get(name);
		if (declaration == null || constructor < 0 || constructor >= declaration.cases.length)
			throw new InternalError('No MessagePack enum constructor $constructor of "$name"');
		var parameters = declaration.cases[constructor].params;
		return [for (index in 0...parameters.length) {
			var parameter = parameters[index],
				semantic = session.representation.enumParameterType(declaration.typeParameters, parameter, type),
				storage = session.representation.enumStorageType(declaration.typeParameters, parameter, type);
			var wire:Null<CompilerType> = VoidArguments.isVoid(semantic) ? null : parameter.optional ? switch semantic {
				case TNullable(_): semantic;
				default: TNullable(semantic);
			} : semantic;
			{
				index: index,
				name: parameter.name,
				type: wire,
				storage: storage,
				span: parameter.span
			};
		}];
	}

	function primitiveMethod(type:CompilerType):Null<String>
		return switch type {
			case TInt: "writeInt";
			case TInt64: "writeInt64";
			case TFloat: "writeFloat";
			case TBool: "writeBool";
			case TString: "writeString";
			case TBytes: "writeBinary";
			default: null;
		};

	function primitiveReadMethod(type:CompilerType):Null<String>
		return switch type {
			case TInt: "readInt";
			case TInt64: "readInt64";
			case TFloat: "readFloat";
			case TBool: "readBool";
			case TString: "readString";
			case TBytes: "readBinary";
			default: null;
		};

	function emitMapKeyEncodeStatements(session:TypingSession, writerId:TypedExprId, keyId:TypedExprId,
			type:CompilerType, enums:Map<String, TypedEnum>, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				var castKey = session.representation.boundaryCastId(b, keyId, representation);
				emitMapKeyEncodeStatements(session, writerId, castKey, representation, enums, span);
			case TInstance(NominalKind.Enum, name, _):
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span),
					named = isPlainFormat() || cases[0].id == 0;
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, named ? "writeString" : "writeInt",
					enumKeyExpression(keyId, cases, span), TVoid, span), span));
			case TInt if (format == Json):
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, "writeIntKey", keyId, TVoid, span), span));
			default:
				b.pushStmt(b.emitExpressionStmtId(writerCall1(writerId, mapKeyMethod(type, true), keyId, TVoid, span),
					span));
		}
	}

	function emitMapKeyDecodeStatements(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, readerId:TypedExprId, keyName:TypedLocal, type:CompilerType,
			span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, _):
				b.pushStmt(b.emitAssignId(keyName,
					decodeValueExpression(session, classes, enums, readerId, type, span), span));
			case TInstance(NominalKind.Enum, name, _):
				emitReadEnumName(name.name, type, readerId, requiredEnum(enums, name.name, span),
					caseId -> b.emitAssignId(keyName, caseId, span),
					'Unknown MessagePack constructor for map key enum "$name"', span);
			default:
				b.pushStmt(b.emitAssignId(keyName, readerCall0(readerId, mapKeyMethod(type, false), type, span), span));
		}
	}

	/** Reads the name or ID of a constructor of the nullary enum `name` and gives `use` its value; fails with `unknown` for no such one. */
	function emitReadEnumName(name:String, type:CompilerType, readerId:TypedExprId, declaration:TypedEnum,
			use:(TypedExprId) -> TypedStmtId, unknown:String, span:SourceSpan):Void {
		var cases = wireEnumCases(declaration, span), named = isPlainFormat() || cases[0].id == 0;
		emitReadMemberKey(readerId, named, span, false);
		var fallbackStmt = malformed(unknown, span);
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				condition = matchesMemberKey(named ? 0 : wireCase.id, wireCase.wireName, span),
				branchStart = b.commitStmtIds([
					use(b.emitEnumConstructIds(name, wireCase.index, 0, 0, type, span))
				]),
				elseStart = b.commitStmtIds([fallbackStmt]);
			fallbackStmt = b.emitIfId(condition, branchStart, 1, elseStart, 1, span);
		}
		b.pushStmt(fallbackStmt);
	}

	function recordHeader(writing:Bool, named:Bool):String {
		if (isPlainFormat() || (format == JsonWire && named))
			return writing ? "writeObjectHeader" : "readObjectHeader";
		return writing ? "writeMapHeader" : "readMapHeader";
	}

	function emitReadRecordHeader(readerId:TypedExprId, named:Bool, span:SourceSpan):Void {
		var header = readerCall0(readerId, recordHeader(false, named), TInt, span);
		if (format != JsonWire || named) {
			b.pushStmt(b.emitExpressionStmtId(header, span));
			return;
		}
		// In JSON the enclosing shape distinguishes a name from a numbered string key.
		var isObject = local(localNamed("__wire_object"), TBool, span);
		b.pushStmt(b.emitVarId(localNamed("__wire_object"), readerCall0(readerId, "isObject", TBool, span), span));
		b.pushStmt(b.emitExpressionStmtId(b.emitConditional(isObject,
			readerCall0(readerId, "readObjectHeader", TInt, span), header, TInt, span), span));
	}

	function keyLiteral(id:Int, name:String, span:SourceSpan):TypedExprId
		return id == 0 ? stringLiteral(name, span) : intLiteral(id, span);

	function writeMemberKey(writerId:TypedExprId, id:Int, name:String, span:SourceSpan):TypedStmtId {
		if (isPlainFormat())
			return b.emitExpressionStmtId(writerCall1(writerId, "writeString", stringLiteral(name, span), TVoid, span),
				span);
		var key = keyLiteral(id, name, span);
		return b.emitExpressionStmtId(id == 0 ? writerCall1(writerId, "writeString", key, TVoid, span)
			: format == JsonWire ? writerCall2(writerId, "writeFieldKey", key, stringLiteral(name, span), TVoid, span)
			: writerCall1(writerId, "writeInt", key, TVoid, span), span);
	}

	function emitReadMemberKey(readerId:TypedExprId, named:Bool, span:SourceSpan, jsonRecord:Bool):Void {
		var readName = readerCall0(readerId, "readString", TString, span);
		if (named) {
			b.pushStmt(b.emitVarId(localNamed("__wire_name"), readName, span));
			return;
		}
		var isName = local(localNamed("__wire_is_name"), TBool, span),
			keyKind = jsonRecord ? local(localNamed("__wire_object"), TBool, span)
				: readerCall0(readerId, "isString", TBool, span);
		b.pushStmt(b.emitVarId(localNamed("__wire_is_name"), keyKind, span));
		b.pushStmt(b.emitVarId(localNamed("__wire_name"),
			b.emitConditional(isName, readName, stringLiteral("", span), TString, span), span));
		b.pushStmt(b.emitVarId(localNamed("__wire_id"),
			b.emitConditional(isName, intLiteral(0, span), readerCall0(readerId, "readInt", TInt, span), TInt, span),
			span));
	}

	function matchesMemberKey(id:Int, name:String, span:SourceSpan):TypedExprId {
		var byName = b.emitBinary(KEqual, local(localNamed("__wire_name"), TString, span), stringLiteral(name, span),
			TBool, span);
		if (id == 0)
			return byName;
		var byId = b.emitBinary(KEqual, local(localNamed("__wire_id"), TInt, span), intLiteral(id, span), TBool, span);
		return b.emitBinary(KOr, byId, byName, TBool, span);
	}

	function mapKeyMethod(type:CompilerType, writing:Bool):String {
		var methodName = writing ? primitiveMethod(type) : primitiveReadMethod(type);
		if (methodName == null)
			throw new InternalError('No MessagePack map key method for "$type"');
		return methodName;
	}

	static function typeKey(type:CompilerType):String
		return switch type {
			case TAbstract(name, arguments, _):
				"abstract_" + nominalKey(name.name) + (arguments.length == 0
					? "" : "_" + [for (argument in arguments) typeSegment(typeKey(argument))].join("_"));
			case TAnonymous(name, _) if (compiler.types.Monomorphs.isOpenStructureName(name)):
				throw new InternalError('An open literal structure ($name) keyed a wire codec before its unit closed it');
			case TAnonymous(name, _): "anonymous_" + nominalKey(name);
			case TInt: "int";
			case TInt64: "int64";
			case TFloat: "float";
			case TBool: "bool";
			case TString: "string";
			case TBytes: "bytes";
			case TNullable(element): "nullable_" + typeSegment(typeKey(element));
			case TArray(element): "array_" + typeSegment(typeKey(element));
			case TMap(key, value):
				(switch key {
					case TString: "map_string_";
					case TInt: "map_int_";
					case TInstance(NominalKind.Enum, _, _): "map_enum_" + typeSegment(typeKey(key));
					case TAbstract(_, _, _): "map_abstract_" + typeSegment(typeKey(key));
					default: throw new InternalError('No MessagePack map key for "$key"');
				}) + typeSegment(typeKey(value));
			case TInstance(NominalKind.Class, name, _): "class_" + nominalKey(name.name);
			case TInstance(NominalKind.Enum, name, arguments):
				"enum_" + nominalKey(name.name) + (arguments.length == 0
					? "" : "_" + [for (argument in arguments) typeSegment(VoidArguments.isVoid(argument) ? "void"
					: typeKey(argument))].join("_"));
			default: throw new InternalError('No MessagePack codec key for "$type"');
		};

	static function typeSegment(key:String):String
		return key.byteLength() + ":" + key;

	static function nominalKey(name:String):String
		return name.replace("_", "_u").replace(".", "_d");

	/** How `@:wire(...)` on the enum `declaration` has it written, or null for an object that names the constructor. */
	static function enumStyle(declaration:AstEnum):Null<WireEnumStyle> {
		var style = validateWireMarker(declaration.metadata, true);
		if (style == Text)
			for (constructor in declaration.cases) {
				if (constructor.params.length != 0)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:wire(string) on enum "${declaration.name}" requires all constructors to have no parameters',
						constructor.span);
				if (constructor.metadata.any(metadata -> metadata.name == "id"))
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:wire(string) on enum "${declaration.name}" writes names, so its constructors cannot have @:id',
						constructor.span);
			}
		return style;
	}

	/** The tag field of an enum written as `style`; null for one without. */
	static function tagOf(style:Null<WireEnumStyle>):Null<String>
		return switch style {
			case Tagged(field): field;
			default: null;
		};

	/** Checks the `@:wire` annotations of a type; an enum (`isEnum`) may say how it is written. */
	static function validateWireMarker(annotations:Array<AstMetadata>, isEnum:Bool = false):Null<WireEnumStyle> {
		var style:Null<WireEnumStyle> = null;
		for (metadata in annotations)
			if (metadata.name == "wire") {
				if (metadata.arguments.length == 0)
					continue;
				if (!isEnum)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:wire does not accept arguments',
						metadata.span);
				if (metadata.arguments.length != 1)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:wire on an enum accepts only one of tag = "field" and string', metadata.span);
				var parsed:Null<WireEnumStyle> = switch metadata.arguments[0] {
					case AssignmentValue(Assignment("tag", StringLiteral(value, _), _), _),
						NamedArgument("tag", StringLiteral(value, _), _) if (!value.isEmpty()): Tagged(value);
					case Variable("string", _): Text;
					default: null;
				};
				if (parsed == null)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:wire on an enum accepts only tag = "nonEmptyFieldName" or string', metadata.span);
				if (style != null)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, switch [style, parsed] {
						case [Text, Text]: '@:wire(string) cannot be declared more than once';
						case [Tagged(_), Tagged(_)]: '@:wire(tag = ...) cannot be declared more than once';
						default: '@:wire(string) cannot be combined with @:wire(tag = ...)';
					}, metadata.span);
				style = parsed;
			}
		return style;
	}

	static function isNullaryWireEnum(session:TypingSession, name:String):Bool {
		var declaration = session.enumDecls.header(name), reads = session.declarations.reads;
		if (reads != null)
			reads.read(WireShape, name);
		if (declaration == null)
			return false;
		for (constructor in declaration.cases)
			if (constructor.params.length != 0)
				return false;
		return true;
	}

	function requiredClass(classes:Map<String, TypedClass>, name:String, span:SourceSpan):TypedClass {
		var declaration = classes.get(name);
		if (declaration == null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'MessagePack record "$name" is not available in the typed program', span);
		return cast declaration;
	}

	function requiredEnum(enums:Map<String, TypedEnum>, name:String, span:SourceSpan):TypedEnum {
		var declaration = enums.get(name);
		if (declaration == null)
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'MessagePack enum "$name" is not available in the typed program', span);
		return cast declaration;
	}

	function hasDirectStorage(field:TypedField):Bool
		return isDirect(field.readAccess, field.writeAccess);

	static function isDirect(read:Null<AstFieldAccess>, write:Null<AstFieldAccess>):Bool
		return switch [read, write] {
			case [GetAccess, _], [_, SetAccess], [NeverAccess, _], [_, NeverAccess]: false;
			default: true;
		};

	/** Fails the decode with `WireFailure(Malformed(reason))`, which the decode's `Result` returns as its `Err`. */
	function malformed(reason:String, span:SourceSpan):TypedStmtId
		return b.emitThrowId(b.emitCall1(StdlibNames.WIRE_FAILURE_MALFORMED, stringLiteral(reason, span),
			classType(StdlibNames.WIRE_FAILURE), span), span);

	function classType(name:String):CompilerType
		return TInstance(NominalKind.Class, DeclarationId.of(name), []);

	inline function local(name:TypedLocal, type:CompilerType, span:SourceSpan):TypedExprId
		return b.emitLocal(name, type, span);

	inline function intLiteral(value:Int, span:SourceSpan):TypedExprId
		return b.emitIntLiteral(value, TInt, span);

	inline function stringLiteral(value:String, span:SourceSpan):TypedExprId
		return b.emitStringLiteral(value, TString, span);

	inline function writerCall0(writerId:TypedExprId, name:String, result:CompilerType, span:SourceSpan):TypedExprId
		return b.emitMethodCallIds(writerId, writerClassName() + "." + name, 0, 0, result, span);

	inline function writerCall1(writerId:TypedExprId, name:String, arg0:TypedExprId, result:CompilerType,
			span:SourceSpan):TypedExprId
		return b.emitMethodCall1(writerId, writerClassName() + "." + name, arg0, result, span);

	inline function writerCall2(writerId:TypedExprId, name:String, arg0:TypedExprId, arg1:TypedExprId,
			result:CompilerType, span:SourceSpan):TypedExprId
		return b.emitMethodCall2(writerId, writerClassName() + "." + name, arg0, arg1, result, span);

	inline function readerCall0(readerId:TypedExprId, name:String, result:CompilerType, span:SourceSpan):TypedExprId
		return b.emitMethodCallIds(readerId, readerClassName() + "." + name, 0, 0, result, span);

	inline function readerCall1(readerId:TypedExprId, name:String, arg0:TypedExprId, result:CompilerType,
			span:SourceSpan):TypedExprId
		return b.emitMethodCall1(readerId, readerClassName() + "." + name, arg0, result, span);

	function fieldLocal(index:Int):TypedLocal
		return localNamed("__wire_field_" + index);

	function fieldSeenLocal(index:Int):TypedLocal
		return localNamed("__wire_field_seen_" + index);

	function enumParameterLocal(constructor:Int, field:Int):TypedLocal
		return localNamed('__wire_enum_${constructor}_$field');

	function enumParameterSeenLocal(constructor:Int, field:Int):TypedLocal
		return localNamed('__wire_enum_seen_${constructor}_$field');

	/**
	 * The local named `text` in the function being made: the helpers name a local by its text, and every node about it
	 * holds the one object made on the first. The functions are made one at a time; `generatedFunction` ends one.
	 */
	function localNamed(text:String):TypedLocal {
		var local = locals.get(text);
		if (local == null) {
			local = new TypedLocal(text);
			locals.set(text, local);
		}
		return local;
	}

	function generatedFunction(name:String, arguments:Array<TypedArgument>, result:CompilerType, rootMark:Int,
			request:WireCodecRequest, kind:String, type:CompilerType):TypedFunction {
		locals = [];
		var rootCount = b.stmtStack.length - rootMark,
			rootStart = b.commitStmts(rootMark),
			compactBody = b.finishDirect(rootStart, rootCount);
		var operation = switch format {
			case MessagePack: ProviderOperations.detailed(ProviderOperation.Wire, kind);
			case JsonWire: ProviderOperations.detailed(ProviderOperation.Json, kind);
			case Json: ProviderOperations.detailed(ProviderOperation.Json, "plain:" + kind);
			case Toml: ProviderOperations.detailed(ProviderOperation.Json, "toml:" + kind);
		};
		return {
			name: name, role: ProviderFunction(type, operation),
			origin: HelperRequests.subjectOrigin(type),
			originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: arguments,
			result: result,
			body: compactBody,
			cells: [],
			cellCaptures: [],
			span: request.span
		};
	}
}
