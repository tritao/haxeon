import compiler.CompileOptions;
import compiler.Compiler;
import compiler.hl.HlValidator;
import compiler.hl.lower.HlLower;
import compiler.ir.model.Ir;
import compiler.ir.model.IrOpcode;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;

/**
 * Boxed enums (such as recursive AST enums) flatten non-escaping value-struct payloads inline into their constructor
 * fields (ADR 0035, step 3), so constructing and matching them does not box the struct. Escaping enums keep their
 * nominal struct payload intact.
 */
class InlineEnumPayloadsMain {
	static final source =
		'
		struct Span {
			public final file:String;
			public final start:Int;
			public final end:Int;

			public function new(file:String, start:Int, end:Int) {
				this.file = file;
				this.start = start;
				this.end = end;
			}

			public function width():Int
				return end - start;
		}

		struct Outer {
			public final tag:Int;
			public final span:Span;

			public function new(tag:Int, span:Span) {
				this.tag = tag;
				this.span = span;
			}
		}

		enum AstNode {
			Empty;
			Leaf(value:Int, span:Span);
			Pair(span:Span, left:AstNode, right:AstNode);
			Nested(outer:Outer, label:String);
		}

		enum EscapingNode {
			EscLeaf(value:Int, span:Span);
			EscPair(left:EscapingNode, right:EscapingNode);
		}

		function makeLeaf(value:Int, span:Span):AstNode
			return Leaf(value, span);

		function spanWidth(span:Span):Int
			return span.width() + span.file.length;

		function eval(node:AstNode):Int
			return switch node {
				case Empty: 0;
				case Leaf(value, span): value + spanWidth(span);
				case Pair(span, left, right): span.start + span.end + eval(left) + eval(right);
				case Nested(outer, label): outer.tag + outer.span.width() + label.length;
			};

		function buildAndEval():Int {
			var s1 = new Span("a.hx", 2, 10);
			var s2 = new Span("bc.hx", 5, 12);
			var s3 = new Span("d.hx", 1, 4);
			var tree = Pair(s3, makeLeaf(100, s1), Nested(new Outer(7, s2), "hi"));
			return eval(tree) + eval(Empty);
		}

		function checkEscaping():Int {
			var node = EscLeaf(9, new Span("e.hx", 1, 3));
			var text = Std.string(node);
			return text.length > 0 ? switch node {
				case EscLeaf(v, s): v + s.width();
				case EscPair(_, _): 0;
			} : -1;
		}

		function checkNestedArrays():Int {
			var inner:Array<Span> = [new Span("x.hx", 1, 4)];
			var outer:Array<Array<Span>> = [];
			outer.push(inner);
			return outer[0][0].width();
		}

		function main():Int {
			var result = buildAndEval() + checkEscaping();
			return result < 0 ? checkNestedArrays() : result;
		}
	';

	static function main():Void {
		for (inlining in [false, true]) {
			var session = new Compiler("stdlib");
			session.configure("inline-enum-payloads", "inline-enum-payloads",
				compiler.backend.BackendTargets.defines("hl"));
			session.options = new CompileOptions({inlining: inlining, checkReuse: true});
			session.livePatching = false;
			session.developmentMetadata = false;
			session.update("Main.hx", source);
			var program = session.compile("Main").ir;
			IrVerifier.verify(program);

			// Verify AstNode cases were flattened inline, while EscapingNode stayed unflattened.
			var astEnum:Null<IrEnum> = null, escEnum:Null<IrEnum> = null;
			for (entry in program.enums) {
				if (entry.name == "AstNode")
					astEnum = entry;
				else if (entry.name == "EscapingNode")
					escEnum = entry;
			}
			if (astEnum == null)
				throw "Missing AstNode enum";
			if (escEnum == null)
				throw "Missing EscapingNode enum";
			// Empty: 0 params
			if (astEnum.cases[0].params.length != 0)
				throw "AstNode.Empty should have 0 params";
			// Leaf(value:Int, span:Span) -> [I32, Bytes, I32, I32]
			if (astEnum.cases[1].params.length != 4)
				throw 'Expected AstNode.Leaf to flatten to 4 params, got ${astEnum.cases[1].params.length}';
			// Pair(span:Span, left:AstNode, right:AstNode) -> [Bytes, I32, I32, Enum(AstNode), Enum(AstNode)]
			if (astEnum.cases[2].params.length != 5)
				throw 'Expected AstNode.Pair to flatten to 5 params, got ${astEnum.cases[2].params.length}';
			// Nested(outer:Outer, label:String) -> [I32, Bytes, I32, I32, Bytes]
			if (astEnum.cases[3].params.length != 5)
				throw 'Expected AstNode.Nested to flatten to 5 params, got ${astEnum.cases[3].params.length}';
			// EscapingNode.EscLeaf(value:Int, span:Span) stays 2 params because it escapes to Std.string.
			if (escEnum.cases[0].params.length != 2)
				throw 'Expected EscapingNode.EscLeaf to remain unflattened (2 params), got ${escEnum.cases[0].params.length}';

			// Verify buildAndEval and eval allocate zero Span or Outer boxes after scalar replacement (even with inlining off!).
			for (fn in program.functions)
				if (fn.name == "Main.buildAndEval" || fn.name == "Main.eval") {
					var body = fn.encodedBody();
					for (block in 0...body.blockCount()) {
						var row = body.firstRow(block);
						while (row >= 0) {
							switch body.opcode(row) {
								case IrOpcode.NewObject | IrOpcode.ValueInit:
									var outType = body.valueType(body.output(row));
									switch outType {
										case Obj("Span") | Obj("Outer"):
											throw '${fn.name} (inlining=$inlining) still allocates a box of $outType';
										default:
									}
								default:
							}
							row = body.nextRow(row);
						}
					}
				}

			// Verify IR interpreter result:
			// eval(Leaf(100, Span("a.hx", 2, 10))) = 100 + (8 + 4) = 112
			// eval(Nested(Outer(7, Span("bc.hx", 5, 12)), "hi")) = 7 + 7 + 2 = 16
			// eval(Pair(Span("d.hx", 1, 4), ...)) = 1 + 4 + 112 + 16 = 133
			// checkEscaping() = 9 + 2 = 11
			// total = 144
			var got = new IrInterpreter(program).run("main");
			if (got != 144)
				throw 'Expected 144 from IrInterpreter (inlining=$inlining), got $got';

			// Verify HashLink lowering + validation succeeds cleanly.
			HlValidator.validate(HlLower.lower(program));

			// Verify incremental warm edit with --check-reuse succeeds cleanly.
			session.update("Main.hx", StringTools.replace(source, "makeLeaf(100, s1)", "makeLeaf(200, s1)"));
			var warmed = session.compile("Main").ir;
			IrVerifier.verify(warmed);
			if (new IrInterpreter(warmed).run("main") != 244)
				throw 'Warm edit produced wrong result (inlining=$inlining)';
		}
	}
}
