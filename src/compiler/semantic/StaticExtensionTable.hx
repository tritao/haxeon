package compiler.semantic;

import compiler.syntax.Ast.AstVisibility;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.modules.ModuleState;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import runtime.ValueText;

/** What holds the static functions a `using` makes extensions: a class, an abstract, or a module's own functions. */
enum StaticExtensionOwnerKind {
	ClassStatics;
	TypeStatics;
	ModuleFunctions;
}

/** One holder of extensions: `name` is the qualified class or abstract, or the module for its module-level functions. */
typedef StaticExtensionOwner = {
	final name:String;
	final kind:StaticExtensionOwnerKind;
}

/** A declaration of a module that `using` or `@:using` reads: its name, visibility, metadata, position and static functions. */
private typedef ModuleDeclaration = {
	final name:String;
	final isPrivate:Bool;
	final metadata:Array<AstMetadata>;
	final start:Int;
	final kind:Null<StaticExtensionOwnerKind>;
	final statics:Array<AstFunction>;
	final isAlias:Bool;
}

/** An owner a `using` resolved to, with the key of the static functions it declares (`keyOfModule`). */
private typedef ResolvedOwner = {
	final owner:StaticExtensionOwner;
	final key:String;
}

/** A `using path;` or `@:using(path)` reference as written in a module, with its byte span in the source file. */
typedef UsingReference = {
	final path:String;
	final start:Int;
	final end:Int;
}

/** A type declaration's `@:using(...)` references in a module (`StaticExtensionOutline`). */
typedef TypeUsingOutline = {
	final typeName:String;
	final isAlias:Bool;
	final references:Array<UsingReference>;
}

/** One declaration of a module as `StaticExtensionTable.resolve` and `offeredKey` read it. */
typedef OfferedDeclarationOutline = {
	final name:String;
	final canonicalName:String;
	final isPrivate:Bool;
	final isAlias:Bool;
	final kind:Null<StaticExtensionOwnerKind>;
	final staticsBody:String;
}

/**
 * Everything `StaticExtensionTable.build`, `resolve` and `offeredKey` read of one module, persisted in `ModuleOutline` so
 * `ProgramNames` and `StaticExtensionTable` build without parsing unchanged restored modules.
 */
class StaticExtensionOutline {
	public final packageName:Null<String>;
	public final usings:Array<UsingReference>;
	public final typeUsings:Array<TypeUsingOutline>;
	public final declarations:Array<OfferedDeclarationOutline>;
	public final moduleFunctionsKey:Null<String>;

	public function new(packageName:Null<String>, usings:Array<UsingReference>, typeUsings:Array<TypeUsingOutline>,
			declarations:Array<OfferedDeclarationOutline>, moduleFunctionsKey:Null<String>) {
		this.packageName = packageName;
		this.usings = usings;
		this.typeUsings = typeUsings;
		this.declarations = declarations;
		this.moduleFunctionsKey = moduleFunctionsKey;
	}

	/** What `StaticExtensionTable.offeredKey` produces for this module, derived without re-storing the string. */
	public function offeredKey():String {
		var parts:Array<String> = [];
		for (declaration in declarations)
			parts.push((declaration.isPrivate ? "private " : "") + (declaration.isAlias ? "typedef " : "")
				+ ValueText.of(declaration.kind) + " " + declaration.name + declaration.staticsBody);
		if (moduleFunctionsKey != null)
			parts.push(moduleFunctionsKey);
		return parts.join("\n");
	}

	/** `--check-reuse`: whether this outline matches `other` in every field it persists. */
	public function same(other:StaticExtensionOutline):Bool {
		if (other == this)
			return true;
		if (packageName != other.packageName || moduleFunctionsKey != other.moduleFunctionsKey)
			return false;
		if (!sameReferences(usings, other.usings))
			return false;
		if (typeUsings.length != other.typeUsings.length)
			return false;
		for (index in 0...typeUsings.length) {
			var left = typeUsings[index], right = other.typeUsings[index];
			if (left.typeName != right.typeName || left.isAlias != right.isAlias
				|| !sameReferences(left.references, right.references))
				return false;
		}
		if (declarations.length != other.declarations.length)
			return false;
		for (index in 0...declarations.length) {
			var left = declarations[index], right = other.declarations[index];
			if (left.name != right.name || left.canonicalName != right.canonicalName
				|| left.isPrivate != right.isPrivate || left.isAlias != right.isAlias || left.kind != right.kind
				|| left.staticsBody != right.staticsBody)
				return false;
		}
		return true;
	}

