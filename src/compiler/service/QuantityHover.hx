package compiler.service;

import std.text.StringBuilder;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.doc.Documentation.DocumentationTools;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticModel;
import compiler.semantic.SemanticProgram;
import compiler.service.LanguageService.SymbolDocumentation;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstDimension;
import compiler.syntax.Ast.AstDimensionExpr;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstUnit;
import compiler.syntax.Ast.AstVisibility;
import compiler.syntax.Parser;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable.TokenId;
import compiler.types.DimensionAlgebra;
import compiler.types.Type.CompilerType;
import runtime.NumberText;
import runtime.ValueText;

/** Resolved quantity/dimension/unit hover label and documentation target. */
typedef QuantityHoverResult = {
	final label:String;
	final docState:Null<ModuleState>;
	final docFile:Null<SourceFile>;
	final docSpan:Null<SourceSpan>;
	final fallbackDocSpan:Null<SourceSpan>;
}

/**
 * Editor hover and type-display helpers for physical quantities, suffixed unit literals (`14mm`, `30deg`),
 * `dimension` declarations, `unit` members, and anonymous sparse `TQuantity(dims)` expressions (`Length^4 (m^4)`).
 */
@:allow(compiler.service)
class QuantityHover {
	/**
	 * Formats `type` for editor hover: anonymous sparse `TQuantity(dims)` prints readable dimension notation
	 * paired with canonical unit symbols when every base dimension has a canonical unit in scope
	 * (e.g. `Length^4 (m^4)`, `Pixel / Length (px / m)`).
	 */
	public static function formatType(service:LanguageService, state:ModuleState, type:CompilerType):String
		return switch type {
			case TQuantity(dims):
				var dimText = DimensionAlgebra.display(dims),
					unitByDim = baseDimensionUnits(service, state);
				if (unitByDim != null && dims.length > 0) {
					var allMapped = true;
					for (factor in dims)
						if (!unitByDim.exists(factor.dimension.name)) {
							allMapped = false;
							break;
						}
					if (allMapped) {
						var unitText = DimensionAlgebra.display(dims,
							dim -> unitByDim.get(dim.name) ?? QualifiedName.last(dim.name));
						if (unitText != dimText)
							return '$dimText ($unitText)';
					}
				}
				dimText;
			default:
				LanguageService.compilerTypeName(type);
		};

	/** Resolves hover information for `dimension` declarations, `unit` members, dimension clauses, and quantity literals. */
	public static function hoverAt(service:LanguageService, state:ModuleState, ast:AstProgram,
			model:Null<SemanticModel>, position:Int):Null<QuantityHoverResult> {
		var dimensions = ast.dimensions;
		if (dimensions != null)
			for (dim in dimensions) {
				var nameSpan = dim.nameSpan ?? dim.span;
				if (position >= dim.span.start && position <= nameSpan.end)
					return {
						label: dimensionSignature(dim),
						docState: state,
						docFile: state.source,
						docSpan: dim.span,
						fallbackDocSpan: null
					};
			}
		for (decl in ast.abstracts) {
			var units = decl.units;
			if (units != null)
				for (unit in units)
					if (position >= unit.span.start && position <= unit.nameSpan.end)
						return {
							label: unitSignature(state, decl, unit),
							docState: state,
							docFile: state.source,
							docSpan: unit.span,
							fallbackDocSpan: null
						};
			var dimExpr = decl.dimension;
			if (dimExpr != null) {
				var hit = findDimRef(dimExpr, position);
				if (hit != null)
					return dimRefHover(service, state, ast, decl, hit);
			}
		}
		var tokens = service.tokensOf(state);
		if (tokens != null)
			for (index in 0...tokens.length) {
				var tok = TokenId.ofRow(index);
				var start = tokens.start(tok);
				if (start > position)
					break;
				if (tokens.kind(tok) == TokenKind.QuantityLiteral && position <= tokens.end(tok))
					return quantityLiteralHover(service, state, ast, model, tokens.text(tok), position);
			}
		return null;
	}

