package compiler.semantic;

import compiler.syntax.Ast.AstTypeConstraint;
import compiler.core.Source.SourceSpan;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstBodyArgument;
import compiler.syntax.AstBody.AstBodyCold;
import compiler.syntax.AstBody.AstBodyLambda;
import compiler.syntax.AstBody.AstBodyBuilder;
#if haxeon
import compiler.core.AtomicSlab;
#else
import compiler.syntax.AstBody.AstByteBuffer;
import compiler.syntax.AstBody.AstIntBuffer;
#end
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

private final class CanonicalChanges {
	public var count:Int = 0;

	public inline function new() {}
}

#if haxeon
/**
 * The block a thread's patchers write in, one after another. A body's references are appended as they are found, so a block of
 * the body's own would move as it grows and keep room to spare: it is copied out once, at its exact size (`ColumnarPatcher.finish`).
 */
private final class PatchScratch {
	@:processWide("per-thread block for the canonicalizing workers to patch bodies in")
	static final threadScratch = new sys.thread.Tls<Null<PatchScratch>>();

	/** The most words kept for the next body: a larger block is freed. */
	static inline final KEEP = 65536;

	public var slab:AtomicSlab = AtomicSlab.nullSlab();
	public var words = 0;

	function new() {}

	public static function worker():PatchScratch {
		var current = threadScratch.value;
		if (current == null) {
			current = new PatchScratch();
			threadScratch.value = current;
		}
		return current;
	}

	/** Gives back a block of `size` words for the next patcher, or frees it when one is kept already or it is large. */
	public function give(block:AtomicSlab, size:Int):Void {
		if (!slab.isNull() || size > KEEP)
			block.free();
		else {
			slab = block;
			words = size;
		}
	}
}
#end

/**
 * Copy-on-write patcher for columnar `AstBody` canonicalization.
 * Shares `spans`, `floats`, and unchanged cold tables with the source body, cloning `bytes`/`ints`/`strings`/`types`
 * lazily on the first actual canonicalization change.
 */
private final class ColumnarPatcher {
	public final body:AstBody;
	#if haxeon
	var slab:AtomicSlab = AtomicSlab.nullSlab();
	var slabIntsEnd:Int = 0;
	var slabIntCap:Int = 0;
	#else
	public var bytes:Null<AstByteBuffer> = null;
	public var ints:Null<AstIntBuffer> = null;
	#end
	public var strings:Null<Array<String>> = null;
	public var types:Null<Array<compiler.syntax.Ast.AstType>> = null;
	public var lambdas:Null<Array<AstBodyLambda>> = null;
	public var needsRebuild:Bool = false;

	public inline function new(body:AstBody) {
		this.body = body;
	}

	public function ensureColumns():Void {
		#if haxeon
		if (slab.isNull()) {
			var end = body.slabIntsEnd, scratch = PatchScratch.worker();
			if (scratch.words >= end && !scratch.slab.isNull()) {
				slab = scratch.slab;
				slabIntCap = scratch.words;
				scratch.slab = AtomicSlab.nullSlab();
				scratch.words = 0;
			} else {
				slabIntCap = end + (end >> 1) + 64;
				slab = AtomicSlab.alloc(slabIntCap * 4);
			}
			if (end > 0)
				slab.copyFrom(0, body.columns(), 0, end * 4);
			slabIntsEnd = end;
		}
		#else
		if (ints == null) {
			bytes = body.copyBytes();
			ints = body.copyInts();
		}
		#end
	}

	public inline function setExprKind(id:AstExprId, kind:AstExprKind):Void {
		#if haxeon
		slab.setByte(id, kind);
		#else
		var buf = bytes;
		if (buf != null)
			buf[id] = kind;
		#end
	}

	public inline function setExprInt(offset:Int, value:Int):Void {
		#if haxeon
		slab.setInt(body.intsBase + offset, value);
		#else
		var buf = ints;
		if (buf != null)
			buf[offset] = value;
		#end
	}

	public inline function setStmtInt(offset:Int, value:Int):Void {
		#if haxeon
		slab.setInt(offset, value);
		#else
		var buf = ints;
		if (buf != null)
			buf[offset] = value;
		#end
	}

	public function appendPool2(a:Int, b:Int):Int {
		ensureColumns();
		#if haxeon
		var end = slabIntsEnd;
		var needed = end + 2;
		if (needed > slabIntCap) {
			var grownCap = slabIntCap + (slabIntCap >> 2) + 8;
			if (grownCap < needed)
				grownCap = needed;
			var grown = AtomicSlab.alloc(grownCap * 4);
			grown.copyFrom(0, slab, 0, end * 4);
			slab.free();
			slab = grown;
			slabIntCap = grownCap;
		}
		slab.setInt(end, a);
		slab.setInt(end + 1, b);
		slabIntsEnd = needed;
		return end - body.poolBase;
		#else
		var outInts = ints;
		var metaOffset = outInts.length - body.poolBase;
		outInts.push(a);
		outInts.push(b);
		return metaOffset;
		#end
	}

	public function internString(s:String):Int {
		var list = strings;
		if (list == null) {
			list = body.strings.copy();
			strings = list;
		}
		var baseLen = body.strings.length;
		for (i in baseLen...list.length)
			if (list[i] == s)
				return i;
		var id = list.length;
		list.push(s);
		return id;
	}

	public function encodeReference(ref:Null<compiler.syntax.Ast.AstReference>):Int {
		if (ref == null)
			return 0;
		var written = ref.written;
		if (written == null)
			return ref.isBare ? 1 : 2;
		return 3 + (internString(written) << 1) + (ref.isBare ? 1 : 0);
	}

	public function decodeReference(code:Int):Null<compiler.syntax.Ast.AstReference> {
		if (code == 0)
			return null;
		if (code == 1)
			return compiler.syntax.Ast.AstReference.BARE;
		if (code == 2)
			return compiler.syntax.Ast.AstReference.QUALIFIED;
		var v = code - 3;
		var strs = strings != null ? strings : body.strings;
		return new compiler.syntax.Ast.AstReference((v & 1) != 0, strs[v >>> 1]);
	}

	public function patchType(index:Int, next:compiler.syntax.Ast.AstType):Void {
		ensureColumns();
		var list = types;
		if (list == null) {
			var cold = body.cold;
			if (cold == null || cold.types == null)
				return;
			list = cold.types.copy();
			types = list;
		}
		list[index] = next;
	}

	public function patchLambda(index:Int, next:AstBodyLambda):Void {
		ensureColumns();
		var list = lambdas;
		if (list == null) {
			var cold = body.cold;
			if (cold == null || cold.lambdas == null)
				return;
			list = cold.lambdas.copy();
			lambdas = list;
		}
		list[index] = next;
	}

	public inline function exprKindAt(id:AstExprId):AstExprKind {
		#if haxeon
		return !slab.isNull() ? slab.getByte(id) : body.exprKindAt(id);
		#else
		return bytes != null ? bytes[id] : body.exprKindAt(id);
		#end
	}

	public inline function exprArg0At(id:AstExprId):Int {
		#if haxeon
		return !slab.isNull() ? slab.getInt(body.intsBase + id * AstBody.EXPR_STRIDE) : body.exprArg0At(id);
		#else
		return ints != null ? ints[id * AstBody.EXPR_STRIDE] : body.exprArg0At(id);
		#end
	}

	public inline function exprArg1At(id:AstExprId):Int {
		#if haxeon
		return !slab.isNull() ? slab.getInt(body.intsBase + id * AstBody.EXPR_STRIDE + 1) : body.exprArg1At(id);
		#else
		return ints != null ? ints[id * AstBody.EXPR_STRIDE + 1] : body.exprArg1At(id);
		#end
	}

	public inline function exprAuxAt(id:AstExprId):Int {
		#if haxeon
		return !slab.isNull() ? slab.getInt(body.intsBase + id * AstBody.EXPR_STRIDE + 2) : body.exprAuxAt(id);
		#else
		return ints != null ? ints[id * AstBody.EXPR_STRIDE + 2] : body.exprAuxAt(id);
		#end
	}

	public inline function poolAt(offset:Int):Int {
		#if haxeon
		return !slab.isNull() ? slab.getInt(body.poolBase + offset) : body.poolAt(offset);
		#else
		return ints != null ? ints[body.poolBase + offset] : body.poolAt(offset);
		#end
	}

	public inline function stringAt(index:Int):String
		return strings != null ? strings[index] : body.strings[index];

	public function release():Void {
		#if haxeon
		if (!slab.isNull())
			PatchScratch.worker().give(slab, slabIntCap);
		slab = AtomicSlab.nullSlab();
		slabIntsEnd = 0;
		slabIntCap = 0;
		#else
		if (bytes != null) {
			bytes.release();
			bytes = null;
		}
		if (ints != null) {
			ints.release();
			ints = null;
		}
		#end
	}

	public function finish():AstBody {
		#if haxeon
		if (slab.isNull())
			return body;
		#else
		var outInts = ints;
		var outBytes = bytes;
		if (outInts == null || outBytes == null)
			return body;
		#end
		var origCold = body.cold;
		var nextCold:Null<AstBodyCold> = if (types == null && lambdas == null) {
			origCold;
		} else {
			new AstBodyCold(types != null ? types : (origCold == null ? null : origCold.types),
				origCold == null ? null : origCold.temporaries, origCold == null ? null : origCold.catches,
				origCold == null ? null : origCold.switchCases, origCold == null ? null : origCold.switchExprCases,
				lambdas != null ? lambdas : (origCold == null ? null : origCold.lambdas));
		};
		#if haxeon
		var outEnd = slabIntsEnd, outSlab = AtomicSlab.alloc(outEnd * 4);
		outSlab.copyFrom(0, slab, 0, outEnd * 4);
		release();
		return AstBody.fromSlab(outSlab, body.spans, body.intsBase, outEnd, body.spanCount, body.exprCount,
			body.stmtBase, body.poolBase, body.extraSpanBase, body.rootStart, body.rootCount,
			strings != null ? strings : body.strings, body.floats, nextCold);
		#else
		bytes = null;
		ints = null;
		return AstBody.fromColumns(outBytes, outInts, body.spans, body.exprCount, body.stmtBase, body.poolBase,
			body.extraSpanBase, body.rootStart, body.rootCount, strings != null ? strings : body.strings, body.floats,
			nextCold);
		#end
	}
}

