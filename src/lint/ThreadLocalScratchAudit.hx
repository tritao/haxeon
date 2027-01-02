package lint;

import compiler.core.Paths;
import compiler.formatter.FormatToken;
import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.syntax.Token.TokenKind;
import platform.HostFiles;
import workspace.SourceFiles;

/** Summary of auditing every `ThreadLocal` / `Tls` declaration under a compiler source root. */
typedef ThreadLocalAuditResult = {
	final totalDeclarations:Int;
	final registeredScratchCount:Int;
	final threadScopedCount:Int;
	final boundedImmutableCount:Int;
	final errors:Array<String>;
}

private typedef ThreadLocalDecl = {
	final file:String;
	final packageName:String;
	final moduleName:String;
	final className:String;
	final fieldName:String;
	final id:String;
	final shortId:String;
	final line:Int;
	final hasThreadScoped:Bool;
	final hasProcessWide:Bool;
}

private typedef MethodSpan = {
	final className:String;
	final methodName:String;
	final start:Int;
	final end:Int;
}

private typedef CallRef = {
	final target:String;
	final method:String;
}

private typedef ParsedModule = {
	final file:String;
	final text:String;
	final code:Array<FormatToken>;
	final packageName:String;
	final imports:Map<String, String>;
	final methods:Array<MethodSpan>;
}

/**
 * Programmatically audits every `ThreadLocal` (and `Tls`) declaration under `src/compiler/` against
 * `CompilerThreadScratch` and `IrThreadScratch`.
 *
 * Every static or module-level `ThreadLocal` / `Tls` in `src/compiler/` must be one of:
 * 1. Provably cleared (`<field>.value = null`) by a release method reachable from
 *    `CompilerThreadScratch.releaseAll()` (including via `IrThreadScratch.release()`), OR
 * 2. Explicitly annotated with `@:threadScoped("reason")` for an active scope-bracketed TLS binding
 *    (and NOT cleared by `CompilerThreadScratch.releaseAll()`), OR
 * 3. Listed in `CompilerThreadScratch.BOUNDED_IMMUTABLE_TABLES` and annotated with `@:processWide("reason")`
 *    for a genuinely tiny, constant-bounded immutable lookup table.
 *
 * Also checks that `CompilerThreadScratch.releaseAll()` delegates to `IrThreadScratch.release()`, that every
 * registered release method actually clears at least one `ThreadLocal`, and that `BOUNDED_IMMUTABLE_TABLES`
 * has no stale entries.
 */
class ThreadLocalScratchAudit {
	static final MODIFIERS:std.collections.ReadonlyArray<String> = ["override", "dynamic", "macro", "extern"];

	/** Runs the audit on `compilerRoot` (e.g. `"src/compiler"`) and returns the list of error messages. */
	public static function check(compilerRoot:String):Array<String>
		return audit(compilerRoot).errors;

