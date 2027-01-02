import compiler.core.Paths;
import lint.LintCommand;
import lint.ThreadLocalScratchAudit;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;

/**
 * The compiler keeps no state in statics that one compile could leave for the next, or two compiles could share: a compile server runs
 * one compile after another in one process. Every static in `src/compiler` that can change is either moved into the compile's own
 * objects or says why it may be shared with `@:processWide("reason")` or `@:threadScoped("reason")`: the lint rule
 * `shared-mutable-static` (SharedMutableStatics), which says what can change, holds `src/compiler` to that.
 *
 * In addition, every `ThreadLocal` / `Tls` in `src/compiler` is audited programmatically by `ThreadLocalScratchAudit`
 * to ensure it is either provably cleared by `CompilerThreadScratch.releaseAll()` (directly or via `IrThreadScratch.release()`),
 * annotated `@:threadScoped("reason")` for an active scope-bracketed TLS binding, or explicitly listed in
 * `CompilerThreadScratch.BOUNDED_IMMUTABLE_TABLES` with `@:processWide("reason")`.
 */
class CompilerStaticsMain {
	static function writeFile(root:String, relative:String, content:String):String {
		var path = Paths.join([root, relative]);
		var parent = Paths.directory(path);
		if (!parent.isEmpty())
			HostFiles.createDirectory(parent);
		HostFiles.writeText(path, content);
		return path;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw new Exception(message);
	}

