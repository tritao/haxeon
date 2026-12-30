package compiler.ffi.clang;

import compiler.core.DiskFiles;
import std.Int64;
import std.text.StringBuilder;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiDocumentation;
import compiler.ffi.hxi.HxiModel.HxiField;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiOwnership;
import compiler.ffi.hxi.HxiModel.HxiHandleDisposition;
import compiler.ffi.hxi.HxiModel.HxiParameter;
import compiler.ffi.hxi.HxiModel.HxiParameterDirection;
import compiler.ffi.hxi.HxiModel.HxiResultPolicy;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.doc.Documentation.DocumentationTools;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiAbi.HxiTypeLayout;
import runtime.DynamicAccess;
import runtime.NumberText;
import std.regex.Regex;

typedef CLayout = ClangRecordLayouts.RecordLayout;

/** Imports the ABI-visible subset of a C header into a raw typed HXI model. */
class CHeaderImporter {
	/** The headers of the import in progress, by path, as bytes (for doc comments) and as source files (for spans). */
	@:processWide("the headers of one import, cleared when the next begins, so an edited header is read again; a concurrent import only re-reads")
	static final sourceCache:Map<String, std.bytes.Bytes> = [];

	@:processWide("the headers of one import, cleared when the next begins, so an edited header is read again; a concurrent import only re-reads")
	static final sourceFiles:Map<String, SourceFile> = [];

	/**
	 * `dependencyDeclarations`, the declarations of the interfaces it depends on, let every struct's layout be checked.
	 * `filter` takes a part of the header's declarations.
	 */
	public static function importHeader(header:String, target:String, includes:Array<String>, clang:String = "clang",
			?library:String, ?interfaceName:String,
			?dependencies:Array<String>, ?excludedHeaders:Array<String>,
			?dependencyDeclarations:Map<String, HxiDeclaration>, ?defines:Array<String>,
			?filter:CDeclarationFilter):HxiInterface {
		return importHeaderModel(header, target, includes, clang, library, interfaceName, dependencies, excludedHeaders,
			defines, null, dependencyDeclarations, filter);
	}

	/** C importer entry point with the shared Clang frontend options. */
	public static function importHeaderWithOptions(header:String, target:String, includes:Array<String>,
			clang:String = "clang", ?library:String,
			?interfaceName:String, ?dependencies:Array<String>, ?excludedHeaders:Array<String>, ?defines:Array<String>,
			?compileCommands:String):HxiInterface {
		return importHeaderModel(header, target, includes, clang, library, interfaceName, dependencies, excludedHeaders,
			defines, compileCommands);
	}

	static function importHeaderModel(header:String, target:String, includes:Array<String>, clang:String,
			?library:String, ?interfaceName:String,
			?dependencies:Array<String>, ?excludedHeaders:Array<String>, ?defines:Array<String>,
			?compileCommands:String, ?dependencyDeclarations:Map<String, HxiDeclaration>,
			?filter:CDeclarationFilter):HxiInterface {
		sourceCache.clear();
		sourceFiles.clear();
		ClangAstTools.beginImport();
		if (interfaceName != null && !Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(interfaceName))
			throw new InternalError('Invalid HXI interface name "$interfaceName"');
		if (dependencies != null)
			for (dependency in dependencies)
				if (!Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(dependency))
					throw new InternalError('Invalid HXI dependency name "$dependency"');
		var frontend = ClangFrontend.run({
			header: header,
			target: target,
			language: "c",
			standard: "c11",
			includes: includes,
			defines: defines == null ? [] : defines,
			clang: clang,
			compileCommands: compileCommands,
			useHostTarget: false
		}),
			layouts = frontend.layouts,
			declarations:Array<Dynamic> = [],
			roots = [DiskFiles.fullPath(Paths.directory(header))];
		var excluded = [];
		if (excludedHeaders != null)
			for (excludedHeader in excludedHeaders)
				excluded.push(ClangAstTools.pathKey(DiskFiles.fullPath(excludedHeader)));
		for (include in includes)
			roots.push(DiskFiles.fullPath(include));
		collect(frontend.ast, declarations, roots, DiskFiles.fullPath(header), excluded, filter);
		for (declaration in declarations) {
			if (ClangAstTools.stringField(declaration, "kind") != "EnumDecl")
				continue;
			var enumName:Null<String> = ClangAstTools.stringField(declaration, "_hxiEnumName"),
				isFlags:Bool = ClangAstTools.boolField(declaration, "_hxiFlags");
			if (enumName == null)
				continue;
			var alias:Dynamic = enumAlias(enumName, declarations),
				aliasType:Null<String> = ClangAstTools.stringField(ClangAstTools.field(alias, "type"), "qualType"),
				representation = aliasType == null ? null : mapType(aliasType);
			if (alias == null)
				throw new InternalError('${ClangAstTools.declarationLocation(declaration)}: annotated enum "$enumName" has no matching typedef');
			if (isFlags) {
				if (representation != "u8" && representation != "u16" && representation != "u32"
					&& representation != "u64")
					throw new InternalError('${ClangAstTools.declarationLocation(declaration)}: annotated flags "$enumName" must use an unsigned 8-, 16-, 32-, or 64-bit fixed-width integer typedef');
			} else if (representation != "i8" && representation != "u8" && representation != "i16"
				&& representation != "u16" && representation != "i32"
				&& representation != "u32")
				throw new InternalError('${ClangAstTools.declarationLocation(declaration)}: annotated enum "$enumName" must use an 8-, 16-, or 32-bit fixed-width integer typedef');
			DynamicAccess.setField(declaration, "_hxiEnumRepresentation", representation);
			DynamicAccess.setField(declaration, "_hxiDocumentationNode", alias);
			DynamicAccess.setField(alias, "_hxiEnumAlias", true);
		}
		declarations.sort((left, right) -> std.Comparison.compare(key(left), key(right)));
		var handleNames:Map<String, Bool> = [],
			handleRecords:Map<String, Dynamic> = [],
			handleDestroySymbols:Map<String, String> = [];
		for (declaration in declarations) {
			var kind:Null<String> = ClangAstTools.stringField(declaration, "kind"),
				name:Null<String> = ClangAstTools.stringField(declaration, "name");
			if ((kind == "TypedefDecl" || kind == "RecordDecl") && name != null
				&& hasAnnotation(declaration, "hxi:handle")) {
				handleNames.set(name, true);
				if (hasAnnotation(declaration, "hxi:handle_destroy")) {
					var destroySymbol = annotationMacroArgument(declaration, "hxi:handle_destroy");
					if (destroySymbol == null)
						throw new InternalError('${ClangAstTools.declarationLocation(declaration)}: could not resolve the HXI handle destroy symbol');
					handleDestroySymbols.set(name, destroySymbol);
				}
			}
			if (kind == "RecordDecl" && name != null)
				handleRecords.set(name, declaration);
		}
		var hxiDeclarations:Array<HxiDeclaration> = [],
			documentation:Map<String, HxiDocumentation> = [],
			enumGroups:Map<String, Int> = [];
		for (declaration in declarations) {
			var imported = importDeclaration(declaration, layouts, handleNames, handleRecords, handleDestroySymbols,
				documentation);
			if (imported != null)
				switch imported {
					case Enumeration(name, representation, flags, values, _):
						var index = enumGroups.get(name);
						if (index == null) {
							enumGroups.set(name, hxiDeclarations.length);
							hxiDeclarations.push(imported);
						} else switch hxiDeclarations[index] {
							case Enumeration(_, previousRepresentation, previousFlags, previousValues, previousSpan):
								var compatible = switch [representation, previousRepresentation] {
									case [Primitive(left), Primitive(right)]: left == right && flags == previousFlags;
									default: false;
								};
								if (!compatible) throw new InternalError('Conflicting C enum value groups for "$name"');
								var combined = previousValues.concat(values);
								// Anonymous C groups need not have a stable AST order across targets.
								// Raw values, rather than declaration order, define this native domain.
								combined.sort((left, right) -> {
									var order = flags ? Int64.ucompare(left.value,
										right.value) : Int64.compare(left.value, right.value);
									return order == 0 ? std.Comparison.compare(left.name, right.name) : order;
								});
								hxiDeclarations[index] = Enumeration(name, representation, flags, combined,
									previousSpan);
							default: throw new InternalError("C enum group index does not name an enum");
						}
					default:
						hxiDeclarations.push(imported);
				}
		}
		requireClangLayouts(hxiDeclarations, dependencyDeclarations, target, layouts);
		var source = sourceFile(DiskFiles.fullPath(header));
		return new HxiInterface(interfaceName == null ? HxiInterface.defaultName(header) : interfaceName, target,
			library,
			dependencies == null ? [] : dependencies.copy(),
			hxiDeclarations, source.span(0, source.bytes.length), documentation);
	}

