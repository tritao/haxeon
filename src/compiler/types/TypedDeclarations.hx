package compiler.types;

import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedProgram;

/**
 * What a build typed of the program's declarations: its classes (declared and generated), enums, interfaces and natives, in the
 * program's order, and the generic instances mapped to their specialized owners. The next build types against these, keeping
 * them while no declaration changed (`ProgramTyper`'s kept declarations) and taking the generated ones unchanged code still uses
 * (`RetainedFromPrevious`), so it reads no typed function bodies of the last build: a session keeps these where it keeps the units,
 * and a store can give them back.
 */
class TypedDeclarations {
	public final classes:Array<TypedClass>;
	public final enums:Array<TypedEnum>;
	public final interfaces:Array<TypedInterface>;
	public final natives:Array<TypedNative>;

	/** Semantic generic instances mapped to their physical specialized owners. */
	public final genericOwnerAliases:Map<String, String>;

	public function new(classes:Array<TypedClass>, enums:Array<TypedEnum>, interfaces:Array<TypedInterface>,
			natives:Array<TypedNative>, genericOwnerAliases:Map<String, String>) {
		this.classes = classes;
		this.enums = enums;
		this.interfaces = interfaces;
		this.natives = natives;
		this.genericOwnerAliases = genericOwnerAliases;
	}

	public static function of(program:TypedProgram):TypedDeclarations
		return new TypedDeclarations(program.classes, program.enums, program.interfaces, program.natives,
			program.genericOwnerAliases);
}

/**
 * Source-declared typed declaration headers owned by one module (ADR 0025, F5.1): its source classes (field types, native
 * layouts, and declaration-level method signatures, without expression bodies), source enums (case parameter types), source
 * interfaces (bases and method signatures), and source extern natives. Persisted per module in `StoredModules` so unchanged
 * restored modules carry their declaration headers across restarts.
 */
class ModuleTypedDeclarations {
	public final classes:Array<TypedClass>;
	public final enums:Array<TypedEnum>;
	public final interfaces:Array<TypedInterface>;
	public final natives:Array<TypedNative>;

	public function new(classes:Array<TypedClass>, enums:Array<TypedEnum>, interfaces:Array<TypedInterface>,
			natives:Array<TypedNative>) {
		this.classes = classes;
		this.enums = enums;
		this.interfaces = interfaces;
		this.natives = natives;
	}

	public function isEmpty():Bool
		return classes.length == 0 && enums.length == 0 && interfaces.length == 0 && natives.length == 0;

	/**
	 * Extracts the source-declared headers belonging to `moduleName` from `declarations` using the module's persisted
	 * `outline`, or null when either is absent. Generated classes and specializations belong to the session-wide
	 * `StoredDeclarations` record, not to a module's source declarations.
	 */
	public static function forModule(moduleName:String, outline:Null<compiler.modules.ModuleOutline>,
			declarations:Null<TypedDeclarations>):Null<ModuleTypedDeclarations> {
		if (outline == null || declarations == null)
			return null;
		var declared:Map<String, Bool> = [];
		for (name in outline.classes)
			declared.set(name, true);
		for (alias in outline.nameParts.aliases)
			declared.set(alias.declarationName, true);
		for (name in outline.nameParts.privateTypes)
			declared.set(name, true);
		var classes:Array<TypedClass> = [];
		for (entry in declarations.classes)
			if (entry.specializationOrigin == null && declared.exists(entry.name)
				&& !compiler.compilation.ModuleFunctionEdges.generatedTypeName(entry.name))
				classes.push(entry);
		var enums:Array<TypedEnum> = [];
		for (entry in declarations.enums)
			if (entry.specializationOrigin == null && declared.exists(entry.name))
				enums.push(entry);
		var interfaces:Array<TypedInterface> = [];
		for (entry in declarations.interfaces)
			if (declared.exists(entry.name))
				interfaces.push(entry);
		var natives:Array<TypedNative> = [];
		for (entry in declarations.natives) {
			var owner = compiler.core.QualifiedName.parentOrEmpty(entry.name);
			if (owner == moduleName || declared.exists(owner)
				|| (owner == "" && entry.name == "main" && outline.entryPoint == "main"))
				natives.push(entry);
		}
		classes.sort((left, right) -> Reflect.compare(left.name, right.name));
		enums.sort((left, right) -> Reflect.compare(left.name, right.name));
		interfaces.sort((left, right) -> Reflect.compare(left.name, right.name));
		natives.sort((left, right) -> Reflect.compare(left.name, right.name));
		return new ModuleTypedDeclarations(classes, enums, interfaces, natives);
	}
}
