package compiler.types.typing;

import compiler.NullSafetyRule;
import compiler.NullSafetyRule.NullSafetyMode;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.Monomorphs;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/**
 * Where a value meets a type that does not take null, as the null-safety checker names it: what its message says and where it
 * points, as Haxe's checker reports each (`nullSafety.ml`). A conversion no source construct asks for is `Unchecked`.
 */
enum NullSafetyUse {
	Unchecked;

	/** A local's declaration or an assignment, at the whole statement (`var x:String = s`). */
	Assignment(span:SourceSpan);

	/** A field's initializer, at the field's declaration. */
	FieldInitializer(field:String, span:SourceSpan);

	/** Argument `position` (from 1) of a call to `callee`, a function's qualified name or a method's display name. */
	Argument(callee:String, position:Int);

	/** A builtin method's argument, named as Haxe's standard library names it (`push`'s `x`). */
	ParameterOf(callee:String, name:String);

	Return(span:SourceSpan);

	/** An item of an array literal or comprehension. */
	ArrayItem;

	/** A typed cast or a type check, at the whole expression. */
	Cast(span:SourceSpan);

	/** An operand of the binary operator at `span`. */
	Operand(span:SourceSpan);

	/** The operand of the unary operator at `span`. */
	UnaryOperand(span:SourceSpan);

	/** The index of the array access at `span`. */
	Index(span:SourceSpan);

	/** The condition of an `if` (also a ternary's or a guard's) or a `while`, by its keyword. */
	Condition(keyword:String);
}

/**
 * Haxe's null-safety checker (`@:nullSafety(Mode)`, docs/reference/LANGUAGE_SUPPORT.md, "Null safety"): where a body's mode is
 * on, a `Null<T>` the flow facts do not prove present may not reach a place that does not take null, nor be read through. It
 * checks as the typer meets each place, with the narrowing the typer already does (`FlowAnalysis`), and changes no code. A body's
 * findings are errors (`E1005`), or warnings (`W1003`) for a package whose setting is `warn`; the errors are kept until the
 * typing ends, so one body reports all of its own.
 */
@:nullSafety(Strict)
class NullSafety {
	public static final ERROR = DiagnosticCode.NAME_OR_MEMBER;
	public static final WARNING = DiagnosticCode.NULL_SAFETY_WARNING;

	final session:TypingSession;

	/** The mode of what is not checked, shared: every body asks for one. */
	static final OFF:{mode:NullSafetyMode, warns:Bool} = {mode: Off, warns: false};

	/** The fold `resolve` reuses for every body. */
	final fold = new ModeFold();

	/** The compile's rules (`CompileOptions.nullSafety`). */
	public var rules(default, set):Array<NullSafetyRule> = [];

	/** What `rules` state for each type, by its path: the same for every body of the type, which each ask (`rulesFold`). */
	final ruleFolds:Map<String, RuleFold> = [];

	/** The errors found so far; a checkpoint keeps their count, and what typing then abandons drops its own. */
	public final findings:Array<Diagnostic> = [];

	public function new(session:TypingSession)
		this.session = session;

	function set_rules(value:Array<NullSafetyRule>):Array<NullSafetyRule> {
		ruleFolds.clear();
		return rules = value;
	}

	// --- Modes

	/** Sets `context`'s mode: a lambda's is its function's; a declared body's comes from its declaration, which a generated body has none of. */
	public function enter(context:TypingContext, outer:Null<TypingContext>):Void {
		if (outer != null && compiler.semantic.LambdaName.is(context.name)) {
			context.nullSafetyMode = outer.nullSafetyMode;
			context.nullSafetyWarns = outer.nullSafetyWarns;
			context.nullSafetyOffDepth = outer.nullSafetyOffDepth;
			context.nullSafetyClosure = outer.nullSafetyClosure;
			return;
		}
		var owner = context.owner, source = context.sourceFunctionName;
		if (owner == null) {
			enterModuleFunction(context, source);
			return;
		}
		// A member of `owner` is named `owner.member`.
		if (source.length <= owner.length || StringTools.fastCodeAt(source, owner.length) != ".".code
			|| !StringTools.startsWith(source, owner))
			return;
		var member = source.substr(owner.length + 1);
		var field = compiler.semantic.InitializerUnit.field(source);
		if (field != null)
			member = field.substr(field.lastIndexOf(".") + 1);
		if (member.indexOf(".") >= 0 || member.indexOf("$") >= 0)
			return;
		var declaration = declarationOf(owner),
			memberMetadata = declaration == null ? null : declaration.member(member);
		if (declaration == null || memberMetadata == null) {
			// A module-level function is named after its module (`pack.Mod.f`), which is no declaration, or a type of the same name
			// that has no such member.
			enterModuleFunction(context, source);
			return;
		}
		var resolved = resolve(owner, declaration, memberMetadata);
		context.nullSafetyMode = resolved.mode;
		context.nullSafetyWarns = resolved.warns;
	}

