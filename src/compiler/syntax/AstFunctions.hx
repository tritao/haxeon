package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstBody;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeConstraint;

/**
 * Copies of a parsed function with some parts replaced. `copy` is the one place that lists every field of `AstFunction`, so a pass that
 * rewrites a signature or a body cannot drop a modifier (`inline`, `extern`, visibility, `override`) or the metadata typing acts on
 * (`@:keep`, `@:expose`, `@:pure`); a field added to `AstFunction` is added here. The parts are plain arguments, not a record of
 * overrides, so a copy allocates only the new function.
 */
class AstFunctions {
	/** Releases the bodies of every function `program` declares (docs/adr/0038), for their owner once nothing reads them. */
	public static function releaseBodies(program:AstProgram):Void
		releaseDeclared(program.functions, program.classes, program.interfaces, program.enums, program.abstracts);

	/** Releases the bodies of the given functions and of the given declarations' methods. */
	public static function releaseDeclared(functions:Array<AstFunction>, classes:Array<AstClass>,
			interfaces:Array<AstInterface>, enums:Array<AstEnum>, abstracts:Array<AstAbstract>):Void {
		for (fn in functions)
			fn.body.release();
		for (classDecl in classes)
			for (method in classDecl.methods)
				method.body.release();
		for (interfaceDecl in interfaces)
			for (method in interfaceDecl.methods)
				method.body.release();
		for (enumDecl in enums)
			if (enumDecl.methods != null)
				for (method in enumDecl.methods)
					method.body.release();
		for (abstractDecl in abstracts)
			for (method in abstractDecl.methods)
				method.body.release();
	}

	/** `fn` with the given name, staticness, metadata, signature, body and span; its modifiers are `fn`'s. */
	public static function copy(fn:AstFunction, name:String, isStatic:Bool, metadata:Null<Array<AstMetadata>>,
			typeParameters:Null<Array<String>>,
			typeConstraints:Null<Array<AstTypeConstraint>>, arguments:Array<AstArgument>, result:AstType, body:AstBody,
			span:SourceSpan, ?isExtern:Bool):AstFunction
		return {
			isOverride: fn.isOverride,
			isAbstract: fn.isAbstract,
			isDefault: fn.isDefault,
			interfaceDefault: fn.interfaceDefault,
			isDynamic: fn.isDynamic,
			name: name,
			nameSpan: fn.nameSpan,
			isStatic: isStatic,
			visibility: fn.visibility,
			isExtern: isExtern ?? fn.isExtern,
			isInline: fn.isInline,
			metadata: metadata,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints,
			arguments: arguments,
			result: result,
			body: body,
			span: span
		};

	/** `fn` with a different signature and body under `name`, as canonicalization produces it. */
	public static inline function withSignature(fn:AstFunction, name:String,
			typeConstraints:Null<Array<AstTypeConstraint>>, arguments:Array<AstArgument>,
			result:AstType, statements:Array<AstStatement>):AstFunction
		return copy(fn, name, fn.isStatic, fn.metadata, fn.typeParameters, typeConstraints, arguments, result,
			new AstBody(statements), fn.span);

	public static inline function withName(fn:AstFunction, name:String):AstFunction
		return copy(fn, name, fn.isStatic, fn.metadata, fn.typeParameters, fn.typeConstraints, fn.arguments, fn.result,
			fn.body, fn.span);

	public static inline function withTypeParameters(fn:AstFunction, typeParameters:Null<Array<String>>):AstFunction
		return copy(fn, fn.name, fn.isStatic, fn.metadata, typeParameters, fn.typeConstraints, fn.arguments, fn.result,
			fn.body, fn.span);

	public static inline function withArguments(fn:AstFunction, arguments:Array<AstArgument>):AstFunction
		return copy(fn, fn.name, fn.isStatic, fn.metadata, fn.typeParameters, fn.typeConstraints, arguments, fn.result,
			fn.body, fn.span);

	public static inline function withResult(fn:AstFunction, result:AstType):AstFunction
		return copy(fn, fn.name, fn.isStatic, fn.metadata, fn.typeParameters, fn.typeConstraints, fn.arguments, result,
			fn.body, fn.span);

	/**
	 * The parameter lists `fn` is declared with: its own, then each `@:overload(function(arguments) {})` gives, which shares its
	 * type parameters and result. Only a built-in method the compiler implements has more than one (`ProgramTyper`).
	 */
	public static function forms(fn:AstFunction):Array<AstFunction> {
		var result = [fn], metadata = fn.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "overload" && entry.arguments.length == 1)
					switch entry.arguments[0] {
						case Lambda(arguments, _, _, _, _, _, _): result.push(withArguments(fn, arguments));
						default:
					}
		return result;
	}

	/** `fn` as a function whose body is typed: the body of one `@:hlNative` binds (an extern with a body), which is checked. */
	public static function withBody(fn:AstFunction):AstFunction
		return fn.isExtern != true ? fn : copy(fn, fn.name, fn.isStatic, fn.metadata, fn.typeParameters,
			fn.typeConstraints, fn.arguments, fn.result, fn.body, fn.span, false);

	/** Whether `fn` carries the metadata `name` (`hlNative` for `@:hlNative`). */
	public static function hasMetadata(fn:AstFunction, name:String):Bool {
		var metadata = fn.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	/** Whether the source leaves part of `fn`'s signature to inference: its result or an argument has no type. */
	public static function leavesSignatureToInference(fn:AstFunction):Bool {
		if (isInferred(fn.result))
			return true;
		for (argument in fn.arguments)
			if (isInferred(argument.type))
				return true;
		return false;
	}

	public static function isInferred(type:AstType):Bool
		return switch type {
			case InferredType: true;
			default: false;
		};
}
