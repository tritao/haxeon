package compiler.semantic;

import compiler.core.DiagnosticCode;
import compiler.core.Maps;
import compiler.modules.ModuleState;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.AstFunctions;

/** A type name as a module's source spells it, and the canonical name it declares. */
typedef SourceAlias = {
	final sourceName:String;
	final declarationName:String;
}

/**
 * A type's other name: a typedef without type parameters that names a type (`typedef Exception = Base`, how a compatibility
 * package gives a type its Haxe path), in a module that declares nothing else. Each of its source spellings names the target's
 * declaration, in every use: a `new`, an `extends`, a static, a `catch`. A module that also declares functions or variables
 * gives the name members of its own (`haxe.io.Bytes.ofString`, Haxe's, beside `std.bytes.Bytes.ofString`), so its typedef
 * stays a typedef: `Bytes.ofString` is the module's.
 */
typedef OtherName = {
	final sourceNames:Array<String>;

	/** The spellings the target can have in the typedef's module, in the order they are tried. */
	final targets:Array<String>;
}

/** A module-level variable: its path as a module member, where it is stored, and how other modules name it. */
private typedef ModuleField = {
	final path:String;
	final storage:String;
	final isInline:Bool;

	/** Whether the module's own class declares a static of the same name, which the variable then is through the class. */
	final typeStatic:Bool;
}

/**
 * What one module's parse gives the names every module sees (`ProgramNames`): the type names it declares, its enums' cases, its
 * module-level members, its inferred declarations and its `using`s. Made from the
 * parse whenever needed (`ModuleNames.parts`); only a digest of it is kept.
 */
class ModuleNameParts {
	public final aliases:Array<SourceAlias> = [];
	public final otherNames:Array<OtherName> = [];
	public final enumCases:Array<{type:String, cases:Array<String>}> = [];

	/** The module's `abstract(Float)` types that declare `unit` members, and their suffixes. */
	public final unitAbstracts:Array<{type:String, suffixes:Array<String>}> = [];

	/** The module's `abstract(Float)` types that declare a `dimension` clause. */
	public final dimensionalAbstracts:Array<String> = [];

	/** The module's public base `dimension` declarations: source spellings -> canonical dimension ID. */
	public final dimensionAliases:Array<SourceAlias> = [];

	/** The module's private base `dimension` declarations (canonical IDs). */
	public final privateDimensions:Array<String> = [];

	/** The module's import paths (`import pkg.Type;`, `import pkg.*;`) for unit suffix scope resolution. */
	public final unitImports:Array<String> = [];

	/** The module's declared package name, or null for the root package. */
	public final packageName:Null<String>;

	/** The canonical names of the declarations whose type is inferred from their own body or initializer. */
	public final inferred:Array<String> = [];

	/** The class statics declared inline, by path: pattern constants. */
	public final inlineStatics:Array<String> = [];

	/** The module's functions and variables by their paths as module members. */
	public final members:Array<String> = [];

	/** The canonical names of the module's private types, which no other module names (`ModuleCanonicalizer.typePath`). */
	public final privateTypes:Array<String> = [];

	final fields:Array<ModuleField> = [];

	/** The module's `using`s and its types' `@:using` paths (`StaticExtensionTable.usingsKey`). */
	final usings:String;