	/** Loads documentation for a `QuantityHoverResult`, falling back to its parent declaration if empty. */
	public static function documentationOf(service:LanguageService,
			hit:QuantityHoverResult):Null<SymbolDocumentation> {
		var primary = readDocumentation(service, hit.docState, hit.docFile, hit.docSpan);
		if (primary != null && primary.lines.length > 0)
			return primary;
		if (hit.fallbackDocSpan != null) {
			var fallback = readDocumentation(service, hit.docState, hit.docFile, hit.fallbackDocSpan);
			if (fallback != null && fallback.lines.length > 0)
				return fallback;
		}
		return primary;
	}

	static function readDocumentation(service:LanguageService, state:Null<ModuleState>, file:Null<SourceFile>,
			span:Null<SourceSpan>):Null<SymbolDocumentation> {
		if (span == null)
			return null;
		if (state != null)
			return service.documentationFor(state, span);
		if (file != null)
			return DocumentationTools.forSpan(file, DocumentationTools.scan(file), span);
		return null;
	}

	static function dimensionSignature(dim:AstDimension):String {
		var prefix = switch dim.visibility {
			case AstVisibility.Private: "private ";
			case AstVisibility.Internal: "internal ";
			default: "";
		};
		return '${prefix}dimension ${dim.name}';
	}

	static function unitSignature(state:ModuleState, decl:AstAbstract, unit:AstUnit):String {
		var factorSpan = Parser.expressionSpan(unit.factor),
			factorText = state.source.slice(factorSpan.start, factorSpan.end).trim(),
			factor = evalFactor(unit.factor),
			canonicalUnit = findCanonicalUnit(decl);
		if (factor != null && canonicalUnit != null)
			return 'unit ${unit.name} = $factorText (${formatNumber(factor)} $canonicalUnit)';
		if (factor != null)
			return 'unit ${unit.name} = $factorText (${formatNumber(factor)})';
		return 'unit ${unit.name} = $factorText';
	}

	static function findDimRef(expr:AstDimensionExpr, position:Int):Null<{name:String, span:SourceSpan}>
		return switch expr {
			case DimOne(_): null;
			case DimRef(name, span):
				position >= span.start && position <= span.end ? {name: name, span: span} : null;
			case DimMul(left, right, _), DimDiv(left, right, _):
				findDimRef(left, position) ?? findDimRef(right, position);
			case DimPow(base, _, _):
				findDimRef(base, position);
		};

	static function dimRefHover(service:LanguageService, state:ModuleState, ast:AstProgram, decl:AstAbstract,
			hit:{name:String, span:SourceSpan}):Null<QuantityHoverResult> {
		var semantic = service.compiler.state.semanticProgram;
		var targetName = hit.name;
		if (semantic != null) {
			var canonicalAbstract = semantic.declarations.abstracts.withoutReads()
				.get(ModuleCanonicalizer.declaredTypePath(state.name, ast, decl.name));
			if (canonicalAbstract != null && canonicalAbstract.dimension != null) {
				var canonicalHit = findDimRef(canonicalAbstract.dimension, hit.span.start);
				if (canonicalHit != null)
					targetName = canonicalHit.name;
			}
			var dimDecl = semantic.declarations.dimensions.withoutReads().get(targetName);
			if (dimDecl != null)
				return {
					label: 'dimension ${QualifiedName.last(dimDecl.name)}',
					docState: service.compiler.moduleForPath(dimDecl.span.file.path),
					docFile: dimDecl.span.file,
					docSpan: dimDecl.span,
					fallbackDocSpan: null
				};
			var absDecl = semantic.declarations.abstracts.withoutReads().get(targetName);
			if (absDecl != null)
				return {
					label: 'abstract ${QualifiedName.last(absDecl.name)}(Float)',
					docState: service.compiler.moduleForPath(absDecl.span.file.path),
					docFile: absDecl.span.file,
					docSpan: absDecl.span,
					fallbackDocSpan: null
				};
		}
		var localDims = ast.dimensions;
		if (localDims != null)
			for (dim in localDims)
				if (dim.name == hit.name)
					return {
						label: dimensionSignature(dim),
						docState: state,
						docFile: state.source,
						docSpan: dim.span,
						fallbackDocSpan: null
					};
		return null;
	}

