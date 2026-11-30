package compiler.types.analysis;

import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedSwitchArm;
import compiler.types.TypedAst.TypedSwitchArrayPattern;
import compiler.types.TypedAst.TypedSwitchPredicate;

/**
 * Changes made to a copy and then lost (W1004): a struct local bound to a copy of another value (a field, an array element,
 * a call's result held elsewhere: any `TCopy`), whose own storage is written and which is never read afterwards. Binding a
 * struct copies it, so `var s = node.style; s.width = 10;` changes `s` and leaves `node.style` as it was; with `s` never
 * read, the write does nothing. It is a mistake or dead code either way, so the warning is on by default.
 *
 * A local counts as read wherever it appears other than as the base of a write into its own storage: passed, returned,
 * stored, compared, captured by a lambda, a method called on it (which may read it), a field read (outside the value
 * written back into the same local, as `s.x += 1` reads `s.x` only to write it), or a write through a field holding a
 * reference (which changes something others reach). A local that is never written is not reported, nor is one bound to
 * a value made in place (a constructor's or a literal's), which no one else holds.
 */
class LostStructChanges {
	final relations:TypeRelations;
	final warn:Diagnostic->Void;

	/** The candidates: locals some binding or assignment gave a copy, by binding id. */
	final copies:Map<String, Bool> = [];

	/** The first write into each candidate's own storage. */
	final writes:Map<String, SourceSpan> = [];

	final reads:Map<String, Bool> = [];

	/** The locals whose reads are not counted: inside the value written back into them. */
	final suppressed:Array<String> = [];

	function new(relations:TypeRelations, warn:Diagnostic->Void) {
		this.relations = relations;
		this.warn = warn;
	}

	/** Reports the lost changes in a function body. */
	public static function check(statements:Array<TypedStatement>, relations:TypeRelations,
			warn:Diagnostic->Void):Void {
		var analysis = new LostStructChanges(relations, warn);
		analysis.collect(statements);
		if (!analysis.copies.iterator().hasNext())
			return;
		analysis.statements(statements);
		var lost = [for (name => span in analysis.writes) if (!analysis.reads.exists(name)) {name: name, span: span}];
		lost.sort((a, b) -> a.span.start - b.span.start);
		for (item in lost) {
			var shown = displayName(item.name);
			warn(new Diagnostic(DiagnosticCode.LOST_STRUCT_CHANGE,
				'This changes "$shown", a copy of the struct it was bound from, and "$shown" is not read afterwards, so the change is lost; '
				+ 'assign it back, or change the original in place',
				item.span, Warning, []));
		}
	}

	/** A local's name as written: a binding id is `$l<number>:<name>`. */
	static function displayName(id:String):String {
		var colon = id.lastIndexOf(":");
		return StringTools.startsWith(id, "$l") && colon >= 0 ? id.substr(colon + 1) : id;
	}

	function collect(list:Array<TypedStatement>):Void
		for (item in list)
			switch item {
				case TVar(name, initializer, _) | TAssign(name, initializer, _) if (isCopy(initializer)):
					copies.set(name, true);
				case TDefer(body, _, _):
					collect(body);
				case TTry(body, catches, _):
					collect(body);
					for (caught in catches)
						collect(caught.statements);
				case TIf(_, thenBranch, elseBranch, _):
					collect(thenBranch);
					collect(elseBranch);
				case TWhile(_, body, _), TDoWhile(body, _, _), TForIn(_, _, _, body, _):
					collect(body);
				case TSwitch(_, cases, defaultBranch, _, _):
					for (switchCase in cases)
						collect(switchCase.statements);
					collect(defaultBranch);
				default:
			}

	static function isCopy(value:TypedExpression):Bool
		return switch value.expression {
			case TCopy(_, _): true;
			default: false;
		};

	/** The candidate whose own storage `place` is (the local, or a struct field held inline in it), or null. */
	function storageOf(place:TypedExpression):Null<String>
		return switch place.expression {
			case TLocal(name) if (copies.exists(name)): name;
			case TField(object, _) if (relations.isValueClass(place.type)): storageOf(object);
			default: null;
		};

	function wrote(name:String, span:SourceSpan):Void
		if (!writes.exists(name))
			writes.set(name, span);

	function statements(list:Array<TypedStatement>):Void
		for (item in list)
			statement(item);

	function statement(item:TypedStatement):Void
		switch item {
			case TDeclare(_, _, _), TReturnVoid(_), TBreak(_), TContinue(_), TIncrement(_, _, _, _),
				TCapturedIncrement(_, _, _, _):
			case TVar(_, value, _), TAssign(_, value, _), TCapturedAssign(_, value, _),
				TStaticFieldAssign(_, _, value, _),
				TReturn(value, _), TThrow(value, _):
				expression(value);
			case TFieldAssign(object, _, value, span):
				var target = storageOf(object);
				if (target != null) {
					wrote(target, span);
					suppressed.push(target);
					expression(value);
					suppressed.pop();
				} else {
					expression(object);
					expression(value);
				}
			case TIndexAssign(array, index, value, _):
				expression(array);
				expression(index);
				expression(value);
			case TMapAssign(target, key, value, _):
				expression(target);
				expression(key);
				expression(value);
			case TDefer(body, _, _):
				statements(body);
			case TTry(body, catches, _):
				statements(body);
				for (caught in catches)
					statements(caught.statements);
			case TIf(condition, thenBranch, elseBranch, _):
				expression(condition);
				statements(thenBranch);
				statements(elseBranch);
			case TWhile(condition, body, _), TDoWhile(body, condition, _):
				expression(condition);
				statements(body);
			case TForIn(_, _, iterable, body, _):
				expression(iterable);
				statements(body);
			case TSwitch(subject, cases, defaultBranch, _, _):
				expression(subject);
				for (switchCase in cases) {
					for (arm in switchCase.arms)
						switchArm(arm);
					statements(switchCase.statements);
				}
				statements(defaultBranch);
			case TExpression(value, span):
				switch value.expression {
					// `s.x++` as a statement only writes.
					case TPostfixField(object, _, _) if (storageOf(object) != null):
						wrote(storageOf(object), span);
					default:
						expression(value);
				}
		}