	static function requireNaturalLayout(node:Dynamic, what:String):Void {
		var reason = ClangAstTools.layoutOverride(node);
		if (reason != null)
			throw new InternalError('${ClangAstTools.declarationLocation(node)}: $what uses $reason; HXI records have the natural C layout');
	}

	/**
	 * Check each struct's computed layout against the one Clang gave it on `target`; records from other headers are known
	 * by Clang's layout. Without the dependencies' declarations, a struct with a field of another header's non-record type
	 * is left unchecked; the audit has them.
	 */
	static function requireClangLayouts(declarations:Array<HxiDeclaration>,
			dependencyDeclarations:Null<Map<String, HxiDeclaration>>, target:String,
			layouts:Map<String, CLayout>):Void {
		var declared:Map<String, HxiDeclaration> = [], records:Map<String, HxiTypeLayout> = [];
		if (dependencyDeclarations != null)
			for (name => declaration in dependencyDeclarations)
				declared.set(name, declaration);
		for (declaration in declarations)
			declared.set(HxiAbi.nameOf(declaration), declaration);
		for (name => layout in layouts)
			if (!declared.exists(name))
				records.set(name, {size: layout.size, align: layout.align});
		var abi = HxiAbi.forTarget(target, declared, records);
		for (declaration in declarations)
			switch declaration {
				case Structure(name, fields, _):
					var computed = abi.findStructLayout(name), clang = layouts.get(name);
					if (clang == null || (computed == null && dependencyDeclarations == null))
						continue;
					if (computed == null) {
						var unsized = fields.find(field -> abi.layout(field.type) == null);
						throw new InternalError('field "$name.${unsized == null ? "?" : unsized.name}" on $target has no fixed C layout');
					}
					var same = computed.size == clang.size && computed.align == clang.align;
					for (index in 0...fields.length)
						if (clang.offsets.get(fields[index].name) != computed.offsets[index])
							same = false;
					if (!same)
						throw new InternalError('struct "$name" on $target has a layout other than the natural C one HXI computes');
				case _:
			}
	}

	static function collect(node:Dynamic, output:Array<Dynamic>, roots:Array<String>, currentFile:String,
			excluded:Array<String>, filter:Null<CDeclarationFilter>):String {
		if (node == null)
			return currentFile;
		var locationFile:Null<String> = ClangAstTools.locationPath(node);
		if (locationFile != null)
			currentFile = DiskFiles.fullPath(locationFile);
		DynamicAccess.setField(node, "_hxiFile", currentFile);
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			annotatedEnumName:Null<String> = kind == "EnumDecl" ? enumAnnotation(node) : null,
			annotatedFlagsName:Null<String> = kind == "EnumDecl" ? flagsAnnotation(node) : null;
		if (annotatedEnumName != null)
			DynamicAccess.setField(node, "_hxiEnumName", annotatedEnumName);
		if (annotatedFlagsName != null) {
			DynamicAccess.setField(node, "_hxiEnumName", annotatedFlagsName);
			DynamicAccess.setField(node, "_hxiFlags", true);
		}
		var userDeclaration = annotatedEnumName != null
			|| annotatedFlagsName != null
			|| (name != null
			&& !name.startsWith("__")
			&& (kind == "TypedefDecl" || kind == "RecordDecl" || kind == "FunctionDecl" || kind == "EnumDecl"
			|| kind == "EnumConstantDecl"));
		if (userDeclaration && isUserDeclaration(node, roots, currentFile)) {
			var inExcludedHeader = excluded.indexOf(ClangAstTools.pathKey(currentFile)) >= 0,
				declared = annotatedEnumName ?? annotatedFlagsName ?? name;
			if (filter == null || declared == null ? !inExcludedHeader : filter.takes(declared, inExcludedHeader))
				output.push(node);
		}
		var inner:Null<Array<Dynamic>> = ClangAstTools.arrayField(node, "inner");
		if (inner != null
			&& !(kind == "EnumDecl" && (name != null || annotatedEnumName != null || annotatedFlagsName != null)))
			for (child in inner)
				currentFile = collect(child, output, roots, currentFile, excluded, filter);
		return currentFile;
	}