	/** Runs the audit on `compilerRoot` and returns both summary counts and any errors. */
	public static function audit(compilerRoot:String):ThreadLocalAuditResult {
		var errors:Array<String> = [];
		var compilerScratchPath = Paths.join([compilerRoot, "driver", "CompilerThreadScratch.hx"]);
		var frontendScratchPath = Paths.join([compilerRoot, "compilation", "FrontendThreadScratch.hx"]);
		var irScratchPath = Paths.join([compilerRoot, "ir", "IrThreadScratch.hx"]);

		if (!HostFiles.exists(compilerScratchPath)) {
			errors.push('Missing coordinator file: $compilerScratchPath');
			return {
				totalDeclarations: 0,
				registeredScratchCount: 0,
				threadScopedCount: 0,
				boundedImmutableCount: 0,
				errors: errors
			};
		}
		if (!HostFiles.exists(frontendScratchPath)) {
			errors.push('Missing frontend coordinator file: $frontendScratchPath');
			return {
				totalDeclarations: 0,
				registeredScratchCount: 0,
				threadScopedCount: 0,
				boundedImmutableCount: 0,
				errors: errors
			};
		}
		if (!HostFiles.exists(irScratchPath)) {
			errors.push('Missing IR coordinator file: $irScratchPath');
			return {
				totalDeclarations: 0,
				registeredScratchCount: 0,
				threadScopedCount: 0,
				boundedImmutableCount: 0,
				errors: errors
			};
		}

		var cache:Map<String, ParsedModule> = [];
		var compilerScratch = parseModule(compilerScratchPath, cache);
		var frontendScratch = parseModule(frontendScratchPath, cache);
		var irScratch = parseModule(irScratchPath, cache);

		var boundedEntries = extractBoundedImmutableTables(compilerScratch.code);
		var boundedSet:Map<String, Bool> = [];
		for (entry in boundedEntries)
			boundedSet.set(entry, true);

		var compilerCalls = collectCoordinatorCalls(compilerScratch, "CompilerThreadScratch", "releaseAll");
		var callsFrontendRelease = false;
		var callsIrRelease = false;
		var releaseCalls:Array<CallRef> = [];
		for (call in compilerCalls) {
			if (call.target == "compiler.compilation.FrontendThreadScratch" && call.method == "release")
				callsFrontendRelease = true;
			else if (call.target == "compiler.ir.IrThreadScratch" && call.method == "release")
				callsIrRelease = true;
			else
				releaseCalls.push(call);
		}
		if (!callsFrontendRelease)
			errors.push("CompilerThreadScratch.releaseAll() must delegate to FrontendThreadScratch.release()");
		else
			for (call in collectCoordinatorCalls(frontendScratch, "FrontendThreadScratch", "release"))
				releaseCalls.push(call);
		if (!callsIrRelease)
			errors.push("CompilerThreadScratch.releaseAll() must delegate to IrThreadScratch.release()");
		else
			for (call in collectCoordinatorCalls(irScratch, "IrThreadScratch", "release"))
				releaseCalls.push(call);

		var clearedFields:Map<String, Bool> = [];
		for (call in releaseCalls) {
			var resolved = resolveTarget(compilerRoot, call.target);
			if (resolved == null) {
				errors.push('Registered scratch release "${call.target}.${call.method}()" does not resolve to a file under $compilerRoot');
				continue;
			}
			var module = parseModule(resolved.file, cache);
			var clearedHere = collectClearedThreadLocals(module, resolved.className, call.method);
			if (clearedHere == null) {
				errors.push('Registered scratch release "${call.target}.${call.method}()" not found in ${resolved.file}');
				continue;
			}
			if (clearedHere.length == 0) {
				errors.push('Registered scratch release "${call.target}.${call.method}()" in ${resolved.file} does not clear any ThreadLocal (.value = null)');
				continue;
			}
			for (cleared in clearedHere)
				clearedFields.set(fieldKey(resolved.file, cleared.className, cleared.fieldName), true);
		}

		var declarations:Array<ThreadLocalDecl> = [];
		for (file in SourceFiles.expand([compilerRoot])) {
			var text = HostFiles.readText(file);
			if (!text.contains("ThreadLocal") && !text.contains("Tls"))
				continue;
			var module = parseModule(file, cache, text);
			for (decl in findThreadLocals(module))
				declarations.push(decl);
		}

		var registeredCount = 0;
		var threadScopedCount = 0;
		var boundedCount = 0;
		var matchedBounded:Map<String, Bool> = [];

		for (decl in declarations) {
			var isCleared = clearedFields.exists(fieldKey(decl.file, decl.className, decl.fieldName));
			var boundedKey = boundedSet.exists(decl.id)
				? decl.id : (boundedSet.exists(decl.shortId) ? decl.shortId : null);
			if (isCleared) {
				if (decl.hasThreadScoped) {
					errors.push('ThreadLocal "${decl.id}" (${decl.file}:${decl.line}) is annotated @:threadScoped '
						+ '(active scope-bracketed TLS) but is cleared by CompilerThreadScratch.releaseAll(): '
						+ 'remove it from scratch release, or change its annotation to @:processWide("reason") '
						+ 'if it is reusable scratch');
				} else {
					registeredCount++;
				}
			} else if (decl.hasThreadScoped) {
				threadScopedCount++;
			} else if (boundedKey != null) {
				if (!decl.hasProcessWide) {
					errors.push('ThreadLocal "${decl.id}" (${decl.file}:${decl.line}) is listed in '
						+ 'CompilerThreadScratch.BOUNDED_IMMUTABLE_TABLES but is missing @:processWide("reason")');
				} else {
					boundedCount++;
					matchedBounded.set(boundedKey, true);
				}
			} else {
				errors.push('Unregistered ThreadLocal "${decl.id}" (${decl.file}:${decl.line}): '
					+ 'register its release method in CompilerThreadScratch (or IrThreadScratch for compiler.ir.*), '
					+ 'annotate with @:threadScoped("reason") if it is an active scope-bracketed TLS binding, '
					+ 'or list it in CompilerThreadScratch.BOUNDED_IMMUTABLE_TABLES with @:processWide("reason") '
					+ 'if it is a tiny bounded immutable lookup table');
			}
		}

		for (entry in boundedEntries)
			if (!matchedBounded.exists(entry))
				errors.push('Stale entry "$entry" in CompilerThreadScratch.BOUNDED_IMMUTABLE_TABLES does not match '
					+ 'any non-released ThreadLocal under $compilerRoot');

		return {
			totalDeclarations: declarations.length,
			registeredScratchCount: registeredCount,
			threadScopedCount: threadScopedCount,
			boundedImmutableCount: boundedCount,
			errors: errors
		};
	}

