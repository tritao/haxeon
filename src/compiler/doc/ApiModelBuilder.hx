package compiler.doc;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.SourcePackages;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.doc.ApiModel.ApiDeclaration;
import compiler.doc.ApiModel.ApiInheritedDocumentation;
import compiler.doc.ApiModel.ApiMember;
import compiler.doc.ApiModel.ApiModule;
import compiler.doc.ApiModel.ApiSource;
import compiler.doc.ApiModel.ApiType;
import compiler.doc.ApiModel.ApiTypeParameter;
import compiler.doc.Documentation.DocumentationComment;
import compiler.doc.Documentation;
import compiler.doc.Documentation.DocumentationTools;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.semantic.EnumConstants;
import compiler.semantic.TypeStatics;
import compiler.semantic.InterfaceFieldAccessors;
import compiler.semantic.ModuleFields;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast;
import compiler.syntax.AstPredicates;
import compiler.syntax.Parser;
import compiler.types.Type.CompilerType;
import haxe.ds.ObjectMap;
import haxe.io.Path;

private typedef ApiOwner = {
	final name:String;
	final span:SourceSpan;
	final typeParameters:Array<String>;
	final typeConstraints:Null<Array<AstTypeConstraint>>;

	/** Written `internal`: described with its visibility, which the reference leaves out. */
	final isInternal:Bool;
}

/** Projects the semantic program and its source-bearing declarations into the public API. */
class ApiModelBuilder {
	final semantic:SemanticProgram;
	final modules:Map<String, String> = [];
	final comments = new ObjectMap<SourceFile, Array<DocumentationComment>>();
	final roots:Array<String>;

	/** The packages sources belong to. */
	final packages:SourcePackages;

	/** Where a source is that the program read from another file of the same text, by that file (`build`). */
	final relocated:Map<String, String>;

	/** The directory the standard library's directory is in, the SDK's (or the checkout's), or null when not known. */
	final standardLibraryHome:Null<String>;

	/**
	 * The model of `semantic`, whose `described` modules are the API. A source of the standard library is given relative to the
	 * directory `standardLibrary` is in (`stdlib/StringTools.hx`, `lib/portable/portable/toml/TomlParser.hx`), so a reader finds it in
	 * the SDK or the repository. A source in one of `packages` is given relative to that package's root; any other relative to
	 * the source root of `roots` that holds it. `relocated` names the file a source is given for in place of the one read, for a
	 * program that shares its sources with others (`compiler.driver.SharedChecks`), and `within` the modules of that program, when
	 * `semantic` has more; null for all of them.
	 */
	public static function build(semantic:SemanticProgram, modules:Map<String, ModuleState>, roots:Array<String>,
			described:Array<String>, ?packages:SourcePackages, ?standardLibrary:String,
			onlyDescribed:Bool = false, ?relocated:Map<String, String>, ?within:Map<String, Bool>):ApiModel
		return new ApiModelBuilder(semantic, modules, roots, packages ?? new SourcePackages([]), standardLibrary,
			relocated).model(described, onlyDescribed ? [for (name in described) name => true] : within);

	function new(semantic:SemanticProgram, states:Map<String, ModuleState>, roots:Array<String>,
			packages:SourcePackages, standardLibrary:Null<String>, ?relocated:Map<String, String>) {
		this.semantic = semantic;
		this.relocated = relocated ?? [];
		standardLibraryHome = standardLibrary == null ? null
			: Path.addTrailingSlash(Path.directory(Path.removeTrailingSlashes(SourcePackages.absolute(standardLibrary))));
		for (state in states)
			modules.set(state.source.path, state.name);
		this.roots = [for (root in roots) Path.addTrailingSlash(SourcePackages.absolute(root))];
		this.roots.sort((left, right) -> right.length - left.length);
		this.packages = packages;
	}

