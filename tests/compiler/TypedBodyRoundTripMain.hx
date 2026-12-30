import compiler.Frontend;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;

/**
 * Verifies lossless `TypedBody.encode -> decode` round-trip (including `SourceSpan` with `generatedView`,
 * `TypedLocal` identity, `TypedExpressionExtra`, `CompilerType`, `reaches()` parity with `ReachedBodies`,
 * and `release()`).
 */
class TypedBodyRoundTripMain {
	static final SOURCE =
		'
		enum Tree { Leaf(v:Int); Node(left:Tree, right:Tree); }
		class Counter {
			public var total:Int = 0;
			public function new(start:Int) { total = start; }
			public function add(x:Int):Int { total += x; return total; }
		}
		function exercise(xs:Array<Int>, m:Map<String, Int>, t:Tree):Int {
			var acc = 0;
			for (i in 0...xs.length) {
				if (xs[i] > 0) acc += xs[i];
				else continue;
			}
			for (k => v in m) acc += k.byteLength() + v;
			var f = (delta:Int) -> { acc += delta; return acc; };
			acc = f(3);
			try {
				var c = new Counter(acc);
				acc = c.add(switch t {
					case Leaf(v) if (v > 0): v;
					case Node(Leaf(a), Leaf(b)): a + b;
					default: 0;
				});
			} catch (e:String) {
				acc -= e.byteLength();
			}
			var i = 0;
			while (i < 2) { i++; }
			do { i--; } while (i > 0);
			var doubled = [for (x in xs) if (x != 0) x * 2];
			var obj = {a: acc, b: doubled.length};
			return obj.a + obj.b;
		}
		function main():Void {
			exercise([1, 2, 3], ["a" => 1], Node(Leaf(4), Leaf(5)));
		}
	';

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw new InternalError('TypedBodyRoundTripMain failed: $message');
	}

	static function main():Void {
		var builder = new TypedBodyBuilder();

		// 1. Direct synthetic round-trip checking exact SourceSpan (including generatedView), TypedLocal identity,
		//    and TypedExpressionExtra preservation.
		var file = new SourceFile("roundtrip.hx", "var x = 1;");
		var genView = file.generatedView("test-reason");
		var span = new SourceSpan(file, 0, 10);
		var genSpan = new SourceSpan(genView, 4, 5);
		var local = new TypedLocal("x", "x");
		var mapLocal = new TypedLocal("m", "m");
		var mapExpr = new TypedExpression(TLocal(mapLocal), TMap(TString, TInt), span);
		var extraExpr = new TypedExpression(TLocal(local), TInt, genSpan, true, mapExpr, TDynamic, "MyRef");
		// Different reads of the same local may carry different flow types and borrowing facts.
		var borrowed = new runtime.ObjectMap<TypedExpression, Bool>();
		borrowed.set(extraExpr, true);
		builder.begin(borrowed);
		var mark = builder.markStmts();
		builder.pushStmt(builder.emitExpressionStmtId(builder.encodeExpr(extraExpr), span));
		builder.pushStmt(builder.emitExpressionStmtId(builder.emitLocal(local, TDynamic, span), span));
		var readBody = builder.finishDirect(builder.commitStmts(mark), 2);
		var readStmts = readBody.decodeWithBorrowed(builder.lastBorrowedExprIds, borrowed);
		var first = switch readStmts[0] {
			case TExpression(e, _): e;
			default: throw new InternalError("expected first TExpression");
		};
		var second = switch readStmts[1] {
			case TExpression(e, _): e;
			default: throw new InternalError("expected second TExpression");
		};
		assert(first != second && first.type.match(TInt) && second.type.match(TDynamic), "distinct local reads");
		assert(first.span.file == genView && second.span.file == file, "local read spans");
		assert(first.stableFlowValue && !second.stableFlowValue && first.semanticReference == "MyRef"
			&& second.semanticReference == null, "local read metadata");
		assert(borrowed.exists(first) && !borrowed.exists(second), "borrowing belongs to a use");
		readBody.release();
		builder.begin();
		var shadow = new TypedLocal("x", "x");
		var nextBody = TypedBody.makeInitializer(builder, builder.emitLocal(shadow, TInt, span));
		var next = TypedBody.decodeInitializer(nextBody);
		switch next.expression {
			case TLocal(read): assert(read == shadow, "local slot reused across bodies");
			default: assert(false, "expected local read");
		}
		nextBody.release();

		// Stock Haxe can pool the -0.0 literal with +0.0 before the test runs.
		var negZero = new TypedExpression(TFloatLiteral(runtime.FloatBits.fromInt64(std.Int64.make(0x80000000, 0))),
			TFloat, span);
		var methodRef = new TypedExpression(TMethodRef(mapExpr, "Map.get", false), TDynamic, span);
		var stmts:Array<TypedStatement> = [
			TVar(local, extraExpr, span),
			TExpression(negZero, genSpan),
			TExpression(methodRef, span),
			TReturn(new TypedExpression(TLocal(local), TInt, span), span)
		];

		var encoded = TypedBody.encode(stmts, builder);
		var decoded = encoded.decode();
		assert(decoded.length == stmts.length, "statement count mismatch");
		switch decoded[0] {
			case TVar(decLocal, decInit, decSpan):
				assert(decLocal == local, "TypedLocal identity not preserved");
				assert(decSpan.file == file && decSpan.start == 0 && decSpan.end == 10, "span not preserved");
				assert(decInit.span.file == genView && decInit.span.generatedReason == "test-reason",
					"generatedView span not preserved");
				assert(decInit.stableFlowValue == true, "stableFlowValue not preserved");
				assert(decInit.semanticReference == "MyRef", "semanticReference not preserved");
				assert(decInit.storageType != null && decInit.storageType.match(TDynamic), "storageType not preserved");
				assert(decInit.mapKeySource != null, "mapKeySource not preserved");
			default:
				assert(false, "expected TVar");
		}
		switch decoded[1] {
			case TExpression(decExpr, decSpan):
				assert(decSpan.file == genView && decSpan.generatedReason == "test-reason",
					"stmt generatedView not preserved");
				switch decExpr.expression {
					case TFloatLiteral(v):
						assert(v == 0.0 && 1.0 / v < 0.0, "negative zero not preserved");
					default:
						assert(false, "expected TFloatLiteral");
				}
			default:
				assert(false, "expected TExpression");
		}
		switch decoded[2] {
			case TExpression(decExpr, _):
				switch decExpr.expression {
					case TMethodRef(_, fnName, dynImpl):
						assert(fnName == "Map.get" && dynImpl == false,
							"TMethodRef dynamicImplementation not preserved");
					default:
						assert(false, "expected TMethodRef");
				}
			default:
				assert(false, "expected TExpression for TMethodRef");
		}
		encoded.release();
		assert(encoded.exprCount == 0 && encoded.rootCount == 0, "release() did not reset TypedBody");

		// 2. Program-wide round-trip & reaches() parity across typed functions.
		var program = Frontend.type(SOURCE);
		var checkedCount = 0;
		for (fn in program.functions) {
			var body = fn.body;
			if (body == null || body.rootCount == 0)
				continue;
			checkedCount++;
			var bodyNotes:Map<String, Bool> = [], bodyCreates:Map<String, Bool> = [];
			body.reaches(n -> bodyNotes.set(n, true), c -> bodyCreates.set(c, true));

			var dec = body.decode();
			assert(dec.length == body.rootCount, 'decoded statement count mismatch in ${fn.name}');
			var reencoded = TypedBody.encode(dec, builder);
			var reNotes:Map<String, Bool> = [], reCreates:Map<String, Bool> = [];
			reencoded.reaches(n -> reNotes.set(n, true), c -> reCreates.set(c, true));

			for (n in reNotes.keys())
				assert(bodyNotes.exists(n), 'body.reaches missed note "$n" in ${fn.name}');
			for (n in bodyNotes.keys())
				assert(reNotes.exists(n), 'body.reaches had extra note "$n" in ${fn.name}');
			for (c in reCreates.keys())
				assert(bodyCreates.exists(c), 'body.reaches missed create "$c" in ${fn.name}');
			for (c in bodyCreates.keys())
				assert(reCreates.exists(c), 'body.reaches had extra create "$c" in ${fn.name}');

			var redecoded = reencoded.decode();
			assert(redecoded.length == dec.length, 're-encoded statement count mismatch in ${fn.name}');
			reencoded.release();
		}
		assert(checkedCount > 0, "expected at least one non-empty TypedFunction");
		builder.release();
		println("PASS: TypedBodyRoundTripMain (" + checkedCount + " functions verified)");
	}
}