	/**
	 * A module-level function `name`: a static of its module's class, as Haxe makes it, so the rules on the module reach it, and its
	 * own metadata. Its name is its module's path and its own (`pack.Mod.f`), but the entry module's `main`, named alone, whose
	 * module is its file's. A method's signature has its member name alone, so a name that is not the function's is no module-level
	 * function.
	 */
	function enterModuleFunction(context:TypingContext, name:String):Void {
		if (name.indexOf("$") >= 0)
			return;
		var fn = session.signatureOf(name);
		if (fn == null || fn.name != name || fn.isExtern == true)
			return;
		var dot = name.lastIndexOf("."),
			module = dot < 0 ? fileModule(fn.span) : name.substr(0, dot),
			resolved = resolve(module, {metadata: [], span: fn.span, member: _ -> null},
				fn.metadata == null ? [] : fn.metadata);
		context.nullSafetyMode = resolved.mode;
		context.nullSafetyWarns = resolved.warns;
	}

	/** The metadata of `owner`'s declaration and of its members, or null for a declaration the checker does not check. */
	function declarationOf(owner:String):Null<CheckedDeclaration> {
		var classDecl = session.classDecls.get(owner);
		if (classDecl != null)
			return classDecl.isExtern == true ? null : {metadata: classDecl.metadata,
				span: classDecl.span,
				member: name -> {
					for (method in classDecl.methods)
						if (method.name == name) {
							session.readMember(FactAspect.Signature, owner, name);
							return method.metadata == null ? [] : method.metadata;
						}
					for (field in classDecl.fields)
						if (field.name == name)
							return field.metadata;
					return null;
				}
			};
		final abstractDecl = session.declarations.abstractDeclaration(owner);
		if (abstractDecl != null) {
			if (abstractDecl.isExtern == true)
				return null;
			final methods = abstractDecl.methods;
			final fields = abstractDecl.fields;
			return {metadata: abstractDecl.metadata == null ? [] : abstractDecl.metadata,
				span: abstractDecl.span,
				member: name -> {
					for (method in methods)
						if (method.name == name)
							return method.metadata == null ? [] : method.metadata;
					for (field in fields)
						if (field.name == name)
							return field.metadata;
					return null;
				}
			};
		}
		return null;
	}

	/** The mode of the class or abstract `owner` alone (its rules and metadata), which decides whether its fields' initialization is checked. */
	public function declarationMode(owner:String):{mode:NullSafetyMode, warns:Bool} {
		var declaration = declarationOf(owner);
		return declaration == null ? OFF : resolve(owner, declaration, []);
	}

	/** The mode of a member with `memberMetadata` of `owner`, as Haxe's `safety_mode` reads the rules, the type's metadata, then the member's. */
	public function memberMode(owner:String, memberMetadata:Array<AstMetadata>):{mode:NullSafetyMode, warns:Bool} {
		var declaration = declarationOf(owner);
		return declaration == null ? OFF : resolve(owner, declaration, memberMetadata);
	}

	function resolve(owner:String, declaration:CheckedDeclaration,
			memberMetadata:Array<AstMetadata>):{
				mode:NullSafetyMode,
				warns:Bool
			} {
		// Haxe's `safety_mode` over the rules, then the type's metadata, then the member's: Off anywhere wins, Strict and
		// StrictThreaded override, and Loose applies only when nothing came before. Folded as met, as every body asks. The
		// standard library is checked only where its own metadata or a rule naming a path asks, as stock Haxe's: a rule on every
		// module (the empty path) leaves it out.
		fold.reset();
		if (rules.length > 0)
			fold.resume(rulesFold(owner, declaration.span));
		for (entry in declaration.metadata)
			if (entry.name == "nullSafety")
				fold.add(metadataMode(entry));
		for (entry in memberMetadata)
			if (entry.name == "nullSafety")
				fold.add(metadataMode(entry));
		var found = fold.result();
		return found == null ? OFF : found;
	}

	/** The fold of the rules that reach the type `owner`, declared at `span`: made once per type and file. */
	function rulesFold(owner:String, span:SourceSpan):RuleFold {
		var file = span.file, known = ruleFolds.get(owner);
		if (known != null && known.path == file.path)
			return known;
		var standardLibrary = file.isStandardLibrarySource,
			typePath = NullSafetyRule.typePath(modulePathOf(owner, span), owner.substr(owner.lastIndexOf(".") + 1));
		fold.reset();
		for (rule in rules)
			if (!(standardLibrary && rule.path == "") && rule.matches(typePath))
				fold.add(rule.mode);
		var made = fold.save(file.path);
		ruleFolds.set(owner, made);
		return made;
	}

	/** A module's dot path from the type's package and its file's name, which holds wherever the file was loaded from. */
	static function modulePathOf(owner:String, span:SourceSpan):String {
		var file = fileModule(span), dot = owner.lastIndexOf(".");
		return dot < 0 ? file : owner.substr(0, dot) + "." + file;
	}