	function model(described:Array<String>, filter:Null<Map<String, Bool>>):ApiModel {
		var types:Array<ApiDeclaration> = [],
			program = semantic.program,
			modules = new Map<String, ApiModule>();
		function keep(span:SourceSpan):Bool {
			var allowed = filter;
			return allowed == null || allowed.exists(moduleName(span));
		}
		function moduleOf(span:SourceSpan):Array<ApiMember> {
			var path = moduleName(span), module = modules.get(path);
			if (module == null) {
				var location = locate(span.file, path);
				module = {path: path, packageName: location.name, file: location.file, members: []};
				modules.set(path, module);
			}
			return module.members;
		}
		for (decl in program.classes) {
			if (!keep(decl.span))
				continue;
			// A module's own variables are stored as the statics of a hidden class (`ModuleFields`): they are the module's.
			if (decl.name == ModuleFields.storageName(moduleName(decl.span))) {
				var members = moduleOf(decl.span);
				for (member in moduleVariables(decl))
					members.push(member);
				continue;
			}
			var described = classDeclaration(decl);
			if (described != null)
				types.push(described);
		}
		for (decl in program.interfaces)
			if (decl.visibility != AstVisibility.Private && keep(decl.span))
				types.push(interfaceDeclaration(decl));
		for (decl in program.aliases)
			if (decl.visibility != AstVisibility.Private && keep(decl.span))
				types.push(aliasDeclaration(decl));
		for (decl in program.enums)
			if (decl.visibility != AstVisibility.Private && keep(decl.span))
				types.push(enumDeclaration(decl));
		for (decl in program.abstracts)
			if (decl.visibility != AstVisibility.Private && keep(decl.span))
				types.push(abstractDeclaration(decl));
		// A module's functions are named after it (`pack.Mod.f`); none can be private.
		for (fn in program.functions) {
			if (!keep(fn.span))
				continue;
			var module = moduleName(fn.span),
				prefix = module + ".",
				name = StringTools.startsWith(fn.name, prefix) ? fn.name.substr(prefix.length) : fn.name,
				_ = semantic.signatures.get(fn.name) ?? fn;
			moduleOf(fn.span).push(moduleFunction(fn, name));
		}
		types.sort((left, right) -> Reflect.compare(left.path, right.path));
		// A module's variables and functions come from two lists; together they keep the order the source declares them in.
		var records = [for (module in modules) module];
		for (module in records)
			haxe.ds.ArraySort.sort(module.members,
				(left, right) -> left.source.position.line - right.source.position.line);
		records.sort((left, right) -> Reflect.compare(left.path, right.path));
		return {version: 1, described: described.copy(), modules: records, types: types};
	}

	/**
	 * The description of the type named `path` (canonical), as `model` gives it, built alone: what the editor shows for one
	 * declaration (`LanguageService`). Null for a private type or none of that name.
	 */
	public function typeNamed(path:String):Null<ApiDeclaration> {
		var tables = semantic.declarations;
		if (tables.classes.exists(path))
			return classDeclaration(tables.classes.get(path));
		if (tables.interfaces.exists(path))
			return interfaceDeclaration(tables.interfaces.get(path));
		if (tables.aliases.exists(path)) {
			var alias = tables.aliases.get(path);
			return alias.visibility == AstVisibility.Private ? null : aliasDeclaration(alias);
		}
		if (tables.enums.exists(path))
			return enumDeclaration(tables.enums.get(path));
		if (tables.abstracts.exists(path))
			return abstractDeclaration(tables.abstracts.get(path));
		return null;
	}

	/** The module-level function or variable `name` of the module `module`, as its module record holds it. */
	public function moduleMember(module:String, name:String):Null<ApiMember> {
		var fn = semantic.signatures.get(module + "." + name);
		if (fn != null)
			return moduleFunction(fn, name);
		var storage = semantic.declarations.classes.exists(ModuleFields.storageName(module))
			? semantic.declarations.classes.get(ModuleFields.storageName(module)) : null;
		if (storage == null)
			return null;
		for (member in moduleVariables(storage))
			if (member.name == name)
				return member;
		return null;
	}

	/** A builder for describing declarations one at a time, from the semantic program an analysis keeps. */
	public static function of(semantic:SemanticProgram, modules:Map<String, ModuleState>):ApiModelBuilder
		return new ApiModelBuilder(semantic, modules, [], new SourcePackages([]), null);

	function moduleVariables(storage:AstClass):Array<ApiMember>
		return fields(ownerInfo(storage.name, storage.span, storage.typeParameters, storage.typeConstraints),
			storage.fields,
			true);

	function moduleFunction(fn:AstFunction, name:String):ApiMember
		return callable(fn, semantic.signatures.get(fn.name) ?? fn, name, "function", true, fn.name, new Map());

	function classDeclaration(decl:AstClass):Null<ApiDeclaration> {
		if (decl.visibility == AstVisibility.Private || TypeStatics.ownerOf(decl.name) != null)
			return null;
		var owner = ownerInfo(decl.name, decl.span, decl.typeParameters, decl.typeConstraints,
			decl.visibility.isInternal()),
			isExtern = decl.isExtern == true,
			publicByDefault = isExtern || has(decl.metadata, "publicFields"),
			members = fields(owner, decl.fields, publicByDefault);
		addMethods(members, owner, decl.methods, publicByDefault);
		return declaration(owner, isExtern ? "extern" : "class", decl.metadata, isExtern, members,
			decl.base == null ? [] : [decl.base], decl.interfaces, null, null, null, decl.isAbstract == true);
	}