	public function write(output:QueryStoreWriter):Void {
		output.flag(packageName != null);
		if (packageName != null)
			output.text(packageName);
		writeReferences(output, usings);
		output.count(typeUsings.length);
		for (entry in typeUsings) {
			output.text(entry.typeName);
			output.flag(entry.isAlias);
			writeReferences(output, entry.references);
		}
		output.count(declarations.length);
		for (declaration in declarations) {
			output.text(declaration.name);
			output.text(declaration.canonicalName);
			output.flag(declaration.isPrivate);
			output.flag(declaration.isAlias);
			output.count(encodeKind(declaration.kind));
			output.text(declaration.staticsBody);
		}
		output.flag(moduleFunctionsKey != null);
		if (moduleFunctionsKey != null)
			output.text(moduleFunctionsKey);
	}

	public static function read(input:QueryStoreReader):StaticExtensionOutline {
		var packageName = input.flag() ? input.text() : null;
		var usings = readReferences(input);
		var typeUsings:Array<TypeUsingOutline> = [
			for (_ in 0...input.count()) {
				typeName: input.text(),
				isAlias: input.flag(),
				references: readReferences(input)
			}
		];
		var declarations:Array<OfferedDeclarationOutline> = [
			for (_ in 0...input.count()) {
				name: input.text(),
				canonicalName: input.text(),
				isPrivate: input.flag(),
				isAlias: input.flag(),
				kind: decodeKind(input.count()),
				staticsBody: input.text()
			}
		];
		var moduleFunctionsKey = input.flag() ? input.text() : null;
		return new StaticExtensionOutline(packageName, usings, typeUsings, declarations, moduleFunctionsKey);
	}

	static function writeReferences(output:QueryStoreWriter, refs:Array<UsingReference>):Void {
		output.count(refs.length);
		for (ref in refs) {
			output.text(ref.path);
			output.int(ref.start);
			output.int(ref.end);
		}
	}

	static function readReferences(input:QueryStoreReader):Array<UsingReference>
		return [for (_ in 0...input.count()) {path: input.text(), start: input.int(), end: input.int()}];

	static function sameReferences(left:Array<UsingReference>, right:Array<UsingReference>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].path != right[index].path || left[index].start != right[index].start
				|| left[index].end != right[index].end)
				return false;
		return true;
	}

	static function encodeKind(kind:Null<StaticExtensionOwnerKind>):Int
		return switch kind {
			case null: 0;
			case ClassStatics: 1;
			case TypeStatics: 2;
			case ModuleFunctions: 3;
		};

	static function decodeKind(tag:Int):Null<StaticExtensionOwnerKind>
		return switch tag {
			case 1: ClassStatics;
			case 2: TypeStatics;
			case 3: ModuleFunctions;
			default: null;
		};
}

/**
 * Where each module's `using` and each type's `@:using` find static extensions, in the order Haxe 4.3.7 tries them
 * (`typing/fields.ml`, `context/display/importHandling.ml`):
 *
 * - A module's list starts with its last `using`: each `using` is put in front of the ones before it. Within one `using` of a
 *   module that declares several types, the last type comes first, and the module's own functions come after all of them.
 *   Private types are left out, as Haxe's `handle_using` leaves them out.
 * - A type's `@:using(A, B)` list is kept the same way, B before A. A class's base class and interfaces add theirs after its own;
 *   the typer follows them (`StaticExtensions`), so this table holds a type's own list only.
 *
 * Modules are keyed by their source file's path, which is what a call's span names: the typer finds the list of the module whose
 * code it types from the call itself, also inside a generic function's specialization, whose code is its declaring module's.
 */
class StaticExtensionTable {
	/** Each module's extensions, by the path of its source file. */
	final modules:Map<String, Array<StaticExtensionOwner>>;