	public function new(moduleName:String, ast:Null<AstProgram>, ?precomputedUsings:String,
			?precomputedPackageName:String) {
		usings = ast == null
			? (precomputedUsings == null ? "" : precomputedUsings) : StaticExtensionTable.usingsKey(ast);
		packageName = ast == null ? precomputedPackageName : ast.packageName;
		if (ast == null)
			return;
		var packageName = ast.packageName;
		for (imported in ast.imports)
			unitImports.push(imported.path);
		for (declaration in ast.aliases) {
			var first = aliases.length;
			addAlias(moduleName, declaration.name, packageName, declaration.visibility);
			if (declaration.typeParameters.length == 0 && declaresOnlyTypes(ast))
				switch declaration.type {
					case NamedType(target):
						otherNames.push({
							sourceNames: [for (index in first...aliases.length) aliases[index].sourceName],
							targets: targetSpellings(target, ast)
						});
					default:
				}
		}
		for (declaration in ast.enums) {
			addAlias(moduleName, declaration.name, packageName, declaration.visibility);
			enumCases.push({
				type: ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name, declaration.visibility),
				cases: [for (enumCase in declaration.cases) enumCase.name]
			});
		}
		for (declaration in ast.abstracts) {
			addAlias(moduleName, declaration.name, packageName, declaration.visibility);
			var values = declaration.values;
			if (values != null)
				enumCases.push({
					type: ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
						declaration.visibility),
					cases: [for (value in values) value.name]
				});
			var units = declaration.units;
			if (units != null && units.length > 0)
				unitAbstracts.push({
					type: ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
						declaration.visibility),
					suffixes: [for (unit in units) unit.name]
				});
			if (declaration.dimension != null)
				dimensionalAbstracts.push(ModuleCanonicalizer.typePath(moduleName, packageName, declaration.name,
					declaration.visibility));
		}
		var astDimensions = ast.dimensions;
		if (astDimensions != null)
			for (declaration in astDimensions)
				addDimensionAlias(moduleName, declaration.name, packageName, declaration.visibility);
		for (declaration in ast.interfaces)
			addAlias(moduleName, declaration.name, packageName, declaration.visibility);
		for (declaration in ast.classes)
			addAlias(moduleName, declaration.name, packageName, declaration.visibility);
		for (fn in ast.functions)
			if (AstFunctions.leavesSignatureToInference(fn))
				inferred.push(moduleName + "." + fn.name);
		for (classDecl in ast.classes) {
			var className = ModuleCanonicalizer.typePath(moduleName, packageName, classDecl.name, classDecl.visibility);
			for (field in classDecl.fields) {
				if (field.type == null)
					inferred.push(className + "." + field.name);
				if (field.isStatic && field.isInline)
					inlineStatics.push(className + "." + field.name);
			}
			for (method in classDecl.methods)
				if (AstFunctions.leavesSignatureToInference(method))
					inferred.push(className + "." + method.name);
		}
		for (abstractDecl in ast.abstracts) {
			var abstractName = ModuleCanonicalizer.typePath(moduleName, packageName, abstractDecl.name,
				abstractDecl.visibility);
			for (method in abstractDecl.methods)
				if (AstFunctions.leavesSignatureToInference(method))
					inferred.push(abstractName + "." + method.name);
		}
		for (fn in ast.functions)
			members.push(moduleName + "." + fn.name);
		var astFields = ast.fields;
		if (astFields != null) {
			var ownClass = null;
			for (decl in ast.classes)
				if (ModuleCanonicalizer.typePath(moduleName, packageName, decl.name, decl.visibility) == moduleName)
					ownClass = decl;
			for (field in astFields) {
				var path = moduleName + "." + field.name;
				members.push(path);
				fields.push({
					path: path,
					storage: ModuleFields.storageName(moduleName) + "." + field.name,
					isInline: field.isInline,
					typeStatic: ownClass != null && declaresStatic(ownClass, field.name)
				});
			}
		}
	}

	/** Writes these parts to a query store (`ModuleOutline.write`). */
	public function write(output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.text(usings);
		for (list in [inferred, inlineStatics, members, privateTypes]) {
			output.count(list.length);
			for (name in list)
				output.text(name);
		}
		output.count(aliases.length);
		for (alias in aliases) {
			output.text(alias.sourceName);
			output.text(alias.declarationName);
		}
		output.count(otherNames.length);
		for (entry in otherNames) {
			output.count(entry.sourceNames.length);
			for (name in entry.sourceNames)
				output.text(name);
			output.count(entry.targets.length);
			for (name in entry.targets)
				output.text(name);
		}
		output.count(enumCases.length);
		for (entry in enumCases) {
			output.text(entry.type);
			output.count(entry.cases.length);
			for (name in entry.cases)
				output.text(name);
		}
		output.count(fields.length);
		for (field in fields) {
			output.text(field.path);
			output.text(field.storage);
			output.flag(field.isInline);
			output.flag(field.typeStatic);
		}
		output.text(packageName == null ? "" : packageName);
		output.count(unitImports.length);
		for (path in unitImports)
			output.text(path);
		output.count(unitAbstracts.length);
		for (entry in unitAbstracts) {
			output.text(entry.type);
			output.count(entry.suffixes.length);
			for (suffix in entry.suffixes)
				output.text(suffix);
		}
		output.count(dimensionalAbstracts.length);
		for (type in dimensionalAbstracts)
			output.text(type);
		output.count(dimensionAliases.length);
		for (alias in dimensionAliases) {
			output.text(alias.sourceName);
			output.text(alias.declarationName);
		}
		output.count(privateDimensions.length);
		for (dim in privateDimensions)
			output.text(dim);
	}

	/** Reads parts written by `write` (`ModuleOutline.read`). */
	public static function read(input:compiler.query.QueryStore.QueryStoreReader):ModuleNameParts {
		var usings = input.text();
		var result = new ModuleNameParts("", null, usings);
		for (list in [result.inferred, result.inlineStatics, result.members, result.privateTypes])
			for (_ in 0...input.count())
				list.push(input.text());
		for (_ in 0...input.count())
			result.aliases.push({sourceName: input.text(), declarationName: input.text()});
		for (_ in 0...input.count()) {
			var sourceNames = [for (_ in 0...input.count()) input.text()];
			var targets = [for (_ in 0...input.count()) input.text()];
			result.otherNames.push({sourceNames: sourceNames, targets: targets});
		}
		for (_ in 0...input.count()) {
			var type = input.text();
			var cases = [for (_ in 0...input.count()) input.text()];
			result.enumCases.push({type: type, cases: cases});
		}
		for (_ in 0...input.count())
			result.fields.push({
				path: input.text(),
				storage: input.text(),
				isInline: input.flag(),
				typeStatic: input.flag()
			});
		var pkg = input.text();
		var withPkg = new ModuleNameParts("", null, usings, pkg.isEmpty() ? null : pkg);
		for (v in result.inferred) withPkg.inferred.push(v);
		for (v in result.inlineStatics) withPkg.inlineStatics.push(v);
		for (v in result.members) withPkg.members.push(v);
		for (v in result.privateTypes) withPkg.privateTypes.push(v);
		for (v in result.aliases) withPkg.aliases.push(v);
		for (v in result.otherNames) withPkg.otherNames.push(v);
		for (v in result.enumCases) withPkg.enumCases.push(v);
		for (v in result.fields) withPkg.fields.push(v);
		for (_ in 0...input.count())
			withPkg.unitImports.push(input.text());
		for (_ in 0...input.count()) {
			var type = input.text();
			var suffixes = [for (_ in 0...input.count()) input.text()];
			withPkg.unitAbstracts.push({type: type, suffixes: suffixes});
		}
		for (_ in 0...input.count())
			withPkg.dimensionalAbstracts.push(input.text());
		for (_ in 0...input.count())
			withPkg.dimensionAliases.push({sourceName: input.text(), declarationName: input.text()});
		for (_ in 0...input.count())
			withPkg.privateDimensions.push(input.text());
		return withPkg;
	}

	/** Feeds these names to `digest`, in order. */
	public function feed(digest:compiler.query.Digest):Void {
		digest.string(usings);
		for (list in [inferred, inlineStatics, members, privateTypes]) {
			digest.int(list.length);
			for (name in list)
				digest.string(name);
		}
		digest.int(aliases.length);
		for (alias in aliases)
			digest.string(alias.sourceName).string(alias.declarationName);
		digest.int(otherNames.length);
		for (entry in otherNames) {
			digest.int(entry.sourceNames.length);
			for (name in entry.sourceNames)
				digest.string(name);
			digest.int(entry.targets.length);
			for (name in entry.targets)
				digest.string(name);
		}
		digest.int(enumCases.length);
		for (entry in enumCases) {
			digest.string(entry.type).int(entry.cases.length);
			for (name in entry.cases)
				digest.string(name);
		}
		digest.int(fields.length);
		for (field in fields)
			digest.string(field.path).string(field.storage).bool(field.isInline).bool(field.typeStatic);
		digest.string(packageName == null ? "" : packageName);
		digest.int(unitImports.length);
		for (path in unitImports)
			digest.string(path);
		digest.int(unitAbstracts.length);
		for (entry in unitAbstracts) {
			digest.string(entry.type).int(entry.suffixes.length);
			for (suffix in entry.suffixes)
				digest.string(suffix);
		}
		digest.int(dimensionalAbstracts.length);
		for (type in dimensionalAbstracts)
			digest.string(type);
		digest.int(dimensionAliases.length);
		for (alias in dimensionAliases)
			digest.string(alias.sourceName).string(alias.declarationName);
		digest.int(privateDimensions.length);
		for (dim in privateDimensions)
			digest.string(dim);
	}

	static function declaresOnlyTypes(ast:AstProgram):Bool {
		var fields = ast.fields;
		return ast.functions.length == 0 && (fields == null || fields.length == 0);
	}

	/** The spellings `target`, written in `ast`'s module, can have: as an import names it, in the module's package, as written. */
	static function targetSpellings(target:String, ast:AstProgram):Array<String> {
		var dot = target.find("."),
			head = dot == null ? target : target.slice(target.startIndex(), dot),
			rest = dot == null ? "" : target.slice(dot);
		for (imported in ast.imports)
			if (!ModuleAnalyzer.isWildcardImport(imported.path)) {
				var alias = imported.alias;
				if ((alias != null ? alias : compiler.core.QualifiedName.last(imported.path)) == head)
					return [imported.path + rest];
			}
		var spellings:Array<String> = [];
		if (dot == null && ast.packageName != null)
			spellings.push(ast.packageName + "." + target);
		for (imported in ast.imports)
			if (ModuleAnalyzer.isWildcardImport(imported.path))
				spellings.push(ModuleAnalyzer.importModulePath(imported.path) + "." + target);
		spellings.push(target);
		return spellings;
	}

	function addAlias(moduleName:String, declarationName:String, packageName:Null<String>,
			visibility:compiler.syntax.Ast.AstVisibility):Void {
		// A private type is its module's alone: the module names it (ModuleCanonicalizer.addDeclaredTypeAliases), no path does.
		if (visibility == compiler.syntax.Ast.AstVisibility.Private) {
			privateTypes.push(ModuleCanonicalizer.typePath(moduleName, packageName, declarationName, visibility));
			return;
		}
		var canonicalName = ModuleCanonicalizer.qualifiedTypeName(packageName, declarationName);
		aliases.push({
			sourceName: ModuleCanonicalizer.sourceDeclarationPath(moduleName, declarationName),
			declarationName: canonicalName
		});
		// Haxe also permits spelling a module's primary declaration as Module.Module.
		// Keep the source spelling distinct from its canonical package-level type name.
		if (compiler.core.QualifiedName.last(moduleName) == declarationName)
			aliases.push({sourceName: moduleName + "." + declarationName, declarationName: canonicalName});
	}

	function addDimensionAlias(moduleName:String, declarationName:String, packageName:Null<String>,
			visibility:compiler.syntax.Ast.AstVisibility):Void {
		if (visibility == compiler.syntax.Ast.AstVisibility.Private) {
			privateDimensions.push(ModuleCanonicalizer.typePath(moduleName, packageName, declarationName, visibility));
			return;
		}
		var canonicalName = ModuleCanonicalizer.qualifiedTypeName(packageName, declarationName);
		dimensionAliases.push({
			sourceName: ModuleCanonicalizer.sourceDeclarationPath(moduleName, declarationName),
			declarationName: canonicalName
		});
		if (compiler.core.QualifiedName.last(moduleName) == declarationName)
			dimensionAliases.push({sourceName: moduleName + "." + declarationName, declarationName: canonicalName});
	}

	/** Adds this module's parts to `names`, which is made from the modules in order. */
	public function addTo(names:ProgramNames, moduleName:String):Void {
		var moduleAliases:Array<SourceAlias> = [];
		names.aliasesByModule.set(moduleName, moduleAliases);
		for (alias in aliases) {
			names.sourceTypeAliases.set(alias.sourceName, alias.declarationName);
			moduleAliases.push(alias);
		}
		if (dimensionAliases.length > 0) {
			var moduleDimensions:Array<SourceAlias> = [];
			names.dimensionsByModule.set(moduleName, moduleDimensions);
			for (alias in dimensionAliases) {
				names.sourceDimensionAliases.set(alias.sourceName, alias.declarationName);
				moduleDimensions.push(alias);
			}
		}
		for (dim in privateDimensions)
			names.privateDimensionModules.set(dim, moduleName);
		for (entry in enumCases)
			names.enumCasesByType.set(entry.type, entry.cases);
		for (name in inferred)
			names.inferredDeclarations.set(name, true);
		for (path in inlineStatics)
			names.patternConstants.set(path, true);
		for (path in members)
			names.moduleMembers.set(path, true);
		for (name in privateTypes)
			names.privateTypeModules.set(name, moduleName);
		for (field in fields) {
			names.moduleFieldStorage.set(field.path, field.storage);
			if (field.isInline)
				names.patternConstants.set(field.storage, true);
			if (field.typeStatic)
				names.moduleTypeStatics.set(field.path, true);
		}
	}

	/** This module's part of the alias universe (`ProgramNames.universe`) that the program-wide maps do not give. */
	public function addUniverse(universe:Array<String>):Void {
		for (path in inlineStatics)
			universe.push("inline " + path);
		for (field in fields) {
			if (field.isInline)
				universe.push("inline " + field.path);
			universe.push("field " + field.path);
			if (field.typeStatic)
				universe.push("static " + field.path);
		}
	}

	/** Whether class `decl` declares a static field or method `name`. */
	static function declaresStatic(decl:AstClass, name:String):Bool {
		for (field in decl.fields)
			if (field.isStatic && field.name == name)
				return true;
		for (method in decl.methods)
			if (method.isStatic && method.name == name)
				return true;
		return false;
	}
}