	static function fieldKey(file:String, className:String, fieldName:String):String
		return normalizePath(file) + "::" + className + "." + fieldName;

	static function normalizePath(path:String):String
		return path.replace("\\", "/");

	static function parseModule(file:String, cache:Map<String, ParsedModule>, ?preloadedText:String):ParsedModule {
		var key = normalizePath(file);
		var existing = cache.get(key);
		if (existing != null)
			return existing;
		var text = preloadedText ?? HostFiles.readText(file);
		var code = FormatTokenTools.code(file, text);
		var packageName = parsePackage(code);
		var imports = parseImports(code);
		var methods = parseStaticMethods(code, moduleNameOf(file));
		var parsed:ParsedModule = {
			file: file,
			text: text,
			code: code,
			packageName: packageName,
			imports: imports,
			methods: methods
		};
		cache.set(key, parsed);
		return parsed;
	}

	static function moduleNameOf(file:String):String {
		var parts = normalizePath(file).split("/");
		var base = parts[parts.length - 1];
		return base.endsWith(".hx") ? base.removeSuffix(".hx") : base;
	}

	static function parsePackage(code:Array<FormatToken>):String {
		var index = 0;
		while (index < code.length) {
			if (is(code[index], TokenKind.Package)) {
				var parts:Array<String> = [];
				var at = index + 1;
				while (at < code.length && !is(code[at], TokenKind.Semicolon)) {
					if (is(code[at], TokenKind.Identifier))
						parts.push(code[at].text);
					at++;
				}
				return parts.join(".");
			}
			index++;
		}
		return "";
	}

	static function parseImports(code:Array<FormatToken>):Map<String, String> {
		var imports:Map<String, String> = [];
		var index = 0;
		while (index < code.length) {
			if (is(code[index], TokenKind.Import)) {
				var parts:Array<String> = [];
				var alias:Null<String> = null;
				var at = index + 1;
				while (at < code.length && !is(code[at], TokenKind.Semicolon)) {
					if (is(code[at], TokenKind.Identifier)) {
						if (code[at].text == "as" && at + 1 < code.length && is(code[at + 1], TokenKind.Identifier)) {
							alias = code[at + 1].text;
							at += 2;
							continue;
						}
						parts.push(code[at].text);
					}
					at++;
				}
				if (parts.length > 0) {
					var full = parts.join(".");
					var shortName = alias ?? parts[parts.length - 1];
					imports.set(shortName, full);
				}
				index = at;
			}
			index++;
		}
		return imports;
	}