	static function quantityLiteralHover(service:LanguageService, state:ModuleState, ast:AstProgram,
			model:Null<SemanticModel>, literalText:String, position:Int):Null<QuantityHoverResult> {
		var parts = Parser.splitQuantityLiteral(literalText),
			suffix = parts.suffix,
			semantic = service.compiler.state.semanticProgram;
		var decl:Null<AstAbstract> = resolveLiteralAbstract(semantic, state, ast, model, suffix, position);
		if (decl == null)
			return null;
		var matchedUnit:Null<AstUnit> = null;
		if (decl.units != null)
			for (unit in decl.units)
				if (unit.name == suffix) {
					matchedUnit = unit;
					break;
				}
		if (matchedUnit == null)
			return null;
		var factor = evalFactor(matchedUnit.factor);
		if (factor == null)
			return null;
		var normalized = parts.spelling.replace("_", ""),
			parsed = NumberText.parseFloat(normalized),
			canonicalValue = parsed * factor;
		if (!Math.isFinite(canonicalValue))
			return null;
		var canonicalUnit = findCanonicalUnit(decl),
			shortName = QualifiedName.last(decl.name),
			formatted = formatNumber(canonicalValue),
			label = canonicalUnit != null ? '$shortName ($formatted $canonicalUnit)' : '$shortName ($formatted)';
		return {
			label: label,
			docState: service.compiler.moduleForPath(decl.span.file.path),
			docFile: decl.span.file,
			docSpan: matchedUnit.span,
			fallbackDocSpan: decl.span
		};
	}

	static function resolveLiteralAbstract(semantic:Null<SemanticProgram>, state:ModuleState, ast:AstProgram,
			model:Null<SemanticModel>, suffix:String, position:Int):Null<AstAbstract> {
		if (semantic != null) {
			var abstracts = semantic.declarations.abstracts.withoutReads();
			if (model != null) {
				var indexedType = model.index.typeAt(position);
				if (indexedType != null)
					switch indexedType {
						case TAbstract(declId, args, TFloat) if (args.length == 0):
							var found = abstracts.get(declId.name);
							if (found != null && declaresSuffix(found, suffix))
								return found;
						default:
					}
			}
			var candidates:Array<String> = [];
			if (semantic.unitScopes.hasFile(state.source.path)) {
				candidates = semantic.unitScopes.candidatesFor(state.source.path, suffix);
			} else {
				for (decl in abstracts)
					if (declaresSuffix(decl, suffix)
						&& (decl.span.file.path == state.source.path || !decl.name.contains(".")))
						candidates.push(decl.name);
			}
			if (candidates.length == 1)
				return abstracts.get(candidates[0]);
		}
		var localMatches:Array<AstAbstract> = [];
		for (decl in ast.abstracts)
			if (declaresSuffix(decl, suffix))
				localMatches.push(decl);
		return localMatches.length == 1 ? localMatches[0] : null;
	}

	static function baseDimensionUnits(service:LanguageService, state:ModuleState):Null<Map<String, String>> {
		var semantic = service.compiler.state.semanticProgram;
		if (semantic == null)
			return null;
		var result:Map<String, String> = [],
			declarations = semantic.declarations,
			abstracts = declarations.abstracts.withoutReads();
		function register(decl:AstAbstract):Void {
			if (decl.dimension == null || decl.units == null || decl.units.length == 0)
				return;
			var dims = declarations.dimensionOfAbstract(decl.name);
			if (dims == null || dims.length != 1 || dims[0].exponent != 1)
				return;
			var dimName = dims[0].dimension.name;
			if (result.exists(dimName))
				return;
			var canonical = findCanonicalUnit(decl);
			if (canonical != null)
				result.set(dimName, canonical);
		}
		if (semantic.unitScopes.hasFile(state.source.path))
			for (name in semantic.unitScopes.ofFile(state.source.path)) {
				var decl = abstracts.get(name);
				if (decl != null)
					register(decl);
			}
		for (decl in abstracts)
			register(decl);
		return result;
	}

