package std.schema;

import std.document.Block;
import std.document.Field;
import std.document.SourceRange;
import std.expression.Expression;

/** Where the effective value of a block's field comes from. The first of these that has one wins. */
enum FieldProvenance {
	/** The block sets it. */
	Explicit(field:Field);
	/** The `defaults KIND { ... }` block `scope` around it does. */
	Inherited(field:Field, scope:Block);
	/** The host's contextual defaults (`Schema.withDefaults`) do. */
	Contextual(expression:Expression);
	/** The schema declares it as the default. */
	SchemaDefault(expression:Expression);

	public function value():Expression {
		return switch this {
			case Explicit(field) | Inherited(field, _): field.expression;
			case Contextual(expression) | SchemaDefault(expression): expression;
		}
	}

	/** The assignment in the document, null for a default of the host or the schema, which is in none of its files. */
	public function assignment():Null<Field> {
		return switch this {
			case Explicit(field) | Inherited(field, _): field;
			case Contextual(_) | SchemaDefault(_): null;
		}
	}

	/** The file and bytes of the assignment, from its name to the end of its value. */
	public function range():Null<SourceRange> return assignment()?.range();

	/** One line for an inspector: `set at plan.hxon:4:9`, `defaults space at plan.hxon:2:20`, `host default` or `schema default`. */
	public function describe():String {
		return switch this {
			case Explicit(field): "set at " + field.range().describe();
			case Inherited(field, scope): 'defaults ${scope.kind} at ' + field.range().describe();
			case Contextual(_): "host default";
			case SchemaDefault(_): "schema default";
		}
	}
}