/**
 * What one module's parse gives the names every module sees, as a digest of its parts (`ModuleNameParts`), which are made again from
 * the parse when the names are made. Made once per parse of the module (and entry module) and kept in the session's database
 * (`SessionState.moduleNames`); a parse of the same declarations gives the same digest (`same`). What a `using` of the module reads
 * of it is digested apart, the first time it is compared (`sameOffered`).
 */
class ModuleNames {
	final moduleName:String;
	final ast:Null<AstProgram>;
	final outline:Null<compiler.modules.ModuleOutline>;

	final first:Int;
	final second:Int;

	var offeredFirst = 0;
	var offeredSecond = 0;
	var offeredKnown = false;

	public function new(moduleName:String, ast:Null<AstProgram>, ?outline:compiler.modules.ModuleOutline) {
		this.moduleName = moduleName;
		this.ast = ast;
		this.outline = outline;
		var digest = new compiler.query.Digest();
		(outline != null ? outline.nameParts : new ModuleNameParts(moduleName, ast)).feed(digest);
		first = digest.first;
		second = digest.second;
	}

	/** The module's names from its persisted outline, without a parse. */
	public static function fromOutline(moduleName:String, outline:compiler.modules.ModuleOutline):ModuleNames
		return new ModuleNames(moduleName, null, outline);

