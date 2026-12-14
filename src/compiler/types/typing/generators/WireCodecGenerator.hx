package compiler.types.typing.generators;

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
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedField;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Provides;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypeRelations;
import compiler.runtime.RuntimeType;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.typing.HelperRequests.WireCodecRequest;
import compiler.core.StdlibNames;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.TypingSession;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.BodyTyper;

private typedef WireField = {
	final field:TypedField;
	// Zero denotes a name key. Numeric IDs only come from metadata.
	final id:Int;
}

private typedef WireEnumCase = {
	final caseDecl:TypedEnumCase;
	final index:Int;
	final id:Int;
}

/**
 * One payload field of an enum case as the wire carries it: its type for the enum's type arguments, and the type its
 * storage has. A `Void` field (the unit value, as `Ok()` of `Result<Void, E>`) is not written; `type` is null for it.
 */
private typedef WirePayloadField = {
	final index:Int;
	final type:Null<CompilerType>;
	final storage:CompilerType;
}

/** Emits the first compiler-owned MessagePack codec profile. */
@:nullSafety(Strict)
class WireCodecGenerator {
	/** What every name of a binary codec's helpers starts with, and of a JSON codec's. */
	public static inline final WIRE_PREFIX:String = "$wire:";

	public static inline final JSON_PREFIX:String = "$json:";

	public static inline final ENCODE_PREFIX:String = "$wire:encode:";
	public static inline final DECODE_PREFIX:String = "$wire:decode:";
	public static inline final JSON_ENCODE_PREFIX:String = "$json:encode:";
	public static inline final JSON_DECODE_PREFIX:String = "$json:decode:";
	static inline final VALUE_ENCODE_PREFIX:String = "$wire:value-encode:";
	static inline final VALUE_DECODE_PREFIX:String = "$wire:value-decode:";
	static inline final INT_COMPARE_NAME:String = "$wire:map-int-compare";
	static inline final STRING_COMPARE_NAME:String = "$wire:map-string-compare";
	static inline final ENUM_COMPARE_PREFIX:String = "$wire:map-enum-compare:";

	/** Whether this generation makes the JSON codecs (`generateJson`) rather than the binary ones (`generate`). */
	final jsonMode:Bool;

	/** The locals of the function being made, by text (`localNamed`). */
	var locals:Map<String, TypedLocal> = [];

	/** Value-decoder types actually called by a root decoder or another reachable value decoder. */
	final decodeNeeded:Map<String, CompilerType> = [];

	function new(jsonMode:Bool)
		this.jsonMode = jsonMode;

	inline function writerClassName():String
		return jsonMode ? StdlibNames.JSON_WIRE_WRITER : StdlibNames.MESSAGE_PACK_WRITER;

	inline function readerClassName():String
		return jsonMode ? StdlibNames.JSON_WIRE_READER : StdlibNames.MESSAGE_PACK_READER;

	static inline final DEFAULT_MAX_BYTES:Int = 16 * 1024 * 1024;
	static inline final DEFAULT_MAX_CONTAINER:Int = 1000000;
	static inline final DEFAULT_MAX_DEPTH:Int = 64;