	function interfaceDeclaration(decl:AstInterface):ApiDeclaration {
		var owner = ownerInfo(decl.name, decl.span, decl.typeParameters, decl.typeConstraints,
			decl.visibility.isInternal()),
			members = fields(owner, decl.fields, true);
		addMethods(members, owner, decl.methods, true);
		return declaration(owner, "interface", decl.documentationMetadata, false, members, decl.bases);
	}

	function aliasDeclaration(decl:AstTypeAlias):ApiDeclaration
		return declaration(ownerInfo(decl.name, decl.span, decl.typeParameters, decl.typeConstraints,
			decl.visibility.isInternal()),
			"typedef",
			decl.metadata,
			false, [], null, null, decl.type);

	function enumDeclaration(decl:AstEnum):ApiDeclaration {
		var owner = ownerInfo(decl.name, decl.span, decl.typeParameters, decl.typeConstraints,
			decl.visibility.isInternal()),
			scope = parametersIn(decl.name, decl.typeParameters),
			result = ApiTypeEncoder.encode(TInstance(compiler.types.Type.NominalKind.Enum, DeclarationId.of(decl.name),
				[for (parameter in decl.typeParameters) scope.get(parameter)
				?? TTypeParameter(DeclarationId.of(decl.name),
				parameter)])),
			members:Array<ApiMember> = [for (entry in decl.cases) {source: source(entry.span, entry.metadata),
				kind: "enumConstructor",
				name: entry.name,
				isStatic: true,
				arguments: [for (parameter in entry.params) {
					name: parameter.name,
					type: typeOf(parameter.type,
						() -> semantic.declarations.declaredTypes.enumParameterType(parameter, scope),
						parameter.span,
						scope),
					optional: parameter.optional,
					defaultValue: null
				}],
				result: result,
				typeParameters: [],
				constants: (decl.constants == null
				|| decl.constants.length == 0) ? null : [for (constant in decl.constants) {
					var given = null;
					for (value in entry.constants ?? [])
						if (value.name == constant.name)
							given = value.value;
					var valueExpr = given ?? constant.defaultValue;
					{
						name: constant.name,
						value: valueExpr != null ? expressionText(valueExpr) : "",
						isDefault: given == null
					};
				}]}];
		// Its static variables are kept in a storage class (`TypeStatics`); its members are private unless written public.
		var storage = semantic.declarations.classes.get(TypeStatics.storageName(decl.name));
		if (storage != null)
			members = members.concat(fields(ownerInfo(storage.name, storage.span, storage.typeParameters,
				storage.typeConstraints), storage.fields, false));
		// A per-case constant reads as a final field; its getter is no method of the API (`EnumConstants`).
		for (constant in decl.constants ?? [])
			if (constant.visibility.reachable(false))
				members.push({
					source: source(constant.span, constant.metadata, constant.visibility.isInternal()),
					kind: "field",
					name: constant.name,
					isStatic: false,
					isFinal: true,
					type: typeOf(constant.type,
						() -> semantic.declarations.resolve(constant.type, constant.span, scope),
						constant.span, scope),
					overrides: null
				});
		addMethods(members, owner,
			[for (method in decl.methods ?? []) if (!EnumConstants.isGetter(method.name)) method],
			false);
		return declaration(owner, "enum", decl.metadata, false, members, null, decl.conformances);
	}