	/** The names, made from the parse or the outline. */
	public function parts():ModuleNameParts
		return outline != null ? outline.nameParts : new ModuleNameParts(moduleName, ast);

	/** Whether this was made from the parse `ast`. */
	public function madeFrom(ast:AstProgram):Bool
		return this.ast == ast;

	/** Whether this was made from the outline `outline`. */
	public function madeFromOutline(outline:compiler.modules.ModuleOutline):Bool
		return this.outline == outline;

	/** Whether two modules give the same names, whatever parses they come from. */
	public static function same(left:ModuleNames, right:ModuleNames):Bool
		return left == right || (left.first == right.first && left.second == right.second);

	/** Whether a `using` reads the same of the two modules: their declarations and static functions as written. */
	public static function sameOffered(left:ModuleNames, right:ModuleNames):Bool {
		left.digestOffered();
		right.digestOffered();
		return left.offeredFirst == right.offeredFirst && left.offeredSecond == right.offeredSecond;
	}

	function digestOffered():Void
		if (!offeredKnown) {
			var offered = if (outline != null)
				outline.offeredKey
				else if (ast != null)
				StaticExtensionTable.offeredKey(moduleName, ast)
				else "";
			var digest = new compiler.query.Digest().string(offered);
			offeredFirst = digest.first;
			offeredSecond = digest.second;
			offeredKnown = true;
		}
}