	/** The typedefs that declare `@:using`, by qualified name, sorted: their extensions apply to values of the types they name. */
	public final aliases:Array<String>;

	/** Each type's own `@:using` extensions, by its qualified name. */
	final types:Map<String, Array<StaticExtensionOwner>>;

	/** The modules a `using` or `@:using` resolved to: what the table reads of them is their `offeredKey`. */
	public final resolvedModules:Map<String, Bool>;

	public function new(modules:Map<String, Array<StaticExtensionOwner>>,
			types:Map<String, Array<StaticExtensionOwner>>, moduleKeys:Map<String, String>,
			extendedTypes:Map<String, Array<String>>, ?aliases:Array<String>, ?resolvedModules:Map<String, Bool>) {
		this.aliases = aliases == null ? [] : aliases;
		this.resolvedModules = resolvedModules == null ? [] : resolvedModules;
		this.modules = modules;
		this.types = types;
		this.moduleKeys = moduleKeys;
		this.extendedTypes = extendedTypes;
	}

	public static function empty():StaticExtensionTable
		return new StaticExtensionTable([], [], [], []);

	/** The extensions of the module whose source file is `path`, first tried first. */
	public function ofModule(path:String):Array<StaticExtensionOwner> {
		var owners = modules.get(path);
		return owners == null ? [] : owners;
	}

	/** The extensions `@:using` declares on the type `name` itself, first tried first. */
	public function ofType(name:String):Array<StaticExtensionOwner> {
		var owners = types.get(name);
		return owners == null ? [] : owners;
	}

	/**
	 * A key of what module `name` declares of extensions: its `using` list, with the static functions each of its owners declares
	 * and their signatures as written, and what each `@:using` of its types resolved to. When it changes, the module's bodies are
	 * typed again (SemanticAssembly): a `using` added or removed, or a static function an owner gains, can change what a call that
	 * is still written the same resolves to. A body of any module that calls through a type's `@:using` reads that itself: the
	 * type's shape, the typedefs that have one (`DeclarationFacts.KIND_EXTENDED_ALIASES`) and the signatures it looked for. So a
	 * module's key says nothing of the program's other types, and holds in another program that has the module.
	 */
	public function keyOfModule(name:String):String
		return moduleKeys.get(name) ?? "";

	/** `keyOfModule` of each module that has one. */
	final moduleKeys:Map<String, String>;

	/** The types with `@:using` each module declares, by module name, for the modules that declare one. */
	public final extendedTypes:Map<String, Array<String>>;

