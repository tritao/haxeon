package compiler.driver;

import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.compilation.CodegenBackendSession.AssembledBackend;
import compiler.core.DiskFiles;
import compiler.driver.CompilerSession;
import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;
import std.time.Clock;

/**
 * A compiler worker's memory after a build, for finding what a warm session keeps (see docs/reports/2026-11-compiler-memory.md): with HAXEON_COMPILER_MEMORY_LOG=<file> every build
 * ends with a full collection and one line saying how much heap the collector held before it, how much stayed alive, and the process's
 * resident size. HAXEON_COMPILER_HEAP_DUMP=<file> also writes the live heap (HashLink's memory dump, as large as the heap) after the builds
 * numbered by HAXEON_COMPILER_HEAP_DUMP_ON (comma-separated, counted from 1 in the worker; every build without it), to <file>.<number>.
 * A live session builds one output again and again, so builds are told apart by their number, not by their output's name.
 */
class CompilerMemoryLog {
	/** The builds this worker has recorded. */
	@:processWide("numbers the worker's builds for the opt-in heap dumps, so it counts across compiles on purpose")
	static var builds = 0;

	public static function record(label:String, ?session:CompilerSession):Void {
		#if hl
		var path = Environment.variable("HAXEON_COMPILER_MEMORY_LOG");
		if (path == null)
			return;
		var build = ++builds;
		var heapBefore = Collector.heapBytes().toFloat(),
			residentBefore = residentGb(),
			startedAt = Clock.unixTime();
		Collector.collectFully();
		var collectedMs = (Clock.unixTime() - startedAt) * 1000.0;
		var line =
			'$label heap-before=${gb(heapBefore)} live-after-major=${gb(Collector.heapBytes().toFloat())} resident-before=$residentBefore resident-after=${residentGb()} '
			+ 'allocated-total=${gb(Collector.allocatedBytes().toFloat())} major-ms=${Math.trunc(collectedMs)}';
		if (session != null)
			line += ' modules=' + moduleIdentities(session);
		line += ' build=$build\n';
		DiskFiles.appendText(path, line);
		var dump = Environment.variable("HAXEON_COMPILER_HEAP_DUMP"),
			on = Environment.variable("HAXEON_COMPILER_HEAP_DUMP_ON");
		if (dump != null && (on == null || on.split(",").contains('$build')))
			Collector.writeHeapDump(dump + "." + build);
		#end
	}

	/** Whether the places that keep a module refer to one module's bytes: the cached result and the reuse snapshot. */
	static function moduleIdentities(session:CompilerSession):String {
		#if hl
		var compiler = session.activeCompiler();
		if (compiler == null)
			return "no-compiler";
		var cached = compiler.cachedCompileResult,
			pipeline = compiler.sessionScope.pipelineSnapshot;
		var backend = pipeline == null ? null : AssembledBackend.unwrap(pipeline.backend);
		var result = cached == null ? null : BackendArtifacts.hashLink(cached.artifact).sections,
			snapshot = backend == null ? null : BackendArtifacts.hashLink(backend.artifact).sections;
		return 'result==snapshot:${result == snapshot} result:${result != null} snapshot:${snapshot != null}';
		#else
		return "";
		#end
	}

	static function gb(bytes:Float):String
		return '${Math.round(bytes / 1073741.824) / 1000.0}';

	static function residentGb():String {
		try {
			var text = DiskFiles.readStream("/proc/self/statm"),
				fields = text.trim().split(" ");
			return '${Math.round(NumberText.parseFloat(fields[1]) * 4096.0 / 1073741.824) / 1000.0}';
		} catch (_:Exception)
			return "?";
	}
}