	static function importDeclaration(node:Dynamic, layouts:Map<String, CLayout>, handleNames:Map<String, Bool>,
			handleRecords:Map<String, Dynamic>,
			handleDestroySymbols:Map<String, String>,
			documentation:Map<String, HxiDocumentation>):Null<HxiDeclaration> {
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			type:Dynamic = ClangAstTools.field(node, "type");
		switch kind {
			case "EnumDecl":
				var enumName:Null<String> = ClangAstTools.stringField(node, "_hxiEnumName"),
					annotatedRepresentation:Null<String> = ClangAstTools.stringField(node, "_hxiEnumRepresentation"),
					fixed:Null<String> = ClangAstTools.stringField(ClangAstTools.field(node, "fixedUnderlyingType"),
						"qualType"),
					representation = annotatedRepresentation == null
						? (fixed == null ? "c_int" : mapType(fixed)) : annotatedRepresentation,
					values = [
						for (child in ClangAstTools.children(node))
							if (ClangAstTools.stringField(child, "kind") == "EnumConstantDecl") child
					];
				if (enumName == null)
					enumName = name;
				if (enumName == null)
					return null;
				var documentationNode:Dynamic = ClangAstTools.field(node, "_hxiDocumentationNode");
				addDocumentation(documentation, enumName, documentationNode == null ? node : documentationNode);
				var entries:Array<compiler.ffi.hxi.HxiModel.HxiEnumValue> = [],
					nextValue = Int64.parseString("0"),
					previousEnd:Null<Int> = null;
				for (entry in values) {
					var entryName:Null<String> = ClangAstTools.stringField(entry, "name"),
						rawValue = constantValue(entry);
					if (entryName == null)
						continue;
					if (rawValue == null)
						rawValue = Int64.toStr(nextValue);
					var projectedValue = projectedIntegerValue(entry, rawValue,
						ClangAstTools.boolField(node, "_hxiFlags"));
					if (ClangAstTools.field(entry, "_hxiFile") == null)
						DynamicAccess.setField(entry, "_hxiFile", ClangAstTools.field(node, "_hxiFile"));
					addDocumentation(documentation, '$enumName.$entryName', entry, previousEnd);
					previousEnd = endOffset(entry);
					entries.push({
						name: (entryName: String),
						value: parseProjectedInt64(projectedValue),
						span: sourceSpan(entry)
					});
					nextValue = Int64.add(parseProjectedInt64(projectedValue), Int64.parseString("1"));
				}
				return Enumeration(enumName, typeFromProjection(representation),
					ClangAstTools.boolField(node, "_hxiFlags"),
					entries, sourceSpan(node));
			case "EnumConstantDecl":
				if (name == null)
					return null;
				var value = projectedConstantValue(node);
				if (value == null)
					return null;
				addDocumentation(documentation, name, node);
				return Constant(name, value, sourceSpan(node));
			case "TypedefDecl":
				var qualified:Null<String> = ClangAstTools.stringField(type, "qualType");
				if (name == null || qualified == null)
					return null;
				var callback = functionPointer(qualified);
				if (hasAnnotation(node, "hxi:opaque")) {
					if (!qualified.startsWith("struct ")
						|| layouts.exists(qualified.removePrefix("struct ")))
						throw new InternalError('${ClangAstTools.declarationLocation(node)}: hxi:opaque requires an incomplete struct typedef');
					addDocumentation(documentation, name, node);
					return Opaque(name, sourceSpan(node));
				}
				if (hasAnnotation(node, "hxi:bool32")) {
					if (mapType(qualified) != "u32")
						throw new InternalError('${ClangAstTools.declarationLocation(node)}: ABI bool typedef "$name" must use uint32_t storage');
					addDocumentation(documentation, name, node);
					return Alias(name, Primitive("bool32"), sourceSpan(node));
				}
				if (handleNames.exists(name)) {
					validateHandle(name, qualified, layouts, handleRecords);
					addDocumentation(documentation, name, node);
					return Handle(name, Primitive("u32"), handleDestroySymbols.get(name), sourceSpan(node));
				}
				if (callback != null) {
					addDocumentation(documentation, name, node);
					var parameters:Array<HxiParameter> = [];
					for (index in 0...callback.arguments.length)
						parameters.push({
							name: 'arg$index',
							type: typeFromProjection(mapType(callback.arguments[index])),
							direction: In,
							ownership: Unspecified,
							handleDisposition: Unspecified,
							retained: false,
							metadata: [],
							span: sourceSpan(node)
						});
					return Callback(name, parameters, typeFromProjection(mapType(callback.result)),
						callback.callConvention, sourceSpan(node));
				}
				if (ClangAstTools.boolField(node, "_hxiEnumAlias"))
					return null;
				if (!qualified.startsWith("struct ") && !qualified.startsWith("enum ")) {
					requireNaturalLayout(node, 'typedef "$name"');
					addDocumentation(documentation, name, node);
					return Alias(name, typeFromProjection(mapType(qualified)), sourceSpan(node));
				}
				return null;
			case "RecordDecl":
				if (name == null || handleNames.exists(name))
					return null;
				var fields:Array<Dynamic> =
					[for (child in ClangAstTools.children(node)) if (ClangAstTools.stringField(child, "kind")
					== "FieldDecl") child];
				if (fields.length == 0)
					return null;
				requireNaturalLayout(node, 'struct "$name"');
				var modelFields:Array<HxiField> = [];
				addDocumentation(documentation, name, node);
				var previousFieldEnd:Null<Int> = null;
				for (entry in fields) {
					var fieldName:Null<String> = ClangAstTools.stringField(entry, "name"),
						fieldType:Dynamic = ClangAstTools.field(entry, "type"),
						qualifiedType:Null<String> = ClangAstTools.stringField(fieldType, "qualType");
					if (fieldName == null || qualifiedType == null)
						continue;
					requireNaturalLayout(entry, 'field "$name.$fieldName"');
					if (qualifiedType.endsWith("[]"))
						throw new InternalError('${ClangAstTools.declarationLocation(entry)}: unsupported flexible array field "$fieldName"');
					addDocumentation(documentation, '$name.$fieldName', entry, previousFieldEnd);
					previousFieldEnd = endOffset(entry);
					var typeName = fieldTypeProjection(entry, qualifiedType),
						borrowed = hasAnnotation(entry, "hxi:borrowed"),
						lengthField = fieldLengthField(entry),
						structSize = hasAnnotation(entry, "hxi:struct_size"),
						metadata:Map<String, Array<String>> = [];
					if (borrowed)
						metadata.set("borrowed", []);
					if (lengthField != null)
						metadata.set("length_field", ['"$lengthField"']);
					if (structSize)
						metadata.set("struct_size", []);
					modelFields.push({
						name: (fieldName: String),
						type: typeFromProjection(typeName),
						ownership: borrowed ? Borrowed : Unspecified,
						handleDisposition: Unspecified,
						lengthField: lengthField,
						structSize: structSize,
						metadata: metadata,
						span: sourceSpan(entry)
					});
				}
				return Structure(name, modelFields, sourceSpan(node));
			case "FunctionDecl":
				if (name == null)
					return null;
				if (ClangAstTools.boolField(node, "variadic"))
					throw new InternalError('${ClangAstTools.declarationLocation(node)}: unsupported variadic function "$name"');
				var parameters = [for (child in ClangAstTools.children(node)) if (ClangAstTools.stringField(child,
					"kind") == "ParmVarDecl") child],
					rawSignature = withoutMacroQualifier(ClangAstTools.stringField(type, "qualType") ?? "",
						ClangAstTools.stringField(type, "desugaredQualType")),
					callConvention = callingConvention(rawSignature),
					signature = stripCallingConvention(rawSignature),
					result = (signature.splitOnce("(")?.before ?? "").trim(),
					borrowedUtf8 = hasAnnotation(node, "hxi:returns_borrowed_utf8"),
					borrowed = hasAnnotation(node, "hxi:borrowed"),
					owned = hasAnnotation(node, "hxi:owned");
				addDocumentation(documentation, name, node);
				var modelParameters:Array<HxiParameter> =
					queriedArraysNullable([for (index in 0...parameters.length) parameterModel(parameters[index],
					index)]),
					resultMetadata:Map<String, Array<String>> = [],
					ownership:HxiOwnership = Unspecified,
					handleDisposition:HxiHandleDisposition = Unspecified;
				if (callConvention != "cdecl")
					resultMetadata.set("callconv", ['"$callConvention"']);
				if (borrowedUtf8 || borrowed) {
					ownership = Borrowed;
					resultMetadata.set("borrowed", []);
				}
				if (owned) {
					handleDisposition = Owned;
					resultMetadata.set("owned", []);
				}
				var span:Null<String> = null;
				if (hasAnnotation(node, "hxi:returns_span")) {
					span = annotationMacroArgument(node, "hxi:returns_span");
					if (span == null)
						throw new InternalError('${ClangAstTools.declarationLocation(node)}: span result of "$name" needs its element-count function');
					ownership = Borrowed;
					resultMetadata.set("span", ['"$span"']);
				}
				var policy:HxiResultPolicy = {
					ownership: ownership,
					handleDisposition: handleDisposition,
					length: null,
					span: span,
					metadata: resultMetadata
				};
				return Function(name, modelParameters, typeFromProjection(borrowedUtf8 ? "utf8" : mapType(result)),
					null, true, callConvention, policy,
					sourceSpan(node));
			case _:
				return null;
		}
	}

