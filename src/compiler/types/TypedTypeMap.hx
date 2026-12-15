package compiler.types;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst;
import haxe.ds.ReadOnlyArray;

/**
 * A copy of typed code with every type in it passed through `map`: the types of expressions, declarations, captures, switch
 * patterns and catches, and the types inside the functions a body made (its lambdas). The typer uses it to replace the type
 * variables a body filled (`Monomorphs`) once the body is typed, so no type variable reaches what follows the typer.
 */
@:nullSafety(Strict)
class TypedTypeMap {
	final map:CompilerType->CompilerType;

	/** The helper calls named provisionally while their type had an empty type variable, by their settled names. */
	final names:Null<Map<String, String>>;

	/** The values written as provisional locals before what they are made of was known, by the local. */
	final values:Null<Map<TypedLocal, TypedBody.TypedBodyBuilder->TypedBody.TypedExprId>>;

	/** `settlement` is what settling a frame decided for code typed before it settled (`MonomorphFrames.settleUses`). */
	public function new(@:escaping map:CompilerType->CompilerType,
			?settlement:compiler.types.typing.MonomorphFrames.FrameSettlement) {
		this.map = map;
		names = settlement == null || compiler.core.Maps.isEmpty(settlement.names) ? null : settlement.names;
		values = settlement == null || compiler.core.Maps.isEmpty(settlement.values) ? null : settlement.values;
	}

	public function type(value:CompilerType):CompilerType
		return map(value);

	/**
	 * The name `value` has in the copy, where it names a function, a lambda's environment, a cell or a generated class: itself,
	 * unless a subclass renames (`GenericElaboration`, which gives a generic body's names after the function it makes).
	 */
	public function name(value:String):String
		return value;

	/** The local `value` is in the copy: itself, unless a subclass renames it as `name` does. */
	public function local(value:TypedLocal):TypedLocal
		return value;

	function optionalLocal(value:Null<TypedLocal>):Null<TypedLocal>
		return value == null ? null : local(value);

	/** Whether `mapTypedBody` releases the body it decodes: a subclass copying a body it must keep returns false. */
	function releasesSource():Bool
		return true;

	public function statements(list:Array<TypedStatement>):Array<TypedStatement>
		return [for (item in list) statement(item)];

	/** Subclasses that rewrite expression structure (e.g. `GenericElaboration`) override this to return true. */
	function isStructuralMap():Bool
		return false;