	static function parseStaticMethods(code:Array<FormatToken>, moduleName:String):Array<MethodSpan> {
		var methods:Array<MethodSpan> = [];
		var depth = 0;
		var currentClass = moduleName;
		var pendingTypeName:Null<String> = null;
		var index = 0;
		while (index < code.length) {
			var kind = FormatTokenTools.codeKind(code[index]);
			if (depth == 0 && isTypeKeyword(code[index]) && index + 1 < code.length
				&& is(code[index + 1], TokenKind.Identifier)) {
				pendingTypeName = code[index + 1].text;
			} else if (kind == TokenKind.LeftBrace) {
				if (depth == 0 && pendingTypeName != null) {
					currentClass = pendingTypeName;
					pendingTypeName = null;
				}
				depth++;
			} else if (kind == TokenKind.RightBrace) {
				depth--;
				if (depth == 0)
					currentClass = moduleName;
			} else if (kind == TokenKind.Function && index + 1 < code.length
				&& is(code[index + 1], TokenKind.Identifier)) {
				var modifiers = modifiersBefore(code, index);
				if (modifiers.isStatic || depth == 0) {
					var methodName = code[index + 1].text;
					var body = functionBodyRange(code, index + 2);
					if (body != null) {
						methods.push({
							className: depth == 0 ? moduleName : currentClass,
							methodName: methodName,
							start: body.start,
							end: body.end
						});
					}
				}
			}
			index++;
		}
		return methods;
	}

	static function functionBodyRange(code:Array<FormatToken>, afterName:Int):Null<{start:Int, end:Int}> {
		var at = afterName;
		// Optional type parameters `<T, ...>`
		if (at < code.length && is(code[at], TokenKind.Less)) {
			var angle = 0;
			while (at < code.length) {
				if (is(code[at], TokenKind.Less))
					angle++;
				else if (is(code[at], TokenKind.Greater) && --angle == 0) {
					at++;
					break;
				}
				at++;
			}
		}
		if (at >= code.length || !is(code[at], TokenKind.LeftParen))
			return null;
		at = matchingClose(code, at, TokenKind.LeftParen, TokenKind.RightParen) + 1;
		// Optional return type `: Type`
		if (at < code.length && is(code[at], TokenKind.Colon)) {
			at++;
			var nesting = 0;
			while (at < code.length) {
				var k = FormatTokenTools.codeKind(code[at]);
				if (nesting == 0 && (k == TokenKind.LeftBrace || k == TokenKind.Semicolon))
					break;
				if (k == TokenKind.Less || k == TokenKind.LeftParen || k == TokenKind.LeftBrace)
					nesting++;
				else if (k == TokenKind.Greater || k == TokenKind.RightParen || k == TokenKind.RightBrace) {
					nesting--;
					if (nesting == 0 && k == TokenKind.RightBrace) {
						// Return type was an anonymous struct `{...}`; the body starts after it.
						at++;
						break;
					}
				}
				// Single-expression body after simple return type (e.g. `:Void expr;`):
				// stop once we finish the return type identifier chain and see something that starts an expression.
				if (nesting == 0 && k != TokenKind.Identifier && k != TokenKind.Dot && k != TokenKind.Void
					&& k != TokenKind.TypeInt && k != TokenKind.TypeBool && k != TokenKind.TypeFloat
					&& k != TokenKind.TypeString && k != TokenKind.Arrow && k != TokenKind.Question)
					break;
				if (nesting == 0 && at > afterName && isTypeAtom(code[at]) && at + 1 < code.length
					&& isExpressionStartAfterType(code[at + 1])) {
					at++;
					break;
				}
				at++;
			}
		}
		if (at >= code.length || is(code[at], TokenKind.Semicolon))
			return null;
		if (is(code[at], TokenKind.LeftBrace)) {
			var close = matchingClose(code, at, TokenKind.LeftBrace, TokenKind.RightBrace);
			return {start: at + 1, end: close};
		}
		// Single-expression body ending at top-level `;`
		var start = at;
		var nesting = 0;
		while (at < code.length) {
			var k = FormatTokenTools.codeKind(code[at]);
			if (nesting == 0 && k == TokenKind.Semicolon)
				return {start: start, end: at};
			if (k == TokenKind.LeftBrace || k == TokenKind.LeftParen || k == TokenKind.LeftBracket)
				nesting++;
			else if (k == TokenKind.RightBrace || k == TokenKind.RightParen || k == TokenKind.RightBracket)
				nesting--;
			at++;
		}
		return {start: start, end: code.length};
	}

