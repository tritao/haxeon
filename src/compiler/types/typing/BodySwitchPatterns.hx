package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.LambdaName;
import compiler.semantic.LambdaName.DeclaredLambda;
import compiler.semantic.SemanticSignature;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;

import compiler.syntax.Ast;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;
import compiler.syntax.AstPredicates;
import compiler.types.InlineConstantEvaluator;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.typing.calls.EnumCalls.EnumConstructorInfo;
import compiler.types.analysis.Scope;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedAst.TypedSwitchStep;
import compiler.types.TypedAst.TypedSwitchPredicate;
import compiler.types.TypedAst.TypedSwitchCase;
import compiler.types.TypedAst.TypedSwitchCoverageCase;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.switches.ExtractorPatterns;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArrayElementId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArrayPatternId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCasePattern;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCoverageCaseId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchPattern;
import compiler.types.typing.switches.SwitchTypingRules.SwitchPredicateId;
import compiler.types.typing.calls.VoidArguments;
import runtime.NumberText;
import runtime.ValueText;

/** Types function and expression bodies using the current compilation session. */

/** Switch pattern typing, case keys, and exhaustiveness coverage for `BodyTyper`. */
@:allow(compiler.types.typing)
class BodySwitchPatterns {
	/** The element type of an `Array<T>` or read-only array view (`ReadonlyArray<T>` / `haxe.ds.ReadOnlyArray<T>`). */
	static function arrayPatternElement(type:CompilerType):Null<CompilerType>
		return switch type {
			case TArray(element): element;
			case TAbstract(id, _, TArray(element))
				if (id.name == "std.collections.ReadonlyArray" || id.name == "haxe.ds.ReadOnlyArray"): element;
			default: null;
		};

	static function typeSwitchArrayPattern(typer:BodyTyper, value:AstExpression, expected:CompilerType,
			scope:Scope):Null<SwitchArrayPatternId> {
		return switch value {
			case ArrayLiteral(values, _):
				var element = arrayPatternElement(expected);
				element == null ? null : typeArrayPatternElements(typer, values, [for (_ in values) element], scope);
			default: null;
		};
	}

	/** The element patterns of an array or tuple pattern, the one at each index typed as `elementTypes` gives. */
	static function typeArrayPatternElements(typer:BodyTyper, values:Array<AstExpression>,
			elementTypes:Array<CompilerType>,
			scope:Scope):SwitchArrayPatternId {
		var b = typer.activeBuilder,
			elements:Array<SwitchArrayElementId> = [];
		for (index in 0...values.length) {
			var pattern = values[index], elementType = elementTypes[index];
			var capture = switchCapture(typer, pattern, elementType, scope),
				elementPattern = capture == null ? pattern : capture.pattern,
				isWildcard = isSwitchCatchAll(elementPattern),
				subjectBinding = capture != null ? capture.local : isWildcard
					? null : switchSubjectBinding(typer, elementPattern, elementType, scope),
				isCatchAll = isWildcard || (capture == null && subjectBinding != null),
				enumPattern = isCatchAll ? null : typeEnumPattern(typer, elementPattern, elementType, scope),
				typedValueId:TypedExprId = TypedExprId.NONE,
				constructorIndex = -1,
				bindings:Array<TypedSwitchBinding> = [],
				predicates:Array<SwitchPredicateId> = [];
			if (enumPattern != null) {
				typedValueId = enumPattern.valueId;
				constructorIndex = enumPattern.index;
				bindings = enumPattern.bindings;
				predicates = enumPattern.predicates;
			} else if (!isCatchAll) {
				typedValueId = requireCaseConstantId(typer, b,
					typer.coerceId(typePatternValueId(typer, elementPattern, scope, elementType),
					elementType, "array switch pattern", DiagnosticCode.PATTERN_OR_DEFER));
				var literal = enumLiteralId(b, typedValueId);
				if (literal != null)
					constructorIndex = literal.index;
			}
			elements.push({
				type: elementType,
				valueId: typedValueId,
				subjectBinding: subjectBinding,
				isCatchAll: isCatchAll,
				constructorIndex: constructorIndex,
				bindings: bindings,
				predicates: predicates
			});
		}
		return {elements: elements};
	}