	/**
	 * Register one source-level encode/decode request for later code generation, and return the type it is keyed by (see
	 * `ValueEqualityGenerator.request`): name the codec from that type.
	 */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		return registerRequest(session, type, span, false);
	}

	public static function requestJson(session:TypingSession, type:CompilerType, span:SourceSpan):CompilerType {
		return registerRequest(session, type, span, true);
	}

	static function registerRequest(session:TypingSession, type:CompilerType, span:SourceSpan, json:Bool):CompilerType {
		type = session.helperType(type);
		if (!isRequestType(session, type)) {
			var format = json ? "JSON" : "MessagePack";
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'$format does not support type "$type" in the current wire profile', span);
		}
		var key = typeKey(type), request:WireCodecRequest = {type: type, span: span};
		var added = session.requestHelper(json ? JsonCodecHelper(key, request) : WireCodecHelper(key, request));
		// Helpers are emitted after the requesting unit's read sink has closed.
		var reads = session.declarations.reads;
		if (added && reads != null && reads.recording)
			switch type {
				case TInt, TInt64, TFloat, TBool, TString, TBytes:
				default: readWireShape(session, reads, type, new Map());
			}
		return type;
	}

	/** Generate wrappers and value codecs requested while typing source bodies. */
	public static function generate(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().wireCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(false).generateRequested(session,
			classes, enums, requested, generated);
	}

	public static function generateJson(session:TypingSession, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, ?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().jsonCodecs;
		return compiler.core.Maps.isEmpty(requested) ? [] : new WireCodecGenerator(true).generateRequested(session,
			classes, enums, requested, generated);
	}

	function generateRequested(session:TypingSession, classes:Array<TypedClass>, enums:Array<TypedEnum>,
			requested:Map<String, WireCodecRequest>,
			?generated:Map<String, TypedFunction>):Array<TypedFunction> {
		function addIfAbsent(name:String, make:() -> TypedFunction, result:Array<TypedFunction>):Void {
			var cache = generated;
			if (cache != null && cache.exists(name))
				return;
			var fn = session.typeHelper(name, () -> {
				var built = make(), reads = session.declarations.reads;
				if (reads != null && built.span.generatedReason == null)
					reads.read(Snapshot, built.span.file.path);
				return built;
			}, true);
			if (cache != null)
				cache.set(name, fn);
			result.push(fn);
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
		roots.sort((left, right) -> Reflect.compare(typeKey(left.type), typeKey(right.type)));
		var reachable:Map<String, WireCodecRequest> = [],
			visiting:Map<String, Bool> = [],
			path:Array<String> = [];
		for (request in roots)
			collectType(session, request.type, classesByName, enumsByName, reachable, visiting, path,
				request.span);
		var keys = [for (key in reachable.keys()) key];
		keys.sort(Reflect.compare);
		var result:Array<TypedFunction> = [];
		var needsIntComparator = false,
			needsStringComparator = false,
			enumComparatorTypes:Map<String, CompilerType> = [];
		for (key in keys) {
			var reached = reachable.get(key), root = requested.get(key);
			if (reached == null)
				throw new InternalError('Missing reachable wire codec "$key"');
			var type = reached.type;
			if (switch type {
				case TMap(TInt, _): true;
				default: false;
			})
				needsIntComparator = true;
			if (switch type {
				case TMap(TString, _): true;
				default: false;
			})
				needsStringComparator = true;
			switch type {
				case TMap(TInstance(NominalKind.Enum, _, _), _):
					var mapKey = switch type {
						case TMap(keyType, _): keyType;
						default: throw new InternalError("Enum comparator requires an enum map key");
					};
					enumComparatorTypes.set(typeKey(mapKey), mapKey);
				default:
			}
			// A codec is its type's: its span and its origin (`generatedFunction`) are the type's, whichever caller was typed first.
			addIfAbsent(valueEncodeName(type),
				() -> valueEncoder(session, type, classesByName, enumsByName, codecRequest(type)), result);
			if (root != null) {
				decodeNeeded.set(key, type);
				addIfAbsent(rootEncodeName(type), () -> encoder(session, type, codecRequest(type)), result);
				addIfAbsent(rootDecodeName(type), () -> decoder(session, type, codecRequest(type)), result);
			}
		}
		var processedDecode:Map<String, Bool> = [];
		while (true) {
			var pending = [for (key in decodeNeeded.keys()) if (!processedDecode.exists(key)) key];
			if (pending.length == 0)
				break;
			pending.sort(Reflect.compare);
			for (key in pending) {
				processedDecode.set(key, true);
				var type = decodeNeeded.get(key);
				if (type == null)
					continue;
				final resolvedType:CompilerType = type;
				addIfAbsent(valueDecodeName(resolvedType),
					() -> valueDecoder(session, resolvedType, classesByName, enumsByName, codecRequest(resolvedType)),
					result);
			}
		}
		// The comparators are shared by every codec, so nothing in which codecs a run happened to request may reach them.
		var shared:WireCodecRequest = {
			type: TInt,
			span: syntheticSpan
		};
		if (needsIntComparator)
			addIfAbsent(intCompareName(), () -> intComparator(shared), result);
		if (needsStringComparator)
			addIfAbsent(stringCompareName(), () -> stringComparator(shared), result);
		var enumComparatorKeys = [for (key in enumComparatorTypes.keys()) key];
		enumComparatorKeys.sort(Reflect.compare);
		for (key in enumComparatorKeys) {
			var enumType = enumComparatorTypes.get(key);
			if (enumType == null)
				throw new InternalError("Enum comparator requires an enum map key");
			final resolvedEnumType:CompilerType = enumType;
			var enumName = switch resolvedEnumType {
					case TInstance(NominalKind.Enum, name, _): name;
					default: throw new InternalError("Enum comparator requires an enum map key");
				};
			addIfAbsent(enumComparatorName(resolvedEnumType),
				() -> enumComparator(session, resolvedEnumType, requiredEnum(enumsByName, enumName.name, shared.span),
					shared),
				result);
		}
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
							session.readUnit(compiler.semantic.InitializerUnit.of(name.name, field.name));
			case TInstance(NominalKind.Enum, name, _):
				reads.read(WireShape, name.name);
			case TMap(TInstance(NominalKind.Enum, name, _), _):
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

	function rootEncodeName(type:CompilerType):String
		return jsonMode ? jsonEncodeName(type) : encodeName(type);

	function rootDecodeName(type:CompilerType):String
		return jsonMode ? jsonDecodeName(type) : decodeName(type);

	function valueEncodeName(type:CompilerType):String
		return (jsonMode ? "$json:value-encode:" : VALUE_ENCODE_PREFIX) + typeKey(type);

	function valueDecodeName(type:CompilerType):String
		return (jsonMode ? "$json:value-decode:" : VALUE_DECODE_PREFIX) + typeKey(type);

	static function isRequestType(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TInt, TInt64, TFloat, TBool, TString, TBytes: true;
			case TNullable(element): isRequestType(session, element);
			case TArray(element): isRequestType(session, element) && RuntimeType.arrayName(element) != null;
			case TMap(key, value): isMapKeyType(session, key) && isRequestType(session, value);
			case TAbstract(_, _, representation): isRequestType(session, representation);
			case TAnonymous(_, _): true;
			case TInstance(NominalKind.Class, name, arguments): arguments.length == 0
				&& session.classDecls.existsById(name.symbol);
			// A generic enum is a wire type for wire-typed arguments, `Void` among them: `Result<Answer, E>`.
			case TInstance(NominalKind.Enum, name, arguments): session.enumDecls.existsById(name.symbol)
				&& Lambda.foreach(arguments,
				argument -> VoidArguments.isVoid(argument) || isRequestType(session, argument));
			default: false;
		};

	static function isMapKeyType(session:TypingSession, type:CompilerType):Bool
		return switch type {
			case TString, TInt: true;
			case TInstance(NominalKind.Enum, name, arguments): arguments.length == 0
				&& isNullaryWireEnum(session, name.name);
			default: false;
		};

	static function readWireShape(session:TypingSession, reads:DeclarationReads, type:CompilerType,
			seen:Map<String, Bool>):Void {
		if (!isRequestType(session, type))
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
			readWireShape(session, reads, child, seen);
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
								session.readUnit(compiler.semantic.InitializerUnit.of(name.name, field.name));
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
					case TInstance(NominalKind.Enum, _, _): visit(key, span);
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
			var source = switch alias.type {
				case AnonymousType(fields): fields;
				default: throw new InternalError("Wire alias must be anonymous");
			};
			var annotated = Lambda.exists(alias.metadata, meta -> meta.name == "wire")
				|| Lambda.exists(source, field -> Lambda.exists(field.metadata, meta -> meta.name == "id"));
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
		var result:Array<WireField> = [], ids:Map<Int, String> = [];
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
				span: position
			};
			var id = memberId(metadata, owner + "." + field.name, position);
			if (id != 0 && ids.exists(id))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate @:id($id) in $owner', position);
			ids.set(id, field.name);
			if (!isRequestType(session, field.type))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Wire record field "$owner.${field.name}" has unsupported type "${field.type}"',
					position);
			result.push({field: field, id: id});
		}
		return orderFields(result, owner);
	}

	function orderFields(fields:Array<WireField>, owner:String):Array<WireField> {
		if (fields.length > 0) {
			var named = !Lambda.exists(fields, member -> member.id != 0);
			for (member in fields)
				checkKeyMode(named, member.id, owner + "." + member.field.name, member.field.span);
			if (!named)
				fields.sort((left, right) -> Reflect.compare(left.id, right.id));
			else if (!jsonMode)
				fields.sort((left, right) -> Reflect.compare(left.field.name, right.field.name));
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
			reachable:Map<String, WireCodecRequest>, visiting:Map<String, Bool>, path:Array<String>,
			span:SourceSpan):Void {
		if (!isRequestType(session, type))
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'MessagePack does not support type "$type" in the current wire profile', span);
		var key = typeKey(type);
		if (reachable.exists(key))
			return;
		if (visiting.exists(key)) {
			var schemaKind = switch type {
				case TInstance(NominalKind.Enum, _, _): "enum";
				default: "record";
			};
			BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'MessagePack $schemaKind schema cannot be recursive (${path.concat([key]).join(" -> ")})', span);
		}
		visiting.set(key, true);
		path.push(key);
		function visit(child:CompilerType, childSpan:SourceSpan):Void
			collectType(session, child, classes, enums, reachable, visiting, path, childSpan);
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
					var fields = serializableFields(session, declaration);
					if (fields.length == 0)
						BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'MessagePack record "$name" must declare at least one instance field',
							declaration.span);
					for (wireField in fields)
						visit(wireField.field.type, wireField.field.span);
				}
			case TInstance(NominalKind.Enum, name, _):
				validateWireMarker(session.enumDecls.getById(name.symbol).metadata);
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span);
				if (cases.length == 0)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'MessagePack enum "$name" must declare at least one constructor',
						declaration.span);
				for (wireCase in cases)
					for (field in wirePayload(session, type, name.name, wireCase.index))
						if (field.type != null)
							visit(field.type, wireCase.caseDecl.span);
			case TMap(keyType, valueType):
				switch keyType {
					case TInstance(NominalKind.Enum, name, _):
						validateWireMarker(session.enumDecls.getById(name.symbol).metadata);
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
		var result:Array<WireField> = [], ids:Map<Int, TypedField> = [];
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
						span: field.span
					};
					break;
				}
			if (!hasDirectStorage(field))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record field "${declaration.name}.${field.name}" must have direct storage',
					field.span);
			if (!isRequestType(session, field.type))
				BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'MessagePack record field "${declaration.name}.${field.name}" has unsupported type "${field.type}"',
					field.span);
			if (field.initializer != null && !isWireDefaultExpression(field.initializer))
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
			result.push({field: wireField, id: id});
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

	function wireEnumCases(declaration:TypedEnum, span:SourceSpan):Array<WireEnumCase> {
		var result:Array<WireEnumCase> = [], ids:Map<Int, TypedEnumCase> = [];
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
			result.push({caseDecl: caseDecl, index: index, id: id});
		}
		if (result.length > 0) {
			var named = !Lambda.exists(result, member -> member.id != 0);
			for (member in result)
				checkKeyMode(named, member.id, declaration.name + "." + member.caseDecl.name, member.caseDecl.span);
		}
		return result;
	}

	function intComparator(request:WireCodecRequest):TypedFunction {
		var left = local(localNamed("left"), TInt, request.span),
			right = local(localNamed("right"), TInt, request.span),
			result = new TypedExpression(TConditional(new TypedExpression(TLess(left, right), TBool, request.span),
				intLiteral(-1, request.span),
				new TypedExpression(TConditional(new TypedExpression(TLess(right, left), TBool, request.span),
				intLiteral(1, request.span),
				intLiteral(0, request.span)),
				TInt, request.span)),
				TInt, request.span);
		return generatedFunction(intCompareName(), [
			{local: localNamed("left"), type: TInt},
			{local: localNamed("right"), type: TInt}
		], TInt,
			[TReturn(result, request.span)], request, "map-int-compare", TInt);
	}

	function intCompareName():String
		return jsonMode ? "$json:map-int-compare" : INT_COMPARE_NAME;

	function stringCompareName():String
		return jsonMode ? "$json:map-string-compare" : STRING_COMPARE_NAME;

	function stringComparator(request:WireCodecRequest):TypedFunction {
		var left = local(localNamed("left"), TString, request.span),
			right = local(localNamed("right"), TString, request.span),
			result = new TypedExpression(TCall(StdlibNames.MESSAGE_PACK_COMPARE_UTF8, [left, right]), TInt,
				request.span);
		return generatedFunction(stringCompareName(), [
			{local: localNamed("left"), type: TString},
			{local: localNamed("right"), type: TString}
		],
			TInt, [TReturn(result, request.span)],
			request, "map-string-compare", TString);
	}

	function enumComparatorName(type:CompilerType):String
		return (jsonMode ? "$json:map-enum-compare:" : ENUM_COMPARE_PREFIX) + typeKey(type);

	function enumKeyExpression(value:TypedExpression, cases:Array<WireEnumCase>, span:SourceSpan):TypedExpression {
		var named = cases[0].id == 0;
		var result = named ? stringLiteral("", span) : intLiteral(0, span);
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				condition = new TypedExpression(TEqual(new TypedExpression(TEnumIndex(value), TInt, span),
					intLiteral(wireCase.index, span)), TBool, span);
			result = new TypedExpression(TConditional(condition, keyLiteral(wireCase.id, wireCase.caseDecl.name, span),
				result), result.type, span);
		}
		return result;
	}

	function enumComparator(session:TypingSession, type:CompilerType, declaration:TypedEnum,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, false);
		var cases = wireEnumCases(declaration, request.span),
			left = local(localNamed("left"), type, request.span),
			right = local(localNamed("right"), type, request.span),
			leftKey = enumKeyExpression(left, cases, request.span),
			rightKey = enumKeyExpression(right, cases, request.span),
			result = leftKey.type == TString
				? new TypedExpression(TCall(StdlibNames.MESSAGE_PACK_COMPARE_UTF8, [leftKey, rightKey]), TInt,
				request.span)
				: new TypedExpression(TConditional(new TypedExpression(TLess(leftKey, rightKey), TBool, request.span),
				intLiteral(-1, request.span),
				new TypedExpression(TConditional(new TypedExpression(TLess(rightKey, leftKey), TBool, request.span),
				intLiteral(1, request.span), intLiteral(0, request.span)), TInt, request.span)), TInt, request.span);
		return generatedFunction(enumComparatorName(type), [
			{local: localNamed("left"), type: type},
			{local: localNamed("right"), type: type}
		],
			TInt, [TReturn(result, request.span)],
			request, "map-enum-compare", type);
	}

	function mapKeyComparator(session:TypingSession, type:CompilerType, span:SourceSpan):TypedExpression
		return switch type {
			case TString: new TypedExpression(TFunctionRef(askCodec(session, stringCompareName())),
				TFunction([TString, TString], TInt, []),
				span);
			case TInt: new TypedExpression(TFunctionRef(askCodec(session, intCompareName())),
				TFunction([TInt, TInt], TInt, []), span);
			case TInstance(NominalKind.Enum, _, _): new TypedExpression(TFunctionRef(askCodec(session,
				enumComparatorName(type))),
				TFunction([
					type,
					type
				], TInt, []), span);
			default: throw new InternalError('No MessagePack map key comparator for "$type"');
		};

	function valueEncoder(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, false);
		var writerType = classType(writerClassName()),
			valueType = type,
			writer = local(localNamed("writer"), writerType, request.span),
			value = local(localNamed("value"), valueType, request.span),
			statements = encodeValueStatements(session, classes, enums, writer, value, type, request.span);
		return generatedFunction(valueEncodeName(type), [
			{local: localNamed("writer"), type: writerType},
			{local: localNamed("value"), type: valueType}
		], TVoid, statements, request, "value-encode", type);
	}

	function encodeValueStatements(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			writer:TypedExpression,
			value:TypedExpression, type:CompilerType, span:SourceSpan):Array<TypedStatement> {
		return switch type {
			case TAbstract(_, _, representation):
				var encoded = encodeNestedValueStatements(session, writer,
					session.representation.boundaryCast(value, representation), representation, span);
				switch representation {
					case TArray(_), TMap(_, _), TAnonymous(_, _), TInstance(_, _, _):
						[
							TIf(isNullValue(value, type, span),
								[expressionStatement(method(writer, "writeNil", [], TVoid, span), span)], encoded, span)
						];
					default: encoded;
				}
			case TNullable(element):
				var nonNullValue = new TypedExpression(TCast(value), element, value.span);
				[
					TIf(isNullValue(value, type, span),
						[expressionStatement(method(writer, "writeNil", [], TVoid, span), span)],
						encodeNestedValueStatements(session, writer, nonNullValue, element, span), span)
				];
			case TArray(element):
				var indexName = localNamed("__wire_array_index"),
					arrayLength = new TypedExpression(TArrayLength(value), TInt, span),
					index = local(indexName, TInt, span),
					result:Array<TypedStatement> = [
						expressionStatement(method(writer, "writeArrayHeader", [arrayLength], TVoid, span), span),
						TVar(indexName, intLiteral(0, span), span)
					];
				result.push(TWhile(new TypedExpression(TLess(index, arrayLength), TBool, span), [
					expressionStatement(new TypedExpression(TCall(askCodec(session, valueEncodeName(element)),
						[
							writer,
							new TypedExpression(TIndex(value, index), element, span)
						]), TVoid, span),
						span),
					TAssign(indexName, new TypedExpression(TAdd(index, intLiteral(1, span)), TInt, span), span)
				], span));
				result;
			case TMap(keyType, valueType):
				var keysType = TArray(keyType),
					keysName = localNamed("__wire_map_keys"),
					keyName = localNamed("__wire_map_key"),
					indexName = localNamed("__wire_map_index"),
					keys = local(keysName, keysType, span),
					key = local(keyName, keyType, span),
					index = local(indexName, TInt, span),
					keysExpression = new TypedExpression(TCollectionCall(value, "keys", []), keysType, span),
					comparator = mapKeyComparator(session, keyType, span),
					result:Array<TypedStatement> = [
						TVar(keysName, new TypedExpression(TNewArray(keyType, intLiteral(0, span)), keysType, span),
							span),
						TForIn(keyName, null, keysExpression, [
							expressionStatement(new TypedExpression(TArrayPush(keys, key), TInt, span), span)
						],
							span),
						expressionStatement(new TypedExpression(TArraySort(keys, comparator), TVoid, span), span),
						expressionStatement(method(writer, "writeMapHeader",
							[new TypedExpression(TArrayLength(keys), TInt, span)], TVoid, span), span),
						TVar(indexName, intLiteral(0, span), span)
					];
				var mapKey = new TypedExpression(TIndex(keys, index), keyType, span),
					mapBody = mapKeyEncodeStatements(writer, mapKey, keyType, enums, span);
				mapBody.push(expressionStatement(new TypedExpression(TCall(askCodec(session,
					valueEncodeName(valueType)),
					[
						writer,
						new TypedExpression(TMapGet(value, mapKey), valueType, span)
					]), TVoid, span),
					span));
				mapBody.push(TAssign(indexName, new TypedExpression(TAdd(index, intLiteral(1, span)), TInt, span),
					span));
				result.push(TWhile(new TypedExpression(TLess(index,
					new TypedExpression(TArrayLength(keys), TInt, span)), TBool, span), mapBody, span));
				result;
			case TInstance(NominalKind.Class, _, _), TAnonymous(_, _):
				var fields = recordFields(session, type, classes, span),
					result:Array<TypedStatement> = [
						expressionStatement(method(writer, recordHeader(true, fields.length == 0 || fields[0].id == 0),
							[intLiteral(fields.length, span)], TVoid,
							span), span)
					];
				for (wireField in fields) {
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
					var storedValue = new TypedExpression(TField(value, field.name), storageType, field.span),
						fieldValue = new TypedExpression(TCast(storedValue), field.type, field.span);
					result.push(writeMemberKey(writer, wireField.id, field.name, span));
					result = result.concat(encodeNestedValueStatements(session, writer, fieldValue, field.type,
						field.span));
				}
				result;
			case TInstance(NominalKind.Enum, name, _):
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span),
					result:Array<TypedStatement> = [
						expressionStatement(method(writer, recordHeader(true, cases[0].id == 0), [intLiteral(1, span)],
							TVoid, span), span)
					],
					fallback:Array<TypedStatement> = [
						TThrow(stringLiteral('Unknown MessagePack constructor for enum "$name"', span), span)
					];
				for (caseIndex in 0...cases.length) {
					var wireCase = cases[cases.length - caseIndex - 1],
						payload = [for (field in wirePayload(session, type, name.name, wireCase.index)) if (field.type
							!= null) field],
						branch:Array<TypedStatement> = [
							writeMemberKey(writer, wireCase.id, wireCase.caseDecl.name, span),
							expressionStatement(method(writer, "writeArrayHeader", [intLiteral(payload.length, span)],
								TVoid,
								span), span)
						];
					for (field in payload) {
						var parameterType:CompilerType = cast field.type,
							fieldValue = session.representation.boundaryCast(new TypedExpression(TEnumField(value,
								wireCase.index, field.index), field.storage, span), parameterType);
						branch = branch.concat(encodeNestedValueStatements(session, writer, fieldValue, parameterType,
							span));
					}
					var condition = new TypedExpression(TEqual(new TypedExpression(TEnumIndex(value), TInt, span),
						intLiteral(wireCase.index, span)), TBool,
						span);
					fallback = [TIf(condition, branch, fallback, span)];
				}
				result.concat(fallback);
			default:
				var methodName = primitiveMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack encoder for "$type"');
				[expressionStatement(method(writer, methodName, [value], TVoid, span), span)];
		};
	}

	function encodeNestedValueStatements(session:TypingSession, writer:TypedExpression, value:TypedExpression,
			type:CompilerType, span:SourceSpan):Array<TypedStatement>
		return [
			expressionStatement(new TypedExpression(TCall(askCodec(session, valueEncodeName(type)), [writer, value]),
				TVoid, span), span)
		];

	function valueDecoder(session:TypingSession, type:CompilerType, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>,
			request:WireCodecRequest):TypedFunction {
		recordDirectWireReads(session, type, true);
		var readerType = classType(readerClassName()),
			reader = local(localNamed("reader"), readerType, request.span),
			statements:Array<TypedStatement> = [];
		switch type {
			case TAbstract(_, _, representation):
				var decoded = decodeValueExpression(session, classes, enums, reader, representation, request.span);
				var result = TReturn(session.representation.boundaryCast(decoded, type), request.span);
				switch representation {
					case TArray(_), TMap(_, _), TAnonymous(_, _), TInstance(_, _, _):
						statements.push(TIf(method(reader, "isNil", [], TBool, request.span), [
							expressionStatement(method(reader, "readNil", [], TVoid, request.span), request.span),
							TReturn(nullValue(type, request.span), request.span)
						], [result], request.span));
					default: statements.push(result);
				}
			case TNullable(element):
				var decoded = decodeValueExpression(session, classes, enums, reader, element, request.span),
					wrapped = new TypedExpression(TNullableWrap(decoded), type, request.span);
				statements.push(TIf(method(reader, "isNil", [], TBool, request.span), [
					expressionStatement(method(reader, "readNil", [], TVoid, request.span), request.span),
					TReturn(nullValue(type, request.span), request.span)
				], [TReturn(wrapped, request.span)], request.span));
			case TInstance(NominalKind.Class, _, _), TAnonymous(_, _):
				var fields = recordFields(session, type, classes, request.span),
					name = switch type {
						case TInstance(_, value, _): value.name;
						case TAnonymous(value, _): value;
						default: "record";
					},
						named = fields.length == 0 || fields[0].id == 0;
				statements = readRecordHeader(reader, named, request.span);
				for (index in 0...fields.length) {
					var field = fields[index].field,
						defaultExpression = field.initializer == null
							&& requiresWirePresence(field.type)
							? null : (field.initializer == null ? defaultValue(field.type,
							request.span) : field.initializer);
					if (defaultExpression == null)
						statements.push(TVar(fieldLocal(index),
							nullableValueField(session, field) ? nullValue(TNullable(field.type), request.span)
							: missingFieldSentinel(field.type, request.span), request.span));
					else
						statements.push(TVar(fieldLocal(index), defaultExpression, request.span));
					if (requiresWirePresence(field.type) && field.initializer == null)
						statements.push(TVar(fieldSeenLocal(index),
							new TypedExpression(TBoolLiteral(false), TBool, request.span), request.span));
				}
				statements.push(TWhile(method(reader, "hasItem", [], TBool, request.span),
					decodeMapBody(session, classes, enums, fields, reader, named, request.span), request.span));
				for (index in 0...fields.length) {
					var field = fields[index].field;
					if (requiresWirePresence(field.type) && field.initializer == null)
						statements.push(TIf(new TypedExpression(TNot(local(fieldSeenLocal(index), TBool, request.span)),
							TBool, request.span), [
								malformed('Missing required MessagePack field "${name}.${field.name}"', request.span)
							], [], request.span));
				}
				var declaration = switch type {
					case TAnonymous(_, _): null;
					default: requiredClass(classes, name, request.span);
				};
				var initialized:Map<String, Bool> = [],
					objectFields:Array<compiler.types.TypedAst.TypedObjectField> = [];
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
						? new TypedExpression(TCast(local(fieldLocal(index), TNullable(wireField.type), request.span)),
						wireField.type, request.span)
						: local(fieldLocal(index), wireField.type, request.span);
					objectFields.push({
						name: wireField.name,
						value: declaration == null ? decoded : new TypedExpression(TCast(decoded), storedType,
							request.span)
					});
				}
				if (declaration != null)
					for (field in declaration.fields)
						if (!field.isStatic && !initialized.exists(field.name))
							throw new InternalError('Wire decoder does not initialize "${name}.${field.name}"');
				statements.push(TReturn(new TypedExpression(TObjectLiteral(name, objectFields, false), type,
					request.span), request.span));
			case TArray(element):
				var resultName = localNamed("__wire_result"), resultType = TArray(element);
				// The header's count (MessagePack's; 0 where the format writes none) is not trusted as a length: each element is
				// pushed as it is decoded, so the array never holds one that was not.
				statements.push(expressionStatement(method(reader, "readArrayHeader", [], TInt, request.span),
					request.span));
				statements.push(TVar(resultName, new TypedExpression(TNewArray(element, intLiteral(0, request.span)),
					resultType, request.span), request.span));
				statements.push(TWhile(method(reader, "hasItem", [], TBool, request.span),
					decodeArrayBody(session, classes, enums, resultName, resultType, element, reader, request.span),
					request.span));
				statements.push(TReturn(local(resultName, resultType, request.span), request.span));
			case TMap(keyType, valueType):
				var keyName = localNamed("__wire_key"),
					resultName = localNamed("__wire_result"),
					resultType = TMap(keyType, valueType);
				statements.push(expressionStatement(method(reader, "readMapHeader", [], TInt, request.span),
					request.span));
				statements.push(TVar(resultName,
					new TypedExpression(TNewMap(keyType, valueType), resultType, request.span), request.span));
				statements.push(TDeclare(keyName, keyType, request.span));
				statements.push(TWhile(method(reader, "hasItem", [], TBool, request.span),
					decodeMapValueBody(session, classes, enums, resultName, resultType, keyType, valueType, reader,
					keyName, request.span),
					request.span));
				statements.push(TReturn(local(resultName, resultType, request.span), request.span));
			case TInstance(NominalKind.Enum, name, _):
				statements = decodeEnumValueStatements(session, classes, enums, name.name, type, reader, request.span);
			default:
				var methodName = primitiveReadMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack decoder for "$type"');
				statements.push(TReturn(method(reader, methodName, [], type, request.span), request.span));
		}
		return generatedFunction(valueDecodeName(type), [{local: localNamed("reader"), type: readerType}], type,
			statements, request,
			"value-decode", type);
	}

	function decodeEnumValueStatements(session:TypingSession, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>, name:String,
			type:CompilerType, reader:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		var declaration = requiredEnum(enums, name, span),
			cases = wireEnumCases(declaration, span),
			named = cases[0].id == 0,
			result = readRecordHeader(reader, named, span),
			fallback:Array<TypedStatement> = [malformed('Unknown MessagePack constructor for enum "$name"', span)],
			hasItem = method(reader, "hasItem", [], TBool, span),
			invalidShape = [malformed('Invalid MessagePack shape for enum "$name"', span)];
		result.push(TIf(new TypedExpression(TNot(hasItem), TBool, span), invalidShape, [], span));
		result = result.concat(readMemberKey(reader, named, span, jsonMode));
		result.push(expressionStatement(method(reader, "readArrayHeader", [], TInt, span), span));
		for (caseIndex in 0...cases.length) {
			var wireCase = cases[cases.length - caseIndex - 1],
				payload = wirePayload(session, type, name, wireCase.index),
				branch:Array<TypedStatement> = [];
			var arguments:Array<TypedExpression> = [];
			for (field in payload) {
				if (field.type == null) {
					arguments.push(new TypedExpression(TVoidLiteral, TVoid, span));
					continue;
				}
				var parameterType:CompilerType = cast field.type,
					parameterName = enumParameterLocal(wireCase.index, field.index),
					parameter = local(parameterName, parameterType, span);
				arguments.push(session.representation.boundaryCast(parameter, field.storage));
				branch.push(TDeclare(parameterName, parameterType, span));
				branch = branch.concat(decodeValueAssignment(session, classes, enums, parameter, parameterType, reader,
					span));
			}
			// A payload with fewer fields fails its reads; one with more, or a second entry, fails here.
			branch.push(TIf(hasItem, [
				malformed('Invalid MessagePack payload for enum "$name.${wireCase.caseDecl.name}"', span)
			], [], span));
			branch.push(TIf(hasItem, invalidShape, [], span));
			branch.push(TReturn(new TypedExpression(TEnumConstruct(name, wireCase.index, arguments), type, span),
				span));
			var condition = matchesMemberKey(wireCase.id, wireCase.caseDecl.name, span);
			fallback = [TIf(condition, branch, fallback, span)];
		}
		return result.concat(fallback);
	}

	function encoder(session:TypingSession, type:CompilerType, request:WireCodecRequest):TypedFunction {
		var writerType = classType(writerClassName()),
			writerName = localNamed("__wire_writer"),
			value = local(localNamed("value"), type, request.span),
			writer = local(writerName, writerType, request.span),
			statements:Array<TypedStatement> = [
				TVar(writerName, new TypedExpression(TNew(writerClassName(),
					[limit(DEFAULT_MAX_BYTES, request.span)], true), writerType, request.span),
					request.span),
				TExpression(new TypedExpression(TCall(askCodec(session, valueEncodeName(type)), [writer, value]), TVoid,
					request.span),
					request.span),
				TReturn(method(writer, jsonMode ? "getString" : "getBytes", [], jsonMode ? TString : TBytes,
					request.span), request.span)
			];
		return generatedFunction(rootEncodeName(type), [{local: localNamed("value"), type: type}],
			jsonMode ? TString : TBytes,
			statements, request, "encode", type);
	}

	/** A reader's or writer's limit argument: they declare them `?maxDepth:Int = 64`, which is `Null<Int>`. */
	function limit(value:Int, span:SourceSpan):TypedExpression
		return new TypedExpression(TNullableWrap(intLiteral(value, span)), TNullable(TInt), span);

	function decoder(session:TypingSession, type:CompilerType, request:WireCodecRequest):TypedFunction {
		var readerType = classType(readerClassName()),
			readerName = localNamed("__wire_reader"),
			resultName = localNamed("__wire_result"),
			bytes = local(localNamed("bytes"), jsonMode ? TString : TBytes, request.span),
			reader = local(readerName, readerType, request.span),
			statements:Array<TypedStatement> = [
				TVar(readerName, new TypedExpression(TNew(readerClassName(), [
					bytes, limit(DEFAULT_MAX_CONTAINER, request.span),
					limit(DEFAULT_MAX_DEPTH, request.span), limit(DEFAULT_MAX_BYTES, request.span)
				],
					true),
					readerType, request.span),
					request.span),
				TVar(resultName,
					new TypedExpression(TCall(askCodec(session, valueDecodeName(type)), [reader]), type, request.span),
					request.span),
				// A trailing value fails the decode (`WireFailure`).
				TExpression(method(reader, "requireEnd", [], TVoid, request.span), request.span),
				TReturn(local(resultName, type, request.span), request.span)
			];
		return generatedFunction(rootDecodeName(type),
			[{local: localNamed("bytes"), type: jsonMode ? TString : TBytes}], type,
			statements, request, "decode", type);
	}

	function decodeMapBody(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			fields:Array<WireField>,
			reader:TypedExpression, named:Bool, span:SourceSpan):Array<TypedStatement> {
		var result = readMemberKey(reader, named, span, jsonMode);
		var fallback:Array<TypedStatement> = [expressionStatement(method(reader, "skip", [], TVoid, span), span)];
		for (index in 0...fields.length) {
			var wireField = fields[fields.length - index - 1],
				field = wireField.field,
				fieldIndex = fields.length - index - 1,
				condition = matchesMemberKey(wireField.id, field.name, span),
				assignment = decodeFieldAssignment(session, classes, enums, field, fieldIndex, reader, span);
			if (requiresWirePresence(field.type) && field.initializer == null)
				assignment.push(TAssign(fieldSeenLocal(fieldIndex),
					new TypedExpression(TBoolLiteral(true), TBool, span), span));
			fallback = [TIf(condition, assignment, fallback, span)];
		}
		return result.concat(fallback);
	}

	function decodeArrayBody(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			resultName:TypedLocal,
			resultType:CompilerType, element:CompilerType, reader:TypedExpression,
			span:SourceSpan):Array<TypedStatement> {
		var itemName = localNamed("__wire_item"),
			item = local(itemName, element, span),
			result:Array<TypedStatement> = [TDeclare(itemName, element, span)];
		result = result.concat(decodeValueAssignment(session, classes, enums, item, element, reader, span));
		result.push(TExpression(new TypedExpression(TArrayPush(local(resultName, resultType, span), item), TInt, span),
			span));
		return result;
	}

	function decodeMapValueBody(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			resultName:TypedLocal,
			resultType:CompilerType, keyType:CompilerType, valueType:CompilerType, reader:TypedExpression,
			keyName:TypedLocal, span:SourceSpan):Array<TypedStatement> {
		var key = local(keyName, keyType, span),
			map = local(resultName, resultType, span),
			target = new TypedExpression(TMapGet(map, key), valueType, span),
			result:Array<TypedStatement> = mapKeyDecodeStatements(reader, keyName, keyType, enums, span);
		return result.concat(decodeValueAssignment(session, classes, enums, target, valueType, reader, span));
	}

	function decodeFieldAssignment(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			field:TypedField,
			fieldIndex:Int, reader:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		if (nullableValueField(session, field)) {
			var nullable = TNullable(field.type),
				decoded = decodeValueExpression(session, classes, enums, reader, field.type, span);
			return [TAssign(fieldLocal(fieldIndex), new TypedExpression(TNullableWrap(decoded), nullable, span), span)];
		}
		return decodeValueAssignment(session, classes, enums, local(fieldLocal(fieldIndex), field.type, span),
			field.type, reader, span);
	}

	function nullableValueField(session:TypingSession, field:TypedField):Bool
		return field.initializer == null && requiresWirePresence(field.type)
			&& session.relations.isValueClass(TypeRelations.abstractRepresentation(field.type));

	function decodeValueAssignment(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			target:TypedExpression,
			type:CompilerType, reader:TypedExpression, span:SourceSpan):Array<TypedStatement> {
		return switch type {
			case TNullable(element):
				var decoded = decodeValueExpression(session, classes, enums, reader, element, span),
					wrapped = new TypedExpression(TNullableWrap(decoded), type, span);
				[
					TIf(method(reader, "isNil", [], TBool, span), [
						expressionStatement(method(reader, "readNil", [], TVoid, span), span),
						assignValue(target, nullValue(type, span), span)
					], [assignValue(target, wrapped, span)], span)
				];
			default:
				[
					assignValue(target, decodeValueExpression(session, classes, enums, reader, type, span), span)
				];
		};
	}

	function assignValue(target:TypedExpression, value:TypedExpression, span:SourceSpan):TypedStatement
		return switch target.expression {
			case TLocal(name): TAssign(name, value, span);
			case TIndex(array, index): TIndexAssign(array, index, value, span);
			case TMapGet(map, key): TMapAssign(map, key, value, span);
			default: throw new InternalError("MessagePack decoder target must be a local, array index, or map entry");
		};

	function decodeValueExpression(session:TypingSession, classes:Map<String, TypedClass>, enums:Map<String, TypedEnum>,
			reader:TypedExpression,
			type:CompilerType, span:SourceSpan):TypedExpression {
		return switch type {
			case TNullable(_), TArray(_), TMap(_, _), TAnonymous(_, _), TAbstract(_, _, _),
				TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Enum, _, _):
				decodeNeeded.set(typeKey(type), type);
				new TypedExpression(TCall(askCodec(session, valueDecodeName(type)), [reader]), type, span);
			default:
				var methodName = primitiveReadMethod(type);
				if (methodName == null)
					throw new InternalError('No MessagePack decoder for "$type"');
				method(reader, methodName, [], type, span);
		};
	}

	function defaultValue(type:CompilerType, span:SourceSpan):TypedExpression
		return switch type {
			case TInt: intLiteral(0, span);
			case TInt64: new TypedExpression(TIntLiteral(0), TInt64, span);
			case TFloat: new TypedExpression(TFloatLiteral(0.0), TFloat, span);
			case TBool: new TypedExpression(TBoolLiteral(false), TBool, span);
			case TString: stringLiteral("", span);
			case TBytes: new TypedExpression(TCall(StdlibNames.BYTES_ALLOC, [intLiteral(0, span)]), TBytes, span);
			case TNullable(_): nullValue(type, span);
			case TArray(element): new TypedExpression(TNewArray(element, intLiteral(0, span)), type, span);
			case TMap(key, value): new TypedExpression(TNewMap(key, value), type, span);
			default: throw new InternalError('No MessagePack default for "$type"');
		};

	function missingFieldSentinel(type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TCast(nullValue(TNullable(type), span)), type, span);

	function requiresWirePresence(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, _, _), TInstance(NominalKind.Enum, _, _), TAnonymous(_, _),
				TAbstract(_, _, _): true;
			default: false;
		};

	function isWireDefaultExpression(expression:TypedExpression):Bool
		return switch expression.expression {
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TBoolLiteral(_),
				TNullLiteral,
				TEnumLiteral(_, _): true;
			case TNullableWrap(value), TCast(value), TAbiCast(value), TParameterConversion(value, _),
				TIntToFloat(value), TIntToInt64(value),
				TFloatToInt(value):
				isWireDefaultExpression(value);
			case TEnumConstruct(_, _, arguments):
				[for (argument in arguments) if (!isWireDefaultExpression(argument)) false].length == 0;
			case TArrayLiteral(values):
				[for (value in values) if (!isWireDefaultExpression(value)) false].length == 0;
			case TMapLiteral(entries):
				[
					for (entry in entries)
						if (!isWireDefaultExpression(entry.key) || !isWireDefaultExpression(entry.value)) false
				].length == 0;
			default: false;
		};

	function isNullValue(value:TypedExpression, type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TEqual(value, nullValue(type, span)), TBool, span);

	function nullValue(type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TNullableWrap(new TypedExpression(TNullLiteral, TNull, span)), type, span);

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
				index:index, type:wire, storage:storage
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

	function mapKeyEncodeStatements(writer:TypedExpression, key:TypedExpression, type:CompilerType,
			enums:Map<String, TypedEnum>,
			span:SourceSpan):Array<TypedStatement>
		return switch type {
			case TInstance(NominalKind.Enum, name, _):
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span);
				[
					expressionStatement(method(writer, cases[0].id == 0 ? "writeString" : "writeInt",
						[enumKeyExpression(key, cases, span)], TVoid, span), span)
				];
			default:
				[
					expressionStatement(method(writer, mapKeyMethod(type, true), [key], TVoid, span), span)
				];
		};

	function mapKeyDecodeStatements(reader:TypedExpression, keyName:TypedLocal, type:CompilerType,
			enums:Map<String, TypedEnum>,
			span:SourceSpan):Array<TypedStatement>
		return switch type {
			case TInstance(NominalKind.Enum, name, _):
				var declaration = requiredEnum(enums, name.name, span),
					cases = wireEnumCases(declaration, span),
					fallback:Array<TypedStatement> = [
						malformed('Unknown MessagePack constructor for map key enum "$name"', span)
					];
				for (caseIndex in 0...cases.length) {
					var wireCase = cases[cases.length - caseIndex - 1],
						condition = matchesMemberKey(wireCase.id, wireCase.caseDecl.name, span),
						branch:Array<TypedStatement> = [
							TAssign(keyName,
								new TypedExpression(TEnumConstruct(name.name, wireCase.index, []), type, span),
								span)
						];
					fallback = [TIf(condition, branch, fallback, span)];
				}
				readMemberKey(reader, cases[0].id == 0, span, false).concat(fallback);
			default:
				[
					TAssign(keyName, method(reader, mapKeyMethod(type, false), [], type, span), span)
				];
		};

	function recordHeader(writing:Bool, named:Bool):String {
		if (jsonMode && named)
			return writing ? "writeObjectHeader" : "readObjectHeader";
		return writing ? "writeMapHeader" : "readMapHeader";
	}

	function readRecordHeader(reader:TypedExpression, named:Bool, span:SourceSpan):Array<TypedStatement> {
		var header = method(reader, recordHeader(false, named), [], TInt, span);
		if (!jsonMode || named)
			return [expressionStatement(header, span)];
		// In JSON the enclosing shape distinguishes a name from a numbered string key.
		var isObject = local(localNamed("__wire_object"), TBool, span);
		return [
			TVar(localNamed("__wire_object"), method(reader, "isObject", [], TBool, span), span),
			expressionStatement(new TypedExpression(TConditional(isObject,
				method(reader, "readObjectHeader", [], TInt, span), header), TInt, span), span)
		];
	}

	function keyLiteral(id:Int, name:String, span:SourceSpan):TypedExpression
		return id == 0 ? stringLiteral(name, span) : intLiteral(id, span);

	function writeMemberKey(writer:TypedExpression, id:Int, name:String, span:SourceSpan):TypedStatement {
		var key = keyLiteral(id, name, span);
		return expressionStatement(id == 0 ? method(writer, "writeString", [key], TVoid, span)
			: jsonMode ? method(writer, "writeFieldKey", [key, stringLiteral(name, span)], TVoid, span)
			: method(writer, "writeInt", [key], TVoid, span), span);
	}

	function readMemberKey(reader:TypedExpression, named:Bool, span:SourceSpan,
			jsonRecord:Bool):Array<TypedStatement> {
		var readName = method(reader, "readString", [], TString, span);
		if (named)
			return [TVar(localNamed("__wire_name"), readName, span)];
		var isName = local(localNamed("__wire_is_name"), TBool, span),
			keyKind = jsonRecord ? local(localNamed("__wire_object"), TBool, span) : method(reader, "isString", [],
				TBool, span);
		return [
			TVar(localNamed("__wire_is_name"), keyKind, span),
			TVar(localNamed("__wire_name"),
				new TypedExpression(TConditional(isName, readName, stringLiteral("", span)),
				TString, span), span),
			TVar(localNamed("__wire_id"), new TypedExpression(TConditional(isName, intLiteral(0, span),
				method(reader, "readInt", [], TInt, span)), TInt, span), span)
		];
	}

	function matchesMemberKey(id:Int, name:String, span:SourceSpan):TypedExpression {
		var byName = new TypedExpression(TEqual(local(localNamed("__wire_name"), TString, span),
			stringLiteral(name, span)),
			TBool, span);
		if (id == 0)
			return byName;
		var byId = new TypedExpression(TEqual(local(localNamed("__wire_id"), TInt, span), intLiteral(id, span)),
			TBool, span);
		return new TypedExpression(TOr(byId, byName), TBool, span);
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
		return key.length + ":" + key;

	static function nominalKey(name:String):String
		return StringTools.replace(StringTools.replace(name, "_", "_u"), ".", "_d");

	static function validateWireMarker(annotations:Array<AstMetadata>):Void {
		for (metadata in annotations)
			if (metadata.name == "wire") {
				if (metadata.arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:wire does not accept arguments',
						metadata.span);
			}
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
		return switch [field.readAccess, field.writeAccess] {
			case [GetAccess, _], [_, SetAccess], [NeverAccess, _], [_, NeverAccess]: false;
			default: true;
		};

	/** Fails the decode with `WireFailure(Malformed(reason))`, which the decode's `Result` returns as its `Err`. */
	function malformed(reason:String, span:SourceSpan):TypedStatement
		return TThrow(new TypedExpression(TCall(StdlibNames.WIRE_FAILURE_MALFORMED, [stringLiteral(reason, span)]),
			classType(StdlibNames.WIRE_FAILURE), span), span);

	function classType(name:String):CompilerType
		return TInstance(NominalKind.Class, DeclarationId.of(name), []);

	function local(name:TypedLocal, type:CompilerType, span:SourceSpan):TypedExpression
		return new TypedExpression(TLocal(name), type, span);

	function intLiteral(value:Int, span:SourceSpan):TypedExpression
		return new TypedExpression(TIntLiteral(value), TInt, span);

	function stringLiteral(value:String, span:SourceSpan):TypedExpression
		return new TypedExpression(TStringLiteral(value), TString, span);

	function method(receiver:TypedExpression, name:String, arguments:Array<TypedExpression>, result:CompilerType,
			span:SourceSpan):TypedExpression
		return new TypedExpression(TMethodCall(receiver, receiverTypeName(receiver.type) + "." + name, arguments),
			result, span);

	function receiverTypeName(type:CompilerType):String
		return switch type {
			case TInstance(_, name, _): name.name;
			default: throw new InternalError('MessagePack method receiver must be a nominal class, got "$type"');
		};

	function expressionStatement(expression:TypedExpression, span:SourceSpan):TypedStatement
		return TExpression(expression, span);

	function fieldLocal(index:Int):TypedLocal
		return localNamed("__wire_field_" + index);

	function fieldSeenLocal(index:Int):TypedLocal
		return localNamed("__wire_field_seen_" + index);

	function enumParameterLocal(constructor:Int, field:Int):TypedLocal
		return localNamed('__wire_enum_${constructor}_$field');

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

	function generatedFunction(name:String, arguments:Array<TypedArgument>, result:CompilerType,
			statements:Array<TypedStatement>,
			request:WireCodecRequest, kind:String, type:CompilerType):TypedFunction {
		locals = [];
		return {
			name: name, role: ProviderFunction(type,
				ProviderOperations.detailed(jsonMode ? ProviderOperation.Json : ProviderOperation.Wire, kind)),
			origin: HelperRequests.subjectOrigin(type),
			originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
			typeArguments: null,
			owner: null,
			isStatic: true,
			isConstructor: false,
			arguments: arguments,
			result: result,
			statements: statements,
			cells: [],
			cellCaptures: [],
			span: request.span
		};
	}
}
