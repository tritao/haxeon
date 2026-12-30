import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import compiler.ir.inspect.IrInterpreter;
import compiler.ir.passes.arrays.IrArrayFactory;
import platform.HostFiles;
import platform.HostSystem;
import std.process.Environment;

/**
 * Boxed enums (such as recursive AST enums) flatten value-struct payloads inline into their constructor fields
 * (ADR 0035, step 3), including enums that escape to `Dynamic`, `Std.string`, `Type.enumParameters`, `Type.enumEq`,
 * and `Type.createEnum`, so constructing and matching them does not box the struct while runtime observers still see
 * the exact logical payload.
 */
class InlineEnumPayloadsMain {
	static final source =
		'
		struct Span implements Equatable {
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

			public function toString():String
				return file + ":" + start + ".." + end;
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
			EscEmpty;
			EscLeaf(value:Int, span:Span);
			EscPair(left:EscapingNode, right:EscapingNode);
			EscNested(outer:Outer, label:String);
		}

		enum Wrapper {
			Wrap(inner:EscapingNode);
		}

		function makeLeaf(value:Int, span:Span):AstNode
			return Leaf(value, span);

		function spanWidth(span:Span):Int
			return span.width() + span.file.byteLength();

		function eval(node:AstNode):Int
			return switch node {
				case Empty: 0;
				case Leaf(value, span): value + spanWidth(span);
				case Pair(span, left, right): span.start + span.end + eval(left) + eval(right);
				case Nested(outer, label): outer.tag + outer.span.width() + label.byteLength();
			};

		function buildAndEval():Int {
			var s1 = new Span("a.hx", 2, 10);
			var s2 = new Span("bc.hx", 5, 12);
			var s3 = new Span("d.hx", 1, 4);
			var tree = Pair(s3, makeLeaf(100, s1), Nested(new Outer(7, s2), "hi"));
			return eval(tree) + eval(Empty);
		}

		function makeAndEvalEscaping(v:Int):Int {
			var node = EscLeaf(v, new Span("e.hx", 1, 3));
			return switch node {
				case EscEmpty: 0;
				case EscLeaf(n, s): n + s.width();
				case EscPair(_, _): 0;
				case EscNested(o, _): o.tag;
			};
		}

		function checkEscaping():Int {
			var s1 = new Span("e.hx", 1, 3);
			var s2 = new Span("e.hx", 1, 3);
			var s3 = new Span("e.hx", 1, 4);
			var node = EscLeaf(9, s1);
			var dynNode:Dynamic = node;
			var same = EscLeaf(9, s2);
			var diff = EscLeaf(9, s3);

			// Type.enumEq (static and Dynamic)
			if (!runtime.EnumOf.enumEq(node, same))
				return -1;
			if (runtime.EnumOf.enumEq(node, diff))
				return -2;
			var dynSame:Dynamic = same;
			var dynDiff:Dynamic = diff;
			if (!runtime.EnumOf.enumEq(dynNode, dynSame))
				return -3;
			if (runtime.EnumOf.enumEq(dynNode, dynDiff))
				return -4;

			// Type.enumParameters (static and Dynamic)
			var params = runtime.EnumOf.enumParameters(node);
			if (params.length != 2)
				return -5;
			var pVal:Int = params[0];
			var pSpan:Span = params[1];
			if (pVal != 9 || pSpan.file != "e.hx" || pSpan.width() != 2)
				return -6;
			var dynParams = runtime.EnumOf.enumParameters(dynNode);
			if (dynParams.length != 2)
				return -7;
			var dpSpan:Span = dynParams[1];
			if (dpSpan.start != 1 || dpSpan.end != 3)
				return -8;

			// Type.createEnum
			var createArgs:Array<Dynamic> = [9, new Span("e.hx", 1, 3)];
			var created = runtime.EnumOf.createEnum(EscapingNode, "EscLeaf", createArgs);
			if (!runtime.EnumOf.enumEq(created, node))
				return -9;

			// Std.string on flattened enum, nested pair, array, wrapper enum, and nested struct
			var t1 = runtime.ValueText.of(node);
			var t2 = runtime.ValueText.of(dynNode);
			if (t1 != t2)
				return -10;
			if (t1.utf8Bytes().indexOf("EscLeaf(9,") != 0 || t1.utf8Bytes().indexOf("e.hx,1,3") >= 0)
				return -11;
			var pair = EscPair(node, EscLeaf(10, new Span("f.hx", 2, 5)));
			var tPair = runtime.ValueText.of(pair);
			if (tPair.utf8Bytes().indexOf("EscPair(EscLeaf(9,") != 0 || tPair.utf8Bytes().indexOf("e.hx,1,3") >= 0)
				return -12;
			var arr:Array<Dynamic> = [node];
			var tArr = runtime.ValueText.of(arr);
			if (tArr.utf8Bytes().indexOf("[EscLeaf(9,") != 0 || tArr.utf8Bytes().indexOf("e.hx,1,3") >= 0)
				return -13;
			var wrapped = Wrap(node);
			var tWrap = runtime.ValueText.of(wrapped);
			if (tWrap.utf8Bytes().indexOf("Wrap(EscLeaf(9,") != 0 || tWrap.utf8Bytes().indexOf("e.hx,1,3") >= 0)
				return -14;
			var nested = EscNested(new Outer(7, new Span("g.hx", 0, 4)), "ok");
			var tNested = runtime.ValueText.of(nested);
			if (tNested.utf8Bytes().indexOf("EscNested(") != 0 || tNested.utf8Bytes().indexOf(",ok)") < 0 || tNested.utf8Bytes().indexOf("7,g.hx,0,4") >= 0)
				return -15;

			return makeAndEvalEscaping(9);
		}

