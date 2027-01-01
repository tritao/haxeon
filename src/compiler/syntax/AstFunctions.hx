package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.syntax.AstBody;

/**
 * Copies of a parsed function with some parts replaced. `copy` is the one place that lists every field of `AstFunction`, so a pass that
 * rewrites a signature or a body cannot drop a modifier (`inline`, `extern`, visibility, `override`) or the metadata typing acts on
 * (`@:keep`, `@:expose`, `@:pure`); a field added to `AstFunction` is added here. The parts are plain arguments, not a record of
 * overrides, so a copy allocates only the new function.
 */
class AstFunctions {
	@:processWide("the arguments of released metadata: nothing reads or writes a declaration's expressions after release")
	static final EMPTY_EXPRESSIONS:Array<AstExpression> = [];

	/** Releases the bodies of every function `program` declares (docs/adr/0038), for their owner once nothing reads them. */
	public static function releaseBodies(program:AstProgram):Void
		releaseDeclared(program.functions, program.classes, program.interfaces, program.enums, program.abstracts);

	/**
	 * Releases the declaration-level expressions (`defaultValue`, `initializer`, metadata arguments, enum constants and abstract
	 * values) of `program`, once typing is done and nothing reads them: otherwise they pin the `syntax` lifetime group's pages
	 * past typing's collection even after every function body is released.
	 */
	public static function releaseExpressions(program:AstProgram):Void
		releaseDeclaredExpressions(program.functions, program.classes, program.interfaces, program.enums,
			program.abstracts, program.aliases);

	/** Releases the declaration-level expressions of a single function (its metadata arguments and parameter defaults). */
	public static function releaseFunctionExpressions(fn:AstFunction):Void {
		releaseMetadataExpressions(fn.metadata);
		for (argument in fn.arguments) {
			argument.defaultValue = null;
			releaseMetadataExpressions(argument.metadata);
		}
	}

	public static function releaseMetadataExpressions(metadata:Null<Array<AstMetadata>>):Void {
		if (metadata != null)
			for (entry in metadata)
				if (entry.arguments.length > 0)
					entry.arguments = EMPTY_EXPRESSIONS;
	}

	static function releaseFieldExpressions(fields:Null<Array<AstField>>):Void {
		if (fields != null)
			for (field in fields) {
				field.initializer = null;
				releaseMetadataExpressions(field.metadata);
			}
	}

	/** Releases the declaration-level expressions of the given declarations. */
	public static function releaseDeclaredExpressions(functions:Array<AstFunction>, classes:Array<AstClass>,
			interfaces:Array<AstInterface>, enums:Array<AstEnum>, abstracts:Array<AstAbstract>,
			aliases:Array<AstTypeAlias>):Void {
		for (fn in functions)
			releaseFunctionExpressions(fn);
		for (classDecl in classes) {
			releaseMetadataExpressions(classDecl.metadata);
			releaseFieldExpressions(classDecl.fields);
			for (method in classDecl.methods)
				releaseFunctionExpressions(method);
		}
		for (interfaceDecl in interfaces) {
			releaseMetadataExpressions(interfaceDecl.documentationMetadata);
			releaseFieldExpressions(interfaceDecl.fields);
			for (method in interfaceDecl.methods)
				releaseFunctionExpressions(method);
		}
		for (enumDecl in enums) {
			releaseMetadataExpressions(enumDecl.metadata);
			releaseFieldExpressions(enumDecl.fields);
			if (enumDecl.methods != null)
				for (method in enumDecl.methods)
					releaseFunctionExpressions(method);
			if (enumDecl.constants != null)
				for (constant in enumDecl.constants) {
					constant.defaultValue = null;
					releaseMetadataExpressions(constant.metadata);
				}
			for (c in enumDecl.cases) {
				releaseMetadataExpressions(c.metadata);
				c.constants = null;
			}
		}
		for (abstractDecl in abstracts) {
			releaseMetadataExpressions(abstractDecl.metadata);
			releaseFieldExpressions(abstractDecl.fields);
			for (method in abstractDecl.methods)
				releaseFunctionExpressions(method);
			if (abstractDecl.values != null && abstractDecl.values.length > 0)
				abstractDecl.values.truncate(0);
			if (abstractDecl.units != null && abstractDecl.units.length > 0)
				abstractDecl.units.truncate(0);
		}
		for (aliasDecl in aliases)
			releaseMetadataExpressions(aliasDecl.metadata);
	}