	/** The module name of the file `span` is in: its file name without the directory or `.hx`. */
	static function fileModule(span:SourceSpan):String {
		var path = span.file.path,
			slash = Std.int(Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\"))),
			file = path.substr(slash + 1);
		return StringTools.endsWith(file, ".hx") ? file.substr(0, file.length - 3) : file;
	}

	/** The mode `@:nullSafety(...)` states; bare `@:nullSafety` and legacy `@:nullSafety(Loose)` map to Strict. */
	function metadataMode(entry:AstMetadata):NullSafetyMode {
		if (entry.arguments.length == 0)
			return Strict;
		var mode = entry.arguments.length == 1 ? switch entry.arguments[0] {
			case Variable(name, _):
				var dot = name.lastIndexOf(".");
				switch (dot >= 0 ? name.substr(dot + 1) : name) {
					case "Off": Off;
					case "Loose", "Strict": Strict;
					case "StrictThreaded": StrictThreaded;
					default: null;
				}
			default: null;
		} : null;
		if (mode == null) {
			findings.push(new Diagnostic(ERROR, "Null safety: Invalid argument for @:nullSafety meta", entry.span));
			return Off;
		}
		return mode;
	}

	/** Whether `metadata` turns the checker off (`@:nullSafety(Off)`). */
	public static function turnsOff(metadata:Array<AstMetadata>):Bool {
		for (entry in metadata)
			if (entry.name == "nullSafety" && entry.arguments.length == 1)
				switch entry.arguments[0] {
					case Variable("Off", _):
						return true;
					default:
				}
		return false;
	}

	/** Whether the body being typed is checked. */
	public inline function active():Bool
		return session.hasBody() && session.currentContext.nullSafetyMode != Off
			&& session.currentContext.nullSafetyOffDepth == 0;

	// --- Reporting

	/** Reports `message` at `span` in the body being typed, as its mode reports. */
	public function report(message:String, span:SourceSpan):Void {
		var context = session.currentContext;
		if (context.nullSafetyWarns)
			session.warn(new Diagnostic(WARNING, "Null safety: " + message, span, Warning));
		else
			findings.push(new Diagnostic(ERROR, "Null safety: " + message, span));
	}

	/** Reports a finding outside any body: one of a class's fields, as an error or into `warnings`. */
	public function reportFor(warns:Bool, message:String, span:SourceSpan, warnings:Null<Array<Diagnostic>>):Void {
		if (!warns)
			findings.push(new Diagnostic(ERROR, "Null safety: " + message, span));
		else if (warnings != null)
			warnings.push(new Diagnostic(WARNING, "Null safety: " + message, span, Warning));
		else
			session.warn(new Diagnostic(WARNING, "Null safety: " + message, span, Warning));
	}

	/** The findings from `from` on, once each, for the typing's failure. */
	public function takeFindings():Array<Diagnostic> {
		var result:Array<Diagnostic> = [];
		for (finding in findings) {
			var seen = false;
			for (existing in result)
				if (existing.message == finding.message && existing.span.start == finding.span.start
					&& existing.span.end == finding.span.end && existing.span.file.path == finding.span.file.path) {
					seen = true;
					break;
				}
			if (!seen)
				result.push(finding);
		}
		findings.truncate(0);
		return result;
	}

	// --- What is nullable

	/** Whether `type` takes null, as Haxe's `is_nullable_type` with Dynamic counted: `Null<T>`, Dynamic, or a type still open. */
	public static function acceptsNull(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TNullable(_), TNull, TDynamic, TMonomorph(_), TVoid: true;
			case TAbstract(_, _, representation): switch representation {
					case TNullable(_): true;
					default: false;
				};
			default: false;
		};

	/**
	 * Whether `value` may be null where the checker reads it: its type is nullable after the flow facts, or the mode does not trust
	 * the fact that made it present. A Loose body trusts a field's narrowing across calls, which the typer's facts forget.
	 */
	public function isNullable(value:TypedExpression):Bool {
		var context = session.currentContext;
		return switch value.type {
			case TNull, TNullable(_): true;
			default:
				switch value.expression {
					case TNullLiteral: true;
					// A closure may run after its captured local changed, so Strict trusts no narrowing of one.
					case TCaptured(_) if (context.nullSafetyClosure):
						var stored = value.storageType;
						stored != null && stored.match(TNullable(_));
					// StrictThreaded narrows no field but a final one: another thread may write it.
					case TCast(field) if (context.nullSafetyMode == StrictThreaded):
						field.type.match(TNullable(_)) && isMutableField(field);
					default: false;
				}
		};
	}

	function isMutableField(field:TypedExpression):Bool
		return switch field.expression {
			case TField(object, name): !isFinalField(object.type, name);
			case TStaticField(owner, name): !isFinalStatic(owner, name);
			default: false;
		};

	function isFinalField(type:CompilerType, name:String):Bool
		return switch type {
			case TInstance(NominalKind.Class, className, _):
				var declaration = session.classDecls.getById(className.symbol);
				if (declaration == null) false else {
					var found = false, isFinal = false;
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic) {
							found = true;
							isFinal = field.isFinal;
						}
					found ? isFinal : declaration.base != null
						&& isFinalField(session.declarations.resolve(declaration.base, declaration.span), name);
				}
			case TAnonymous(_, fields):
				var isFinal = false;
				for (field in fields)
					if (field.name == name)
						isFinal = field.isFinal;
				isFinal;
			default: false;
		};