	/**
		An output array sized by an @inout count is queried with null storage
		first, so its pointer is nullable, as an output buffer's is.
	 **/
	static function queriedArraysNullable(parameters:Array<HxiParameter>):Array<HxiParameter> {
		return [for (parameter in parameters)
			switch parameter.direction {
				case OutArray(count)
					if (parameters.any(candidate -> candidate.name == count && candidate.direction.match(InOut))
					&& !parameter.type.match(Nullable(_))):
					{
						name: parameter.name,
						type: Nullable(parameter.type),
						direction: parameter.direction,
						ownership: parameter.ownership,
						handleDisposition: parameter.handleDisposition,
						retained: parameter.retained,
						metadata: parameter.metadata,
						span: parameter.span
					};
				case _:
					parameter;
			}];
	}

	/** The model of `parameter`, the `index`th; an unnamed one is called `arg<index>`, as the C++ importer calls it. */
	static function parameterModel(parameter:Dynamic, index:Int):HxiParameter {
		var direction = parameterDirection(parameter),
			type:Dynamic = ClangAstTools.field(parameter, "type"),
			rawQualified:Null<String> = ClangAstTools.stringField(type, "qualType"),
			qualified:String = rawQualified == null ? "" : rawQualified,
			retained = hasAnnotation(parameter, "hxi:retained"),
			owned = hasAnnotation(parameter, "hxi:owned"),
			borrowed = hasAnnotation(parameter, "hxi:borrowed"),
			metadata = direction.metadata;
		if (owned)
			metadata.set("owned", []);
		if (borrowed)
			metadata.set("borrowed", []);
		if (retained)
			metadata.set("retained", []);
		var projected:String;
		if (hasAnnotation(parameter, "hxi:utf8_array"))
			projected = switch direction.direction {
				case OutArray(_): "nullable<ptr<utf8>>";
				case _: "ptr<utf8>";
			};
		else if (hasAnnotation(parameter, "hxi:nullable_utf8"))
			projected = "nullable<utf8>";
		else if (hasAnnotation(parameter, "hxi:utf8"))
			projected = "utf8";
		else {
			if (switch direction.direction {
				case OutBuffer(_): true;
				case _: false;
			}) {
				var desugared:Null<String> = ClangAstTools.stringField(type, "desugaredQualType");
				if (desugared != null)
					qualified = desugared;
			}
			// Clang prints a nullability-attributed pointer with the annotation
			// macro inside its type; the desugared type is the plain pointer.
			var attributedArray = false;
			switch direction.direction {
				case OutArray(_):
					var desugared:Null<String> = ClangAstTools.stringField(type, "desugaredQualType");
					if (desugared != null && desugared != qualified) {
						qualified = desugared;
						attributedArray = true;
					}
				case _:
			}
			projected = mapType(qualified);
			if ((attributedArray || switch direction.direction {
				case OutBuffer(_): true;
				case _: false;
			}) && !projected.startsWith("nullable<"))
				projected = 'nullable<$projected>';
		}
		return {
			name: ClangAstTools.stringField(parameter, "name") ?? 'arg$index',
			type: typeFromProjection(projected),
			direction: direction.direction,
			ownership: borrowed ? Borrowed : Unspecified,
			handleDisposition: owned ? Owned : Unspecified,
			retained: retained,
			metadata: metadata,
			span: sourceSpan(parameter)
		};
	}

