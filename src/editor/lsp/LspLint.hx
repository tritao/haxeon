package editor.lsp;

import compiler.core.DiskFiles;
import platform.HostFiles;
import compiler.CompilerBase;
import compiler.core.CancellationError;
import compiler.core.CancellationToken;
import compiler.core.Source.SourceFile;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.modules.ModuleUnits.UnitVersion;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import editor.lsp.LspWire.LspDiagnostic;
import editor.lsp.LspWire.LspJson;
import editor.lsp.DocumentStore.LspDocument;
import compiler.core.Paths;
import lint.LintCommand;
import lint.LintRegistry;
import lint.LintRule;
import lint.LintRule.LintContext;
import lint.LintRule.LintFinding as RuleFinding;
import lint.LintSuppressions;
import lint.ModuleLint;
import lint.ModuleLint.ModuleFinding;
import project.PackageManifest;
import std.json.JsonObject;
import project.PackageManifest.LintManifest;
import workspace.WorkspaceFiles;

/** One byte-offset text edit belonging to a lint quick fix. */
typedef LintEdit = {
	final start:Int;
	final end:Int;
	final newText:String;
}

/** One syntax lint finding for an open LSP document, with its optional quick-fix edits. */
typedef LintFinding = {
	final rule:String;
	final start:Int;
	final end:Int;
	final severity:Int;
	final unnecessary:Bool;
	final message:String;
	final fixTitle:Null<String>;
	final edits:Array<LintEdit>;

	/** False for a fix that changes a type or is one choice among others, which an editor must not apply unasked. */
	final ?preferred:Bool;

	/** False for a rewrite that is offered where nothing is wrong: `haxeon lint` does not report it either. */
	final ?reported:Bool;
}

/** What `LspLint.allFindings` found in one text of a document: `snapshot`, which each edit makes anew. */
private typedef CachedFindings = {
	final uri:String;
	final snapshot:SourceFile;
	final findings:Array<LintFinding>;
}

/** What `LspLint.typedFindings` found in one text of a document, by the analysis it was read from. */
private typedef CachedTypedFindings = {
	final uri:String;
	final snapshot:SourceFile;
	final revision:Int;
	final units:UnitVersion;
	final findings:Array<LintFinding>;
}

/** The rules of a document's text: those `LintRegistry` checks, and those `ModuleLint` reads of its typing. */
private typedef DocumentRules = {
	final uri:String;
	final snapshot:SourceFile;
	final syntax:Array<LintRule>;
	final typed:Array<String>;
}

private typedef LintRoot = {
	final path:String;
	final packagePrefix:Null<String>;
}

private class RecordingEdits extends SourceEdits {
	public final recorded:Array<LintEdit> = [];

	public function new(file:SourceFile)
		super(file);

	public override function replace(start:Int, end:Int, text:String):Void {
		super.replace(start, end, text);
		recorded.push({start: start, end: end, newText: text});
	}
}

/**
 * Live linting and quick-fix code actions for the Haxeon LSP server: the rules of `LintRegistry`, which read the text alone, and
 * those of `ModuleLint`, read of the analysis the document's diagnostics came from.
 *
 * Respects `[lint]` in the nearest `haxeon.toml` (falling back to `LintManifest.DEFAULT_RULES`) and per-file
 * `// @lint:off RULE` directives. Never throws on partial or unparseable buffers while typing.
 */
@:allow(editor.lsp)
class LspLint {
	public static final EMPTY_FINDINGS:Array<LintFinding> = [];

	/** The rules of `LintRegistry` an editor does not show: `haxeon lint` alone reports them. */
	static final COMMAND_ONLY_RULES = [
		"catch-exception",
		"catch-string",
		"unwrap-in-try",
		"silent-catch",
		"catch-cleanup-defer",
		"no-dynamic",
		"no-untyped",
		"no-null-safety-off",
		"disposable-interface",
		"math-round-overflow"
	];

	/** The rules whose findings are text a file does not need, which an editor fades. */
	static final UNNECESSARY_RULES = ["unused-imports", "redundant-same-package-import"];

	/** How many documents' findings are kept: those an editor shows side by side, and a few it goes back to. */
	static inline final CACHED_DOCUMENTS = 16;

	/** The findings of the documents asked for last, the latest at the end (`allFindings`). */
	final cached:Array<CachedFindings> = [];

	/** `typedFindings` and `rulesOf` of the documents asked for last, which `invalidate` drops too. */
	final cachedTyped:Array<CachedTypedFindings> = [];