	/**
	 * Maps all types inside `body` in-place when no structural rewrite is needed (monomorph settling),
	 * avoiding AST decode/clone/re-encode. Falls back to `decode -> statements -> encode` only for
	 * structural subclasses or object literals whose fields gained an optional `TNullableWrap`.
	 */
	public function mapTypedBody(body:TypedBody):TypedBody {
		if (isStructuralMap() || writesValues(body)) {
			var mapped = statements(body.decode());
			if (releasesSource())
				body.release();
			return TypedBody.encode(mapped);
		}
		// Check if any non-dynamic KObjectLiteral requires wrapping a field value in TNullableWrap.
		var eCount = body.exprCount;
		for (id in 0...eCount) {
			if (body.exprKindAt(id) == KObjectLiteral && body.exprArg1At(id) == 0) {
				var mappedType = map(body.types[body.exprTypeAt(id)]);
				switch mappedType {
					case TAnonymous(_, recordFields):
						var meta = body.exprAuxAt(id);
						if (meta >= 0) {
							var start = body.poolAt(meta), count = body.poolAt(meta + 1);
							for (f in 0...count) {
								var fieldName = body.strings[body.poolAt(start + f * 2)];
								var valId = body.poolAt(start + f * 2 + 1);
								var valType = map(body.types[body.exprTypeAt(valId)]);
								for (record in recordFields)
									if (record.name == fieldName && record.optional
										&& !TypeRelations.equals(valType, record.type)
										&& TypeRelations.equals(CompilerTypes.nullable(valType), record.type)) {
										var mapped = statements(body.decode());
										body.release();
										return TypedBody.encode(mapped);
									}
							}
						}
					default:
				}
			}
		}
		// In-place map of the body's type pool.
		var types = body.types;
		for (i in 0...types.length)
			types[i] = map(types[i]);
		// Update object literal record names and provisional helper call names in-place.
		var renamed = names;
		for (id in 0...eCount) {
			var kind = body.exprKindAt(id);
			if (kind == KObjectLiteral && body.exprArg1At(id) == 0) {
				switch types[body.exprTypeAt(id)] {
					case TAnonymous(newName, _):
						var oldId = body.exprArg0At(id);
						if (body.strings[oldId] != newName)
							body.setExprArg0At(id, internBodyString(body, newName));
					default:
				}
			} else if (kind == KCall && renamed != null) {
				var oldId = body.exprArg0At(id);
				var replacement = renamed.get(body.strings[oldId]);
				if (replacement != null && replacement != body.strings[oldId])
					body.setExprArg0At(id, internBodyString(body, replacement));
			}
		}
		// Map cold side-tables if present.
		var cold = body.cold;
		if (cold != null) {
			var layouts = cold.copyLayouts;
			if (layouts != null)
				for (i in 0...layouts.length)
					layouts[i] = copyLayout(layouts[i]);
			var extras = cold.extras;
			if (extras != null)
				for (i in 0...extras.length) {
					var ex = extras[i];
					if (ex.parameterSource != null)
						extras[i] = new TypedBody.TypedBodyExtra(ex.stableFlowValue, ex.mapKeySource, ex.storageType,
							ex.semanticReference, parameterSource(ex.parameterSource));
				}
			var arms = cold.switchArms;
			if (arms != null)
				for (i in 0...arms.length) {
					var arm = arms[i];
					var newArr:Null<Array<TypedBody.TypedBodySwitchArrayElement>> = arm.arrayPattern == null ? null : [
						for (el in arm.arrayPattern)
							new TypedBody.TypedBodySwitchArrayElement(el.type, el.valueExpr, el.subjectBinding,
							el.isCatchAll, el.constructorIndex, bindings(el.bindings),
							bodyPredicates(el.predicates))
					];
					arms[i] = new TypedBody.TypedBodySwitchArm(arm.valueExpr, arm.subjectBinding, newArr,
						arm.isCatchAll, arm.guardExpr, arm.enumName, arm.constructorIndex, bindings(arm.bindings),
						bodyPredicates(arm.predicates), arm.spanFile, arm.spanStart, arm.spanEnd);
				}
		}
		return body;
	}

	/** Whether `body` reads a provisional local whose value this map writes. */
	function writesValues(body:TypedBody):Bool {
		var written = values;
		if (written == null)
			return false;
		for (id in 0...body.exprCount)
			if (body.exprKindAt(id) == KLocal && written.exists(body.locals[body.exprArg0At(id)]))
				return true;
		return false;
	}

	static function internBodyString(body:TypedBody, value:String):Int {
		var list = body.strings;
		for (i in 0...list.length)
			if (list[i] == value)
				return i;
		if (list.length == 0) {
			body.strings = [value];
			return 0;
		}
		var id = list.length;
		list.push(value);
		return id;
	}

	function bodyPredicates(list:ReadOnlyArray<TypedBody.TypedBodySwitchPredicate>):ReadOnlyArray<TypedBody.TypedBodySwitchPredicate>
		return list.length == 0 ? list : [
			for (p in list)
				new TypedBody.TypedBodySwitchPredicate(p.valueExpr, p.arrayLength, p.type, p.fieldStorageType,
				p.index, steps(p.path), p.nestedConstructorIndex)
		];

	public function typedFunction(fn:TypedFunction):TypedFunction {
		var existingBody = fn.body;
		var compactBody:Null<TypedBody> = null;
		var mapped:Array<TypedStatement> = [];
		if (existingBody != null) {
			compactBody = mapTypedBody(existingBody);
		} else {
			mapped = statements(fn.statements);
		}
		var origin = fn.origin, owner = fn.owner, dispatchEntry = fn.dispatchEntry;
		return {name: name(fn.name),
			role: switch fn.role {
				case ProviderFunction(subject, operation): ProviderFunction(map(subject), cast name(operation));
				default: fn.role;
			},
				origin: origin == null ? null : name(origin),
				originKind: fn.originKind,
				typeArguments: fn.typeArguments == null ? null : [for (argument in fn.typeArguments) map(argument)],
				owner: owner == null ? null : name(owner),
				physicalOwner: fn.physicalOwner,
				isStatic: fn.isStatic,
				isConstructor: fn.isConstructor,
				isInline: fn.isInline,
				isKept: fn.isKept,
				isExposed: fn.isExposed,
				isNullSafe: fn.isNullSafe,
				arguments: [for (argument in fn.arguments) {
					local: local(argument.local), type: map(argument.type), filledByCallee: argument.filledByCallee
				}],
				result: map(fn.result),
				dispatchEntry: dispatchEntry == null ? null : name(dispatchEntry),
				statements: compactBody != null ? [] : mapped,
				body: compactBody,
				cells: cells(fn.cells),
				cellCaptures: cellCaptures(fn.cellCaptures),
				span: fn.span,
				warnings: fn.warnings};
	}

