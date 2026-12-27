package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.ffi.NativeLayout;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.NativeConvention;
import compiler.types.TypedAst.TypedNative;

/** A function's argument types, or its result type, as its native takes and gives them: its own type parameters erased. */
typedef ArgumentTypesResolver = (AstFunction) -> Array<CompilerType>;

typedef ResultTypeResolver = (AstFunction) -> CompilerType;

/** Projects extern and native declarations into the typed native boundary. */
class ExternTyper {
	final argumentTypes:ArgumentTypesResolver;
	final resultType:ResultTypeResolver;

	public function new(@:escaping argumentTypes:ArgumentTypesResolver, @:escaping resultType:ResultTypeResolver) {
		this.argumentTypes = argumentTypes;
		this.resultType = resultType;
	}

	public function typeExtern(fn:AstFunction, ?externalName:String, ?receiverType:CompilerType, ?defaultLibrary:String,
			?resultOverride:CompilerType,
			allowStubBody:Bool = false):TypedNative {
		// A function `@:hlNative` binds keeps its body, which is only checked (`AstFunctions.bindingNative`).
		if (!fn.body.isEmpty() && !compiler.syntax.AstFunctions.hasMetadata(fn, "hlNative")) {
			if (!allowStubBody)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Extern function "${fn.name}" cannot have a body',
					fn.span);
			// In a class whose `@:hlNative` names a library every static is a native, so its body never runs: it may only be
			// the stub stock Haxe needs. Code there would be silently replaced by a native of the same name.
			if (!isStubBody(fn.body))
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					'Function "${fn.name}" is a native of its class\'s @:hlNative library, so its body never runs; '
					+ 'move it out of the class, or leave only a stub (`return null;`, another literal, or nothing)',
					fn.span);
		}
		var binding:Null<compiler.syntax.Ast.AstMetadata> = null,
			cBinding:Null<compiler.syntax.Ast.AstMetadata> = null,
			nonBlocking:Null<compiler.syntax.Ast.AstMetadata> = null;
		var metadata = fn.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlNative") {
					if (binding != null)
						fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
							'Extern function "${fn.name}" has duplicate @:hlNative metadata', entry.span);
					binding = entry;
				} else if (entry.name == "cNative") {
					if (cBinding != null)
						fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
							'Extern function "${fn.name}" has duplicate @:cNative metadata', entry.span);
					cBinding = entry;
				} else if (entry.name == "nonBlocking")
					nonBlocking = entry;
		if (binding != null && cBinding != null)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				'Extern function "${fn.name}" cannot combine @:hlNative and @:cNative', fn.span);
		if (binding == null && cBinding == null && defaultLibrary == null)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				'Extern function "${fn.name}" requires @:hlNative(library, symbol)', fn.span);
		var library = defaultLibrary, symbol = fn.name;
		var convention = NativeConvention.HashLinkNative;
		if (binding != null) {
			if (binding.arguments.length != 2)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "@:hlNative requires a library and symbol string",
					binding.span);
			var values = metadataStrings(binding, "@:hlNative arguments must be string literals");
			library = values[0];
			symbol = values[1];
		}
		if (cBinding != null) {
			if (cBinding.arguments.length != 3)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					"@:cNative requires library, symbol, and ABI signature strings", cBinding.span);
			var values = metadataStrings(cBinding, "@:cNative arguments must be string literals");
			library = values[0];
			symbol = values[1];
			convention = NativeConvention.CNative(values[2], nonBlocking == null);
			// The ABI signature gives each argument its C type, which an erased type parameter has none of.
			if (fn.typeParameters != null && fn.typeParameters.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					'Extern function "${fn.name}" has type parameters, which a @:cNative function cannot: its ABI signature gives each argument its C type',
					cBinding.span);
		}
		// Only a C function's call can leave the GC's blocking mode out: a HashLink native manages its own.
		if (nonBlocking != null && cBinding == null)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				'Extern function "${fn.name}" has @:nonBlocking without @:cNative',
				nonBlocking.span);
		var arguments = argumentTypes(fn);
		if (receiverType != null)
			arguments.unshift(receiverType);
		for (argument in arguments)
			if (NativeLayout.containsNativeLayoutType(argument))
				fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Native layout types cannot cross a foreign function boundary by value yet', fn.span);
		// An extern function has no body, so its result is always written: it does not need DeclarationIndex.resultType.
		var result:CompilerType = resultOverride != null ? resultOverride : resultType(fn);
		if (NativeLayout.containsNativeLayoutType(result))
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Native layout types cannot cross a foreign function boundary by value yet', fn.span);
		if (library == null)
			throw new compiler.core.InternalError('Extern function "${fn.name}" has no library');
		var resolvedLibrary:String = library;
		return {
			name: externalName == null ? fn.name : externalName,
			library: resolvedLibrary,
			symbol: symbol,
			arguments: arguments,
			result: result,
			convention: convention
		};
	}

	/** A native's stub body: nothing, or the return of a literal, cast or not (`return cast null;` where null is not a value). */
	public static function isStubBody(body:AstBody):Bool {
		var count = body.rootStatementCount();
		if (count == 0)
			return true;
		if (count != 1)
			return false;
		var stmt = body.rootStmtId(0);
		return switch body.stmtKindAt(stmt) {
			case SReturnVoid: true;
			case SReturn:
				var value:AstExprId = body.stmtArg0At(stmt);
				if (body.exprKindAt(value) == AstExprKind.KCast)
					value = body.exprArg0At(value);
				isLiteral(body.exprKindAt(value));
			default: false;
		};
	}

	static inline function isLiteral(kind:AstExprKind):Bool
		return switch kind {
			case KIntegerLiteral | KHexBitsLiteral | KInt64Literal | KFloatLiteral | KQuantityLiteral
				| KStringLiteral | KBoolLiteral
				| KNullLiteral: true;
			default: false;
		};

	/** Whether a declaration with `metadata` binds each of its functions to a native library. */
	public static function bindsLibrary(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool {
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlNative")
					return true;
		return false;
	}

	public function nativeLibrary(owner:String, metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Null<String> {
		var binding:Null<compiler.syntax.Ast.AstMetadata> = null;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlNative") {
					if (binding != null)
						fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
							'Extern declaration "$owner" has duplicate @:hlNative metadata', entry.span);
					binding = entry;
				}
		if (binding == null)
			return null;
		if (binding.arguments.length != 1)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "Declaration @:hlNative requires one library string",
				binding.span);
		return metadataStrings(binding, "Declaration @:hlNative library must be a string literal")[0];
	}

	function metadataStrings(metadata:compiler.syntax.Ast.AstMetadata, message:String):Array<String> {
		var values = [];
		for (argument in metadata.arguments)
			switch argument {
				case StringLiteral(value, _):
					values.push(value);
				default:
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, message, metadata.span);
			}
		return values;
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