/**
 * The names every module of a program sees, made from each module's `ModuleNames` in the program's order: the type names by
 * source spelling, by module and by package, the enums' cases, the module-level members, the pattern constants, the inferred
 * declarations and the static extensions. Kept in the session's database
 * (`SessionState.programNames`) and made again only when a module's names change: a build whose modules give the same names (a body
 * edit, a no-op) takes the kept one.
 *
 * The alias universe is every name a canonicalization can resolve differently; a module canonicalized against another one is
 * canonicalized again (`LastBuild.aliasUniverseRevision`, `ModuleState.canonicalAliasRevision`).
 */
class ProgramNames {
	public final sourceTypeAliases:Map<String, String>;
	public final aliasesByModule:Map<String, Array<SourceAlias>>;
	public final sourceDimensionAliases:Map<String, String>;
	public final dimensionsByModule:Map<String, Array<SourceAlias>>;
	public final privateDimensionModules:Map<String, String>;
	public final enumCasesByType:Map<String, Array<String>>;
	public final inferredDeclarations:Map<String, Bool>;
	public final patternConstants:Map<String, Bool>;

	/** Where each module-level variable is stored (`ModuleFields`), by its path as a module member. */
	public final moduleFieldStorage:Map<String, String>;

	/** The module-level variables that are also a static of their module's own class. */
	public final moduleTypeStatics:Map<String, Bool>;

	public final moduleMembers:Map<String, Bool>;

	/** The module declaring each private type, by its canonical name: no source alias names one. */
	public final privateTypeModules:Map<String, String>;

	/** Where each module's `using` and each type's `@:using` find static extensions. */
	public final staticExtensions:StaticExtensionTable;

	/** Per-file in-scope `abstract(Float)` types declaring `unit` members (`UnitScopeTable`). */
	public var unitScopes(default, null):UnitScopeTable = UnitScopeTable.empty();

	/** The alias universe: every name a canonicalization can resolve differently, sorted and joined. */
	public var universe(default, null):String;

	/** A digest of `universe`, which a restarted session compares where it has no universe yet (`LastBuild.aliasUniverseDigest`). */
	public var universeDigest(default, null):String;

	/**
	 * The typedef each other name (`OtherName`) declares, by its source spelling: where it is visible from without an import, and
	 * by what simple name, which its target's declaration does not say.
	 */
	public final otherNameDeclarations:Map<String, String>;

	/** The target of each other name, by the typedef it declares: what an import of the typedef names. */
	public final otherNameTargets:Map<String, String>;

	/** The module declaring each type, by its canonical name: made the first time it is asked (`declarationModule`). */
	var declarationModules:Null<Map<String, String>> = null;

	/**
	 * What canonicalizing a module reads besides these maps: made the first time a module is canonicalized against these names,
	 * and kept with them, so the builds that keep the names (a body edit) do not make it again.
	 */
	var nameIndex:Null<ProgramNameIndex> = null;

	public function index():ProgramNameIndex {
		var made = nameIndex;
		if (made == null)
			nameIndex = made = new ProgramNameIndex(this);
		return made;
	}

	/** What this was made from: the program's modules, in order, and their names. */
	public final moduleOrder:Array<String>;

	final contributions:Array<ModuleNames>;