	static function declaresSuffix(decl:AstAbstract, suffix:String):Bool {
		var units = decl.units;
		if (units == null)
			return false;
		for (unit in units)
			if (unit.name == suffix)
				return true;
		return false;
	}

	static function findCanonicalUnit(decl:AstAbstract):Null<String> {
		var units = decl.units;
		if (units == null)
			return null;
		for (unit in units) {
			var factor = evalFactor(unit.factor);
			if (factor != null && factor == 1.0)
				return unit.name;
		}
		return null;
	}

	/** Evaluates a pure compile-time numeric constant expression used in `unit <suffix> = <expr>;`. */
	public static function evalFactor(expr:AstExpression):Null<Float>
		return switch expr {
			case FloatLiteral(value, _): value;
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case Negate(inner, _):
				var v = evalFactor(inner);
				v == null ? null : -v;
			case Add(left, right, _):
				var a = evalFactor(left), b = evalFactor(right);
				a == null || b == null ? null : a + b;
			case Sub(left, right, _):
				var a = evalFactor(left), b = evalFactor(right);
				a == null || b == null ? null : a - b;
			case Mul(left, right, _):
				var a = evalFactor(left), b = evalFactor(right);
				a == null || b == null ? null : a * b;
			case Div(left, right, _):
				var a = evalFactor(left), b = evalFactor(right);
				a == null || b == null || b == 0.0 ? null : a / b;
			case Member(Variable("Math" | "std.Math", _), "PI", _): Math.PI;
			case Variable("Math.PI" | "std.Math.PI", _): Math.PI;
			case AnnotatedExpression(_, inner, _): evalFactor(inner);
			default: null;
		};

	/**
	 * Deterministic 6-significant-digit formatting (like C `%.6g`) avoiding IEEE-754 decimal tail noise
	 * (`0.014` -> `"0.014"`, `400.0` -> `"400"`, `30 * pi / 180` -> `"0.523599"`, `1.27` -> `"1.27"`).
	 */
	public static function formatNumber(value:Float):String {
		if (!Math.isFinite(value))
			return ValueText.of(value);
		if (value == 0.0)
			return "0";
		var sign = value < 0.0 ? "-" : "",
			abs = Math.abs(value),
			exp = Math.floor(Math.log(abs) / Math.log(10.0)),
			scale = Math.pow(10.0, exp),
			mantissa = abs / scale;
		// Guard against floating-point log10 boundary drift (e.g. `1000.0` giving `exp == 2` and `mantissa == 10.0`).
		if (mantissa >= 10.0) {
			mantissa /= 10.0;
			exp++;
		} else if (mantissa < 1.0) {
			mantissa *= 10.0;
			exp--;
		}
		var rounded = Math.round(mantissa * 100000.0);
		if (rounded >= 1000000) {
			rounded = 100000;
			exp++;
		}
		var digits = '$rounded';
		while (digits.byteLength() < 6)
			digits = "0" + digits;
		if (exp >= -4 && exp < 6) {
			if (exp < 0) {
				var trimmed = stripTrailingZeros(digits);
				var zeros = new StringBuilder();
				for (_ in 0...(-exp - 1))
					zeros.appendChar("0".code);
				return sign + "0." + zeros.toString() + trimmed;
			}
			var split = exp + 1;
			var at = digits.utf8Bytes().textIndex(split),
				intPart = digits.slice(digits.startIndex(), at),
				fracPart = stripTrailingZeros(digits.slice(at));
			return fracPart.isEmpty() ? sign + intPart : sign + intPart + "." + fracPart;
		}
		var second = digits.indexAfter(digits.startIndex()),
			lead = digits.slice(digits.startIndex(), second),
			rest = stripTrailingZeros(digits.slice(second));
		return sign + lead + (rest.isEmpty() ? "" : "." + rest) + "e" + exp;
	}

	static function stripTrailingZeros(digits:String):String {
		var bytes = digits.utf8Bytes(), end = bytes.length;
		while (end > 0 && bytes.get(end - 1) == "0".code)
			end--;
		return digits.slice(digits.startIndex(), bytes.textIndex(end));
	}
}
