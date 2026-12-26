package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.TypeStatics;
import compiler.syntax.Ast.AstAbstract;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.InlineConstantEvaluator;
import compiler.types.NativeTypeDescriptor.NativeTypeQuantity;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.analysis.Scope;

/** Validated compile-time unit factors and canonical (1.0) unit for one `abstract(Float)` type. */
typedef ResolvedAbstractUnits = {
	final name:String;
	final factors:Map<String, Float>;
	final canonicalUnit:Null<String>;
}

/**
 * Validates `unit <suffix> = <const_expr>;` declarations on `abstract(Float)` types, resolves suffixed
 * `QuantityLiteral` expressions against in-scope unit declarations, and extracts `TypeInfoQuantity` metadata.
 */
@:access(compiler.types.typing.BodyTyper)
class AbstractUnits {
	/** Validates and caches all `unit` declarations on `decl`, returning null if `decl` declares none. */
	public static function validate(session:TypingSession, typer:BodyTyping,
			decl:AstAbstract):Null<ResolvedAbstractUnits> {
		var units = decl.units;
		if (units == null || units.length == 0)
			return null;
		var cached = session.constants.abstractUnits.get(decl.name);
		if (cached != null)
			return cached;
		if (session.constants.abstractUnitsInProgress.exists(decl.name))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Cyclic unit factor declaration in "${decl.name}"', decl.span);
		if (decl.values != null)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Unit declarations are only allowed inside plain abstract(Float) declarations', decl.span);
		if (decl.typeParameters.length > 0)
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Generic abstract "${decl.name}" cannot declare unit suffixes', decl.span);
		var underlying = session.declarations.resolve(decl.underlying, decl.span);
		if (!underlying.match(TFloat))
			fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Abstract "${decl.name}" declares unit suffixes, which require underlying type Float', decl.span);
		session.constants.abstractUnitsInProgress.set(decl.name, true);
		var factors:Map<String, Float> = [],
			canonicalUnit:Null<String> = null;
		try {
			for (unit in units) {
				var factor = evaluateFactor(session, typer, decl.name, unit.name, unit.factor, unit.span);
				if (!Math.isFinite(factor) || !(factor > 0.0))
					fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
						'Unit "${decl.name}.${unit.name}" factor must be a positive finite Float constant', unit.span);
				factors.set(unit.name, factor);
				if (canonicalUnit == null && factor == 1.0)
					canonicalUnit = unit.name;
			}
			session.constants.abstractUnitsInProgress.remove(decl.name);
		} catch (error:haxe.Exception) {
			session.constants.abstractUnitsInProgress.remove(decl.name);
			throw error;
		}
		var resolved:ResolvedAbstractUnits = {
			name: decl.name,
			factors: factors,
			canonicalUnit: canonicalUnit
		};
		session.constants.abstractUnits.set(decl.name, resolved);
		return resolved;
	}

	/**
	 * Resolves a suffixed numeric literal (`14mm`, `30deg`, `1.5in`, `5eV`) against all `abstract(Float)` types in scope
	 * (imports, wildcard imports, same-package and local types, and the expected contextual type), folding
	 * `parsed * factor` at compile time.
	 */
	public static function resolveQuantityLiteral(session:TypingSession, typer:BodyTyping, spelling:String,
			suffix:String, expectedType:Null<CompilerType>, span:SourceSpan):{
				type:CompilerType,
				value:Float
			} {
		var candidates:Array<String> = [];
		var filePath = span.file.path;
		if (session.unitScopes.hasFile(filePath)) {
			for (name in session.unitScopes.candidatesFor(filePath, suffix))
				candidates.push(name);
		} else {
			// Standalone `SemanticProgram.analyze` without `SemanticAssembly`: check same-file or root abstracts.
			for (decl in session.declarations.abstracts.withoutReads())
				if (declaresSuffix(decl, suffix)
					&& (decl.span.file.path == filePath || decl.name.indexOf(".") < 0))
					candidates.push(decl.name);
			candidates.sort(Reflect.compare);
		}
		var contextual = contextualAbstractName(expectedType),
			contextualMatch:Null<String> = null;
		if (contextual != null) {
			var decl = session.declarations.abstractDeclaration(contextual);
			if (decl != null && declaresSuffix(decl, suffix)) {
				contextualMatch = contextual;
				if (candidates.indexOf(contextual) < 0)
					candidates.push(contextual);
			}
		}
		var chosen:String = if (candidates.length == 0) {
			throw error(DiagnosticCode.LOOKUP_OR_DECLARATION, 'Unknown unit suffix "$suffix"', span);
		} else if (candidates.length == 1) {
			candidates[0];
		} else if (contextualMatch != null && candidates.indexOf(contextualMatch) >= 0) {
			contextualMatch;
		} else {
			candidates.sort(Reflect.compare);
			throw error(DiagnosticCode.LOOKUP_OR_DECLARATION,
				'Ambiguous unit suffix "$suffix": matches ${candidates.join(", ")}. Specify an explicit type to disambiguate',
				span);
		};
		var decl = session.declarations.abstractDeclaration(chosen);
		if (decl == null)
			fail(DiagnosticCode.LOOKUP_OR_DECLARATION, 'Unknown unit suffix "$suffix"', span);
		var recorder = session.declarations.reads;
		if (recorder != null)
			recorder.read(FactAspect.Shape, chosen);
		var resolved = validate(session, typer, decl);
		var factor = resolved == null ? null : resolved.factors.get(suffix);
		if (factor == null)
			fail(DiagnosticCode.LOOKUP_OR_DECLARATION, 'Unknown unit suffix "$suffix"', span);
		var normalized = StringTools.replace(spelling, "_", ""),
			parsed = Std.parseFloat(normalized),
			folded = parsed * factor;
		if (!Math.isFinite(folded))
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Quantity literal "$spelling$suffix" is not finite', span);
		return {
			type: TAbstract(DeclarationId.of(chosen), [], TFloat),
			value: folded
		};
	}

	/**
	 * Extracts `{ dimension, canonicalUnit }` for `typeInfo<T>()` when `type` is an `abstract(Float)` declaring
	 * `unit` members (with a canonical factor-`1.0` unit) and a `DIMENSION:String` constant.
	 */
	public static function quantityDescriptor(session:TypingSession, typer:BodyTyping,
			type:CompilerType):Null<NativeTypeQuantity> {
		var name = switch type {
			case TAbstract(declId, args, TFloat) if (args.length == 0): declId.name;
			default: null;
		};
		if (name == null)
			return null;
		var decl = session.declarations.abstractDeclaration(name);
		if (decl == null || decl.units == null || decl.units.length == 0)
			return null;
		var resolved = validate(session, typer, decl);
		if (resolved == null)
			return null;
		var canonicalUnit = resolved.canonicalUnit;
		if (canonicalUnit == null)
			return null;
		var storageName = TypeStatics.storageName(decl.name),
			storage = session.classDecls.get(storageName);
		if (storage == null)
			return null;
		var dimension:Null<String> = null;
		for (field in storage.fields)
			if (field.isStatic && field.name == "DIMENSION") {
				var init = field.initializer;
				if (init != null)
					switch init {
						case StringLiteral(value, _):
							dimension = value;
						default:
							var evaluated:Null<TypedExpression> = null;
							MemberAccess.allowed(session, () -> {
								var b = typer.pushBuilder();
								try {
									var typedId = typer.coerceId(typer.typeExpressionId(init, new Scope(), TString),
										TString, 'DIMENSION constant of "${decl.name}"',
										DiagnosticCode.ASSIGNMENT_OR_BINDING);
									evaluated = InlineConstantEvaluator.evaluateId(b, typedId);
									typer.abortBuilder();
								} catch (error:haxe.Exception) {
									typer.abortBuilder();
									throw error;
								}
								return 0;
							});
							if (evaluated != null)
								switch evaluated.expression {
									case TStringLiteral(value): dimension = value;
									default:
								}
					}
				break;
			}
		if (dimension == null || dimension.length == 0)
			return null;
		var recorder = session.declarations.reads;
		if (recorder != null) {
			recorder.read(FactAspect.Shape, decl.name);
			recorder.read(FactAspect.Initializer, storageName + ".DIMENSION");
		}
		return {
			dimension: dimension,
			canonicalUnit: canonicalUnit
		};
	}

	static function evaluateFactor(session:TypingSession, typer:BodyTyping, owner:String, unitName:String,
			factorExpr:compiler.syntax.Ast.AstExpression, span:SourceSpan):Float {
		var evaluated:Null<TypedExpression> = null;
		MemberAccess.allowed(session, () -> {
			var b = typer.pushBuilder();
			try {
				var typedId = typer.coerceId(typer.typeExpressionId(factorExpr, new Scope(), TFloat), TFloat,
					'unit "$owner.$unitName" factor', DiagnosticCode.ASSIGNMENT_OR_BINDING);
				evaluated = InlineConstantEvaluator.evaluateId(b, typedId);
				typer.abortBuilder();
			} catch (error:haxe.Exception) {
				typer.abortBuilder();
				throw error;
			}
			return 0;
		});
		if (evaluated == null)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Unit "$owner.$unitName" factor must be a compile-time constant Float', span);
		var numeric = extractFloatConstant(evaluated);
		if (numeric == null)
			fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Unit "$owner.$unitName" factor must be a compile-time constant Float', span);
		return numeric;
	}

	static function extractFloatConstant(expr:TypedExpression):Null<Float>
		return switch expr.expression {
			case TFloatLiteral(value): value;
			case TIntLiteral(value): value;
			case TIntToFloat(inner): extractFloatConstant(inner);
			case TAbiCast(inner) | TCast(inner) | TParameterConversion(inner, _): extractFloatConstant(inner);
			case TNegate(inner):
				var v = extractFloatConstant(inner);
				v == null ? null : -v;
			default: null;
		};

	static function contextualAbstractName(type:Null<CompilerType>):Null<String>
		return switch type {
			case null: null;
			case TNullable(inner): contextualAbstractName(inner);
			case TAbstract(name, args, TFloat) if (args.length == 0): name.name;
			default: null;
		};

	static function declaresSuffix(decl:AstAbstract, suffix:String):Bool {
		var units = decl.units;
		if (units == null)
			return false;
		for (unit in units)
			if (unit.name == suffix)
				return true;
		return false;
	}

	static function error(code:DiagnosticCode, message:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(code, message, span));

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw error(code, message, span);
}
