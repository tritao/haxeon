import compiler.core.Source.SourceFile;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.analysis.BindingStoragePlan;
import compiler.types.analysis.BodyResolution;
import compiler.types.analysis.StorageRequirements;

class CaptureAnalysisMain {
	static function main():Void {
		var lexicalShadowed =
			analyzeLexically('function main():Int { var value = 1; var local = () -> { var value = 2; value = value + 1; return value; }; return local(); }');
		expect(count(lexicalShadowed.mutableCaptures) == 0,
			"lambda-local writes must not request storage in the enclosing body");

		var lexicalMutable =
			analyzeLexically('function main():Int { var value = 0; var increment = () -> { value = value + 1; return value; }; return increment(); }');
		expect(count(lexicalMutable.mutableCaptures) == 1,
			"the resolver must identify exactly one mutable captured declaration");
		expect(firstKey(lexicalMutable.mutableCaptures).indexOf("value@") == 0,
			"storage identities must include the declaration site");

		var receiver =
			analyzeLexically('function main():Int { var box = new Box(1); box = new Box(2); var read = () -> box.answer(); return read(); }');
		expect(count(receiver.mutableCaptures) == 1,
			"method-only captured receivers must use cells from their declaration");
		var callee =
			analyzeLexically('function main():Int { var f = () -> 1; f = () -> 2; var read = () -> f(); return read(); }');
		expect(count(callee.mutableCaptures) == 1,
			"call-only captured functions must use cells from their declaration");
		var immutable =
			analyzeLexically('function main():Int { var box = new Box(1); var read = () -> box.answer(); return read(); }');
		expect(count(immutable.mutableCaptures) == 0, "immutable receiver captures should remain direct values");
		var referenceProgram = compiler.Frontend
			.compile('class Box { public var n:Int; public function new() n = 1; public function bump():Void n++; } function main():Int { var box = new Box(); var update = () -> box.bump(); update(); return box.n; }');
		for (object in referenceProgram.objects)
			expect(!isMainCell(object.name),
				"mutating a referenced class must not add a capture cell");

		var factoryReference = compiler.Frontend
			.compile('class Box { public var n:Int=1; public function new() {} public function bump():Void n++; } function fresh():Box return new Box(); function main():Int { var box=fresh(); var update=()->box.bump(); update(); return box.n; }');
		for (object in factoryReference.objects)
			expect(!isMainCell(object.name),
				"inferred reference receivers must not add capture cells");

		for (source in [
			'function fresh():Array<Int> return [1]; function main():Int { var values=fresh(); var update=()->values.push(2); update(); return values.length; }',
			'function fresh():Map<String,Int> return new Map<String,Int>(); function main():Int { var values=fresh(); var update=()->values.set("x",1); update(); return 1; }',
			'function fresh():{n:Int} return {n:1}; function main():Int { var box=fresh(); var update=()->{box.n=2;}; update(); return box.n; }',
			'interface CounterView { public function bump():Void; } class Box implements CounterView { public var n:Int=1; public function new() {} public function bump():Void n++; } function fresh():CounterView return new Box(); function main():Int { var box=fresh(); var update=()->box.bump(); update(); return 1; }',
			'function fresh():String return "x"; function main():Int { var text=fresh(); var read=()->text.split(","); return read().length; }'
		]) {
			var inferredReference = compiler.Frontend.compile(source);
			for (object in inferredReference.objects)
				expect(!isMainCell(object.name),
					"inferred reference containers must not add capture cells");
		}

		var factoryValue = compiler.Frontend
			.compile('struct Counter { public var n:Int=1; public function new() {} public function bump():Void n++; } function fresh():Counter return new Counter(); function main():Int { var box=fresh(); var update=()->box.bump(); update(); return box.n; }');
		var hasValueCell = false;
		for (object in factoryValue.objects) if (isMainCell(object.name)) hasValueCell = true;
		expect(hasValueCell, "inferred value receivers must keep shared capture storage");
		var reassignedReference = compiler.Frontend
			.compile('class Box { public var n:Int=1; public function new() {} } function fresh():Box return new Box(); function main():Int { var box=fresh(); var update=()->{box=fresh();}; update(); return box.n; }');
		var hasReferenceCell = false;
		for (object in reassignedReference.objects) if (isMainCell(object.name))
			hasReferenceCell = true;
		expect(hasReferenceCell, "whole reference assignments must keep shared capture storage");

		var exception =
			analyzeLexically('function main():Int { var value = 0; try { value = 42; throw "stop"; } catch (error:Dynamic) { return value; } }');
		expect(count(exception.exceptionCells) == 1 && firstKey(exception.exceptionCells).indexOf("value@") == 0,
			"local crossing a throwing edge should require stable storage");

		var loopShadowing =
			analyzeLexically('function main():Int { try { for (name => state in [1 => 2]) { state = state + 1; trace(name); } } catch (error:Dynamic) { for (name => state in [3 => 4]) trace(name + state); } return 0; }');
		expect(count(loopShadowing.exceptionCells) == 0,
			"separate loop keys and values must not alias across an exception edge");

		var plan = new BindingStoragePlan();
		plan.request("value@1", "$cell:test:value", ExceptionEdge);
		plan.request("value@1", "$cell:test:value", MutableCapture);
		plan.request("value@2", "$cell:test:value", ExceptionEdge);
		var outerLocal = new TypedLocal("$l0:value", "value"), innerLocal = new TypedLocal("$l1:value", "value");
		var outer = plan.bind("value@1", outerLocal, CompilerType.TInt),
			inner = plan.bind("value@2", innerLocal, CompilerType.TInt);
		expect(outer != inner, "shadowed bindings must receive distinct cells");
		expect(plan.kinds.get(outerLocal) == MutableCapture,
			"mutable capture storage must take precedence over exception storage");

		Sys.println("PASS: capture and exception-edge storage analysis");
	}

	static function analyzeLexically(source:String):StorageRequirements {
		var program = new Parser(new Lexer(new SourceFile("capture-analysis.hx", source)).tokenize()).parseProgram();
		var fn = program.functions[0];
		return StorageRequirements.ofBody(BodyResolution.of(fn.arguments, fn.body.statements), fn.arguments, null,
			null);
	}

	static function count(values:Map<String, Bool>):Int {
		var result = 0;
		for (_ in values)
			result++;
		return result;
	}

	static function firstKey(values:Map<String, Bool>):String {
		for (key in values.keys())
			return key;
		return "";
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	/** Whether `name` is a capture cell of the test program's `main`: std every program reaches has cells of its own. */
	static function isMainCell(name:String):Bool
		return StringTools.startsWith(name, "$cell:" + compiler.Frontend.functionName("main") + ":");

}
