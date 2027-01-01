package haxeon.plugins;

import std.Comparison;
import std.collections.ReadonlyArray;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch.ServiceMethodInfo;

/** Options for generating a typed virtual plugin SDK facade from `@:service` `ServiceMethodInfo` entries. */
typedef PluginSdkOptions = {
	/** Package name for the generated module (for example `"materia"`). */
	final packageName:String;

	/** Class name for the generated facade (for example `"ExtensionHost"`). */
	final className:String;

	/** Optional `API_VERSION` inline constant to emit on the generated class. */
	final ?apiVersion:Int;

	/** Whether to also emit a generic `callService(method, argsJson)` escape hatch (defaults to `true`). */
	final ?includeGenericCall:Bool;

	/** Optional extra static member declarations appended inside the generated class body. */
	final ?extraMembers:ReadonlyArray<String>;

	/** Optional dot/prefix stripped from method names when deriving Haxeon method identifiers (wire RPC names stay unchanged). */
	final ?methodPrefix:String;
}

/** One generated typed virtual SDK module for a dotted RPC domain (for example `"cad"` -> `materia/domains/Cad.hx`). */
struct PluginDomainSdkModule {
	/** Dotted domain prefix (for example `"cad"`). */
	public final domain:String;

	/** Generated Haxeon class name (for example `"Cad"`). */
	public final className:String;

	/** Virtual module path (for example `"materia/domains/Cad.hx"`). */
	public final virtualPath:String;

	/** Generated Haxeon virtual module source. */
	public final source:String;
}

private enum EnumWireStyle {
	StringEnum;
	ExternalTag;
	InternalTag(tagField:String);
}

private typedef EnumCaseField = {
	final name:String;
	final wireName:String;
	final type:SchemaType;
	final required:Bool;
}

private typedef EnumCaseSpec = {
	final ctorName:String;
	final wireName:String;
	final fields:Array<EnumCaseField>;
}

private typedef CodecState = {
	final enumEncoders:Map<String, Bool>;
	final enumDecoders:Map<String, Bool>;
	final helperLines:Array<String>;
}

private typedef DeclState = {
	final typeDecls:Array<String>;
	final declaredNames:Map<String, Bool>;
	final declaredSchemas:Map<String, String>;
}

private enum SchemaType {
	TStr;
	TBool;
	TInt;
	TFloat;
	TVoid;
	TRaw;
	TNullable(inner:SchemaType);
	TArray(item:SchemaType);
	TObject(typeName:String, fields:Array<{name:String, type:SchemaType, required:Bool}>);
	TEnum(typeName:String, style:EnumWireStyle, cases:Array<EnumCaseSpec>);
}

/**
	Generates a typed Haxeon virtual SDK module directly from `ServiceDispatch.of<HostService>(...)` metadata,
	supporting primitives, `Null<T>`, `Array<T>`, typed record `typedef`s, and `enum` declarations (string enums,
	default external-tag enums, and `@:wire(tag = "...")` internal-tag enums) while keeping plugin-side signatures
	in lockstep with `@:service` host interfaces.
 **/
