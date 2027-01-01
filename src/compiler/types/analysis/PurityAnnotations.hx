package compiler.types.analysis;

import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;

/**
 * `@:pure` annotation and type-name lookups shared between the typing session (which resolves
 * them against its own live declaration maps) and the purity inference `SemanticAssembly` moves the answers typed bodies read
 * by (which resolves them against a plain canonical program, before any type is connected).
 */
class PurityAnnotations {
	public static function isTypeName(name:String, classDecls:Map<String, AstClass>,
			interfaceDecls:Map<String, AstInterface>, enumDecls:Map<String, AstEnum>,
			abstractDecls:Map<String, AstAbstract>):Bool
		return classDecls.exists(name) || interfaceDecls.exists(name) || enumDecls.exists(name)
			|| abstractDecls.exists(name);

	/** Annotated functions and read-only compiler intrinsics; purity inference seeds from these. */
	public static function isDeclaredPure(name:String, signatures:Map<String, AstFunction>,
			classDecls:Map<String, AstClass>):Bool
		return isPureByName(name) || hasPureAnnotation(name, signatures, classDecls);

	/** Whether `name` is of a function the compiler knows to be pure without a declaration. */
	public static function isPureByName(name:String):Bool
		return name.startsWith(compiler.types.typing.generators.FlagsGenerator.PREFIX)
			|| name.startsWith(compiler.types.typing.enums.RawEnumGenerator.PREFIX)
			|| compiler.runtime.CompilerIntrinsics.isPure(name)
			|| compiler.types.typing.DiffIntrinsics.isConstant(name);

	/** `@:pure` on a function, or on the class of a static method. */
	public static function hasPureAnnotation(name:String, signatures:Map<String, AstFunction>,
			classDecls:Map<String, AstClass>):Bool {
		var fn = signatures.get(name);
		if (fn == null)
			return false;
		if (hasPureMetadata(fn.metadata))
			return true;
		if (!fn.isStatic)
			return false;
		var path = compiler.core.QualifiedName.parent(name);
		if (path == null)
			return false;
		var owner = classDecls.get(path);
		return owner != null && hasPureMetadata(owner.metadata);
	}

	/** Like `hasPureAnnotation` when the caller already holds `fn` and its `owner` (from `QualifiedName.parent(name)`). */
	public static function hasPureAnnotationOf(fn:AstFunction, owner:Null<String>,
			classDecls:Map<String, AstClass>):Bool {
		if (hasPureMetadata(fn.metadata))
			return true;
		if (!fn.isStatic || owner == null)
			return false;
		var declaration = classDecls.get(owner);
		return declaration != null && hasPureMetadata(declaration.metadata);
	}

	public static function hasPureMetadata(metadata:Null<Array<AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "pure")
					return true;
		return false;
	}
}