	static function parameterDirection(parameter:Dynamic):{
		direction:HxiParameterDirection,
		metadata:Map<String, Array<String>>
	} {
		var file:Null<String> = ClangAstTools.stringField(parameter, "_hxiFile"),
			metadata:Map<String, Array<String>> = [];
		if (file == null || !DiskFiles.exists(file))
			return {direction: In, metadata: metadata};
		var capacity = initialCapacity(parameter, file);
		if (capacity != null)
			metadata.set("initial_capacity", [capacity]);
		for (child in ClangAstTools.children(parameter)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var range:Dynamic = ClangAstTools.field(child, "range"),
				begin:Dynamic = ClangAstTools.field(range, "begin"),
				end:Dynamic = ClangAstTools.field(range, "end"),
				spellingBegin:Dynamic = ClangAstTools.field(begin, "spellingLoc"),
				spellingEnd:Dynamic = ClangAstTools.field(end, "spellingLoc");
			if (spellingBegin == null)
				spellingBegin = begin;
			if (spellingEnd == null)
				spellingEnd = end;
			var annotation = sourceRange(file, spellingBegin, spellingEnd),
				argument:Null<String> = null;
			if (annotation.contains("hxi:out_array")) {
				argument = expansionArgument(parameter, child);
				if (argument == null)
					throw new InternalError('${ClangAstTools.declarationLocation(parameter)}: could not resolve output-array count parameter');
				metadata.set("out_array", ['"$argument"']);
				return {direction: OutArray(argument), metadata: metadata};
			}
			if (annotation.contains("hxi:in_array")) {
				argument = expansionArgument(parameter, child);
				if (argument == null)
					throw new InternalError('${ClangAstTools.declarationLocation(parameter)}: could not resolve input-array count parameter');
				metadata.set("in_array", ['"$argument"']);
				return {direction: InArray(argument), metadata: metadata};
			}
			if (annotation.contains("hxi:out_buffer")) {
				var direct = Regex.compile("hxi:out_buffer=([A-Za-z_][A-Za-z0-9_]*)").unwrap();
				var found = direct.find(annotation);
				if (found != null)
					argument = found.group(1);
				else {
					var expansion:Dynamic = ClangAstTools.field(begin, "expansionLoc"),
						offset:Dynamic = ClangAstTools.field(expansion, "offset"),
						expansionFile:Null<String> = ClangAstTools.stringField(expansion, "file");
					if (offset != null) {
						var invocation = byteSlice(DiskFiles.readBytes(expansionFile == null ? file : expansionFile),
							offset,
							offset + 256),
							pattern = Regex.compile("^[A-Za-z_][A-Za-z0-9_]*\\s*\\(\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*\\)")
								.unwrap();
						var call = pattern.find(invocation);
						if (call != null)
							argument = call.group(1);
					}
				}
				if (argument == null)
					throw new InternalError('${ClangAstTools.declarationLocation(parameter)}: could not resolve output-buffer size parameter');
				metadata.set("out_buffer", ['"$argument"']);
				return {direction: OutBuffer(argument), metadata: metadata};
			}
			if (annotation.contains("hxi:inout")) {
				metadata.set("inout", []);
				return {direction: InOut, metadata: metadata};
			}
			if (annotation.contains("hxi:out")) {
				metadata.set("out", []);
				return {direction: Out, metadata: metadata};
			}
		}
		return {direction: In, metadata: metadata};
	}

	/** The `hxi:initial_capacity=N` annotation on a queried output parameter, if any. */
	static function initialCapacity(parameter:Dynamic, file:String):Null<String> {
		for (child in ClangAstTools.children(parameter)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var range:Dynamic = ClangAstTools.field(child, "range"),
				begin:Dynamic = ClangAstTools.field(range, "begin"),
				end:Dynamic = ClangAstTools.field(range, "end"),
				spellingBegin:Dynamic = ClangAstTools.field(begin, "spellingLoc"),
				spellingEnd:Dynamic = ClangAstTools.field(end, "spellingLoc");
			var annotation = sourceRange(file, spellingBegin == null ? begin : spellingBegin,
				spellingEnd == null ? end : spellingEnd),
				pattern = Regex.compile("hxi:initial_capacity=([0-9]+)").unwrap();
			if (!annotation.contains("hxi:initial_capacity"))
				continue;
			var found = pattern.find(annotation);
			if (found != null)
				return found.group(1);
			var argument = expansionArgument(parameter, child, "[0-9]+");
			if (argument == null)
				throw new InternalError('${ClangAstTools.declarationLocation(parameter)}: could not resolve the initial capacity; it must be a decimal literal');
			return argument;
		}
		return null;
	}

	static function fieldLengthField(entry:Dynamic):Null<String> {
		for (child in ClangAstTools.children(entry)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var annotation = annotationSource(entry, child);
			if (!annotation.contains("hxi:length_field"))
				continue;
			var direct = Regex.compile("hxi:length_field=([A-Za-z_][A-Za-z0-9_]*)").unwrap();
			var found = direct.find(annotation);
			if (found != null)
				return found.group(1);
			var argument = expansionArgument(entry, child);
			if (argument == null)
				throw new InternalError('${ClangAstTools.declarationLocation(entry)}: could not resolve borrowed-buffer length field');
			return argument;
		}
		return null;
	}

	static function typeFromProjection(value:String):HxiType {
		value = value.trim();
		for (wrapper in ["ptr", "const", "nullable"])
			if (value.startsWith(wrapper + "<") && value.endsWith(">")) {
				var element = typeFromProjection(value.removePrefix(wrapper + "<").removeSuffix(">"));
				return switch wrapper {
					case "ptr": Pointer(element);
					case "const": Const(element);
					default: Nullable(element);
				};
			}
		if (value.startsWith("array<") && value.endsWith(">")) {
			var inner = value.removePrefix("array<").removeSuffix(">"),
				depth = 0,
				separator:Null<std.text.TextIndex> = null;
			for (index in inner.indices()) {
				var code = inner.codePointAt(index);
				if (code == "<".code)
					depth++;
				else if (code == ">".code)
					depth--;
				else if (code == ",".code && depth == 0) {
					separator = index;
					break;
				}
			}
			if (separator == null)
				throw new InternalError('Invalid imported HXI array type "$value"');
			var element = typeFromProjection(inner.slice(inner.startIndex(), separator)),
				length = NumberText.parseIntPrefix(inner.slice(inner.indexAfter(separator)).trim());
			if (length == null)
				throw new InternalError('Invalid imported HXI array length in "$value"');
			return Array(element, length);
		}
		return switch value {
			case "void" | "i8" | "u8" | "i16" | "u16" | "i32" | "u32" | "i64" | "u64" | "bool32" | "isize" | "usize"
				| "f32" | "f64" | "utf8" | "c_char" | "c_schar" | "c_uchar" | "c_bool" | "c_short" | "c_ushort"
				| "c_int" | "c_uint" | "c_long" | "c_ulong" | "c_long_long" | "c_ulong_long" | "c_wchar"
				| "c_size": Primitive(value);
			case _: Named(value);
		};
	}

	static function addDocumentation(documentation:Map<String, HxiDocumentation>, name:String, node:Dynamic,
			?notBefore:Int):Void {
		var raw = documentationText(node, notBefore);
		if (raw == null)
			return;
		var normalized = DocumentationTools.normalize(raw);
		if (normalized.lines.length == 0)
			return;
		documentation.set(name, {
			raw: normalized.raw,
			lines: normalized.lines,
			source: projectionDocumentation(normalized.lines),
			indentedSource: projectionDocumentation(normalized.lines, "\t")
		});
	}