	final cachedRules:Array<DocumentRules> = [];

	/** The files each workspace leaves out of its rules, by its file, as read when that had this time and size. */
	final workspaces:Map<String, {time:Float, size:Int, files:Null<WorkspaceFiles>}> = [];

	/** How many times the rules ran, for the tests of the cache. */
	public var analyses(default, null) = 0;

	/** How many times the typed rules ran, for the tests of the cache. */
	public var typedAnalyses(default, null) = 0;

	/** Called as a pass starts, for the tests of its cancelling. */
	var beforeRules:Null<() -> Void> = null;

	final stdlib:Null<String>;
	final openText:Null<(String) -> Null<String>>;

	public function new(?stdlib:String, ?openText:(String) -> Null<String>) {
		this.stdlib = stdlib;
		this.openText = openText;
	}

	/**
	 * Runs all active fast syntax lint rules on `document`'s current text (including unsaved buffer text). Cancelling `token` gives
	 * the pass up between two rules (`CancellationError`), and nothing of it is kept.
	 */
	public function findings(document:LspDocument, ?token:CancellationToken):Array<LintFinding>
		return allFindings(document, token).filter(finding -> finding.reported != false);

	/**
	 * Drops the findings kept, for `allFindings` to find them again: what they were found from changed. Findings read the
	 * document, the manifests above it and the modules it imports, open or on disk, so an edit of any file drops them all.
	 */
	public function invalidate():Void {
		cached.truncate(0);
		cachedTyped.truncate(0);
		cachedRules.truncate(0);
	}

	/** The typed rules the document's manifest enables that neither its workspace nor its text turns off for it. */
	public function typedRules(document:LspDocument):Array<String>
		return rulesOf(document).typed;

	/**
	 * What the document's typed rules find in what the last analysis of `compiler` left of `state`, its module, kept until another
	 * analysis types it or `invalidate`. Nothing is typed for them: a module that does not hold the document's text has none.
	 */
	public function typedFindings(document:LspDocument, compiler:CompilerBase, state:ModuleState,
			?token:CancellationToken):Array<LintFinding> {
		var rules = typedRules(document);
		if (rules.length == 0 || state.source.text != document.source)
			return EMPTY_FINDINGS;
		// Another module's change may leave this one's units as they are and change what its declarations mean.
		var revision = compiler.state.queries.revision, units = state.units.versionStamp();
		for (known in cachedTyped)
			if (known.uri == document.uri && known.snapshot == document.snapshot && known.revision == revision
				&& known.units == units)
				return known.findings;
		proceed(token);
		typedAnalyses++;
		var findings = typedFindingsOf(document.snapshot, ModuleLint.find(compiler, state, rules, token));
		keep(cachedTyped, {
			uri: document.uri,
			snapshot: document.snapshot,
			revision: revision,
			units: units,
			findings: findings
		});
		return findings;
	}

	/** `found` in the text of `file` as an editor shows it. */
	public static function typedFindingsOf(file:SourceFile, found:Array<ModuleFinding>):Array<LintFinding>
		return [for (finding in found) if (finding.start < file.bytes.length)
			shown(finding.rule, {
				start: finding.start,
				end: finding.end,
				message: finding.message,
				edits: []
			}, [], file)];

	/** `syntax` and `typed` in source order, with what a rule finds both in the text and in its types as the types have it. */
	public static function together(syntax:Array<LintFinding>, typed:Array<LintFinding>):Array<LintFinding> {
		if (typed.length == 0)
			return syntax;
		var known = [for (finding in typed) '${finding.rule}:${finding.start}' => true],
			result = typed.concat(syntax.filter(finding -> !known.exists('${finding.rule}:${finding.start}')));
		result.sort(inSourceOrder);
		return result;
	}

	/** Puts `entry` last in `entries`, in place of its document's before, and drops the oldest past `CACHED_DOCUMENTS`. */
	static function keep<T:{final uri:String;
	}>(entries:Array<T>, entry:T):Void {
		for (index in 0...entries.length)
			if (entries[index].uri == entry.uri) {
				entries.splice(index, 1);
				break;
			}
		entries.push(entry);
		if (entries.length > CACHED_DOCUMENTS)
			entries.shift();
	}