	function isFinalStatic(owner:String, name:String):Bool {
		var declaration = session.classDecls.get(owner);
		if (declaration != null)
			for (field in declaration.fields)
				if (field.name == name && field.isStatic)
					return field.isFinal;
		return false;
	}

	// --- Checks

	/** Where `value` meets `expected`: a nullable value where null is not taken, then a nullable element where it is not (`Array<Null<T>>` as `Array<T>`). */
	public function checkConversion(value:TypedExpression, expected:CompilerType, use:NullSafetyUse):Void {
		if (use == Unchecked || !active())
			return;
		var expectedType = Monomorphs.follow(expected);
		if (acceptsNull(expectedType))
			return;
		if (Monomorphs.follow(value.type).match(TDynamic)) {
			checkDynamic(use, expectedType, value.span);
			return;
		}
		if (isNullable(value)) {
			reportUse(use, value.type, value.span, expectedType);
			return;
		}
		var actual = unfoldNull(Monomorphs.follow(value.type));
		if (nestedMismatch(actual, expectedType, 0))
			report('Cannot unify ${SemanticSignature.display(actual)} with ${SemanticSignature.display(expectedType)}',
				switch use {
					case Assignment(span), Return(span), Cast(span), FieldInitializer(_, span): span;
					default: value.span;
				});
	}

	/**
	 * A Dynamic, which may hold null, meeting `expected`, which does not take it; an explicit cast says the conversion is meant.
	 * In strict code a type with no natural default rejects the null at run time (`checksDynamicCast`), so a missing value throws
	 * where it converts rather than where it is used: W1009 says so, as `Null<...>` and a check, or a cast, says what is meant.
	 * A type parameter cannot reject it: the body made for a parameter that stands for a reference is shared by `T = String` and
	 * `T = Null<String>` (`GenericElaboration`), a `@:generic` class's too, so the null would reach a `T` that is not nullable
	 * unchecked, and that is an error.
	 */
	function checkDynamic(use:NullSafetyUse, expected:CompilerType, valueSpan:SourceSpan):Void {
		if (use.match(Cast(_)))
			return;
		var display = SemanticSignature.display(expected);
		switch expected {
			case TTypeParameter(_, _):
				report('Cannot use a Dynamic value as $display: the body is shared by every type $display stands for, so a null it holds is not checked; cast it to say it is present, or use Null<$display>',
					valueSpan);
			default:
				if (checksDynamicCast(expected))
					session.warn(new Diagnostic(DiagnosticCode.DYNAMIC_NON_NULL,
						'Dynamic converts to $display, which is not nullable, so a null it holds throws here; read it as Null<$display> and check it, or cast it to say it is present',
						valueSpan, Warning));
		}
	}

	function reportUse(use:NullSafetyUse, valueType:CompilerType, valueSpan:SourceSpan, expected:CompilerType):Void
		switch use {
			case Unchecked:
			case Assignment(span):
				report("Cannot assign nullable value here.", span);
			case FieldInitializer(field, span):
				report('Cannot set nullable initial value for not-nullable field "$field".', span);
			case Argument(callee, position):
				var parameter = parameterName(callee, position);
				if (parameter == null)
					return;
				report('Cannot pass nullable value to not-nullable argument${parameter == "" ? "" : ' "$parameter"'}'
					+ ' of function "${displayName(callee)}".', valueSpan);
			case ParameterOf(callee, name):
				report('Cannot pass nullable value to not-nullable argument "$name" of function "$callee".',
					valueSpan);
			case Return(span):
				report('Cannot return nullable value of ${SemanticSignature.display(valueType)} as ${SemanticSignature.display(expected)}',
					span);
			case ArrayItem:
				// A null literal has the element's type in Haxe's message.
				var item = valueType.match(TNull) ? expected : valueType;
				report('Cannot use nullable value of ${SemanticSignature.display(item)} as an item in Array<${SemanticSignature.display(expected)}>',
					valueSpan);
			case Cast(span):
				report("Cannot cast nullable value to not nullable type.", span);
			case Operand(span):
				report("Cannot perform binary operation on nullable value.", span);
			case UnaryOperand(span):
				report("Cannot perform unary operation on nullable value.", span);
			case Index(span):
				report("Cannot use nullable value as an index for array access.", span);
			case Condition(keyword):
				report('Cannot use nullable value as ${keyword == "while" ? "a " : ""}condition in "$keyword".',
					valueSpan);
		}