	/**
	 * The names of the modules `moduleOrder` (each module's `contributions` at the same place), whose states `states` holds; or,
	 * given `same`, made from modules that give the same names (`madeFrom`), `same`'s tables made from these contributions, so that
	 * the parses `same` was made from are not kept.
	 */
	public function new(moduleOrder:Array<String>, contributions:Array<ModuleNames>, states:Map<String, ModuleState>,
			?same:ProgramNames) {
		this.moduleOrder = moduleOrder;
		this.contributions = contributions;
		if (same != null) {
			sourceTypeAliases = same.sourceTypeAliases;
			aliasesByModule = same.aliasesByModule;
			sourceDimensionAliases = same.sourceDimensionAliases;
			dimensionsByModule = same.dimensionsByModule;
			privateDimensionModules = same.privateDimensionModules;
			enumCasesByType = same.enumCasesByType;
			inferredDeclarations = same.inferredDeclarations;
			patternConstants = same.patternConstants;
			moduleFieldStorage = same.moduleFieldStorage;
			moduleTypeStatics = same.moduleTypeStatics;
			moduleMembers = same.moduleMembers;
			privateTypeModules = same.privateTypeModules;
			universe = same.universe;
			universeDigest = same.universeDigest;
			otherNameDeclarations = same.otherNameDeclarations;
			otherNameTargets = same.otherNameTargets;
			staticExtensions = same.staticExtensions;
			unitScopes = same.unitScopes;
			// The index reads only these tables, so it holds for them as made for `same`.
			nameIndex = same.nameIndex;
			// Made from the tables above alone.
			declarationModules = same.declarationModules;
		} else {
			sourceTypeAliases = [];
			aliasesByModule = [];
			sourceDimensionAliases = [];
			dimensionsByModule = [];
			privateDimensionModules = [];
			enumCasesByType = [];
			inferredDeclarations = [];
			patternConstants = [];
			moduleFieldStorage = [];
			moduleTypeStatics = [];
			moduleMembers = [];
			privateTypeModules = [];
			otherNameDeclarations = [];
			otherNameTargets = [];
			staticExtensions = StaticExtensionTable.build(states, moduleOrder);
			universe = "";
			universeDigest = "";
			var parts = [for (contribution in contributions) contribution.parts()];
			for (index in 0...moduleOrder.length)
				parts[index].addTo(this, moduleOrder[index]);
			nameOtherNames(parts);
			unitScopes = UnitScopeTable.build(moduleOrder, parts, states, sourceTypeAliases, aliasesByModule,
				privateTypeModules);
			var names = [
				for (sourceName => declarationName in sourceTypeAliases)
					sourceName + "=" + declarationName
			];
			for (sourceName => declarationName in sourceDimensionAliases)
				names.push("dim:" + sourceName + "=" + declarationName);
			for (typeName => caseNames in enumCasesByType)
				for (caseName in caseNames) {
					names.push(typeName + "#" + caseName);
					patternConstants.set(typeName + "." + caseName, true);
				}
			for (part in parts)
				part.addUniverse(names);
			std.Comparison.sort(names);
			universe = names.join(";");
			var digest = new compiler.core.WideDigest();
			digest.string(universe);
			digest.finish();
			universeDigest = digest.first + ":" + digest.second + ":" + digest.third + ":" + digest.fourth;
		}
	}

	/** The module that declares the type `name` (a canonical name), or null when none does. */
	public function declarationModule(name:String):Null<String> {
		var made = declarationModules;
		if (made == null) {
			made = [];
			// An other name names its target's declaration, which its typedef's module does not declare.
			for (module => aliases in aliasesByModule)
				for (alias in aliases)
					if (!otherNameDeclarations.exists(alias.sourceName) && !made.exists(alias.declarationName))
						made.set(alias.declarationName, module);
			for (name => module in privateTypeModules)
				made.set(name, module);
			for (module => aliases in dimensionsByModule)
				for (alias in aliases)
					if (!made.exists(alias.declarationName))
						made.set(alias.declarationName, module);
			for (name => module in privateDimensionModules)
				if (!made.exists(name))
					made.set(name, module);
			declarationModules = made;
		}
		return made.get(name);
	}

	/**
	 * The module that declares `name`, a type, a member of one or a module's function: that of the longest prefix a module in
	 * `among` declares, by its own name or an other name's target, or is; null when none does.
	 */
	public function moduleDeclaring(name:String, among:(String) -> Bool):Null<String> {
		var path = name;
		while (true) {
			var module = declarationModule(path);
			if (module != null && among(module))
				return module;
			var target = otherNameTargets.get(path);
			module = target == null ? null : declarationModule(target);
			if (module != null && among(module))
				return module;
			if (among(path))
				return path;
			var dot = path.findLast(".");
			if (dot == null || dot == path.startIndex())
				return null;
			path = path.slice(path.startIndex(), dot);
		}
	}

	/**
	 * Points each other name (`OtherName`) at its target's declaration, through other names naming other names. A cycle of them
	 * stops where it started, each naming the typedef it is, which the typer reports.
	 */
	function nameOtherNames(parts:Array<ModuleNameParts>):Void {
		var entries = [for (part in parts) for (entry in part.otherNames) entry], named:Map<String, String> = [];
		for (_ in 0...entries.length) {
			var moved = false;
			for (entry in entries) {
				var target:Null<String> = null;
				for (spelling in entry.targets) {
					target = sourceTypeAliases.get(spelling);
					if (target != null)
						break;
				}
				if (target == null)
					continue;
				for (name in entry.sourceNames) {
					var existing = sourceTypeAliases.get(name);
					if (existing != target && entry.sourceNames.indexOf(target) < 0) {
						if (!otherNameDeclarations.exists(name) && existing != null)
							otherNameDeclarations.set(name, existing);
						sourceTypeAliases.set(name, target);
						named.set(name, target);
						moved = true;
					}
				}
			}
			if (!moved)
				break;
		}
		for (source => declaration in otherNameDeclarations) {
			var resolved = sourceTypeAliases.get(source);
			if (resolved != null)
				otherNameTargets.set(declaration, resolved);
		}
		if (Maps.isEmpty(named))
			return;
		for (list in aliasesByModule)
			for (index in 0...list.length) {
				var target = named.get(list[index].sourceName);
				if (target != null) {
					var resolvedTarget:String = target;
					list[index] = {sourceName: list[index].sourceName, declarationName: resolvedTarget};
				}
			}
	}

