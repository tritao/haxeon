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

	/** Where each list declares a name. */
	final classPositions:DeclarationPositions;

	final enumPositions:DeclarationPositions;
	final interfacePositions:DeclarationPositions;
	final nativePositions:DeclarationPositions;

	/** Semantic generic instances mapped to their physical specialized owners. */
	public final genericOwnerAliases:Map<String, String>;

	public function new(classes:Array<TypedClass>, enums:Array<TypedEnum>, interfaces:Array<TypedInterface>,
			natives:Array<TypedNative>, genericOwnerAliases:Map<String, String>) {
		this.classes = classes;
		this.enums = enums;
		this.interfaces = interfaces;
		this.natives = natives;
		this.genericOwnerAliases = genericOwnerAliases;
		classPositions = new DeclarationPositions(() -> [for (entry in classes) entry.name]);
		enumPositions = new DeclarationPositions(() -> [for (entry in enums) entry.name]);
		interfacePositions = new DeclarationPositions(() -> [for (entry in interfaces) entry.name]);
		nativePositions = new DeclarationPositions(() -> [
			for (entry in natives) compiler.core.QualifiedName.parentOrEmpty(entry.name)
		]);
	}

	/** The classes `names` declare, in program order. */
	public function classesOf(names:Map<String, Bool>):Array<TypedClass>
		return [for (position in classPositions.of(names)) classes[position]];

	/** The enums `names` declare, in program order. */
	public function enumsOf(names:Map<String, Bool>):Array<TypedEnum>
		return [for (position in enumPositions.of(names)) enums[position]];

	/** The interfaces `names` declare, in program order. */
	public function interfacesOf(names:Map<String, Bool>):Array<TypedInterface>
		return [for (position in interfacePositions.of(names)) interfaces[position]];

	/** The native functions of `owners`, in program order: a module can declare several, whose functions interleave there. */
	public function nativesOf(owners:Map<String, Bool>):Array<TypedNative>
		return [for (position in nativePositions.of(owners)) natives[position]];

	public static function of(program:TypedProgram):TypedDeclarations
		return new TypedDeclarations(program.classes, program.enums, program.interfaces, program.natives,
			program.genericOwnerAliases);
}

/** Where a list of declarations holds each name, so that taking one module's does not go over the program's. */
private class DeclarationPositions {
	/** The names of the list, read when positions are first asked for; null from then on. */
	var unread:Null<() -> Array<String>>;

	/** By name its last position, and by position the one before it of the same name, or -1. */
	final last:Map<String, Int> = [];

	final before:Array<Int> = [];

	public function new(@:escaping names:() -> Array<String>) {
		unread = names;
	}

	function read(names:Array<String>):Void
		for (position in 0...names.length) {
			before.push(last.get(names[position]) ?? -1);
			last.set(names[position], position);
		}

	/** The positions of `names`, in order. */
	public function of(names:Map<String, Bool>):Array<Int> {
		var list = unread;
		if (list != null) {
			unread = null;
			read(list());
		}
		var found:Array<Int> = [];
		for (name in names.keys()) {
			var position = last.get(name) ?? -1;
			while (position >= 0) {
				found.push(position);
				position = before[position];
			}
		}
		found.sort((left, right) -> left - right);
		return found;
	}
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
		var classes = declarations.classesOf(declared)
			.filter(entry -> entry.specializationOrigin == null
			&& !compiler.compilation.ModuleFunctionEdges.generatedTypeName(entry.name)),
			enums = declarations.enumsOf(declared).filter(entry -> entry.specializationOrigin == null),
			interfaces = declarations.interfacesOf(declared);
		declared.set(moduleName, true);
		return new ModuleTypedDeclarations(classes, enums, interfaces, declarations.nativesOf(declared));
	}
}