	function rulesOf(document:LspDocument):DocumentRules {
		for (known in cachedRules)
			if (known.uri == document.uri && known.snapshot == document.snapshot)
				return known;
		var active = activeRulesFor(document.path);
		for (rule in LintSuppressions.rulesOff(document.source).keys())
			active.remove(rule);
		for (rule in COMMAND_ONLY_RULES)
			active.remove(rule);
		var typed = [for (rule in ModuleLint.RULES) if (active.exists(rule)) rule],
			rules:DocumentRules = {
				uri: document.uri,
				snapshot: document.snapshot,
				syntax: LintRegistry.selected(active, false),
				typed: typed.length == 0 ? typed : withoutExcluded(typed, document.path)
			};
		keep(cachedRules, rules);
		return rules;
	}

	/** Those of `rules` that the workspace of the file at `path` does not leave it out of (`WorkspaceFiles`). */
	function withoutExcluded(rules:Array<String>, path:String):Array<String> {
		try {
			var manifest = LintCommand.nearestManifest(path),
				workspace = manifest == null ? null : PackageManifest.workspaceFileOf(manifest);
			if (workspace == null)
				return rules;
			var stat = HostFiles.status(workspace), time = stat.modifiedMilliseconds, known = workspaces.get(workspace);
			if (known == null || known.time != time || known.size != stat.size) {
				known = {
					time: time,
					size: stat.size,
					files: try WorkspaceFiles.load(workspace) catch (_: Exception) null
				};
				workspaces.set(workspace, known);
			}
			var files = known.files;
			if (files == null)
				return rules;
			if (files.excludes(path))
				return [];
			var excluded = files.excludedRules(path);
			return rules.filter(rule -> !excluded.contains(rule));
		} catch (_:Exception) {
			return rules;
		}
	}

	/**
	 * `findings`, and the rewrites offered without one, kept for the document's text until `invalidate`: the editor asks for the
	 * code actions at each move of the cursor.
	 */
	function allFindings(document:LspDocument, ?token:CancellationToken):Array<LintFinding> {
		for (index in 0...cached.length)
			if (cached[index].uri == document.uri) {
				var known = cached[index];
				cached.splice(index, 1);
				if (known.snapshot != document.snapshot)
					break;
				cached.push(known);
				return known.findings;
			}
		var findings = findAll(document, token);
		keep(cached, {uri: document.uri, snapshot: document.snapshot, findings: findings});
		return findings;
	}

	function findAll(document:LspDocument, ?token:CancellationToken):Array<LintFinding> {
		proceed(token);
		analyses++;
		var started = beforeRules;
		if (started != null)
			started();
		// Lint rules only return Int byte offsets; discard transient SourceFiles registered while lexing/parsing.
		SourceFile.trackTransients();
		try {
			var found = analyze(document, token);
			SourceFile.discardTransients(document.snapshot);
			return found;
		} catch (cancelled:CancellationError) {
			SourceFile.discardTransients(document.snapshot);
			throw cancelled;
		} catch (_:Exception) {
			SourceFile.discardTransients(document.snapshot);
			return [];
		}
	}

	/**
	 * Returns `quickfix` CodeAction JSON objects for fixable lint findings overlapping `[start, end]`, and for the rewrites the
	 * active rules offer without a finding.
	 */
	public function codeActions(document:LspDocument, start:Int, end:Int, ?token:CancellationToken):Array<LspJson> {
		var result:Array<LspJson> = [];
		for (finding in allFindings(document, token)) {
			if (finding.fixTitle == null || finding.edits.length == 0)
				continue;
			if (finding.start <= end && finding.end >= start)
				result.push(codeActionJson(document.snapshot, document.uri, finding));
		}
		return result;
	}

	/** A `LintFinding` as an LSP `Diagnostic`. */
	public static function diagnosticJson(file:SourceFile, finding:LintFinding):LspDiagnostic
		return new LspDiagnostic(LspProtocol.sourceRange(file, finding.start, finding.end), finding.severity,
			"haxeon-lint", finding.message, finding.rule, finding.unnecessary);

	/** A fixable `LintFinding` as an LSP `CodeAction` (`quickfix`). */
	public static function codeActionJson(file:SourceFile, uri:String, finding:LintFinding):LspJson {
		var textEdits = [
			for (edit in finding.edits)
				LspWire.textEdit(LspProtocol.sourceRange(file, edit.start, edit.end), edit.newText)
		];
		var changes = LspWire.json(out -> {
			out.beginObject().name("changes").beginObject().name(uri);
			LspWire.writeTextEdits(out, textEdits);
			out.endObject().endObject();
		});
		return LspWire.codeAction(finding.fixTitle ?? finding.message, "quickfix", changes,
			finding.reported == false ? [] : [diagnosticJson(file, finding)], finding.preferred != false);
	}