/** Canonicalizes module-relative syntax into compiler-wide declaration names. */
class ModuleCanonicalizer {
	public static function canonicalFunction(fn:AstFunction, module:String, moduleLocals:LocalScope,
			?explicitName:String, ?moduleAliases:AliasTable, ?bodyBuilder:AstBodyBuilder):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases, changes = new CanonicalChanges();
		var name = explicitName != null ? explicitName : module + "." + fn.name,
			typeParameters = fn.typeParameters,
			hasTypeParameters = typeParameters != null && typeParameters.length > 0,
			functionAliases = aliases == null || !hasTypeParameters ? aliases : copyAliases(aliases);
		if (functionAliases != null && typeParameters != null)
			for (parameter in typeParameters)
				functionAliases.set(parameter, parameter);
		var typeConstraints = functionAliases == null ? fn.typeConstraints : rewriteConstraints(fn.typeConstraints,
			functionAliases, fn.typeParameters, changes),
			arguments = rewriteArguments(fn.arguments, module, locals, functionAliases, fn.typeParameters,
				changes),
			result = rewriteType(fn.result, functionAliases, fn.typeParameters, changes),
			bodyScope = bindArguments(locals, fn.arguments),
			body = canonicalizeBody(fn.body, module, bodyScope, bodyScope != locals, functionAliases,
				bodyBuilder);
		return AstFunctions.withSignatureBody(fn, name, typeConstraints, arguments, result, body);
	}

	/**
		A block's statements in order. A local binds its name from its
		declaration to the end of the block, and `bound` names (parameters,
		loop or catch variables) bind for the whole block: a bound name shadows
		any module declaration or import of the same name, so it is left for the
		typer to resolve by scope.
	 **/
	public static function canonicalBlock(statements:Array<AstStatement>, module:String,
			locals:LocalScope, ?aliases:AliasTable,
			?bound:Array<Null<String>>):Array<AstStatement> {
		if (statements.length == 0)
			return statements;
		var scope = bound == null ? locals : bindNames(locals, bound);
		return rewriteBlockWithScope(statements, module, scope, scope != locals, aliases,
			new CanonicalChanges());
	}

	static function rewriteBlock(statements:Array<AstStatement>, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstStatement> {
		if (statements.length == 0)
			return statements;
		return rewriteBlockWithScope(statements, module, locals, false, aliases, changes);
	}

	static function rewriteBlockWithScope(statements:Array<AstStatement>, module:String,
			scope:LocalScope, owned:Bool, aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstStatement> {
		var length = statements.length;
		if (length == 0)
			return statements;
		var result:Null<Array<AstStatement>> = null;
		for (i in 0...length) {
			var statement = statements[i];
			var declared = switch statement {
				case VarDeclaration(name, _, _, _, _) | ScopedDeclaration(name, _, _, _,
					_) | UninitializedDeclaration(name,
					_, _, _): name;
				case _: null;
			}
			// A local function sees itself; any other initializer sees what was in scope before it.
			var recursive = switch statement {
				case VarDeclaration(_, _, Lambda(_, _, _, _), _, _): true;
				case _: false;
			}
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			var mark = changes.count,
				next = rewriteStatement(statement, module, scope, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = statements.slice(0, i);
				result.push(next);
			}
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		return result == null ? statements : result;
	}

	/** A block expression and its value expression, which sees the block's locals. */
	static function rewriteBlockExpression(original:AstExpression, statements:Array<AstStatement>,
			value:AstExpression, span:SourceSpan, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstExpression {
		var scope = locals,
			owned = false,
			length = statements.length,
			result:Null<Array<AstStatement>> = null,
			blockMark = changes.count;
		for (i in 0...length) {
			var statement = statements[i];
			var declared = switch statement {
				case VarDeclaration(name, _, _, _, _) | ScopedDeclaration(name, _, _, _,
					_) | UninitializedDeclaration(name,
					_, _, _): name;
				case _: null;
			}
			var recursive = switch statement {
				case VarDeclaration(_, _, Lambda(_, _, _, _), _, _): true;
				case _: false;
			}
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			var mark = changes.count,
				next = rewriteStatement(statement, module, scope, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = statements.slice(0, i);
				result.push(next);
			}
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
		var nextStatements = result == null ? statements : result,
			nextValue = rewriteExpression(value, module, scope, aliases, changes);
		return changes.count == blockMark ? original : BlockExpression(nextStatements, nextValue, span);
	}

	/** `locals` with `names` bound: each maps to false, neither qualified as a module declaration nor resolved as an import. */
	static function bindNames(locals:LocalScope, names:Array<Null<String>>):LocalScope
		return locals.bind(names);

	static function bindArguments(locals:LocalScope, arguments:Array<AstArgument>):LocalScope {
		if (arguments.length == 0)
			return locals;
		var scope = locals, owned = false;
		for (argument in arguments)
			if (scope.get(argument.name) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(argument.name, false);
			}
		return scope;
	}

	static function rewriteArguments(arguments:Array<AstArgument>, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, typeParameters:Null<Array<String>>,
			changes:CanonicalChanges):Array<AstArgument> {
		var length = arguments.length;
		if (length == 0)
			return arguments;
		var result:Null<Array<AstArgument>> = null;
		for (i in 0...length) {
			var argument = arguments[i],
				mark = changes.count,
				nextType = rewriteType(argument.type, aliases, typeParameters, changes),
				nextDefault = rewriteOptionalExpression(argument.defaultValue, module, locals, aliases, changes);
			if (changes.count == mark) {
				if (result != null)
					result.push(argument);
				continue;
			}
			if (result == null)
				result = arguments.slice(0, i);
			result.push({
				name: argument.name,
				type: nextType,
				span: argument.span,
				optional: argument.optional,
				defaultValueSpan: argument.defaultValueSpan,
				nameSpan: argument.nameSpan,
				defaultValue: nextDefault,
				metadata: argument.metadata,
				local: argument.local,
				escapesByDefault: argument.escapesByDefault
			});
		}
		return result == null ? arguments : result;
	}

	static function rewriteExpressions(items:Array<AstExpression>, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Array<AstExpression> {
		var length = items.length;
		if (length == 0)
			return items;
		var result:Null<Array<AstExpression>> = null;
		for (i in 0...length) {
			var item = items[i],
				mark = changes.count,
				next = rewriteExpression(item, module, locals, aliases, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = items.slice(0, i);
				result.push(next);
			}
		}
		return result == null ? items : result;
	}

	static function rewriteTypes(items:Array<compiler.syntax.Ast.AstType>, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, changes:CanonicalChanges):Array<compiler.syntax.Ast.AstType> {
		var length = items.length;
		if (length == 0)
			return items;
		var result:Null<Array<compiler.syntax.Ast.AstType>> = null;
		for (i in 0...length) {
			var item = items[i],
				mark = changes.count,
				next = rewriteType(item, aliases, typeParameters, changes);
			if (result != null)
				result.push(next);
			else if (changes.count != mark) {
				result = items.slice(0, i);
				result.push(next);
			}
		}
		return result == null ? items : result;
	}

	/** A scope for a function's or method's own type parameters, which shadow program types without changing the module's table. */
	static inline function copyAliases(aliases:AliasTable):AliasTable
		return aliases.child();

	static function combinedTypeParameters(owner:Array<String>, member:Null<Array<String>>):Array<String> {
		if (member == null || member.length == 0)
			return owner;
		if (owner.length == 0)
			return member;
		var result = owner.copy();
		for (parameter in member)
			result.push(parameter);
		return result;
	}

	public static function canonicalName(module:String, local:String):String
		return local.indexOf(".") >= 0 ? local : module + "." + local;

	public static function qualifiedTypeName(packageName:Null<String>, name:String):String
		return packageName == null || packageName.length == 0 ? name : packageName + "." + name;

	/**
	 * The path of a type the module `moduleName` declares: its package and name, or for a private type the module's own path
	 * `pack._Mod.Name`, as Haxe names it. A private type belongs to its module, so each module of a package may declare one of
	 * a name, and no other module reaches it through the package.
	 */
	public static function typePath(moduleName:String, packageName:Null<String>, name:String,
			visibility:compiler.syntax.Ast.AstVisibility):String
		return visibility == compiler.syntax.Ast.AstVisibility.Private
			? qualifiedTypeName(packageName, "_" + compiler.core.QualifiedName.last(moduleName) + "." + name)
			: qualifiedTypeName(packageName, name);

	/**
	 * `path`, a type path or a path through one, as source spells it: a private type's `pack._Mod.Name` is `pack.Name` there, since
	 * no source names the module part. Access metadata (`@:allow`, `@:access`) names types so, as in Haxe.
	 */
	public static function sourceSpelling(path:String):String {
		var parts = path.split(".");
		for (index in 0...parts.length - 1) {
			var part = parts[index];
			if (part.length > 1 && part.charCodeAt(0) == "_".code && isUpperCase(part.charCodeAt(1))) {
				parts.splice(index, 1);
				return parts.join(".");
			}
			if (part.length == 0 || isUpperCase(part.charCodeAt(0)))
				return path;
		}
		return path;
	}

	static inline function isUpperCase(code:Null<Int>):Bool
		return code != null && code >= "A".code && code <= "Z".code;

	/** `typePath` of the type named `name` that `program`, the module `moduleName`, declares; its package path if none. */
	public static function declaredTypePath(moduleName:String, program:compiler.syntax.Ast.AstProgram,
			name:String):String {
		for (decl in program.classes)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.interfaces)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.enums)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.abstracts)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		for (decl in program.aliases)
			if (decl.name == name)
				return typePath(moduleName, program.packageName, name, decl.visibility);
		return qualifiedTypeName(program.packageName, name);
	}

	public static function sourceDeclarationPath(moduleName:String, declarationName:String):String {
		var primaryName = compiler.core.QualifiedName.last(moduleName);
		return primaryName == declarationName ? moduleName : moduleName + "." + declarationName;
	}

	public static function addDeclaredTypeAliases(aliases:AliasTable, program:compiler.syntax.Ast.AstProgram,
			moduleName:String):Void {
		var packageName = program.packageName;
		for (alias in program.aliases)
			addDeclaredTypeAlias(aliases, moduleName, packageName, alias.name, alias.visibility);
		for (enumDecl in program.enums)
			addDeclaredTypeAlias(aliases, moduleName, packageName, enumDecl.name, enumDecl.visibility);
		for (abstractDecl in program.abstracts)
			addDeclaredTypeAlias(aliases, moduleName, packageName, abstractDecl.name, abstractDecl.visibility);
		for (interfaceDecl in program.interfaces)
			addDeclaredTypeAlias(aliases, moduleName, packageName, interfaceDecl.name, interfaceDecl.visibility);
		for (classDecl in program.classes)
			addDeclaredTypeAlias(aliases, moduleName, packageName, classDecl.name, classDecl.visibility);
	}

	/**
	 * A type the module declares, by its simple name and by its path as source spells it (`pkg.Widget`, `sourceSpelling`). The
	 * path names no module, so elsewhere it is unknown (`ProgramNameIndex.dottedSourceAliases`); in its own module it names the
	 * module's own declaration, as in Haxe.
	 */
	static function addDeclaredTypeAlias(aliases:AliasTable, moduleName:String, packageName:Null<String>, name:String,
			visibility:compiler.syntax.Ast.AstVisibility):Void {
		var path = typePath(moduleName, packageName, name, visibility);
		aliases.set(name, path);
		if (packageName != null && packageName.length > 0)
			aliases.set(qualifiedTypeName(packageName, name), path);
	}

	public static function canonicalAlias(alias:compiler.syntax.Ast.AstTypeAlias, aliases:AliasTable,
			packageName:Null<String>, module:String):compiler.syntax.Ast.AstTypeAlias
		return {
			name: typePath(module, packageName, alias.name, alias.visibility),
			nameSpan: alias.nameSpan,
			metadata: alias.metadata,
			typeParameters: alias.typeParameters,
			typeConstraints: canonicalConstraints(alias.typeConstraints, aliases, alias.typeParameters),
			type: canonicalType(alias.type, aliases, alias.typeParameters),
			visibility: alias.visibility,
			span: alias.span
		};

	public static function canonicalEnum(enumDecl:compiler.syntax.Ast.AstEnum, aliases:AliasTable,
			packageName:Null<String>, module:String,
			locals:LocalScope):compiler.syntax.Ast.AstEnum {
		var enumAliases = aliases.child();
		for (parameter in enumDecl.typeParameters) enumAliases.set(parameter, parameter);
		return {
			name: typePath(module, packageName, enumDecl.name, enumDecl.visibility),
			nameSpan: enumDecl.nameSpan,
			typeParameters: enumDecl.typeParameters,
			typeConstraints: canonicalConstraints(enumDecl.typeConstraints, aliases, enumDecl.typeParameters),
			conformances: enumDecl.conformances == null
				? [] : [for (type in enumDecl.conformances) canonicalType(type, aliases, enumDecl.typeParameters)],
			methods: enumDecl.methods == null ? [] : [for (method in enumDecl.methods) canonicalFunction(method, module,
				locals, method.name, enumAliases)],
			fields: enumDecl.fields,
			constants: enumDecl.constants == null ? null : [for (constant in enumDecl.constants)
				{
					name: constant.name,
					visibility: constant.visibility,
					metadata: constant.metadata,
					type: canonicalType(constant.type, aliases, enumDecl.typeParameters),
					defaultValue: canonicalOptionalExpression(constant.defaultValue, module, locals,
						enumAliases),
					span: constant.span
				}],
			metadata: enumDecl.metadata,
			visibility: enumDecl.visibility,
			cases: [for (caseDecl in enumDecl.cases)
				{
					name: caseDecl.name,
					metadata: caseDecl.metadata,
					params: [for (param in caseDecl.params)
						{
							name: param.name,
							type: canonicalType(param.type, aliases, enumDecl.typeParameters),
							optional: param.optional,
							span: param.span
						}],
					constants: caseDecl.constants == null ? null : [for (value in caseDecl.constants)
						{
							name: value.name,
							value: canonicalExpression(value.value, module, locals, enumAliases),
							span: value.span
						}],
					span: caseDecl.span
				}],
			span: enumDecl.span
		};
	}

	public static function canonicalMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>, module:String,
			locals:LocalScope,
			aliases:AliasTable):Array<compiler.syntax.Ast.AstMetadata> {
		var length = metadata.length;
		if (length == 0)
			return metadata;
		var changes = new CanonicalChanges(),
			result:Null<Array<compiler.syntax.Ast.AstMetadata>> = null;
		for (i in 0...length) {
			var annotation = metadata[i],
				mark = changes.count,
				nextName = resolveTypeName(annotation.name, aliases),
				// Access grants name a source path and `@:forward` names fields, not imported expression aliases.
				nextArgs = (annotation.name == "access" || annotation.name == "allow"
					|| annotation.name == "forward") ? annotation.arguments : rewriteExpressions(annotation.arguments,
					module, locals, aliases, changes);
			if (nextName == annotation.name && changes.count == mark) {
				if (result != null)
					result.push(annotation);
				continue;
			}
			if (result == null)
				result = metadata.slice(0, i);
			result.push({
				name: nextName,
				arguments: nextArgs,
				span: annotation.span
			});
		}
		return result == null ? metadata : result;
	}

	public static function canonicalDimension(decl:compiler.syntax.Ast.AstDimension, packageName:Null<String>,
			module:String):compiler.syntax.Ast.AstDimension
		return {
			name: typePath(module, packageName, decl.name, decl.visibility),
			nameSpan: decl.nameSpan,
			visibility: decl.visibility,
			metadata: decl.metadata,
			span: decl.span
		};

	public static function canonicalDimensionExpr(expr:compiler.syntax.Ast.AstDimensionExpr,
			dimAliases:Null<Map<String, String>>, aliases:AliasTable):compiler.syntax.Ast.AstDimensionExpr
		return switch expr {
			case DimOne(span): DimOne(span);
			case DimRef(name, span):
				var resolved:Null<String> = dimAliases == null ? null : dimAliases.get(name);
				if (resolved == null)
					resolved = aliases.get(name);
				DimRef(resolved != null ? resolved : name, span);
			case DimMul(left, right, span):
				DimMul(canonicalDimensionExpr(left, dimAliases, aliases),
					canonicalDimensionExpr(right, dimAliases, aliases), span);
			case DimDiv(left, right, span):
				DimDiv(canonicalDimensionExpr(left, dimAliases, aliases),
					canonicalDimensionExpr(right, dimAliases, aliases), span);
			case DimPow(base, exponent, span):
				DimPow(canonicalDimensionExpr(base, dimAliases, aliases), exponent, span);
		};

	public static function canonicalAbstract(decl:compiler.syntax.Ast.AstAbstract, aliases:AliasTable,
			packageName:Null<String>, module:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder,
			?dimAliases:Map<String, String>):compiler.syntax.Ast.AstAbstract
		return {
			name: typePath(module, packageName, decl.name, decl.visibility),
			nameSpan: decl.nameSpan,
			isExtern: decl.isExtern,
			visibility: decl.visibility,
			metadata: decl.metadata == null ? null : canonicalMetadata(decl.metadata, module, locals, aliases),
			typeParameters: decl.typeParameters,
			typeConstraints: canonicalConstraints(decl.typeConstraints, aliases, decl.typeParameters),
			conformances: decl.conformances == null
				? null : [for (type in decl.conformances) canonicalType(type, aliases, decl.typeParameters)],
			underlying: canonicalType(decl.underlying, aliases, decl.typeParameters),
			fromTypes: [for (type in decl.fromTypes) canonicalType(type, aliases, decl.typeParameters)],
			toTypes: [for (type in decl.toTypes) canonicalType(type, aliases, decl.typeParameters)],
			fields: [
				for (field in decl.fields)
					canonicalField(field, decl.typeParameters, module, locals, aliases)
			],
			methods: [
				for (method in decl.methods)
					canonicalAbstractMethod(method, decl.typeParameters, module, locals, method.name, aliases,
					bodyBuilder)
			],
			values: decl.values == null ? null : [for (value in decl.values)
				{
					name: value.name,
					visibility: value.visibility,
					metadata: canonicalMetadata(value.metadata, module, locals, aliases),
					value: canonicalExpression(value.value, module, locals, aliases),
					span: value.span
				}],
			isRawEnum: decl.isRawEnum,
			units: decl.units == null ? null : [for (unit in decl.units)
				{
					name: unit.name,
					nameSpan: unit.nameSpan,
					metadata: canonicalMetadata(unit.metadata, module, locals, aliases),
					factor: canonicalExpression(unit.factor, module, locals, aliases),
					span: unit.span
				}],
			dimension: decl.dimension == null ? null : canonicalDimensionExpr(decl.dimension, dimAliases, aliases),
			span: decl.span
		};

	/**
	 * An abstract's or an interface's variable or property with its type and metadata resolved in the module
	 * (`AbstractProperties`, `InterfaceProperties` check what it may be).
	 */
	static function canonicalField(field:compiler.syntax.Ast.AstField, ownerTypeParameters:Array<String>,
			module:String, locals:LocalScope, aliases:AliasTable):compiler.syntax.Ast.AstField
		return {
			name: field.name,
			nameSpan: field.nameSpan,
			visibility: field.visibility,
			metadata: canonicalMetadata(field.metadata, module, locals, aliases),
			type: field.type == null ? null : canonicalType(field.type, aliases, ownerTypeParameters),
			initializer: canonicalOptionalExpression(field.initializer, module, locals, aliases),
			readAccess: field.readAccess,
			writeAccess: field.writeAccess,
			isStatic: field.isStatic,
			isInline: field.isInline,
			isFinal: field.isFinal,
			span: field.span,
			declarationSpan: field.declarationSpan
		};

	static function canonicalAbstractMethod(method:AstFunction, ownerTypeParameters:Array<String>, module:String,
			moduleLocals:LocalScope, name:String, moduleAliases:AliasTable,
			?bodyBuilder:AstBodyBuilder):AstFunction {
		var locals = moduleLocals, aliases = moduleAliases;
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters),
			methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
		if (parameters.length > 0)
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
		var changes = new CanonicalChanges(),
			typeConstraints = rewriteConstraints(method.typeConstraints, methodAliases, parameters, changes),
			arguments = rewriteArguments(method.arguments, module, locals, methodAliases, parameters, changes),
			result = rewriteType(method.result, methodAliases, parameters, changes),
			bodyScope = bindArguments(locals, method.arguments),
			body = canonicalizeBody(method.body, module, bodyScope, bodyScope != locals, methodAliases,
				bodyBuilder);
		return AstFunctions.withSignatureBody(method, name, typeConstraints, arguments, result, body);
	}

	/** `interfaceDecl` with canonical names, and with the accessors its variables and properties imply (`InterfaceFieldAccessors`). */
	public static function canonicalInterface(interfaceDecl:compiler.syntax.Ast.AstInterface, aliases:AliasTable,
			packageName:Null<String>, module:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder):compiler.syntax.Ast.AstInterface {
		var canonical:compiler.syntax.Ast.AstInterface = {
			name: typePath(module, packageName, interfaceDecl.name, interfaceDecl.visibility),
			nameSpan: interfaceDecl.nameSpan,
			typeParameters: interfaceDecl.typeParameters,
			typeConstraints: canonicalConstraints(interfaceDecl.typeConstraints, aliases, interfaceDecl.typeParameters),
			documentationMetadata: interfaceDecl.documentationMetadata,
			visibility: interfaceDecl.visibility,
			bases: [
				for (base in interfaceDecl.bases)
					canonicalType(base, aliases, interfaceDecl.typeParameters)
			],
			fields: [
				for (field in interfaceDecl.fields)
					canonicalField(field, interfaceDecl.typeParameters, module, locals, aliases)
			],
			methods: [
				for (method in interfaceDecl.methods)
					canonicalInterfaceMethod(method, interfaceDecl.typeParameters, aliases, module, locals,
					bodyBuilder)
			],
			span: interfaceDecl.span
		};
		var implied = InterfaceFieldAccessors.implied(canonical);
		return implied.length == 0 ? canonical : {
			name: canonical.name,
			nameSpan: canonical.nameSpan,
			typeParameters: canonical.typeParameters,
			typeConstraints: canonical.typeConstraints,
			bases: canonical.bases,
			documentationMetadata: canonical.documentationMetadata,
			visibility: canonical.visibility,
			fields: canonical.fields,
			methods: canonical.methods.concat(implied),
			span: canonical.span
		};
	}

	static function canonicalInterfaceMethod(method:AstFunction, ownerTypeParameters:Array<String>,
			aliases:AliasTable, module:String, locals:LocalScope,
			?bodyBuilder:AstBodyBuilder):AstFunction {
		var parameters = combinedTypeParameters(ownerTypeParameters, method.typeParameters);
		var changes = new CanonicalChanges(),
			typeConstraints = rewriteConstraints(method.typeConstraints, aliases, parameters, changes),
			arguments = rewriteArguments(method.arguments, module, locals, aliases, parameters, changes);
		// A default's body (`InterfaceDefaults`) is canonicalized as a method's is, with the type parameters in scope.
		var body:AstBody = AstBody.empty();
		if (method.isDefault == true) {
			var methodAliases = parameters.length == 0 ? aliases : copyAliases(aliases);
			for (parameter in parameters)
				methodAliases.set(parameter, parameter);
			var bodyScope = bindArguments(locals, method.arguments);
			body = canonicalizeBody(method.body, module, bodyScope, bodyScope != locals, methodAliases,
				bodyBuilder);
		}
		return AstFunctions.copy(method, method.name, false, method.metadata, method.typeParameters, typeConstraints,
			arguments,
			canonicalType(method.result, aliases, parameters), body, method.span);
	}

	public static function canonicalConstraints(constraints:Null<Array<AstTypeConstraint>>,
			aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>):Null<Array<AstTypeConstraint>>
		return rewriteConstraints(constraints, aliases, typeParameters, new CanonicalChanges());

	static function rewriteConstraints(constraints:Null<Array<AstTypeConstraint>>,
			aliases:Null<AliasTable>, typeParameters:Null<Array<String>>,
			changes:CanonicalChanges):Null<Array<AstTypeConstraint>> {
		if (constraints == null || constraints.length == 0)
			return constraints;
		var result:Null<Array<AstTypeConstraint>> = null;
		for (i in 0...constraints.length) {
			var constraint = constraints[i],
				mark = changes.count,
				nextType = rewriteType(constraint.type, aliases, typeParameters, changes);
			if (changes.count == mark) {
				if (result != null)
					result.push(constraint);
				continue;
			}
			if (result == null)
				result = constraints.slice(0, i);
			result.push({
				parameter: constraint.parameter,
				type: nextType,
				span: constraint.span
			});
		}
		return result == null ? constraints : result;
	}

	public static function astTypeName(type:compiler.syntax.Ast.AstType):String
		return switch type {
			case ErrorType(_): "_";
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType: "_";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name): name;
			case AppliedType(name,
				arguments): '$name<${[for (argument in arguments) astTypeName(argument)].join(",")}>';
			case ArrayType(element): 'Array<${astTypeName(element)}>';
			case MapType(key, value): 'Map<${astTypeName(key)},${astTypeName(value)}>';
			case NullableType(element): 'Null<${astTypeName(element)}>';
			case FunctionType(arguments, result, _): '(' + [for (argument in arguments) astTypeName(argument)].join(',')
				+ ')->' + astTypeName(result);
			case AnonymousType(fields): '{' + [
				for (field in fields)
					(field.optional ? "?" : "") + field.name + ":" + astTypeName(field.type)
			].join(',') + '}';
		};

	/**
	 * The qualified name of the imported type or member that `path` starts with, or null. A path that starts with a name
	 * declared in this module is left alone: that is how a local declaration shadows an import. Reads, member chains and
	 * assignment targets all qualify a dotted path this way, so they must agree.
	 */
	static function importedReference(path:String, locals:LocalScope, aliases:Null<AliasTable>):Null<String>
		return locals.exists(compiler.core.QualifiedName.first(path)) ? null : resolveOptionalExpressionAlias(path,
			aliases);

	/**
	 * An assignment target is a name, not an expression, so `Cache.entries = x` reaches here as the dotted string
	 * "Cache.entries" and its receiver must be qualified like any other reference to an imported class. A bare name is
	 * a local, a field of `this`, a static of the enclosing class, or a module-level variable of this module (qualified as
	 * reads are), and is never an import.
	 */
	static function canonicalAssignmentTarget(name:String, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, span:SourceSpan):String {
		if (name.indexOf(".") < 0)
			return locals.get(name) == true ? stored(module + "." + name, aliases) : name;
		var imported = importedReference(name, locals, aliases);
		return imported == null ? stored(moduleMemberPath(name, module, locals),
			aliases) : storedImport(name, imported, aliases, span);
	}

	/**
	 * `name` qualified by `module` when it starts with a module-level name of it (`seen`, `seen.length`, `seen.push`), else
	 * `name`.
	 */
	static function moduleMemberPath(name:String, module:String, locals:LocalScope):String {
		if (locals.get(compiler.core.QualifiedName.first(name)) != true)
			return name;
		return module + "." + name;
	}

	/** `path` with a module-level variable it names given where that variable is stored (AliasTable.moduleFieldPath). */
	static inline function stored(path:String, aliases:Null<AliasTable>):String
		return aliases == null ? path : aliases.moduleFieldPath(path);

	/**
	 * `imported`, the qualified form of `written`, named where a module-level variable it names is stored, except that a path
	 * through an imported type names that type's own static when it has one, as in Haxe: with `import pack.Store`,
	 * `Store.count` is class Store's static even when module pack.Store also has a variable `count`, which only the full path
	 * `pack.Store.count` names. A module's variable or function reached through the module's name is recorded at `span` for the
	 * lint rule `module-namespace` (AliasTable.ModuleNamespaceUse).
	 */
	static function storedImport(written:String, imported:String, aliases:Null<AliasTable>, span:SourceSpan):String {
		var member = importedMember(written, imported);
		if (aliases != null && member != null) {
			if (aliases.isTypeStatic(member.qualified))
				return imported;
			if (aliases.isModuleMember(member.qualified))
				aliases.noteNamespaceUse({written: member.written, member: member.qualified, span: span});
		}
		return stored(imported, aliases);
	}

	/**
	 * The member a path through an imported name names (`Store.count.length` => `Store.count`, qualified `pack.Store.count`), or
	 * null for a path written in full (the alias table returns it unchanged) or with nothing after the imported name.
	 */
	static function importedMember(written:String, imported:String):Null<{written:String, qualified:String}> {
		var dot = written.indexOf(".");
		if (dot <= 0 || imported == written)
			return null;
		var next = written.indexOf(".", dot + 1), tail = next < 0 ? "" : written.substr(next);
		return StringTools.endsWith(imported, tail) ? {
			written: written.substr(0, written.length - tail.length),
			qualified: imported.substr(0, imported.length - tail.length)
		} : null;
	}

	/**
	 * The reference of an assignment or increment whose bare target was qualified as a module-level variable, carrying the source
	 * name as a read's does: a local, a member of `this` or a static of the enclosing class of that name takes precedence (typing).
	 */
	static function targetReference(name:String, locals:LocalScope,
			reference:Null<compiler.syntax.Ast.AstReference>):Null<compiler.syntax.Ast.AstReference>
		return (name.indexOf(".") >= 0
			|| locals.get(name) != true) ? reference : new compiler.syntax.Ast.AstReference(true, name);

	public static function canonicalStatement(s:AstStatement, module:String, locals:LocalScope,
			?aliases:AliasTable):AstStatement
		return rewriteStatement(s, module, locals, aliases, new CanonicalChanges());

	static function rewriteStatement(s:AstStatement, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstStatement
		return switch s {
			case AnnotatedStatement(metadata, inner, span):
				var mark = changes.count,
					nextInner = rewriteStatement(inner, module, locals, aliases, changes);
				changes.count == mark ? s : AnnotatedStatement(metadata, nextInner, span);
			case ErrorStatement(_), ReturnVoid(_), Break(_), Continue(_): s;
			case UninitializedDeclaration(n, t, span, nameSpan):
				var mark = changes.count,
					nextType = rewriteType(t, aliases, null, changes);
				changes.count == mark ? s : UninitializedDeclaration(n, nextType, span, nameSpan);
			case VarDeclaration(n, t, e, span, nameSpan, isFinal):
				var mark = changes.count,
					parameters = switch e {
						case Lambda(_, _, _, _, _, _, generic) if (generic != null): generic.parameters;
						default: null;
					};
				var nextType = t == null ? null : rewriteType(t, aliases, parameters, changes),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : VarDeclaration(n, nextType, nextExpr, span, nameSpan, isFinal);
			case ScopedDeclaration(n, t, e, span, nameSpan):
				var mark = changes.count,
					nextType = t == null ? null : rewriteType(t, aliases, null, changes),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : ScopedDeclaration(n, nextType, nextExpr, span, nameSpan);
			case TemporaryDeclaration(local, t, e, span):
				var mark = changes.count,
					nextType = t == null ? null : rewriteType(t, aliases, null, changes),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : TemporaryDeclaration(local, nextType, nextExpr, span);
			case TemporaryAssignment(local, e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : TemporaryAssignment(local, nextExpr, span);
			case DeclaredAssignment(name, declaration, e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : DeclaredAssignment(name, declaration, nextExpr, span);
			case Assignment(n, e, span, assignmentType, reference):
				var mark = changes.count,
					nextTarget = canonicalAssignmentTarget(n, module, locals, aliases, span),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes),
					nextRef = targetReference(n, locals, reference);
				if (assignmentType == null && nextTarget == n && nextRef == reference && changes.count == mark)
					s;
				else {
					if (changes.count == mark)
						changes.count++;
					Assignment(nextTarget, nextExpr, span, null, nextRef);
				}
			case IndexAssignment(array, offset, e, span):
				var mark = changes.count,
					nextArray = rewriteExpression(array, module, locals, aliases, changes),
					nextOffset = rewriteExpression(offset, module, locals, aliases, changes),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : IndexAssignment(nextArray, nextOffset, nextExpr, span);
			case FieldAssignment(object, field, e, span):
				var mark = changes.count,
					nextObject = rewriteExpression(object, module, locals, aliases, changes),
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : FieldAssignment(nextObject, field, nextExpr, span);
			case Return(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : Return(nextExpr, span);
			case Throw(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : Throw(nextExpr, span);
			case Defer(body, span):
				var mark = changes.count,
					nextBody = rewriteBlock(body, module, locals, aliases, changes);
				changes.count == mark ? s : Defer(nextBody, span);
			case Try(tryBranch, catches, span):
				var mark = changes.count,
					nextTry = rewriteBlock(tryBranch, module, locals, aliases, changes),
					nextCatches:Null<Array<compiler.syntax.Ast.AstCatch>> = null;
				for (i in 0...catches.length) {
					var catchClause = catches[i],
						catchMark = changes.count,
						nextType = rewriteType(catchClause.type, aliases, null, changes),
						catchScope = locals.bindOne(catchClause.name),
						nextStatements = rewriteBlockWithScope(catchClause.statements, module, catchScope,
							catchScope != locals, aliases, changes);
					if (changes.count == catchMark) {
						if (nextCatches != null)
							nextCatches.push(catchClause);
						continue;
					}
					if (nextCatches == null)
						nextCatches = catches.slice(0, i);
					nextCatches.push({
						name: catchClause.name,
						nameSpan: catchClause.nameSpan,
						type: nextType,
						statements: nextStatements,
						span: catchClause.span
					});
				}
				changes.count == mark ? s : Try(nextTry, nextCatches == null ? catches : nextCatches, span);
			case Increment(name, delta, span, reference):
				var nextTarget = canonicalAssignmentTarget(name, module, locals, aliases, span),
					nextRef = targetReference(name, locals, reference);
				if (nextTarget == name && nextRef == reference)
					s;
				else {
					changes.count++;
					Increment(nextTarget, delta, span, nextRef);
				}
			case If(c, y, n, span):
				var mark = changes.count,
					nextCond = rewriteExpression(c, module, locals, aliases, changes),
					nextYes = rewriteBlock(y, module, locals, aliases, changes),
					nextNo = rewriteBlock(n, module, locals, aliases, changes);
				changes.count == mark ? s : If(nextCond, nextYes, nextNo, span);
			case While(c, b, span):
				var mark = changes.count,
					nextCond = rewriteExpression(c, module, locals, aliases, changes),
					nextBody = rewriteBlock(b, module, locals, aliases, changes);
				changes.count == mark ? s : While(nextCond, nextBody, span);
			case DoWhile(b, c, span):
				var mark = changes.count,
					nextBody = rewriteBlock(b, module, locals, aliases, changes),
					nextCond = rewriteExpression(c, module, locals, aliases, changes);
				changes.count == mark ? s : DoWhile(nextBody, nextCond, span);
			case ForIn(name, valueName, iterable, body, span, keySpan, valueSpan):
				var mark = changes.count,
					nextIterable = rewriteExpression(iterable, module, locals, aliases, changes),
					loopScope = locals.bindTwo(name, valueName),
					nextBody = rewriteBlockWithScope(body, module, loopScope, loopScope != locals, aliases,
						changes);
				changes.count == mark ? s : ForIn(name, valueName, nextIterable, nextBody, span, keySpan, valueSpan);
			case Switch(expression, cases, defaultBranch, hasDefault, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(expression, module, locals, aliases, changes),
					nextCases:Null<Array<compiler.syntax.Ast.AstSwitchCase>> = null;
				for (i in 0...cases.length) {
					var switchCase = cases[i],
						caseMark = changes.count,
						nextPatterns = rewriteExpressions(switchCase.patterns, module, locals, aliases, changes),
						inner = caseLocals(nextPatterns[0], locals, aliases),
						nextGuard = rewriteOptionalExpression(switchCase.guard, module, inner, aliases, changes),
						nextStatements = rewriteBlockWithScope(switchCase.statements, module, inner,
							inner != locals, aliases, changes);
					if (changes.count == caseMark) {
						if (nextCases != null)
							nextCases.push(switchCase);
						continue;
					}
					if (nextCases == null)
						nextCases = cases.slice(0, i);
					nextCases.push({
						patterns: nextPatterns,
						guard: nextGuard,
						statements: nextStatements,
						span: switchCase.span
					});
				}
				var nextDefault = rewriteBlock(defaultBranch, module, locals, aliases, changes);
				changes.count == mark ? s : Switch(nextExpr, nextCases == null ? cases : nextCases, nextDefault,
					hasDefault, span);
			case Expression(e, span):
				var mark = changes.count,
					nextExpr = rewriteExpression(e, module, locals, aliases, changes);
				changes.count == mark ? s : Expression(nextExpr, span);
		}

	/** A case's guard and body see the bindings of its pattern before module or import names. */
	static function caseLocals(pattern:AstExpression, locals:LocalScope, aliases:Null<AliasTable>):LocalScope {
		var names:Null<Array<Null<String>>> = null;
		function collect(value:AstExpression):Void {
			switch value {
				case Variable(name, _, reference):
					var capture = AstPredicates.patternCaptureName(name, reference);
					var aliasTable = aliases;
					if (capture != null && (aliasTable == null || !aliasTable.isPatternConstant(name))) {
						var list = names;
						if (list == null) {
							list = [];
							names = list;
						}
						list.push(capture);
					}
				case Capture(name, inner, _):
					var list = names;
					if (list == null) {
						list = [];
						names = list;
					}
					list.push(name);
					collect(inner);
				case Extractor(_, inner, _), IsType(inner, _, _):
					collect(inner);
				case Call(_, arguments, _), ArrayLiteral(arguments, _):
					for (argument in arguments)
						collect(argument);
				case ObjectLiteral(fields, _):
					for (field in fields)
						collect(field.value);
				default:
			}
		}
		collect(pattern);
		return names == null ? locals : bindNames(locals, names);
	}

	public static function canonicalExpression(e:AstExpression, module:String, locals:LocalScope,
			?aliases:AliasTable):AstExpression
		return rewriteExpression(e, module, locals, aliases, new CanonicalChanges());

	static function rewriteExpression(e:AstExpression, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):AstExpression
		return switch e {
			case AnnotatedExpression(metadata, inner, span):
				var mark = changes.count,
					nextInner = rewriteExpression(inner, module, locals, aliases, changes);
				changes.count == mark ? e : AnnotatedExpression(metadata, nextInner, span);
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				QuantityLiteral(_, _, _),
				StringLiteral(_, _), BoolLiteral(_, _),
				NullLiteral(_),
				Unreachable(_), EmptyExpression(_), BreakExpression(_), ContinueExpression(_),
				ErrorExpression(_), TemporaryVariable(_, _), DeclaredVariable(_, _, _), DefaultArgument(_): e;
			case Variable(name, span, reference):
				var imported = importedReference(name, locals, aliases),
					builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name), name,
						locals, aliases),
					resolved = imported != null ? storedImport(name, imported, aliases,
						span) : builtin != null ? builtin : stored(moduleMemberPath(name, module, locals),
						aliases);
				if (resolved == name)
					e;
				else {
					changes.count++;
					Variable(resolved, span, compiler.syntax.Ast.AstReference.renamed(reference, name));
				}
			case Member(object, name, s):
				var qualifiedName = expressionPath(e),
					imported = qualifiedName == null ? null : importedReference(qualifiedName, locals, aliases),
					// A module-level variable named by its full path (`pack.Mod.x`) is read where it is stored.
					storedPath = qualifiedName == null || imported != null ? null : stored(qualifiedName, aliases);
				var builtin = (qualifiedName == null
					|| imported != null) ? null : builtinStatic(compiler.runtime.BuiltinMethods
					.staticOfPath(qualifiedName), qualifiedName, locals, aliases);
				if (imported != null && qualifiedName != null) {
					changes.count++;
					Variable(storedImport(qualifiedName, imported, aliases, s), s);
				} else if (builtin != null) {
					changes.count++;
					Variable(builtin, s);
				} else if (storedPath != null && storedPath != qualifiedName) {
					changes.count++;
					Variable(storedPath, s);
				} else {
					var mark = changes.count,
						nextObject = rewriteExpression(object, module, locals, aliases, changes);
					changes.count == mark ? e : Member(nextObject, name, s);
				}
			case Add(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Add(na, nb, s);
			case Sub(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Sub(na, nb, s);
			case Mul(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Mul(na, nb, s);
			case Div(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Div(na, nb, s);
			case Mod(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Mod(na, nb, s);
			case BitAnd(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : BitAnd(na, nb, s);
			case BitXor(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : BitXor(na, nb, s);
			case BitOr(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : BitOr(na, nb, s);
			case ShiftLeft(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : ShiftLeft(na, nb, s);
			case ShiftRight(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : ShiftRight(na, nb, s);
			case UnsignedShiftRight(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : UnsignedShiftRight(na, nb, s);
			case Negate(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : Negate(next, s);
			case Less(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Less(na, nb, s);
			case LessEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : LessEqual(na, nb, s);
			case Greater(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Greater(na, nb, s);
			case GreaterEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : GreaterEqual(na, nb, s);
			case Equal(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Equal(na, nb, s);
			case NotEqual(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : NotEqual(na, nb, s);
			case Not(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : Not(next, s);
			case Propagate(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : Propagate(next, s);
			case Await(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : Await(next, s);
			case And(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : And(na, nb, s);
			case Or(a, b, s):
				var mark = changes.count,
					na = rewriteExpression(a, module, locals, aliases, changes),
					nb = rewriteExpression(b, module, locals, aliases, changes);
				changes.count == mark ? e : Or(na, nb, s);
			case Conditional(predicate, whenTrue, whenFalse, s):
				var mark = changes.count,
					np = rewriteExpression(predicate, module, locals, aliases, changes),
					nt = rewriteExpression(whenTrue, module, locals, aliases, changes),
					nf = rewriteExpression(whenFalse, module, locals, aliases, changes);
				changes.count == mark ? e : Conditional(np, nt, nf, s);
			case BlockExpression(statements, value, s):
				rewriteBlockExpression(e, statements, value, s, module, locals, aliases, changes);
			case AssignmentValue(store, s):
				var mark = changes.count,
					next = rewriteStatement(store, module, locals, aliases, changes);
				changes.count == mark ? e : AssignmentValue(next, s);
			case ThrowExpression(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : ThrowExpression(next, s);
			case Capture(name, pattern, s):
				var mark = changes.count,
					next = rewriteExpression(pattern, module, locals, aliases, changes);
				changes.count == mark ? e : Capture(name, next, s);
			case Spread(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : Spread(next, s);
			case NamedArgument(name, value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : NamedArgument(name, next, s);
			case Extractor(expression, pattern, s):
				var mark = changes.count,
					ne = rewriteExpression(expression, module, locals, aliases, changes),
					np = rewriteExpression(pattern, module, locals, aliases, changes);
				changes.count == mark ? e : Extractor(ne, np, s);
			case Cast(value, target, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, locals, aliases, changes),
					nt = rewriteOptionalType(target, aliases, changes);
				changes.count == mark ? e : Cast(nv, nt, s);
			case CheckType(value, type, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, locals, aliases, changes),
					nt = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : CheckType(nv, nt, s);
			case TextOf(value, s):
				var mark = changes.count,
					next = rewriteExpression(value, module, locals, aliases, changes);
				changes.count == mark ? e : TextOf(next, s);
			case IsType(value, type, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, locals, aliases, changes),
					nt = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : IsType(nv, nt, s);
			case SafeCast(value, type, s):
				var mark = changes.count,
					nv = rewriteExpression(value, module, locals, aliases, changes),
					nt = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : SafeCast(nv, nt, s);
			case GenericCall(written, typeArguments, s):
				var mark = changes.count,
					nw = rewriteExpression(written, module, locals, aliases, changes),
					nt = rewriteTypes(typeArguments, aliases, null, changes);
				changes.count == mark ? e : GenericCall(nw, nt, s);
			case SwitchExpression(subject, cases, fallback, s):
				var mark = changes.count,
					nextSubject = rewriteExpression(subject, module, locals, aliases, changes),
					nextCases:Null<Array<compiler.syntax.Ast.AstSwitchExpressionCase>> = null;
				for (i in 0...cases.length) {
					var switchCase = cases[i],
						caseMark = changes.count,
						nextPatterns = rewriteExpressions(switchCase.patterns, module, locals, aliases, changes),
						inner = caseLocals(nextPatterns[0], locals, aliases),
						nextGuard = rewriteOptionalExpression(switchCase.guard, module, inner, aliases, changes),
						nextResult = rewriteExpression(switchCase.result, module, inner, aliases, changes);
					if (changes.count == caseMark) {
						if (nextCases != null)
							nextCases.push(switchCase);
						continue;
					}
					if (nextCases == null)
						nextCases = cases.slice(0, i);
					nextCases.push({
						patterns: nextPatterns,
						guard: nextGuard,
						result: nextResult,
						span: switchCase.span
					});
				}
				var nextFallback = rewriteOptionalExpression(fallback, module, locals, aliases, changes);
				changes.count == mark ? e : SwitchExpression(nextSubject, nextCases == null ? cases : nextCases,
					nextFallback, s);
			case ObjectLiteral(fields, s):
				var nextFields:Null<Array<compiler.syntax.Ast.AstObjectField>> = null;
				for (i in 0...fields.length) {
					var field = fields[i],
						fieldMark = changes.count,
						nextValue = rewriteExpression(field.value, module, locals, aliases, changes);
					if (changes.count == fieldMark) {
						if (nextFields != null)
							nextFields.push(field);
						continue;
					}
					if (nextFields == null)
						nextFields = fields.slice(0, i);
					nextFields.push({
						name: field.name,
						value: nextValue,
						span: field.span
					});
				}
				nextFields == null ? e : ObjectLiteral(nextFields, s);
			case ObjectInitializer(target, fields, s, isUpdate):
				var mark = changes.count,
					nextTarget = rewriteExpression(target, module, locals, aliases, changes);
				var nextFields:Null<Array<compiler.syntax.Ast.AstObjectField>> = null;
				for (i in 0...fields.length) {
					var field = fields[i],
						fieldMark = changes.count,
						nextValue = rewriteExpression(field.value, module, locals, aliases, changes);
					if (changes.count == fieldMark) {
						if (nextFields != null)
							nextFields.push(field);
						continue;
					}
					if (nextFields == null)
						nextFields = fields.slice(0, i);
					nextFields.push({
						name: field.name,
						value: nextValue,
						span: field.span
					});
				}
				changes.count == mark ? e : ObjectInitializer(nextTarget, nextFields == null ? fields : nextFields, s,
					isUpdate);
			case ArrayLiteral(values, s):
				var mark = changes.count,
					nextValues = rewriteExpressions(values, module, locals, aliases, changes);
				changes.count == mark ? e : ArrayLiteral(nextValues, s);
			case MapLiteral(entries, s):
				var nextEntries:Null<Array<compiler.syntax.Ast.AstMapEntry>> = null;
				for (i in 0...entries.length) {
					var mapEntry = entries[i],
						entryMark = changes.count,
						nextKey = rewriteExpression(mapEntry.key, module, locals, aliases, changes),
						nextValue = rewriteExpression(mapEntry.value, module, locals, aliases, changes);
					if (changes.count == entryMark) {
						if (nextEntries != null)
							nextEntries.push(mapEntry);
						continue;
					}
					if (nextEntries == null)
						nextEntries = entries.slice(0, i);
					nextEntries.push({
						key: nextKey,
						value: nextValue,
						span: mapEntry.span
					});
				}
				nextEntries == null ? e : MapLiteral(nextEntries, s);
			case ArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, s, keySpan, valueSpan):
				var mark = changes.count,
					inner = locals.bindTwo(keyName, valueName),
					ni = rewriteExpression(iterable, module, locals, aliases, changes),
					np = rewriteOptionalExpression(predicate, module, inner, aliases, changes),
					nv = rewriteExpression(value, module, inner, aliases, changes);
				changes.count == mark ? e : ArrayComprehension(keyName, valueName, ni, np, nv, flattened, s, keySpan,
					valueSpan);
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, s, keySpan, valueSpan):
				var mark = changes.count,
					inner = locals.bindTwo(keyName, valueName),
					ni = rewriteExpression(iterable, module, locals, aliases, changes),
					np = rewriteOptionalExpression(predicate, module, inner, aliases, changes),
					nk = rewriteExpression(key, module, inner, aliases, changes),
					nv = rewriteExpression(value, module, inner, aliases, changes);
				changes.count == mark ? e : MapComprehension(keyName, valueName, ni, np, nk, nv, s, keySpan, valueSpan);
			case Range(start, rangeEnd, s):
				var mark = changes.count,
					ns = rewriteExpression(start, module, locals, aliases, changes),
					ne = rewriteExpression(rangeEnd, module, locals, aliases, changes);
				changes.count == mark ? e : Range(ns, ne, s);
			case Call(name, args, s, reference):
				var mark = changes.count,
					arguments = rewriteExpressions(args, module, locals, aliases, changes),
					// A method of a built-in type's static (`Int.MIN.abs()`) is called on the value.
					receiver = builtinStatic(compiler.runtime.BuiltinMethods.staticReceiverOf(name), name, locals,
						aliases);
				if (receiver != null) {
					changes.count++;
					return MethodCall(Variable(receiver, s), name.substr(name.lastIndexOf(".") + 1), arguments, s);
				}
				var local = locals.get(compiler.core.QualifiedName.first(name)) == false,
					imported = local ? null : resolveOptionalExpressionAlias(name, aliases),
					builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(name), name,
						locals, aliases),
					resolved = imported != null ? storedImport(name, imported, aliases,
						s) : builtin != null ? builtin : stored(moduleMemberPath(name, module, locals), aliases);
				if (resolved == name && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					Call(resolved, arguments, s,
						resolved == name ? reference : compiler.syntax.Ast.AstReference.renamed(reference, name));
				}
			case NativeLayoutQuery(kind, type, field, s):
				var mark = changes.count,
					nextType = rewriteType(type, aliases, null, changes);
				changes.count == mark ? e : NativeLayoutQuery(kind, nextType, field, s);
			case KeyPathLiteral(root, fields, s):
				var mark = changes.count, pathRoot = root, pathFields = fields;
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							var nextName = typeAlias(candidate, aliases);
							if (nextName != null) {
								var suffix = name.substr(candidate.length);
								if (nextName != name || suffix.length > 0) {
									changes.count++;
									pathRoot = NamedType(nextName);
									pathFields = (suffix.length == 0 ? [] : suffix.substr(1).split(".")).concat(fields);
								}
								break;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default: pathRoot = rewriteType(root, aliases, null, changes);
				}
				changes.count == mark ? e : KeyPathLiteral(pathRoot, pathFields, s);
			case ClosureCall(callee, args, s):
				var mark = changes.count,
					nc = rewriteExpression(callee, module, locals, aliases, changes),
					na = rewriteExpressions(args, module, locals, aliases, changes);
				changes.count == mark ? e : ClosureCall(nc, na, s);
			case MethodCall(object, name, args, s):
				var mark = changes.count,
					no = rewriteExpression(object, module, locals, aliases, changes),
					na = rewriteExpressions(args, module, locals, aliases, changes);
				changes.count == mark ? e : MethodCall(no, name, na, s);
			case New(typeName, args, s):
				var mark = changes.count,
					nt = resolveTypeName(typeName, aliases),
					na = rewriteExpressions(args, module, locals, aliases, changes);
				if (nt == typeName && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					New(nt, na, s);
				}
			case NewGeneric(typeName, typeArguments, args, s):
				var mark = changes.count,
					nt = resolveTypeName(typeName, aliases),
					nta = rewriteTypes(typeArguments, aliases, null, changes),
					na = rewriteExpressions(args, module, locals, aliases, changes);
				if (nt == typeName && changes.count == mark)
					e;
				else {
					if (changes.count == mark)
						changes.count++;
					NewGeneric(nt, nta, na, s);
				}
			case NewArray(element, length, s):
				var mark = changes.count,
					ne = rewriteType(element, aliases, null, changes),
					nl = rewriteExpression(length, module, locals, aliases, changes);
				changes.count == mark ? e : NewArray(ne, nl, s);
			case NewMap(key, value, s):
				var mark = changes.count,
					nk = rewriteType(key, aliases, null, changes),
					nv = rewriteType(value, aliases, null, changes);
				changes.count == mark ? e : NewMap(nk, nv, s);
			case Index(array, offset, s):
				var mark = changes.count,
					na = rewriteExpression(array, module, locals, aliases, changes),
					no = rewriteExpression(offset, module, locals, aliases, changes);
				changes.count == mark ? e : Index(na, no, s);
			case PostfixIncrement(target, delta, s):
				var mark = changes.count,
					next = rewriteExpression(target, module, locals, aliases, changes);
				changes.count == mark ? e : PostfixIncrement(next, delta, s);
			case Lambda(arguments, body, identity, s, isInline, isNamed, generic, isAsync):
				var mark = changes.count;
				if (generic != null && aliases != null) {
					aliases = copyAliases(aliases);
					for (parameter in generic.parameters)
						aliases.set(parameter, parameter);
				}
				var nextArgs = rewriteArguments(arguments, module, locals, aliases, null, changes),
					bodyScope = bindArguments(locals, arguments),
					nextBody = rewriteBlockWithScope(body, module, bodyScope, bodyScope != locals, aliases,
						changes),
					nextGeneric:Null<compiler.syntax.Ast.AstLocalGenerics> = generic;
				if (generic != null) {
					var genMark = changes.count,
						nextConstraints = rewriteConstraints(generic.constraints, aliases, generic.parameters, changes);
					if (changes.count != genMark)
						nextGeneric = {
							parameters: generic.parameters,
							constraints: nextConstraints ?? []
						};
				}
				changes.count == mark ? e : Lambda(nextArgs, nextBody, identity, s, isInline, isNamed, nextGeneric,
					isAsync);
		}

	public static function canonicalOptionalExpression(e:Null<AstExpression>, module:String,
			locals:LocalScope,
			aliases:Null<AliasTable>):Null<AstExpression> {
		if (e == null)
			return null;
		return rewriteExpression(e, module, locals, aliases, new CanonicalChanges());
	}

	static function rewriteOptionalExpression(e:Null<AstExpression>, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Null<AstExpression> {
		if (e == null)
			return null;
		return rewriteExpression(e, module, locals, aliases, changes);
	}

	public static function canonicalOptionalType(type:Null<compiler.syntax.Ast.AstType>,
			aliases:Null<AliasTable>):Null<compiler.syntax.Ast.AstType> {
		if (type == null)
			return null;
		return rewriteType(type, aliases, null, new CanonicalChanges());
	}

	static function rewriteOptionalType(type:Null<compiler.syntax.Ast.AstType>, aliases:Null<AliasTable>,
			changes:CanonicalChanges):Null<compiler.syntax.Ast.AstType> {
		if (type == null)
			return null;
		return rewriteType(type, aliases, null, changes);
	}

	/**
		Marks an alias that only expressions resolve. An imported enum
		constructor shares its short name's alias entry with types, so without
		the mark a type position such as `catch (_:Dynamic)` would resolve to a
		constructor named `Dynamic`.
	 **/
	static final EXPRESSION_ONLY_PREFIX = "#expression:";

	/** The type a name an expression alias took resolved to (`addExpressionAlias`). */
	static final SHADOWED_TYPE_PREFIX = "#shadowed-type:";

	/** Aliases `name` to `target` in expressions, leaving type positions untouched. */
	/**
	 * `name` as `target` in expressions only. A type the name resolved to before (a type of the package or the program, which an
	 * imported constructor comes before in an expression) is what it still resolves to in a type position.
	 */
	public static function addExpressionAlias(aliases:AliasTable, name:String, target:String):Void {
		var shadowedType = aliases.get(name);
		if (shadowedType != null)
			aliases.set(SHADOWED_TYPE_PREFIX + name, shadowedType);
		aliases.set(name, target);
		aliases.set(EXPRESSION_ONLY_PREFIX + name, target);
	}

	public static function resolveTypeName(name:String, aliases:Null<AliasTable>):String
		return typeAlias(name, aliases) ?? name;

	/**
	 * The type `name` is an alias of where only a type can stand, or null: the one an expression alias took the name from, also where
	 * a class's field hides that alias.
	 */
	static function typeAlias(name:String, aliases:Null<AliasTable>):Null<String> {
		if (aliases == null)
			return null;
		var resolved = aliases.get(name);
		if (resolved == null && !aliases.hides(name))
			return null;
		return aliases.exists(EXPRESSION_ONLY_PREFIX + name) ? aliases.get(SHADOWED_TYPE_PREFIX + name) : resolved;
	}

	public static function resolveOptionalTypeName(name:Null<String>, aliases:Null<AliasTable>):Null<String> {
		if (name == null)
			return null;
		return resolveTypeName(name, aliases);
	}

	public static function resolveExpressionAlias(name:String, aliases:AliasTable):Null<String> {
		var candidate = name;
		while (true) {
			var resolved = aliases.get(candidate);
			if (resolved != null) {
				var suffix = name.substring(candidate.length, name.length);
				return resolved + suffix;
			}
			var parent = compiler.core.QualifiedName.parentOrEmpty(candidate);
			if (parent.length == 0)
				return null;
			candidate = parent;
		}
	}

	/**
	 * `member`, the built-in type's static that the dotted `path` names (`BuiltinMethods`, `Int.MAX`), where no local or import
	 * has the type's name, which then names that instead; null when `member` is.
	 */
	static function builtinStatic(member:Null<String>, path:String, locals:LocalScope,
			aliases:Null<AliasTable>):Null<String>
		return (member == null || locals.exists(compiler.core.QualifiedName.first(path))
			|| resolveOptionalExpressionAlias(path, aliases) != null) ? null : member;

	public static function resolveOptionalExpressionAlias(name:String, aliases:Null<AliasTable>):Null<String> {
		if (aliases == null)
			return null;
		return resolveExpressionAlias(name, aliases);
	}

	static function expressionPath(expression:AstExpression):Null<String>
		return switch expression {
			case Variable(name, _): name;
			case Member(object, name, _):
				var prefix = expressionPath(object);
				prefix == null ? null : prefix + "." + name;
			case _: null;
		};

	public static function canonicalType(type:compiler.syntax.Ast.AstType, aliases:Null<AliasTable>,
			?typeParameters:Array<String>):compiler.syntax.Ast.AstType
		return rewriteType(type, aliases, typeParameters, new CanonicalChanges());

	static function rewriteType(type:compiler.syntax.Ast.AstType, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, changes:CanonicalChanges):compiler.syntax.Ast.AstType
		return switch type {
			case NativeAbstractType(declaration, tag):
				var next = resolveTypeName(declaration, aliases);
				if (next == declaration)
					type;
				else {
					changes.count++;
					NativeAbstractType(next, tag);
				}
			case NamedType(name):
				var next = typeParameters != null && typeParameters.indexOf(name) >= 0 ? name : resolveTypeName(name,
					aliases);
				if (next == name)
					type;
				else {
					changes.count++;
					NamedType(next);
				}
			case AppliedType(name, arguments):
				var mark = changes.count,
					nextName = resolveTypeName(name, aliases),
					nextArgs = rewriteTypes(arguments, aliases, typeParameters, changes);
				if (nextName == name && changes.count == mark)
					type;
				else {
					if (changes.count == mark)
						changes.count++;
					AppliedType(nextName, nextArgs);
				}
			case ArrayType(element):
				var mark = changes.count,
					next = rewriteType(element, aliases, typeParameters, changes);
				changes.count == mark ? type : ArrayType(next);
			case MapType(key, value):
				var mark = changes.count,
					nextKey = rewriteType(key, aliases, typeParameters, changes),
					nextValue = rewriteType(value, aliases, typeParameters, changes);
				changes.count == mark ? type : MapType(nextKey, nextValue);
			case NullableType(element):
				var mark = changes.count,
					next = rewriteType(element, aliases, typeParameters, changes);
				changes.count == mark ? type : NullableType(next);
			case FunctionType(arguments, result, flags):
				var mark = changes.count,
					nextArgs = rewriteTypes(arguments, aliases, typeParameters, changes),
					nextResult = rewriteType(result, aliases, typeParameters, changes);
				changes.count == mark ? type : FunctionType(nextArgs, nextResult, flags);
			case AnonymousType(fields):
				var nextFields:Null<Array<compiler.syntax.Ast.AstAnonymousField>> = null;
				for (i in 0...fields.length) {
					var field = fields[i],
						fieldMark = changes.count,
						nextType = rewriteType(field.type, aliases, typeParameters, changes);
					if (changes.count == fieldMark) {
						if (nextFields != null)
							nextFields.push(field);
						continue;
					}
					if (nextFields == null)
						nextFields = fields.slice(0, i);
					nextFields.push({
						name: field.name,
						type: nextType,
						optional: field.optional,
						isFinal: field.isFinal,
						readOnly: field.readOnly,
						readAccess: field.readAccess,
						writeAccess: field.writeAccess,
						metadata: field.metadata,
						span: field.span
					});
				}
				nextFields == null ? type : AnonymousType(nextFields);
			default: type;
		};

	// --- Native columnar AstBody COW canonicalizer ---

	/**
	 * Canonicalizes `body` in place: performs a zero-allocation read pass first and returns `body`
	 * unchanged when nothing needs rewriting; only rebuilds a fresh columnar `AstBody` when at least one reference or
	 * type changes.
	 */
	public static function canonicalizeBody(body:AstBody, module:String, scope:LocalScope, owned:Bool,
			aliases:Null<AliasTable>, ?builder:AstBodyBuilder):AstBody {
		if (body.isEmpty())
			return body;
		var patcher = new ColumnarPatcher(body);
		var changes = new CanonicalChanges();
		patchColumnarBlockWithScope(patcher, body.rootStart, body.rootCount, module, scope, false, aliases,
			changes);
		if (!patcher.needsRebuild)
			return patcher.finish();
		patcher.release();
		var statements = body.decode();
		changes.count = 0;
		var next = rewriteBlockWithScope(statements, module, scope, owned, aliases, changes);
		return next == statements ? body : AstBody.encode(next, builder);
	}

	static function patcherCaseLocals(p:ColumnarPatcher, patternId:AstExprId, locals:LocalScope,
			aliases:Null<AliasTable>):LocalScope {
		var names:Null<Array<Null<String>>> = null;
		function collect(id:AstExprId):Void {
			switch p.exprKindAt(id) {
				case KVariable:
					var name = p.stringAt(p.exprArg0At(id));
					var capture = AstPredicates.patternCaptureName(name, p.decodeReference(p.exprArg1At(id)));
					var aliasTable = aliases;
					if (capture != null && (aliasTable == null || !aliasTable.isPatternConstant(name))) {
						var list = names;
						if (list == null) {
							list = [];
							names = list;
						}
						list.push(capture);
					}
				case KCapture:
					var list = names;
					if (list == null) {
						list = [];
						names = list;
					}
					list.push(p.stringAt(p.exprArg0At(id)));
					collect(p.exprArg1At(id));
				case KExtractor:
					collect(p.exprArg1At(id));
				case KIsType:
					collect(p.exprArg0At(id));
				case KCall:
					var start = p.exprArg1At(id), aux = p.exprAuxAt(id);
					var count = aux >= 0 ? (aux >>> 1) : p.poolAt(~aux);
					for (i in 0...count)
						collect(p.poolAt(start + i));
				case KArrayLiteral:
					var start = p.exprArg0At(id), count = p.exprArg1At(id);
					for (i in 0...count)
						collect(p.poolAt(start + i));
				case KObjectLiteral:
					var start = p.exprArg0At(id), count = p.exprArg1At(id);
					for (i in 0...count)
						collect(p.poolAt(start + i * 3 + 1));
				default:
			}
		}
		collect(patternId);
		return names == null ? locals : bindNames(locals, names);
	}

	static function patchColumnarBlockWithScope(p:ColumnarPatcher, start:Int, count:Int, module:String,
			scope:LocalScope, owned:Bool, aliases:Null<AliasTable>, changes:CanonicalChanges):Void {
		var body = p.body;
		for (i in 0...count) {
			if (p.needsRebuild)
				return;
			var id:AstStmtId = body.poolAt(start + i);
			var kind = body.stmtKindAt(id);
			var declared:Null<String> = switch kind {
				case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
					body.strings[body.stmtArg0At(id)];
				default: null;
			};
			var recursive = kind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(id)) == KLambda;
			if (declared != null && recursive && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
			patchColumnarStmt(p, id, module, scope, aliases, changes);
			if (declared != null && scope.get(declared) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(declared, false);
			}
		}
	}

	static function patchColumnarType(p:ColumnarPatcher, typeId:Int, aliases:Null<AliasTable>,
			typeParameters:Null<Array<String>>, changes:CanonicalChanges):Void {
		var mark = changes.count;
		var nextType = rewriteType(p.body.typeAt(typeId), aliases, typeParameters, changes);
		if (changes.count != mark)
			p.patchType(typeId, nextType);
	}

	static function patchColumnarStmt(p:ColumnarPatcher, id:AstStmtId, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Void {
		if (p.needsRebuild)
			return;
		var body = p.body;
		switch body.stmtKindAt(id) {
			case SAnnotatedStatement:
				patchColumnarStmt(p, body.stmtArg1At(id), module, locals, aliases, changes);
			case SErrorStatement | SReturnVoid | SBreak | SContinue:
			case SUninitializedDeclaration:
				patchColumnarType(p, body.stmtArg1At(id), aliases, null, changes);
			case SVarDeclaration:
				var initId:AstExprId = body.stmtArg1At(id);
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0) {
					var parameters:Null<Array<String>> = null;
					if (body.exprKindAt(initId) == KLambda) {
						var coldData = body.cold;
						var lamTable = coldData == null ? null : coldData.lambdas;
						if (lamTable != null) {
							var g = lamTable[body.exprArg0At(initId)].generic;
							if (g != null)
								parameters = g.parameters;
						}
					}
					patchColumnarType(p, body.poolAt(~arg2), aliases, parameters, changes);
				}
				patchColumnarExpr(p, initId, module, locals, aliases, changes);
			case SScopedDeclaration:
				var arg2 = body.stmtArg2At(id);
				if (arg2 < 0)
					patchColumnarType(p, body.poolAt(~arg2), aliases, null, changes);
				patchColumnarExpr(p, body.stmtArg1At(id), module, locals, aliases, changes);
			case STemporaryDeclaration:
				var typeId = body.stmtArg2At(id);
				if (typeId >= 0)
					patchColumnarType(p, typeId, aliases, null, changes);
				patchColumnarExpr(p, body.stmtArg1At(id), module, locals, aliases, changes);
			case STemporaryAssignment:
				patchColumnarExpr(p, body.stmtArg1At(id), module, locals, aliases, changes);
			case SDeclaredAssignment:
				patchColumnarExpr(p, body.stmtArg2At(id), module, locals, aliases, changes);
			case SAssignment:
				var n = body.strings[body.stmtArg0At(id)];
				var arg2 = body.stmtArg2At(id);
				var span = body.stmtSpanAt(id);
				var nextTarget = canonicalAssignmentTarget(n, module, locals, aliases, span);
				patchColumnarExpr(p, body.stmtArg1At(id), module, locals, aliases, changes);
				if (p.needsRebuild)
					return;
				var origRef = body.decodeReference(arg2 >>> 2);
				var nextRef = targetReference(n, locals, origRef);
				if (nextTarget != n || nextRef != origRef || (arg2 & 3) != 0) {
					p.ensureColumns();
					var base = body.stmtBase + id * AstBody.STMT_STRIDE;
					if (nextTarget != n)
						p.setStmtInt(base, p.internString(nextTarget));
					p.setStmtInt(base + 2, p.encodeReference(nextRef) << 2);
				}
			case SIncrement:
				var n = body.strings[body.stmtArg0At(id)];
				var span = body.stmtSpanAt(id);
				var nextTarget = canonicalAssignmentTarget(n, module, locals, aliases, span);
				var origRef = body.decodeReference(body.stmtArg2At(id));
				var nextRef = targetReference(n, locals, origRef);
				if (nextTarget != n || nextRef != origRef) {
					p.ensureColumns();
					var base = body.stmtBase + id * AstBody.STMT_STRIDE;
					if (nextTarget != n)
						p.setStmtInt(base, p.internString(nextTarget));
					p.setStmtInt(base + 2, p.encodeReference(nextRef));
				}
			case SIndexAssignment:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.stmtArg1At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.stmtArg2At(id), module, locals, aliases, changes);
			case SFieldAssignment:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.stmtArg2At(id), module, locals, aliases, changes);
			case SReturn | SThrow | SExpression:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
			case SDefer:
				patchColumnarBlockWithScope(p, body.stmtArg0At(id), body.stmtArg1At(id), module, locals, false,
					aliases, changes);
			case STry:
				patchColumnarBlockWithScope(p, body.stmtArg0At(id), body.stmtArg1At(id), module, locals, false,
					aliases, changes);
				var meta = body.stmtArg2At(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var catchTable = coldData == null ? null : coldData.catches;
					if (catchTable != null)
						for (i in 0...cCount) {
							var c = catchTable[cStart + i];
							patchColumnarType(p, c.type, aliases, null, changes);
							var catchScope = locals.bindOne(body.strings[c.name]);
							patchColumnarBlockWithScope(p, c.stmtsStart, c.stmtsCount, module, catchScope,
								catchScope != locals, aliases, changes);
						}
				}
			case SIf:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				var arg2 = body.stmtArg2At(id);
				if (arg2 >= 0) {
					patchColumnarBlockWithScope(p, body.stmtArg1At(id), arg2, module, locals, false, aliases,
						changes);
				} else {
					var meta = body.stmtArg1At(id);
					patchColumnarBlockWithScope(p, body.poolAt(meta), body.poolAt(meta + 1), module, locals,
						false, aliases, changes);
					patchColumnarBlockWithScope(p, body.poolAt(meta + 2), body.poolAt(meta + 3), module, locals,
						false, aliases, changes);
				}
			case SWhile:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				patchColumnarBlockWithScope(p, body.stmtArg1At(id), body.stmtArg2At(id), module, locals, false,
					aliases, changes);
			case SDoWhile:
				patchColumnarBlockWithScope(p, body.stmtArg1At(id), body.stmtArg2At(id), module, locals, false,
					aliases, changes);
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
			case SForIn:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				var meta = body.stmtArg1At(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var valName = valId < 0 ? null : body.strings[valId];
				var loopScope = locals.bindTwo(keyName, valName);
				patchColumnarBlockWithScope(p, body.poolAt(meta + 4), body.poolAt(meta + 5), module, loopScope,
					loopScope != locals, aliases, changes);
			case SSwitch:
				patchColumnarExpr(p, body.stmtArg0At(id), module, locals, aliases, changes);
				var meta = body.stmtArg1At(id);
				var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
				var coldData = body.cold;
				var caseTable = coldData == null ? null : coldData.switchCases;
				if (caseTable != null)
					for (i in 0...cCount) {
						var sc = caseTable[cStart + i];
						for (j in 0...sc.patternsCount)
							patchColumnarExpr(p, body.poolAt(sc.patternsStart + j), module, locals, aliases,
								changes);
						if (p.needsRebuild)
							return;
						var inner = patcherCaseLocals(p, body.poolAt(sc.patternsStart), locals, aliases);
						if (sc.guardExpr != AstExprId.NONE)
							patchColumnarExpr(p, sc.guardExpr, module, inner, aliases, changes);
						patchColumnarBlockWithScope(p, sc.stmtsStart, sc.stmtsCount, module, inner,
							inner != locals, aliases, changes);
					}
				patchColumnarBlockWithScope(p, body.poolAt(meta + 2), body.poolAt(meta + 3), module, locals,
					false, aliases, changes);
			default:
				p.needsRebuild = true;
		}
	}

	static function patchColumnarExpr(p:ColumnarPatcher, id:AstExprId, module:String, locals:LocalScope,
			aliases:Null<AliasTable>, changes:CanonicalChanges):Void {
		if (p.needsRebuild)
			return;
		var body = p.body;
		switch body.exprKindAt(id) {
			case KAnnotatedExpression:
				patchColumnarExpr(p, body.exprArg1At(id), module, locals, aliases, changes);
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral
				| KStringLiteral | KBoolLiteral
				| KNullLiteral | KUnreachable | KEmptyExpression | KErrorExpression | KTemporaryVariable
				| KDeclaredVariable | KDefaultArgument | KBreakExpression | KContinueExpression:
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				if (name.indexOf(".") < 0 && locals.get(name) == false)
					return;
				var first = compiler.core.QualifiedName.first(name);
				var localState = locals.get(first);
				var hasLocal = localState != null;
				var imported = hasLocal ? null : resolveOptionalExpressionAlias(name, aliases);
				var builtin = imported != null || hasLocal ? null : compiler.runtime.BuiltinMethods.staticOfPath(name);
				var resolved = imported != null ? storedImport(name, imported, aliases,
					body.exprSpanAt(id)) : builtin != null ? builtin : stored(localState == true
					? module + "." + name : name,
					aliases);
				if (resolved != name) {
					p.ensureColumns();
					var base = id * AstBody.EXPR_STRIDE;
					p.setExprInt(base, p.internString(resolved));
					var ref = body.decodeReference(body.exprArg1At(id));
					p.setExprInt(base + 1, p.encodeReference(compiler.syntax.Ast.AstReference.renamed(ref, name)));
				}
			case KMember:
				var qualifiedName = columnarExpressionPath(body, id, locals);
				if (qualifiedName != null) {
					var imported = importedReference(qualifiedName, locals, aliases);
					var storedPath = imported != null ? null : stored(qualifiedName, aliases);
					var builtin = imported != null
						? null : builtinStatic(compiler.runtime.BuiltinMethods.staticOfPath(qualifiedName),
						qualifiedName, locals, aliases);
					var resolved:Null<String> = null;
					if (imported != null)
						resolved = storedImport(qualifiedName, imported, aliases, body.exprSpanAt(id));
					else if (builtin != null)
						resolved = builtin;
					else if (storedPath != qualifiedName)
						resolved = storedPath;
					if (resolved != null) {
						p.ensureColumns();
						p.setExprKind(id, KVariable);
						var base = id * AstBody.EXPR_STRIDE;
						p.setExprInt(base, p.internString(resolved));
						p.setExprInt(base + 1, 0);
						p.setExprInt(base + 2, 0);
						return;
					}
				}
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual | KAnd
				| KOr | KRange | KIndex | KExtractor:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.exprArg1At(id), module, locals, aliases, changes);
			case KNegate | KNot | KPropagate | KAwait | KThrowExpression | KSpread | KTextOf | KPostfixIncrement:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
			case KCapture | KNamedArgument:
				patchColumnarExpr(p, body.exprArg1At(id), module, locals, aliases, changes);
			case KConditional:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.exprArg1At(id), module, locals, aliases, changes);
				patchColumnarExpr(p, body.exprAuxAt(id), module, locals, aliases, changes);
			case KBlockExpression:
				var scope = locals, owned = false;
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					if (p.needsRebuild)
						return;
					var stmtId:AstStmtId = body.poolAt(start + i);
					var sKind = body.stmtKindAt(stmtId);
					var declared:Null<String> = switch sKind {
						case SVarDeclaration | SScopedDeclaration | SUninitializedDeclaration:
							body.strings[body.stmtArg0At(stmtId)];
						default: null;
					};
					var recursive = sKind == SVarDeclaration && body.exprKindAt(body.stmtArg1At(stmtId)) == KLambda;
					if (declared != null && recursive && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
					patchColumnarStmt(p, stmtId, module, scope, aliases, changes);
					if (declared != null && scope.get(declared) != false) {
						if (!owned) {
							scope = scope.child();
							owned = true;
						}
						scope.set(declared, false);
					}
				}
				patchColumnarExpr(p, body.exprAuxAt(id), module, scope, aliases, changes);
			case KAssignmentValue:
				patchColumnarStmt(p, body.exprArg0At(id), module, locals, aliases, changes);
			case KCast:
				var targetId = body.exprArg1At(id);
				if (targetId >= 0)
					patchColumnarType(p, targetId, aliases, null, changes);
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
			case KCheckType | KIsType | KSafeCast:
				patchColumnarType(p, body.exprArg1At(id), aliases, null, changes);
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
			case KGenericCall:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var tStart = body.exprArg1At(id), tCount = body.exprAuxAt(id);
				for (i in 0...tCount)
					patchColumnarType(p, body.poolAt(tStart + i), aliases, null, changes);
			case KSwitchExpression:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var cStart = body.poolAt(meta), cCount = body.poolAt(meta + 1);
					var coldData = body.cold;
					var caseTable = coldData == null ? null : coldData.switchExprCases;
					if (caseTable != null)
						for (i in 0...cCount) {
							var sc = caseTable[cStart + i];
							for (j in 0...sc.patternsCount)
								patchColumnarExpr(p, body.poolAt(sc.patternsStart + j), module, locals, aliases,
									changes);
							if (p.needsRebuild)
								return;
							var inner = patcherCaseLocals(p, body.poolAt(sc.patternsStart), locals, aliases);
							if (sc.guardExpr != AstExprId.NONE)
								patchColumnarExpr(p, sc.guardExpr, module, inner, aliases, changes);
							patchColumnarExpr(p, sc.resultExpr, module, inner, aliases, changes);
						}
				}
				var def:AstExprId = body.exprArg1At(id);
				if (def != AstExprId.NONE)
					patchColumnarExpr(p, def, module, locals, aliases, changes);
			case KObjectLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i * 3 + 1), module, locals, aliases, changes);
			case KObjectInitializer | KRecordUpdate:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i * 3 + 1), module, locals, aliases, changes);
			case KArrayLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i), module, locals, aliases, changes);
			case KMapLiteral:
				var start = body.exprArg0At(id), count = body.exprArg1At(id);
				for (i in 0...count) {
					patchColumnarExpr(p, body.poolAt(start + i * 3), module, locals, aliases, changes);
					patchColumnarExpr(p, body.poolAt(start + i * 3 + 1), module, locals, aliases, changes);
				}
			case KArrayComprehension:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var inner = locals.bindTwo(keyName, valId < 0 ? null : body.strings[valId]);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					patchColumnarExpr(p, cond, module, inner, aliases, changes);
				patchColumnarExpr(p, body.exprArg1At(id), module, inner, aliases, changes);
			case KMapComprehension:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var meta = body.exprAuxAt(id);
				var keyName = body.strings[body.poolAt(meta)];
				var valId = body.poolAt(meta + 1);
				var inner = locals.bindTwo(keyName, valId < 0 ? null : body.strings[valId]);
				var cond:AstExprId = body.poolAt(meta + 2);
				if (cond != AstExprId.NONE)
					patchColumnarExpr(p, cond, module, inner, aliases, changes);
				patchColumnarExpr(p, body.exprArg1At(id), module, inner, aliases, changes);
				patchColumnarExpr(p, body.poolAt(meta + 3), module, inner, aliases, changes);
			case KCall:
				var name = body.strings[body.exprArg0At(id)];
				var start = body.exprArg1At(id), aux = body.exprAuxAt(id);
				var count = aux >= 0 ? (aux >>> 1) : body.poolAt(~aux);
				var refCode = aux >= 0 ? (aux & 1) : body.poolAt(~aux + 1);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i), module, locals, aliases, changes);
				if (p.needsRebuild)
					return;
				var first = compiler.core.QualifiedName.first(name);
				var localState = locals.get(first);
				var resolved:String;
				if (localState == false) {
					resolved = stored(name, aliases);
				} else {
					var hasLocal = localState != null;
					var imported = resolveOptionalExpressionAlias(name, aliases);
					if (!hasLocal && imported == null
						&& compiler.runtime.BuiltinMethods.staticReceiverOf(name) != null) {
						p.needsRebuild = true;
						return;
					}
					var builtin = (imported != null
						|| hasLocal) ? null : compiler.runtime.BuiltinMethods.staticOfPath(name);
					resolved = imported != null ? storedImport(name, imported, aliases,
						body.exprSpanAt(id)) : builtin != null ? builtin : stored(localState == true
						? module + "." + name : name,
						aliases);
				}
				if (resolved != name) {
					var base = id * AstBody.EXPR_STRIDE;
					var origRef = body.decodeReference(refCode);
					var newRefCode = p.encodeReference(compiler.syntax.Ast.AstReference.renamed(origRef, name));
					var metaOffset = p.appendPool2(count, newRefCode);
					p.setExprInt(base, p.internString(resolved));
					p.setExprInt(base + 2, ~metaOffset);
				}
			case KNativeLayoutQuery:
				patchColumnarType(p, body.exprArg1At(id), aliases, null, changes);
			case KKeyPathLiteral:
				var root = body.typeAt(body.exprArg0At(id));
				switch root {
					case NamedType(name):
						var candidate = name;
						while (candidate.length > 0) {
							var nextName = typeAlias(candidate, aliases);
							if (nextName != null) {
								var suffix = name.substr(candidate.length);
								if (suffix.length > 0) {
									p.needsRebuild = true;
									return;
								}
								if (nextName != name)
									p.patchType(body.exprArg0At(id), NamedType(nextName));
								break;
							}
							candidate = compiler.core.QualifiedName.parentOrEmpty(candidate);
						}
					default:
						patchColumnarType(p, body.exprArg0At(id), aliases, null, changes);
				}
			case KClosureCall:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i), module, locals, aliases, changes);
			case KMethodCall:
				patchColumnarExpr(p, body.exprArg0At(id), module, locals, aliases, changes);
				var meta = body.exprAuxAt(id);
				if (meta >= 0) {
					var start = body.poolAt(meta), count = body.poolAt(meta + 1);
					for (i in 0...count)
						patchColumnarExpr(p, body.poolAt(start + i), module, locals, aliases, changes);
				}
			case KNew:
				var origTypeName = body.strings[body.exprArg0At(id)];
				var typeName = resolveTypeName(origTypeName, aliases);
				if (typeName != origTypeName) {
					p.ensureColumns();
					p.setExprInt(id * AstBody.EXPR_STRIDE, p.internString(typeName));
				}
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count)
					patchColumnarExpr(p, body.poolAt(start + i), module, locals, aliases, changes);
			case KNewGeneric:
				var origTypeName = body.strings[body.exprArg0At(id)];
				var typeName = resolveTypeName(origTypeName, aliases);
				if (typeName != origTypeName) {
					p.ensureColumns();
					p.setExprInt(id * AstBody.EXPR_STRIDE, p.internString(typeName));
				}
				var meta = body.exprArg1At(id);
				var tStart = body.poolAt(meta), tCount = body.poolAt(meta + 1);
				for (i in 0...tCount)
					patchColumnarType(p, body.poolAt(tStart + i), aliases, null, changes);
				var aStart = body.poolAt(meta + 2), aCount = body.poolAt(meta + 3);
				for (i in 0...aCount)
					patchColumnarExpr(p, body.poolAt(aStart + i), module, locals, aliases, changes);
			case KNewArray:
				patchColumnarType(p, body.exprArg0At(id), aliases, null, changes);
				patchColumnarExpr(p, body.exprArg1At(id), module, locals, aliases, changes);
			case KNewMap:
				patchColumnarType(p, body.exprArg0At(id), aliases, null, changes);
				patchColumnarType(p, body.exprArg1At(id), aliases, null, changes);
			case KLambda:
				var coldData = body.cold;
				var lamTable = coldData == null ? null : coldData.lambdas;
				if (lamTable == null) {
					p.needsRebuild = true;
					return;
				}
				var lamIdx = body.exprArg0At(id);
				var lam = lamTable[lamIdx];
				var lamAliases = aliases;
				var lamGeneric = lam.generic;
				if (lamGeneric != null && lamAliases != null) {
					lamAliases = copyAliases(lamAliases);
					for (parameter in lamGeneric.parameters)
						lamAliases.set(parameter, parameter);
				}
				for (arg in lam.arguments) {
					if (arg.defaultValue != AstExprId.NONE)
						patchColumnarExpr(p, arg.defaultValue, module, locals, lamAliases, changes);
					patchColumnarType(p, arg.type, lamAliases, null, changes);
				}
				var bodyScope = bindColumnarArguments(locals, body, lam.arguments);
				patchColumnarBlockWithScope(p, body.exprArg1At(id), body.exprAuxAt(id), module, bodyScope,
					bodyScope != locals, lamAliases, changes);
				if (lamGeneric != null) {
					var markC = changes.count;
					var nextConstraints = rewriteConstraints(lamGeneric.constraints, lamAliases,
						lamGeneric.parameters, changes);
					if (changes.count > markC)
						p.patchLambda(lamIdx, new AstBodyLambda(lam.arguments, lam.identity, lam.isInline, lam.isNamed,
							{parameters: lamGeneric.parameters, constraints: nextConstraints ?? []}, lam.isAsync));
				}
			default:
				p.needsRebuild = true;
		}
	}

	static function bindColumnarArguments(locals:LocalScope, body:AstBody,
			arguments:Array<AstBodyArgument>):LocalScope {
		if (arguments.length == 0)
			return locals;
		var scope = locals, owned = false;
		for (argument in arguments) {
			var name = body.strings[argument.name];
			if (scope.get(name) != false) {
				if (!owned) {
					scope = scope.child();
					owned = true;
				}
				scope.set(name, false);
			}
		}
		return scope;
	}

	static function columnarExpressionPath(body:AstBody, id:AstExprId, locals:LocalScope):Null<String> {
		var cur = id;
		while (body.exprKindAt(cur) == KMember)
			cur = body.exprArg0At(cur);
		if (body.exprKindAt(cur) != KVariable)
			return null;
		var root = body.strings[body.exprArg0At(cur)];
		if (root == "this" || root == "super")
			return null;
		if (!isUpperCase(root.charCodeAt(0)) && locals.exists(root))
			return null;
		return buildColumnarExpressionPath(body, id);
	}

	static function buildColumnarExpressionPath(body:AstBody, id:AstExprId):String {
		return switch body.exprKindAt(id) {
			case KVariable: body.strings[body.exprArg0At(id)];
			case KMember: buildColumnarExpressionPath(body,
				body.exprArg0At(id)) + "." + body.strings[body.exprArg1At(id)];
			default: "";
		};
	}

}
