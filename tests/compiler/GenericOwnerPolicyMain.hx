import compiler.core.Source.SourceFile;
import compiler.semantic.GenericSpecializationRegistry;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.typing.TypingSession;
import runtime.ValueText;

/** Owner identity must be stable across sessions and retain the layouts it uses. */
class GenericOwnerPolicyMain {
	static function main():Void {
		var source =
			'struct First { public var value:Int; } struct Second { public var value:Int; } '
			+ 'class Reference {} class OtherReference {} '
			+ 'class Box<T, U> { public var value:T; public var reference:U; } '
			+ 'class RefBox<T> { public var value:T; } '
			+ 'class Constrained<T:Equatable> { public var value:T; } '
			+ 'class Nested<T, U> { public var value:T; public var references:Array<U>; } '
			+ 'class Parent<T> {} class Derived<T, U> extends Parent<U> { public var value:T; } '
			+ 'class Recursive<T> { public var next:Recursive<Array<T>>; } '
			+ 'function main():Int return 42;';
		var syntax = new Parser(new Lexer(new SourceFile("OwnerPolicy.hx", source)).tokenize()).parseProgram(),
			semantic = SemanticProgram.analyze(syntax),
			names = new GenericSpecializationRegistry(),
			first = session(semantic, names),
			firstValue = instance("First"),
			secondValue = instance("Second"),
			reference = instance("Reference"),
			otherReference = instance("OtherReference");
		var box = first.representation.genericOwner(instance("Box", [firstValue, reference]));
		if (box == null || box.policies.join(",") != "layout,shape"
			|| !runtime.EnumOf.enumEq(box.typeArguments[0], firstValue)
			|| !runtime.EnumOf.enumEq(box.typeArguments[1], TDynamic)) throw "incorrect owner substitutions";
		var same = first.representation.genericOwner(instance("Box", [firstValue, otherReference]));
		if (same != box || first.representation.genericOwnerRequestCount() != 1) throw "owner shape was not shared";
		var other = first.representation.genericOwner(instance("Box", [secondValue, reference]));
		if (other == null || other.name == box.name) throw "different value layouts shared an owner";
		var nested = first.representation.genericOwner(instance("Nested", [firstValue, reference]));
		if (nested == null || nested.policies.join(",") != "layout,layout"
			|| !runtime.EnumOf.enumEq(nested.typeArguments[1], reference))
			throw "nested field erased its element representation";
		var inherited = first.representation.genericOwner(instance("Derived", [firstValue, reference]));
		if (inherited == null
			|| inherited.policies.join(",") != "layout,layout") throw "generic base erased its argument";
		if (first.representation.genericOwner(instance("Box", [reference, otherReference])) != null)
			throw "reference-only owner should retain its existing shared representation";
		if (first.representation.genericOwner(instance("Box", [TArray(firstValue), reference])) != null)
			throw "an array reference should not force the owner's value layout";
		var deeplyNested:CompilerType = TInt;
		for (_ in 0...80) deeplyNested = TArray(deeplyNested);
		if (first.representation.genericOwner(instance("RefBox", [deeplyNested])) != null)
			throw "a shared reference owner should not be subject to the specialization nesting limit";
		if (first.representation.genericOwner(instance("Box", [firstValue, deeplyNested])) != box)
			throw "an erased reference argument must not count toward the specialized owner's limit";
		var open:CompilerType = TTypeParameter(DeclarationId.of("generic"), "T");
		for (_ in 0...80) open = TArray(open);
		if (first.representation.genericOwner(instance("Constrained", [open])) != null)
			throw "an open owner must not be checked as a concrete specialization";
		var bounded:CompilerType = TInt;
		for (_ in 0...63) bounded = TArray(bounded);
		if (first.representation.genericOwner(instance("Constrained", [bounded])) == null)
			throw "an owner at the nesting limit must still specialize";
		expectComplexityLimit(first, TArray(bounded));
		var broad:CompilerType = TInt;
		for (_ in 0...12) broad = TFunction([broad, broad], TVoid, []);
		expectComplexityLimit(first, broad);
		var fields:Array<compiler.types.Type.AnonymousField> = [];
		var tree:CompilerType = TAnonymous("Tree", fields);
		fields.push({name: "children", type: TArray(tree), optional: false, isFinal: false});
		if (first.representation.genericOwner(instance("Constrained", [tree])) == null)
			throw "a recursive anonymous record must not exhaust the complexity limit";
		var recursive = first.representation.genericOwner(instance("Recursive", [firstValue]));
		if (recursive == null) throw "recursive owner containing a value was not specialized";
		var beforeNested = first.representation.genericOwnerRequestCount();
		registerTypes(first, instance("Recursive", [TArray(firstValue)]));
		if (first.representation.genericOwnerRequestCount() != beforeNested)
			throw "recursive reference containers caused unbounded owner specialization";
		var second = session(semantic, new GenericSpecializationRegistry(names.exportState()));
		var reloaded = second.representation.genericOwner(instance("Box", [firstValue, reference]));
		if (reloaded == null || reloaded.name != box.name || second.representation.genericOwnerRequestCount() != 1)
			throw "owner identity or discovery changed across typing sessions";
		registerTypes(second, TFunction([TArray(instance("Nested", [firstValue, reference]))], TVoid, []));
		if (second.representation.genericOwnerRequestCount() != 2
			|| second.representation.genericOwnerRequest(1).origin != "Nested")
			throw "signature type discovery missed a nested generic owner";
		if (first.representation.genericOwner(instance("Box",
			[firstValue, TTypeParameter(DeclarationId.of("fn"), "T")])) != null)
			throw "an open generic owner was registered as a concrete layout";
		println("PASS: generic value owners have deterministic layout-aware identities");
	}

	/** Registers what `type` reaches, as a declaration's types are registered (`ProgramTypeUses`). */
	static function registerTypes(session:TypingSession, type:CompilerType):Void {
		var uses = compiler.types.typing.ProgramTypeUses.add(session, null, type);
		if (uses != null)
			uses.register(session, null, false);
	}

	static function expectComplexityLimit(session:TypingSession, argument:CompilerType):Void {
		var failure:Null<String> = null;
		try session.representation.genericOwner(instance("Constrained", [argument])) catch (error:Dynamic) failure =
			ValueText.of(error);
		if (failure == null
			|| !failure.contains("E1028")) throw 'expected specialization complexity diagnostic, got $failure';
	}

	static function instance(name:String, ?arguments:Array<CompilerType>):CompilerType
		return TInstance(Class, DeclarationId.of(name), arguments == null ? [] : arguments);

	static function session(semantic:SemanticProgram, names:GenericSpecializationRegistry):TypingSession {
		var result = new TypingSession(null, names);
		result.bindSemantic(semantic);
		result.bindNominalDeclarations();
		return result;
	}
}