	static function sourceSpan(node:Dynamic):SourceSpan {
		var path:Null<String> = ClangAstTools.stringField(node, "_hxiFile");
		if (path == null)
			path = "<header>";
		var source = sourceFile(path),
			range:Dynamic = ClangAstTools.field(node, "range"),
			begin:Dynamic = ClangAstTools.field(range, "begin"),
			end:Dynamic = ClangAstTools.field(range, "end"),
			location:Dynamic = ClangAstTools.field(node, "loc"),
			start:Dynamic = ClangAstTools.field(begin, "offset");
		if (start == null)
			start = ClangAstTools.field(location, "offset");
		var finish:Dynamic = ClangAstTools.field(end, "offset"),
			tokenLength:Dynamic = ClangAstTools.field(end, "tokLen");
		if (start == null)
			start = 0;
		if (finish == null)
			finish = start;
		else
			finish += tokenLength == null ? 1 : tokenLength;
		var first = Math.trunc(Math.max(0, Math.min(source.bytes.length, start))),
			last = Math.trunc(Math.max(first, Math.min(source.bytes.length, finish)));
		return source.span(first, last);
	}

	static function sourceFile(path:String):SourceFile {
		var cached = sourceFiles.get(path);
		if (cached != null)
			return cached;
		var text = DiskFiles.exists(path) ? DiskFiles.readText(path) : "",
			source = new SourceFile(path, text);
		sourceFiles.set(path, source);
		return source;
	}

	static function projectionDocumentation(lines:Array<String>, indent:String = ""):String {
		var output = new StringBuilder();
		output.append(indent + "/**\n");
		for (line in lines)
			output.append(indent + " *" + (line.isEmpty() ? "" : " " + line) + "\n");
		output.append(indent + " */\n");
		return output.toString();
	}

	static function validateHandle(name:String, qualified:String, layouts:Map<String, CLayout>,
			records:Map<String, Dynamic>):Void {
		if (!qualified.startsWith("struct ")) {
			if (mapType(qualified) != "u32")
				throw new InternalError('Handle "$name" must use uint32_t storage');
			return;
		}
		var recordName = qualified.removePrefix("struct "),
			layout = layouts.get(recordName),
			record = records.get(recordName);
		if (layout == null || layout.size != 4 || layout.align != 4 || record == null)
			throw new InternalError('Handle "$name" must have a 4-byte, 4-byte-aligned record representation');
		var fields:Array<Dynamic> = [for (child in ClangAstTools.children(record)) if (ClangAstTools.stringField(child,
			"kind") == "FieldDecl") child];
		var id:Dynamic = fields.length == 1 ? fields[0] : null,
			idType:Null<String> = ClangAstTools.stringField(ClangAstTools.field(id, "type"), "qualType");
		if (idType == null || mapType(idType) != "u32" || ClangAstTools.stringField(id, "name") != "id")
			throw new InternalError('Handle "$name" must contain one uint32_t field named id');
	}

	static function documentationText(node:Dynamic, ?notBefore:Int):Null<String> {
		var comment:Dynamic = null;
		for (child in ClangAstTools.children(node))
			if (ClangAstTools.stringField(child, "kind") == "FullComment") {
				comment = child;
				break;
			}
		if (comment == null)
			return null;
		var file:Null<String> = ClangAstTools.stringField(node, "_hxiFile"),
			range:Dynamic = ClangAstTools.field(comment, "range"),
			begin:Dynamic = ClangAstTools.field(range, "begin"),
			offset:Dynamic = ClangAstTools.field(begin, "offset");
		if (file == null || offset == null || !DiskFiles.exists(file))
			return null;
		var source = sourceCache.get(file);
		if (source == null) {
			source = DiskFiles.readBytes(file);
			sourceCache.set(file, source);
		}
		var start = lastByteIndexOf(source, "/**", Math.trunc(offset));
		if (start < 0)
			return null;
		var close = byteIndexOf(source, "*/", start + 3);
		if (close < 0)
			return null;
		// Clang hands a documented enumerator's comment to the undocumented enumerators after it too. A comment that
		// starts before the previous sibling declaration ends belongs to that sibling, not to this one.
		if (notBefore != null && start < notBefore)
			return null;
		return byteSlice(source, start + 3, close);
	}

	/** A range's last byte offset; a declaration that ends in a macro reports it as its expansion location. */
	static function endOffset(node:Dynamic):Null<Int> {
		var range:Dynamic = ClangAstTools.field(node, "range");
		var end:Dynamic = range == null ? null : ClangAstTools.field(range, "end");
		if (end == null)
			return null;
		var offset:Dynamic = ClangAstTools.field(end, "offset");
		if (offset == null) {
			var expansion:Dynamic = ClangAstTools.field(end, "expansionLoc");
			offset = expansion == null ? null : ClangAstTools.field(expansion, "offset");
		}
		return offset == null ? null : Math.trunc(offset);
	}

	/** Clang reports byte offsets, so header text is sliced as bytes: multibyte characters must not shift them. */
	static function byteSlice(source:std.bytes.Bytes, start:Int, end:Int):String {
		var first = Math.trunc(Math.max(0, Math.min(source.length, start))),
			last = Math.trunc(Math.max(first, Math.min(source.length, end)));
		return source.getString(first, last - first);
	}

	static function byteIndexOf(source:std.bytes.Bytes, needle:String, from:Int):Int {
		var pattern = std.bytes.Bytes.ofString(needle);
		for (index in Math.trunc(Math.max(0, from))...source.length - pattern.length + 1)
			if (matchesAt(source, pattern, index))
				return index;
		return -1;
	}

	/** Last occurrence starting at or before `from`. */
	static function lastByteIndexOf(source:std.bytes.Bytes, needle:String, from:Int):Int {
		var pattern = std.bytes.Bytes.ofString(needle),
			index = Math.trunc(Math.min(from, source.length - pattern.length));
		while (index >= 0) {
			if (matchesAt(source, pattern, index))
				return index;
			index--;
		}
		return -1;
	}

	static function matchesAt(source:std.bytes.Bytes, pattern:std.bytes.Bytes, index:Int):Bool {
		for (offset in 0...pattern.length)
			if (source.get(index + offset) != pattern.get(offset))
				return false;
		return true;
	}

	static function fieldTypeProjection(entry:Dynamic, qualifiedType:String):String {
		for (child in ClangAstTools.children(entry)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var annotation = annotationSource(entry, child);
			if (annotation.contains("hxi:nullable_utf8"))
				return "nullable<utf8>";
			if (annotation.contains("hxi:utf8"))
				return "utf8";
		}
		return mapType(qualifiedType);
	}

	static function hasAnnotation(node:Dynamic, expected:String):Bool {
		var file:Null<String> = ClangAstTools.stringField(node, "_hxiFile");
		if (file == null || !DiskFiles.exists(file))
			return false;
		for (child in ClangAstTools.children(node)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var range:Dynamic = ClangAstTools.field(child, "range"),
				begin:Dynamic = ClangAstTools.field(range, "begin"),
				end:Dynamic = ClangAstTools.field(range, "end"),
				spellingBegin:Dynamic = ClangAstTools.field(begin, "spellingLoc"),
				spellingEnd:Dynamic = ClangAstTools.field(end, "spellingLoc");
			if (spellingBegin == null)
				spellingBegin = begin;
			if (spellingEnd == null)
				spellingEnd = end;
			if (sourceRange(file, spellingBegin, spellingEnd).contains(expected))
				return true;
		}
		return false;
	}

