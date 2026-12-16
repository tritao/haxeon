import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;

/**
 * A structure is a reference and compares by identity, as in Haxe: it conforms to neither `Equatable` nor `Hashable`, so value
 * equality and hashing come only from a declared value type. A map keyed by a structure is an identity map.
 */
class AnonymousConformanceMain {
	static inline final IDENTITY_HINT = "a structure compares by identity";

	static function main():Void {
		rejected('typedef Pair = {x:Int, y:Int}; function main():Int { var a:Pair = {x:0, y:1}; return haxeon.Equality.equals(a, a) ? 1 : 0; }',
			"does not conform to Equatable");
		rejected('function main():Int return haxeon.Hashing.hash({x:1});', "does not conform to Hashable");
		rejected('function main():Int return haxeon.Hashing.hash(({x:1} : Null<{x:Int}>));',
			"does not conform to Hashable");
		rejected('function hashable<T:Hashable>(value:T):Int return 0; function main():Int return hashable({x:1});',
			"does not satisfy constraint");
		rejected('function main():Int { var set = new std.collections.Set<{x:Int}>(); return set.size(); }',
			"does not satisfy constraint");
		rejected('function main():Int return std.collections.Set.of([{x:1}]).size();', "does not satisfy constraint");
		// Hashable implies Equatable, which a structure payload already lacks.
		rejectedPayload('enum Key implements Hashable { Point(at:{x:Int}); } function main():Int return 0;',
			"Equatable");
		rejectedPayload('enum Key implements Equatable { Point(at:{x:Int}); } function main():Int return 0;',
			"Equatable");
		rejectedPayload('struct Key implements Hashable { public final at:{x:Int}; public function new(at:{x:Int}) this.at = at; } function main():Int return haxeon.Hashing.hash(new Key({x:1}));',
			"Equatable");
		// A structure key compiles to an identity map, which needs no conformance of the key.
		accepted('typedef Pair = {x:Int, y:Int}; function main():Int { var a:Pair = {x:0, y:1}; var map:Map<Pair, Int> = [a => 1]; return map.exists({x:0, y:1}) ? 1 : 0; }');
		accepted('function main():Int { var map = new Map<{x:Int}, String>(); map.set({x:1}, "a"); var count = 0; for (_ in map.keys()) count++; return count; }');
		// A handwritten hash of a struct may read a structure field: only synthesis needs the field's conformance.
		accepted('struct Key implements Hashable { public final at:{x:Int}; public function new(at:{x:Int}) this.at = at; public function equals(other:Key):Bool return at.x == other.at.x; public function hash():Int return at.x; } function main():Int return haxeon.Hashing.hash(new Key({x:1}));');
		Sys.println("PASS: structures conform to neither Equatable nor Hashable, and key identity maps");
	}

	static function diagnosticOf(source:String):Null<CompileError> {
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", source);
		try
			compiler.compile("Main")
		catch (error:CompileError)
			return error;
		return null;
	}

	/** `source` fails with E1025 naming `expected`, and with the identity hint. */
	static function rejected(source:String, expected:String):Void {
		var diagnostic = diagnosticOf(source);
		if (diagnostic == null || diagnostic.diagnostic.code != "E1025"
			|| diagnostic.diagnostic.message.indexOf(expected) < 0
			|| diagnostic.diagnostic.message.indexOf(IDENTITY_HINT) < 0)
			throw 'Expected E1025 "$expected" with "$IDENTITY_HINT" for $source, got ${diagnostic == null ? "success" : diagnostic.diagnostic.message}';
	}

	/** `source` declares a value type whose synthesized `capability` meets a structure field or payload. */
	static function rejectedPayload(source:String, capability:String):Void {
		var diagnostic = diagnosticOf(source);
		if (diagnostic == null || diagnostic.diagnostic.code != "E1025"
			|| diagnostic.diagnostic.message.indexOf('does not conform to $capability') < 0)
			throw 'Expected E1025 does not conform to $capability for $source, got ${diagnostic == null ? "success" : diagnostic.diagnostic.message}';
	}

	static function accepted(source:String):Void {
		var diagnostic = diagnosticOf(source);
		if (diagnostic != null)
			throw 'Expected $source to compile, got ${diagnostic.diagnostic.message}';
	}
}
