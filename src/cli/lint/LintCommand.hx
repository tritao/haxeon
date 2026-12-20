package cli.lint;

import cli.SourceFiles;
import compiler.core.InternalError;
import compiler.core.UsageError;
import compiler.core.Source.SourceFile;
import compiler.formatter.ProjectFormat;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.formatter.Formatter;
import compiler.modules.ModulePath;
import compiler.service.FunctionLambdas;
import compiler.service.ImportOrder;
import compiler.service.ObjectInitializers;
import compiler.service.RedundantArgumentNames;
import compiler.service.RedundantBooleans;
import compiler.service.ResizeToEmpty;
import compiler.service.SharedMutableStatics;
import compiler.service.SourceEdits;
import compiler.service.UnusedImports;
import compiler.service.UnusedImports.ImportTarget;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import haxe.io.Path;
import project.PackageManifest;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint [--fix] [--only RULE] [--manifest FILE]... FILE...` reports unused imports (rule `unused-imports`), runs of
 * imports out of order (rule `import-order`, see ImportOrder), call arguments written `name: name`, which `name:` says (rule
 * `redundant-argument-name`, see RedundantArgumentNames), lambdas written `function(...)` that an arrow can write (rule
 * `function-lambda`, see FunctionLambdas), and `resize(0)`, which `truncate(0)` says (rule `resize-to-empty`, see
 * ResizeToEmpty); `--only` checks one rule. All five read syntax only, though `--fix` hands the lambdas
 * whose syntax cannot show an arrow means the same to the typed tool, which converts those whose types show it does. Argument
 * names and `resize(0)` are read from the formatter's tokens (`FormatTokenTools.code`), which lex every branch of a conditional,
 * so a file with `#if` is checked too; unused imports are not judged in such a file (see `run`). A file turns a
 * syntax rule off for itself with `// @lint:off RULE` (`rulesOff`). The opt-in syntax rule `shared-mutable-static` (see
 * SharedMutableStatics) runs only when `--only` names it, since only code a process runs job after job must keep its statics
 * from holding state; it has no fix. The opt-in syntax rules `prefer-final` and `shadowed-local` (see LocalBindingLint) read each
 * body's bindings: the first names `var` statements whose locals are never reassigned, which `--fix` declares `final`; the second
 * names locals that hide another of the function's locals or parameters, and has no fix. The opt-in syntax rule
 * `legacy-property` (see LegacyPropertyLint) flags legacy Haxe 4 property syntax `var x(get, set):T` / `(default, null)` /
 * `(get, never)` and points to `{ get ...; set(v) ... }` or `private(set) var`, with `--fix` auto-migrating safe forms. The
 * opt-in syntax rule `redundant-new` (see RedundantNewLint) flags redundant `new` before type constructions (`new Type(...)`,
 * `new pack.Type(...)`, `new Type<T>(...)`, `new Type { ... }`) and strips `new ` with `--fix`. The opt-in rules
 * `unbound-local`, `module-namespace`, `throw-non-exception`, `integer-text`, `unreachable` and `missing-import` (TypedLint) need the
 * compiler's analysis, so each runs only when `--only` names it, through `typedRules`, which runs it in a tool that links the
 * compiler, or, for the first four, in the compile server of the files' project (`cli.Cli.lintInCheckServer`, unless
 * `--no-server`); of those only `missing-import` has a fix. The opt-in rule `layering` (`--only layering --workspace FILE
 * [--layering FILE]`, see LayeringLint) checks a workspace's units against its layering policy and takes no files.
 *
 * Each file's imports resolve against its own project: the source roots of the nearest manifest (haxeon.toml) and
 * of its path dependencies, the directory its package declaration implies, Haxeon's standard library, and any manifest given with `--manifest`. Never against the
 * other files of the run, so a file gets the same answer alone or with the whole tree. An import that resolves nowhere is assumed
 * used, so a missing manifest makes the check quieter, never wrong. `--fix` deletes the
 * statements, sorts the runs that can be sorted without changing what a name means, and reformats a file that was formatted before.
 * A run whose order matters (two imports of one name) is left as written and not reported.
 */
/** One source root that `LintCommand` resolves imports against, optionally prefixed by a manifest's `rootPackage`. */
private typedef LintRoot = {
	final path:String;
	final packagePrefix:Null<String>;
}