	static function isTypeAtom(token:FormatToken):Bool {
		var k = FormatTokenTools.codeKind(token);
		return k == TokenKind.Identifier || k == TokenKind.Void || k == TokenKind.TypeInt || k == TokenKind.TypeBool
			|| k == TokenKind.TypeFloat || k == TokenKind.TypeString || k == TokenKind.Greater
			|| k == TokenKind.RightParen;
	}

	static function isExpressionStartAfterType(token:FormatToken):Bool {
		var k = FormatTokenTools.codeKind(token);
		return k == TokenKind.Identifier || k == TokenKind.Return || k == TokenKind.If || k == TokenKind.Switch
			|| k == TokenKind.Throw || k == TokenKind.Try || k == TokenKind.New || k == TokenKind.This
			|| k == TokenKind.Var || k == TokenKind.Final || k == TokenKind.LeftParen || k == TokenKind.LeftBracket
			|| k == TokenKind.BoolTrue || k == TokenKind.BoolFalse || k == TokenKind.Integer
			|| k == TokenKind.Float || k == TokenKind.StringLiteral;
	}

	static function extractBoundedImmutableTables(code:Array<FormatToken>):Array<String> {
		var entries:Array<String> = [];
		for (index in 0...code.length) {
			if (is(code[index], TokenKind.Identifier) && code[index].text == "BOUNDED_IMMUTABLE_TABLES") {
				var at = index + 1;
				while (at < code.length && !is(code[at], TokenKind.Assign) && !is(code[at], TokenKind.Semicolon))
					at++;
				if (at + 1 < code.length && is(code[at], TokenKind.Assign) && is(code[at + 1], TokenKind.LeftBracket)) {
					var close = matchingClose(code, at + 1, TokenKind.LeftBracket, TokenKind.RightBracket);
					for (i in at + 2...close)
						if (is(code[i], TokenKind.StringLiteral))
							entries.push(unquote(code[i].text));
				}
				break;
			}
		}
		return entries;
	}

	static function collectCoordinatorCalls(module:ParsedModule, coordinatorClass:String,
			entryMethod:String):Array<CallRef> {
		var methodsByName:Map<String, MethodSpan> = [];
		for (m in module.methods)
			if (m.className == coordinatorClass)
				methodsByName.set(m.methodName, m);
		var calls:Array<CallRef> = [];
		var visited:Map<String, Bool> = [];
		var queue:Array<String> = [entryMethod];
		while (queue.length > 0) {
			var name = queue.shift();
			if (name == null || visited.exists(name))
				continue;
			visited.set(name, true);
			var span = methodsByName.get(name);
			if (span == null)
				continue;
			var code = module.code;
			var index = span.start;
			while (index < span.end) {
				if (is(code[index], TokenKind.Identifier) && index + 1 < span.end
					&& is(code[index + 1], TokenKind.LeftParen)) {
					var prev = index > span.start ? code[index - 1] : null;
					if (prev == null || (!is(prev, TokenKind.Dot) && !is(prev, TokenKind.Function)
						&& !is(prev, TokenKind.New))) {
						var localMethod = code[index].text;
						if (methodsByName.exists(localMethod))
							queue.push(localMethod);
					} else if (is(prev, TokenKind.Dot)) {
						var methodName = code[index].text;
						var receiverParts = qualifiedChainBefore(code, index - 1, span.start);
						if (receiverParts.length > 0) {
							var resolved = resolveReceiver(receiverParts, module.packageName, module.imports);
							if (resolved == module.packageName + "." + coordinatorClass
								&& methodsByName.exists(methodName))
								queue.push(methodName);
							else
								calls.push({target: resolved, method: methodName});
						}
					}
				}
				index++;
			}
		}
		return calls;
	}

	static function qualifiedChainBefore(code:Array<FormatToken>, dotIndex:Int, minIndex:Int):Array<String> {
		var parts:Array<String> = [];
		var at = dotIndex - 1;
		while (at >= minIndex && is(code[at], TokenKind.Identifier)) {
			parts.unshift(code[at].text);
			if (at - 1 >= minIndex && is(code[at - 1], TokenKind.Dot))
				at -= 2;
			else
				break;
		}
		return parts;
	}

