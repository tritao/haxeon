package compiler.modules;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.CancellationToken;
import compiler.core.InternalError;

/** Incrementally discovers and validates the source-module closure rooted at an entry module. */
class ModuleReachability {
	/** The entry of an analysis that has none: a description of sources (`--api-json`) reaches what its roots do. */
	public static inline final NO_ENTRY = "";

	final modules:Map<String, ModuleState>;
	final pending:Array<String>;
	final seen:Map<String, Bool> = [];
	var cursor = 0;
	var current:ModuleState;

	/**
		Whether a module that names a module there is not only gets a diagnostic (`finish`), and the analysis goes on without it:
		an editor's analysis (`Compiler.analysisOnly`) of a file whose imports do not all resolve still types the rest of it.
	**/
	final tolerateMissing:Bool;

	/** The modules that name each module there is not, while `tolerateMissing`: what its placeholder declares. */
	final requesters:Map<String, Array<ModuleState>> = [];

	/** The diagnostics `finish` gave modules for what they name that there is not, while `tolerateMissing`. */
	public var missing(default, null):Array<Diagnostic> = [];

	/** The placeholders `finish` removed, which nothing reaches any more; their owner releases them (`Compiler.remove`). */
	public var unreached(default, null):Array<ModuleState> = [];

	/** The path of a placeholder module (`placeholder`), below a directory no file can be in. */
	public static inline final PLACEHOLDER_PREFIX = "<missing>/";

	/** `roots` are modules compiled with every entry (Compiler.addRootModule); missing ones are skipped. */
	public function new(modules:Map<String, ModuleState>, entryModule:String, ?roots:Array<String>,
			tolerateMissing = false) {
		this.tolerateMissing = tolerateMissing;
		if (entryModule != NO_ENTRY && !modules.exists(entryModule))
			throw new InternalError('Missing entry module "$entryModule"');
		this.modules = modules;
		pending = entryModule == NO_ENTRY ? [] : [entryModule];
		if (roots != null)
			for (root in roots)
				if (root != entryModule && modules.exists(root))
					pending.push(root);
	}

	public function hasNext(?token:CancellationToken):Bool {
		while (cursor < pending.length) {
			if (token != null)
				token.check();
			var name = pending[cursor++];
			if (seen.exists(name))
				continue;
			seen.set(name, true);
			if (!modules.exists(name) && tolerateMissing && placeholderName(name))
				modules.set(name, placeholder(name, requesters.get(name) ?? []));
			if (modules.exists(name)) {
				current = modules.get(name);
				return true;
			}
		}
		return false;
	}

	public function next():ModuleState
		return current;

	public function includeDependencies(state:ModuleState):Void
		for (dependency in state.dependencies)
			if (!seen.exists(dependency)) {
				pending.push(dependency);
				if (tolerateMissing && !modules.exists(dependency)) {
					var list = requesters.get(dependency);
					if (list == null)
						requesters.set(dependency, list = []);
					list.push(state);
				}
			}

	public function finish(?token:CancellationToken, ?writable:String->ModuleState):Array<String> {
		var names = [for (name in seen.keys()) if (modules.exists(name)) name];
		names.sort(Reflect.compare);
		for (name in names) {
			if (token != null)
				token.check();
			if (!modules.exists(name))
				throw new InternalError('Reachable module "$name" disappeared during validation');
			var state = modules.get(name);
			if (tolerateMissing)
				continue;
			for (dependency in state.dependencies)
				if (!modules.exists(dependency)) {
					var span = state.source.span(0, state.source.bytes.length);
					var diagnostic = Diagnostic.unresolved(DiagnosticCode.MISSING_MODULE,
						UnresolvedNameKind.WantedModule, dependency, span);
					var target = writable == null ? state : writable(name);
					target.diagnostics.push(diagnostic);
					throw new CompileError(diagnostic);
				}
		}
		if (tolerateMissing) {
			missing = reportMissing(modules, names, writable);
			// A placeholder nothing reaches any more (`app.H` while `app.Helper` was typed) goes.
			for (name => state in modules)
				if (isPlaceholder(state) && !seen.exists(name))
					unreached.push(state);
			for (state in unreached)
				modules.remove(state.name);
		}
		return names;
	}

	/** Whether the module `state` is a placeholder for a module there is not (`placeholder`). */
	public static function isPlaceholder(state:ModuleState):Bool
		return StringTools.startsWith(state.source.path, PLACEHOLDER_PREFIX);