class PluginSdkGenerator {
	/** Generates Haxeon source for a typed plugin facade calling `methods` via `haxeon.PluginRpc`. */
	public static function generate(options:PluginSdkOptions, methods:ReadonlyArray<ServiceMethodInfo>):String {
		var lines:Array<String> = [];
		var decls:DeclState = {
			typeDecls: [],
			declaredNames: reservedTypeNames(options.className),
			declaredSchemas: Map()
		};
		var codecState:CodecState = {
			enumEncoders: Map(),
			enumDecoders: Map(),
			helperLines: []
		};
		var needsJsonHelpers = false;

		if (!options.packageName.isEmpty())
			lines.push('package ${options.packageName};');
		lines.push("import haxeon.PluginRpc;");
		lines.push("import std.json.Json;");
		lines.push("import std.json.JsonField;");
		lines.push("import std.json.JsonObject;");
		lines.push("import std.json.JsonValue;");

		var methodLines:Array<String> = [];
		var usedMethodNames = Map<String, Bool>();
		if (options.includeGenericCall != false)
			usedMethodNames.set("callService", true);
		for (method in methods) {
			var rawMethodIdent = deriveMethodIdentifier(method.name, options.methodPrefix);
			var methodIdent = claimMethodName(rawMethodIdent, usedMethodNames);
			var pascalMethod = toPascalCase(methodIdent);
			var params = extractParameters(method.inputSchema, pascalMethod, decls);
			var retType = parseSchema(method.outputSchema, '${pascalMethod}Result', decls);

			var sigParams:Array<String> = [];
			var fieldExprs:Array<String> = [];
			for (p in params) {
				var wireKey = escapeStringLiteral(p.name);
				if (p.required) {
					sigParams.push('${p.name}:${haxeTypeOf(p.type)}');
					fieldExprs.push('JsonField("$wireKey", ${encodeExpr(p.type, p.name, codecState, 0)})');
				} else {
					var baseType = unwrapNullable(p.type);
					sigParams.push('?${p.name}:${haxeTypeOf(baseType)}');
					fieldExprs.push('JsonField("$wireKey", ${p.name} == null ? JsonValue.Null : ${encodeExpr(baseType, p.name, codecState, 0)})');
				}
				if (usesComplexCodec(p.type))
					needsJsonHelpers = true;
			}
			var payloadExpr = params.length == 0
				? '"{}"'
				: 'Json.print(JsonValue.Object(JsonObject.of([${fieldExprs.join(", ")}])))';
			var methodWireName = escapeStringLiteral(method.name);

			switch retType {
				case TVoid:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Void { _ = PluginRpc.invoke("$methodWireName", $payloadExpr); }');
				case TStr:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):String return PluginRpc.invokeString("$methodWireName", $payloadExpr);');
				case TBool:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Bool return PluginRpc.invokeBool("$methodWireName", $payloadExpr);');
				case TInt:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Int return PluginRpc.invokeInt("$methodWireName", $payloadExpr);');
				case TFloat:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):Float return PluginRpc.invokeFloat("$methodWireName", $payloadExpr);');
				case TRaw:
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):String return PluginRpc.invoke("$methodWireName", $payloadExpr);');
				default:
					needsJsonHelpers = true;
					var retHaxe = haxeTypeOf(retType);
					var decoded = decodeExpr(retType, "parsed", codecState, 0);
					methodLines.push('  public static function $methodIdent(${sigParams.join(", ")}):$retHaxe {');
					methodLines.push('    final raw = PluginRpc.invoke("$methodWireName", $payloadExpr);');
					methodLines.push('    final parsed = __parseJson(raw);');
					methodLines.push('    return $decoded;');
					methodLines.push('  }');
			}
		}

		for (decl in decls.typeDecls)
			lines.push(decl);

		lines.push('class ${options.className} {');
		if (options.apiVersion != null)
			lines.push('  public static inline final API_VERSION = ${options.apiVersion};');
		for (line in methodLines)
			lines.push(line);

		if (options.includeGenericCall != false) {
			lines.push('  public static function callService(method:String, argsJson:String = "{}"):String return PluginRpc.invoke(method, argsJson);');
		}
		if (options.extraMembers != null) {
			for (extra in options.extraMembers)
				lines.push(extra);
		}
		for (helper in codecState.helperLines)
			lines.push(helper);
		if (needsJsonHelpers) {
			lines.push('  static function __parseJson(raw:String):JsonValue return switch Json.parse(raw) { case Ok(v): v; case Err(_): JsonValue.Text(raw); };');
			lines.push('  static function __asString(v:JsonValue):String return switch v { case Text(s): s; case Null: ""; default: Json.print(v); };');
			lines.push('  static function __asBool(v:JsonValue):Bool return switch v { case Bool(b): b; default: false; };');
			lines.push('  static function __asInt(v:JsonValue):Int return switch v { case Integer(i): i.toInt(); case Number(n): Math.round(n); default: 0; };');
			lines.push('  static function __asFloat(v:JsonValue):Float return switch v { case Number(n): n; case Integer(i): i.toFloat(); default: 0.0; };');
			lines.push('  static function __asArray(v:JsonValue):Array<JsonValue> return switch v { case List(items): items; default: []; };');
			lines.push('  static function __at(items:Array<JsonValue>, index:Int):JsonValue return index >= 0 && index < items.length ? items[index] : JsonValue.Null;');
			lines.push('  static function __field(v:JsonValue, key:String):JsonValue { final obj = v.asObject(); return obj == null ? JsonValue.Null : (obj.field(key) ?? JsonValue.Null); }');
		}
		lines.push("}");
		return lines.join("\n") + "\n";
	}

	/**
		Groups dotted `methods` (`"<domain>.<op>"`) by domain prefix and generates one typed virtual SDK module per domain
		(for example `packageName = "materia.domains"` produces `materia/domains/Cad.hx` with `class Cad`).
		Methods without a dotted domain prefix are ignored.
	 **/
	public static function generateDomainModules(packageName:String, methods:ReadonlyArray<ServiceMethodInfo>,
			?apiVersion:Int):Array<PluginDomainSdkModule> {
		var grouped = Map<String, Array<ServiceMethodInfo>>();
		var domains:Array<String> = [];
		for (method in methods) {
			var split = method.name.splitOnce(".");
			if (split == null || split.before.isEmpty() || split.after.isEmpty())
				continue;
			var domain = split.before;
			var bucket = grouped.get(domain);
			if (bucket == null) {
				bucket = [];
				grouped.set(domain, bucket);
				domains.push(domain);
			}
			bucket.push(method);
		}
		Comparison.sort(domains);

		var normalizedPkg = packageName.trim();
		var pkgPath = normalizedPkg.replace(".", "/");
		var usedClassNames = Map<String, Bool>();
		var modules:Array<PluginDomainSdkModule> = [];
		for (domain in domains) {
			var domainMethods = grouped.get(domain);
			if (domainMethods == null || domainMethods.length == 0)
				continue;
			var className = claimDomainClassName(domain, usedClassNames);
			var virtualPath = normalizedPkg.isEmpty() ? '$className.hx' : '$pkgPath/$className.hx';
			var source = generate({
				packageName: normalizedPkg,
				className: className,
				apiVersion: apiVersion,
				includeGenericCall: false,
				methodPrefix: '$domain.'
			}, domainMethods);
			modules.push(PluginDomainSdkModule(domain, className, virtualPath, source));
		}
		return modules;
	}

	static function extractParameters(schema:JsonValue, methodHint:String, decls:DeclState):Array<{
		name:String,
		type:SchemaType,
		required:Bool
	}> {
		var obj = schema.asObject();
		if (obj == null)
			return [];
		var props = obj.field("properties")?.asObject();
		if (props == null)
			return [];
		var reqSet = readRequiredSet(obj);
		var out:Array<{name:String, type:SchemaType, required:Bool}> = [];
		for (field in props) {
			var hint = '${methodHint}${toPascalCase(field.name)}Input';
			var parsed = parseSchema(field.value, hint, decls);
			var isRequired = reqSet.exists(field.name) && !isNullable(parsed);
			out.push({name: field.name, type: parsed, required: isRequired});
		}
		return out;
	}

	static function parseSchema(schema:JsonValue, typeHint:String, decls:DeclState):SchemaType {
		var obj = schema.asObject();
		if (obj == null)
			return TRaw;

		var preferredName = titleToTypeName(obj.string("title"));
		var effectiveHint = preferredName ?? typeHint;

		// Handle anyOf / oneOf nullable union: e.g. [{"type":"string"}, {"type":"null"}]
		var anyOf = obj.array("anyOf");
		var oneOf = obj.array("oneOf");
		var variants = anyOf ?? oneOf;
		if (variants != null && variants.length == 2) {
			var nonNull:Null<JsonValue> = null;
			var hasNull = false;
			for (variant in variants) {
				if (variant.asObject()?.string("type") == "null")
					hasNull = true;
				else
					nonNull = variant;
			}
			if (hasNull && nonNull != null) {
				var inner = parseSchema(nonNull, effectiveHint, decls);
				return isNullable(inner) ? inner : TNullable(inner);
			}
		}

		// Handle tagged enum unions emitted as `oneOf` of object variants (internal-tag or external-tag).
		if (oneOf != null && oneOf.length > 0) {
			var parsedEnum = tryParseTaggedEnum(oneOf, preferredName, typeHint, decls);
			if (parsedEnum != null)
				return parsedEnum;
		}

		// Handle type: ["string", "null"]
		var typeField = obj.field("type");
		if (typeField != null) {
			switch typeField {
				case List(types):
					var hasNull = false;
					var primary:Null<String> = null;
					for (t in types) {
						var name = t.asText();
						if (name == "null")
							hasNull = true;
						else if (name != null)
							primary = name;
					}
					if (hasNull && primary != null) {
						var inner = parseNamedType(primary, obj, preferredName, typeHint, decls);
						return isNullable(inner) ? inner : TNullable(inner);
					}
					if (primary != null)
						return parseNamedType(primary, obj, preferredName, typeHint, decls);
				case Text(name):
					return parseNamedType(name, obj, preferredName, typeHint, decls);
				default:
			}
		}
		return TRaw;
	}

	static function parseNamedType(kind:String, obj:JsonObject, preferredName:Null<String>, typeHint:String,
			decls:DeclState):SchemaType {
		return switch kind {
			case "string":
				var enumValues = obj.array("enum");
				if (enumValues != null && enumValues.length > 0) {
					var parsedEnum = tryParseStringEnum(enumValues, preferredName, typeHint, decls);
					if (parsedEnum != null)
						return parsedEnum;
				}
				TStr;
			case "boolean": TBool;
			case "integer": TInt;
			case "number": TFloat;
			case "null": TVoid;
			case "array":
				var itemsSchema = obj.field("items");
				var itemType = itemsSchema != null
					? parseSchema(itemsSchema, '${typeHint}Item', decls)
					: TRaw;
				TArray(itemType);
			case "object":
				var props = obj.field("properties")?.asObject();
				if (props == null)
					return TRaw;
				var reqSet = readRequiredSet(obj);
				var fieldPrefix = preferredName ?? typeHint;
				var fields:Array<{name:String, type:SchemaType, required:Bool}> = [];
				for (field in props) {
					var fieldType = parseSchema(field.value, '${fieldPrefix}${toPascalCase(field.name)}', decls);
					var isReq = reqSet.exists(field.name) && !isNullable(fieldType);
					fields.push({name: field.name, type: fieldType, required: isReq});
				}
				if (fields.length == 0)
					return TRaw;
				var fieldDecls:Array<String> = [];
				for (f in fields) {
					var fType = f.required ? haxeTypeOf(f.type) : 'Null<${haxeTypeOf(unwrapNullable(f.type))}>';
					fieldDecls.push('  final ${f.name}:$fType;');
				}
				var body = fieldDecls.join("\n");
				var canonicalSig = 'typedef {\n$body\n}';
				var claimed = claimOrReuseTypeName(preferredName, typeHint, canonicalSig, decls);
				if (claimed.isNew)
					decls.typeDecls.push('typedef ${claimed.name} = {\n$body\n}');
				TObject(claimed.name, fields);
			default: TRaw;
		};
	}

	static function tryParseStringEnum(values:Array<JsonValue>, preferredName:Null<String>, typeHint:String,
			decls:DeclState):Null<SchemaType> {
		var wireNames:Array<String> = [];
		var seenWire = Map<String, Bool>();
		for (item in values) {
			var text = item.asText();
			if (text == null || seenWire.exists(text))
				return null;
			seenWire.set(text, true);
			wireNames.push(text);
		}
		if (wireNames.length == 0)
			return null;
		var usedCtors = Map<String, Bool>();
		var cases:Array<EnumCaseSpec> = [];
		for (wireName in wireNames) {
			cases.push({
				ctorName: toConstructorName(wireName, usedCtors),
				wireName: wireName,
				fields: []
			});
		}
		var canonicalSig = enumCanonicalSignature(StringEnum, cases);
		var claimed = claimOrReuseTypeName(preferredName, typeHint, canonicalSig, decls);
		if (claimed.isNew)
			emitEnumDeclaration(claimed.name, cases, decls.typeDecls);
		return TEnum(claimed.name, StringEnum, cases);
	}

	static function tryParseTaggedEnum(variants:Array<JsonValue>, preferredName:Null<String>, typeHint:String,
			decls:DeclState):Null<SchemaType> {
		var variantObjs:Array<{obj:JsonObject, props:JsonObject}> = [];
		for (variant in variants) {
			var vObj = variant.asObject();
			if (vObj == null || vObj.string("type") != "object")
				return null;
			var props = vObj.field("properties")?.asObject();
			if (props == null)
				return null;
			variantObjs.push({obj: vObj, props: props});
		}
		if (variantObjs.length == 0)
			return null;

		var internalTagField = detectInternalTagField(variantObjs);
		if (internalTagField != null)
			return parseInternalTagEnum(variantObjs, internalTagField, preferredName, typeHint, decls);

		var externalCases = detectExternalTagCases(variantObjs);
		if (externalCases != null)
			return parseExternalTagEnum(externalCases, preferredName, typeHint, decls);

		return null;
	}

	static function detectInternalTagField(variants:Array<{obj:JsonObject, props:JsonObject}>):Null<String> {
		var candidates:Array<String> = [];
		for (prop in variants[0].props) {
			if (prop.value.asObject()?.string("const") != null)
				candidates.push(prop.name);
		}
		var valid:Array<String> = [];
		for (candidate in candidates) {
			var seen = Map<String, Bool>();
			var allMatch = true;
			for (variant in variants) {
				var constVal = variant.props.field(candidate)?.asObject()?.string("const");
				if (constVal == null || seen.exists(constVal)) {
					allMatch = false;
					break;
				}
				seen.set(constVal, true);
			}
			if (allMatch)
				valid.push(candidate);
		}
		if (valid.length == 0)
			return null;
		for (preferred in ["kind", "type", "tag"]) {
			if (valid.indexOf(preferred) >= 0)
				return preferred;
		}
		return valid[0];
	}

	static function parseInternalTagEnum(variants:Array<{obj:JsonObject, props:JsonObject}>, tagField:String,
			preferredName:Null<String>, typeHint:String, decls:DeclState):SchemaType {
		var basePrefix = preferredName ?? typeHint;
		var usedCtors = Map<String, Bool>();
		var cases:Array<EnumCaseSpec> = [];
		for (variant in variants) {
			var wireName = variant.props.field(tagField)?.asObject()?.string("const") ?? "";
			var ctorName = toConstructorName(wireName, usedCtors);
			var reqSet = readRequiredSet(variant.obj);
			var fields:Array<EnumCaseField> = [];
			var usedFieldNames = Map<String, Bool>();
			for (prop in variant.props) {
				if (prop.name == tagField)
					continue;
				var fieldHint = '${basePrefix}${ctorName}${toPascalCase(prop.name)}';
				var fieldType = parseSchema(prop.value, fieldHint, decls);
				var isReq = reqSet.exists(prop.name) && !isNullable(fieldType);
				var safeName = claimFieldName(sanitizeLocalIdentifier(prop.name), usedFieldNames);
				fields.push({
					name: safeName,
					wireName: prop.name,
					type: fieldType,
					required: isReq
				});
			}
			cases.push({ctorName: ctorName, wireName: wireName, fields: fields});
		}
		var style = InternalTag(tagField);
		var canonicalSig = enumCanonicalSignature(style, cases);
		var claimed = claimOrReuseTypeName(preferredName, typeHint, canonicalSig, decls);
		if (claimed.isNew)
			emitEnumDeclaration(claimed.name, cases, decls.typeDecls);
		return TEnum(claimed.name, style, cases);
	}

	static function detectExternalTagCases(variants:Array<{obj:JsonObject, props:JsonObject}>):Null<Array<{
		wireName:String,
		payload:JsonObject
	}>> {
		var out:Array<{wireName:String, payload:JsonObject}> = [];
		var seenWire = Map<String, Bool>();
		for (variant in variants) {
			var count = 0;
			var singleName = "";
			var singleVal:Null<JsonValue> = null;
			for (prop in variant.props) {
				count++;
				singleName = prop.name;
				singleVal = prop.value;
			}
			if (count != 1 || singleVal == null || seenWire.exists(singleName))
				return null;
			var payloadObj = singleVal.asObject();
			if (payloadObj == null || payloadObj.string("type") != "array")
				return null;
			seenWire.set(singleName, true);
			out.push({wireName: singleName, payload: payloadObj});
		}
		return out.length > 0 ? out : null;
	}

	static function parseExternalTagEnum(rawCases:Array<{wireName:String, payload:JsonObject}>,
			preferredName:Null<String>, typeHint:String, decls:DeclState):SchemaType {
		var basePrefix = preferredName ?? typeHint;
		var usedCtors = Map<String, Bool>();
		var cases:Array<EnumCaseSpec> = [];
		for (entry in rawCases) {
			var ctorName = toConstructorName(entry.wireName, usedCtors);
			var fields:Array<EnumCaseField> = [];
			var prefixItems = entry.payload.array("prefixItems");
			if (prefixItems != null) {
				for (i => itemSchema in prefixItems) {
					var paramType = parseSchema(itemSchema, '${basePrefix}${ctorName}Arg$i', decls);
					fields.push({
						name: 'v$i',
						wireName: '$i',
						type: paramType,
						required: !isNullable(paramType)
					});
				}
			}
			cases.push({ctorName: ctorName, wireName: entry.wireName, fields: fields});
		}
		var canonicalSig = enumCanonicalSignature(ExternalTag, cases);
		var claimed = claimOrReuseTypeName(preferredName, typeHint, canonicalSig, decls);
		if (claimed.isNew)
			emitEnumDeclaration(claimed.name, cases, decls.typeDecls);
		return TEnum(claimed.name, ExternalTag, cases);
	}

	static function enumCanonicalSignature(style:EnumWireStyle, cases:Array<EnumCaseSpec>):String {
		var styleTag = switch style {
			case StringEnum: "string";
			case ExternalTag: "external";
			case InternalTag(tagField): 'internal:${escapeStringLiteral(tagField)}';
		};
		var parts:Array<String> = [];
		for (c in cases) {
			var wire = escapeStringLiteral(c.wireName);
			if (c.fields.length == 0) {
				parts.push('  ${c.ctorName}="$wire";');
			} else {
				var params:Array<String> = [];
				for (f in c.fields) {
					var fType = f.required ? haxeTypeOf(f.type) : 'Null<${haxeTypeOf(unwrapNullable(f.type))}>';
					params.push('${f.name}="${escapeStringLiteral(f.wireName)}":$fType');
				}
				parts.push('  ${c.ctorName}="$wire"(${params.join(", ")});');
			}
		}
		return 'enum:$styleTag {\n${parts.join("\n")}\n}';
	}

	static function emitEnumDeclaration(typeName:String, cases:Array<EnumCaseSpec>, typeDecls:Array<String>):Void {
		var body:Array<String> = [];
		for (c in cases) {
			if (c.fields.length == 0) {
				body.push('  ${c.ctorName};');
			} else {
				var params:Array<String> = [];
				for (f in c.fields) {
					var fType = f.required ? haxeTypeOf(f.type) : 'Null<${haxeTypeOf(unwrapNullable(f.type))}>';
					params.push('${f.name}:$fType');
				}
				body.push('  ${c.ctorName}(${params.join(", ")});');
			}
		}
		typeDecls.push('enum $typeName {\n${body.join("\n")}\n}');
	}

	static function haxeTypeOf(t:SchemaType):String {
		return switch t {
			case TStr, TRaw: "String";
			case TBool: "Bool";
			case TInt: "Int";
			case TFloat: "Float";
			case TVoid: "Void";
			case TNullable(inner): 'Null<${haxeTypeOf(inner)}>';
			case TArray(item): 'Array<${haxeTypeOf(item)}>';
			case TObject(name, _): name;
			case TEnum(name, _, _): name;
		};
	}

	static function isNullable(t:SchemaType):Bool {
		return switch t {
			case TNullable(_): true;
			default: false;
		};
	}

	static function unwrapNullable(t:SchemaType):SchemaType {
		return switch t {
			case TNullable(inner): inner;
			default: t;
		};
	}

	static function encodeExpr(t:SchemaType, expr:String, state:CodecState, depth:Int):String {
		return switch t {
			case TStr, TRaw: 'JsonValue.Text($expr)';
			case TBool: 'JsonValue.Bool($expr)';
			case TInt: 'JsonValue.Integer(std.Int64.ofInt($expr))';
			case TFloat: 'JsonValue.Number($expr)';
			case TVoid: "JsonValue.Null";
			case TNullable(inner):
				'($expr == null ? JsonValue.Null : ${encodeExpr(inner, expr, state, depth)})';
			case TArray(item):
				var el = '__el$depth';
				'JsonValue.List([for ($el in $expr) ${encodeExpr(item, el, state, depth + 1)}])';
			case TObject(_, fields):
				var parts:Array<String> = [];
				for (f in fields) {
					var access = '$expr.${f.name}';
					var wireKey = escapeStringLiteral(f.name);
					if (f.required) {
						parts.push('JsonField("$wireKey", ${encodeExpr(f.type, access, state, depth)})');
					} else {
						var inner = unwrapNullable(f.type);
						parts.push('JsonField("$wireKey", $access == null ? JsonValue.Null : ${encodeExpr(inner, access, state, depth)})');
					}
				}
				'JsonValue.Object(JsonObject.of([${parts.join(", ")}]))';
			case TEnum(name, style, cases):
				ensureEnumEncoder(name, style, cases, state);
				'__encode_$name($expr)';
		};
	}

	static function ensureEnumEncoder(typeName:String, style:EnumWireStyle, cases:Array<EnumCaseSpec>,
			state:CodecState):Void {
		if (state.enumEncoders.exists(typeName))
			return;
		state.enumEncoders.set(typeName, true);
		var fnLines:Array<String> = [];
		fnLines.push('  static function __encode_$typeName(v:$typeName):JsonValue {');
		fnLines.push('    return switch v {');
		for (c in cases) {
			var wireLiteral = escapeStringLiteral(c.wireName);
			var pattern = c.fields.length == 0
				? c.ctorName
				: '${c.ctorName}(${[for (f in c.fields) f.name].join(", ")})';
			switch style {
				case StringEnum:
					fnLines.push('      case $pattern: JsonValue.Text("$wireLiteral");');
				case ExternalTag:
					var encodedItems:Array<String> = [];
					for (f in c.fields) {
						if (f.required) {
							encodedItems.push(encodeExpr(f.type, f.name, state, 0));
						} else {
							var inner = unwrapNullable(f.type);
							encodedItems.push('(${f.name} == null ? JsonValue.Null : ${encodeExpr(inner, f.name, state, 0)})');
						}
					}
					fnLines.push('      case $pattern: JsonValue.Object(JsonObject.of([JsonField("$wireLiteral", JsonValue.List([${encodedItems.join(", ")}]))]));');
				case InternalTag(tagField):
					var tagLiteral = escapeStringLiteral(tagField);
					var parts:Array<String> = ['JsonField("$tagLiteral", JsonValue.Text("$wireLiteral"))'];
					for (f in c.fields) {
						var keyLiteral = escapeStringLiteral(f.wireName);
						if (f.required) {
							parts.push('JsonField("$keyLiteral", ${encodeExpr(f.type, f.name, state, 0)})');
						} else {
							var inner = unwrapNullable(f.type);
							parts.push('JsonField("$keyLiteral", ${f.name} == null ? JsonValue.Null : ${encodeExpr(inner, f.name, state, 0)})');
						}
					}
					fnLines.push('      case $pattern: JsonValue.Object(JsonObject.of([${parts.join(", ")}]));');
			}
		}
		fnLines.push('    };');
		fnLines.push('  }');
		for (line in fnLines)
			state.helperLines.push(line);
	}

	static function decodeExpr(t:SchemaType, expr:String, state:CodecState, depth:Int):String {
		return switch t {
			case TStr, TRaw: '__asString($expr)';
			case TBool: '__asBool($expr)';
			case TInt: '__asInt($expr)';
			case TFloat: '__asFloat($expr)';
			case TVoid: "null";
			case TNullable(inner):
				'(switch $expr { case Null: null; default: ${decodeExpr(inner, expr, state, depth)}; })';
			case TArray(item):
				var el = '__el$depth';
				'[for ($el in __asArray($expr)) ${decodeExpr(item, el, state, depth + 1)}]';
			case TObject(name, fields):
				var assigns:Array<String> = [];
				for (f in fields) {
					var wireKey = escapeStringLiteral(f.name);
					var fieldExpr = '__field($expr, "$wireKey")';
					var decodedField = f.required
						? decodeExpr(f.type, fieldExpr, state, depth)
						: decodeExpr(TNullable(unwrapNullable(f.type)), fieldExpr, state, depth);
					assigns.push('${f.name}: $decodedField');
				}
				'({${assigns.join(", ")}}:$name)';
			case TEnum(name, style, cases):
				ensureEnumDecoder(name, style, cases, state);
				'__decode_$name($expr)';
		};
	}

	static function ensureEnumDecoder(typeName:String, style:EnumWireStyle, cases:Array<EnumCaseSpec>,
			state:CodecState):Void {
		if (state.enumDecoders.exists(typeName))
			return;
		state.enumDecoders.set(typeName, true);
		var fnLines:Array<String> = [];
		fnLines.push('  static function __decode_$typeName(v:JsonValue):$typeName {');
		switch style {
			case StringEnum:
				fnLines.push('    final __tag = __asString(v);');
				fnLines.push('    return switch __tag {');
				for (c in cases) {
					var wireLiteral = escapeStringLiteral(c.wireName);
					fnLines.push('      case "$wireLiteral": $typeName.${c.ctorName};');
				}
				fnLines.push('      default: throw Exception("Unknown $typeName variant: " + __tag);');
				fnLines.push('    };');
			case ExternalTag:
				fnLines.push('    final __obj = v.asObject();');
				fnLines.push('    if (__obj == null) throw Exception("Expected JSON object for $typeName");');
				fnLines.push('    for (__entry in __obj) {');
				fnLines.push('      final __args = __asArray(__entry.value);');
				fnLines.push('      return switch __entry.name {');
				for (c in cases) {
					var wireLiteral = escapeStringLiteral(c.wireName);
					if (c.fields.length == 0) {
						fnLines.push('        case "$wireLiteral": $typeName.${c.ctorName};');
					} else {
						var decodedArgs:Array<String> = [];
						for (i => f in c.fields) {
							var slotExpr = '__at(__args, $i)';
							var argType = f.required ? f.type : TNullable(unwrapNullable(f.type));
							decodedArgs.push(decodeExpr(argType, slotExpr, state, 0));
						}
						fnLines.push('        case "$wireLiteral": $typeName.${c.ctorName}(${decodedArgs.join(", ")});');
					}
				}
				fnLines.push('        default: throw Exception("Unknown $typeName variant: " + __entry.name);');
				fnLines.push('      };');
				fnLines.push('    }');
				fnLines.push('    throw Exception("Empty JSON object for $typeName");');
			case InternalTag(tagField):
				var tagLiteral = escapeStringLiteral(tagField);
				fnLines.push('    final __tag = __asString(__field(v, "$tagLiteral"));');
				fnLines.push('    return switch __tag {');
				for (c in cases) {
					var wireLiteral = escapeStringLiteral(c.wireName);
					if (c.fields.length == 0) {
						fnLines.push('      case "$wireLiteral": $typeName.${c.ctorName};');
					} else {
						var decodedArgs:Array<String> = [];
						for (f in c.fields) {
							var keyLiteral = escapeStringLiteral(f.wireName);
							var fieldExpr = '__field(v, "$keyLiteral")';
							var fieldType = f.required ? f.type : TNullable(unwrapNullable(f.type));
							decodedArgs.push(decodeExpr(fieldType, fieldExpr, state, 0));
						}
						fnLines.push('      case "$wireLiteral": $typeName.${c.ctorName}(${decodedArgs.join(", ")});');
					}
				}
				fnLines.push('      default: throw Exception("Unknown $typeName variant: " + __tag);');
				fnLines.push('    };');
		}
		fnLines.push('  }');
		for (line in fnLines)
			state.helperLines.push(line);
	}

	static function usesComplexCodec(t:SchemaType):Bool {
		return switch t {
			case TNullable(_), TArray(_), TObject(_, _), TEnum(_, _, _): true;
			default: false;
		};
	}

	static function readRequiredSet(obj:JsonObject):Map<String, Bool> {
		var set = Map<String, Bool>();
		var req = obj.array("required");
		if (req != null) {
			for (item in req) {
				var name = item.asText();
				if (name != null)
					set.set(name, true);
			}
		}
		return set;
	}

	static function reservedTypeNames(className:String):Map<String, Bool> {
		var used = Map<String, Bool>();
		for (name in [
			className,
			"PluginRpc",
			"Json",
			"JsonField",
			"JsonObject",
			"JsonValue",
			"String",
			"Int",
			"Float",
			"Bool",
			"Void",
			"Array",
			"Null",
			"Dynamic",
			"Exception",
			"Math"
		]) {
			if (!name.isEmpty())
				used.set(name, true);
		}
		return used;
	}

	static function titleToTypeName(raw:Null<String>):Null<String> {
		if (raw == null)
			return null;
		var trimmed = raw.trim();
		if (trimmed.isEmpty())
			return null;
		var afterDot = trimmed.splitOnceLast(".")?.after ?? trimmed;
		var hasAlphaNum = false;
		for (cp in afterDot.codePoints()) {
			if ((cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122) || (cp >= 48 && cp <= 57)) {
				hasAlphaNum = true;
				break;
			}
		}
		if (!hasAlphaNum)
			return null;
		var candidate = isValidConstructorIdent(afterDot) ? afterDot : toPascalCase(afterDot);
		var firstCode = firstCodePoint(candidate);
		if (firstCode == null || !isAsciiUpper(firstCode))
			candidate = 'Type$candidate';
		return candidate;
	}

	static function claimOrReuseTypeName(preferredName:Null<String>, typeHint:String, canonicalSig:String,
			decls:DeclState):{
				name:String,
				isNew:Bool
			} {
		var base = preferredName ?? (typeHint.isEmpty() ? "PluginRecord" : typeHint);
		var firstCode = firstCodePoint(base);
		if (firstCode == null || !isAsciiUpper(firstCode))
			base = 'Type$base';
		if (decls.declaredSchemas.get(base) == canonicalSig)
			return {name: base, isNew: false};
		if (!decls.declaredNames.exists(base)) {
			decls.declaredNames.set(base, true);
			decls.declaredSchemas.set(base, canonicalSig);
			return {name: base, isNew: true};
		}
		var idx = 2;
		while (true) {
			var candidate = '$base$idx';
			if (decls.declaredSchemas.get(candidate) == canonicalSig)
				return {name: candidate, isNew: false};
			if (!decls.declaredNames.exists(candidate)) {
				decls.declaredNames.set(candidate, true);
				decls.declaredSchemas.set(candidate, canonicalSig);
				return {name: candidate, isNew: true};
			}
			idx++;
		}
	}

	static function claimFieldName(base:String, used:Map<String, Bool>):String {
		var name = base.isEmpty() ? "value" : base;
		if (!used.exists(name)) {
			used.set(name, true);
			return name;
		}
		var idx = 2;
		while (used.exists('$name$idx'))
			idx++;
		var chosen = '$name$idx';
		used.set(chosen, true);
		return chosen;
	}

	static function toConstructorName(wireName:String, used:Map<String, Bool>):String {
		var candidate = isValidConstructorIdent(wireName) ? wireName : toPascalCase(wireName);
		var firstCode = firstCodePoint(candidate);
		if (firstCode == null || !isAsciiUpper(firstCode))
			candidate = 'Case$candidate';
		if (!used.exists(candidate)) {
			used.set(candidate, true);
			return candidate;
		}
		var idx = 2;
		while (used.exists('$candidate$idx'))
			idx++;
		var chosen = '$candidate$idx';
		used.set(chosen, true);
		return chosen;
	}

	static function firstCodePoint(text:String):Null<Int> {
		for (cp in text.codePoints())
			return cp;
		return null;
	}

	static function isValidConstructorIdent(name:String):Bool {
		var first = true;
		for (cp in name.codePoints()) {
			if (first) {
				if (!isAsciiUpper(cp))
					return false;
				first = false;
			} else if (!isAsciiAlphaNumOrUnderscore(cp)) {
				return false;
			}
		}
		return !first;
	}

	static function isAsciiUpper(code:Int):Bool
		return code >= 65 && code <= 90;

	static function isAsciiAlphaNum(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || (code >= 48 && code <= 57);

	static function isAsciiAlphaNumOrUnderscore(code:Int):Bool
		return isAsciiAlphaNum(code) || code == 95;

	static function deriveMethodIdentifier(methodName:String, methodPrefix:Null<String>):String {
		if (methodPrefix != null && !methodPrefix.isEmpty() && methodName.startsWith(methodPrefix))
			return toCamelCaseIdentifier(methodName.removePrefix(methodPrefix));
		return sanitizeIdentifier(methodName);
	}

	static function claimMethodName(base:String, used:Map<String, Bool>):String {
		var name = base.isEmpty() ? "method" : base;
		if (!used.exists(name)) {
			used.set(name, true);
			return name;
		}
		var idx = 2;
		while (used.exists('$name$idx'))
			idx++;
		var chosen = '$name$idx';
		used.set(chosen, true);
		return chosen;
	}

	static function claimDomainClassName(domain:String, used:Map<String, Bool>):String {
		var base = toPascalCase(domain);
		var first = firstCodePoint(base);
		if (first == null || !isAsciiUpper(first))
			base = 'Domain$base';
		if (!used.exists(base)) {
			used.set(base, true);
			return base;
		}
		var idx = 2;
		while (used.exists('$base$idx'))
			idx++;
		var chosen = '$base$idx';
		used.set(chosen, true);
		return chosen;
	}

	static function toCamelCaseIdentifier(name:String):String {
		var segments:Array<String> = [];
		var current = "";
		for (cp in name.codePoints()) {
			if (isAsciiAlphaNum(cp)) {
				current += String.fromCharCode(cp);
			} else if (!current.isEmpty()) {
				segments.push(current);
				current = "";
			}
		}
		if (!current.isEmpty())
			segments.push(current);
		if (segments.length == 0)
			return "method";
		var out = "";
		for (i => part in segments) {
			var start = part.startIndex();
			var next = part.indexAfter(start);
			var head = part.slice(start, next);
			var tail = part.slice(next);
			if (i == 0)
				out += head.toLowerCase() + tail;
			else
				out += head.toUpperCase() + tail;
		}
		var first = firstCodePoint(out);
		if (first != null && first >= 48 && first <= 57)
			out = '_$out';
		return isReservedKeyword(out) ? '${out}_' : out;
	}

	static function sanitizeIdentifier(name:String):String {
		var afterDot = name.splitOnceLast(".")?.after ?? name;
		return afterDot.replace("-", "_");
	}

	static function sanitizeLocalIdentifier(name:String):String {
		var out = "";
		for (cp in name.codePoints()) {
			if (isAsciiAlphaNumOrUnderscore(cp))
				out += String.fromCharCode(cp);
			else
				out += "_";
		}
		if (out.isEmpty())
			out = "field";
		var first = firstCodePoint(out);
		if (first != null && first >= 48 && first <= 57)
			out = '_$out';
		return isReservedKeyword(out) ? '${out}_' : out;
	}

	static function isReservedKeyword(name:String):Bool {
		return switch name {
			case "break", "case", "cast", "catch", "class", "continue", "default", "do", "dynamic", "else", "enum",
				"extends", "extern", "false", "final", "for", "function", "if", "implements", "import", "in", "inline",
				"interface", "macro", "new", "null", "operator", "overload", "override", "package", "private", "public",
				"return", "static", "struct", "super", "switch", "this", "throw", "true", "try", "typedef", "untyped",
				"using", "var", "while":
				true;
			default: false;
		};
	}

	static function toPascalCase(name:String):String {
		var cleaned = "";
		for (cp in name.codePoints()) {
			if (isAsciiAlphaNumOrUnderscore(cp))
				cleaned += String.fromCharCode(cp);
			else
				cleaned += "_";
		}
		var parts = cleaned.split("_");
		var out = "";
		for (part in parts) {
			if (part.isEmpty())
				continue;
			var start = part.startIndex();
			var next = part.indexAfter(start);
			out += part.slice(start, next).toUpperCase() + part.slice(next);
		}
		return out.isEmpty() ? "Record" : out;
	}

	static function escapeStringLiteral(value:String):String {
		return value.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n").replace("\r", "\\r")
			.replace("\t", "\\t");
	}
}