	/** The cells of a function (`TypedFunction.cells`) in the copy: the same map where nothing in it is renamed. */
	public function cells(cells:Map<TypedLocal, String>):Map<TypedLocal, String> {
		var renamed:Null<Map<TypedLocal, String>> = null;
		for (cellLocal => cellClass in cells)
			if (local(cellLocal) != cellLocal || name(cellClass) != cellClass) {
				renamed = [];
				break;
			}
		if (renamed == null)
			return cells;
		for (cellLocal => cellClass in cells)
			renamed.set(local(cellLocal), name(cellClass));
		return renamed;
	}

	function cellCaptures(captures:Map<String, String>):Map<String, String> {
		var renamed:Null<Map<String, String>> = null;
		for (cellClass in captures)
			if (name(cellClass) != cellClass) {
				renamed = [];
				break;
			}
		if (renamed == null)
			return captures;
		for (field => cellClass in captures)
			renamed.set(field, name(cellClass));
		return renamed;
	}

	public function mapLambdaParts(parts:compiler.types.typing.LocalGenericFunction.LocalLambdaParts):compiler.types
		.typing.LocalGenericFunction.LocalLambdaParts {
		var env = parts.environment;
		return {
			name: name(parts.name),
			environment: env == null ? null : name(env),
			captures: [for (item in parts.captures) capture(item)],
			type: map(parts.type),
			span: parts.span
		};
	}

	public function capture(item:TypedCapture):TypedCapture
		return {field: item.field,
			local: local(item.local),
			type: map(item.type),
			storageType: map(item.storageType),
			source: switch item.source {
				case CaptureExpression(value): CaptureExpression(expression(value));
				case CaptureLocal(captured): CaptureLocal(local(captured));
				case CaptureCellLocal(captured, cellClass): CaptureCellLocal(local(captured), name(cellClass));
				case CaptureCellEnvironmentField(field, cellClass): CaptureCellEnvironmentField(field, name(cellClass));
				case CaptureReceiver, CaptureEnvironmentField(_): item.source;
			}
		};

	public function statement(item:TypedStatement):TypedStatement
		return switch item {
			case TDeclare(declared, type, span): TDeclare(local(declared), map(type), span);
			case TVar(declared, initializer, span): TVar(local(declared), expression(initializer), span);
			case TAssign(assigned, value, span): TAssign(local(assigned), expression(value), span);
			case TCapturedAssign(name, value, span): TCapturedAssign(name, expression(value), span);
			case TFieldAssign(object, name, value, span): TFieldAssign(expression(object), name, expression(value),
				span);
			case TStaticFieldAssign(name, field, value, span): TStaticFieldAssign(name, field, expression(value), span);
			case TIndexAssign(array, index, value, span): TIndexAssign(expression(array), expression(index),
				expression(value),
				span);
			case TMapAssign(target, key, value, span): TMapAssign(expression(target), expression(key),
				expression(value), span);
			case TReturn(value, span): TReturn(expression(value), span);
			case TReturnVoid(_), TBreak(_), TContinue(_): item;
			case TThrow(value, span): TThrow(expression(value), span);
			case TDefer(body, span, scopedDisposal): TDefer(statements(body), span, scopedDisposal);
			case TTry(tryBranch, catches, span): TTry(statements(tryBranch), [for (caught in catches)
				{
					local: local(caught.local),
					type: map(caught.type),
					subject: caught.subject,
					statements: statements(caught.statements),
					span: caught.span
				}], span);
			case TIf(condition, thenBranch, elseBranch, span): TIf(expression(condition), statements(thenBranch),
				statements(elseBranch), span);
			case TWhile(condition, body, span): TWhile(expression(condition), statements(body), span);
			case TDoWhile(body, condition, span): TDoWhile(statements(body), expression(condition), span);
			case TForIn(keyName, valueName, iterable, body, span): TForIn(optionalLocal(keyName),
				optionalLocal(valueName),
				expression(iterable), statements(body), span);
			case TSwitch(subject, cases, defaultBranch, hasDefault, span): TSwitch(expression(subject),
				[for (switchCase in cases)
				{
					arms: [for (arm in switchCase.arms) switchArm(arm)], statements: statements(switchCase.statements)
				}], statements(defaultBranch), hasDefault, span);
			case TIncrement(incremented, valueType, delta, span): TIncrement(local(incremented), map(valueType), delta,
				span);
			case TCapturedIncrement(name, valueType, delta, span): TCapturedIncrement(name, map(valueType), delta,
				span);
			case TExpression(value, span): TExpression(expression(value), span);
		};