	function abstractDeclaration(decl:AstAbstract):ApiDeclaration {
		var owner = ownerInfo(decl.name, decl.span, decl.typeParameters, decl.typeConstraints,
			decl.visibility.isInternal()),
			isExtern = decl.isExtern == true,
			publicByDefault = isExtern || has(decl.metadata, "publicFields"),
			members = fields(owner, decl.fields, publicByDefault),
			storage = semantic.declarations.classes.exists(TypeStatics.storageName(decl.name))
				? semantic.declarations.classes.get(TypeStatics.storageName(decl.name)) : null;
		if (storage != null)
			members = members.concat(fields(ownerInfo(storage.name, storage.span, storage.typeParameters,
				storage.typeConstraints),
				storage.fields, publicByDefault));
		addMethods(members, owner, decl.methods, publicByDefault, true);
		// A raw-value enum reads as an enum whose cases carry codes, with the synthesized rawValue and fromRaw().
		if (decl.isRawEnum == true) {
			var result:ApiType = {kind: "named", path: decl.name, arguments: []},
				raw = resolve(decl.underlying, decl.span, parametersIn(decl.name, []));
			var cases:Array<ApiMember> = [for (value in decl.values ?? []) {source: source(value.span, value.metadata),
				kind: "enumConstructor",
				name: value.name,
				isStatic: true,
				arguments: [],
				result: result,
				typeParameters: [],
				// An omitted code is a literal the parser made at the case's name, so it prints from its value.
				rawValue: switch value.value {
					case IntegerLiteral(code, _) | HexBitsLiteral(code, _): Std.string(code);
					case StringLiteral(code, _): haxe.Json.stringify(code);
					default: expressionText(value.value);
				}
			}];
			var synthesized:Array<ApiMember> = [
				{
					source: synthesizedSource(decl.span, "The case's code."),
					kind: "property",
					name: "rawValue",
					isStatic: false,
					type: raw,
					get: "get",
					set: "never"
				},
				{
					source: synthesizedSource(decl.span, "The case whose code is `raw`, or null when no case has it."),
					kind: "method",
					name: "fromRaw",
					isStatic: true,
					arguments: [{name: "raw", type: raw, optional: false, defaultValue: null}],
					result: {kind: "builtin", path: "Null", arguments: [result]},
					typeParameters: []
				}
			];
			return declaration(owner, "enum", decl.metadata, isExtern, cases.concat(synthesized).concat(members), null,
				decl.conformances, decl.underlying, [], []);
		}
		var values = decl.values;
		if (values != null) {
			var result:ApiType = {
				kind: "named",
				path: decl.name,
				arguments: [for (name in decl.typeParameters)
					ApiTypeEncoder.encode(TTypeParameter(DeclarationId.of(decl.name), name))]
			};
			for (value in values)
				if (value.visibility != AstVisibility.Private)
					members.push({
						source: source(value.span, value.metadata),
						kind: "enumValue",
						name: value.name,
						isStatic: true,
						type: result
					});
		}
		return declaration(owner, "abstract", decl.metadata, isExtern, members, null, decl.conformances,
			decl.underlying,
			decl.fromTypes, decl.toTypes);
	}

	static function ownerInfo(name:String, span:SourceSpan, typeParameters:Array<String>,
			typeConstraints:Null<Array<AstTypeConstraint>>, isInternal:Null<Bool> = false):ApiOwner
		return {
			name: name,
			span: span,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints,
			isInternal: isInternal == true
		};

	function declaration(owner:ApiOwner, kind:String, metadata:Null<Array<AstMetadata>>, isExtern:Bool,
			members:Array<ApiMember>, ?supertypes:Array<AstType>, ?interfaces:Array<AstType>, ?underlying:AstType,
			?from:Array<AstType>, ?to:Array<AstType>, isAbstract:Bool = false):ApiDeclaration {
		// Members stay in the order the source declares them, which is how their author grouped them.
		var scope = parametersIn(owner.name, owner.typeParameters);
		return {
			source: source(owner.span, metadata, owner.isInternal),
			path: owner.name,
			module: moduleName(owner.span),
			packageName: locate(owner.span.file, moduleName(owner.span)).name,
			kind: kind,
			isExtern: isExtern,
			isAbstract: isAbstract,
			typeParameters: parameters(owner.typeParameters, owner.typeConstraints, scope),
			supertypes: resolveAll(supertypes, owner.span, scope),
			interfaces: resolveAll(interfaces, owner.span, scope),
			underlying: underlying == null ? null : resolve(underlying, owner.span, scope),
			from: resolveAll(from, owner.span, scope),
			to: resolveAll(to, owner.span, scope),
			members: members
		};
	}

	function fields(owner:ApiOwner, fields:Array<AstField>, publicByDefault:Bool):Array<ApiMember> {
		var members:Array<ApiMember> = [], scope = parametersIn(owner.name, owner.typeParameters);
		for (field in fields) {
			if (!field.visibility.reachable(publicByDefault))
				continue;
			var span = field.declarationSpan ?? field.span,
				type = typeOf(field.type, () -> semantic.declarations.types.fieldType(owner.name, field, scope), span,
					scope);
			if (field.readAccess == null && field.writeAccess == null)
				members.push({
					source: source(span, field.metadata, field.visibility.isInternal()),
					kind: "field",
					name: field.name,
					isStatic: field.isStatic,
					isFinal: field.isFinal,
					type: type,
					overrides: field.isStatic ? null : overridden(owner.name, field.name),
					inherited: field.isStatic ? null : inheritedFor(owner.name, field.name, span, field.metadata)
				});
			else
				members.push({
					source: source(span, field.metadata, field.visibility.isInternal()),
					kind: "property",
					name: field.name,
					isStatic: field.isStatic,
					type: type,
					get: access(field.readAccess),
					set: access(field.writeAccess),
					overrides: field.isStatic ? null : overridden(owner.name, field.name),
					inherited: field.isStatic ? null : inheritedFor(owner.name, field.name, span, field.metadata)
				});
		}
		return members;
	}

