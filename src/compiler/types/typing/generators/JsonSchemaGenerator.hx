package compiler.types.typing.generators;

import compiler.core.Diagnostic.CompileError;
import compiler.core.JsonText;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Source.SourceSpan;
import compiler.doc.DeclarationComments;
import compiler.doc.Documentation;
import compiler.semantic.DeclarationReads;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.typing.AbstractUnits;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.HelperRequests.WireCodecRequest;
import compiler.types.typing.TypingSession;
import compiler.types.typing.generators.WireCodecGenerator.CodecFormat;
import compiler.types.typing.generators.WireCodecGenerator.WireConstraint;
import runtime.NumberText;
import runtime.ValueText;

/** The members of one JSON object being written, in order: each its name and its value's JSON text. */
private typedef JsonMembers = Array<{name:String, json:String}>;

/**
 * Makes `std.wire.JsonSchema.of<T>()`: the JSON Schema (draft 2020-12) of what `Json.encode` writes for a `T`. It asks the plain
 * JSON codec's generator (`WireCodecGenerator`) for the fields, constructors, names and payloads the codec is made of, so a
 * schema accepts what the codec writes and refuses the types it refuses. The helper returns the schema's text, a constant.
 */
@:access(compiler.types.typing.BodyTyper)
@:access(compiler.types.typing.ExpressionTyper)
@:access(compiler.types.typing.generators.WireCodecGenerator)
class JsonSchemaGenerator {
	static inline final NULL_SCHEMA = '{"type":"null"}';
	static inline final TITLE = "title";
	static inline final DESCRIPTION = "description";

	final session:TypingSession;
	final typer:BodyTyper;
	final codec:WireCodecGenerator;
	final classes:Map<String, TypedClass>;
	final enums:Map<String, TypedEnum>;
	final comments:DeclarationComments;

	function new(session:TypingSession, typer:BodyTyper, classes:Map<String, TypedClass>,
			enums:Map<String, TypedEnum>) {
		this.session = session;
		this.typer = typer;
		this.classes = classes;
		this.enums = enums;
		codec = new WireCodecGenerator(Json, "JsonSchema");
		comments = new DeclarationComments(session.env.written);
	}

	/** Makes the schema helpers requested and not in `generated` yet. */
	public static function generate(session:TypingSession, typer:BodyTyper, classes:Array<TypedClass>,
			enums:Array<TypedEnum>, generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requested = session.programOutput.requests.byKind().jsonSchemas;
		if (compiler.core.Maps.isEmpty(requested))
			return [];
		var pending = [
			for (key in requested.keys())
				if (!generated.exists(WireCodecGenerator.SCHEMA_PREFIX + key)) key
		];
		if (pending.length == 0)
			return [];
		std.Comparison.sort(pending);
		var generator = new JsonSchemaGenerator(session, typer, [for (entry in classes) entry.name => entry],
			[for (entry in enums) entry.name => entry]),
			result:Array<TypedFunction> = [];
		for (key in pending) {
			var request = requested.get(key);
			if (request == null)
				throw new InternalError('Missing JSON schema request "$key"');
			var name = WireCodecGenerator.SCHEMA_PREFIX + key,
				made = generator.helper(name, request);
			generated.set(name, made);
			result.push(made);
		}
		return result;
	}

	function helper(name:String, request:WireCodecRequest):TypedFunction {
		var type = request.type,
			span = codec.canonicalSpan(session, type, classes, enums),
			kept = session.keptHelper(name, span);
		if (kept != null)
			return kept;
		return session.typeHelper(name, () -> {
			var reads = session.declarations.reads;
			if (reads != null) {
				readSource(reads, span);
				WireCodecGenerator.readWireShape(session, reads, type, Json, new Map());
			}
			// Refuses what the codec refuses, a recursive type among them.
			codec.collectType(session, type, classes, enums, new Map(), new Map(), [], request.span);
			var text = object(schema(type, request.span)), b = codec.b;
			b.begin();
			var mark = b.markStmts();
			b.pushStmt(b.emitReturnId(codec.stringLiteral(text, span), span));
			var count = b.stmtStack.length - mark, start = b.commitStmts(mark);
			// The helper has no value of `type`, which the program may never make: its role names the type by its key alone, so
			// that nothing asks how the type is represented.
			var helper:TypedFunction = {
				name: name,
				role: ProviderFunction(TString,
					ProviderOperations.detailed(ProviderOperation.JsonSchema, WireCodecGenerator.typeKey(type))),
				origin: HelperRequests.subjectOrigin(type),
				originKind: compiler.types.TypedAst.FunctionOriginKind.Helper,
				typeArguments: null,
				owner: null,
				isStatic: true,
				isConstructor: false,
				arguments: [],
				result: TString,
				body: b.finishDirect(start, count),
				cells: [],
				cellCaptures: [],
				span: span
			};
			return helper;
		}, true);
	}