		function checkExactStrings():String {
			var node = EscLeaf(9, new Span("e.hx", 1, 3));
			var dynNode:Dynamic = node;
			var pair = EscPair(node, EscLeaf(10, new Span("f.hx", 2, 5)));
			var arr:Array<Dynamic> = [node];
			var wrapped = Wrap(node);
			var nested = EscNested(new Outer(7, new Span("g.hx", 0, 4)), "ok");
			if (runtime.ValueText.of(node) != "EscLeaf(9,e.hx:1..3)")
				return "bad node: " + runtime.ValueText.of(node);
			if (runtime.ValueText.of(dynNode) != "EscLeaf(9,e.hx:1..3)")
				return "bad dynNode: " + runtime.ValueText.of(dynNode);
			if (runtime.ValueText.of(pair) != "EscPair(EscLeaf(9,e.hx:1..3),EscLeaf(10,f.hx:2..5))")
				return "bad pair: " + runtime.ValueText.of(pair);
			if (runtime.ValueText.of(arr) != "[EscLeaf(9,e.hx:1..3)]")
				return "bad arr: " + runtime.ValueText.of(arr);
			if (runtime.ValueText.of(wrapped) != "Wrap(EscLeaf(9,e.hx:1..3))")
				return "bad wrapped: " + runtime.ValueText.of(wrapped);
			if (runtime.ValueText.of(EscEmpty) != "EscEmpty")
				return "bad empty: " + runtime.ValueText.of(EscEmpty);
			if (runtime.ValueText.of(nested) != "EscNested(@Outer,ok)")
				return "bad nested: " + runtime.ValueText.of(nested);
			return "OK";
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

	static final vmSource = source
		+ '\nfunction vmEntry():Void { var status = checkExactStrings(); if (status != "OK") throw status; }\n';

	static function main():Void {
		for (inlining in [false, true]) {
			var session = new Compiler("stdlib");
			session.configure("inline-enum-payloads", "inline-enum-payloads",
				compiler.backend.BackendTargets.defines("hl"));
			// Std.string and Type's enum reflection are the runtime observers checked here.
			session.options = new CompileOptions({inlining: inlining, checkReuse: true});
			session.livePatching = false;
			session.developmentMetadata = false;
			session.update("Main.hx", source);
			var program = session.compile("Main").ir;
			IrVerifier.verify(program);

			// Verify both AstNode and Dynamic-escaping EscapingNode cases were flattened inline.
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
			// EscapingNode.EscEmpty: 0 params
			if (escEnum.cases[0].params.length != 0)
				throw 'Expected EscapingNode.EscEmpty to have 0 params, got ${escEnum.cases[0].params.length}';
			// EscapingNode.EscLeaf(value:Int, span:Span) -> [I32, Bytes, I32, I32]
			if (escEnum.cases[1].params.length != 4)
				throw 'Expected EscapingNode.EscLeaf to flatten to 4 params, got ${escEnum.cases[1].params.length}';
			// EscapingNode.EscNested(outer:Outer, label:String) -> [I32, Bytes, I32, I32, Bytes]
			if (escEnum.cases[3].params.length != 5)
				throw 'Expected EscapingNode.EscNested to flatten to 5 params, got ${escEnum.cases[3].params.length}';

			// Verify buildAndEval, eval, and makeAndEvalEscaping allocate zero Span or Outer boxes after scalar
			// replacement (even with inlining off!).
			for (fn in program.functions)
				if (fn.name == "Main.buildAndEval" || fn.name == "Main.eval" || fn.name == "Main.makeAndEvalEscaping") {
					var body = fn.encodedBody();
					for (block in 0...body.blockCount()) {
						var row = body.firstRow(block);
						while (row >= 0) {
							switch body.opcode(row) {
								case IrOpcode.NewObject | IrOpcode.ValueInit:
									var outType = body.valueType(body.output(row));
									switch outType {
										case Obj(sym) if (sym.name() == "Span" || sym.name() == "Outer"):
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
			var got = new IrInterpreter(program).run("Main.main");
			if (got != 144)
				throw 'Expected 144 from IrInterpreter (inlining=$inlining), got $got';

			// Verify HashLink lowering + validation succeeds cleanly.
			HlValidator.validate(HlLower.lower(IrArrayFactory.physical(program)));

			// Verify exact Std.string output on the real HashLink VM.
			var vmSession = new Compiler("stdlib");
			vmSession.configure("inline-enum-payloads-vm", "inline-enum-payloads-vm",
				compiler.backend.BackendTargets.defines("hl"));
			vmSession.options = new CompileOptions({inlining: inlining, checkReuse: false});
			vmSession.livePatching = false;
			vmSession.developmentMetadata = false;
			vmSession.update("Main.hx",
				vmSource.replace("function main():Int {", "function oldMain():Int {")
				+ "\nfunction main():Void { vmEntry(); if (oldMain() != 144) throw 'bad oldMain'; }\n");
			var vmProgram = vmSession.compile("Main").ir;
			IrVerifier.verify(vmProgram);
			var hlCode = HlLower.lower(IrArrayFactory.physical(vmProgram));
			HlValidator.validate(hlCode);
			var tempDir = driver.TestPaths.tempRoot();
			if (!HostFiles.exists(tempDir))
				tempDir = "out";
			var hlPath = '$tempDir/haxeon-inline-enum-payloads-${inlining ? "inline" : "noinline"}.hl';
			HlWriter.writeFile(hlCode, hlPath);
			var sdk = Environment.variable("HAXEON_SDK");
			var suffix = HostSystem.systemName() == "Windows" ? ".exe" : "";
			var hlBin = (sdk != null && sdk != "" ? sdk : "out/sdk") + "/bin/hl" + suffix;
			try {
				var process = new TestProcess(hlBin, [hlPath]);
				var err = process.stderr.text();
				var code = process.exitCode();
				process.close();
				if (code != 0)
					throw 'HL VM execution failed (inlining=$inlining, exit=$code): $err';
			} catch (e:Dynamic) {
				if (HostFiles.exists(hlPath))
					HostFiles.deleteFile(hlPath);
				throw e;
			}
			if (HostFiles.exists(hlPath))
				HostFiles.deleteFile(hlPath);

			// Verify incremental warm edit with --check-reuse succeeds cleanly.
			session.update("Main.hx", source.replace("makeLeaf(100, s1)", "makeLeaf(200, s1)"));
			var warmed = session.compile("Main").ir;
			IrVerifier.verify(warmed);
			if (new IrInterpreter(warmed).run("Main.main") != 244)
				throw 'Warm edit produced wrong result (inlining=$inlining)';
		}
	}
}