	/**
		Gives each module of `names` a diagnostic for each module it names that there is not, or only as a placeholder: at its
		import, once. The analysis that made the placeholders, or a later one reusing its module graph, goes on.
	**/
	public static function reportMissing(modules:Map<String, ModuleState>, names:Array<String>,
			?writable:String->ModuleState):Array<Diagnostic> {
		var reported:Array<Diagnostic> = [];
		for (name in names) {
			var entry = modules.get(name);
			if (entry == null || isPlaceholder(entry))
				continue;
			var state:ModuleState = entry;
			for (dependency in state.dependencies) {
				var target = modules.get(dependency);
				if (target != null && !isPlaceholder(target))
					continue;
				// `import a.Missing.Sub` names the module a.Missing, whose diagnostic stands for both.
				var dot = dependency.lastIndexOf("."), parent = dot < 0 ? null : modules.get(dependency.substr(0, dot));
				if (parent != null && isPlaceholder(parent))
					continue;
				var diagnostic = Diagnostic.unresolved(DiagnosticCode.MISSING_MODULE, UnresolvedNameKind.WantedModule,
					dependency, spanNaming(state, dependency)),
					known = false;
				for (existing in state.diagnostics)
					if (existing.code == diagnostic.code && existing.message == diagnostic.message)
						known = true;
				if (!known) {
					state = writable == null ? state : writable(name);
					state.diagnostics.push(diagnostic);
					reported.push(diagnostic);
				}
			}
		}
		return reported;
	}

	/**
		Removes every placeholder module of `modules`, and returns their names: when the set of modules changed, one may now be
		a real module (by its name or by another a bare name now resolves to), which the next analysis finds as it would without
		them; those still missing get placeholders again.
	**/
	public static function removePlaceholders(modules:Map<String, ModuleState>):Array<ModuleState> {
		var removed = [for (state in modules) if (isPlaceholder(state)) state];
		for (state in removed)
			modules.remove(state.name);
		return removed;
	}

	static function placeholderName(name:String):Bool
		return ~/^([a-z_][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*$/.match(name);

	/**
		A module that stands for the module `name` there is not, so an editor's analysis of the modules naming it (`requesters`)
		still types the rest of them: each type it is asked for (the module's own, and those the requesters import from it) is
		`Dynamic`. Its path is below `PLACEHOLDER_PREFIX`; a file of that name added later replaces it as any edit does.
	**/
	static function placeholder(name:String, requesters:Array<ModuleState>):ModuleState {
		var dot = name.lastIndexOf("."), module = name.substr(dot + 1), types:Map<String, Bool> = [module => true];
		for (state in requesters) {
			var ast = state.ast;
			if (ast != null)
				for (imported in ast.imports)
					if (StringTools.startsWith(imported.path, name + ".")) {
						var rest = imported.path.substr(name.length + 1);
						if (~/^[A-Z][A-Za-z0-9_]*$/.match(rest))
							types.set(rest, true);
					}
		}
		var text = new StringBuf();
		if (dot > 0)
			text.add('package ${name.substr(0, dot)};
');
		var sorted = [for (type in types.keys()) type];
		sorted.sort(Reflect.compare);
		for (type in sorted)
			text.add('typedef $type = Dynamic;
');
		return new ModuleState(name,
			new compiler.core.Source.SourceFile(PLACEHOLDER_PREFIX + StringTools.replace(name, ".", "/") + ".hx", text.toString()));
	}

	/**
		Where the module's text names the module `dependency`: the first whole occurrence of its dotted path (its import, for an
		imported module), else of its last segment, else the whole file.
	**/
	static function spanNaming(state:ModuleState, dependency:String):compiler.core.Source.SourceSpan {
		var found = occurrence(state, dependency);
		// A name the module writes bare (a type of its own package) is found by its last segment.
		if (found == null && dependency.indexOf(".") > 0)
			found = occurrence(state, dependency.substr(dependency.lastIndexOf(".") + 1));
		return found ?? state.source.span(0, state.source.bytes.length);
	}

	static function occurrence(state:ModuleState, dependency:String):Null<compiler.core.Source.SourceSpan> {
		var bytes = state.source.bytes, needle = haxe.io.Bytes.ofString(dependency), length = needle.length, start = 0;
		while (length > 0 && start + length <= bytes.length) {
			var matches = true;
			for (index in 0...length)
				if (bytes.get(start + index) != needle.get(index)) {
					matches = false;
					break;
				}
			if (matches && !isNameByte(start == 0 ? 32 : bytes.get(start - 1))
				&& (start + length == bytes.length || !isNameByte(bytes.get(start + length)) || bytes.get(start + length) == 46))
				return state.source.span(start, start + length);
			start++;
		}
		return null;
	}

	static inline function isNameByte(code:Int):Bool
		return code >= 65 && code <= 90 || code >= 97 && code <= 122 || code >= 48 && code <= 57 || code == 95 || code == 46;
}