	/** The unit being made holds text of the file `span` is in, comments included. */
	static function readSource(reads:DeclarationReads, span:SourceSpan):Void
		if (span.file.origin.byteLength > 0)
			reads.read(Snapshot, span.file.path);

	/** The schema of `type` that also keeps `constraints`, which are about the value of a nullable one. */
	function constrained(type:CompilerType, constraints:Array<WireConstraint>, span:SourceSpan):JsonMembers
		return switch type {
			case TNullable(element) if (constraints.length > 0):
				nullable(constrained(element, constraints, span));
			default:
				schema(type, span).concat([for (entry in constraints) {name: entry.keyword, json: entry.json}]);
		};

	static function nullable(members:JsonMembers):JsonMembers
		return [{name: "anyOf", json: array([object(members), NULL_SCHEMA])}];

	function schema(type:CompilerType, span:SourceSpan):JsonMembers
		return switch type {
			case TInt, TInt64: typed("integer");
			case TFloat: typed("number");
			case TBool: typed("boolean");
			case TString: typed("string");
			case TBytes: typed("string").concat([{name: "contentEncoding", json: text("base64")}]);
			case TNullable(element): nullable(schema(element, span));
			case TArray(element):
				typed("array").concat([{name: "items", json: object(schema(element, span))}]);
			case TMap(key, value): mapSchema(key, value, span);
			case TAbstract(_, _, representation) if (WireCodecGenerator.isReadonlyView(type)):
				schema(representation, span);
			case TAbstract(name, _, representation):
				var declaration = session.declarations.abstracts.entryById(name.symbol),
					members = schema(representation, span),
					values = typer.closedEnumAbstractValues(type);
				if (values != null && values.length > 0)
					members.push({name: "enum", json: array(constants(values))});
				var quantity = AbstractUnits.quantityDescriptor(session, typer, type);
				if (quantity != null) {
					members.push({name: "x-dimension", json: text(quantity.dimension)});
					members.push({name: "x-unit", json: text(quantity.canonicalUnit)});
				}
				declaration == null ? members : describedType(members, declaration.name, declaration.span,
					declaration.metadata);
			case TAnonymous(_, _):
				var alias = documentedAlias(type),
					members = record(type, span, alias == null ? null : alias.name);
				alias == null ? members : describedType(titled(members, alias.name), alias.name, alias.span,
					alias.metadata);
			case TInstance(NominalKind.Class, name, _):
				var declaration = session.classDecls.getById(name.symbol);
				describedType(titled(record(type, span, name.name), declaration.name), declaration.name,
					declaration.span, declaration.metadata);
			case TInstance(NominalKind.Enum, name, _):
				WireCodecGenerator.isJsonValue(type) ? [] : enumSchema(type, name.name, span);
			default: throw new InternalError('No JSON schema for "$type"');
		};

	/** An object whose keys are the texts the codec writes for `key`. */
	function mapSchema(key:CompilerType, value:CompilerType, span:SourceSpan):JsonMembers {
		var members = typed("object");
		switch TypeRelations.abstractRepresentation(key) {
			case TInt:
				members.push({name: "propertyNames", json: '{"pattern":"^-?[0-9]+$$"}'});
			case TInstance(NominalKind.Enum, name, _):
				var cases = codec.wireEnumCases(codec.requiredEnum(enums, name.name, span), span),
					names = [for (entry in cases) text(entry.wireName)];
				members.push({name: "propertyNames", json: object([{name: "enum", json: array(names)}])});
			default:
				var values = typer.closedEnumAbstractValues(key);
				if (values != null && values.length > 0)
					members.push({
						name: "propertyNames",
						json: object([{name: "enum", json: array(constants(values))}])
					});
		}
		members.push({name: "additionalProperties", json: object(schema(value, span))});
		return members;
	}