	static function resolveReceiver(parts:Array<String>, packageName:String, imports:Map<String, String>):String {
		if (parts.length == 1) {
			var imported = imports.get(parts[0]);
			return imported ?? (packageName.isEmpty() ? parts[0] : packageName + "." + parts[0]);
		}
		var firstImport = imports.get(parts[0]);
		if (firstImport != null) {
			var rest = parts.slice(1);
			return firstImport + "." + rest.join(".");
		}
		return parts.join(".");
	}

	static function resolveTarget(compilerRoot:String, qualifiedTarget:String):Null<{file:String, className:String}> {
		var relative = qualifiedTarget.startsWith("compiler.")
			? qualifiedTarget.removePrefix("compiler.") : qualifiedTarget;
		var parts = relative.split(".");
		if (parts.length == 0)
			return null;
		// Direct module: `compiler.ir.IrBody` -> `<root>/ir/IrBody.hx`, class `IrBody`.
		var direct = Paths.join([compilerRoot].concat(parts.slice(0, parts.length - 1)).concat([
			parts[parts.length - 1] + ".hx"
		]));
		if (HostFiles.exists(direct))
			return {file: direct, className: parts[parts.length - 1]};
		// Module subtype: `compiler.ir.IrSsaVariables.IrBuilderScratch` -> `<root>/ir/IrSsaVariables.hx`, class `IrBuilderScratch`.
		if (parts.length >= 2) {
			var subtypeFile = Paths.join([compilerRoot].concat(parts.slice(0, parts.length - 2)).concat([
				parts[parts.length - 2] + ".hx"
			]));
			if (HostFiles.exists(subtypeFile))
				return {file: subtypeFile, className: parts[parts.length - 1]};
		}
		return null;
	}

	/**
	 * Follows `entryClass.entryMethod` (and any same-file static helper calls) to find every
	 * `<field>.value = null` or `<Owner>.<field>.value = null` it performs. Returns null if the entry method does not exist.
	 */
	static function collectClearedThreadLocals(module:ParsedModule, entryClass:String,
			entryMethod:String):Null<Array<{
				className:String,
				fieldName:String
			}>> {
		var byKey:Map<String, MethodSpan> = [];
		for (m in module.methods)
			byKey.set(m.className + "." + m.methodName, m);
		var entryKey = entryClass + "." + entryMethod;
		if (!byKey.exists(entryKey))
			return null;

		var cleared:Array<{className:String, fieldName:String}> = [];
		var seenCleared:Map<String, Bool> = [];
		var visited:Map<String, Bool> = [];
		var queue:Array<String> = [entryKey];

		while (queue.length > 0) {
			var key = queue.shift();
			if (key == null || visited.exists(key))
				continue;
			visited.set(key, true);
			var span = byKey.get(key);
			if (span == null)
				continue;
			var code = module.code;
			var i = span.start;
			while (i < span.end) {
				// Pattern: `[Owner .] field . value = null`
				if (i + 4 < span.end
					&& is(code[i], TokenKind.Identifier)
					&& is(code[i + 1], TokenKind.Dot)
					&& is(code[i + 2], TokenKind.Identifier)
					&& code[i + 2].text == "value"
					&& is(code[i + 3], TokenKind.Assign)
					&& is(code[i + 4], TokenKind.Identifier)
					&& code[i + 4].text == "null") {
					var fieldName = code[i].text;
					var ownerClass = span.className;
					if (i - 2 >= span.start && is(code[i - 1], TokenKind.Dot) && is(code[i - 2], TokenKind.Identifier))
						ownerClass = code[i - 2].text;
					var ck = ownerClass + "." + fieldName;
					if (!seenCleared.exists(ck)) {
						seenCleared.set(ck, true);
						cleared.push({className: ownerClass, fieldName: fieldName});
					}
				}
				// Same-file static helper call: `helper()` or `OtherClass.helper()`
				if (is(code[i], TokenKind.Identifier) && i + 1 < span.end && is(code[i + 1], TokenKind.LeftParen)) {
					var fnName = code[i].text;
					if (i - 2 >= span.start && is(code[i - 1], TokenKind.Dot) && is(code[i - 2], TokenKind.Identifier))
						{
						var targetKey = code[i - 2].text + "." + fnName;
						if (byKey.exists(targetKey))
							queue.push(targetKey);
					} else if (i == span.start || (!is(code[i - 1], TokenKind.Dot) && !is(code[i - 1], TokenKind.New)))
						{
						var localKey = span.className + "." + fnName;
						if (byKey.exists(localKey))
							queue.push(localKey);
					}
				}
				i++;
			}
		}
		return cleared;
	}