	/**
	 * The name of argument `position` of `callee`, "" when it has none to give (a function value's), or null when the argument is
	 * optional: a call may leave it out, so Haxe lets it take null.
	 */
	function parameterName(callee:String, position:Int):Null<String> {
		var signature = session.signatureOf(callee);
		if (signature == null)
			return "";
		var argument = signature.arguments[position - 1];
		if (argument == null)
			return "";
		return compiler.syntax.AstPredicates.isOptionalArgument(argument) ? null : argument.name;
	}

	/** The name a message gives a callee: a method's or function's own name, `new` for a constructor. */
	static function displayName(callee:String):String
		return callee.substr(callee.lastIndexOf(".") + 1);

	static function unfoldNull(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): unfoldNull(element);
			default: type;
		};

	/** Haxe's `unificator`: whether a `Null<T>` inside `actual` meets a place inside `expected` that does not take null. */
	static function nestedMismatch(actual:CompilerType, expected:CompilerType, depth:Int):Bool {
		// A structure can contain itself; nullability deeper than this is not worth the walk.
		if (depth > 6)
			return false;
		actual = Monomorphs.follow(actual);
		expected = Monomorphs.follow(expected);
		switch expected {
			case TNullable(_), TDynamic, TMonomorph(_):
				return false;
			default:
		}
		switch actual {
			case TNullable(_):
				return depth > 0;
			default:
		}
		return switch [actual, expected] {
			case [TArray(a), TArray(b)], [TIterator(a), TIterator(b)]: nestedMismatch(a, b, depth + 1);
			case [TMap(ak, av), TMap(bk, bv)]: nestedMismatch(ak, bk, depth + 1) || nestedMismatch(av, bv, depth + 1);
			case [TInstance(_, _, as), TInstance(_, _, bs)] if (as.length == bs.length): anyMismatch(as, bs, depth);
			case [TAbstract(a, as, _), TAbstract(b, bs, _)] if (a == b && as.length == bs.length): anyMismatch(as, bs,
				depth);
			case [TFunction(aArguments, aResult, _), TFunction(bArguments, bResult, _)]:
				if (!bResult.match(TVoid) && nestedMismatch(aResult, bResult, depth + 1))
					true;
				else {
					var mismatch = false;
					for (index in 0...Std.int(Math.min(aArguments.length, bArguments.length)))
						// An argument goes the other way: the function given must take whatever the expected one is passed.
						if (nestedMismatch(bArguments[index], aArguments[index], depth + 1))
							mismatch = true;
					mismatch;
				}
			case [TAnonymous(_, aFields), TAnonymous(_, bFields)]:
				var mismatch = false;
				for (field in bFields)
					for (own in aFields)
						if (own.name == field.name && nestedMismatch(own.type, field.type, depth + 1))
							mismatch = true;
				mismatch;
			default: false;
		};
	}

	static function anyMismatch(actual:Array<CompilerType>, expected:Array<CompilerType>, depth:Int):Bool {
		for (index in 0...actual.length)
			if (nestedMismatch(actual[index], expected[index], depth + 1))
				return true;
		return false;
	}

	/** A member of `receiver` read, written or called at `span`. */
	public function checkReceiver(receiver:TypedExpression, member:String, span:SourceSpan):Void
		if (active() && isNullable(receiver))
			report('Cannot access "$member" of a nullable value.', span);

	/** A call of the function value `callee`. */
	public function checkCallee(callee:TypedExpression):Void
		if (active() && isNullable(callee))
			report("Cannot call a nullable value.", callee.span);

	/** A `for` over `iterable`. */
	public function checkIterable(iterable:TypedExpression):Void
		if (active() && isNullable(iterable))
			report("Cannot iterate over nullable value.", iterable.span);

	/** A `throw` of `value`, at `span`. */
	public function checkThrow(value:TypedExpression, span:SourceSpan):Void
		if (active() && isNullable(value))
			report("Cannot throw nullable value.", span);

	/** `left + right` at `span` where one is a String: a concatenation takes one nullable operand, as Haxe's does, but not two. */
	public function checkConcatenation(left:TypedExpression, right:TypedExpression, span:SourceSpan):Void
		if (active() && left.type.match(TNullable(_) | TNull) && right.type.match(TNullable(_) | TNull))
			report("Cannot concatenate two nullable values.", span);

	// --- Columnar TypedBodyBuilder / TypedExprId equivalents

	public function isNullableId(b:TypedBodyBuilder, id:TypedExprId):Bool {
		var context = session.currentContext;
		return switch b.exprTypeAt(id) {
			case TNull, TNullable(_): true;
			default:
				switch b.exprKindAt(id) {
					case KNullLiteral: true;
					case KCaptured if (context.nullSafetyClosure):
						var stored = b.exprStorageTypeAt(id);
						stored != null && stored.match(TNullable(_));
					case KCast if (context.nullSafetyMode == StrictThreaded):
						var fieldId:TypedExprId = b.exprArg0At(id);
						b.exprTypeAt(fieldId).match(TNullable(_)) && isMutableFieldId(b, fieldId);
					default: false;
				}
		};
	}

	function isMutableFieldId(b:TypedBodyBuilder, fieldId:TypedExprId):Bool
		return switch b.exprKindAt(fieldId) {
			case KField: !isFinalField(b.exprTypeAt(b.exprArg0At(fieldId)), b.stringAt(b.exprArg1At(fieldId)));
			case KStaticField: !isFinalStatic(b.stringAt(b.exprArg0At(fieldId)), b.stringAt(b.exprArg1At(fieldId)));
			default: false;
		};

	public function checkConversionId(b:TypedBodyBuilder, id:TypedExprId, expected:CompilerType,
			use:NullSafetyUse):Void {
		if (use == Unchecked || !active())
			return;
		var expectedType = Monomorphs.follow(expected);
		if (acceptsNull(expectedType))
			return;
		if (Monomorphs.follow(b.exprTypeAt(id)).match(TDynamic)) {
			checkDynamic(use, expectedType, b.exprSpanAt(id));
			return;
		}
		if (isNullableId(b, id)) {
			reportUse(use, b.exprTypeAt(id), b.exprSpanAt(id), expectedType);
			return;
		}
		var actual = unfoldNull(Monomorphs.follow(b.exprTypeAt(id)));
		if (nestedMismatch(actual, expectedType, 0))
			report('Cannot unify ${SemanticSignature.display(actual)} with ${SemanticSignature.display(expectedType)}',
				switch use {
					case Assignment(span), Return(span), Cast(span), FieldInitializer(_, span): span;
					default: b.exprSpanAt(id);
				});
	}

	/**
	 * `Type.createEmptyInstance(C)` allocates `C` without running its constructor, leaving every stored field at its zero
	 * representation (`null` for references). Under strict null safety (ADR 0041), disallow this when `C` or a base class
	 * declares a stored instance field with no natural default (ADR 0030).
	 */
	public function checkCreateEmptyInstance(className:String, span:SourceSpan):Void {
		if (!active())
			return;
		var current:Null<compiler.types.DeclarationIndex.DeclarationId> =
			compiler.types.DeclarationIndex.DeclarationId.of(className),
			depth = 0;
		while (current != null && depth++ < 64) {
			var declaration = session.classDecls.getById(current.symbol);
			if (declaration == null)
				break;
			var ownerType:CompilerType = TInstance(NominalKind.Class, current, []);
			for (field in declaration.fields) {
				if (field.isStatic || field.isInline || !NullSafetyInitialization.isStored(field)
					|| turnsOff(field.metadata))
					continue;
				var fieldType = session.representation.resolveField(ownerType, field.name, span).semantic;
				if (!hasNaturalDefault(fieldType)) {
					report('Cannot use Type.createEmptyInstance on "$className": field "${current.name}.${field.name}" is not nullable and has no natural default.',
						span);
					return;
				}
			}
			current = declaration.base == null ? null : switch session.declarations.resolve(declaration.base,
				declaration.span) {
					case TInstance(NominalKind.Class, baseId, _): baseId;
					default: null;
				};
		}
	}

	public function hasNaturalDefault(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TInt | TInt64 | TFloat | TBool | TNativeScalar(_) | TNullable(_) | TNull | TDynamic | TVoid: true;
			case TAbstract(owner, _, representation): !session.enumAbstractDecls.existsById(owner.symbol)
				&& hasNaturalDefault(representation);
			default: false;
		};

	/**
	 * Whether a Dynamic converted to `expected` here rejects null at run time (ADR 0041, boundary 3): in strict code, where
	 * `expected` has no natural default. The IR trusts declared non-null arguments, fields and returns, so an unchecked
	 * conversion would let null reach a dereference whose check was dropped.
	 */
	public function checksDynamicCast(expected:CompilerType):Bool
		return isStrictContext() && !hasNaturalDefault(expected);

	/** Whether the current typing context is enforced strict null safety (not warn-only, not inside `@:nullSafety(Off)`). */
	public function isStrictContext():Bool {
		if (!session.hasBody())
			return false;
		var ctx = session.currentContext;
		return ctx.nullSafetyOffDepth == 0 && !ctx.nullSafetyWarns
			&& (ctx.nullSafetyMode == Strict || ctx.nullSafetyMode == StrictThreaded);
	}

	function needsRuntimeNonNullCheck(expected:CompilerType):Bool
		return switch Monomorphs.follow(expected) {
			case TTypeParameter(_, _) | TNever | TMonomorph(_): false;
			default: !hasNaturalDefault(expected);
		};

	static function baseTypeName(owner:String):String {
		var lt = owner.indexOf("<");
		return lt < 0 ? owner : owner.substr(0, lt);
	}

	function isStrictClass(owner:String):Bool {
		var name = baseTypeName(owner);
		var decl = declarationOf(name);
		if (decl == null)
			return false;
		var resolved = resolve(name, decl, []);
		return !resolved.warns && (resolved.mode == Strict || resolved.mode == StrictThreaded);
	}

	function isStrictFunction(callee:String):Bool {
		if (callee.length == 0 || callee.indexOf("$") >= 0 || StringTools.startsWith(callee, "__"))
			return false;
		var lastDot = callee.lastIndexOf(".");
		if (lastDot > 0) {
			var owner = baseTypeName(callee.substr(0, lastDot));
			var member = callee.substr(lastDot + 1);
			var decl = declarationOf(owner);
			if (decl != null) {
				var memberMeta = decl.member(member);
				if (memberMeta != null) {
					var resolved = resolve(owner, decl, memberMeta);
					return !resolved.warns && (resolved.mode == Strict || resolved.mode == StrictThreaded);
				}
			}
		}
		var fn = session.signatureOf(callee);
		if (fn == null || fn.name != callee || fn.isExtern == true)
			return false;
		var module = lastDot < 0 ? fileModule(fn.span) : callee.substr(0, lastDot);
		var resolved = resolve(module, {metadata: [], span: fn.span, member: _ -> null},
			fn.metadata == null ? [] : fn.metadata);
		return !resolved.warns && (resolved.mode == Strict || resolved.mode == StrictThreaded);
	}

	function isCalleeFilledDefaultArgument(callee:String, position:Int, expected:CompilerType):Bool {
		if (position <= 0)
			return false;
		var signature = session.signatureOf(callee);
		if (signature == null) {
			var lastDot = callee.lastIndexOf(".");
			if (lastDot > 0) {
				var owner = callee.substr(0, lastDot);
				var base = baseTypeName(owner);
				if (base != owner)
					signature = session.signatureOf(base + callee.substr(lastDot));
			}
		}
		if (signature == null || position > signature.arguments.length)
			return false;
		var argument = signature.arguments[position - 1];
		return argument != null
			&& compiler.types.typing.calls.DefaultArguments.filledByCallee(argument, expected, session.relations);
	}

	/**
	 * Whether argument `position` (from 1) to `callee` of type `expected` crosses from unchecked code into a strict
	 * function's non-nullable reference parameter that is not filled by the callee's default-argument prologue
	 * (ADR 0041 Stage 2).
	 */
	public function requiresLegacyToStrictFunctionCheck(callee:String, expected:CompilerType, position:Int):Bool
		return session.hasBody() && !isStrictContext() && needsRuntimeNonNullCheck(expected)
			&& isStrictFunction(callee) && !isCalleeFilledDefaultArgument(callee, position, expected);

	/** Guards a legacy-to-strict field write (columnar path) on `owner`. */
	public function guardLegacyToStrictFieldId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType,
			owner:String):TypedExprId {
		if (!session.hasBody() || isStrictContext() || !needsRuntimeNonNullCheck(expected) || !isStrictClass(owner))
			return valueId;
		if (b.exprKindAt(valueId) == compiler.types.TypedBody.TypedExprKind.KCast && b.exprArg1At(valueId) != 0)
			return valueId;
		return b.emitCastId(valueId, expected, b.exprSpanAt(valueId), true);
	}

	/** Guards a legacy-to-strict instance field write (columnar path) on receiver type `receiverType`. */
	public function guardLegacyToStrictFieldReceiverId(b:TypedBodyBuilder, valueId:TypedExprId, expected:CompilerType,
			receiverType:CompilerType):TypedExprId {
		if (!session.hasBody() || isStrictContext() || !needsRuntimeNonNullCheck(expected))
			return valueId;
		return switch Monomorphs.follow(receiverType) {
			case TInstance(NominalKind.Class, owner, _):
				guardLegacyToStrictFieldId(b, valueId, expected, owner.name);
			default:
				valueId;
		};
	}

	/** Guards a legacy-to-strict field write (tree path) on class `owner`. */
	public function guardLegacyToStrictFieldOwner(value:TypedExpression, expected:CompilerType,
			owner:String):TypedExpression {
		if (!session.hasBody() || isStrictContext() || !needsRuntimeNonNullCheck(expected) || !isStrictClass(owner))
			return value;
		if (value.nonNullCast)
			return value;
		return new TypedExpression(TCast(value), expected, value.span, false, null, null, null, null, true);
	}

	/** Guards a legacy-to-strict instance field write (tree path) on receiver type `receiverType`. */
	public function guardLegacyToStrictField(value:TypedExpression, expected:CompilerType,
			receiverType:CompilerType):TypedExpression {
		if (!session.hasBody() || isStrictContext() || !needsRuntimeNonNullCheck(expected))
			return value;
		return switch Monomorphs.follow(receiverType) {
			case TInstance(NominalKind.Class, owner, _):
				guardLegacyToStrictFieldOwner(value, expected, owner.name);
			default:
				value;
		};
	}

	public function checkReceiverId(b:TypedBodyBuilder, id:TypedExprId, member:String, span:SourceSpan):Void
		if (active() && isNullableId(b, id))
			report('Cannot access "$member" of a nullable value.', span);

	public function checkCalleeId(b:TypedBodyBuilder, id:TypedExprId):Void
		if (active() && isNullableId(b, id))
			report("Cannot call a nullable value.", b.exprSpanAt(id));

	public function checkArrayAccessId(b:TypedBodyBuilder, id:TypedExprId, span:SourceSpan):Void
		if (active() && isNullableId(b, id))
			report("Cannot perform array access on nullable value.", span);

	public function checkIterableId(b:TypedBodyBuilder, id:TypedExprId):Void
		if (active() && isNullableId(b, id))
			report("Cannot iterate over nullable value.", b.exprSpanAt(id));

	public function checkThrowId(b:TypedBodyBuilder, id:TypedExprId, span:SourceSpan):Void
		if (active() && isNullableId(b, id))
			report("Cannot throw nullable value.", span);

	public function checkConcatenationId(b:TypedBodyBuilder, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):Void
		if (active() && b.exprTypeAt(leftId).match(TNullable(_) | TNull)
			&& b.exprTypeAt(rightId).match(TNullable(_) | TNull))
			report("Cannot concatenate two nullable values.", span);

	/** The span of `object.name` in `object.name(...)` at `span`, `object` at `objectSpan`: from the receiver to the name's end, as Haxe points. */
	public static function memberSpan(objectSpan:SourceSpan, name:String, span:SourceSpan):SourceSpan {
		var file = span.file, at = objectSpan.end;
		if (objectSpan.file.origin != file || at < span.start || at > span.end)
			return span;
		while (at < span.end && isSeparator(file.bytes.get(at)))
			at++;
		var length = file.utf8LengthAt(at, name);
		return length < 0 || at + length > span.end ? span : new SourceSpan(file, objectSpan.start, at + length);
	}

	static function isSeparator(code:Int):Bool
		return code == ".".code || code == "?".code || code == " ".code || code == "\t".code || code == "\n".code
			|| code == "\r".code;
}