	/**
	 * Resolves the `using` declarations and `@:using` metadata of the modules `names`. A path that names no module or type of
	 * the program is an error at the `using`, as in Haxe.
	 */
	public static function build(states:Map<String, ModuleState>, names:Array<String>):StaticExtensionTable {
		var modules:Map<String, Array<StaticExtensionOwner>> = [],
			types:Map<String, Array<StaticExtensionOwner>> = [],
			moduleKeys:Map<String, String> = [],
			extendedTypes:Map<String, Array<String>> = [],
			aliases:Array<String> = [],
			resolved:Map<String, Bool> = [];
		// Gives module `name` the extensions its type `typeName` resolved to.
		function extend(name:String, typeName:String, isAlias:Bool, owners:Array<ResolvedOwner>):Void {
			if (owners.length == 0)
				return;
			types.set(typeName, [for (owner in owners) owner.owner]);
			if (isAlias)
				aliases.push(typeName);
			var extended = extendedTypes.get(name);
			if (extended == null)
				extendedTypes.set(name, extended = []);
			extended.push(typeName);
			var resolvedTo = [for (owner in owners) ValueText.of(owner.owner.kind) + " " + owner.owner.name];
			moduleKeys.set(name, (moduleKeys.get(name) ?? "") + "|" + typeName + "=" + resolvedTo.join(";"));
		}
		for (name in names) {
			var state = states.get(name);
			if (state == null)
				continue;
			if (state.ast == null) {
				var outline = state.outline;
				if (outline == null)
					continue;
				var ext = outline.staticExtensions;
				if (ext.usings.length > 0) {
					var owners:Array<ResolvedOwner> = [];
					for (used in ext.usings)
						owners = resolve(states, used.path, ext.packageName,
							new SourceSpan(state.source, used.start, used.end), resolved).concat(owners);
					modules.set(state.source.path, [for (owner in owners) owner.owner]);
					moduleKeys.set(name, [for (owner in owners) owner.key].join(";"));
				}
				for (entry in ext.typeUsings) {
					var owners:Array<ResolvedOwner> = [];
					for (ref in entry.references)
						owners = resolve(states, ref.path, ext.packageName,
							new SourceSpan(state.source, ref.start, ref.end), resolved).concat(owners);
					extend(name, entry.typeName, entry.isAlias, owners);
				}
				continue;
			}
			var ast = state.parsedAst();
			if (ast.usings != null && ast.usings.length > 0) {
				var owners:Array<ResolvedOwner> = [];
				for (used in ast.usings)
					owners = resolve(states, used.path, ast.packageName, used.span, resolved).concat(owners);
				modules.set(state.source.path, [for (owner in owners) owner.owner]);
				moduleKeys.set(name, [for (owner in owners) owner.key].join(";"));
			}
			for (declaration in declarationsOf(ast)) {
				var owners:Array<ResolvedOwner> = [];
				for (entry in declaration.metadata)
					if (entry.name == "using")
						for (argument in entry.arguments) {
							var path = expressionPath(argument);
							if (path == null)
								throw new CompileError(new Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION,
									"dot path expected", entry.span));
							owners = resolve(states, path, ast.packageName, entry.span, resolved).concat(owners);
						}
				extend(name, ModuleCanonicalizer.typePath(name, ast.packageName, declaration.name,
					declaration.isPrivate ? AstVisibility.Private : AstVisibility.Public), declaration.isAlias, owners);
			}
		}
		std.Comparison.sort(aliases);
		return new StaticExtensionTable(modules, types, moduleKeys, extendedTypes, aliases, resolved);
	}

	/**
	 * What `using path` brings, first tried first. As in Haxe, `pack.Module` names a module, and `pack.Module.Type` (a dotted path
	 * whose next-to-last part starts upper case) one type of it. An unqualified path is looked for in the using module's package
	 * first, then at the top level.
	 */
	static function resolve(states:Map<String, ModuleState>, path:String, packageName:Null<String>, span:SourceSpan,
			resolved:Map<String, Bool>):Array<ResolvedOwner> {
		var parts = path.split("."),
			subType:Null<String> = null,
			modulePath = path;
		if (parts.length >= 2 && isUpperCase(parts[parts.length - 2])) {
			subType = parts.pop();
			modulePath = parts.join(".");
		}
		var module:Null<ModuleState> = null;
		if (packageName != null && !modulePath.contains("."))
			module = states.get(packageName + "." + modulePath);
		if (module == null)
			module = states.get(modulePath);
		if (module == null || (module.ast == null && module.outline == null))
			throw new CompileError(new Diagnostic(DiagnosticCode.MISSING_MODULE, 'Type not found : $path', span));
		resolved.set(module.name, true);
		var owners:Array<ResolvedOwner> = [];
		if (module.ast == null && module.outline != null) {
			var ext = module.outline.staticExtensions, declaredSubType = false;
			for (declaration in ext.declarations) {
				if (subType != null && declaration.name == subType)
					declaredSubType = true;
				if (subType == null ? !declaration.isPrivate : declaration.name == subType) {
					var kind = declaration.kind;
					if (kind != null) {
						var resolvedKind:StaticExtensionOwnerKind = kind;
						owners.unshift({
							owner: {name: declaration.canonicalName, kind: resolvedKind},
							key: declaration.canonicalName + declaration.staticsBody
						});
					}
				}
			}
			if (subType != null && owners.length == 0 && !declaredSubType)
				throw new CompileError(new Diagnostic(DiagnosticCode.MISSING_MODULE,
					'Module $modulePath does not define type $subType', span));
			var moduleFunctionsKey = ext.moduleFunctionsKey;
			if (subType == null && moduleFunctionsKey != null) {
				var key:String = moduleFunctionsKey;
				owners.push({
					owner: {name: module.name, kind: ModuleFunctions},
					key: key
				});
			}
			return owners;
		}
		var ast = module.parsedAst();
		for (declaration in declarationsOf(ast))
			if (subType == null ? !declaration.isPrivate : declaration.name == subType) {
				var kind = declaration.kind;
				if (kind != null) {
					var resolvedKind:StaticExtensionOwnerKind = kind;
					var name = ModuleCanonicalizer.typePath(module.name, ast.packageName, declaration.name,
						declaration.isPrivate ? AstVisibility.Private : AstVisibility.Public);
					owners.unshift({
						owner: {name: name, kind: resolvedKind},
						key: ownerKey(name, declaration.statics, ast)
					});
				}
			}
		if (subType != null && owners.length == 0 && !declares(ast, subType))
			throw new CompileError(new Diagnostic(DiagnosticCode.MISSING_MODULE,
				'Module $modulePath does not define type $subType', span));
		if (subType == null && ast.functions.length > 0)
			owners.push({
				owner: {name: module.name, kind: ModuleFunctions},
				key: ownerKey(module.name, ast.functions, ast)
			});
		return owners;
	}

	/** The `using`s of a module and its types' `@:using` paths, as written, with its package they are resolved from. */
	public static function usingsKey(ast:AstProgram):String {
		var parts = [ast.packageName == null ? "" : ast.packageName];
		if (ast.usings != null)
			for (used in ast.usings)
				parts.push("using " + used.path);
		for (path in metadataPaths(ast))
			parts.push("@:using " + path);
		return parts.join("\n");
	}

	/**
	 * What a `using` of module `name` (`ast`) reads of it: each declaration's name, privacy, kind and static functions as written
	 * (`ownerKey`), and its own functions.
	 */
	public static function offeredKey(name:String, ast:AstProgram):String {
		var parts:Array<String> = [];
		for (declaration in declarationsOf(ast))
			parts.push((declaration.isPrivate ? "private " : "") + (declaration.isAlias ? "typedef " : "")
				+ ValueText.of(declaration.kind) + " " + ownerKey(declaration.name, declaration.statics, ast));
		if (ast.functions.length > 0)
			parts.push(ownerKey(name, ast.functions, ast));
		return parts.join("\n");
	}

	/** `--check-reuse`: what the table holds for `names`, as text, to compare a kept table with one made afresh. */
	public function digest(names:Array<String>):String {
		var parts = [for (name in names) name + ":" + keyOfModule(name)];
		for (path => owners in modules)
			parts.push(path + "->" + [for (owner in owners) owner.name + "/" + ValueText.of(owner.kind)].join(","));
		for (name => owners in types)
			parts.push(name + "@" + [for (owner in owners) owner.name + "/" + ValueText.of(owner.kind)].join(","));
		std.Comparison.sort(parts);
		return parts.join("\n") + "|" + aliases.join(",");
	}

	/** The paths the `@:using` metadata of a module's types name, as written. */
	public static function metadataPaths(ast:AstProgram):Array<String> {
		var paths:Array<String> = [];
		for (declaration in declarationsOf(ast))
			for (entry in declaration.metadata)
				if (entry.name == "using")
					for (argument in entry.arguments) {
						var path = expressionPath(argument);
						if (path != null)
							paths.push(path);
					}
		return paths;
	}

	/** Extracts the static-extension outline of a parsed module (`ModuleOutline.of`). */
	public static function outlineOf(moduleName:String, ast:AstProgram):StaticExtensionOutline {
		var usings:Array<UsingReference> = ast.usings == null ? [] : [
			for (used in ast.usings)
				{path: used.path, start: used.span.start, end: used.span.end}
		];
		var typeUsings:Array<TypeUsingOutline> = [];
		var declarations:Array<OfferedDeclarationOutline> = [];
		for (declaration in declarationsOf(ast)) {
			var canonicalName = ModuleCanonicalizer.typePath(moduleName, ast.packageName, declaration.name,
				declaration.isPrivate ? AstVisibility.Private : AstVisibility.Public);
			declarations.push({
				name: declaration.name,
				canonicalName: canonicalName,
				isPrivate: declaration.isPrivate,
				isAlias: declaration.isAlias,
				kind: declaration.kind,
				staticsBody: staticsBody(declaration.statics, ast)
			});
			var refs:Array<UsingReference> = [];
			for (entry in declaration.metadata)
				if (entry.name == "using")
					for (argument in entry.arguments) {
						var path = expressionPath(argument);
						if (path != null) {
							var resolvedPath:String = path;
							refs.push({path: resolvedPath, start: entry.span.start, end: entry.span.end});
						}
					}
			if (refs.length > 0)
				typeUsings.push({typeName: canonicalName, isAlias: declaration.isAlias, references: refs});
		}
		var moduleFunctionsKey = ast.functions.length > 0 ? ownerKey(moduleName, ast.functions, ast) : null;
		return new StaticExtensionOutline(ast.packageName, usings, typeUsings, declarations, moduleFunctionsKey);
	}

	static function ownerKey(name:String, statics:Array<AstFunction>, ast:AstProgram):String
		return name + staticsBody(statics, ast);

	static function staticsBody(statics:Array<AstFunction>, ast:AstProgram):String
		return "{" + [
			for (fn in statics)
				(fn.visibility == AstVisibility.Unwritten ? "" : fn.visibility.modifier() + " ")
				+ SemanticSignature.parsedFunction(fn, ast.aliases)
				+ (fn.metadata == null ? "" : [for (entry in fn.metadata) "@" + entry.name].join(""))
		].join(",") + "}";

	/**
	 * A module's declarations in source order (the parser groups them by kind), each with the kind of extensions it holds and its
	 * static functions: a class's or an abstract's, or none for an enum, enum abstract or interface, whose `@:using` this table
	 * still reads.
	 */
	static function declarationsOf(ast:AstProgram):Array<ModuleDeclaration> {
		var result:Array<ModuleDeclaration> = [];
		for (declaration in ast.classes)
			// The classes ModuleFields and TypeStatics generate (`Mod$fields`, `A$statics`) hold variables, not extensions.
			if (!declaration.name.contains("$"))
				result.push({
					isAlias: false,
					name: declaration.name,
					isPrivate: declaration.visibility == AstVisibility.Private,
					metadata: declaration.metadata,
					start: declaration.span.start,
					kind: ClassStatics,
					statics: [for (method in declaration.methods) if (method.isStatic) method]
				});
		for (declaration in ast.abstracts)
			result.push({
				isAlias: false,
				name: declaration.name,
				isPrivate: false,
				metadata: declaration.metadata == null ? [] : declaration.metadata,
				start: declaration.span.start,
				kind: TypeStatics,
				statics: [for (method in declaration.methods) if (method.isStatic) method]
			});
		for (declaration in ast.enums)
			result.push({
				isAlias: false,
				name: declaration.name,
				isPrivate: false,
				metadata: declaration.metadata,
				start: declaration.span.start,
				kind: null,
				statics: []
			});
		// A typedef's `@:using` applies to the values of the type it names (`StaticExtensions`).
		for (declaration in ast.aliases)
			result.push({
				name: declaration.name,
				isPrivate: declaration.visibility == AstVisibility.Private,
				metadata: declaration.metadata,
				start: declaration.span.start,
				kind: null,
				statics: [],
				isAlias: true
			});
		for (declaration in ast.interfaces)
			result.push({
				isAlias: false,
				name: declaration.name,
				isPrivate: false,
				metadata: [],
				start: declaration.span.start,
				kind: null,
				statics: []
			});
		result.sort((left, right) -> left.start - right.start);
		return result;
	}

	static function declares(ast:AstProgram, name:String):Bool {
		for (alias in ast.aliases)
			if (alias.name == name)
				return true;
		for (declaration in declarationsOf(ast))
			if (declaration.name == name)
				return true;
		return false;
	}

	static function isUpperCase(part:String):Bool {
		var code = part.isEmpty() ? -1 : part.codePointAt(part.startIndex());
		return code >= "A".code && code <= "Z".code;
	}

	static function expressionPath(expression:AstExpression):Null<String>
		return switch expression {
			case Variable(name, _): name;
			case Member(object, name, _):
				var prefix = expressionPath(object);
				prefix == null ? null : prefix + "." + name;
			default: null;
		};
}