	static function testThreadLocalScratchAudit():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"thread-local-scratch-audit-" + SystemRandom.next(0x7fffffff)
		]);
		HostFiles.createDirectory(base);
		try {
			// 1. Clean synthetic compiler tree passes with exact counts.
			var cleanRoot = Paths.join([base, "clean"]);
			writeFile(cleanRoot, "driver/CompilerThreadScratch.hx", [
				'package compiler.driver;',
				'import compiler.compilation.FrontendThreadScratch;',
				'import compiler.ir.IrThreadScratch;',
				'class CompilerThreadScratch {',
				'\tpublic static final BOUNDED_IMMUTABLE_TABLES:std.collections.ReadonlyArray<String> = [',
				'\t\t"compiler.syntax.Ops.table"',
				'\t];',
				'\tpublic static function releaseAll():Void {',
				'\t\tFrontendThreadScratch.release();',
				'\t\tIrThreadScratch.release();',
				'\t}',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "compilation/FrontendThreadScratch.hx", [
				'package compiler.compilation;',
				'import compiler.core.Buf;',
				'class FrontendThreadScratch {',
				'\tpublic static function release():Void {',
				'\t\tBuf.releaseThreadScratch();',
				'\t}',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "ir/IrThreadScratch.hx", [
				'package compiler.ir;',
				'class IrThreadScratch {',
				'\tpublic static function release():Void {',
				'\t\tIrPass.releaseThreadScratch();',
				'\t}',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "core/Buf.hx", [
				'package compiler.core;',
				'class Buf {',
				'\t@:processWide("per-thread buffer")',
				'\tstatic final scratch = new std.thread.ThreadLocal<Null<Array<Int>>>();',
				'\tpublic static function releaseThreadScratch():Void scratch.value = null;',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "ir/IrPass.hx", [
				'package compiler.ir;',
				'class IrPass {',
				'\t@:processWide("per-thread IR pass scratch")',
				'\tstatic final worker = new std.thread.ThreadLocal<Null<IrPass>>();',
				'\t@:threadScoped("active scope watch, cleared in finally")',
				'\tstatic final activeWatch = new std.thread.ThreadLocal<Null<Int>>();',
				'\tpublic static function releaseThreadScratch():Void { worker.value = null; }',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "syntax/Ops.hx", [
				'package compiler.syntax;',
				'class Ops {',
				'\t@:processWide("tiny bounded operator table")',
				'\tstatic final table = new std.thread.ThreadLocal<Null<Map<Int, String>>>();',
				'}'
			].join("\n") + "\n");

			var clean = ThreadLocalScratchAudit.audit(cleanRoot);
			expect(clean.errors.length == 0,
				'Clean synthetic tree should pass audit, got: ${clean.errors.join("; ")}');
			expect(clean.totalDeclarations == 4 && clean.registeredScratchCount == 2 && clean.threadScopedCount == 1
				&& clean.boundedImmutableCount == 1,
				'Unexpected clean audit counts: $clean');

			// 2. Adding an unregistered bare ThreadLocal (no annotation) must FAIL.
			var unannotatedPath = writeFile(cleanRoot, "core/LeakyBare.hx", [
				'package compiler.core;',
				'class LeakyBare {',
				'\tstatic final leaked = new std.thread.ThreadLocal<Null<Array<Int>>>();',
				'}'
			].join("\n") + "\n");
			var bareErrors = ThreadLocalScratchAudit.check(cleanRoot);
			expect(bareErrors.length == 1 && bareErrors[0].contains("Unregistered ThreadLocal")
				&& bareErrors[0].contains("LeakyBare.leaked"),
				'Expected unregistered ThreadLocal error for bare decl, got: $bareErrors');
			// Also verify token-level shared-mutable-static catches bare ThreadLocal.
			expect(LintCommand.run(["--only", "shared-mutable-static", unannotatedPath]) == 1,
				"shared-mutable-static must reject unannotated std.thread.ThreadLocal");

			// 3. Adding an unregistered @:processWide ThreadLocal (even using shorthand without `new`) must STILL FAIL.
			writeFile(cleanRoot, "core/LeakyBare.hx", [
				'package compiler.core;',
				'import std.thread.ThreadLocal;',
				'class LeakyBare {',
				'\t@:processWide("per-thread scratch forgotten in registry")',
				'\tstatic final leaked = ThreadLocal<Null<Array<Int>>>();',
				'}'
			].join("\n") + "\n");
			var processWideErrors = ThreadLocalScratchAudit.check(cleanRoot);
			expect(processWideErrors.length == 1 && processWideErrors[0].contains("Unregistered ThreadLocal")
				&& processWideErrors[0].contains("LeakyBare.leaked"),
				'Expected unregistered ThreadLocal error for @:processWide decl, got: $processWideErrors');

			// 4. Removing LeakyBare restores clean state; clearing a @:threadScoped field must FAIL.
			FileTree.removeAll(unannotatedPath).unwrap();
			writeFile(cleanRoot, "ir/IrPass.hx", [
				'package compiler.ir;',
				'class IrPass {',
				'\t@:processWide("per-thread IR pass scratch")',
				'\tstatic final worker = new std.thread.ThreadLocal<Null<IrPass>>();',
				'\t@:threadScoped("active scope watch, cleared in finally")',
				'\tstatic final activeWatch = new std.thread.ThreadLocal<Null<Int>>();',
				'\tpublic static function releaseThreadScratch():Void { worker.value = null; activeWatch.value = null; }',
				'}'
			].join("\n") + "\n");
			var scopedClearedErrors = ThreadLocalScratchAudit.check(cleanRoot);
			expect(scopedClearedErrors.length == 1 && scopedClearedErrors[0].contains("@:threadScoped")
				&& scopedClearedErrors[0].contains("activeWatch"),
				'Expected error when @:threadScoped field is cleared by releaseAll, got: $scopedClearedErrors');

			// 5. Stale entry in BOUNDED_IMMUTABLE_TABLES and missing IrThreadScratch.release() must FAIL.
			writeFile(cleanRoot, "ir/IrPass.hx", [
				'package compiler.ir;',
				'class IrPass {',
				'\t@:processWide("per-thread IR pass scratch")',
				'\tstatic final worker = new std.thread.ThreadLocal<Null<IrPass>>();',
				'\tpublic static function releaseThreadScratch():Void { worker.value = null; }',
				'}'
			].join("\n") + "\n");
			writeFile(cleanRoot, "driver/CompilerThreadScratch.hx", [
				'package compiler.driver;',
				'import compiler.compilation.FrontendThreadScratch;',
				'class CompilerThreadScratch {',
				'\tpublic static final BOUNDED_IMMUTABLE_TABLES:std.collections.ReadonlyArray<String> = [',
				'\t\t"compiler.syntax.Ops.table",',
				'\t\t"compiler.syntax.Ops.nonExistent"',
				'\t];',
				'\tpublic static function releaseAll():Void {',
				'\t\tFrontendThreadScratch.release();',
				'\t}',
				'}'
			].join("\n") + "\n");
			var staleErrors = ThreadLocalScratchAudit.check(cleanRoot);
			var joined = staleErrors.join("\n");
			expect(joined.contains("IrThreadScratch.release()") && joined.contains("Stale entry")
				&& joined.contains("nonExistent") && joined.contains("IrPass.worker"),
				'Expected missing IrThreadScratch delegation, stale entry, and unregistered IrPass.worker, got: $staleErrors');
		} catch (error:Exception) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
	}

	static function main():Void {
		if (LintCommand.run(["--only", "shared-mutable-static", "src/compiler"]) != 0)
			throw "compiler statics can keep state across compiles without saying why";
		var audit = ThreadLocalScratchAudit.audit("src/compiler");
		if (audit.errors.length > 0)
			throw "compiler ThreadLocal scratch registry violations:\n  " + audit.errors.join("\n  ");
		testThreadLocalScratchAudit();
		println('PASS: every compiler static that can change says why, and all ${audit.totalDeclarations} '
			+ 'compiler ThreadLocal declarations are audited (${audit.registeredScratchCount} registered scratch, '
			+ '${audit.threadScopedCount} @:threadScoped, ${audit.boundedImmutableCount} bounded immutable)');
	}
}
