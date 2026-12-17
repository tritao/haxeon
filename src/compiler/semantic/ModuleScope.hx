package compiler.semantic;

import compiler.core.Maps;
import compiler.core.NameMarker;
import compiler.core.QualifiedName;
import compiler.semantic.ProgramNames.ProgramNameIndex;
import compiler.semantic.TargetOnly.LeftOutDeclaration;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstProgram;

/**
 * What the names written in one module mean, from its imports, its package, its own declarations and the program. A module
 * canonicalized whole and one whose changed bodies the editor types alone resolve their names through it, so both agree.
 */
@:nullSafety(Strict)
class ModuleScope {
	public final aliases:AliasTable;

	/** The module's functions and variables. */
	public final locals:LocalScope;

	/** What each constructor and enum abstract value that may come before a type of its name stands for, by its name. */
	final constructorTargets:Map<String, String>;

	/**
	 * `importedTypes` are the types `ast` imports, by the name each has here; `packageTypes` are its package's, nearest first
	 * (`ProgramNameIndex.visibleTypes`, which caches, so a worker is handed them); `leftOut` is what `@:only` keeps off the target.
	 */
	public function new(name:String, ast:AstProgram, importedTypes:Map<String, String>,
			packageTypes:Null<Array<Map<String, String>>>, leftOut:Array<LeftOutDeclaration>, names:ProgramNames,
			index:ProgramNameIndex) {
		var sourceTypeAliases = names.sourceTypeAliases,
			aliasesByModule = names.aliasesByModule,
			enumCasesByType = names.enumCasesByType;
		locals = LocalScope.ofNames([]);
		aliases = AliasTable.of(importedTypes);
		aliases.useModuleFieldStorage(names.moduleFieldStorage, names.moduleTypeStatics,
			names.moduleMembers);
		aliases.usePatternConstants(names.patternConstants);
		// An explicit import outranks a same-named type elsewhere in the
		// program, such as an unpackaged `Path` shadowing `import nav.Path`.
		// Unpackaged names wait until the current package's own types are in:
		// in `package nav`, a plain `Path` is `nav.Path`, as in Haxe.
		aliases.attachDotted(index.dottedSourceAliases);
		constructorTargets = [];
		var ambiguousConstructors:Map<String, Bool> = [];
		for (imported in ast.imports) {
			var importPath = imported.path;
			var importedList:Array<String> = [],
				importConstructors:Map<String, String> = [],
				ambiguousImportConstructors:Map<String, Bool> = [];
			if (ModuleAnalyzer.isWildcardImport(importPath)) {
				// `import pack.Type.*` imports the type's statics: an enum's constructors and an enum abstract's values are among
				// them, as in Haxe. A package's wildcard imports its types without their constructors.
				var wildcardType = sourceTypeAliases.get(ModuleAnalyzer.importModulePath(importPath));
				if (wildcardType != null)
					importedList.push(wildcardType);
			} else {
				var importedType = sourceTypeAliases.get(importPath);
				if (importedType != null)
					importedList.push(importedType);
				// Importing a module imports every type declared in it, and with
				// each enum its constructors, as in Haxe.
				var moduleAliases = aliasesByModule.get(importPath);
				if (moduleAliases != null
					&& (imported.alias == null || imported.alias == QualifiedName.last(importPath)))
					for (entry in moduleAliases)
						if (importedList.indexOf(entry.declarationName) < 0)
							importedList.push(entry.declarationName);
			}
			for (type in importedList) {
				var cases = enumCasesByType.get(type);
				if (cases != null)
					for (caseName in cases)
						if (!importConstructors.exists(caseName))
							importConstructors.set(caseName, type + "." + caseName);
						// The same enum reached through its module and through
						// its own import is not a clash.
						else if (importConstructors.get(caseName) != type + "." + caseName)
							ambiguousImportConstructors.set(caseName, true);
			}
			// A later explicit import supplies the default constructor, as in Haxe.
			// Collisions within a single module import remain ambiguous.
			for (caseName => target in importConstructors) {
				constructorTargets.set(caseName, target);
				if (ambiguousImportConstructors.exists(caseName))
					ambiguousConstructors.set(caseName, true);
				else
					ambiguousConstructors.remove(caseName);
			}
		}
		for (imported in ast.imports) {
			var importPath = imported.path;
			var importedModule = ModuleAnalyzer.importModulePath(importPath);
			var moduleAliases = aliasesByModule.get(importedModule);
			if (moduleAliases != null
				&& (imported.alias == null || imported.alias == QualifiedName.last(importPath)))
				for (entry in moduleAliases) {
					var qualifiedSourceName = entry.sourceName;
					if (StringTools.startsWith(qualifiedSourceName, importedModule + ".")) {
						var nestedStart = importedModule.length + 1,
							nestedName = qualifiedSourceName.substring(nestedStart, qualifiedSourceName.length);
						if (nestedName.indexOf(".") < 0 && !aliases.exists(nestedName))
							aliases.set(nestedName, entry.declarationName);
					}
				}
		}
		if (packageTypes != null) {
			var shadowed = ImportShadowing.ambiguousNames(ast, importedTypes, packageTypes);
			if (!Maps.isEmpty(shadowed))
				for (shadowName => marker in shadowed)
					aliases.set(shadowName, marker);
			for (layer in packageTypes)
				aliases.attach(layer);
		}
		aliases.attachPlain(index.plainSourceAliases);
		aliases.attachPlain(index.preludeAliases);
		ModuleCanonicalizer.addDeclaredTypeAliases(aliases, ast, name);
		// A type a root-package module declares beside its own is seen only where it is declared or imported.
		for (subtype in index.rootModuleSubtypes)
			if (!aliases.exists(subtype))
				aliases.set(subtype, NameMarker.unimported(subtype));
		// The module's functions and variables are named before any of its declarations is, so an abstract's or enum's
		// methods reach them as a class's do. Module-level variables (static fields of the module's class, see
		// ModuleFields) are named as the functions are.
		for (fn in ast.functions)
			locals.set(fn.name, true);
		if (ast.fields != null)
			for (field in ast.fields)
				locals.set(field.name, true);
		// A module-level one `@:only` left out of this target is still the module's name, so a use reaches the error naming
		// its targets.
		for (declaration in leftOut) {
			var member = declaration.member;
			if (declaration.moduleLevel && member != null)
				locals.set(member, true);
		}
		// The module's own constructors and enum abstract values come before imported ones, and are named in full as those are where
		// a type or an imported constructor has the name too. One that several of the module's types have stays as written: the
		// typer picks it by the type expected there.
		var ownValues:Map<String, String> = [];
		function addOwnValue(type:String, value:String):Void
			ownValues.set(value, ownValues.exists(value) ? value : type + "." + value);
		for (enumDecl in ast.enums)
			for (constructor in enumDecl.cases)
				addOwnValue(ModuleCanonicalizer.typePath(name, ast.packageName, enumDecl.name, enumDecl.visibility),
					constructor.name);
		for (abstractDecl in ast.abstracts)
			for (value in abstractDecl.values ?? [])
				addOwnValue(ModuleCanonicalizer.typePath(name, ast.packageName, abstractDecl.name,
					abstractDecl.visibility), value.name);
		for (value => target in ownValues)
			if (!locals.exists(value) && (constructorTargets.exists(value) || aliases.exists(value))) {
				constructorTargets.set(value, target);
				ambiguousConstructors.remove(value);
			}
		// These constructors are expression aliases, so a type of the same name keeps it in
		// type positions such as `new Tabs()`. In an expression a constructor comes before a type of the package or
		// the program, as in Haxe (`Lambda(3)` with `import pack.Shape` is Shape's constructor, not the class `Lambda`); a
		// type the module declares or imports by name keeps the name; a root module's type it neither declares nor imports
		// (a marker) does not.
		for (caseName => target in constructorTargets)
			if (!ambiguousConstructors.exists(caseName) && !importedTypes.exists(caseName)
				&& (!aliases.setsOwn(caseName) || NameMarker.isMarker(aliases.get(caseName))))
				ModuleCanonicalizer.addExpressionAlias(aliases, caseName, target);
	}

	/** The names inside `classDecl`: its type parameters, and its fields before a constructor of the same name. */
	public function ofClass(classDecl:AstClass):AliasTable {
		var classAliases = aliases.child();
		for (field in classDecl.fields)
			if (constructorTargets.exists(field.name)
				&& classAliases.get(field.name) == constructorTargets.get(field.name))
				classAliases.remove(field.name);
		for (parameter in classDecl.typeParameters)
			classAliases.set(parameter, parameter);
		return classAliases;
	}
}