	/** The object a record is written as, its fields described by the comments of the type `owner`, if any. */
	function record(type:CompilerType, span:SourceSpan, owner:Null<String>):JsonMembers {
		var properties:JsonMembers = [], required:Array<String> = [], declaration = switch type {
			case TInstance(NominalKind.Class, name, _): session.classDecls.getById(name.symbol);
			default: null;
		};
		for (entry in codec.recordFields(session, type, classes, span)) {
			var field = entry.field,
				constraints = withRangeConstraints(entry.constraints, field.metadata),
				value = constrained(field.type, constraints, field.span),
				source = declaration == null ? null : declaration.fields.find(other -> other.name == field.name),
				fallback = source == null ? null
					: WireCodecGenerator.literalDefault(session, source.initializer, field.type, typer);
			if (fallback != null)
				value.push({name: "default", json: fallback});
			properties.push({
				name: entry.wireName,
				json: object(owner == null ? value : describedMember(value, owner, field.name, field.span,
					field.metadata))
			});
			if (field.initializer == null && !WireCodecGenerator.isNullableType(field.type))
				required.push(entry.wireName);
		}
		return objectSchema(properties, required);
	}

	/** Appends `"minimum"` and `"maximum"` from typed `@:Range(min: ..., max: ...)` metadata when not already constrained. */
	function withRangeConstraints(existing:Array<WireConstraint>,
			metadata:Array<AstMetadata>):Array<WireConstraint> {
		if (metadata.length == 0)
			return existing;
		var typed = typer.expressionTyper.typedMetadata(metadata);
		if (typed.length == 0)
			return existing;
		var result:Null<Array<WireConstraint>> = null;
		var hasMin = existing.any(c -> c.keyword == "minimum"),
			hasMax = existing.any(c -> c.keyword == "maximum");
		for (annotation in typed) {
			if (annotation.name != "Range" && !annotation.name.endsWith(".Range"))
				continue;
			for (argument in annotation.arguments) {
				var keyword = argument.name == "min" ? "minimum" : argument.name == "max" ? "maximum" : null;
				if (keyword == null || (keyword == "minimum" && hasMin) || (keyword == "maximum" && hasMax))
					continue;
				var json:Null<String> = switch argument.value {
					case IntValue(v): ValueText.of(v);
					case FloatValue(v): WireCodecGenerator.floatJson(v);
					default: null;
				};
				if (json == null)
					continue;
				if (result == null)
					result = existing.copy();
				result.push({keyword: keyword, json: json});
				if (keyword == "minimum")
					hasMin = true;
				else
					hasMax = true;
			}
		}
		return result == null ? existing : result;
	}

	/**
	 * An enum as the codec writes it: an object naming the constructor, its payload an array under that name, or, with
	 * `@:wire(tag = ...)`, the payload's fields beside the tag. `@:wire(string)` writes the constructor's name, as a closed
	 * enum abstract of strings writes its value.
	 */
	function enumSchema(type:CompilerType, name:String, span:SourceSpan):JsonMembers {
		var source = session.enumDecls.required(name),
			style = WireCodecGenerator.enumStyle(source),
			tag = WireCodecGenerator.tagOf(style),
			wireCases = codec.wireEnumCases(codec.requiredEnum(enums, name, span), span),
			cases:Array<String> = [];
		if (style == Text) {
			var members = typed("string");
			members.push({name: "enum", json: array([for (entry in wireCases) text(entry.wireName)])});
			return describedType(titled(members, name), name, source.span, source.metadata);
		}
		for (entry in wireCases) {
			var properties:JsonMembers = [], required:Array<String> = [], items:Array<String> = [];
			if (tag != null) {
				properties.push({name: tag, json: object([{name: "const", json: text(entry.wireName)}])});
				required.push(tag);
			}
			for (field in codec.wirePayload(session, type, name, entry.index)) {
				var payload = field.type;
				if (payload == null)
					continue;
				var value = object(schema(payload, field.span));
				if (tag == null) {
					items.push(value);
					continue;
				}
				var fieldName = field.name ?? "";
				properties.push({name: fieldName, json: value});
				if (!WireCodecGenerator.isNullableType(payload))
					required.push(fieldName);
			}
			if (tag == null) {
				var payload = typed("array");
				if (items.length > 0) {
					payload.push({name: "prefixItems", json: array(items)});
					payload.push({name: "minItems", json: ValueText.of(items.length)});
				}
				payload.push({name: "maxItems", json: ValueText.of(items.length)});
				properties.push({name: entry.wireName, json: object(payload)});
				required.push(entry.wireName);
			}
			cases.push(object(describedMember(objectSchema(properties, required), name, entry.caseDecl.name,
				entry.caseDecl.span, entry.caseDecl.metadata)));
		}
		return describedType(titled([{name: "oneOf", json: array(cases)}], name), name, source.span, source.metadata);
	}

