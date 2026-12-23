package cli.lint;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstVisibility;

/** One class declaring `public function dispose():Void` without implementing `std.Disposable`. */
typedef DisposableInterfaceFinding = {
	final start:Int;
	final className:String;
}

/**
 * Opt-in syntax/AST lint rule `disposable-interface`: flags classes declaring a non-override, non-static
 * `public function dispose():Void` (zero required arguments, `Void` or omitted return type) without declaring
 * `implements std.Disposable` or `implements Disposable`.
 */
class DisposableInterfaceLint {
	public static function find(path:String, source:String):Array<DisposableInterfaceFinding> {
		var program = UnwrapInTryLint.parseProgram(new SourceFile(path, source));
		return program == null ? [] : findInProgram(program);
	}

	public static function findInProgram(program:AstProgram):Array<DisposableInterfaceFinding> {
		var findings:Array<DisposableInterfaceFinding> = [];
		var disposableAliases:Array<String> = ["Disposable", "std.Disposable"];
		for (imp in program.imports)
			if ((imp.path == "std.Disposable" || imp.path == "Disposable") && imp.alias != null)
				disposableAliases.push(imp.alias);
		for (cls in program.classes) {
			if (cls.isExtern == true)
				continue;
			if (implementsDisposable(cls.interfaces, disposableAliases))
				continue;
			for (method in cls.methods)
				if (isDisposeMethod(method))
					findings.push({
						start: (method.nameSpan ?? method.span).start,
						className: cls.name
					});
		}
		return findings;
	}

	static function implementsDisposable(interfaces:Array<AstType>, aliases:Array<String>):Bool {
		for (iface in interfaces)
			switch iface {
				case NamedType(name):
					if (aliases.indexOf(name) >= 0)
						return true;
				default:
			}
		return false;
	}

	static function isDisposeMethod(method:AstFunction):Bool {
		if (method.name != "dispose" || method.isStatic || method.isOverride == true)
			return false;
		if (method.visibility != AstVisibility.Public)
			return false;
		for (arg in method.arguments)
			if (!arg.optional && arg.defaultValue == null)
				return false;
		return switch method.result {
			case VoidType | InferredType: true;
			default: false;
		};
	}
}
