using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;

class GeneratedEqualityProvenanceMain {
	static function create(sources:Map<String, String>):Compiler {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.developmentMetadata = true;
		for (path => source in sources)
			c.update(path, source);
		return c;
	}

	static function main():Void {
		var user = compiler.ir.model.SourceProvenance.user(new compiler.core.Source.SourceFile("empty-user.hx",
			"").span(0,
			0));
		var generatedSpan = compiler.core.Source.SourceSpan.generated("test-helper");
		var generated = compiler.ir.model.SourceProvenance.user(generatedSpan.merge(generatedSpan));
		var generatedLocation = generated.location;
		if (Needed.present(user.location, "user.location").generatedText
			|| generatedLocation == null || !generatedLocation.generatedText
			|| !Type.enumEq(generated.origin,
			compiler.ir.model.SourceProvenance.SourceOrigin.CompilerGenerated("test-helper")))
			throw "Generated spans must have explicit provenance without pretending to name a user snapshot";
		for (valueType in [
			"enum Value implements Equatable { Item(value:Int); }",
			"struct Value implements Equatable { public var value:Int; public function new(value:Int) this.value=value; }",
			"struct Value implements Equatable { public var value:Int; public var text:Null<String>; public var height:Null<Float>; public function new(value:Int) {this.value=value;text=null;height=null;} }"
		]) {
			var value = valueType.indexOf("enum") == 0 ? "Value.Item(1)" : "new Value(1)";
			var sources = [
				"Value.hx" => valueType,
				"A.hx" => "function same(a:Value,b:Value):Bool return a==b;",
				"B.hx" => "class B { public var value:Value; public function new(value:Value) this.value=value; }",
				"Main.hx" => 'function main():Int return A.same(new B($value).value,$value)?42:1;'
			];
			for (path in ["Main.hx", "A.hx", "B.hx", "Value.hx"])
				for (prefix in [false, true]) {
					var edited = sources.copy();
					edited.set(path, prefix ? "\n" + sources.get(path) : sources.get(path) + "\n// comment");
					var c = create(sources);
					c.compile("Main");
					c.update(path, edited.get(path));
					var warmResult = c.compile("Main");
					if (valueType.indexOf("height") >= 0) {
						var generatedOps = 0;
						// The nullable field helpers are generated and never called, so a HashLink build prunes them; a Wasm build keeps
						// what nothing reaches, so its IR still shows them.
						var inspected = create(edited);
						inspected.configure("generated-equality-wasm32", "generated-equality-wasm32",
							["target=wasm32"]);
						for (fn in inspected.compile("Main").ir.functions)
							for (row in fn.body.rows()) {
								if (fn.body.opcode(row).isTerminator())
									continue;
								var provenance = fn.body.provenance(row);
								switch provenance.origin {
									case CompilerGenerated("value-equality"):
										generatedOps++;
										if (provenance.location == null || !provenance.location.generatedText)
											throw "Built-in equality cannot borrow a caller snapshot";
									default:
								}
							}
						if (generatedOps == 0)
							throw "Nullable primitive equality helpers were not exercised";
					}
					var warm = warmResult.artifact.hashLink().hashLinkBytes().flatten(),
						cold = create(edited).compile("Main").artifact.hashLink().hashLinkBytes().flatten();
					if (warm.compare(cold) != 0)
						throw 'Shared helper provenance differs after editing $path (prefix=$prefix): $valueType';
				}
		}
		Sys.println("PASS: shared equality helpers retain deterministic provenance and a single current owner");
	}
}