class LintCommand {
	/** Roots every file resolves against: Haxeon's standard library and the `--manifest` source roots. */
	final sharedRoots:Array<LintRoot> = [];

	/** Source roots of a project by its manifest, its path dependencies' included. */
	final projectRoots:Map<String, Array<LintRoot>> = [];

	final programs:Map<String, Null<AstProgram>> = [];

	function new() {}

	/** The rules `--only` selects; the typed ones run only when it names them. */
	static final RULES =
		"unused-imports, import-order, redundant-argument-name, function-lambda, resize-to-empty, redundant-boolean, "
		+ "object-initializer, shared-mutable-static, prefer-final, shadowed-local, legacy-property, redundant-new, "
		+ "escaping-metadata, object-init-shorthand, constructor-params, single-arm-switch, result-try, "
		+ "unbound-local, module-namespace, throw-non-exception, integer-text, unreachable, missing-import, layering";

	/**
	 * Lints the files `arguments` names. `typedRules` runs a typed rule on the expanded files and returns its status: the
	 * command line runs them in a program that links the compiler (its `lint` role, or the `LintMain` tool), a test in its own
	 * process.
	 */
	public static function run(arguments:Array<String>, ?standardLibrary:String,
			?typedRules:(rule:String, files:Array<String>, fix:Bool) -> Int):Int {
		var fix = false,
			manifests:Array<String> = [],
			paths:Array<String> = [],
			index = 0,
			only:Null<String> = null,
			typedRule:Null<String> = null,
			workspace:Null<String> = null,
			policy:Null<String> = null,
			pinWire:Null<String> = null;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--fix")
				fix = true;
			else if (argument == "--pin-wire") {
				if (index >= arguments.length || pinWire != null)
					throw new UsageError("Option --pin-wire requires one type name");
				pinWire = arguments[index++];
			} else if (argument == "--only") {
				if (index >= arguments.length)
					throw new UsageError('Option "--only" requires a rule: $RULES');
				switch arguments[index++] {
					case rule = "unused-imports" | "import-order" | "redundant-argument-name" | "function-lambda"
						| "resize-to-empty" | "redundant-boolean" | "object-initializer" | "shared-mutable-static"
						| "prefer-final" | "shadowed-local" | "legacy-property" | "redundant-new"
						| "escaping-metadata" | "object-init-shorthand" | "constructor-params" | "single-arm-switch"
						| "result-try":
						only = rule;
					case rule = "unbound-local" | "module-namespace" | "throw-non-exception" | "integer-text"
						| "unreachable" | "missing-import":
						only = rule;
						typedRule = rule;
					case rule = "layering":
						only = rule;
					case other: throw new UsageError('Unknown lint rule "$other" (known: $RULES)');
				}
			} else if (argument == "--workspace" || argument == "--layering") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				if (argument == "--workspace")
					workspace = arguments[index++];
				else
					policy = arguments[index++];
			} else if (argument == "--manifest") {
				if (index >= arguments.length)
					throw new UsageError('Option "--manifest" requires a value');
				manifests.push(arguments[index++]);
			} else if (StringTools.startsWith(argument, "-"))
				throw new UsageError('Unknown lint option "$argument"');
			else
				paths.push(argument);
		}
		if (only == "layering") {
			if (fix)
				throw new InternalError('Rule "layering" has no fix: move each reference it names, or the policy');
			var workspaceFile = workspace;
			if (workspaceFile == null || paths.length != 0 || manifests.length != 0 || pinWire != null)
				throw new UsageError("Usage: haxeon lint --only layering --workspace FILE [--layering FILE]");
			return LayeringLint.run(workspaceFile, policy ?? workspaceFile);
		}
		if (workspace != null || policy != null)
			throw new UsageError('Options "--workspace" and "--layering" belong to rule "layering"');
		if (paths.length == 0)
			throw new UsageError("haxeon lint requires at least one file");
		var checkUnused = only == null || only == "unused-imports",
			checkOrder = only == null || only == "import-order",
			checkArguments = only == null || only == "redundant-argument-name",
			checkLambdas = only == null || only == "function-lambda",
			checkResize = only == null || only == "resize-to-empty",
			checkBooleans = only == null || only == "redundant-boolean",
			checkInitializers = only == "object-initializer",
			checkStatics = only == "shared-mutable-static",
			checkFinals = only == "prefer-final",
			checkShadows = only == "shadowed-local",
			checkLegacyProperties = only == "legacy-property",
			checkRedundantNew = only == "redundant-new",
			checkEscapingMetadata = only == "escaping-metadata",
			checkObjectInitShorthand = only == "object-init-shorthand",
			checkConstructorParams = only == "constructor-params",
			checkSingleArmSwitch = only == "single-arm-switch",
			checkResultTry = only == "result-try";
		if (pinWire != null) {
			if (!fix || paths.length != 1 || only != null || manifests.length != 0)
				throw new UsageError("Usage: haxeon lint --fix --pin-wire TYPE FILE");
			pinWireIds(SourceFiles.requireFile(paths[0]), pinWire);
			return 0;
		}
		if (fix && checkStatics)
			throw new InternalError('Rule "shared-mutable-static" has no fix: move each static it names into an object '
				+ 'the job owns, or say why it may be shared with @:processWide("reason") or @:threadScoped("reason")');
		if (fix && checkShadows)
			throw new InternalError('Rule "shadowed-local" has no fix: rename the inner local, or the outer one');
		if (typedRule != null) {
			if (fix && typedRule != "missing-import")
				throw new InternalError(switch typedRule {
					case "unbound-local": 'Rule "unbound-local" has no fix: give each local it names a type';
					case "throw-non-exception": 'Rule "throw-non-exception" has no fix: throw a haxe.Exception subclass at each throw it names';
					case "unreachable": 'Rule "unreachable" has no fix: remove each function it names, or call it';
					case "integer-text": 'Rule "integer-text" has no fix: read the text through TextIndex, a view or a search';
					default: 'Rule "module-namespace" has no fix: import each member it names, or write it in full';
				});
			if (typedRules == null)
				throw new InternalError('Rule "$typedRule" needs the typed lint tool');
			return typedRules(typedRule, SourceFiles.expand(paths), fix);
		}
		var command = new LintCommand();
		if (standardLibrary != null)
			command.sharedRoots.push({path: standardLibrary, packagePrefix: null});
		for (manifest in manifests)
			for (root in command.manifestRoots(SourceFiles.requireFile(manifest), []))
				addTo(command.sharedRoots, root);
		var projects = new ProjectFormat(), found = 0, typedLambdaFiles:Array<String> = [];
		for (path in SourceFiles.expand(paths)) {
			var source = File.getContent(path), file = new SourceFile(path, source);
			// Unused imports read the raw tokens: with directives blanked out, an import used only in an inactive branch would look
			// unused, so a file the raw lexer rejects (it has `#if`) is not judged. Order reads through the directives.
			var tokens:Null<Array<compiler.syntax.Token>> = try new Lexer(file).tokenize() catch (_:haxe.Exception)
				null;
			var orderTokens:Null<Array<compiler.syntax.Token>> = checkOrder
				? (try ImportOrder.tokens(path, source) catch (_:haxe.Exception) null) : null;
			var roots = command.rootsFor(path, source),
				resolve = (importPath:String) -> command.resolve(roots, importPath),
				off = rulesOff(source);
			var unused = checkUnused && !off.exists("unused-imports")
				&& tokens != null ? UnusedImports.find(compiler.syntax.TokenTable.ofTokens(tokens), resolve) : [];
			var unordered = orderTokens != null && !off.exists("import-order") ? ImportOrder.find(source, orderTokens,
				resolve).filter(block -> block.sorted != null) : [];
			var code:Null<Array<compiler.formatter.FormatToken>> = (checkArguments || checkResize || checkBooleans
				|| checkInitializers || checkStatics || checkLegacyProperties || checkRedundantNew
				|| checkEscapingMetadata || checkObjectInitShorthand || checkConstructorParams || checkSingleArmSwitch
				|| checkResultTry)
				? (try FormatTokenTools.code(path, source) catch (_:haxe.Exception) null) : null;
			var redundant = checkArguments && !off.exists("redundant-argument-name")
				&& code != null ? RedundantArgumentNames.find(code) : [];
			var lambdas = checkLambdas && !off.exists("function-lambda")
				? (try FunctionLambdas.find(path, source) catch (_:haxe.Exception)[]) : [];
			var emptied = checkResize && !off.exists("resize-to-empty") && code != null ? ResizeToEmpty.find(code) : [];
			var booleans = checkBooleans && !off.exists("redundant-boolean")
				&& code != null ? RedundantBooleans.find(code, source) : [];
			var initializers = checkInitializers && !off.exists("object-initializer")
				&& code != null ? ObjectInitializers.find(code, source) : [];
			var statics = checkStatics && !off.exists("shared-mutable-static")
				&& code != null ? SharedMutableStatics.find(code) : [];
			var legacyProperties = checkLegacyProperties && !off.exists("legacy-property")
				&& code != null ? LegacyPropertyLint.find(code) : [];
			var redundantNews = checkRedundantNew && !off.exists("redundant-new")
				&& code != null ? RedundantNewLint.find(code, source) : [];
			var escapingMetas = checkEscapingMetadata && !off.exists("escaping-metadata")
				&& code != null ? EscapingMetadataLint.find(code) : [];
			var objectInitShorthands = checkObjectInitShorthand && !off.exists("object-init-shorthand")
				&& code != null ? ObjectInitShorthandLint.find(code, source) : [];
			var constructorParams = checkConstructorParams && !off.exists("constructor-params")
				&& code != null ? ConstructorParamsLint.find(path, source, code) : [];
			var singleArmSwitches = checkSingleArmSwitch && !off.exists("single-arm-switch")
				&& code != null ? SingleArmSwitchLint.find(path, source, code) : [];
			var resultTrySwitches = checkResultTry && !off.exists("result-try")
				&& code != null ? ResultTryLint.find(path, source, code) : [];
			var bindings = (checkFinals && !off.exists("prefer-final"))
				|| (checkShadows && !off.exists("shadowed-local"))
				? LocalBindingLint.find(path, source) : null;
			var finals = checkFinals && bindings != null ? bindings.finals : [],
				shadows = checkShadows && bindings != null ? bindings.shadows : [];
			if (unused.length == 0 && unordered.length == 0 && redundant.length == 0 && lambdas.length == 0
				&& emptied.length == 0 && booleans.length == 0 && initializers.length == 0 && statics.length == 0
				&& legacyProperties.length == 0 && redundantNews.length == 0 && escapingMetas.length == 0
				&& objectInitShorthands.length == 0 && constructorParams.length == 0 && singleArmSwitches.length == 0
				&& resultTrySwitches.length == 0 && finals.length == 0 && shadows.length == 0)
				continue;
			found += unused.length + unordered.length + redundant.length + lambdas.length + emptied.length
				+ booleans.length + initializers.length + statics.length + legacyProperties.length
				+ redundantNews.length + escapingMetas.length + objectInitShorthands.length
				+ constructorParams.length + singleArmSwitches.length + resultTrySwitches.length + finals.length
				+ shadows.length;
			for (item in unused)
				Sys.println('$path:${file.lineAt(item.start)}: unused import ${item.path}');
			for (block in unordered)
				Sys.println('$path:${file.lineAt(block.start)}: imports not in order');
			for (item in redundant)
				Sys.println('$path:${file.lineAt(item.start)}: argument "${item.name}: ${item.name}" is "${item.name}:"');
			for (call in emptied)
				Sys.println('$path:${file.lineAt(call.start)}: "resize(0)" empties the array; it is written "truncate(0)"');
			for (item in booleans)
				Sys.println('$path:${file.lineAt(item.start)}: ${item.message}');
			for (item in initializers)
				Sys.println('$path:${file.lineAt(item.start)}: "${item.name}" has ${item.count} field assignments after new; write an object initializer');
			for (shared in statics)
				Sys.println('$path:${file.lineAt(shared.start)}: static ${shared.kind} ${shared.name} can keep state from one job '
					+ 'for the next: move it into an object the job owns, or say why it may be shared with '
					+ '@:processWide("reason") or @:threadScoped("reason")');
			for (prop in legacyProperties)
				Sys.println('$path:${file.lineAt(prop.start)}: legacy property "${prop.name}(${prop.read}, ${prop.write})"; ${prop.suggestion}');
			for (item in redundantNews)
				Sys.println('$path:${file.lineAt(item.start)}: redundant "new" before "${item.typeName}"; omit "new"');
			for (item in escapingMetas)
				Sys.println('$path:${file.lineAt(item.start)}: "@:escaping" on parameter "${item.paramName}" is written "escaping"');
			for (item in objectInitShorthands)
				Sys.println('$path:${file.lineAt(item.start)}: object initializer field "${item.field} = ${item.field}" is written "${item.field}"');
			for (item in constructorParams)
				Sys.println('$path:${file.lineAt(item.start)}: field "${item.field}" assigned in constructor can be a constructor parameter "${item.suggestion}"');
			for (item in singleArmSwitches)
				Sys.println('$path:${file.lineAt(item.start)}: single-arm switch can be written "if (${item.subject} is ${item.pattern})"');
			for (item in resultTrySwitches)
				Sys.println('$path:${file.lineAt(item.start)}: Result propagation switch can be written "${item.replacement}"');
			for (candidate in finals)
				Sys.println('$path:${file.lineAt(candidate.start)}: '
					+ (candidate.names.length == 1
					? 'local "${candidate.names[0]}" is never reassigned; declare it final'
					: 'locals ${[for (name in candidate.names) '"$name"'].join(", ")} are never reassigned; declare them final'));
			for (shadow in shadows)
				Sys.println('$path:${file.lineAt(shadow.start)}: ${shadow.what} "${shadow.name}" shadows the ${shadow.outerWhat} '
					+ 'declared on line ${file.lineAt(shadow.outerStart)}');
			for (lambda in lambdas)
				Sys.println('$path:${file.lineAt(lambda.start)}: lambda "function(...)" is written "(...) -> ..."'
					+ (lambda.proven ? ""
					: "; it ends in an expression an arrow would return, so --fix converts it where its types show that changes nothing"));
			if (fix) {
				var config = projects.forFile(path),
					wasFormatted = Formatter.format(source, config) == source,
					edits = new SourceEdits(file);
				for (item in redundant)
					edits.replace(item.removeStart, item.removeEnd, "");
				for (item in unused)
					edits.removeStatement(item.start, item.end);
				for (call in emptied)
					edits.replace(call.start, call.end, "truncate");
				for (item in booleans)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				for (item in initializers)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				for (item in redundantNews)
					edits.replace(item.removeStart, item.removeEnd, "");
				for (item in escapingMetas)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				for (item in objectInitShorthands)
					edits.replace(item.removeStart, item.removeEnd, "");
				if (constructorParams.length > 0)
					ConstructorParamsLint.applyFixes(edits, constructorParams);
				for (item in singleArmSwitches)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				for (item in resultTrySwitches)
					edits.replace(item.replaceStart, item.replaceEnd, item.replacement);
				if (legacyProperties.length > 0 && code != null)
					LegacyPropertyLint.applyFixes(edits, code, source);
				for (candidate in finals)
					edits.replace(candidate.start, candidate.start + "var".length, "final");
				for (lambda in lambdas)
					if (lambda.proven)
						FunctionLambdas.convert(edits, lambda);
				if (lambdas.filter(lambda -> !lambda.proven).length > 0)
					typedLambdaFiles.push(path);
				var edited = edits.apply();
				// Sorted after the removal, which can join two runs or empty one.
				if (orderTokens != null)
					edited = ImportOrder.sort(edited, ImportOrder.tokens(path, edited), resolve);
				if (wasFormatted && resultTrySwitches.length == 0) {
					var formatted = Formatter.format(edited, config);
					if (formatted != null)
						edited = formatted;
				}
				File.saveContent(path, edited);
			}
		}
		// The lambdas only a type can show agree, once the edits above are written and the files read again.
		var typedStatus = typedLambdaFiles.length > 0
			&& typedRules != null ? typedRules("function-lambda", typedLambdaFiles, true) : 0;
		return found > 0 && !fix ? 1 : typedStatus;
	}

	/**
	 * The rules a file turns off for itself, each with a line `// @lint:off RULE`, which may go on to say why (`: ...`): a test
	 * whose subject is the form a rule rewrites (a `function` lambda, say) keeps it. Only the syntax rules read it.
	 */
	static function rulesOff(source:String):Map<String, Bool> {
		var off:Map<String, Bool> = [];
		if (source.indexOf("@lint:off") < 0)
			return off;
		for (line in source.split("\n")) {
			var text = StringTools.trim(line);
			if (StringTools.startsWith(text, "//")) {
				text = StringTools.trim(text.substr(2));
				if (StringTools.startsWith(text, "@lint:off ")) {
					var rule = StringTools.trim(text.substr("@lint:off ".length)), end = 0;
					while (end < rule.length && rule.charAt(end) != " " && rule.charAt(end) != ":")
						end++;
					off.set(rule.substr(0, end), true);
				}
			}
		}
		return off;
	}

	static function pinWireIds(path:String, name:String):Void {
		var file = new SourceFile(path, File.getContent(path)),
			tokens = new Lexer(file).tokenize(),
			program = new Parser(tokens).parseProgram();
		var members:Array<{offset:Int, metadata:Array<AstMetadata>}> = [];
		var metadata:Array<AstMetadata> = [], start = -1, service = false;
		for (declaration in program.interfaces)
			if (declaration.name == name) {
				compiler.syntax.RpcServiceDeclaration.validate(declaration, (message, _) -> {
					throw new InternalError(message);
				});
				start = declaration.span.start;
				service = true;
				for (method in declaration.methods)
					members.push({offset: method.span.start, metadata: method.metadata ?? []});
			}
		for (record in program.classes)
			if (record.name == name && record.typeParameters.length == 0 && record.base == null
				&& record.isExtern != true) {
				start = record.span.start;
				metadata = record.metadata;
				for (field in record.fields)
					if (!field.isStatic)
						members.push({offset: (field.declarationSpan ?? field.span).start, metadata: field.metadata});
			}
		for (declaration in program.enums)
			if (declaration.name == name && declaration.typeParameters.length == 0) {
				start = declaration.span.start;
				metadata = declaration.metadata;
				for (constructor in declaration.cases)
					members.push({offset: constructor.span.start, metadata: constructor.metadata});
			}
		for (alias in program.aliases)
			if (alias.name == name && alias.typeParameters.length == 0)
				switch alias.type {
					case AnonymousType(fields):
						start = alias.span.start;
						metadata = alias.metadata;
						for (field in fields)
							members.push({offset: field.span.start, metadata: field.metadata});
					default:
				}
		if (start < 0 || members.length == 0)
			throw new InternalError('Type "$name" must be a nonempty concrete record, enum, or RPC service interface declared in "$path"');

		var numbered = 0;
		for (member in members)
			for (annotation in member.metadata)
				if (annotation.name == "id") {
					numbered++;
					break;
				}
		if (numbered != 0 && numbered != members.length)
			throw new InternalError('Type "$name" mixes named and numbered members');

		var edits:Map<Int, String> = [], marked = service;
		for (annotation in metadata)
			if (annotation.name == "wire")
				marked = true;
		if (!marked) {
			for (index in 0...tokens.length)
				if (tokens[index].offset == start) {
					var declaration = index;
					while (declaration > 0 && switch tokens[declaration - 1].kind {
						case Private | Public: true;
						default: false;
					})
						declaration--;
					edits.set(tokens[declaration].offset, "@:wire ");
					break;
				}
		}
		if (numbered == 0) {
			var index = 0;
			for (memberIndex in 0...members.length) {
				while (tokens[index].offset < members[memberIndex].offset)
					index++;
				var field = index;
				while (field > 0 && switch tokens[field - 1].kind {
					case Question | Final | Var | Function | Public | Private | Inline | Static: true;
					default: false;
				})
					field--;
				edits.set(tokens[field].offset, '@:id(${memberIndex + 1}) ');
			}
		}
		var offsets = [for (offset in edits.keys()) offset];
		if (offsets.length == 0)
			return;
		offsets.sort(Reflect.compare);
		var result = new StringBuf(), cursor = 0;
		for (offset in offsets) {
			result.add(file.slice(cursor, offset));
			result.add(edits.get(offset));
			cursor = offset;
		}
		result.add(file.slice(cursor, file.bytes.length));
		var edited = result.toString(), config = new ProjectFormat().forFile(path);
		if (Formatter.format(file.text, config) == file.text)
			edited = Formatter.format(edited, config) ?? edited;
		File.saveContent(path, edited);
	}

	/** The roots `path` resolves against: its package root, its project's source roots, then the shared ones. */
	function rootsFor(path:String, source:String):Array<LintRoot> {
		var roots:Array<LintRoot> = [],
			root = ModulePath.packageRoot(Path.directory(path), ModulePath.declaredPackage(source)),
			manifest = nearestManifest(path);
		if (root != null)
			roots.push({path: root, packagePrefix: null});
		if (manifest != null)
			for (projectRoot in manifestRoots(manifest, []))
				addTo(roots, projectRoot);
		for (shared in sharedRoots)
			addTo(roots, shared);
		return roots;
	}

	/** The manifest (haxeon.toml) in the file's directory or the nearest one above it. */
	public static function nearestManifest(path:String):Null<String> {
		var directory = Path.directory(FileSystem.absolutePath(path));
		while (true) {
			var manifest = PackageManifest.find(directory);
			if (manifest != null)
				return manifest;
			var parent = Path.directory(directory);
			if (parent == directory || parent == "")
				return null;
			directory = parent;
		}
	}

	/** A manifest's source roots and, through its path dependencies, theirs. `visiting` stops a dependency cycle. */
	function manifestRoots(manifest:String, visiting:Array<String>):Array<LintRoot> {
		var key = FileSystem.absolutePath(manifest), cached = projectRoots.get(key);
		if (cached != null)
			return cached;
		if (visiting.indexOf(key) >= 0)
			return [];
		visiting.push(key);
		var roots:Array<LintRoot> = [], directory = Path.directory(key), raw:Dynamic = null;
		try
			raw = PackageManifest.decode(key, File.getContent(key))
		catch (_:haxe.Exception) {}
		if (raw != null) {
			var sourceRoots:Null<Array<String>> = raw.sourceRoots;
			var unscoped:Array<String> = (raw.unscopedSourceRoots is Array) ? cast raw.unscopedSourceRoots : [];
			var rootPackage:Null<String> = (raw.rootPackage is String) && (cast raw.rootPackage:String).length > 0
				? cast raw.rootPackage : null;
			for (sourceRoot in sourceRoots ?? ["src"]) {
				var prefix = rootPackage != null && unscoped.indexOf(sourceRoot) < 0 ? rootPackage : null;
				addTo(roots, {path: Path.join([directory, sourceRoot]), packagePrefix: prefix});
			}
			var dependencies:Dynamic = raw.dependencies;
			if (dependencies != null)
				for (name in Reflect.fields(dependencies)) {
					var dependency:Dynamic = Reflect.field(dependencies, name);
					var location:Null<String> = dependency == null ? null : dependency.path;
					if (location != null) {
						var dependencyManifest = PackageManifest.find(Path.isAbsolute(location) ? location : Path.join([
							directory,
							location
						]));
						if (dependencyManifest != null)
							for (root in manifestRoots(dependencyManifest, visiting))
								addTo(roots, root);
					}
				}
		}
		projectRoots.set(key, roots);
		return roots;
	}

	static function addTo(roots:Array<LintRoot>, root:LintRoot):Void {
		for (existing in roots)
			if (existing.path == root.path && existing.packagePrefix == root.packagePrefix)
				return;
		roots.push(root);
	}

	/** The module an import names: the longest prefix of the path that is a source file, and the type after it. */
	function resolve(roots:Array<LintRoot>, importPath:String):Null<ImportTarget> {
		var parts = importPath.split("."), count = parts.length;
		while (count > 0) {
			var module = parts.slice(0, count).join("/") + ".hx";
			for (root in roots) {
				var base = root.path == "" ? "." : root.path;
				var program = load(Path.join([base, module]));
				if (program == null && root.packagePrefix != null) {
					var prefixParts = root.packagePrefix.split(".");
					if (count > prefixParts.length && startsWithSegments(parts, prefixParts)) {
						var stripped = parts.slice(prefixParts.length, count).join("/") + ".hx";
						program = load(Path.join([base, stripped]));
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

	function load(path:String):Null<AstProgram> {
		if (programs.exists(path))
			return programs.get(path);
		var program:Null<AstProgram> = null;
		if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
			try
				program = new Parser(new Lexer(new SourceFile(path, File.getContent(path))).tokenize()).parseProgram()
			catch (_:haxe.Exception) {}
		programs.set(path, program);
		return program;
	}
}