	/** What the active rules of `LintRegistry` find in the text, in source order, as an editor shows it. */
	function analyze(document:LspDocument, ?token:CancellationToken):Array<LintFinding> {
		var path = document.path,
			source = document.source,
			file = document.snapshot,
			rules = rulesOf(document).syntax;
		if (rules.length == 0)
			return [];
		var result:Array<LintFinding> = [],
			programs:Map<String, Null<AstProgram>> = [],
			roots:Null<Array<LintRoot>> = null,
			context = new LintContext(path, source, rules, false, importPath -> {
				var known = roots ?? rootsFor(path, source);
				roots = known;
				resolveImport(known, programs, importPath, token);
			}, _ -> null, true, file);
		for (rule in rules) {
			proceed(token);
			// A rule that fails on a text being typed finds nothing in it, and the others go on.
			var found = try rule.find(context) catch (_:Exception) [];
			if (found.length == 0)
				continue;
			var whole = wholeFileEdits(rule, context, file);
			for (finding in found)
				result.push(shown(rule.name, finding, whole ?? editsOf(finding, file), file));
		}
		// A rule cancelled while it read an import found nothing there: what is returned was found to the end.
		proceed(token);
		result.sort(inSourceOrder);
		return result;
	}

	static function inSourceOrder(left:LintFinding, right:LintFinding):Int
		return left.start != right.start ? left.start - right.start : std.Comparison.compare(left.rule, right.rule);

	/** `finding` of `rule` as an editor shows it: over the text it is about, with its fix when that has `edits`. */
	static function shown(rule:String, finding:RuleFinding, edits:Array<LintEdit>, file:SourceFile):LintFinding {
		var start = finding.from ?? finding.start,
			last = finding.edits.length > 0 ? finding.edits[finding.edits.length - 1].end : start + 1,
			end = finding.end ?? last,
			unnecessary = UNNECESSARY_RULES.contains(rule);
		return {
			rule: rule,
			start: start,
			end: clampEnd(file, end > start ? end : start + 1),
			severity: unnecessary ? 4 : 2,
			unnecessary: unnecessary,
			message: finding.message,
			fixTitle: edits.length > 0 ? finding.title : null,
			edits: edits,
			preferred: finding.preferred,
			reported: finding.reported
		};
	}

	/** The edits of a rule that fixes a file at once (`LintFix.write`), which each of its findings offers; null for another. */
	static function wholeFileEdits(rule:LintRule, context:LintContext, file:SourceFile):Null<Array<LintEdit>> {
		var fix = rule.fix, write = fix == null ? null : fix.write;
		if (write == null)
			return null;
		var recorder = new RecordingEdits(file);
		try
			write(context, recorder)
		catch (_:Exception) {}
		return recorder.recorded;
	}

	static function editsOf(finding:RuleFinding, file:SourceFile):Array<LintEdit> {
		var recorder = new RecordingEdits(file);
		try
			for (edit in finding.edits)
				if (edit.statement == true)
				recorder.removeStatement(edit.start, edit.end);
		else
			recorder.replace(edit.start, edit.end, edit.text)
				catch (_:Exception) {}
		return recorder.recorded;
	}

	static function clampEnd(file:SourceFile, offset:Int):Int
		return offset > file.bytes.length ? file.bytes.length : offset;