	/**
	 * The typedef whose comments describe the structure `type`, or null. A structure does not say which typedef named it, so of
	 * several with its fields only one annotated for the wire (`WireCodecGenerator.wireAlias`) is sure to be the one meant.
	 */
	function documentedAlias(type:CompilerType):Null<AstTypeAlias> {
		var fields = switch type {
			case TAnonymous(_, fields): fields;
			default: throw new InternalError("Expected a structural wire type");
		};
		var chosen = WireCodecGenerator.wireAlias(session, type);
		if (chosen == null || WireCodecGenerator.annotatedAlias(chosen))
			return chosen;
		for (alias in session.declarations.wireAliasCandidates([for (field in fields) field.name]))
			if (alias.name != chosen.name) {
				var same = try TypeRelations.equals(session.declarations.resolve(AstType.NamedType(alias.name),
					alias.span), type) catch (_:CompileError) false;
				if (same)
					return null;
			}
		return chosen;
	}

	static function titled(members:JsonMembers, name:String):JsonMembers {
		var shortName = simpleTypeName(name);
		if (shortName.isEmpty())
			return members;
		var result = members.filter(member -> member.name != TITLE);
		result.push({name: TITLE, json: text(shortName)});
		return result;
	}

	static function simpleTypeName(name:String):String {
		var split = name.splitOnceLast(".");
		return split == null ? name : split.after;
	}

	function describedType(members:JsonMembers, name:String, span:SourceSpan,
			metadata:Null<Array<AstMetadata>>):JsonMembers
		return described(members, comments.ofType(name, span, metadata), span);

	function describedMember(members:JsonMembers, owner:String, name:String, span:SourceSpan,
			metadata:Null<Array<AstMetadata>>):JsonMembers
		return described(members, comments.ofMember(owner, name, span, metadata), span);

	/** `members` with the prose of `comment`, of a declaration in the file of `span`, as their description, in place of one they have. */
	function described(members:JsonMembers, comment:Documentation, span:SourceSpan):JsonMembers {
		var reads = session.declarations.reads;
		if (reads != null)
			readSource(reads, span);
		var prose = DeclarationComments.prose(comment);
		if (prose.isEmpty())
			return members;
		var result = members.filter(member -> member.name != DESCRIPTION);
		result.push({name: DESCRIPTION, json: text(prose)});
		return result;
	}

	/** The distinct values of a closed enum abstract, whose keys `BodyTyper.closedEnumAbstractValues` gives, as JSON. */
	static function constants(values:Array<{name:String, key:String}>):Array<String> {
		var result:Array<String> = [];
		for (value in values) {
			var split = value.key.splitOnce(":"),
				raw = split == null ? value.key : split.after,
				json = switch (split == null ? "" : split.before) {
					case "string": text(raw);
					case "int64":
						var parts = raw.split(":"),
							high = NumberText.parseIntPrefix(parts[0]),
							low = NumberText.parseIntPrefix(parts[1]);
						if (high == null || low == null)
							throw new InternalError('Malformed enum abstract constant "${value.key}"');
						std.Int64.toStr(std.Int64.make(high, low));
					default: raw;
				};
			if (result.indexOf(json) < 0)
				result.push(json);
		}
		return result;
	}

	static function objectSchema(properties:JsonMembers, required:Array<String>):JsonMembers {
		var members = typed("object");
		members.push({name: "properties", json: object(properties)});
		if (required.length > 0)
			members.push({name: "required", json: array([for (name in required) text(name)])});
		members.push({name: "additionalProperties", json: "false"});
		return members;
	}

	static function typed(name:String):JsonMembers
		return [{name: "type", json: text(name)}];

	static function object(members:JsonMembers):String
		return "{" + [for (member in members) text(member.name) + ":" + member.json].join(",") + "}";

	static function array(items:Array<String>):String
		return "[" + items.join(",") + "]";

	static function text(value:String):String
		return JsonText.quote(value);
}