	/**
	 * Classifies one case of a tuple switch, `switch [a, b]`: as in Haxe, a case is `_` or an array pattern with one element
	 * per subject element, each typed as its own element. The tuple itself is no value, so no case can bind it.
	 */
	static function switchTuplePattern(typer:BodyTyper, value:AstExpression, elementTypes:Array<CompilerType>,
			caseSpan:SourceSpan,
			scope:Scope):SwitchCasePattern {
		var arrayPattern:Null<SwitchArrayPatternId> = null;
		switch value {
			case Variable("_", _):
			case ArrayLiteral(values, span):
				if (values.length != elementTypes.length)
					BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
						'Tuple pattern has ${values.length} elements, but the switch subject has ${elementTypes.length}',
						span);
				arrayPattern = typeArrayPatternElements(typer, values, elementTypes, scope);
			case Variable(_, span), Capture(_, _, span):
				BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER, "Cannot bind matched tuple to variable, use _ instead",
					span);
			default:
				BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
					'Tuple switch case must be _ or an array pattern of ${elementTypes.length} elements',
					caseSpan);
		}
		return {
			value: value,
			subjectBinding: null,
			isCatchAll: arrayPattern == null,
			arrayPattern: arrayPattern,
			enumPattern: null
		};
	}

	static function switchArrayPatternKeyId(typer:BodyTyper, b:TypedBodyBuilder,
			pattern:SwitchArrayPatternId):Null<String> {
		var keys:Array<String> = [];
		for (element in pattern.elements) {
			if (element.isCatchAll || element.valueId == TypedExprId.NONE)
				return null;
			var key = switchCaseKeyId(typer, b, element.valueId, element.predicates);
			if (key == null)
				return null;
			keys.push(key);
		}
		return 'array:${keys.join(",")}';
	}

	static function typeEnumPattern(typer:BodyTyper, value:AstExpression, expected:CompilerType,
			scope:Scope):Null<SwitchPattern> {
		var b = typer.activeBuilder;
		return switch value {
			case Variable(name, span, reference):
				var info = patternConstructor(typer, name, span, reference, expected, scope);
				if (info == null || info.params.length != 0)
					return null;
				var instanceType = BodyTyper.enumInstance(expected) ?? CompilerTypes.bareInstance(NominalKind.Enum,
					DeclarationId.of(info.enumName)),
					valueId = b.emitEnumLiteral(info.enumName, info.index, instanceType, span);
				if (info.aliasName != null)
					b.attachExprExtra(valueId, TypedExprId.NONE, null, info.aliasName);
				{
					valueId: valueId,
					enumName: info.enumName,
					index: info.index,
					bindings: [],
					predicates: []
				};
			case Call(name, written, span, reference):
				var info = patternConstructor(typer, name, span, reference, expected, scope);
				if (info == null)
					return null;
				var instanceType = BodyTyper.enumInstance(expected) ?? CompilerTypes.bareInstance(NominalKind.Enum,
					DeclarationId.of(info.enumName)),
					bindings:Array<TypedSwitchBinding> = [],
					predicates:Array<SwitchPredicateId> = [],
					payload = constructorPayload(typer, info, name, written, instanceType, span);
				for (index in 0...payload.length) {
					var field = payload[index];
					typePayloadPattern(typer, field.pattern, field.type, field.abstractName, index, field.storageType,
						[],
						bindings,
						predicates, scope);
				}
				var valueId = b.emitEnumLiteral(info.enumName, info.index, instanceType, span);
				if (info.aliasName != null)
					b.attachExprExtra(valueId, TypedExprId.NONE, null, info.aliasName);
				{
					valueId: valueId,
					enumName: info.enumName,
					index: info.index,
					bindings: bindings,
					predicates: predicates
				};
			default: null;
		};
	}

	/**
	 * The payload patterns of `name(written)`, a pattern of the constructor `info` of `instanceType`: one per payload field, with
	 * the field's type, how the constructor stores it and the enum abstract whose value names match as constants there.
	 */
	static function constructorPayload(typer:BodyTyper, info:EnumConstructorInfo, name:String,
			written:Array<AstExpression>,
			instanceType:CompilerType, span:SourceSpan):Array<{
				pattern:AstExpression,
				type:CompilerType,
				storageType:CompilerType,
				abstractName:Null<String>
			}> {
		var types = [
			for (parameter in info.params)
				typer.enumParameterType(info.typeParameters, parameter, instanceType)
		];
		var patterns = VoidArguments.fill(written, types, Variable("_", span)),
			required = BodyTyper.requiredEnumParameters(info.params);
		if (patterns.length < required || patterns.length > info.params.length)
			BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
				'Enum switch case "$name" expects $required to ${info.params.length} bindings',
				span);
		return [
			for (index in 0...patterns.length)
				{
					pattern: patterns[index],
					type: types[index],
					storageType: typer.session.representation.enumStorageType(info.typeParameters, info.params[index],
						instanceType),
					abstractName: enumAbstractPatternName(typer, info.params[index].type)
				}
		];
	}

	/**
	 * Types `pattern` for the value of `type` that `path` reaches from payload field `index` of the matched constructor, which
	 * stores that field as `fieldStorageType`, adding what it binds and what it requires. Constructor, array and object patterns
	 * recurse into their parts, so they nest in any order (`Group([Circle(1), Dot])`).
	 */
	static function typePayloadPattern(typer:BodyTyper, pattern:AstExpression, type:CompilerType,
			abstractName:Null<String>, index:Int,
			fieldStorageType:CompilerType, path:Array<TypedSwitchStep>, bindings:Array<TypedSwitchBinding>,
			predicates:Array<SwitchPredicateId>, scope:Scope):Void {
		function bind(name:String, span:SourceSpan, ?temporary:compiler.syntax.Ast.TemporaryLocal):Void
			bindings.push({
				local: declarePatternName(typer, name, type, span, scope, temporary).local,
				type: type,
				fieldStorageType: fieldStorageType,
				index: index,
				path: path
			});
		function require(valueId:TypedExprId, arrayLength:Int, ?nestedConstructorIndex:Int):Void
			predicates.push({
				valueId: valueId,
				arrayLength: arrayLength,
				type: type,
				fieldStorageType: fieldStorageType,
				index: index,
				path: path,
				nestedConstructorIndex: nestedConstructorIndex
			});
		function part(pattern:AstExpression, partType:CompilerType, partAbstract:Null<String>,
				step:TypedSwitchStep):Void
			typePayloadPattern(typer, pattern, partType, partAbstract, index, fieldStorageType, path.concat([step]),
				bindings,
				predicates, scope);
		switch pattern {
			// `name = pattern` binds the whole value, then matches it against `pattern` as usual.
			case Capture(name, inner, span):
				bind(name, span);
				typePayloadPattern(typer, inner, type, abstractName, index, fieldStorageType, path, bindings,
					predicates,
					scope);
			case Variable("_", _):
			case Variable(name, span, reference):
				var constantName = enumAbstractPatternConstant(typer, abstractName, name),
					capture = constantName == null ? patternBindingName(typer, name, span, reference, type,
						scope) : null;
				if (capture != null)
					bind(capture, span);
				else
					require(typePayloadConstant(typer, pattern, type, constantName), -1);
			case TemporaryVariable(local, span):
				bind(local.name, span, local);
			case Call(name, written, span, reference):
				var info = patternConstructor(typer, name, span, reference, type, scope);
				if (info == null) {
					require(typePayloadConstant(typer, pattern, type, null), -1);
					return;
				}
				require(TypedExprId.NONE, -1, info.index);
				var payload = constructorPayload(typer, info, name, written,
					BodyTyper.enumInstance(type) ?? CompilerTypes.bareInstance(NominalKind.Enum,
					DeclarationId.of(info.enumName)),
					span);
				for (field in 0...payload.length)
					part(payload[field].pattern, payload[field].type, payload[field].abstractName,
						EnumField(type, info.index, field, payload[field].storageType));
			case ObjectLiteral(fields, span):
				switch type {
					case TAnonymous(_, expectedFields):
						for (field in fields) {
							var expectedField = ExpressionTyper.anonymousField(expectedFields, field.name);
							if (expectedField == null)
								BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
									'Unknown anonymous field "${field.name}" in enum pattern',
									field.span);
							else {
								StructureProperties.requireRead(expectedField, field.span);
								if (StructureProperties.callsGetter(expectedField))
									typer.session.runtimeDependencyTracker.record(typer.session.currentContext.name,
										StdlibNames.DYNAMIC_ACCESS);
								part(field.value, expectedField.type, null,
									ObjectField(type, field.name, expectedField.type));
							}
						}
					default:
						BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
							"Anonymous object payload patterns require an anonymous value", span);
				}
			case ArrayLiteral(values, span):
				var elementType = arrayPatternElement(type);
				if (elementType != null) {
					var stored = path.length == 0 ? fieldStorageType : stepStorageType(path[path.length - 1]),
						storedElement = arrayPatternElement(stored),
						elementStorage = storedElement != null ? storedElement : elementType;
					require(TypedExprId.NONE, values.length);
					for (element in 0...values.length)
						part(values[element], elementType, null, ArrayElement(type, element, elementStorage));
				} else {
					BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER, "Array payload pattern requires an Array value",
						span);
				}
			default:
				require(typePayloadConstant(typer, pattern, type, null), -1);
		}
	}

	static function stepStorageType(step:TypedSwitchStep):CompilerType
		return switch step {
			case EnumField(_, _, _, storageType), ObjectField(_, _, storageType),
				ArrayElement(_, _, storageType): storageType;
		};

	/** A constant payload pattern of `type`: the enum abstract value `constantName` names, when given, or `value` itself. */
	static function typePayloadConstant(typer:BodyTyper, value:AstExpression, type:CompilerType,
			constantName:Null<String>):TypedExprId {
		var resolvedValue = switch value {
			case Variable(_, span, reference) if (constantName != null): Variable(constantName, span, reference);
			default: value;
		};
		var b = typer.activeBuilder;
		return requireCaseConstantId(typer, b,
			typer.coerceId(typePatternValueId(typer, resolvedValue, new Scope(), type), type,
			"enum payload pattern", DiagnosticCode.PATTERN_OR_DEFER));
	}

	/** Classifies one case pattern, declaring the names it binds in `scope`. */
	static function switchCasePattern(typer:BodyTyper, value:AstExpression, expected:CompilerType,
			scope:Scope):SwitchCasePattern {
		var capture = switchCapture(typer, value, expected, scope),
			pattern = capture == null ? value : capture.pattern,
			isWildcard = isSwitchCatchAll(pattern),
			subjectBinding = capture != null ? capture.local : isWildcard ? null : switchSubjectBinding(typer, pattern,
				expected,
				scope), // A bare name binds and matches everything; a capture binds and still matches its pattern.
			isCatchAll = isWildcard || (capture == null && subjectBinding != null),
			arrayPattern = isCatchAll ? null : typeSwitchArrayPattern(typer, pattern, expected, scope),
			enumPattern = isCatchAll || arrayPattern != null ? null : typeEnumPattern(typer, pattern, expected, scope);
		return {
			value: pattern,
			subjectBinding: subjectBinding,
			isCatchAll: isCatchAll,
			arrayPattern: arrayPattern,
			enumPattern: enumPattern
		};
	}

	/**
	 * Declares a name a pattern binds. The pattern of `value.match(pattern)` binds none, as in Haxe: its result is a Bool, so a
	 * name it bound would be out of scope where it could be read.
	 */
	static function declarePatternName(typer:BodyTyper, name:String, type:CompilerType, span:SourceSpan, scope:Scope,
			?temporary:compiler.syntax.Ast.TemporaryLocal):compiler.types.analysis.Scope.LocalBinding {
		rejectMatchPatternVariable(typer, span);
		if (scope.definesHere(name))
			BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER, 'Variable $name is bound multiple times', span);
		var binding = scope.define(name, type, span, true, null, false, null, temporary);
		var recorded = typer.patternNames;
		if (recorded != null)
			recorded.push({name: name, type: type, span: span, binding: binding});
		typer.bindCell(binding, type);
		return binding;
	}

	/** Enters the switch at `span` rewritten from structure patterns, whose tuple reads the fields at `columns`, until `leave`. */
	static function enterStructureSwitch(typer:BodyTyper, span:SourceSpan, columns:Array<String>):Void
		typer.context.ensureStructureSwitches().push({span: span, columns: columns});

	static function leaveStructureSwitch(typer:BodyTyper):Void {
		var switches = typer.context.structureSwitches;
		if (switches != null)
			switches.pop();
	}

	/** The fields the tuple of the switch at `span` reads, when it was rewritten from structure patterns. */
	static function structureSwitchColumns(typer:BodyTyper, span:SourceSpan):Null<Array<String>> {
		var switches = typer.context.structureSwitches;
		if (switches != null)
			for (entry in switches)
				if (entry.span == span)
					return entry.columns;
		return null;
	}

	/** Fails when `span`, a name a pattern binds, is in the pattern of `value.match(pattern)`. */
	static function rejectMatchPatternVariable(typer:BodyTyper, span:SourceSpan):Void {
		var patterns = typer.context.postfixMatchPatterns;
		if (patterns != null)
			for (pattern in patterns)
				if (pattern.file.origin == span.file.origin && pattern.start <= span.start && span.end <= pattern.end)
					BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
						"Pattern variables are not allowed in .match patterns", span);
	}

	/**
	 * Fails when the body's resolver names another declaration than the scope does for the local `name`, referenced as
	 * `referenceName` at `span`. A reference the resolver did not see (syntax the typer built) is not compared.
	 */

	/** Declares a name a pattern binds to the enum payload at `index`. */
	/**
	 * A case written `name = pattern`: declares `name` as the matched subject and returns the pattern still to match, or null for
	 * any other case.
	 */
	static function switchCapture(typer:BodyTyper, value:AstExpression, expected:CompilerType, scope:Scope):Null<{
		local:TypedLocal,
		pattern:AstExpression
	}> {
		return switch value {
			case Capture(name, pattern, span):
				switch pattern {
					case Capture(_, _, innerSpan): BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
						"A case value can be captured by only one name",
						innerSpan);
					default:
				}
				{
					local: declarePatternName(typer, name, expected, span, scope).local, pattern: pattern
				};
			default: null;
		};
	}

	static function switchSubjectBinding(typer:BodyTyper, value:AstExpression, expected:CompilerType,
			scope:Scope):Null<TypedLocal> {
		return switch value {
			case Variable(name, span, reference):
				var capture = patternBindingName(typer, name, span, reference, expected, scope);
				capture == null ? null : declarePatternName(typer, capture, expected, span, scope).local;
			// A temporary the typer put in the pattern binds, whatever its name.
			case TemporaryVariable(local, span):
				declarePatternName(typer, local.name, expected, span, scope, local).local;
			default: null;
		}
	}

	/** Bare lowercase names bind unless the matcher finds a constructor or a compile-time constant. */
	static function patternBindingName(typer:BodyTyper, name:String, span:SourceSpan, reference:Null<AstReference>,
			expected:CompilerType,
			scope:Scope):Null<String> {
		var capture = AstPredicates.patternCaptureName(name, reference);
		if (capture == null || patternConstructor(typer, name, span, reference, expected, scope) != null
			|| expectedEnumAbstractDeclaresValue(typer, expected, capture))
			return null;
		if (!scope.hasVisibleLocal(capture)) {
			if (isEnumAbstractValueName(typer, name, span))
				return null;
			var owner = typer.context.lexicalOwner,
				field = owner == null ? null : BodyMemberTyper.findStaticFieldNullable(typer, owner, capture);
			if (field != null && typer.inlineConstantResolver.resolve(field.owner, capture, span) != null)
				return null;
			if (name != capture) {
				var target = compiler.core.QualifiedName.parentOrEmpty(name);
				if (typer.inlineConstantResolver.resolve(target, compiler.core.QualifiedName.last(name), span) != null
					|| enumAbstractPatternConstant(typer, typer.session.enumAbstractName(target), name) != null)
					return null;
			}
		}
		return capture;
	}

	static function typePatternValueId(typer:BodyTyper, value:AstExpression, scope:Scope,
			expected:CompilerType):TypedExprId {
		try
			return typer.typeExpressionId(value, scope, expected)
		catch (error:CompileError) {
			switch value {
				case Variable(name, span,
					reference) if (!name.contains(".") && AstPredicates.patternCaptureName(name, reference) == null
					&& error.diagnostic.message == 'Unknown variable "$name"'):
					BodyTyper.fail(error.diagnostic.code,
						'Unknown identifier : $name, pattern variables must be lower-case or with `var ` prefix', span);
				default:
			}
			throw error;
		}
	}

	static function requireCaseConstantId(typer:BodyTyper, b:TypedBodyBuilder, id:TypedExprId):TypedExprId {
		if (constantPatternKeyId(typer, b, id) == null)
			BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
				'A case value is a constant, an enum constructor or null; compare any other value in a guard ("case v if (v == value)")',
				b.exprSpanAt(id));
		return id;
	}

	/**
	 * The enum constructor a case pattern names, resolved as Haxe's matcher resolves it: a bare name is first looked up
	 * among the constructors of the enum the subject holds, so it wins over a constructor of the same name in another
	 * enum; otherwise the name resolves as in any expression, where a local or a static field shadows a constructor.
	 * Null when the name is no enum constructor. A constructor whose enum the subject cannot hold is an error, as in
	 * Haxe, rather than a pattern matching by constructor index.
	 */
	static function patternConstructor(typer:BodyTyper, name:String, span:SourceSpan, reference:Null<AstReference>,
			expected:CompilerType,
			scope:Scope):Null<EnumConstructorInfo> {
		var expectedEnum = BodyTyper.enumName(expected);
		if (reference != null && reference.isBare) {
			var sourceName = reference.written ?? name;
			if (expectedEnum != null) {
				var own = typer.enumCaseInfo(expectedEnum + "." + BodyTyper.lastPathSegment(sourceName));
				if (own != null)
					return own;
			}
			// Likewise a value of the enum abstract the subject holds wins; it is then matched as a constant.
			if (expectedEnumAbstractDeclaresValue(typer, expected, BodyTyper.lastPathSegment(sourceName)))
				return null;
			var owner = typer.context.lexicalOwner;
			if (scope.hasVisibleLocal(sourceName) || (owner != null
				&& BodyMemberTyper.findStaticFieldNullable(typer, owner, sourceName) != null))
				return null;
		}
		var info = name.contains(".") ? typer.enumCaseInfo(name) : fileEnumCaseInfo(typer, name, span);
		if (info != null && info.enumName != expectedEnum) {
			var found:CompilerType = CompilerTypes.bareInstance(NominalKind.Enum, DeclarationId.of(info.enumName)),
				foundName = compiler.semantic.SemanticSignature.display(found),
				expectedName = compiler.semantic.SemanticSignature.display(expected),
				constructorName = BodyTyper.lastPathSegment(name);
			if (!typer.isAssignable(found, expected))
				BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
					'$foundName should be $expectedName: the case pattern names constructor "$constructorName" of $foundName, but the value matched is $expectedName',
					span);
			// Haxe matches a constructor against a Dynamic value too; here only a value known to be of an enum can be matched.
			BodyTyper.fail(DiagnosticCode.PATTERN_OR_DEFER,
				'Constructor "$constructorName" of $foundName cannot be matched against a value of type $expectedName; give the matched value its enum type',
				span);
		}
		return info;
	}

	/** The constructor a bare name picks out among the enums declared in the file it is written in. */
	static function fileEnumCaseInfo(typer:BodyTyper, name:String, span:SourceSpan):Null<EnumConstructorInfo> {
		for (entry in typer.session.enumsInFile(span.file.path))
			for (index in 0...entry.declaration.cases.length) {
				var enumCase = entry.declaration.cases[index];
				if (enumCase.name == name)
					return {
						enumName: entry.name,
						index: index,
						params: enumCase.params,
						typeParameters: entry.declaration.typeParameters
					};
			}
		return null;
	}

	static function expectedEnumAbstractDeclaresValue(typer:BodyTyper, expected:CompilerType, valueName:String):Bool {
		var declaration = switch expected {
			case TAbstract(name, _,
				_) | TNullable(TAbstract(name, _, _)): typer.session.enumAbstractDecls.getById(name.symbol);
			default: null;
		};
		if (declaration != null) {
			var values = declaration.values;
			if (values != null)
				for (value in values)
					if (value.name == valueName)
						return true;
		}
		return false;
	}

	/** Whether the bare `name` is a value of an enum abstract visible without a qualifier where `span` is (`findBareEnumAbstract`). */
	static function isEnumAbstractValueName(typer:BodyTyper, name:String, span:SourceSpan):Bool
		return BodyMemberTyper.findBareEnumAbstract(typer, name, span) != null;

	static function isSwitchCatchAll(value:AstExpression):Bool
		return switch value {
			case Variable(name, _): name == "_";
			default: false;
		};

	/** The enum abstract a payload of `type` holds, `Null<Kind>` included, whose value names a pattern matches as constants. */
	static function enumAbstractPatternName(typer:BodyTyper, type:AstType):Null<String>
		return switch type {
			case NullableType(inner): enumAbstractPatternName(typer, inner);
			case NamedType(name), AppliedType(name, _): typer.session.enumAbstractName(name);
			default: null;
		};

	static function enumAbstractPatternConstant(typer:BodyTyper, abstractName:Null<String>, name:String):Null<String> {
		if (abstractName == null)
			return null;
		var declaration = typer.session.enumAbstractDecls.get(abstractName);
		if (declaration == null)
			return null;
		var memberName = BodyTyper.lastPathSegment(name);
		var values = declaration.values;
		if (values != null)
			for (value in values)
				if (value.name == memberName)
					return abstractName + "." + memberName;
		return null;
	}

	static function enumPatternKeyId(typer:BodyTyper, b:TypedBodyBuilder, name:String, index:Int,
			predicates:Array<SwitchPredicateId>):String {
		if (predicates.length == 0)
			return 'enum:$name:$index';
		var keys = [
			for (predicate in predicates)
				'${predicate.index}:${switchPredicateKeyId(typer, b, predicate)}'
		];
		return 'enum:$name:$index:${keys.join(",")}';
	}

	static function switchPredicateKeyId(typer:BodyTyper, b:TypedBodyBuilder, predicate:SwitchPredicateId):String {
		var path = [for (step in predicate.path)
			switch step {
				case EnumField(_, constructorIndex, fieldIndex, _): '$constructorIndex.$fieldIndex';
				case ObjectField(_, name, _): '.$name';
				case ArrayElement(_, index, _): '[$index]';
			}].join("/");
		var constraint = if (predicate.nestedConstructorIndex != null) 'enum:${predicate.nestedConstructorIndex}'
			else if (predicate.arrayLength >= 0)
			'array-length:${predicate.arrayLength}' else {
				var valueId = predicate.valueId;
				if (valueId == TypedExprId.NONE)
					throw new InternalError("Equality payload predicate has no value");
				ValueText.of(constantPatternKeyId(typer, b, valueId));
			};
		return path.isEmpty() ? constraint : 'path:$path:$constraint';
	}

	static function boolCaseKey(typer:BodyTyper, value:TypedExpression):Null<String>
		return switch value.expression {
			case TBoolLiteral(v): 'bool:$v';
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): boolCaseKey(typer, inner);
			default: null;
		};

	static function switchCaseKeyId(typer:BodyTyper, b:TypedBodyBuilder, id:TypedExprId,
			predicates:Array<SwitchPredicateId>):Null<String>
		return switch b.exprKindAt(id) {
			case KIntLiteral: 'int:${b.exprArg0At(id)}';
			case KStringLiteral: 'string:${b.stringAt(b.exprArg0At(id))}';
			case KBoolLiteral: 'bool:${b.exprArg0At(id) != 0}';
			case KEnumLiteral: enumPatternKeyId(typer, b, b.stringAt(b.exprArg0At(id)), b.exprArg1At(id), predicates);
			case KNullLiteral: "null";
			case KNullableWrap | KCast | KAbiCast | KParameterConversion:
				switchCaseKeyId(typer, b, b.exprArg0At(id), predicates);
			default: null;
		};

	static function enumLiteral(value:TypedExpression):Null<{name:String, index:Int}>
		return switch value.expression {
			case TEnumLiteral(name, index): {name: name, index: index};
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): enumLiteral(inner);
			default: null;
		};

	static function enumLiteralId(b:TypedBodyBuilder, id:TypedExprId):Null<{name:String, index:Int}>
		return switch b.exprKindAt(id) {
			case KEnumLiteral: {name: b.stringAt(b.exprArg0At(id)), index: b.exprArg1At(id)};
			case KNullableWrap | KCast | KAbiCast | KParameterConversion: enumLiteralId(b, b.exprArg0At(id));
			default: null;
		};

	static function constantPatternKeyId(typer:BodyTyper, b:TypedBodyBuilder, id:TypedExprId):Null<String>
		return switch b.exprKindAt(id) {
			case KIntLiteral: 'int:${b.exprArg0At(id)}';
			case KInt64Literal: 'int64:${b.exprArg0At(id)}:${b.exprArg1At(id)}';
			case KFloatLiteral: 'float:${b.floatAt(b.exprArg0At(id))}';
			case KIntToFloat:
				var inner = b.exprArg0At(id);
				b.exprKindAt(inner) == KIntLiteral ? 'float:${b.exprArg0At(inner)}' : null;
			case KBoolLiteral: 'bool:${b.exprArg0At(id) != 0}';
			case KStringLiteral: 'string:${b.stringAt(b.exprArg0At(id))}';
			case KEnumLiteral: 'enum:${b.stringAt(b.exprArg0At(id))}:${b.exprArg1At(id)}';
			case KNullLiteral: "null";
			case KNullableWrap | KCast | KAbiCast | KParameterConversion: constantPatternKeyId(typer, b,
				b.exprArg0At(id));
			default: null;
		};

	static function constantPatternKey(typer:BodyTyper, value:TypedExpression):Null<String>
		return switch value.expression {
			case TIntLiteral(v): 'int:$v';
			case TInt64Literal(high, low): 'int64:$high:$low';
			case TFloatLiteral(v): 'float:$v';
			case TIntToFloat(inner): switch inner.expression {
					case TIntLiteral(v): 'float:$v';
					default: null;
				};
			case TBoolLiteral(v): 'bool:$v';
			case TStringLiteral(v): 'string:$v';
			case TEnumLiteral(name, index): 'enum:$name:$index';
			case TNullLiteral: "null";
			case TNullableWrap(inner): constantPatternKey(typer, inner);
			case TCast(inner), TAbiCast(inner), TParameterConversion(inner, _): constantPatternKey(typer, inner);
			default: null;
		};

	/**
	 * Whether the unguarded `cases` match every value of the enum `type` that its constructor `constructorIndex` makes. It is
	 * Maranget's usefulness check over the arms' argument patterns, which are rebuilt as trees from their predicates and split
	 * one position at a time: a position of an enum, Bool or closed enum abstract is covered value by value, any other only by
	 * a wildcard, and an array or structure pattern covers no value for certain. Null is not among the values; whether one
	 * must be matched is SwitchNullCoverage's question.
	 */
	static function enumCaseCoveredId(typer:BodyTyper, b:TypedBodyBuilder, type:CompilerType, constructorIndex:Int,
			cases:Array<SwitchCoverageCaseId>):Bool {
		var argumentTypes = constructorArgumentTypes(typer, type, constructorIndex);
		if (argumentTypes == null)
			return false;
		var rows:Array<Array<CoverageNode>> = [];
		for (switchCase in cases) {
			if (switchCase.guarded)
				continue;
			if (switchCase.isCatchAll || (switchCase.constructorIndex == constructorIndex
				&& switchCase.predicates.length == 0))
				return true;
			if (switchCase.constructorIndex != constructorIndex)
				continue;
			var row = [for (_ in argumentTypes) new CoverageNode()];
			for (predicate in switchCase.predicates)
				placeCoveragePredicateId(typer, b, row, predicate);
			rows.push(row);
		}
		return patternsCover(typer, rows, argumentTypes);
	}

	static function enumCaseCovered(typer:BodyTyper, type:CompilerType, constructorIndex:Int,
			cases:Array<TypedSwitchCoverageCase>):Bool {
		var argumentTypes = constructorArgumentTypes(typer, type, constructorIndex);
		if (argumentTypes == null)
			return false;
		var rows:Array<Array<CoverageNode>> = [];
		for (switchCase in cases) {
			if (switchCase.guarded)
				continue;
			if (switchCase.isCatchAll || (switchCase.constructorIndex == constructorIndex
				&& switchCase.predicates.length == 0))
				return true;
			if (switchCase.constructorIndex != constructorIndex)
				continue;
			var row = [for (_ in argumentTypes) new CoverageNode()];
			for (predicate in switchCase.predicates)
				placeCoveragePredicate(typer, row, predicate);
			rows.push(row);
		}
		return patternsCover(typer, rows, argumentTypes);
	}

	/** The argument types of the enum `type`'s constructor `constructorIndex`, or null when it has none such. */
	static function constructorArgumentTypes(typer:BodyTyper, type:CompilerType,
			constructorIndex:Int):Null<Array<CompilerType>> {
		var id = BodyTyper.enumId(type),
			declaration = id == null ? null : typer.session.enumDecls.getById(id.symbol);
		if (declaration == null || constructorIndex < 0 || constructorIndex >= declaration.cases.length)
			return null;
		var instance = BodyTyper.enumInstance(type);
		return [
			for (parameter in declaration.cases[constructorIndex].params)
				typer.enumParameterType(declaration.typeParameters, parameter, instance)
		];
	}

	/** Records `predicate` in an arm's argument patterns `row`, at its argument and nested path. */
	static function placeCoveragePredicateId(typer:BodyTyper, b:TypedBodyBuilder, row:Array<CoverageNode>,
			predicate:SwitchPredicateId):Void {
		var node = coveragePredicateNode(typer, row, predicate.index, predicate.path, predicate.arrayLength,
			predicate.nestedConstructorIndex, predicate.type);
		if (node == null)
			return;
		var valueId = predicate.valueId,
			literal = valueId == TypedExprId.NONE ? null : enumLiteralId(b, valueId);
		node.key = literal != null ? 'enum:${literal.index}' : valueId == TypedExprId.NONE
			? null : constantPatternKeyId(typer, b,
			valueId);
		if (node.key == null)
			node.opaque = true;
	}

	static function placeCoveragePredicate(typer:BodyTyper, row:Array<CoverageNode>,
			predicate:TypedSwitchPredicate):Void {
		var node = coveragePredicateNode(typer, row, predicate.index, predicate.path, predicate.arrayLength,
			predicate.nestedConstructorIndex, predicate.type);
		if (node == null)
			return;
		var value = predicate.value,
			literal = value == null ? null : enumLiteral(value);
		node.key = literal != null ? 'enum:${literal.index}' : value == null ? null : constantPatternKey(typer, value);
		if (node.key == null)
			node.opaque = true;
	}

	static function coveragePredicateNode(typer:BodyTyper, row:Array<CoverageNode>, index:Int,
			path:Array<TypedSwitchStep>, arrayLength:Int,
			nested:Null<Int>, type:CompilerType):Null<CoverageNode> {
		if (index < 0 || index >= row.length)
			return null;
		var node = row[index];
		for (step in path)
			switch step {
				case EnumField(_, constructorIndex, fieldIndex, _)
					if (node.key == 'enum:$constructorIndex' && fieldIndex < node.arguments.length):
					node = node.arguments[fieldIndex];
				default:
					// Arrays and objects are not split into cases: an arm constraining their parts covers what it covers.
					node.opaque = true;
					return null;
			}
		if (arrayLength >= 0) {
			node.opaque = true;
			return null;
		}
		if (nested != null) {
			var arguments = constructorArgumentTypes(typer, type, nested);
			node.key = 'enum:$nested';
			node.arguments = arguments == null ? [] : [for (_ in arguments) new CoverageNode()];
			return null;
		}
		return node;
	}

	/** Whether `rows` match every tuple of non-null values of `types`. */
	static function patternsCover(typer:BodyTyper, rows:Array<Array<CoverageNode>>, types:Array<CompilerType>):Bool {
		if (types.length == 0)
			return rows.length > 0;
		if (rows.length == 0)
			return false;
		var rest = types.slice(1),
			values = finiteValueKeys(typer, types[0]),
			open = [for (row in rows) if (row[0].isWildcard()) row.slice(1)];
		// A position every row leaves open, or one with infinitely many values, is covered by its wildcards alone.
		if (values == null || open.length == rows.length)
			return patternsCover(typer, open, rest);
		for (value in values) {
			var argumentTypes = value.startsWith("enum:") ? constructorArgumentTypes(typer, types[0],
				NumberText.parseIntPrefix(value.removePrefix("enum:"))
				?? throw new InternalError('No constructor index in "$value"')) ?? []
				: [],
				specialized:Array<Array<CoverageNode>> = [];
			for (row in rows) {
				var node = row[0];
				if (node.isWildcard() || (!node.opaque && node.key == value))
					specialized.push((node.arguments.length == argumentTypes.length ? node.arguments : [
						for (_ in argumentTypes) new CoverageNode()
					]).concat(row.slice(1)));
			}
			if (!patternsCover(typer, specialized, argumentTypes.concat(rest)))
				return false;
		}
		return true;
	}

	/**
	 * The keys of every value of a finite type, as `enumCaseCovered` matches an argument against them: `enum:N` for each
	 * constructor of an enum, `bool:true` and `bool:false`, or a closed enum abstract's declared values. Null for any other
	 * type. A null need not be among them: whether one must be matched is SwitchNullCoverage's question.
	 */
	static function finiteValueKeys(typer:BodyTyper, type:CompilerType):Null<Array<String>> {
		switch type {
			case TBool | TNullable(TBool):
				return ["bool:true", "bool:false"];
			default:
		}
		var id = BodyTyper.enumId(type);
		if (id != null) {
			var declaration = typer.session.enumDecls.getById(id.symbol);
			return (declaration == null
				|| declaration.cases.length == 0) ? null : [for (index in 0...declaration.cases.length) 'enum:$index'];
		}
		var closed = closedEnumAbstractValues(typer, type);
		return closed == null || closed.length == 0 ? null : [for (value in closed) if (value.key != "null") value.key];
	}

	/**
	 * The type a switch over `subject` compares its constant cases as: Int, String, Bool, or an enum abstract over Int or
	 * String, each also nullable, when `case null` is matched apart from the value. Null for subjects without constant cases.
	 */
	static function switchConstantType(typer:BodyTyper, subject:CompilerType):Null<CompilerType>
		return switch subject {
			case TInt | TString | TBool: subject;
			case TNullable(inner): switchConstantType(typer, inner);
			default: EnumAbstractValues.switchable(typer.session, subject) ? subject : null;
		};

	/**
	 * The declared values of a closed enum abstract, keyed as switch cases are (`int:N`, `string:S`), or null when `type`
	 * is not one. Flags combine their values, so their switches have no fixed set to cover.
	 */
	/**
	 * What a switch over a closed `type` throws for a value none of its cases name: an `UnmatchedValue` when the standard
	 * library has it, else its message, as a catch tests a thrown value through `haxe.Exception` only when there is one.
	 */
	static function unmatchedValueId(typer:BodyTyper, type:CompilerType, span:SourceSpan):TypedExprId {
		var b = typer.activeBuilder,
			messageId = b.emitStringLiteral('Unmatched ${compiler.semantic.SemanticSignature.display(type)} value',
				TString, span);
		if (!typer.session.hasClass(StdlibNames.UNMATCHED_VALUE))
			return messageId;
		var mark = b.markExprs();
		b.pushExpr(messageId);
		return b.emitNewIds(StdlibNames.UNMATCHED_VALUE, true, b.commitExprs(mark), 1,
			CompilerTypes.bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.UNMATCHED_VALUE)), span);
	}

	/** What a switch over `type` that leaves out `missing` reports: a raw-value enum's are cases, as any enum's. */
	static function missingEnumAbstractValues(typer:BodyTyper, type:CompilerType, missing:Array<String>):String {
		var raw = switch type {
			case TAbstract(name, _, _) | TNullable(TAbstract(name, _, _)):
				var declaration = typer.session.declarations.abstracts.getById(name.symbol);
				declaration != null && declaration.isRawEnum == true;
			default: false;
		};
		return raw ? 'Enum switch is missing cases: ${missing.join(", ")}'
			: 'Enum abstract switch is missing values: ${missing.join(", ")}';
	}

	static function closedEnumAbstractValues(typer:BodyTyper, type:CompilerType):Null<Array<{name:String,
		key:String}>> {
		switch type {
			case TNullable(inner):
				var values = closedEnumAbstractValues(typer, inner);
				if (values != null)
					values.push({name: "null", key: "null"});
				return values;
			default:
		}
		var id = switch type {
			case TAbstract(name, _, _): name;
			default: null;
		};
		var declaration = id == null ? null : typer.session.enumAbstractDecls.getById(id.symbol);
		if (declaration == null || FlagsGenerator.conforms(typer.session, declaration))
			return null;
		var values = [];
		var declValues = declaration.values;
		if (declValues != null)
			for (value in declValues) {
				var key = constantPatternKey(typer, EnumAbstractValues.raw(typer, declaration, value));
				if (key == null)
					return null;
				values.push({name: value.name, key: key});
			}
		return values;
	}

	/**
	 * Whether `cases` cover every value of an enum (each constructor) or Bool (`true` and `false`) subject. A null subject need not
	 * be matched, as in Haxe: an enum fails with a null access, and a `Null<Bool>` is read as `false`.
	 */
	static function exhaustiveSwitch(typer:BodyTyper, type:CompilerType, cases:Array<TypedSwitchCase>):Bool {
		switch type {
			case TBool | TNullable(TBool):
				var seen:Map<String, Bool> = [];
				for (switchCase in cases)
					for (arm in switchCase.arms)
						if (arm.guard == null) {
							if (arm.isCatchAll)
								return true;
							var key = boolCaseKey(typer, arm.value);
							if (key != null)
								seen.set(key, true);
						}
				return seen.exists("bool:true") && seen.exists("bool:false");
			default:
		}
		var resolvedEnumId = BodyTyper.enumId(type);
		if (resolvedEnumId == null)
			return false;
		var enumDecl = typer.session.enumDecls.getById(resolvedEnumId.symbol);
		if (enumDecl == null)
			return false;
		var coverageCases:Array<TypedSwitchCoverageCase> = [for (switchCase in cases) for (arm in switchCase.arms)
			{
				constructorIndex: arm.constructorIndex,
				subjectBinding: arm.subjectBinding,
				isCatchAll: arm.isCatchAll,
				guarded: arm.guard != null,
				predicates: arm.predicates
			}];
		for (index in 0...enumDecl.cases.length)
			if (!enumCaseCovered(typer, type, index, coverageCases))
				return false;
		return true;
	}

	static function exhaustiveSwitchArmsId(typer:BodyTyper, b:TypedBodyBuilder, type:CompilerType,
			cases:Array<{arms:Array<SwitchArmId>}>):Bool {
		switch type {
			case TBool | TNullable(TBool):
				var seen:Map<String, Bool> = [];
				for (switchCase in cases)
					for (arm in switchCase.arms)
						if (arm.guardId == TypedExprId.NONE) {
							if (arm.isCatchAll)
								return true;
							var key = switchCaseKeyId(typer, b, arm.valueId, []);
							if (key != null)
								seen.set(key, true);
						}
				return seen.exists("bool:true") && seen.exists("bool:false");
			default:
		}
		var resolvedEnumId = BodyTyper.enumId(type);
		if (resolvedEnumId == null)
			return false;
		var enumDecl = typer.session.enumDecls.getById(resolvedEnumId.symbol);
		if (enumDecl == null)
			return false;
		var coverageCases:Array<SwitchCoverageCaseId> = [for (switchCase in cases) for (arm in switchCase.arms)
			{
				constructorIndex: arm.constructorIndex,
				subjectBinding: arm.subjectBinding,
				isCatchAll: arm.isCatchAll,
				guarded: arm.guardId != TypedExprId.NONE,
				predicates: arm.predicates
			}];
		for (index in 0...enumDecl.cases.length)
			if (!enumCaseCoveredId(typer, b, type, index, coverageCases))
				return false;
		return true;
	}

}

private class CoverageNode {
	/** The value matched there: `enum:N` for a constructor, a constant's key; null for a wildcard or binding. */
	public var key:Null<String> = null;

	/** A constructor's argument patterns, by field index. */
	public var arguments:Array<CoverageNode> = [];

	/** A pattern the check does not take apart (an array or structure pattern), which covers no value for certain. */
	public var opaque = false;

	public function new() {}

	public function isWildcard():Bool
		return !opaque && key == null;
}

/** The signature a body is typed against (`BodyTyper.bodySignature`). */
