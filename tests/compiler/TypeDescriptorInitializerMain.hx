import compiler.Frontend;
import compiler.core.Source.SourceFile;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.IrOpcode;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept;
import compiler.ir.pipeline.IrProgramDeclarations;
import compiler.ir.pipeline.ProgramFacts;
import compiler.ir.pipeline.TargetProfile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;

/**
 * The boot functions that make the type descriptors make at most 128 each, and keep each descriptor live only while they
 * set its fields: bases are set afterwards, from the globals. A program can name thousands of declarations, and HashLink's
 * JIT spent more than a gigabyte compiling one function that made them all.
 */
class TypeDescriptorInitializerMain {
	static function main():Void {
		var count = 300, source = new std.text.StringBuilder();
		source.append("class C0 { public function new() {} }\n");
		for (index in 1...count)
			source.append('class C$index extends C${index - 1} {}\n');
		source.append("function main():Int { var all:Array<Dynamic> = [");
		source.append([for (index in 0...count) 'C$index'].join(", "));
		source.append("]; return all.length; }\n");
		var program = Frontend.compile(source.toString()), parts = 0, made = 0, bases = 0;
		for (fn in program.functions) {
			if (!fn.name.startsWith(IrTypeDescriptors.INITIALIZER))
				continue;
			parts++;
			var body = fn.encodedBody(), latest = -1, own = 0;
			for (row in body.rows()) {
				for (index in 0...body.operandCount(row)) {
					var operand = body.operand(row, index), defining = body.definingRow(operand);
					if (defining >= 0 && body.opcode(defining) == IrOpcode.NewObject && (operand:Int) != latest)
						throw '${fn.name}: descriptor value $operand is used after the next descriptor is made';
				}
				if (body.opcode(row) == IrOpcode.NewObject) {
					latest = body.output(row);
					own++;
				}
				if (body.opcode(row) == IrOpcode.FieldSet && body.symbol(row).name == "base")
					bases++;
			}
			if (own > 128)
				throw '${fn.name} makes $own descriptors';
			made += own;
		}
		if (made < count || bases < count - 1 || parts < 6)
			throw 'Expected $count descriptors and ${count - 1} bases in at least 6 parts, found $made and $bases in $parts';
		checkMemberlessClassDescriptors();
		checkDescriptorReuse();
		println("PASS: type descriptors are made 128 at a time, each live only while its own fields are set");
	}

	/** A warm build may discover the same specializations in a different order. Only changes to the lookups matter. */
	static function checkDescriptorReuse():Void {
		var source = "class First {} class Second {} function main():Int return 0;",
			typed = Frontend.type(source),
			kept = new IrTypeDescriptorsKept();
		var natives:Array<IrNative> = [
			{name: "classOf", library: "test", symbol: IrTypeDescriptors.CLASS_OF, arguments: [Dyn], result: Dyn}
		];
		var made = IrTypeDescriptors.ofValues(natives, [], () -> IrProgramDeclarations.classDeclarations(typed),
			() -> [], [], () -> []);
		kept.keepOfValues(natives, [], typed, [], [], made);
		typed.classes.reverse();
		if (!kept.ofValuesHolds(natives, [], typed, [], []))
			throw "Reordering classes invalidated class lookup";
		var changed = Frontend.type("class First {} class Third {} function main():Int return 0;");
		if (kept.ofValuesHolds(natives, [], changed, [], []))
			throw "Replacing a class kept stale class lookup";

		var program = new Parser(new Lexer(new SourceFile("types.hx", source)).tokenize()).parseProgram(),
			declarations = compiler.types.DeclarationIndex.validated(program),
			facts = ProgramFacts.empty(),
			profile = TargetProfile.hashLink;
		var descriptors:Array<compiler.types.TypeDescriptorContents> = [];
		natives = [{
			name: "isInstance",
			library: "test",
			symbol: IrTypeDescriptors.IS_INSTANCE,
			arguments: [Dyn, Dyn, Bool],
			result: Bool
		}];
		var first = SymbolTable.intern("First"), second = SymbolTable.intern("Second");
		facts.genericClassIds.set(first, true);
		facts.genericClassIds.set(second, true);
		facts.genericOwnerAliases = ["A" => "First", "B" => "Second"];
		kept.keepIsInstance(natives, descriptors, declarations, profile, facts, null);
		facts.genericClassIds = new SymbolMap();
		facts.genericClassIds.set(second, true);
		facts.genericClassIds.set(first, true);
		facts.genericOwnerAliases = ["B" => "Second", "A" => "First"];
		if (!kept.isInstanceHolds(natives, descriptors, declarations, profile, facts))
			throw "Reordering generic facts invalidated instance tests";
		facts.genericOwnerAliases.set("A", "Second");
		if (kept.isInstanceHolds(natives, descriptors, declarations, profile, facts))
			throw "Changing an alias kept stale instance tests";
	}

	static function checkMemberlessClassDescriptors():Void {
		var source =
			'
class EmptyMarker {}
class StaticOnly {
	public static function tag():Int
		return 1;
}
function main():Int {
	var marker:Dynamic = runtime.ClassOf.createEmptyInstance(EmptyMarker);
	var found:Dynamic = runtime.ClassOf.classOf(marker), expected:Dynamic = EmptyMarker;
	return found == expected ? StaticOnly.tag() : 0;
}
';
		var typed = Frontend.type(source),
			classes = compiler.ir.pipeline.IrProgramAssembler.classDeclarations(typed);
		for (name in ["EmptyMarker", "StaticOnly"])
			if (!classes.exists(name))
				throw 'Expected "$name" in IrProgramAssembler.classDeclarations';
		var program = Frontend.compile(source),
			staticNames:Map<String, Bool> = [for (field in program.staticFields) field.name => true];
		for (name in ["EmptyMarker", "StaticOnly"])
			if (!staticNames.exists(IrTypeDescriptors.global(name)))
				throw 'Expected type descriptor static field for "$name"';
	}
}
