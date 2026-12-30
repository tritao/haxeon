package compiler.modules;

import std.text.StringBuilder;
import compiler.core.QualifiedName;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable.TokenId;
import std.regex.Regex;

/** Incrementally discovers and validates the source-module closure rooted at an entry module. */
class ModuleReachability {
	/** The entry of an analysis that has none: a description of sources (`--api-json`) reaches what its roots do. */
	public static inline final NO_ENTRY = "";

	final modules:Map<String, ModuleState>;
	final pending:Array<String>;
	final seen:Map<String, Bool> = [];
	final placeholderPending:Array<String> = [];
	var cursor = 0;
	var placeholderCursor = 0;
	var placeholdersSorted = false;
	var current:Null<ModuleState> = null;

	/**
		Whether a module that names a module there is not only gets a diagnostic (`finish`), and the analysis goes on without it:
		an editor's analysis (`AnalysisRequest.tolerateUnresolved`) of a file whose imports do not all resolve still types the rest of it.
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
			var existing = modules.get(name);
			if (existing != null && !isPlaceholder(existing)) {
				current = existing;
				return true;
			}
			if (tolerateMissing && placeholderName(name))
				placeholderPending.push(name);
		}
		if (tolerateMissing && placeholderCursor < placeholderPending.length) {
			if (!placeholdersSorted) {
				std.Comparison.sort(placeholderPending);
				placeholdersSorted = true;
			}
			while (placeholderCursor < placeholderPending.length) {
				if (token != null)
					token.check();
				var name = placeholderPending[placeholderCursor++];
				var source = placeholderSource(name, requesters.get(name) ?? []);
				var existing = modules.get(name);
				if (existing != null && isPlaceholder(existing)) {
					if (existing.source.text != source.text) {
						var updated = existing.copy();
						updated.update(source);
						modules.set(name, updated);
						current = updated;
					} else
						current = existing;
				} else {
					var created = new ModuleState(name, source);
					modules.set(name, created);
					current = created;
				}
				return true;
			}
		}
		return false;
	}

	public function next():ModuleState {
		var value = current;
		if (value == null)
			throw new InternalError("ModuleReachability.next() called without a current module");
		return value;
	}

	public function includeDependencies(state:ModuleState):Void {
		if (isPlaceholder(state))
			return;
		for (dependency in state.dependencies) {
			if (tolerateMissing) {
				var target = modules.get(dependency);
				if (target == null || isPlaceholder(target)) {
					var list = requesters.get(dependency);
					if (list == null)
						requesters.set(dependency, list = []);
					list.push(state);
				}
			}
			if (!seen.exists(dependency))
				pending.push(dependency);
		}
	}

	public function finish(?token:CancellationToken, ?writable:(String) -> ModuleState):Array<String> {
		var names = [for (name in seen.keys()) if (modules.exists(name)) name];
		std.Comparison.sort(names);
		for (name in names) {
			if (token != null)
				token.check();
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('Reachable module "$name" disappeared during validation');
			if (tolerateMissing)
				continue;
			for (dependency in state.dependencies)
				if (!modules.exists(dependency)) {
					var diagnostic = Diagnostic.unresolved(DiagnosticCode.MISSING_MODULE,
						UnresolvedNameKind.WantedModule, dependency, spanNaming(state, dependency));
					var target:ModuleState = writable == null ? state : writable(name);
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

	/** Whether `path` is a placeholder module path (`PLACEHOLDER_PREFIX`). */
	public static inline function isPlaceholderPath(path:String):Bool
		return path.startsWith(PLACEHOLDER_PREFIX);

	/** Whether the module `state` is a placeholder for a module there is not (`placeholderSource`). */
	public static function isPlaceholder(state:ModuleState):Bool
		return isPlaceholderPath(state.source.path);

