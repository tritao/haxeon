package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstVisibility;

/**
 * Warns about each private declaration its module never names (`W1006`, docs/design/DEAD_CODE_WARNINGS.md): a private
 * module-level variable, a private type, and a private member of an abstract, an enum or a private class. Only code in the
 * module can name these (an abstract, an enum or a private class has no subclass elsewhere), so the module's text decides.
 *
 * A declaration is unused when its name is written nowhere else in the module's source: not in code, an inactive `#if` branch,
 * an interpolated string, a comment or a string. Any of those leaves it unreported, so the check can only miss an unused
 * declaration, never report a used one. Members the compiler calls by name or by metadata are not reported: constructors,
 * property accessors, overrides, methods of a type that implements interfaces, `toString`, iterators, and anything with
 * metadata. The parse runs it, like `LocalBindingChecker`, so it follows the module's text and nothing else.
 */
@:nullSafety(Strict)
class PrivateDeclarationChecker {
	/** Members the compiler or the runtime calls without their name being written. */
	static final IMPLICIT = [
		"new", "main", "toString", "iterator", "keyValueIterator", "hasNext", "next", "hashCode", "equals", "compare",
		"compareTo", "dispose"
	];

	final file:SourceFile;
	final warnings:Array<Diagnostic>;

	function new(file:SourceFile, warnings:Array<Diagnostic>) {
		this.file = file;
		this.warnings = warnings;
	}

	/** Adds the unused private declarations of `program`, the parse of `file`, to `warnings`. */
	public static function check(program:AstProgram, file:SourceFile, warnings:Array<Diagnostic>):Void {
		var found:Array<Diagnostic> = [], checker = new PrivateDeclarationChecker(file, found);
		if (program.fields != null)
			for (field in program.fields)
				if (field.visibility == AstVisibility.Private)
					checker.candidate("variable", field.name, field.metadata, field.span, field.nameSpan);
		for (decl in program.aliases)
			if (decl.visibility == AstVisibility.Private)
				checker.candidate("type", decl.name, decl.metadata, decl.span, decl.nameSpan);
		for (decl in program.interfaces)
			if (decl.visibility == AstVisibility.Private)
				checker.candidate("type", decl.name, [], decl.span, decl.nameSpan);
		for (decl in program.classes)
			if (decl.visibility == AstVisibility.Private) {
				checker.candidate("type", decl.name, decl.metadata, decl.span, decl.nameSpan);
				checker.members(decl.fields, decl.interfaces.length > 0 ? [] : decl.methods);
			}
		for (decl in program.enums) {
			if (decl.visibility == AstVisibility.Private)
				checker.candidate("type", decl.name, decl.metadata, decl.span, decl.nameSpan);
			checker.members(decl.fields ?? [], decl.methods ?? []);
		}
		for (decl in program.abstracts) {
			if (decl.visibility == AstVisibility.Private)
				checker.candidate("type", decl.name, decl.metadata ?? [], decl.span, decl.nameSpan);
			var conformances = decl.conformances;
			checker.members(decl.fields, conformances != null && conformances.length > 0 ? [] : decl.methods);
		}
		found.sort((left, right) -> left.span.start - right.span.start);
		for (warning in found)
			warnings.push(warning);
	}

	/** The members of a type only its module can reach: those not written public (or internal). */
	function members(fields:Array<AstField>, methods:Array<AstFunction>):Void {
		for (field in fields)
			if (!field.visibility.reachable(false))
				candidate("field", field.name, field.metadata, field.span, field.nameSpan);
		for (method in methods)
			if (!method.visibility.reachable(false) && method.isOverride != true && method.isExtern != true
				&& IMPLICIT.indexOf(method.name) < 0 && !StringTools.startsWith(method.name, "get_")
				&& !StringTools.startsWith(method.name, "set_"))
				candidate(method.isStatic ? "function" : "method", method.name, method.metadata ?? [], method.span,
					method.nameSpan);
	}

	function candidate(what:String, name:String, metadata:Array<AstMetadata>, span:SourceSpan,
			nameSpan:Null<SourceSpan>):Void {
		if (span.file.origin != file || StringTools.startsWith(name, "_"))
			return;
		for (entry in metadata)
			if (entry.name != compiler.WarningRule.WarningSuppressions.METADATA)
				return;
		if (writtenAgain(name))
			return;
		warnings.push(new Diagnostic(DiagnosticCode.UNUSED_PRIVATE, 'Unused private $what $name', nameSpan ?? span,
			Warning));
	}

	/** Whether `name` is written as a word more than once in the source; the search allocates nothing and stops at the second. */
	function writtenAgain(name:String):Bool {
		var bytes = file.bytes, first = LocalBindingChecker.wordAt(bytes, name, 0, bytes.length);
		return first >= 0 && LocalBindingChecker.wordAt(bytes, name, first + name.length, bytes.length) >= 0;
	}
}