	function addMethods(members:Array<ApiMember>, owner:ApiOwner, methods:Array<AstFunction>, publicByDefault:Bool,
			isAbstract:Bool = false):Void {
		var declared = semantic.signaturesByOwner.get(owner.name);
		for (method in methods) {
			// A class's copy of an interface default is documented where it is written: the interface's method has a default.
			if (has(method.metadata, InterfaceFieldAccessors.GENERATED) || method.interfaceDefault != null)
				continue;
			// An interface's method written private is public to its implementers but left out of the API.
			var isPublic = method.visibility == AstVisibility.Unwritten ? (method.isOverride == true
				? inheritedVisibility(owner.name, method.name) : publicByDefault) : method.visibility.reachable(false);
			var operatorText = isAbstract && method.isStatic ? annotationArguments(method.metadata, "op") : [],
				conversion:Null<String> = isAbstract && method.isStatic && has(method.metadata, "from") ? "from"
					: isAbstract && has(method.metadata, "to") ? "to" : null;
			if (!isPublic && operatorText.length == 0 && conversion == null)
				continue;
			var signature = declared == null ? method : declared.get(method.name) ?? method,
				member = callable(method, signature, method.name, method.name == "new" ? "constructor" : "method",
					method.isStatic, owner.name + "." + method.name, parametersIn(owner.name, owner.typeParameters),
					method.isStatic || method.name == "new" ? null : overridden(owner.name, method.name));
			if (isPublic)
				members.push(member);
			if (operatorText.length > 0)
				members.push({
					source: member.source, kind: "operator", name: operatorText[0], operatorText: operatorText[0],
					isStatic: method.isStatic,
					arguments: member.arguments, result: member.result, typeParameters: member.typeParameters
				});
			if (conversion != null) {
				var conversionName:String = conversion;
				members.push({
					source: member.source, kind: "conversion", name: conversionName, conversion: conversionName,
					isStatic: method.isStatic,
					arguments: member.arguments, result: member.result, typeParameters: member.typeParameters
				});
			}
		}
	}

	/**
	 * A method or a module's function as a member named `name`: `signature` is its checked declaration (inferred types
	 * filled), `method` the source one, and `qualified` owns its type parameters, added to the owner's `scope`.
	 */
	function callable(method:AstFunction, signature:AstFunction, name:String, kind:String, isStatic:Bool,
			qualified:String,
			scope:Map<String, CompilerType>, ?overrides:String):ApiMember {
		var scope = scope.copy();
		for (parameter in method.typeParameters ?? [])
			scope.set(parameter, TTypeParameter(DeclarationId.of(qualified), parameter));
		var types = semantic.declarations.types,
			argumentTypes = types.argumentTypes(signature, scope);
		return {source: source(method.span, method.metadata, method.visibility.isInternal()),
			kind: kind,
			name: name,
			isStatic: isStatic,
			isAbstract: method.isAbstract == true ? true : null,
			hasDefault: method.isDefault == true ? true : null,
			arguments: [for (index in 0...method.arguments.length) {
				var argument = method.arguments[index], optional = AstPredicates.isOptionalArgument(argument);
				{
					name: argument.name,
					type: typeOf(argument.type,
						() -> optional ? declaredOptional(argumentTypes[index]) : argumentTypes[index], argument.span,
						scope),
					optional: optional,
					defaultValue: argument.defaultValue == null ? null
						: sourceText(argument.defaultValueSpan ?? Parser.expressionSpan(argument.defaultValue))
				};
			}],
				result: typeOf(method.result, () -> types.resultType(signature, scope), method.span, scope),
				typeParameters: parameters(method.typeParameters ?? [], method.typeConstraints, scope),
				overrides: overrides,
				inherited: (overrides == null
				|| hasComment(method.span, method.metadata)) ? null : inheritedFrom(overrides, name)};
	}