	public function expression(item:TypedExpression):TypedExpression {
		var written = values;
		if (written != null)
			switch item.expression {
				case TLocal(local):
					var value = written.get(local);
					if (value != null) {
						var tb = new TypedBody.TypedBodyBuilder();
						tb.begin();
						var built = tb.decodeExpr(value(tb));
						tb.abort();
						return expression(built);
					}
				default:
			}
		var type = map(item.type), expression = switch [item.expression, type] {
			// An object literal's record is its structure's, named when the structure closes (`MonomorphFrames`).
			case [TObjectLiteral(_, fields, false), TAnonymous(name, recordFields)]: TObjectLiteral(name,
				recordValues(fields, recordFields), false);
			default: kind(item.expression);
		};
		var mapKeySource = item.mapKeySource, storageType = item.storageType;
		return new TypedExpression(expression, type, item.span, item.stableFlowValue,
			mapKeySource == null ? null : this.expression(mapKeySource),
			storageType == null ? null : map(storageType),
			item.semanticReference, parameterSource(item.parameterSource), item.nonNullCast);
	}

	function parameterSource(source:Null<TypedParameterSource>):Null<TypedParameterSource>
		return source == null ? null : {
			source: map(source.source),
			target: map(source.target),
			substitutions: source.substitutions,
			proven: source.proven
		};

	/**
	 * The values of an object literal whose record has `recordFields`: a value written before its field turned optional (a literal's
	 * open structure meeting one that declares it optional, `MonomorphFrames.gain`) is wrapped as the field's nullable.
	 */
	function recordValues(fields:Array<TypedObjectField>,
			recordFields:Array<compiler.types.Type.AnonymousField>):Array<TypedObjectField>
		return [for (field in fields) {
			var value = expression(field.value);
			for (record in recordFields)
				if (record.name == field.name && record.optional && !TypeRelations.equals(value.type, record.type)
					&& TypeRelations.equals(CompilerTypes.nullable(value.type), record.type)) {
					value = new TypedExpression(TNullableWrap(value), record.type, value.span);
					break;
				}
			{
				name:field.name, value:value
			};
		}];

	function objectFields(fields:Array<TypedObjectField>):Array<TypedObjectField>
		return [for (field in fields) {
			name: field.name, value: expression(field.value)
		}];

	function switchArm(arm:TypedSwitchArm):TypedSwitchArm
		return {
			value: expression(arm.value),
			subjectBinding: optionalLocal(arm.subjectBinding),
			arrayPattern: arrayPattern(arm.arrayPattern),
			isCatchAll: arm.isCatchAll,
			guard: optional(arm.guard),
			enumName: arm.enumName,
			constructorIndex: arm.constructorIndex,
			bindings: bindings(arm.bindings),
			predicates: predicates(arm.predicates),
			span: arm.span
		};

	function optional(item:Null<TypedExpression>):Null<TypedExpression>
		return item == null ? null : expression(item);

	function expressions(list:Array<TypedExpression>):Array<TypedExpression>
		return [for (item in list) expression(item)];