	/** Gives up the pass (`CancellationError`) once `token` is cancelled: called before each rule, and before a text is parsed. */
	static inline function proceed(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();

	/** Resolves active lint rules from the nearest `haxeon.toml`, falling back to `LintManifest.DEFAULT_RULES`. */
	static function activeRulesFor(path:String):Map<String, Bool> {
		var manifest = try LintCommand.nearestManifest(path) catch (_:Exception) null;
		if (manifest != null) {
			try {
				var key = DiskFiles.absolutePath(manifest);
				var lintManifest = PackageManifest.parseLint(key, DiskFiles.readText(key));
				if (lintManifest != null)
					return lintManifest.resolveRules();
			} catch (_:Exception) {}
		}
		var map:Map<String, Bool> = [];
		for (rule in LintManifest.DEFAULT_RULES)
			map.set(rule, true);
		return map;
	}

	function rootsFor(path:String, source:String):Array<LintRoot> {
		var roots:Array<LintRoot> = [];
		try {
			var root = ModulePath.packageRoot(Paths.directory(path), ModulePath.declaredPackage(source));
			if (root != null)
				addRoot(roots, {path: root, packagePrefix: null});
		} catch (_:Exception) {}
		var manifest = try LintCommand.nearestManifest(path) catch (_:Exception) null;
		if (manifest != null)
			for (projectRoot in manifestRoots(manifest, []))
				addRoot(roots, projectRoot);
		if (stdlib != null)
			addRoot(roots, {path: stdlib, packagePrefix: null});
		return roots;
	}

	static function manifestRoots(manifest:String, visiting:Array<String>):Array<LintRoot> {
		var key:Null<String> = try DiskFiles.absolutePath(manifest) catch (_:Exception) null;
		if (key == null || visiting.indexOf(key) >= 0)
			return [];
		visiting.push(key);
		var roots:Array<LintRoot> = [], directory = Paths.directory(key), raw:Null<JsonObject> = null;
		try
			raw = PackageManifest.decodeResolvedTable(key, DiskFiles.readText(key))
		catch (_:Exception) {}
		if (raw != null) {
			var sourceRoots = raw.array("sourceRoots"),
				unscoped = [for (item in raw.array("unscopedSourceRoots") ?? []) item.asText() ?? ""],
				declaredPackage = raw.string("rootPackage"),
				rootPackage = declaredPackage == null || declaredPackage.isEmpty() ? null : declaredPackage;
			for (sourceRoot in sourceRoots == null ? ["src"] : [for (item in sourceRoots) {
				var text = item.asText();
				if (text != null)
					text;
			}]) {
				var prefix = rootPackage != null && unscoped.indexOf(sourceRoot) < 0 ? rootPackage : null;
				addRoot(roots, {path: Paths.join([directory, sourceRoot]), packagePrefix: prefix});
			}
			var dependencies = raw.object("dependencies");
			if (dependencies != null)
				for (field in dependencies) {
					var location = PackageManifest.dependencyDirectoryOf(field.value, field.name, key);
					if (location != null) {
						var dependencyManifest = PackageManifest.find(Paths.isAbsolute(location)
							? location : Paths.join([
								directory,
								location
							]));
						if (dependencyManifest != null)
							for (root in manifestRoots(dependencyManifest, visiting))
								addRoot(roots, root);
					}
				}
		}
		return roots;
	}

	static function addRoot(roots:Array<LintRoot>, root:LintRoot):Void {
		for (existing in roots)
			if (existing.path == root.path && existing.packagePrefix == root.packagePrefix)
				return;
		roots.push(root);
	}

	function resolveImport(roots:Array<LintRoot>, programs:Map<String, Null<AstProgram>>,
			importPath:String, ?token:CancellationToken):Null<ImportTarget> {
		var parts = importPath.split("."), count = parts.length;
		while (count > 0) {
			var module = parts.slice(0, count).join("/") + ".hx";
			for (root in roots) {
				var base = root.path == "" ? "." : root.path;
				var program = loadProgram(programs, token, Paths.join([base, module]));
				if (program == null && root.packagePrefix != null) {
					var prefixParts = root.packagePrefix.split(".");
					if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
						var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
						program = loadProgram(programs, token, Paths.join([base, stripped]));
					}
				}
				if (program != null) {
					var member = count < parts.length ? parts[count] : null;
					return count < parts.length - 1 ? null : {program: program, member: member};
				}
			}
			count--;
		}
		return null;
	}

	static function startsWithSegments(parts:Array<String>, prefix:Array<String>):Bool {
		for (index in 0...prefix.length)
			if (parts[index] != prefix[index])
				return false;
		return true;
	}

	function loadProgram(programs:Map<String, Null<AstProgram>>, token:Null<CancellationToken>,
			path:String):Null<AstProgram> {
		if (programs.exists(path))
			return programs.get(path);
		proceed(token);
		var source:Null<String> = openText != null ? openText(path) : null;
		if (source == null) {
			if (!DiskFiles.exists(path) || DiskFiles.isDirectory(path)) {
				programs.set(path, null);
				return null;
			}
			source = try DiskFiles.readText(path) catch (_:Exception) null;
			if (source == null) {
				programs.set(path, null);
				return null;
			}
		}
		var program:Null<AstProgram> = try {
			var processed = ConditionalCompilation.process(new SourceFile(path, source), ["hl" => "1"]).text;
			new Parser(new Lexer(new SourceFile(path, processed)).tokenize()).parseProgram();
		} catch (_:Exception) null;
		programs.set(path, program);
		return program;
	}
}
