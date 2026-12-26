package compiler.semantic;

import compiler.modules.ModuleState;
import compiler.semantic.ProgramNames.ModuleNameParts;
import compiler.semantic.ProgramNames.SourceAlias;

/**
 * Per-file in-scope `abstract(Float)` types that declare `unit` members, resolved from each module's own declarations,
 * explicit/module/wildcard imports, and enclosing packages. Used by both `DemandedBodies` (to keep unit abstracts
 * referenced only via suffixed literals like `14mm`) and `ExpressionTyper` (for lexical unit suffix resolution).
 */
class UnitScopeTable {
	/** Sorted canonical names of unit-bearing abstracts visible in each file (keyed by `source.path`). */
	final byFile:Map<String, Array<String>>;

	/** Declared unit suffixes per unit-bearing abstract canonical name. */
	final suffixesByType:Map<String, Array<String>>;

	public function new(byFile:Map<String, Array<String>>, suffixesByType:Map<String, Array<String>>) {
		this.byFile = byFile;
		this.suffixesByType = suffixesByType;
	}

	public static function empty():UnitScopeTable
		return new UnitScopeTable([], []);

	public function hasFile(filePath:String):Bool
		return byFile.exists(filePath);

	public function ofFile(filePath:String):Array<String> {
		var found = byFile.get(filePath);
		return found == null ? [] : found;
	}

	public function candidatesFor(filePath:String, suffix:String):Array<String> {
		var visible = byFile.get(filePath);
		if (visible == null || visible.length == 0)
			return [];
		var matches:Array<String> = [];
		for (typeName in visible) {
			var suffixes = suffixesByType.get(typeName);
			if (suffixes != null && suffixes.indexOf(suffix) >= 0)
				matches.push(typeName);
		}
		return matches;
	}

	public static function build(moduleOrder:Array<String>, parts:Array<ModuleNameParts>,
			states:Map<String, ModuleState>, sourceTypeAliases:Map<String, String>,
			aliasesByModule:Map<String, Array<SourceAlias>>, privateTypeModules:Map<String, String>):UnitScopeTable {
		var suffixesByType:Map<String, Array<String>> = [],
			declaringModule:Map<String, String> = [],
			hasAny = false;
		for (index in 0...moduleOrder.length) {
			var moduleName = moduleOrder[index];
			for (entry in parts[index].unitAbstracts) {
				suffixesByType.set(entry.type, entry.suffixes);
				declaringModule.set(entry.type, moduleName);
				hasAny = true;
			}
		}
		if (!hasAny)
			return empty();
		// Public unit-bearing abstracts by package prefix ("std.units" -> ["std.units.Length", ...], "" -> primary root types).
		var publicByPackage:Map<String, Array<String>> = [];
		for (typeName in suffixesByType.keys()) {
			if (privateTypeModules.exists(typeName))
				continue;
			var dot = typeName.lastIndexOf("."),
				pkg = dot < 0 ? "" : typeName.substring(0, dot);
			// A secondary type in a root-package module is only visible where declared or explicitly imported.
			if (pkg == "" && declaringModule.get(typeName) != typeName)
				continue;
			var list = publicByPackage.get(pkg);
			if (list == null) {
				list = [];
				publicByPackage.set(pkg, list);
			}
			list.push(typeName);
		}
		var byFile:Map<String, Array<String>> = [];
		for (index in 0...moduleOrder.length) {
			var moduleName = moduleOrder[index],
				state = states.get(moduleName);
			if (state == null)
				continue;
			var part = parts[index],
				seen:Map<String, Bool> = [],
				visible:Array<String> = [];
			function add(typeName:String):Void {
				if (suffixesByType.exists(typeName) && !seen.exists(typeName)) {
					seen.set(typeName, true);
					visible.push(typeName);
				}
			}
			// 1. Module's own unit-bearing abstracts (including private ones).
			for (entry in part.unitAbstracts)
				add(entry.type);
			// 2. Explicit, module, and wildcard imports (`import std.units.Length;`, `import std.units.*;`).
			for (importPath in part.unitImports) {
				if (ModuleAnalyzer.isWildcardImport(importPath)) {
					var prefix = ModuleAnalyzer.importModulePath(importPath);
					var inPkg = publicByPackage.get(prefix);
					if (inPkg != null)
						for (t in inPkg)
							add(t);
					var modAliases = aliasesByModule.get(prefix);
					if (modAliases != null)
						for (alias in modAliases)
							add(alias.declarationName);
				} else {
					var resolved = sourceTypeAliases.get(importPath);
					if (resolved != null)
						add(resolved);
					var modAliases = aliasesByModule.get(importPath);
					if (modAliases != null)
						for (alias in modAliases)
							add(alias.declarationName);
				}
			}
			// 3. Same-package, enclosing-package, and primary root-package unit abstracts.
			var pkg = part.packageName;
			while (pkg != null && pkg.length > 0) {
				var inPkg = publicByPackage.get(pkg);
				if (inPkg != null)
					for (t in inPkg)
						add(t);
				var dot = pkg.lastIndexOf(".");
				pkg = dot < 0 ? "" : pkg.substring(0, dot);
			}
			var rootUnits = publicByPackage.get("");
			if (rootUnits != null)
				for (t in rootUnits)
					add(t);
			visible.sort(Reflect.compare);
			byFile.set(state.source.path, visible);
		}
		return new UnitScopeTable(byFile, suffixesByType);
	}
}