	/**
	 * The supertype whose member `name` the member `name` of `owner` overrides or implements, which documents it when it
	 * has no comment of its own: as Javadoc looks, the interfaces `owner` implements (each with its own bases) before its
	 * superclass chain. Null for a member that declares something new.
	 */
	function overridden(owner:String, name:String, ?visited:Map<String, Bool>):Null<String> {
		var seen = visited ?? [owner => true];
		for (supertype in directSupertypes(owner)) {
			if (seen.exists(supertype))
				continue;
			seen.set(supertype, true);
			if (declares(supertype, name))
				return supertype;
			var found = overridden(supertype, name, seen);
			if (found != null)
				return found;
		}
		return null;
	}

	/**
	 * The comment that documents the instance member `name` of `owner` when it has none of its own: that of the member it
	 * overrides or implements, followed up the hierarchy as `overridden` finds it. Null when none has a comment.
	 */
	public function inheritedDocumentation(owner:String, name:String):Null<Documentation> {
		var supertype = overridden(owner, name),
			found = supertype == null ? null : inheritedComment(supertype, name);
		return found == null ? null : found.documentation;
	}

	/**
	 * The comment of the member `name` that `supertype` declares, or, when it has none, of the one that member overrides,
	 * followed up the hierarchy; with the supertype that declares it. Null when none has a comment.
	 */
	function inheritedComment(supertype:String, name:String):Null<{from:String, documentation:Documentation}> {
		var current:Null<String> = supertype;
		var seen:Map<String, Bool> = [];
		while (current != null && !seen.exists(current)) {
			seen.set(current, true);
			var declared = instanceMember(current, name);
			var doc = declared == null ? null : commentAt(declared.span, declared.metadata);
			if (doc != null && doc.lines.length > 0)
				return {from: current, documentation: doc};
			current = overridden(current, name);
		}
		return null;
	}

	/** What documents the member `name` of `supertype`'s line that a member with no comment inherits, as the model gives it. */
	function inheritedFrom(supertype:String, name:String):Null<ApiInheritedDocumentation> {
		var found = inheritedComment(supertype, name);
		return found == null ? null : {from: found.from, documentation: DocumentationTools.forApi(found.documentation)};
	}

	/** The comment the instance member `name` of `owner`, declared at `span`, inherits when it has none of its own. */
	function inheritedFor(owner:String, name:String, span:SourceSpan,
			metadata:Null<Array<AstMetadata>>):Null<ApiInheritedDocumentation> {
		if (hasComment(span, metadata))
			return null;
		var supertype = overridden(owner, name);
		return supertype == null ? null : inheritedFrom(supertype, name);
	}

	function hasComment(span:SourceSpan, metadata:Null<Array<AstMetadata>>):Bool
		return commentAt(span, metadata).lines.length > 0;

	/** Where the class or interface `path` declares the instance member `name`, if it does. */
	function instanceMember(path:String, name:String):Null<{span:SourceSpan, metadata:Null<Array<AstMetadata>>}> {
		var tables = semantic.declarations, fields:Array<AstField> = [], methods:Array<AstFunction> = [];
		if (tables.classes.exists(path)) {
			fields = tables.classes.get(path).fields;
			methods = tables.classes.get(path).methods;
		} else if (tables.interfaces.exists(path)) {
			fields = tables.interfaces.get(path).fields;
			methods = tables.interfaces.get(path).methods;
		}
		for (field in fields)
			if (field.name == name && !field.isStatic)
				return {span: field.declarationSpan ?? field.span, metadata: field.metadata};
		for (method in methods)
			if (method.name == name && !method.isStatic)
				return {span: method.span, metadata: method.metadata};
		return null;
	}

	/** A class's or an interface's direct supertypes, its interfaces before its superclass. */
	function directSupertypes(path:String):Array<String> {
		var tables = semantic.declarations, types:Array<AstType> = [], span = null, scope = null;
		if (tables.classes.exists(path)) {
			var decl = tables.classes.get(path);
			types = decl.interfaces.concat(decl.base == null ? [] : [decl.base]);
			span = decl.span;
			scope = parametersIn(decl.name, decl.typeParameters);
		} else if (tables.interfaces.exists(path)) {
			var decl = tables.interfaces.get(path);
			types = decl.bases;
			span = decl.span;
			scope = parametersIn(decl.name, decl.typeParameters);
		}
		if (span == null || scope == null)
			return [];
		var paths:Array<String> = [];
		for (type in types)
			switch tables.resolve(type, span, scope) {
				case TInstance(_, resolved, _): paths.push(resolved.name);
				case _:
			}
		return paths;
	}

	function declares(path:String, name:String):Bool
		return instanceMember(path, name) != null;