	/**
	 * Whether these modules, in this order, give the names this was made from: each module's part is the same object, or one made
	 * from another parse with the same names (a body edit), and of a module a `using` resolves to, the same statics.
	 */
	public function madeFrom(moduleOrder:Array<String>, contributions:Array<ModuleNames>):Bool {
		if (moduleOrder.length != this.moduleOrder.length)
			return false;
		var resolved = staticExtensions.resolvedModules;
		for (index in 0...moduleOrder.length) {
			var name = moduleOrder[index], now = contributions[index], before = this.contributions[index];
			if (name != this.moduleOrder[index])
				return false;
			if (now != before
				&& (!ModuleNames.same(now, before) || (resolved.exists(name) && !ModuleNames.sameOffered(now, before))))
				return false;
		}
		return true;
	}

	/** Whether `other` was made from the same modules, in the same order. */
	public function sameModules(other:ProgramNames):Bool {
		if (other == this)
			return true;
		var order = other.moduleOrder;
		if (order.length != moduleOrder.length)
			return false;
		for (index in 0...order.length)
			if (order[index] != moduleOrder[index])
				return false;
		return true;
	}

	/** Whether this was made from these very contributions, not only ones that give the same names. */
	public function madeFromThese(contributions:Array<ModuleNames>):Bool {
		for (index in 0...contributions.length)
			if (contributions[index] != this.contributions[index])
				return false;
		return true;
	}

	/** `--check-reuse`: the first difference between these names and `fresh`, made from the same modules afresh, or null. */
	public function difference(fresh:ProgramNames):Null<String> {
		if (universe != fresh.universe)
			return "the alias universe";
		for (pair in [
			{name: "source type aliases", left: sourceTypeAliases, right: fresh.sourceTypeAliases},
			{name: "module field storage", left: moduleFieldStorage, right: fresh.moduleFieldStorage},
			{name: "private types", left: privateTypeModules, right: fresh.privateTypeModules}
		])
			if (!sameMaps(pair.left, pair.right, (a, b) -> a == b))
				return "the " + pair.name;
		for (pair in [
			{name: "inferred declarations", left: inferredDeclarations, right: fresh.inferredDeclarations},
			{name: "pattern constants", left: patternConstants, right: fresh.patternConstants},
			{name: "module type statics", left: moduleTypeStatics, right: fresh.moduleTypeStatics},
			{name: "module members", left: moduleMembers, right: fresh.moduleMembers}
		])
			if (!sameMaps(pair.left, pair.right, (a, b) -> a == b))
				return "the " + pair.name;
		if (!sameMaps(enumCasesByType, fresh.enumCasesByType, sameList))
			return "the enum cases";
		if (!sameMaps(aliasesByModule, fresh.aliasesByModule, (a, b) -> sameList([
			for (alias in a)
				alias.sourceName + "=" + alias.declarationName
		], [for (alias in b) alias.sourceName + "=" + alias.declarationName])))
			return "the aliases by module";
		if (staticExtensions.digest(moduleOrder) != fresh.staticExtensions.digest(moduleOrder))
			return "the static extensions";
		return null;
	}