	function kind(item:TypedExpressionKind):TypedExpressionKind
		return switch item {
			case TIntLiteral(_), TInt64Literal(_, _), TFloatLiteral(_), TStringLiteral(_), TRuntimeDataAddress(_),
				TBoolLiteral(_),
				TEnumLiteral(_, _),
				TNullLiteral, TUnreachable, TBreakExpression, TContinueExpression, TVoidLiteral, TCaptured(_),
				TStaticField(_, _), TPostfixCaptured(_, _), TPostfixStaticField(_, _, _): item;
			case TLocal(read): TLocal(local(read));
			case TPostfixLocal(read, delta): TPostfixLocal(local(read), delta);
			case TClassRef(className): TClassRef(name(className));
			case TFunctionRef(functionName): TFunctionRef(name(functionName));
			case TEnumConstruct(name, index, arguments): TEnumConstruct(name, index, expressions(arguments));
			case TEnumIndex(value): TEnumIndex(expression(value));
			case TEnumField(value, constructor, field): TEnumField(expression(value), constructor, field);
			case TNullableWrap(value): TNullableWrap(expression(value));
			case TCopy(value, layout): TCopy(expression(value), copyLayout(layout));
			case TIntToFloat(value): TIntToFloat(expression(value));
			case TIntToInt64(value): TIntToInt64(expression(value));
			case TFloatToInt(value): TFloatToInt(expression(value));
			case TToDynamic(value): TToDynamic(expression(value));
			case TTypeTest(value, target, kind): TTypeTest(expression(value), type(target), kind);
			case TMethodRef(object, functionName, dynamicImplementation):
				TMethodRef(expression(object), functionName, dynamicImplementation);
			case TLambda(lambda, environment, captures): TLambda(name(lambda),
				environment == null ? null : name(environment), [for (item in captures) capture(item)]);
			case TAdd(left, right): TAdd(expression(left), expression(right));
			case TSub(left, right): TSub(expression(left), expression(right));
			case TMul(left, right): TMul(expression(left), expression(right));
			case TDiv(left, right): TDiv(expression(left), expression(right));
			case TMod(left, right): TMod(expression(left), expression(right));
			case TBitAnd(left, right): TBitAnd(expression(left), expression(right));
			case TBitXor(left, right): TBitXor(expression(left), expression(right));
			case TBitOr(left, right): TBitOr(expression(left), expression(right));
			case TShiftLeft(left, right): TShiftLeft(expression(left), expression(right));
			case TShiftRight(left, right): TShiftRight(expression(left), expression(right));
			case TUnsignedShiftRight(left, right): TUnsignedShiftRight(expression(left), expression(right));
			case TNegate(value): TNegate(expression(value));
			case TLess(left, right): TLess(expression(left), expression(right));
			case TLessEqual(left, right): TLessEqual(expression(left), expression(right));
			case TEqual(left, right): TEqual(expression(left), expression(right));
			case TNot(value): TNot(expression(value));
			case TAnd(left, right): TAnd(expression(left), expression(right));
			case TOr(left, right): TOr(expression(left), expression(right));
			case TConditional(condition, whenTrue, whenFalse): TConditional(expression(condition), expression(whenTrue),
				expression(whenFalse));
			case TBlockExpression(body, result): TBlockExpression(statements(body), expression(result));
			case TThrowExpression(value): TThrowExpression(expression(value));
			case TNoReturn(value): TNoReturn(expression(value));
			case TCast(value): TCast(expression(value));
			case TParameterConversion(value, conversion): TParameterConversion(expression(value), conversion);
			case TParameterOperation(operation, arguments): TParameterOperation(operation, expressions(arguments));
			case TAbiCast(value): TAbiCast(expression(value));
			case TSwitchExpression(subject, cases, defaultExpression): TSwitchExpression(expression(subject),
				[for (switchCase in cases)
				{
					arms: [for (arm in switchCase.arms) switchArm(arm)], result: expression(switchCase.result)
				}], optional(defaultExpression));
			case TObjectLiteral(name, fields, isDynamic): TObjectLiteral(name, objectFields(fields), isDynamic);
			case TArrayLiteral(values): TArrayLiteral(expressions(values));
			case TTuple(values): TTuple(expressions(values));
			case TMapLiteral(entries): TMapLiteral([for (entry in entries) {
				key: expression(entry.key), value: expression(entry.value)
			}]);
			case TArrayComprehension(keyName, valueName, iterable, condition, value,
				flattened): TArrayComprehension(optionalLocal(keyName), optionalLocal(valueName), expression(iterable),
				optional(condition), expression(value), flattened);
			case TMapComprehension(keyName, valueName, iterable, condition, key,
				value): TMapComprehension(optionalLocal(keyName),
				optionalLocal(valueName), expression(iterable), optional(condition), expression(key),
				expression(value));
			case TRange(start, end): TRange(expression(start), expression(end));
			case TCall(called, arguments): TCall(name(names == null ? called : names.get(called) ?? called),
				expressions(arguments));
			case TCNativeCall(name, arguments): TCNativeCall(name, expressions(arguments));
			case TCollectionCall(receiver, operation, arguments): TCollectionCall(expression(receiver), operation,
				expressions(arguments));
			case TClosureCall(callee, arguments): TClosureCall(expression(callee), expressions(arguments));
			case TToInterface(value, name): TToInterface(expression(value), name);
			case TNew(typeName, arguments, hasConstructor): TNew(name(typeName), expressions(arguments),
				hasConstructor);
			case TNewArray(element, length): TNewArray(map(element), expression(length));
			case TNewMap(key, value): TNewMap(map(key), map(value));
			case TField(object, name): TField(expression(object), name);
			case TMethodCall(object, functionName, arguments): TMethodCall(expression(object), functionName,
				expressions(arguments));
			case TSuperCall(owner, arguments): TSuperCall(owner, expressions(arguments));
			case TIndex(array, index): TIndex(expression(array), expression(index));
			case TPostfixField(object, name, delta): TPostfixField(expression(object), name, delta);
			case TPostfixIndex(array, index, delta): TPostfixIndex(expression(array), expression(index), delta);
			case TMapGet(target, key): TMapGet(expression(target), expression(key));
			case TArrayLength(array): TArrayLength(expression(array));
			case TStringLength(value): TStringLength(expression(value));
			case TStringIndexOf(value, needle): TStringIndexOf(expression(value), expression(needle));
			case TStringCharAt(value, index): TStringCharAt(expression(value), expression(index));
			case TStringCharCodeAt(value, index): TStringCharCodeAt(expression(value), expression(index));
			case TStringFromCharCode(code): TStringFromCharCode(expression(code));
			case TStringSubstring(value, start, end): TStringSubstring(expression(value), expression(start),
				optional(end));
			case TArrayPush(array, value): TArrayPush(expression(array), expression(value));
			case TArrayUnshift(array, value): TArrayUnshift(expression(array), expression(value));
			case TArrayPop(array): TArrayPop(expression(array));
			case TArraySort(array, comparator): TArraySort(expression(array), expression(comparator));
			case TEnumDynamicBox(value, enumType): TEnumDynamicBox(expression(value), map(enumType));
			case TEnumDynamicView(array, enumType): TEnumDynamicView(expression(array), map(enumType));
		};