	function inheritedVisibility(owner:String, name:String):Bool {
		var decl = semantic.declarations.classes.get(owner);
		var seen:Map<String, Bool> = [owner => true];
		while (decl != null && decl.base != null) {
			var path = switch semantic.declarations.resolve(decl.base, decl.span,
				parametersIn(decl.name, decl.typeParameters)) {
					case TInstance(_, path, _): path;
					default: break;
				};
			if (seen.exists(path.name))
				break;
			seen.set(path.name, true);
			decl = semantic.declarations.classes.get(path.name);
			var methods = semantic.signaturesByOwner.get(path.name),
				method = methods == null ? null : methods.get(name);
			if (method != null && (method.visibility != AstVisibility.Unwritten || method.isOverride != true))
				return method.visibility.reachable(false);
		}
		return true;
	}

	function parameters(names:Array<String>, constraints:Null<Array<AstTypeConstraint>>,
			scope:Map<String, CompilerType>):Array<ApiTypeParameter>
		return [for (name in names) {
			name: name,
			constraints: [for (constraint in constraints ?? [])
				if (constraint.parameter == name) resolve(constraint.type, constraint.span, scope)]
		}];

	static function parametersIn(owner:String, parameters:Array<String>):Map<String, CompilerType>
		return [for (name in parameters) name => TTypeParameter(DeclarationId.of(owner), name)];

	function resolveAll(types:Null<Array<AstType>>, span:SourceSpan, scope:Map<String, CompilerType>):Array<ApiType>
		return [for (type in types ?? []) resolve(type, span, scope)];

	function resolve(type:AstType, span:SourceSpan, scope:Map<String, CompilerType>):ApiType
		return typeOf(type, () -> semantic.declarations.resolve(type, span, scope), span, scope);

	/**
	 * The type `written` in the source as a reader should see it: a typedef it names stays that name (`ButtonOptions`, not
	 * its fields), as do typedefs named inside it, with everything else resolved as the typer resolved it; the typedef's own
	 * declaration carries what it stands for. Where nothing is written (an inferred type) `resolved` gives the checked type.
	 * Names are canonical here, so a name is the typedef's when the declaration index has a typedef of that name and no type
	 * parameter in scope takes it.
	 */
	function typeOf(written:Null<AstType>, resolved:() -> CompilerType, span:SourceSpan,
			scope:Map<String, CompilerType>,
			depth:Int = 0):ApiType {
		inline function inner(type:AstType):ApiType
			return typeOf(type, () -> semantic.declarations.resolve(type, span, scope), span, scope, depth + 1);
		var aliases = semantic.declarations.aliases;
		return switch written {
			case null | InferredType | ErrorType(_):
				ApiTypeEncoder.encode(resolved());
			case NamedType(name) if (!scope.exists(name) && aliases.exists(name)):
				{kind: "named", path: name, arguments: []};
			case AppliedType(name, arguments) if (!scope.exists(name) && aliases.exists(name)):
				{kind: "named", path: name, arguments: [for (argument in arguments) inner(argument)]};
			// Haxe's structural iteration types resolve to their method structure; a reader knows them by name.
			case AppliedType(name = "Iterator" | "Iterable" | "KeyValueIterator" | "KeyValueIterable", arguments)
				if (!scope.exists(name)):
				{kind: "builtin", path: name, arguments: [for (argument in arguments) inner(argument)]};
			case AppliedType(_, arguments):
				// A generic class, abstract or container: the resolved head, with the arguments as written when it keeps them.
				var head = ApiTypeEncoder.encode(resolved());
				(head.arguments != null && head.arguments.length == arguments.length
					&& (head.kind == "named" || head.kind == "builtin")) ? {
						kind: head.kind,
						path: head.path,
						arguments: [for (argument in arguments) inner(argument)]
					} : head;
			case ArrayType(element):
				{kind: "builtin", path: "Array", arguments: [inner(element)]};
			case MapType(key, value):
				{kind: "builtin", path: "Map", arguments: [inner(key), inner(value)]};
			case NullableType(element):
				{kind: "builtin", path: "Null", arguments: [inner(element)]};
			case FunctionType(arguments, result, flags):
				{
					kind: "function",
					arguments: [for (argument in arguments) inner(argument)],
					optional: [for (index in 0...arguments.length) compiler.syntax.ArgumentFlags.isOptional(flags,
						index)],
					result: inner(result)
				};
			case AnonymousType(fields):
				var ordered = fields.copy();
				ordered.sort((left, right) -> Reflect.compare(left.name, right.name));
				{
					kind: "anonymous",
					id: depth,
					fields: [for (field in ordered) {
						name: field.name,
						type: inner(field.type),
						optional: field.optional,
						isFinal: field.isFinal
					}]
				};
			case _:
				ApiTypeEncoder.encode(resolved());
		};
	}