/** The metadata of a checked declaration and a lookup of its members', null for a member it does not declare. */
private typedef CheckedDeclaration = {
	final metadata:Array<AstMetadata>;
	final span:SourceSpan;
	final member:String->Null<Array<AstMetadata>>;
}

/** A `ModeFold`'s state after the rules that reach one type, declared in the file at `path` (`NullSafety.rulesFold`). */
@:nullSafety(Strict)
private class RuleFold {
	public final path:String;
	public final off:Bool;
	public final mode:Null<NullSafetyMode>;
	public final warnsOnly:Bool;

	public function new(path:String, off:Bool, mode:Null<NullSafetyMode>, warnsOnly:Bool) {
		this.path = path;
		this.off = off;
		this.mode = mode;
		this.warnsOnly = warnsOnly;
	}
}

/** Haxe's `safety_mode` over the modes a body's rules and metadata state, in order (`NullSafety.resolve`). */
@:nullSafety(Strict)
private class ModeFold {
	/** The results `result` gives, shared: every body asks for one. */
	static final STRICT:{mode:NullSafetyMode, warns:Bool} = {mode: Strict, warns: false};

	static final STRICT_WARNS:{mode:NullSafetyMode, warns:Bool} = {mode: Strict, warns: true};
	static final STRICT_THREADED:{mode:NullSafetyMode, warns:Bool} = {mode: StrictThreaded, warns: false};
	static final STRICT_THREADED_WARNS:{mode:NullSafetyMode, warns:Bool} = {mode: StrictThreaded, warns: true};

