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