	static function findThreadLocals(module:ParsedModule):Array<ThreadLocalDecl> {
		var found:Array<ThreadLocalDecl> = [];
		var code = module.code;
		var moduleName = moduleNameOf(module.file);
		var depth = 0;
		var currentClass = moduleName;
		var pendingTypeName:Null<String> = null;
		for (index in 0...code.length) {
			var kind = FormatTokenTools.codeKind(code[index]);
			if (depth == 0 && isTypeKeyword(code[index]) && index + 1 < code.length
				&& is(code[index + 1], TokenKind.Identifier)) {
				pendingTypeName = code[index + 1].text;
			} else if (kind == TokenKind.LeftBrace) {
				if (depth == 0 && pendingTypeName != null) {
					currentClass = pendingTypeName;
					pendingTypeName = null;
				}
				depth++;
			} else if (kind == TokenKind.RightBrace) {
				depth--;
				if (depth == 0)
					currentClass = moduleName;
			} else if ((kind == TokenKind.Var || kind == TokenKind.Final) && index + 1 < code.length
				&& is(code[index + 1], TokenKind.Identifier)) {
				var declInfo = modifiersBefore(code, index);
				if (declInfo.isInline || (!declInfo.isStatic && depth != 0))
					continue;
				if (!declaresThreadLocal(code, index + 2))
					continue;
				var fieldName = code[index + 1].text;
				var owner = depth == 0 ? moduleName : currentClass;
				var prefix = module.packageName.isEmpty() ? "" : module.packageName + ".";
				var id = owner == moduleName
					? prefix + owner + "." + fieldName : prefix + moduleName + "." + owner + "." + fieldName;
				var shortId = prefix + owner + "." + fieldName;
				found.push({
					file: module.file,
					packageName: module.packageName,
					moduleName: moduleName,
					className: owner,
					fieldName: fieldName,
					id: id,
					shortId: shortId,
					line: lineAt(module.text, code[index + 1].start),
					hasThreadScoped: declInfo.hasThreadScoped,
					hasProcessWide: declInfo.hasProcessWide
				});
			}
		}
		return found;
	}

	/** Whether the declaration whose field name ends before `index` has type or initializer `ThreadLocal` or `Tls`. */
	static function declaresThreadLocal(code:Array<FormatToken>, index:Int):Bool {
		var at = index;
		// Optional property accessors `(default, null)`
		if (at < code.length && is(code[at], TokenKind.LeftParen))
			at = matchingClose(code, at, TokenKind.LeftParen, TokenKind.RightParen) + 1;
		// Optional type annotation `: [pkg.]ThreadLocal<...>`
		if (at < code.length && is(code[at], TokenKind.Colon)) {
			at++;
			var typeName = "";
			var angle = 0;
			var paren = 0;
			while (at < code.length) {
				var k = FormatTokenTools.codeKind(code[at]);
				if (angle == 0 && paren == 0 && (k == TokenKind.Assign || k == TokenKind.Semicolon))
					break;
				if (angle == 0 && paren == 0 && k == TokenKind.Identifier)
					typeName = code[at].text;
				if (k == TokenKind.Less)
					angle++;
				else if (k == TokenKind.Greater)
					angle--;
				else if (k == TokenKind.LeftParen)
					paren++;
				else if (k == TokenKind.RightParen)
					paren--;
				at++;
			}
			if (typeName == "ThreadLocal" || typeName == "Tls")
				return true;
		}
		// Optional initializer `= [new] [pkg.]ThreadLocal<...>()`
		if (at + 1 >= code.length || !is(code[at], TokenKind.Assign))
			return false;
		at++;
		if (at < code.length && is(code[at], TokenKind.New))
			at++;
		var ctorName = "";
		while (at < code.length && (is(code[at], TokenKind.Identifier) || is(code[at], TokenKind.Dot))) {
			if (is(code[at], TokenKind.Identifier))
				ctorName = code[at].text;
			at++;
		}
		return ctorName == "ThreadLocal" || ctorName == "Tls";
	}