	/** Releases the bodies of the given functions and of the given declarations' methods. */
	public static function releaseDeclared(functions:Array<AstFunction>, classes:Array<AstClass>,
			interfaces:Array<AstInterface>, enums:Array<AstEnum>, abstracts:Array<AstAbstract>):Void
		eachDeclaredBody(functions, classes, interfaces, enums, abstracts, body -> body.release());

	/** Holds packed the bodies of every function `program` declares (`AstBody.pack`); returns the bytes that freed. */
	public static function packBodies(program:AstProgram, scratch:compiler.core.Lz4Scratch,
			names:compiler.core.SharedNames):Int
		return packDeclared(program.functions, program.classes, program.interfaces, program.enums, program.abstracts,
			scratch, names);

	/** Holds packed the bodies of the given functions and of the given declarations' methods; returns the bytes that freed. */
	public static function packDeclared(functions:Array<AstFunction>, classes:Array<AstClass>,
			interfaces:Array<AstInterface>, enums:Array<AstEnum>, abstracts:Array<AstAbstract>,
			scratch:compiler.core.Lz4Scratch,
			names:compiler.core.SharedNames):Int {
		var freed = 0;
		eachDeclaredBody(functions, classes, interfaces, enums, abstracts, body -> freed += body.pack(scratch, names));
		return freed;
	}

	static function eachDeclaredBody(functions:Array<AstFunction>, classes:Array<AstClass>,
			interfaces:Array<AstInterface>, enums:Array<AstEnum>, abstracts:Array<AstAbstract>,
			visit:(AstBody) -> Void):Void {
		for (fn in functions)
			visit(fn.body);
		for (classDecl in classes)
			for (method in classDecl.methods)
				visit(method.body);
		for (interfaceDecl in interfaces)
			for (method in interfaceDecl.methods)
				visit(method.body);
		for (enumDecl in enums)
			if (enumDecl.methods != null)
				for (method in enumDecl.methods)
					visit(method.body);
		for (abstractDecl in abstracts)
			for (method in abstractDecl.methods)
				visit(method.body);
	}

	/** `fn` with the given name, staticness, metadata, signature, body and span; its modifiers are `fn`'s. */
	public static function copy(fn:AstFunction, name:String, isStatic:Bool, metadata:Null<Array<AstMetadata>>,
			typeParameters:Null<Array<String>>,
			typeConstraints:Null<Array<AstTypeConstraint>>, arguments:Array<AstArgument>, result:AstType, body:AstBody,
			span:SourceSpan, ?isExtern:Bool, ?bodySlice:compiler.syntax.Ast.AstBodySlice):AstFunction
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
			isAsync: fn.isAsync,
			metadata: metadata,
			typeParameters: typeParameters,
			typeConstraints: typeConstraints,
			arguments: arguments,
			result: result,
			body: body,
			bodySlice: bodySlice != null ? bodySlice : (body == fn.body ? fn.bodySlice : null),
			span: span
		};

	/**
	 * Returns `fn`'s parsed `AstBody`, materializing it on demand from `fn.bodySlice` when the function was
	 * skeleton-parsed with `Parser.skipBodies` and `Parser.recordSkippedBodySlices`.
	 * Thread-safe when each caller passes its own `scratch` (or leaves it null).
	 */
	public static function ensureBody(fn:AstFunction, ?scratch:compiler.syntax.Parser.ParserScratch):AstBody {
		var slice = fn.bodySlice;
		if (slice == null)
			return fn.body;
		return compiler.syntax.Parser.parseBodySlice(slice, fn.arguments, scratch).body;
	}

	/** `fn` with a different signature and `AstBody` under `name`. */
	public static inline function withSignatureBody(fn:AstFunction, name:String,
			typeConstraints:Null<Array<AstTypeConstraint>>, arguments:Array<AstArgument>,
			result:AstType, body:AstBody):AstFunction
		return copy(fn, name, fn.isStatic, fn.metadata, fn.typeParameters, typeConstraints, arguments, result,
			body, fn.span);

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

	/**
	 * Whether `fn`'s result is what its body tells, which nobody has written: `return [x]`, `return Future.resolved(x)`, or an
	 * `async` function's future. What asks how a type parameter is held before the body is typed takes the result to hold it.
	 */
	public static inline function infersResult(fn:AstFunction):Bool
		return isInferred(fn.result);

	public static function isInferred(type:AstType):Bool
		return switch type {
			case InferredType: true;
			default: false;
		};
}
