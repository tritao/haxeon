using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.NullSafetyRule;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;

/**
 * A generic class's erased code is made by the elaboration pass from its own-parameter typing (ADR 0032), and each boundary
 * the pass makes says which conversion of a type parameter it stands for (`TypedExpression.parameterSource`). That survives
 * a warm rebuild that reuses the class's typed code and one that types it again, and each gives the bytes a fresh build of
 * the same text gives.
 */
class GenericElaborationMain {
	static final BOX = [
		"class Box<T> {",
		"	final values:Array<T>;",
		"	public function new(values:Array<T>) this.values = values;",
		"	public function first():T return values.shift();",
		"}"
	];

	static function main():Void {
		var main = ["class Main {", "	static function main():Int return new Box([4, 5]).first();", "}"],
			edited = ["class Main {", "	static function main():Int return new Box([6, 5]).first() + 1;", "}"];
		var warm = compiler();
		warm.update("Box.hx", BOX.join("\n"));
		warm.update("Main.hx", main.join("\n"));
		warm.compile("Main");
		expectSource("a fresh build", warm);
		// The class is not typed again: its typed code is the previous build's.
		warm.update("Main.hx", edited.join("\n"));
		sameBytes("a warm rebuild that edits the user", warm.compile("Main"), fresh([
			"Box.hx" => BOX,
			"Main.hx" => edited
		]));
		expectSource("a warm rebuild that edits the user", warm);
		// The class is typed again.
		var box = BOX.copy();
		box[3] = "	public function first():T { var first = values.shift(); return first; }";
		warm.update("Box.hx", box.join("\n"));
		sameBytes("a warm rebuild that edits the class", warm.compile("Main"), fresh([
			"Box.hx" => box,
			"Main.hx" => edited
		]));
		expectSource("a warm rebuild that edits the class", warm);
		// A member whose type holds the parameter inside a structure (`Iterator<T>` is `{hasNext, next():T}`) is elaborated with the
		// structure's fields substituted.
		var items = [
			"class Items<T> {",
			"	final items:Array<T>;",
			"	public function new(items:Array<T>) this.items = items;",
			"	public function iterator():Iterator<T> return items.iterator();",
			"}"
		],
			loop = [
				"class Main {",
				"	static function main():Int {",
				"		var sum = 0;",
				"		for (x in new Items([1, 2])) sum += x;",
				"		return sum;",
				"	}",
				"}"
			];
		fresh(["Items.hx" => items, "Main.hx" => loop]);
		// A specialization's body builds a structure of its parameters and a lambda that captures one (as
		// `ObjectMap.keyValueIterator` does), and casts a Dynamic value to one (as `ObjectMap.get` does): the program has the
		// structure and the lambda name of the substituted types, not of the parameters, and the cast keeps the record a Dynamic
		// structure is, as it does at those types.
		var entries = [
			"class Entries<K, V> {",
			"	public function new() {}",
			"	public function entry(key:K, value:Dynamic):{key:K, value:V} return {key: key, value: cast value};",
			"	public function later(key:K):() -> K return () -> key;",
			"}"
		],
			keyed = [
				"class Key {",
				"	public function new() {}",
				"}",
				"class Main {",
				"	static function main():Int {",
				"		var entries = new Entries<Key, {x:Int}>(), key = new Key();",
				"		return entries.later(key)() == key ? entries.entry(key, {x: 1}).value.x : 0;",
				"	}",
				"}"
			];
		fresh(["Entries.hx" => entries, "Main.hx" => keyed]);
		// A constrained owner's member of another generic owner at its parameter (as `Set<T>` holds a `HashMap<T, Bool>`) is typed
		// as that owner's specialization at the substituted types: its method results are the specialization's, not the erased
		// owner's, so an iterator over them is one of the element type.
		var kept = [
			"class Kept<T:Hashable> {",
			"	final entries = new std.collections.HashMap<T, Bool>();",
			"	public function new() {}",
			"	public function add(value:T):Void entries.set(value, true);",
			"	public function iterator():Iterator<T> return entries.keys().iterator();",
			"}"
		],
			counted = [
				"class Main {",
				"	static function main():Int {",
				"		var kept = new Kept<Int>(), sum = 0;",
				"		kept.add(2);",
				"		kept.add(3);",
				"		for (value in kept) sum += value;",
				"		return sum;",
				"	}",
				"}"
			];
		fresh(["Kept.hx" => kept, "Main.hx" => counted]);
		Sys.println("PASS: a generic class's elaborated code survives warm rebuilds, and its boundaries name their type parameter");
	}

	static function compiler():Compiler {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		c.addSourceRoot("stdlib");
		return c;
	}

	/** A build of `files` by a compiler that has built nothing before. */
	static function fresh(files:Map<String, Array<String>>):CompileResult {
		var c = compiler();
		for (name => lines in files)
			c.update(name, lines.join("\n"));
		return c.compile("Main");
	}

	static function sameBytes(label:String, warm:CompileResult, fresh:CompileResult):Void {
		var left = warm.artifact.hashLink().hashLinkBytes().flatten(),
			right = fresh.artifact.hashLink().hashLinkBytes().flatten();
		if (left.compare(right) != 0)
			throw '$label: the warm rebuild gives other bytes than a fresh build';
	}

	/** `Box.first` reads `Null<T>` as `T`: erased, that is a cast from `Null<Dynamic>`, made for `T`. */
	static function expectSource(label:String, c:Compiler):Void {
		var program = c.lastTypedProgram;
		if (program == null)
			throw '$label: no typed program';
		var first:Null<TypedFunction> = null;
		for (typedClass in program.classes)
			if (typedClass.name == "Box")
				for (method in typedClass.methods)
					if (method.name == "Box.first")
						first = method;
		if (first == null)
			throw '$label: Box.first was not typed';
		var firstBody = first.body;
		var found = sourceIn(firstBody != null ? firstBody.decode() : []);
		if (found == null)
			throw '$label: no boundary in Box.first names its type parameter';
		switch found {
			case TTypeParameter(_, "T") | TNullable(TTypeParameter(_, "T")):
			default: throw '$label: the boundary names ${SemanticSignature.type(found)}, not T';
		}
	}

	static function sourceIn(statements:Array<TypedStatement>):Null<CompilerType> {
		for (statement in statements) {
			var found = switch statement {
				case TReturn(value, _): sourceOf(value);
				case TVar(_, value, _): sourceOf(value);
				default: null;
			};
			if (found != null)
				return found;
		}
		return null;
	}

	static function sourceOf(value:TypedExpression):Null<CompilerType> {
		var parameterSource = value.parameterSource;
		if (parameterSource != null)
			return parameterSource.source;
		return switch value.expression {
			case TCast(inner), TAbiCast(inner), TNullableWrap(inner), TCopy(inner, _),
				TToDynamic(inner): sourceOf(inner);
			case TBlockExpression(statements, result):
				var found = sourceIn(statements);
				found == null ? sourceOf(result) : found;
			default: null;
		};
	}
}
