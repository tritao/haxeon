package compiler.syntax;

import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstType;

class RpcServiceDeclaration {
	public static function validate(declaration:AstInterface,
			fail:(String, SourceSpan) -> Void):Void {
		validateOwner(declaration, fail);
		for (method in declaration.methods)
			if (method.isStatic || (method.typeParameters != null && method.typeParameters.length != 0)
				|| method.arguments.length != 1 || AstPredicates.isOptionalArgument(method.arguments[0])
				|| method.arguments[0].type.match(AppliedType(StdlibNames.REST, _))
				|| method.result.match(VoidType))
				fail('RPC method "${declaration.name}.${method.name}" must take one required request and return one response',
					method.span);
	}

	/**
	 * What `ServiceDispatch` takes, whose arguments are fields of a JSON object: a method may have any number of parameters,
	 * optional ones among them, and return nothing. `ofAsync` (`allowFuture`) also takes one whose result `isFuture`.
	 */
	public static function validateDispatch(declaration:AstInterface, allowFuture:Bool, isFuture:(AstType) -> Bool,
			fail:(String, SourceSpan) -> Void):Void {
		validateOwner(declaration, fail);
		for (method in declaration.methods) {
			if (method.isStatic || (method.typeParameters != null && method.typeParameters.length != 0))
				fail('Service method "${declaration.name}.${method.name}" must be a non-generic instance method',
					method.span);
			for (argument in method.arguments)
				if (argument.type.match(AppliedType(StdlibNames.REST, _)))
					fail('Service method "${declaration.name}.${method.name}" cannot take rest parameters',
						argument.span);
			if (!allowFuture && isFuture(method.result))
				fail('Service method "${declaration.name}.${method.name}" returns a Future, but ServiceDispatch.of answers each call at once; use ServiceDispatch.ofAsync',
					method.span);
		}
	}

	static function validateOwner(declaration:AstInterface, fail:(String, SourceSpan) -> Void):Void
		if (declaration.typeParameters.length != 0 || declaration.bases.length != 0
			|| declaration.fields.length != 0 || declaration.methods.length == 0)
			fail('RPC service "${declaration.name}" must be a nonempty, non-generic interface with only its own methods',
				declaration.span);
}