	var off = false;
	var mode:Null<NullSafetyMode> = null;
	var warnsOnly = true;

	public function new() {}

	public function reset():Void {
		off = false;
		mode = null;
		warnsOnly = true;
	}

	/** Continues from `saved`, as if the modes folded into it were added again. */
	public function resume(saved:RuleFold):Void {
		off = saved.off;
		mode = saved.mode;
		warnsOnly = saved.warnsOnly;
	}

	/** The state so far, for the file at `path`. */
	public function save(path:String):RuleFold
		return new RuleFold(path, off, mode, warnsOnly);

	/** Off anywhere wins; Strict and StrictThreaded override Warn. */
	public function add(entry:NullSafetyMode):Void
		switch entry {
			case Off:
				off = true;
			case Warn:
				mode = Strict;
			case Strict, StrictThreaded:
				mode = entry;
				warnsOnly = false;
		}

	/** The mode found, or null when it is Off. */
	public function result():Null<{mode:NullSafetyMode, warns:Bool}> {
		var found = mode;
		if (off || found == null)
			return null;
		return switch found {
			case StrictThreaded: warnsOnly ? STRICT_THREADED_WARNS : STRICT_THREADED;
			case Strict: warnsOnly ? STRICT_WARNS : STRICT;
			case _: {mode: found, warns: warnsOnly};
		}
	}
}
