package compiler.semantic;

import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.syntax.Ast;

/**
 * The lifetime groups a program's declarations name (docs/adr/0037): `@:lifetime(group)` on a class or an enum asks the
 * VM to keep its instances in pages of the group's own, apart from the scratch allocated beside them, so the pages empty
 * together. A placement hint: a VM that ignores it runs the program the same.
 *
 * A subclass does not inherit its parent's group; a generic class's specializations share its declaration's.
 */
@:nullSafety(Strict)
class LifetimeGroups {
	/** The most groups a program names; the VM has a page class for each. */
	public static inline final LIMIT = 8;

	static inline final META = "lifetime";

	/**
	 * The group of each class and enum of `program` that names one, by its name, checked: one group a declaration, at most
	 * `LIMIT` groups. A generic class's specializations are not listed: `groupOf` finds theirs by their names.
	 */
	public static function of(program:AstProgram):Map<String, String> {
		var groups:Map<String, String> = [],
			named:Array<{group:String, entry:AstMetadata}> = [],
			known:Map<String, Bool> = [];
		function declare(name:String, metadata:Array<AstMetadata>):Void {
			for (entry in metadata) {
				if (entry.name != META)
					continue;
				var group = switch entry.arguments {
					case [Variable(group, _)]: group;
					default:
						throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
							"@:lifetime takes one group name, as in @:lifetime(syntax)", entry.span));
				}
				var earlier = groups.get(name);
				if (earlier != null && earlier != group)
					throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'`$name` names two lifetime groups, `$earlier` and `$group`', entry.span));
				groups.set(name, group);
				if (!known.exists(group)) {
					known.set(group, true);
					named.push({group: group, entry: entry});
				}
			}
		}
		for (declaration in program.classes)
			declare(declaration.name, declaration.metadata);
		for (declaration in program.enums)
			declare(declaration.name, declaration.metadata);
		if (named.length > LIMIT) {
			// By name, so the group reported does not depend on the order modules are visited in.
			named.sort((a, b) -> a.group < b.group ? -1 : a.group > b.group ? 1 : 0);
			var names = [for (use in named) use.group];
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'A program names at most $LIMIT lifetime groups; it names ${names.length} (`${names.join("`, `")}`)',
				named[LIMIT].entry.span));
		}
		return groups;
	}

	/**
	 * `groups` as a key, the same for the same groups whatever their order: a backend writes them beside the IR, so a module made
	 * for other groups is not one to reuse (`BackendSession.environmentKey`).
	 */
	public static function key(groups:Map<String, String>):String {
		var pairs = [for (name => group in groups) name + "=" + group];
		pairs.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		return pairs.join(";");
	}

	/** The group of type `name`, a specialization of a generic class taking its declaration's, or null for none. */
	public static function groupOf(groups:Map<String, String>, name:String):Null<String> {
		var group = groups.get(name);
		if (group != null)
			return group;
		var declaration = GeneratedNames.ownerSpecializationDeclaration(name);
		return declaration == null ? null : groups.get(declaration);
	}
}