	static function modifiersBefore(code:Array<FormatToken>, index:Int):{
		isStatic:Bool,
		isInline:Bool,
		hasThreadScoped:Bool,
		hasProcessWide:Bool
	} {
		var result = {
			isStatic: false,
			isInline: false,
			hasThreadScoped: false,
			hasProcessWide: false
		};
		var at = index - 1;
		while (at >= 0) {
			var token = code[at], kind = FormatTokenTools.codeKind(token);
			if (kind == TokenKind.Static)
				result.isStatic = true;
			else if (kind == TokenKind.Inline)
				result.isInline = true;
			else if (kind == TokenKind.Public || kind == TokenKind.Private
				|| (kind == TokenKind.Identifier && MODIFIERS.indexOf(token.text) >= 0)) {} else {
				var close = at, open = -1;
				if (kind == TokenKind.RightParen) {
					open = matchingOpen(code, at);
					if (open < 0)
						break;
					at = open - 1;
				}
				if (at < 0 || !is(code[at], TokenKind.Identifier))
					break;
				var name = code[at].text;
				if (at >= 1 && is(code[at - 1], TokenKind.Colon))
					at--;
				if (at < 1 || !is(code[at - 1], TokenKind.At))
					break;
				at--;
				var hasReason = open >= 0 && close == open + 2
					&& is(code[open + 1], TokenKind.StringLiteral) && code[open + 1].text.byteLength() > 2;
				if (name == "threadScoped" && hasReason)
					result.hasThreadScoped = true;
				else if (name == "processWide" && hasReason)
					result.hasProcessWide = true;
			}
			at--;
		}
		return result;
	}

	static function isTypeKeyword(token:FormatToken):Bool {
		var k = FormatTokenTools.codeKind(token);
		return k == TokenKind.Class || k == TokenKind.Struct || k == TokenKind.Enum
			|| (k == TokenKind.Identifier && token.text == "abstract");
	}

	static function unquote(literal:String):String {
		if (literal.byteLength() >= 2) {
			if (literal.startsWith("\"") && literal.endsWith("\""))
				return literal.removePrefix("\"").removeSuffix("\"");
			if (literal.startsWith("'") && literal.endsWith("'"))
				return literal.removePrefix("'").removeSuffix("'");
		}
		return literal;
	}

	static function lineAt(text:String, byteOffset:Int):Int {
		var bytes = text.utf8Bytes();
		var limit = byteOffset < bytes.length ? byteOffset : bytes.length;
		var line = 1;
		for (i in 0...limit)
			if (bytes.get(i) == "\n".code)
				line++;
		return line;
	}

	static function matchingOpen(code:Array<FormatToken>, close:Int):Int {
		var nesting = 0, at = close;
		while (at >= 0) {
			var kind = FormatTokenTools.codeKind(code[at]);
			if (kind == TokenKind.RightParen)
				nesting++;
			else if (kind == TokenKind.LeftParen && --nesting == 0)
				return at;
			at--;
		}
		return -1;
	}

	static function matchingClose(code:Array<FormatToken>, open:Int, openKind:TokenKind,
			closeKind:TokenKind):Int {
		var nesting = 0, at = open;
		while (at < code.length) {
			var kind = FormatTokenTools.codeKind(code[at]);
			if (kind == openKind)
				nesting++;
			else if (kind == closeKind && --nesting == 0)
				return at;
			at++;
		}
		return code.length;
	}

	static function is(token:FormatToken, kind:TokenKind):Bool
		return FormatTokenTools.codeKind(token) == kind;
}