	static function annotationMacroArgument(node:Dynamic, expected:String):Null<String> {
		for (child in ClangAstTools.children(node)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr"
				|| !annotationSource(node, child).contains(expected))
				continue;
			return expansionArgument(node, child);
		}
		return null;
	}

	static function annotationSource(node:Dynamic, annotation:Dynamic):String {
		var range:Dynamic = ClangAstTools.field(annotation, "range"),
			begin:Dynamic = ClangAstTools.field(range, "begin"),
			end:Dynamic = ClangAstTools.field(range, "end"),
			spellingBegin:Dynamic = ClangAstTools.field(begin, "spellingLoc"),
			spellingEnd:Dynamic = ClangAstTools.field(end, "spellingLoc"),
			file = ClangAstTools.stringField(node, "_hxiFile");
		if (file == null)
			return "";
		return sourceRange(file, spellingBegin == null ? begin : spellingBegin,
			spellingEnd == null ? end : spellingEnd);
	}

	static function expansionArgument(node:Dynamic, annotation:Dynamic, ?argumentPattern:String):Null<String> {
		var range:Dynamic = ClangAstTools.field(annotation, "range"),
			begin:Dynamic = ClangAstTools.field(range, "begin"),
			expansion:Dynamic = ClangAstTools.field(begin, "expansionLoc"),
			offset:Dynamic = ClangAstTools.field(expansion, "offset"),
			file = ClangAstTools.stringField(expansion, "file");
		if (offset == null)
			return null;
		if (file == null)
			file = ClangAstTools.stringField(node, "_hxiFile");
		if (file == null)
			return null;
		// Clang reports byte offsets; slice the raw bytes so non-ASCII text earlier in the header cannot shift them.
		var invocation = byteSlice(DiskFiles.readBytes(file), offset, offset + 256),
			argument = Regex.compile("^[A-Za-z_][A-Za-z0-9_]*\\s*\\(\\s*("
				+ (argumentPattern == null ? "[A-Za-z_][A-Za-z0-9_]*" : argumentPattern) + ")\\s*\\)").unwrap();
		return argument.find(invocation)?.group(1);
	}

	static function sourceRange(defaultFile:String, begin:Dynamic, end:Dynamic):String {
		var start:Dynamic = ClangAstTools.field(begin, "offset"),
			finish:Dynamic = ClangAstTools.field(end, "offset"),
			tokenLength:Dynamic = ClangAstTools.field(end, "tokLen");
		if (start == null || finish == null)
			return "";
		var sourceFile:Null<String> = ClangAstTools.stringField(begin, "file"),
			source = DiskFiles.readBytes(sourceFile == null ? defaultFile : sourceFile);
		return byteSlice(source, start, finish + (tokenLength == null ? 1 : tokenLength));
	}

	static function functionPointer(type:String):Null<{arguments:Array<String>, result:String, callConvention:String}> {
		var callConvention = callingConvention(type);
		type = stripCallingConvention(type);
		var pattern = Regex.compile("^(.+)\\(\\s*\\*\\s*\\)\\s*\\((.*)\\)$").unwrap();
		var found = pattern.find(type.trim());
		if (found == null)
			return null;
		var arguments = (found.group(2) ?? "").trim();
		return {
			result: (found.group(1) ?? "").trim(),
			arguments: (arguments == ""
				|| arguments == "void") ? [] : [for (argument in arguments.split(",")) argument.trim()],
			callConvention: callConvention
		};
	}

	static function callingConvention(type:String):String
		return type.contains("__attribute__((stdcall))") || type.contains("__stdcall") ? "stdcall" : "cdecl";

	/**
		A function type without the annotation macro clang spells in front of it
		when a calling convention makes it a macro-qualified type, as in
		`MK_RETURNS_SPAN(count) const double *(handle) __attribute__((cdecl))`.
		Apple's clang spells the macro without its arguments, `MK_RETURNS_SPAN const double *(handle) ...`:
		a bare leading name is the macro only when what follows it is the desugared type.
	 **/
	static function withoutMacroQualifier(type:String, desugared:Null<String>):String {
		if (desugared == null || desugared == type)
			return type;
		var qualifier = Regex.compile("^[A-Za-z_][A-Za-z0-9_]*\\([^()]*\\)\\s+").unwrap();
		var macroCall = qualifier.find(type);
		if (macroCall != null)
			return type.removePrefix(macroCall.value());
		var bare = Regex.compile("^[A-Za-z_][A-Za-z0-9_]*\\s+").unwrap();
		var name = bare.find(type);
		return name != null && type.removePrefix(name.value()) == desugared ? desugared : type;
	}

	static function stripCallingConvention(type:String):String {
		type = type.replace(" __attribute__((stdcall))", "");
		type = type.replace(" __attribute__((cdecl))", "");
		type = type.replace(" __stdcall", "");
		type = type.replace(" __cdecl", "");
		return type.trim();
	}

	static function mapType(value:String):String {
		value = value.trim();
		if (value.endsWith(" _Nullable"))
			return 'nullable<${mapType(value.removeSuffix(" _Nullable"))}>';
		if (value.endsWith(" _Nonnull"))
			return mapType(value.removeSuffix(" _Nonnull"));
		if (value.endsWith("]")) {
			var array = value.splitOnceLast("[");
			if (array == null || array.after == "]")
				throw new InternalError('Unsupported flexible array type "$value"');
			return 'array<${mapType(array.before)}, ${array.after.removeSuffix("]")}>';
		}
		if (value.endsWith("*")) {
			var pointee = value.removeSuffix("*").trim(),
				qualifiedPointer = Regex.compile("^(.*)\\*\\s*const$").unwrap();
			var found = qualifiedPointer.find(pointee);
			if (found != null)
				return 'ptr<const<ptr<${mapType(found.group(1) ?? "")}>>>';
			return 'ptr<${mapType(pointee)}>';
		}
		if (value.startsWith("const "))
			return 'const<${mapType(value.removePrefix("const "))}>';
		return switch value {
			case "hxi_utf8": "utf8";
			case "hxi_nullable_utf8": "nullable<utf8>";
			case "void": "void";
			case "char": "c_char";
			case "signed char": "c_schar";
			case "unsigned char": "c_uchar";
			case "short": "c_short";
			case "unsigned short": "c_ushort";
			case "int": "c_int";
			case "unsigned int": "c_uint";
			case "long": "c_long";
			case "unsigned long": "c_ulong";
			case "long long": "c_long_long";
			case "unsigned long long": "c_ulong_long";
			case "_Bool": "c_bool";
			case "float": "f32";
			case "double": "f64";
			case "int8_t": "i8";
			case "uint8_t": "u8";
			case "int16_t": "i16";
			case "uint16_t": "u16";
			case "int32_t": "i32";
			case "uint32_t": "u32";
			case "int64_t": "i64";
			case "uint64_t": "u64";
			case "intptr_t": "isize";
			case "uintptr_t": "usize";
			case "size_t": "usize";
			default: value.startsWith("struct ")
				? value.removePrefix("struct ") : value.removePrefix("enum ");
		}
	}

	static function parseLayouts(text:String):Map<String, CLayout> {
		return ClangRecordLayouts.parse(text);
	}

	static function constantValue(node:Dynamic):Null<String> {
		var value:Null<String> = ClangAstTools.stringField(node, "value");
		if (value != null)
			return value;
		for (child in ClangAstTools.children(node)) {
			value = constantValue(child);
			if (value != null)
				return value;
		}
		return null;
	}

	static function projectedConstantValue(node:Dynamic):Null<String> {
		var value = constantValue(node);
		if (value == null || !Regex.compile("^-?[0-9]+$").unwrap().isMatch(value))
			return value;
		return projectedIntegerValue(node, value);
	}

	static function projectedIntegerValue(node:Dynamic, value:String, allowUnsigned64:Bool = false):String {
		if (allowUnsigned64 && value.startsWith("-")) {
			var parsedNegative = parseProjectedInt64(value);
			if (Int64.compare(parsedNegative, parseProjectedInt64("-9223372036854775808")) < 0)
				throw new InternalError('${ClangAstTools.declarationLocation(node)}: flag constant "$value" does not fit a 64-bit Haxe Int64');
			return Int64.toStr(parsedNegative);
		}
		if (allowUnsigned64 && compareDecimal(value, "9223372036854775807") > 0) {
			if (compareDecimal(value, "18446744073709551615") > 0)
				throw new InternalError('${ClangAstTools.declarationLocation(node)}: flag constant "$value" does not fit a 64-bit unsigned integer');
			value = "-" + subtractDecimal("18446744073709551616", value);
			return Int64.toStr(parseProjectedInt64(value));
		}
		var parsed = parseProjectedInt64(value),
			minimum = Int64.parseString("-2147483648"),
			maximum = Int64.parseString(allowUnsigned64 ? "9223372036854775807" : "4294967295");
		if (Int64.compare(parsed, minimum) < 0 || Int64.compare(parsed, maximum) > 0)
			throw new InternalError('${ClangAstTools.declarationLocation(node)}: untyped constant "$value" does not fit a ${allowUnsigned64 ? "64-bit" : "32-bit"} Haxe Int');
		if (!allowUnsigned64 && Int64.compare(parsed, Int64.parseString("2147483647")) > 0)
			parsed = Int64.sub(parsed, Int64.parseString("4294967296"));
		return Int64.toStr(parsed);
	}

	static function parseProjectedInt64(value:String):Int64
		return value == "-9223372036854775808" ? Int64.make(-2147483648, 0) : Int64.parseString(value);

	static function compareDecimal(left:String, right:String):Int {
		left = stripDecimalZeros(left);
		right = stripDecimalZeros(right);
		if (left.byteLength() != right.byteLength())
			return left.byteLength() < right.byteLength() ? -1 : 1;
		return left < right ? -1 : left > right ? 1 : 0;
	}

	static function subtractDecimal(left:String, right:String):String {
		var leftBytes = left.utf8Bytes(), rightBytes = right.utf8Bytes();
		var result = new StringBuilder(), borrow = 0, rightIndex = rightBytes.length - 1;
		for (index in 0...leftBytes.length) {
			var leftDigit = leftBytes.get(leftBytes.length - index - 1) - "0".code,
				rightDigit = rightIndex >= 0 ? rightBytes.get(rightIndex--) - "0".code : 0,
				digit = leftDigit - rightDigit - borrow;
			borrow = digit < 0 ? 1 : 0;
			if (digit < 0)
				digit += 10;
			result.appendChar("0".code + digit);
		}
		var digits = result.toString().utf8Bytes(), reversed = new StringBuilder();
		for (index in 0...digits.length)
			reversed.appendChar(digits.get(digits.length - index - 1));
		return stripDecimalZeros(reversed.toString());
	}

	static function stripDecimalZeros(value:String):String {
		var bytes = value.utf8Bytes(), index = 0;
		while (index + 1 < bytes.length && bytes.get(index) == "0".code)
			index++;
		return value.slice(bytes.textIndex(index));
	}

	/** Returns the fixed-width enum type named by an hxi:enum annotation. */
	static function enumAnnotation(node:Dynamic):Null<String>
		return integerAnnotation(node, "hxi:enum:", "enum");

	static function flagsAnnotation(node:Dynamic):Null<String>
		return integerAnnotation(node, "hxi:flags:", "flags");

	static function integerAnnotation(node:Dynamic, marker:String, kind:String):Null<String> {
		for (child in ClangAstTools.children(node)) {
			if (ClangAstTools.stringField(child, "kind") != "AnnotateAttr")
				continue;
			var source = annotationSource(node, child);
			if (!source.contains(marker))
				continue;
			var direct = Regex.compile(marker + "([A-Za-z_][A-Za-z0-9_]*)").unwrap();
			var found = direct.find(source);
			if (found != null)
				return found.group(1);
			var argument = expansionArgument(node, child);
			if (argument != null)
				return argument;
			throw new InternalError('${ClangAstTools.declarationLocation(node)}: could not resolve annotated $kind type');
		}
		return null;
	}

	static function enumAlias(name:String, declarations:Array<Dynamic>):Dynamic {
		for (declaration in declarations)
			if (ClangAstTools.stringField(declaration, "kind") == "TypedefDecl"
				&& ClangAstTools.stringField(declaration, "name") == name)
				return declaration;
		return null;
	}

	static function key(value:Dynamic):String
		return '${ClangAstTools.field(value, "kind")}' + ":"
			+ '${ClangAstTools.stringField(value, "name") == null ? ClangAstTools.field(value,
			"_hxiEnumName") : ClangAstTools.field(value, "name")}';

	static function isUserDeclaration(node:Dynamic, roots:Array<String>, currentFile:String):Bool {
		var location:Dynamic = ClangAstTools.field(node, "loc");
		if (location == null)
			return false;
		currentFile = ClangAstTools.pathKey(currentFile);
		for (root in roots)
			if (currentFile == ClangAstTools.pathKey(root)
				|| currentFile.startsWith(ClangAstTools.pathKey(root) + "/"))
				return true;
		return false;
	}
}