	/** An optional argument's checked type is `Null<T>`; the model gives the type as declared, `T`, beside `optional`. */
	static function declaredOptional(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): element;
			case _: type;
		};

	/** The doc comment of the declaration at `span`, written before it or before its first annotation. */
	function commentAt(span:SourceSpan, metadata:Null<Array<AstMetadata>>):Documentation {
		var file = span.file, scanned = comments.get(file);
		if (scanned == null) {
			scanned = DocumentationTools.scan(file);
			comments.set(file, scanned);
		}
		var doc = DocumentationTools.forSpan(file, scanned, span);
		if (doc.lines.length == 0 && metadata != null && metadata.length > 0 && metadata[0].span.file.origin == file)
			doc = DocumentationTools.forSpan(file, scanned, metadata[0].span);
		return doc;
	}

	/** The source of a member the compiler synthesizes: the declaration's position, with `documentation` as its comment. */
	function synthesizedSource(span:SourceSpan, documentation:String):ApiSource
		return {
			visibility: "public",
			position: {file: locate(span.file, moduleName(span)).file, line: span.file.lineAt(span.start)},
			documentation: {markdown: documentation, tags: []},
			metadata: [],
			span: span
		};

	function source(span:SourceSpan, metadata:Null<Array<AstMetadata>>, isInternal:Null<Bool> = false):ApiSource {
		var file = span.file, doc = commentAt(span, metadata), annotations:Array<ApiModel.ApiAnnotation> = [];
		for (entry in metadata ?? []) {
			switch entry.name {
				case "deprecated" | "noCompletion":
					annotations.push({
						name: entry.name,
						arguments: [for (argument in entry.arguments) expressionText(argument)]
					});
				case "dox" if (entry.arguments.length == 1 && expressionText(entry.arguments[0]) == "hide"):
					annotations.push({name: entry.name, arguments: ["hide"]});
				default:
			}
		}
		return {
			visibility: isInternal == true ? "internal" : "public",
			position: {file: locate(file, moduleName(span)).file, line: file.lineAt(span.start)},
			documentation: doc.lines.length == 0 ? null : DocumentationTools.forApi(doc),
			metadata: annotations,
			span: span
		};
	}

	/**
	 * The package `file` belongs to, if any, and its path relative to that package's root, or else to its source root; the
	 * standard library's belongs to none, relative to `standardLibraryHome`.
	 */
	function locate(file:SourceFile, module:String):{name:Null<String>, file:String} {
		var physical = relocated.get(file.physicalPath) ?? file.physicalPath,
			path = SourcePackages.absolute(physical),
			home = standardLibraryHome;
		if (file.isStandardLibrarySource && home != null && StringTools.startsWith(path, home))
			return {name: null, file: path.substr(home.length)};
		var found = packages.locate(physical);
		return found != null ? {name: found.name, file: found.file} : {
			name: null,
			file: relativeFile(path, module)
		};
	}

	function relativeFile(path:String, module:String):String {
		for (root in roots)
			if (StringTools.startsWith(path, root))
				return path.substr(root.length);
		var logical = module.split(".").join("/") + ".hx";
		return StringTools.endsWith(path, "/" + logical) ? logical : Path.withoutDirectory(path);
	}

	function moduleName(span:SourceSpan):String
		return modules.get(span.file.path) ?? ModulePath.fromFile(Path.withoutDirectory(span.file.path));

	static function expressionText(expression:AstExpression):String {
		return sourceText(Parser.expressionSpan(expression));
	}

	static function sourceText(span:SourceSpan):String
		return span.file.slice(span.start, span.end);

	static function has(metadata:Null<Array<AstMetadata>>, name:String):Bool {
		for (entry in metadata ?? [])
			if (entry.name == name)
				return true;
		return false;
	}

	static function annotationArguments(metadata:Null<Array<AstMetadata>>, name:String):Array<String> {
		for (entry in metadata ?? [])
			if (entry.name == name)
				return [for (argument in entry.arguments) expressionText(argument)];
		return [];
	}

	static function access(policy:Null<AstFieldAccess>):String
		return switch policy {
			case null | DefaultAccess: "default";
			case NullAccess: "null";
			case NeverAccess: "never";
			case GetAccess: "get";
			case SetAccess: "set";
			case DynamicAccess: "dynamic";
		};
}
