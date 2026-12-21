package compiler.types;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast;

/**
 * A declaration other packages can use may not name an `internal` type in what they see of it (`E1031`): its supertypes,
 * type parameters' constraints, a typedef's type, an abstract's underlying and conversion types, an enum constructor's
 * arguments, and the types of its public members. Otherwise a package's user would hold a value whose type it cannot name,
 * and the package could no longer change that type freely. An internal declaration, a private one and a private member may
 * name internal types. Uses from another package are `InternalAccess`'s.
 */
class InternalExposure {
	final internalTypes:Map<String, SourceSpan>;

	/** The index whose units read each type this check names: a type that turns internal changes what its readers may show. */
	final declarations:DeclarationIndex;

	public function new(internalTypes:Map<String, SourceSpan>, declarations:DeclarationIndex) {
		this.internalTypes = internalTypes;
		this.declarations = declarations;
	}

	public function classDeclaration(decl:AstClass):Void
		if (visible(decl.visibility, true)) {
			var what = 'Class ${decl.name}',
				publicByDefault = decl.isExtern == true || has(decl.metadata, "publicFields");
			if (decl.base != null)
				type(decl.base, what, decl.span);
			types(decl.interfaces, what, decl.span);
			constraints(decl.typeConstraints, what);
			for (field in decl.fields ?? [])
				if (visible(field.visibility, publicByDefault))
					this.field(field, '${decl.name}.${field.name}');
			for (method in decl.methods ?? [])
				if (visible(method.visibility, publicByDefault) && !inheritsVisibility(method))
					signature(method, '${decl.name}.${method.name}');
		}

	public function interfaceDeclaration(decl:AstInterface):Void
		if (visible(decl.visibility, true)) {
			var what = 'Interface ${decl.name}';
			types(decl.bases, what, decl.span);
			constraints(decl.typeConstraints, what);
			for (field in decl.fields ?? [])
				this.field(field, '${decl.name}.${field.name}');
			for (method in decl.methods ?? [])
				if (method.visibility != AstVisibility.Private)
					signature(method, '${decl.name}.${method.name}');
		}

	public function enumDeclaration(decl:AstEnum):Void
		if (visible(decl.visibility, true)) {
			constraints(decl.typeConstraints, 'Enum ${decl.name}');
			for (entry in decl.cases ?? [])
				for (parameter in entry.params ?? [])
					type(parameter.type, '${decl.name}.${entry.name}', entry.span);
			for (method in decl.methods ?? [])
				if (visible(method.visibility, false))
					signature(method, '${decl.name}.${method.name}');
		}

	/** The declarations that have no unit of their own: typedefs, abstracts and a module's variables and functions. */
	public function others(program:AstProgram):Void {
		for (decl in program.aliases ?? [])
			if (visible(decl.visibility, true)) {
				type(decl.type, 'Typedef ${decl.name}', decl.span);
				constraints(decl.typeConstraints, 'Typedef ${decl.name}');
			}
		for (decl in program.abstracts ?? [])
			if (visible(decl.visibility, true)) {
				var what = 'Abstract ${decl.name}',
					publicByDefault = decl.isExtern == true || has(decl.metadata, "publicFields");
				type(decl.underlying, what, decl.span);
				types(decl.fromTypes, what, decl.span);
				types(decl.toTypes, what, decl.span);
				constraints(decl.typeConstraints, what);
				for (field in decl.fields ?? [])
					if (visible(field.visibility, publicByDefault))
						this.field(field, '${decl.name}.${field.name}');
				for (method in decl.methods ?? [])
					if (visible(method.visibility, publicByDefault))
						signature(method, '${decl.name}.${method.name}');
			}
		// A module's own variables and functions are public unless written otherwise.
		for (field in program.fields ?? [])
			if (visible(field.visibility, true))
				this.field(field, field.name);
		for (fn in program.functions ?? [])
			if (visible(fn.visibility, true))
				signature(fn, fn.name);
	}

	/** Whether other packages see a declaration written `visibility`, public when unwritten if `byDefault`. */
	static function visible(visibility:AstVisibility, byDefault:Bool):Bool
		return !visibility.isInternal() && visibility.reachable(byDefault);

	/** An override written without a modifier has the visibility of what it overrides, whose signature is checked there. */
	static function inheritsVisibility(method:AstFunction):Bool
		return method.isOverride == true && method.visibility == AstVisibility.Unwritten;

	function field(field:AstField, what:String):Void
		if (field.type != null)
			type(field.type, what, field.span);

	function signature(fn:AstFunction, what:String):Void {
		for (argument in fn.arguments ?? [])
			type(argument.type, what, fn.span);
		type(fn.result, what, fn.span);
		constraints(fn.typeConstraints, what);
	}

	function constraints(entries:Null<Array<AstTypeConstraint>>, what:String):Void
		for (entry in entries ?? [])
			type(entry.type, what, entry.span);

	function types(entries:Null<Array<AstType>>, what:String, span:SourceSpan):Void
		for (entry in entries ?? [])
			type(entry, what, span);

	function type(value:AstType, what:String, span:SourceSpan):Void
		switch value {
			case NamedType(name):
				require(name, what, span);
			case AppliedType(name, arguments):
				require(name, what, span);
				types(arguments, what, span);
			case ArrayType(element), NullableType(element):
				type(element, what, span);
			case MapType(key, element):
				type(key, what, span);
				type(element, what, span);
			case FunctionType(arguments, result, _):
				types(arguments, what, span);
				type(result, what, span);
			case AnonymousType(fields):
				for (field in fields)
					type(field.type, what, field.span);
			case IntType, BoolType, FloatType, StringType, VoidType, InferredType, ErrorType(_),
				NativeAbstractType(_, _):
		}

	function require(name:String, what:String, span:SourceSpan):Void {
		declarations.readNamedType(name);
		if (internalTypes.exists(name))
			throw new CompileError(new Diagnostic(DiagnosticCode.INTERNAL_ACCESS,
				'$what is public but exposes $name, which is internal: make it internal too, or keep $name out of it',
				span));
	}

	static function has(metadata:Null<Array<AstMetadata>>, name:String):Bool {
		for (entry in metadata ?? [])
			if (entry.name == name)
				return true;
		return false;
	}
}