	function copyLayout(layout:ValueCopyLayout):ValueCopyLayout
		return {
			name: layout.name,
			fields: [for (field in layout.fields)
				{
					name: field.name, type: map(field.type),
					nested: field.nested == null ? null : copyLayout(field.nested)
				}]
		};

	function arrayPattern(pattern:Null<TypedSwitchArrayPattern>):Null<TypedSwitchArrayPattern>
		return pattern == null ? null : {elements: [for (element in pattern.elements)
			{
				type: map(element.type),
				value: optional(element.value),
				subjectBinding: optionalLocal(element.subjectBinding),
				isCatchAll: element.isCatchAll,
				constructorIndex: element.constructorIndex,
				bindings: bindings(element.bindings),
				predicates: predicates(element.predicates)
			}]};

	function bindings(list:Array<TypedSwitchBinding>):Array<TypedSwitchBinding>
		return [for (binding in list)
			{
				local: local(binding.local),
				type: map(binding.type),
				fieldStorageType: map(binding.fieldStorageType),
				index: binding.index,
				path: steps(binding.path)
			}];

	function predicates(list:Array<TypedSwitchPredicate>):Array<TypedSwitchPredicate>
		return [for (predicate in list)
			{
				value: optional(predicate.value),
				arrayLength: predicate.arrayLength,
				type: map(predicate.type),
				fieldStorageType: map(predicate.fieldStorageType),
				index: predicate.index,
				path: steps(predicate.path),
				nestedConstructorIndex: predicate.nestedConstructorIndex
			}];

	function steps(path:Array<TypedSwitchStep>):Array<TypedSwitchStep>
		return [for (step in path)
			switch step {
				case EnumField(enumType, constructorIndex, fieldIndex, storageType):
					EnumField(map(enumType), constructorIndex, fieldIndex, map(storageType));
				case ObjectField(objectType, name, storageType): ObjectField(map(objectType), name, map(storageType));
				case ArrayElement(arrayType, index, storageType): ArrayElement(map(arrayType), index, map(storageType));
			}];
}
