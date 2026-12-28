package compiler.compilation;

import compiler.Compiler;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.modules.ModuleReachability;

/**
 * The audit of `@:noGc` functions (`compiler.ir.analysis.IrNoGcAudit`) for a compiler that only analyses: `haxeon check` and an
 * editor report the `E1038` errors a build finds in the optimized code (docs/design/NO_GC_ISLANDS.md, section 5).
 *
 * What the optimizer keeps in a box is a fact of the whole program: which enums are unboxed, what is inlined and which calls are
 * direct follow from all of its code. So the audit is the build's own, of the program from its entry, in a compiler beside the one
 * that analyses. That one keeps nothing of it: an analysis makes no IR, and an editor's cannot. The second compiler is made for the
 * first program that declares an island outside the standard library (`declared`), stays warm as its session does, and takes only the
 * sources that changed.
 */
@:access(compiler.Compiler)
class NoGcCheck {
	/** The module that stands for the entry of a program that has none, its islands compiled as if called from outside. */
	static inline final ENTRY = "haxeon_no_gc_entry";

	static inline final MARK = "@:noGc";

	final host:Compiler;

	/** The host's sources the auditing compiler was given, by module. */
	final given:Map<String, SourceFile> = [];

	/** The sources searched for the mark, by module, and whether each has it. */
	final searched:Map<String, {source:SourceFile, marked:Bool}> = [];

	var auditor:Null<Compiler> = null;

	/** The configuration `auditor` was made with. */
	var configuration = "";

	/** The last audit's inputs and errors, for an analysis of the same program. */
	var audited:Null<{revision:Int, program:String, errors:Array<Diagnostic>}> = null;

	/** How many programs were compiled for their audit: none while no program declared an island. */
	public var audits(default, null) = 0;

	public function new(host:Compiler)
		this.host = host;

	/**
	 * The audit's errors in the program of `entry` and `roots`, which `host` analysed without errors as `moduleNames`; none when it
	 * declares no island or its build has no audit (a live one, or one that does not inline).
	 */
	public function errors(entry:String, roots:Array<String>, moduleNames:Array<String>,
			?token:CancellationToken):Array<Diagnostic> {
		if (!host.options.inlining || host.livePatching || !declared(moduleNames)) {
			// Another of an editor's programs may have islands still.
			if (auditor != null && !Lambda.exists(searched, found -> found.marked))
				release();
			return [];
		}
		var active = prepared(),
			standalone = entry == ModuleReachability.NO_ENTRY || !hasMain(entry),
			main = standalone ? ENTRY : entry,
			rooted = host.rootModules.copy();
		if (standalone) {
			var described = entry == ModuleReachability.NO_ENTRY ? roots : [entry].concat(roots);
			for (name in described)
				if (rooted.indexOf(name) < 0)
					rooted.push(name);
			active.update(ENTRY + ".hx", "function main():Void {}");
		}
		active.rootModules.truncate(0);
		for (name in rooted)
			active.rootModules.push(name);
		active.setExportedFunctions(standalone && !host.isWasmTarget() ? islands(moduleNames)
			: host.exportedFunctions);
		var program = main + "\n" + rooted.join(",") + "\n" + active.exportedFunctions.join(","),
			revision = active.state.queries.inputRevision,
			last = audited;
		if (last != null && last.revision == revision && last.program == program)
			return last.errors;
		var found:Array<Diagnostic> = [];
		audits++;
		try {
			active.compile(main, token, false);
			// Its module is nobody's.
			active.dropCachedResult();
		} catch (cancelled:CancellationError) {
			throw cancelled;
		} catch (error:CompileError) {
			// What else keeps this program from building is the build's to say.
			found = [for (diagnostic in error.diagnostics) if (diagnostic.code == DiagnosticCode.NO_GC_ALLOCATION)
				diagnostic];
		} catch (error:haxe.Exception) {
			if (host.options.checkReuse)
				throw error;
			release();
			return [];
		}
		audited = {revision: active.state.queries.inputRevision, program: program, errors: found};
		return found;
	}

	/** Lets go of the auditing compiler: the next audit makes one again. */
	public function release():Void {
		auditor = null;
		audited = null;
		given.clear();
	}

	/** Whether a module of `moduleNames` outside the standard library declares a `@:noGc` function: the standard library's islands are its tests'. */
	public function declared(moduleNames:Array<String>):Bool {
		var found = false;
		for (name in moduleNames) {
			var state = host.modules.get(name);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			var known = searched.get(name);
			if (known == null || known.source != state.source) {
				var marked = false;
				if (state.source.text.indexOf(MARK) >= 0) {
					for (unitName in state.units.typedNames()) {
						var typed = state.units.typed(unitName);
						if (typed != null && typed.isNoGc == true) {
							marked = true;
							break;
						}
					}
				}
				known = {source: state.source, marked: marked};
				searched.set(name, known);
			}
			if (known.marked)
				found = true;
		}
		return found;
	}

	/** The auditing compiler with the host's configuration and sources. */
	function prepared():Compiler {
		var identity = host.configurationIdentity + "\n" + host.sourceLoader.rootsIdentity(),
			active = auditor;
		if (active == null || configuration != identity) {
			release();
			active = new Compiler(host.standardLibrary);
			active.sourceLoader = host.sourceLoader.copy();
			// Before the interfaces, which are laid out for the configured target.
			active.configure(host.configurationIdentity, host.configurationScopeIdentity,
				[for (name => value in host.defines) name + "=" + value]);
			var sources = host.ffi.configuration();
			for (source in sources.projectionSources())
				active.addFfiProjection(source.path, source.text);
			for (source in sources.interfaceSources())
				active.addFfiInterface(source.path, source.text);
			configuration = identity;
			auditor = active;
		}
		if (active.options != host.options)
			active.options = host.options;
		active.developmentMetadata = host.developmentMetadata;
		active.backendOptions = host.backendOptions;
		for (name => state in host.modules)
			if (given.get(name) != state.source && !ModuleReachability.isPlaceholder(state)) {
				active.update(state.source.path, state.loadedText, name, state.source.physicalPath, state.packageCode);
				given.set(name, state.source);
			}
		var gone = [for (name in given.keys()) if (!host.modules.exists(name)) name];
		for (name in gone) {
			active.removeModule(name);
			given.remove(name);
		}
		return active;
	}

	/** Whether module `entry` has an entry point a build starts at. */
	function hasMain(entry:String):Bool {
		var name = host.state.executableEntryPoint(entry), semantic = host.state.semanticProgram;
		return name != null && semantic != null && semantic.signatures.exists(name);
	}

	/** The islands of a program no entry calls into, each compiled as it is written: a generic one is, for the types it is used at. */
	function islands(moduleNames:Array<String>):Array<String> {
		var names:Array<String> = [];
		for (module in moduleNames) {
			var state = host.modules.get(module);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			for (name in state.units.typedNames()) {
				var typed = state.units.typed(name);
				if (typed != null && typed.isNoGc == true && typed.typeArguments == null)
					names.push(name);
			}
		}
		return names;
	}
}