	/**
		Gives each module of `names` a diagnostic for each module it names that there is not, or only as a placeholder: at its
		import, once. The analysis that made the placeholders, or a later one reusing its module graph, goes on.
	 **/
	public static function reportMissing(modules:Map<String, ModuleState>, names:Array<String>,
			?writable:(String) -> ModuleState):Array<Diagnostic> {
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
				var owner = QualifiedName.parent(dependency), parent = owner == null ? null : modules.get(owner);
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

	static final PLACEHOLDER_NAME = Regex.compile("^([a-z_][A-Za-z0-9_]*\\.)*[A-Z][A-Za-z0-9_]*$").unwrap();
	static final TYPE_NAME = Regex.compile("^[A-Z][A-Za-z0-9_]*$").unwrap();

	static function placeholderName(name:String):Bool
		return PLACEHOLDER_NAME.isMatch(name);

	/**
		The synthetic source of a module that stands for `name` there is not, so an editor's analysis of the modules naming it
		(`requesters`) still types the rest of them: each type it is asked for (the module's own, and those the requesters import
		from it) is `Dynamic`. Its path is below `PLACEHOLDER_PREFIX`; a file of that name added later replaces it as any edit does.
	 **/
	static function placeholderSource(name:String, requesters:Array<ModuleState>):SourceFile {
		var owner = QualifiedName.parent(name),
			module = QualifiedName.last(name),
			types:Map<String, Bool> = [module => true];
		for (state in requesters) {
			var ast = state.ast;
			if (ast != null)
				for (imported in ast.imports)
					if (imported.path.startsWith(name + ".")) {
						var rest = imported.path.removePrefix(name + ".");
						if (TYPE_NAME.isMatch(rest))
							types.set(rest, true);
					}
		}
		var text = new StringBuilder();
		if (owner != null && owner != "")
			text.append('package $owner;\n');
		var sorted = [for (type in types.keys()) type];
		std.Comparison.sort(sorted);
		for (type in sorted)
			text.append('typedef $type = Dynamic;\n');
		return new SourceFile(PLACEHOLDER_PREFIX + name.replace(".", "/") + ".hx", text.toString());
	}

	/**
		Where the module's text names the module `dependency`: the AST `import`/`using` span first, else the first token
		sequence matching its dotted path (or last segment), else byte search, else the whole file.
	 **/
	static function spanNaming(state:ModuleState, dependency:String):SourceSpan {
		var ast = state.ast;
		if (ast != null) {
			for (imported in ast.imports) {
				var span = imported.span;
				if (span != null
					&& (imported.path == dependency || imported.path.startsWith(dependency + ".")))
					return span;
			}
			var usings = ast.usings;
			if (usings != null)
				for (used in usings)
					if (used.path == dependency || used.path.startsWith(dependency + "."))
						return used.span;
		}
		var found = tokenOccurrence(state, dependency);
		// A name the module writes bare (a type of its own package) is found by its last segment.
		var qualified = dependency.contains(".") && !dependency.startsWith(".");
		if (found == null && qualified)
			found = tokenOccurrence(state, QualifiedName.last(dependency));
		if (found == null && state.tokens.length == 0) {
			found = occurrence(state, dependency);
			if (found == null && qualified)
				found = occurrence(state, QualifiedName.last(dependency));
		}
		return found ?? state.source.span(0, state.source.bytes.length);
	}

	static function tokenOccurrence(state:ModuleState, dependency:String):Null<SourceSpan> {
		var tokens = state.tokens;
		if (tokens.length == 0 || dependency.isEmpty())
			return null;
		var parts = dependency.split("."),
			needed = parts.length * 2 - 1;
		if (tokens.length < needed)
			return null;
		for (index in 0...tokens.length - needed + 1) {
			if (index > 0 && tokens.kind(TokenId.ofRow(index - 1)) == TokenKind.Dot)
				continue;
			var matched = true;
			for (part in 0...parts.length) {
				var id = TokenId.ofRow(index + part * 2);
				if (tokens.kind(id) != TokenKind.Identifier || tokens.text(id) != parts[part]) {
					matched = false;
					break;
				}
				if (part + 1 < parts.length
					&& tokens.kind(TokenId.ofRow(index + part * 2 + 1)) != TokenKind.Dot) {
					matched = false;
					break;
				}
			}
			if (matched) {
				var first = TokenId.ofRow(index), last = TokenId.ofRow(index + needed - 1);
				return new SourceSpan(state.source, tokens.start(first), tokens.end(last));
			}
		}
		return null;
	}

	static function occurrence(state:ModuleState, dependency:String):Null<compiler.core.Source.SourceSpan> {
		var bytes = state.source.bytes,
			needle = std.bytes.Bytes.ofString(dependency),
			length = needle.length,
			start = 0;
		while (length > 0 && start + length <= bytes.length) {
			var matches = true;
			for (index in 0...length)
				if (bytes.get(start + index) != needle.get(index)) {
					matches = false;
					break;
				}
			if (matches && !isNameByte(start == 0 ? 32 : bytes.get(start - 1))
				&& (start + length == bytes.length || !isNameByte(bytes.get(start + length))
				|| bytes.get(start + length) == 46))
				return state.source.span(start, start + length);
			start++;
		}
		return null;
	}

	static inline function isNameByte(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code == 95
			|| code == 46;
}