	function read(name:String):Void
		if (suppressed.indexOf(name) < 0)
			reads.set(name, true);

	function optional(item:Null<TypedExpression>):Void
		if (item != null)
			expression(item);

	function expressions(list:Array<TypedExpression>):Void
		for (item in list)
			expression(item);

	function capture(item:TypedCapture):Void {
		read(item.bindingId);
		switch item.source {
			case CaptureLocal(name), CaptureCellLocal(name, _):
				read(name);
			case CaptureExpression(value):
				expression(value);
			default:
		}
	}

	function switchArm(arm:TypedSwitchArm):Void {
		expression(arm.value);
		arrayPattern(arm.arrayPattern);
		optional(arm.guard);
		predicates(arm.predicates);
	}

	function arrayPattern(pattern:Null<TypedSwitchArrayPattern>):Void
		if (pattern != null)
			for (element in pattern.elements) {
				optional(element.value);
				predicates(element.predicates);
			}

	function predicates(list:Array<TypedSwitchPredicate>):Void
		for (predicate in list)
			optional(predicate.value);

	function expression(item:TypedExpression):Void {
		if (item.mapKeySource != null)
			expression(item.mapKeySource);
		switch item.expression {
			case TLocal(name):
				read(name);
			case TIntLiteral(_), TFloatLiteral(_), TStringLiteral(_), TRuntimeDataAddress(_), TBoolLiteral(_),
				TEnumLiteral(_, _), TNullLiteral, TUnreachable, TBreakExpression, TContinueExpression, TVoidLiteral,
				TCaptured(_), TClassRef(_), TStaticField(_, _), TFunctionRef(_), TPostfixLocal(_, _),
				TPostfixCaptured(_, _), TPostfixStaticField(_, _, _), TNewMap(_, _):
			case TEnumConstruct(_, _, arguments), TParameterOperation(_, arguments), TCall(_, arguments),
				TCNativeCall(_, arguments), TNew(_, arguments, _), TSuperCall(_, arguments), TArrayLiteral(arguments),
				TTuple(arguments):
				expressions(arguments);
			case TEnumIndex(value), TEnumField(value, _, _), TNullableWrap(value), TCopy(value, _), TIntToFloat(value),
				TIntToInt64(value), TFloatToInt(value), TToDynamic(value), TMethodRef(value, _, _), TNegate(value),
				TNot(value), TThrowExpression(value), TNoReturn(value), TCast(value), TParameterConversion(value, _),
				TAbiCast(value), TToInterface(value, _), TNewArray(_, value), TField(value, _),
				TPostfixField(value, _, _),
				TArrayLength(value), TStringLength(value), TStringFromCharCode(value), TArrayPop(value),
				TEnumDynamicBox(value, _), TEnumDynamicView(value, _):
				expression(value);
			case TLambda(_, _, captures):
				for (item in captures)
					capture(item);
			case TAdd(left, right), TSub(left, right), TMul(left, right), TDiv(left, right), TMod(left, right),
				TBitAnd(left, right), TBitXor(left, right), TBitOr(left, right), TShiftLeft(left, right),
				TShiftRight(left, right), TUnsignedShiftRight(left, right), TLess(left, right), TLessEqual(left, right),
				TEqual(left, right), TAnd(left, right), TOr(left, right), TRange(left, right), TIndex(left, right),
				TPostfixIndex(left, right, _), TMapGet(left, right), TStringIndexOf(left, right),
				TStringCharAt(left, right), TStringCharCodeAt(left, right), TArrayPush(left, right),
				TArrayUnshift(left, right), TArraySort(left, right):
				expression(left);
				expression(right);
			case TConditional(condition, whenTrue, whenFalse):
				expression(condition);
				expression(whenTrue);
				expression(whenFalse);
			case TBlockExpression(body, result):
				statements(body);
				expression(result);
			case TSwitchExpression(subject, cases, defaultExpression):
				expression(subject);
				for (switchCase in cases) {
					for (arm in switchCase.arms)
						switchArm(arm);
					expression(switchCase.result);
				}
				optional(defaultExpression);
			case TObjectLiteral(_, fields, _):
				for (field in fields)
					expression(field.value);
			case TMapLiteral(entries):
				for (entry in entries) {
					expression(entry.key);
					expression(entry.value);
				}
			case TArrayComprehension(_, _, iterable, condition, value, _):
				expression(iterable);
				optional(condition);
				expression(value);
			case TMapComprehension(_, _, iterable, condition, key, value):
				expression(iterable);
				optional(condition);
				expression(key);
				expression(value);
			case TCollectionCall(receiver, _, arguments), TMethodCall(receiver, _, arguments):
				expression(receiver);
				expressions(arguments);
			case TClosureCall(callee, arguments):
				expression(callee);
				expressions(arguments);
			case TStringSubstring(value, start, end):
				expression(value);
				expression(start);
				optional(end);
		}
	}
}
