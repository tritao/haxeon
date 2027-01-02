import compiler.backend.hl.HlFunction;
import compiler.core.FileVersion;
import compiler.core.SegmentedOutput;
import compiler.core.Source.SourceFile;
import compiler.driver.CompilerThreadScratch;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBody.IrBodyTrial;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.IrThreadScratch;
import compiler.ir.IrVerifier;
import compiler.ir.IrVerifier.IrVerifyTable;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.passes.arrays.IrLoopBoundsVersioning;
import compiler.ir.passes.cleanup.IrPostInlineCleanup;
import compiler.ir.passes.cleanup.IrProvenTraps;
import compiler.ir.passes.cleanup.IrSccp;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.reuse.IrFactReader;
import compiler.semantic.ModuleCanonicalizer;
import compiler.syntax.Lexer;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.ScopePool;
import compiler.types.analysis.ScopeScratch;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.bytes.SegmentedBytes;
import std.io.IoError;
import std.io.Writer;

private class MemoryWriter implements Writer {
	final buffer = new BytesBuffer();

	public function new() {}

	function writeRange(data:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		buffer.addBytes(data, offset, length);
		return Ok();
	}

	public function toString():String
		return buffer.getBytes().toString();
}

/**
 * Unit tests for:
 * 1. `IrPostInlineCleanup`'s `acquireEditable` / `releaseUnpublished` invariants — ensuring a frozen sole-owner
 *    `IrBody` claimed in place without publishing a mutation is re-frozen and repacked to exact size (never left
 *    unfrozen or expanded in the live heap), and an unpublished thawed copy is recycled to release lender links.
 * 2. `IrThreadScratch.release()` — verifying registered per-thread IR scratch caches are released while active
 *    scoped thread-locals (`IrScratchArena` with live allocations, `IrVerifyTable.threadReader`) are preserved.
 */
class IrThreadScratchAndClaimMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function buildSampleFunction(name:String):IrFunction {
		var b = new IrBuilder();
		var arg = b.argument("x", I32);
		var sum = b.add(arg, b.constInt(1));
		b.returnValue(sum);
		var fn = b.finish(name, I32, Ordinary);
		fn.freezeBody();
		return fn;
	}

	static function makeCleanupPass(functions:Array<IrFunction>):IrPostInlineCleanup {
		var program = new IrProgram(functions[0].name);
		program.functions = functions;
		var objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var pass = new IrPostInlineCleanup(objects, new IrPassScratch(), null, false);
		pass.prepare(functions, [for (_ in functions) 0], new IrFunctionIndex(IrPostInlineCleanup.STAGE, functions));
		return pass;
	}

	static function testClaimedWithoutMutationRepacksAndRefreezes():Void {
		var fn = buildSampleFunction("claimed_unchanged");
		var body = fn.encodedBody();
		expect(body.frozen, "initial body must be frozen");
		expect(!body.hasRoom(), "initial frozen body must be packed to exact size");

		var pass = makeCleanupPass([fn]);
		var scratch = new IrPassScratch();

		// Claim in place without mutating at all.
		var acquired = pass.acquireEditable(body, scratch);
		expect(acquired == body, "sole-owner body should be claimed in place");
		expect(!body.frozen, "claimed body should be unfrozen while editable");

		IrPostInlineCleanup.releaseUnpublished(body, true, acquired);
		expect(body.frozen, "unpublished claimed body must be re-frozen");
		expect(!body.hasRoom(), "unpublished claimed body must remain packed to exact size");

		// Claim in place, grow the column block inside a trial, and roll back (edits unchanged).
		var acquired2 = pass.acquireEditable(body, scratch);
		expect(acquired2 == body, "re-frozen sole-owner body should still be claimable");
		expect(!body.frozen, "re-claimed body should be unfrozen");

		var trial = new IrBodyTrial();
		acquired2.beginTrial(trial);
		var lastRow = acquired2.lastRow(0);
		var pos = acquired2.position(lastRow);
		for (i in 0...16) {
			var tmp = acquired2.newValue("", acquired2.typeId(I32));
			acquired2.beginRow();
			var row = acquired2.endRow(IrOpcode.ConstInt, tmp, i, pos);
			acquired2.linkBefore(0, lastRow, row);
		}
		expect(acquired2.hasRoom(), "trial appends should have grown the edit slab");
		acquired2.rollback();
		expect(acquired2.edits == 0, "rollback should restore edit count");
		expect(acquired2.hasRoom(), "rollback leaves the grown edit slab until freeze/pack");

		IrPostInlineCleanup.releaseUnpublished(body, true, acquired2);
		expect(body.frozen, "rolled-back claimed body must be re-frozen on unpublished exit");
		expect(!body.hasRoom(), "rolled-back claimed body must be repacked to exact size");
		expect(!body.edited, "rolled-back claimed body must not be marked edited");
	}

	static function testUnpublishedThawedCopyIsRecycled():Void {
		var fn = buildSampleFunction("shared_original");
		var body = fn.encodedBody();
		expect(body.frozen, "shared original body must be frozen");
		expect(!body.hasLends(), "original body must start with no lends");

		// Two functions referencing the same body prevents claiming in place, forcing a thaw.
		var alias = IrFunction.ofBody(body, fn);
		var pass = makeCleanupPass([fn, alias]);
		var scratch = new IrPassScratch();

		var acquired = pass.acquireEditable(body, scratch);
		expect(acquired != body, "shared body must thaw a copy rather than claiming in place");
		expect(body.hasLends(), "thawed copy should share columns with original body");

		IrPostInlineCleanup.releaseUnpublished(body, true, acquired);
		expect(acquired.released, "unpublished thawed copy must be recycled");
		expect(!body.hasLends(), "recycling thawed copy must clear lender count on original");
		expect(body.frozen && !body.hasRoom(), "original body must remain frozen and packed");
	}

	static function testTransformUnchangedKeepsBodyFrozenAndPacked():Void {
		var b = new IrBuilder();
		var cond = b.argument("cond", Bool);
		var x = b.argument("x", I32);
		var left = b.createBlock();
		var right = b.createBlock();
		var join = b.createBlock();
		b.branch(cond, left, right);
		b.select(left);
		var a = b.add(x, b.constInt(1));
		b.jump(join);
		b.select(right);
		var c = b.add(x, b.constInt(2));
		b.jump(join);
		b.select(join);
		var merged = b.phi(I32, [{block: left.id, value: a}, {block: right.id, value: c}]);
		b.returnValue(merged);
		var fn = b.finish("branch_unchanged", I32, Ordinary);
		fn.freezeBody();

		var originalBody = fn.encodedBody();
		var pass = makeCleanupPass([fn]);
		var reader = new IrFactReader(pass, null, null);
		var out = pass.transform(fn, 0, reader);
		var outBody = out.encodedBody();
		expect(out == fn, "unchanged function should return itself");
		expect(outBody == originalBody, "unchanged function should keep original body");
		expect(outBody.frozen, "body after unchanged transform must remain frozen");
		expect(!outBody.hasRoom(), "body after unchanged transform must remain packed");
	}

	static function testIrThreadScratchRelease():Void {
		// Populate per-thread IR scratch caches.
		var passScratch1 = IrPassScratch.worker();
		var bodyBuilder1 = IrBodyBuilder.worker();
		var builderScratch1 = IrBuilderScratch.acquire();
		IrBuilderScratch.release(builderScratch1);
		var exact1 = IrExactValues.worker();
		var sccp1 = IrSccp.worker();
		var lbv1 = IrLoopBoundsVersioning.worker();
		var traps1 = IrProvenTraps.worker();
		var arena1 = IrScratchArena.worker();
		expect(!arena1.isDisposed(), "fresh scratch arena must be open");
		var slot1 = IrInlineValueLayout.slotName("field", ["nested"], false);
		expect(slot1.byteLength() > 0, "slotName must produce a non-empty slot identifier");

		// Exercise verifier thread-local scratch as well.
		var fn = buildSampleFunction("verify_target");
		var program = new IrProgram(fn.name);
		program.functions = [fn];
		IrVerifier.verify(program);

		// Preserve active scoped thread-local (`IrVerifyTable.threadReader`) across release.
		var pass = makeCleanupPass([fn]);
		var reader = new IrFactReader(pass, null, null);
		IrVerifyTable.threadReader.value = reader;

		IrThreadScratch.release();

		expect(IrVerifyTable.threadReader.value == reader,
			"IrThreadScratch.release() must not clear active IrVerifyTable.threadReader");
		IrVerifyTable.threadReader.value = null;

		expect(IrPassScratch.worker() != passScratch1, "IrPassScratch thread cache must be released");
		expect(IrBodyBuilder.worker() != bodyBuilder1, "IrBodyBuilder thread cache must be released");
		var builderScratch2 = IrBuilderScratch.acquire();
		IrBuilderScratch.release(builderScratch2);
		expect(builderScratch2 != builderScratch1, "IrBuilderScratch thread cache must be released");
		expect(IrExactValues.worker() != exact1, "IrExactValues thread cache must be released");
		expect(IrSccp.worker() != sccp1, "IrSccp thread cache must be released");
		expect(IrLoopBoundsVersioning.worker() != lbv1, "IrLoopBoundsVersioning thread cache must be released");
		expect(IrProvenTraps.worker() != traps1, "IrProvenTraps thread cache must be released");
		expect(arena1.isDisposed(), "idle IrScratchArena must be disposed by IrThreadScratch.release()");
		var arena2 = IrScratchArena.worker();
		expect(arena2 != arena1 && !arena2.isDisposed(), "new IrScratchArena must be allocated after release");
		expect(IrInlineValueLayout.slotName("field", ["nested"], false) == slot1,
			"slotName must remain deterministic after slotCache release");

		// Active IrScratchArena scope (`usedBytes() > 0`) must NOT be disposed mid-scope.
		var mark = arena2.save();
		_ = arena2.allocBytes(32);
		IrThreadScratch.release();
		expect(!arena2.isDisposed() && IrScratchArena.worker() == arena2,
			"active IrScratchArena with live allocations must not be disposed");
		IrScratchArena.release(arena2, mark);
		IrThreadScratch.release();
		expect(arena2.isDisposed(), "IrScratchArena must be disposed once its scope ends");
	}

	static function testCompilerThreadScratchReleaseAll():Void {
		// Populate IR scratch caches.
		var passScratch1 = IrPassScratch.worker();
		var bodyBuilder1 = IrBodyBuilder.worker();
		var arena1 = IrScratchArena.worker();

		// Populate non-IR frontend/core/backend scratch caches.
		var scopeScratch1 = ScopeScratch.worker();
		var scopePool1 = ScopePool.worker();
		var nameTable1 = Lexer.threadNames();
		var sampleSource = new SourceFile("<scratch-test>", "class A { static function f(x:Int) return x + 1 == 2; }");
		var tokensBefore = new Lexer(sampleSource).tokenize();
		expect(tokensBefore.length > 0, "Lexer must produce tokens before release");
		_ = FileVersion.versionOfText("tests/compiler/IrThreadScratchAndClaimMain.hx", "");
		var segments = new SegmentedBytes();
		segments.addBytes(Bytes.ofString("abc"));
		segments.addBytes(Bytes.ofString("def"));
		var sink = new MemoryWriter();
		SegmentedOutput.writeStream(segments, sink);
		expect(sink.toString() == "abcdef", "SegmentedOutput must write all segments before release");

		// Activate scoped TLS bindings that MUST survive `CompilerThreadScratch.releaseAll()`.
		var fn = buildSampleFunction("verify_compiler_scratch");
		var pass = makeCleanupPass([fn]);
		var reader = new IrFactReader(pass, null, null);
		IrVerifyTable.threadReader.value = reader;
		SourceFile.trackTransients();
		var transientFile = new SourceFile("<transient-scratch-test>", "class Transient {}");
		_ = transientFile.spanFileId();
		var arenaMark = arena1.save();
		_ = arena1.allocBytes(16);

		CompilerThreadScratch.releaseAll();

		// Scoped TLS bindings must be untouched.
		expect(IrVerifyTable.threadReader.value == reader,
			"CompilerThreadScratch.releaseAll() must not clear active IrVerifyTable.threadReader");
		IrVerifyTable.threadReader.value = null;
		SourceFile.discardTransients();
		expect(transientFile.text == "",
			"CompilerThreadScratch.releaseAll() must preserve active SourceFile.trackTransients() scope");
		expect(!arena1.isDisposed() && IrScratchArena.worker() == arena1,
			"CompilerThreadScratch.releaseAll() must not dispose an active IrScratchArena");
		IrScratchArena.release(arena1, arenaMark);
		CompilerThreadScratch.releaseAll();
		expect(arena1.isDisposed(), "idle IrScratchArena must be disposed by CompilerThreadScratch.releaseAll()");

		// Both IR and non-IR scratch caches must have been released and lazily recreated.
		expect(IrPassScratch.worker() != passScratch1,
			"CompilerThreadScratch.releaseAll() must release IrPassScratch");
		expect(IrBodyBuilder.worker() != bodyBuilder1,
			"CompilerThreadScratch.releaseAll() must release IrBodyBuilder");
		expect(ScopeScratch.worker() != scopeScratch1,
			"CompilerThreadScratch.releaseAll() must release ScopeScratch");
		expect(ScopePool.worker() != scopePool1,
			"CompilerThreadScratch.releaseAll() must release ScopePool");
		expect(Lexer.threadNames() != nameTable1,
			"CompilerThreadScratch.releaseAll() must release Lexer.nameTables");

		// Repeated calls (including idle ModuleCanonicalizer, PurityInference, HlFunction) are safe and idempotent.
		ModuleCanonicalizer.releaseThreadScratch();
		PurityInference.releaseThreadScratch();
		HlFunction.releaseThreadScratch();
		CompilerThreadScratch.releaseAll();

		// Lexing and segmented output continue working deterministically after release.
		var tokensAfter = new Lexer(sampleSource).tokenize();
		expect(tokensAfter.length == tokensBefore.length,
			"Lexer must produce identical token counts after CompilerThreadScratch.releaseAll()");
		var sink2 = new MemoryWriter();
		SegmentedOutput.writeStream(segments, sink2);
		expect(sink2.toString() == "abcdef",
			"SegmentedOutput must continue writing cleanly after CompilerThreadScratch.releaseAll()");
	}

	static function main():Void {
		testClaimedWithoutMutationRepacksAndRefreezes();
		testUnpublishedThawedCopyIsRecycled();
		testTransformUnchangedKeepsBodyFrozenAndPacked();
		testIrThreadScratchRelease();
		testCompilerThreadScratchReleaseAll();
		println("PASS: IrPostInlineCleanup claim/thaw invariants and CompilerThreadScratch.releaseAll()");
	}
}