	static function sameMaps<T>(left:Map<String, T>, right:Map<String, T>, same:(T, T) -> Bool):Bool {
		var count = 0;
		for (key => value in left) {
			count++;
			var other = right.get(key);
			if (other == null || !same(value, other))
				return false;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	static function sameList(left:Array<String>, right:Array<String>):Bool
		return left.join("\n") == right.join("\n");
}

/**
 * What canonicalizing a module reads of `ProgramNames` besides its maps, indexed once for those names (`ProgramNames.index`):
 * made the first time a module is canonicalized against them, which a no-op build does not do.
 */
class ProgramNameIndex {
	/** Type names that every module sees: dotted ones ("pkg.Type") and plain ones ("Type"), attached to each module's table. */
	public final dottedSourceAliases:Map<String, String> = [];

	public final plainSourceAliases:Map<String, String> = [];

	/** The prelude's declarations the program has, by their simple names: the layer every module sees last (`StdlibNames.PRELUDE`). */
	public final preludeAliases:Map<String, String> = [];

	/**
	 * The types root-package modules declare beside their own (`Tools.Gadget`). Their path is their simple name, which a module
	 * that neither declares nor imports one must not see (`NameMarker.unimported`).
	 */
	public final rootModuleSubtypes:Array<String> = [];

	final aliasesByPackage:Map<String, Array<{source:String, declaration:String, visibleAs:String}>>;
	final ownTypesByPackage:Map<String, Map<String, String>> = [];

	public function new(names:ProgramNames) {
		var sourceTypeAliases = names.sourceTypeAliases;
		aliasesByPackage = indexAliasesByPackage(sourceTypeAliases, names.otherNameDeclarations);
		for (sourceName => declarationName in sourceTypeAliases)
			if (sourceName.contains("."))
				dottedSourceAliases.set(sourceName, declarationName);
			else
				plainSourceAliases.set(sourceName, declarationName);
		for (declarationName in compiler.core.StdlibNames.PRELUDE)
			if (sourceTypeAliases.get(declarationName) == declarationName)
				preludeAliases.set(compiler.core.QualifiedName.last(declarationName), declarationName);
		for (sourceName => declarationName in sourceTypeAliases) {
			var dot = sourceName.find(".");
			if (!declarationName.contains(".") && dot != null && dot != sourceName.startIndex()
				&& dot == sourceName.findLast(".") && sourceName.slice(sourceName.indexAfter(dot)) == declarationName
				&& sourceName.slice(sourceName.startIndex(), dot) != declarationName
				&& !plainSourceAliases.exists(declarationName))
				rootModuleSubtypes.push(declarationName);
		}
		// A type declared beside its module's own type is named through the module (`pkg.Controls.Widget`); its declaration's
		// name (`pkg.Widget`) names no module, so written as a path it is unknown wherever it appears.
		for (sourceName => declarationName in sourceTypeAliases)
			if (declarationName != sourceName && declarationName.contains(".")
				&& !sourceTypeAliases.exists(declarationName))
				dottedSourceAliases.set(declarationName, compiler.core.NameMarker.unimported(declarationName));
	}

	/**
	 * The type names visible from package `packageName` without an import, as layers to look a name up in, the nearest package
	 * first: its own types, then each enclosing package's (`ownTypes`), to the root.
	 */
	public function visibleTypes(packageName:String):Array<Map<String, String>> {
		var layers = [], visiblePackage:Null<String> = packageName;
		while (visiblePackage != null) {
			var currentPackage:String = visiblePackage;
			layers.push(ownTypes(currentPackage));
			visiblePackage = compiler.core.QualifiedName.parent(currentPackage);
		}
		return layers;
	}

	/**
	 * The types package `packageName` sees as its own, each by its name relative to the package and by its simple name; made once
	 * per package and shared by every package inside it, so what the index keeps grows with the types, not with the packages.
	 */
	function ownTypes(packageName:String):Map<String, String> {
		var known = ownTypesByPackage.get(packageName);
		if (known != null)
			return known;
		var result:Map<String, String> = [],
			prefix = packageName.isEmpty() ? "" : packageName + ".",
			group = aliasesByPackage.get(packageName);
		if (group != null)
			for (alias in group) {
				var relativeSourceName = alias.source.removePrefix(prefix),
					simpleName = alias.visibleAs.removePrefix(prefix);
				if (!result.exists(relativeSourceName))
					result.set(relativeSourceName, alias.declaration);
				// Only a module's own type is visible by its simple name; a type declared beside it is named through its
				// module (`Controls.Widget`) or an import.
				if (!relativeSourceName.contains(".") && !simpleName.contains(".") && !result.exists(simpleName))
					result.set(simpleName, alias.declaration);
			}
		ownTypesByPackage.set(packageName, result);
		return result;
	}

	/**
	 * The source aliases grouped by the packages they are visible from: an alias is listed under every package `P` that both its source
	 * name and its declaration name start with (`P.`), and under the root package (""). An other name is visible as the typedef it
	 * declares (`otherNames`), and names its target. Each group keeps the aliases in the order of `sourceTypeAliases`, so what a
	 * package sees is built exactly as walking all of them would build it.
	 */
	static function indexAliasesByPackage(sourceTypeAliases:Map<String, String>,
			otherNames:Map<String, String>):Map<String, Array<{
				source:String,
				declaration:String,
				visibleAs:String
			}>> {
		var index:Map<String, Array<{source:String, declaration:String, visibleAs:String}>> = [];
		function add(packageName:String, source:String, declaration:String, visibleAs:String):Void {
			var group = index.get(packageName);
			if (group == null) {
				group = [];
				index.set(packageName, group);
			}
			group.push({source: source, declaration: declaration, visibleAs: visibleAs});
		}
		for (sourceName => declarationName in sourceTypeAliases) {
			var declared = otherNames.get(sourceName), visibleAs = declared != null ? declared : declarationName;
			add("", sourceName, declarationName, visibleAs);
			var dot = sourceName.find(".");
			while (dot != null) {
				var after = sourceName.indexAfter(dot);
				// `visibleAs` starts with the package and its dot.
				if (visibleAs.startsWith(sourceName.slice(sourceName.startIndex(), after)))
					add(sourceName.slice(sourceName.startIndex(), dot), sourceName, declarationName, visibleAs);
				dot = sourceName.find(".", after);
			}
		}
		return index;
	}

}
