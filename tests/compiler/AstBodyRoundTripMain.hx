import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.semantic.AliasTable;
import compiler.semantic.DependencyScanner;
import compiler.semantic.LambdaCollector;
import compiler.semantic.LocalScope;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ScannedDependencies;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstChildren;
import compiler.syntax.AstExprRef;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.types.analysis.AstScan;
import platform.HostFiles;

/**
 * Verifies lossless `AstBody.encode -> decode` structural round-trip across:
 * 1. Synthetic coverage of all 25 `AstStatement` and 72 `AstExpression` variants (including `SourceSpan` with
 *    `generatedView`, `AstReference`, `TemporaryLocal` identity, `-0.0` / `NaN` floats, 64-bit `Int64Literal`,
 *    optional `Bool` tri-state, direct builder emitters, `walk` / `forEach*Child`, and `release()`).
 * 2. Real compiler source files (`Parser.hx`, `TypedBody.hx`, `ModuleCanonicalizer.hx`, `AstBody.hx`, `Source.hx`,
 *    `IrColumn.hx`).
 */
class AstBodyRoundTripMain {
	static final COMPILER_FILES = [
		"src/compiler/syntax/Parser.hx",
		"src/compiler/types/TypedBody.hx",
		"src/compiler/semantic/ModuleCanonicalizer.hx",
		"src/compiler/syntax/AstBody.hx",
		"src/compiler/core/Source.hx",
		"src/compiler/core/IntColumn.hx",
	];

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw new InternalError('AstBodyRoundTripMain failed: $message');
	}

	static function assertSpanEq(a:Null<SourceSpan>, b:Null<SourceSpan>, ctx:String):Void {
		if (a == null && b == null)
			return;
		if (a == null || b == null) {
			assert(false, '$ctx: span nullability mismatch');
			return;
		}
		assert(a.file == b.file && a.start == b.start && a.end == b.end,
			'$ctx: span mismatch (${a.file.path}:${a.start}..${a.end} vs ${b.file.path}:${b.start}..${b.end})');
	}

	static function assertRefEq(a:Null<AstReference>, b:Null<AstReference>, ctx:String):Void {
		if (a == null && b == null)
			return;
		if (a == null || b == null) {
			assert(false, '$ctx: AstReference nullability mismatch');
			return;
		}
		assert(a.isBare == b.isBare && a.written == b.written,
			'$ctx: AstReference mismatch (${a.isBare}/${a.written} vs ${b.isBare}/${b.written})');
	}

	static function assertOptBoolEq(a:Null<Bool>, b:Null<Bool>, ctx:String):Void {
		assert(a == b && ((a == null) == (b == null)), '$ctx: Null<Bool> mismatch ($a vs $b)');
	}

	static function assertFloatEq(a:Float, b:Float, ctx:String):Void {
		if (Math.isNaN(a) && Math.isNaN(b))
			return;
		assert(a == b, '$ctx: float mismatch ($a vs $b)');
		if (a == 0.0)
			assert((1.0 / a < 0.0) == (1.0 / b < 0.0), '$ctx: signed zero mismatch');
	}

	static function assertTypeEq(a:Null<AstType>, b:Null<AstType>, ctx:String):Void {
		if (a == null && b == null)
			return;
		assert(a != null && b != null, '$ctx: AstType nullability mismatch');
		switch [a, b] {
			case [IntType, IntType], [BoolType, BoolType], [FloatType, FloatType], [StringType, StringType],
				[VoidType, VoidType], [InferredType, InferredType]:
			case [ErrorType(sa), ErrorType(sb)]:
				assertSpanEq(sa, sb, '$ctx.ErrorType');
			case [NativeAbstractType(da, ta), NativeAbstractType(db, tb)]:
				assert(da == db && ta == tb, '$ctx.NativeAbstractType');
			case [NamedType(na), NamedType(nb)]:
				assert(na == nb, '$ctx.NamedType');
			case [AppliedType(na, aa), AppliedType(nb, ab)]:
				assert(na == nb && aa.length == ab.length, '$ctx.AppliedType');
				for (i in 0...aa.length)
					assertTypeEq(aa[i], ab[i], '$ctx.AppliedType[$i]');
			case [ArrayType(ea), ArrayType(eb)]:
				assertTypeEq(ea, eb, '$ctx.ArrayType');
			case [MapType(ka, va), MapType(kb, vb)]:
				assertTypeEq(ka, kb, '$ctx.MapType.key');
				assertTypeEq(va, vb, '$ctx.MapType.value');
			case [NullableType(ea), NullableType(eb)]:
				assertTypeEq(ea, eb, '$ctx.NullableType');
			case [FunctionType(aa, ra, fa), FunctionType(ab, rb, fb)]:
				assert(aa.length == ab.length && fa.length == fb.length, '$ctx.FunctionType');
				for (i in 0...aa.length)
					assertTypeEq(aa[i], ab[i], '$ctx.FunctionType.arg[$i]');
				for (i in 0...fa.length)
					assert(fa[i] == fb[i], '$ctx.FunctionType.flag[$i]');
				assertTypeEq(ra, rb, '$ctx.FunctionType.result');
			case [AnonymousType(fa), AnonymousType(fb)]:
				assert(fa.length == fb.length, '$ctx.AnonymousType');
				for (i in 0...fa.length) {
					assert(fa[i].name == fb[i].name && fa[i].optional == fb[i].optional
						&& fa[i].isFinal == fb[i].isFinal, '$ctx.AnonymousType[$i]');
					assertTypeEq(fa[i].type, fb[i].type, '$ctx.AnonymousType[$i].type');
					assertSpanEq(fa[i].span, fb[i].span, '$ctx.AnonymousType[$i].span');
				}
			default:
				assert(false, '$ctx: AstType variant mismatch ($a vs $b)');
		}
	}

	static function assertStmtsEq(a:Array<AstStatement>, b:Array<AstStatement>, ctx:String):Void {
		assert(a.length == b.length, '$ctx: stmt count mismatch (${a.length} vs ${b.length})');
		for (i in 0...a.length)
			assertStmtEq(a[i], b[i], '$ctx[$i]');
	}

	static function assertExprsEq(a:Array<AstExpression>, b:Array<AstExpression>, ctx:String):Void {
		assert(a.length == b.length, '$ctx: expr count mismatch (${a.length} vs ${b.length})');
		for (i in 0...a.length)
			assertExprEq(a[i], b[i], '$ctx[$i]');
	}

	static function assertStmtEq(a:AstStatement, b:AstStatement, ctx:String):Void {
		switch [a, b] {
			case [AnnotatedStatement(ma, sa, spa), AnnotatedStatement(mb, sb, spb)]:
				assert(ma == mb, '$ctx.AnnotatedStatement.meta');
				assertStmtEq(sa, sb, '$ctx.AnnotatedStatement.stmt');
				assertSpanEq(spa, spb, '$ctx.AnnotatedStatement.span');
			case [ErrorStatement(spa), ErrorStatement(spb)]:
				assertSpanEq(spa, spb, '$ctx.ErrorStatement');
			case [UninitializedDeclaration(na, ta, spa, nsa), UninitializedDeclaration(nb, tb, spb, nsb)]:
				assert(na == nb, '$ctx.UninitializedDeclaration.name');
				assertTypeEq(ta, tb, '$ctx.UninitializedDeclaration.type');
				assertSpanEq(spa, spb, '$ctx.UninitializedDeclaration.span');
				assertSpanEq(nsa, nsb, '$ctx.UninitializedDeclaration.nameSpan');
			case [VarDeclaration(na, ta, ia, spa, nsa, fa), VarDeclaration(nb, tb, ib, spb, nsb, fb)]:
				assert(fa == fb, '$ctx.VarDeclaration.isFinal');
				assert(na == nb, '$ctx.VarDeclaration.name');
				assertTypeEq(ta, tb, '$ctx.VarDeclaration.type');
				assertExprEq(ia, ib, '$ctx.VarDeclaration.init');
				assertSpanEq(spa, spb, '$ctx.VarDeclaration.span');
				assertSpanEq(nsa, nsb, '$ctx.VarDeclaration.nameSpan');
			case [ScopedDeclaration(na, ta, ia, spa, nsa), ScopedDeclaration(nb, tb, ib, spb, nsb)]:
				assert(na == nb, '$ctx.ScopedDeclaration.name');
				assertTypeEq(ta, tb, '$ctx.ScopedDeclaration.type');
				assertExprEq(ia, ib, '$ctx.ScopedDeclaration.init');
				assertSpanEq(spa, spb, '$ctx.ScopedDeclaration.span');
				assertSpanEq(nsa, nsb, '$ctx.ScopedDeclaration.nameSpan');
			case [Assignment(na, ea, spa, ca, ra), Assignment(nb, eb, spb, cb, rb)]:
				assert(na == nb, '$ctx.Assignment.name');
				assertExprEq(ea, eb, '$ctx.Assignment.expr');
				assertSpanEq(spa, spb, '$ctx.Assignment.span');
				assertOptBoolEq(ca, cb, '$ctx.Assignment.compound');
				assertRefEq(ra, rb, '$ctx.Assignment.ref');
			case [TemporaryDeclaration(la, ta, ia, spa), TemporaryDeclaration(lb, tb, ib, spb)]:
				assert(la == lb, '$ctx.TemporaryDeclaration.local');
				assertTypeEq(ta, tb, '$ctx.TemporaryDeclaration.type');
				assertExprEq(ia, ib, '$ctx.TemporaryDeclaration.init');
				assertSpanEq(spa, spb, '$ctx.TemporaryDeclaration.span');
			case [TemporaryAssignment(la, ea, spa), TemporaryAssignment(lb, eb, spb)]:
				assert(la == lb, '$ctx.TemporaryAssignment.local');
				assertExprEq(ea, eb, '$ctx.TemporaryAssignment.expr');
				assertSpanEq(spa, spb, '$ctx.TemporaryAssignment.span');
			case [DeclaredAssignment(na, da, ea, spa), DeclaredAssignment(nb, db, eb, spb)]:
				assert(na == nb && da == db, '$ctx.DeclaredAssignment');
				assertExprEq(ea, eb, '$ctx.DeclaredAssignment.expr');
				assertSpanEq(spa, spb, '$ctx.DeclaredAssignment.span');
			case [IndexAssignment(aa, ia, ea, spa), IndexAssignment(ab, ib, eb, spb)]:
				assertExprEq(aa, ab, '$ctx.IndexAssignment.array');
				assertExprEq(ia, ib, '$ctx.IndexAssignment.index');
				assertExprEq(ea, eb, '$ctx.IndexAssignment.expr');
				assertSpanEq(spa, spb, '$ctx.IndexAssignment.span');
			case [FieldAssignment(oa, fa, ea, spa), FieldAssignment(ob, fb, eb, spb)]:
				assert(fa == fb, '$ctx.FieldAssignment.field');
				assertExprEq(oa, ob, '$ctx.FieldAssignment.obj');
				assertExprEq(ea, eb, '$ctx.FieldAssignment.expr');
				assertSpanEq(spa, spb, '$ctx.FieldAssignment.span');
			case [Return(ea, spa), Return(eb, spb)]:
				assertExprEq(ea, eb, '$ctx.Return.expr');
				assertSpanEq(spa, spb, '$ctx.Return.span');
			case [ReturnVoid(spa), ReturnVoid(spb)]:
				assertSpanEq(spa, spb, '$ctx.ReturnVoid');
			case [Throw(ea, spa), Throw(eb, spb)]:
				assertExprEq(ea, eb, '$ctx.Throw.expr');
				assertSpanEq(spa, spb, '$ctx.Throw.span');
			case [Defer(ba, spa), Defer(bb, spb)]:
				assertStmtsEq(ba, bb, '$ctx.Defer.body');
				assertSpanEq(spa, spb, '$ctx.Defer.span');
			case [Try(ta, ca, spa), Try(tb, cb, spb)]:
				assertStmtsEq(ta, tb, '$ctx.Try.tryBranch');
				assert(ca.length == cb.length, '$ctx.Try.catches.length');
				for (i in 0...ca.length) {
					assert(ca[i].name == cb[i].name, '$ctx.Try.catch[$i].name');
					assertSpanEq(ca[i].nameSpan, cb[i].nameSpan, '$ctx.Try.catch[$i].nameSpan');
					assertTypeEq(ca[i].type, cb[i].type, '$ctx.Try.catch[$i].type');
					assertStmtsEq(ca[i].statements, cb[i].statements, '$ctx.Try.catch[$i].stmts');
					assertSpanEq(ca[i].span, cb[i].span, '$ctx.Try.catch[$i].span');
				}
				assertSpanEq(spa, spb, '$ctx.Try.span');
			case [If(ca, ta, ea, spa), If(cb, tb, eb, spb)]:
				assertExprEq(ca, cb, '$ctx.If.cond');
				assertStmtsEq(ta, tb, '$ctx.If.then');
				assertStmtsEq(ea, eb, '$ctx.If.else');
				assertSpanEq(spa, spb, '$ctx.If.span');
			case [While(ca, ba, spa), While(cb, bb, spb)]:
				assertExprEq(ca, cb, '$ctx.While.cond');
				assertStmtsEq(ba, bb, '$ctx.While.body');
				assertSpanEq(spa, spb, '$ctx.While.span');
			case [DoWhile(ba, ca, spa), DoWhile(bb, cb, spb)]:
				assertStmtsEq(ba, bb, '$ctx.DoWhile.body');
				assertExprEq(ca, cb, '$ctx.DoWhile.cond');
				assertSpanEq(spa, spb, '$ctx.DoWhile.span');
			case [ForIn(ka, va, ia, ba, spa, ksa, vsa), ForIn(kb, vb, ib, bb, spb, ksb, vsb)]:
				assert(ka == kb && va == vb, '$ctx.ForIn.names');
				assertExprEq(ia, ib, '$ctx.ForIn.iter');
				assertStmtsEq(ba, bb, '$ctx.ForIn.body');
				assertSpanEq(spa, spb, '$ctx.ForIn.span');
				assertSpanEq(ksa, ksb, '$ctx.ForIn.keySpan');
				assertSpanEq(vsa, vsb, '$ctx.ForIn.valueSpan');
			case [Break(spa), Break(spb)]:
				assertSpanEq(spa, spb, '$ctx.Break');
			case [Continue(spa), Continue(spb)]:
				assertSpanEq(spa, spb, '$ctx.Continue');
			case [Switch(ea, ca, da, ha, spa), Switch(eb, cb, db, hb, spb)]:
				assertExprEq(ea, eb, '$ctx.Switch.expr');
				assert(ca.length == cb.length && ha == hb, '$ctx.Switch.cases');
				for (i in 0...ca.length) {
					assertExprsEq(ca[i].patterns, cb[i].patterns, '$ctx.Switch.case[$i].patterns');
					assertOptExprEq(ca[i].guard, cb[i].guard, '$ctx.Switch.case[$i].guard');
					assertStmtsEq(ca[i].statements, cb[i].statements, '$ctx.Switch.case[$i].stmts');
					assertSpanEq(ca[i].span, cb[i].span, '$ctx.Switch.case[$i].span');
				}
				assertStmtsEq(da, db, '$ctx.Switch.default');
				assertSpanEq(spa, spb, '$ctx.Switch.span');
			case [Increment(na, da, spa, ra), Increment(nb, db, spb, rb)]:
				assert(na == nb && da == db, '$ctx.Increment');
				assertSpanEq(spa, spb, '$ctx.Increment.span');
				assertRefEq(ra, rb, '$ctx.Increment.ref');
			case [Expression(ea, spa), Expression(eb, spb)]:
				assertExprEq(ea, eb, '$ctx.Expression.expr');
				assertSpanEq(spa, spb, '$ctx.Expression.span');
			default:
				assert(false, '$ctx: AstStatement variant mismatch ($a vs $b)');
		}
	}

	static function assertOptExprEq(a:Null<AstExpression>, b:Null<AstExpression>, ctx:String):Void {
		if (a == null && b == null)
			return;
		if (a == null || b == null) {
			assert(false, '$ctx: Null<AstExpression> mismatch');
			return;
		}
		assertExprEq(a, b, ctx);
	}

	static function assertExprEq(a:AstExpression, b:AstExpression, ctx:String):Void {
		switch [a, b] {
			case [AnnotatedExpression(ma, ea, spa), AnnotatedExpression(mb, eb, spb)]:
				assert(ma == mb, '$ctx.AnnotatedExpression.meta');
				assertExprEq(ea, eb, '$ctx.AnnotatedExpression.expr');
				assertSpanEq(spa, spb, '$ctx.AnnotatedExpression.span');
			case [IntegerLiteral(va, spa), IntegerLiteral(vb, spb)]:
				assert(va == vb, '$ctx.IntegerLiteral');
				assertSpanEq(spa, spb, '$ctx.IntegerLiteral.span');
			case [HexBitsLiteral(va, spa), HexBitsLiteral(vb, spb)]:
				assert(va == vb, '$ctx.HexBitsLiteral');
				assertSpanEq(spa, spb, '$ctx.HexBitsLiteral.span');
			case [Int64Literal(va, spa), Int64Literal(vb, spb)]:
				assert(va == vb, '$ctx.Int64Literal');
				assertSpanEq(spa, spb, '$ctx.Int64Literal.span');
			case [FloatLiteral(va, spa), FloatLiteral(vb, spb)]:
				assertFloatEq(va, vb, '$ctx.FloatLiteral');
				assertSpanEq(spa, spb, '$ctx.FloatLiteral.span');
			case [StringLiteral(va, spa), StringLiteral(vb, spb)]:
				assert(va == vb, '$ctx.StringLiteral');
				assertSpanEq(spa, spb, '$ctx.StringLiteral.span');
			case [BoolLiteral(va, spa), BoolLiteral(vb, spb)]:
				assert(va == vb, '$ctx.BoolLiteral');
				assertSpanEq(spa, spb, '$ctx.BoolLiteral.span');
			case [NullLiteral(spa), NullLiteral(spb)], [Unreachable(spa), Unreachable(spb)],
				[EmptyExpression(spa), EmptyExpression(spb)], [ErrorExpression(spa), ErrorExpression(spb)],
				[DefaultArgument(spa), DefaultArgument(spb)], [BreakExpression(spa), BreakExpression(spb)],
				[ContinueExpression(spa), ContinueExpression(spb)]:
				assertSpanEq(spa, spb, '$ctx.leaf');
			case [Variable(na, spa, ra), Variable(nb, spb, rb)]:
				assert(na == nb, '$ctx.Variable.name');
				assertSpanEq(spa, spb, '$ctx.Variable.span');
				assertRefEq(ra, rb, '$ctx.Variable.ref');
			case [TemporaryVariable(la, spa), TemporaryVariable(lb, spb)]:
				assert(la == lb, '$ctx.TemporaryVariable.local');
				assertSpanEq(spa, spb, '$ctx.TemporaryVariable.span');
			case [DeclaredVariable(na, da, spa), DeclaredVariable(nb, db, spb)]:
				assert(na == nb && da == db, '$ctx.DeclaredVariable');
				assertSpanEq(spa, spb, '$ctx.DeclaredVariable.span');
			case [Member(oa, na, spa), Member(ob, nb, spb)]:
				assert(na == nb, '$ctx.Member.name');
				assertExprEq(oa, ob, '$ctx.Member.obj');
				assertSpanEq(spa, spb, '$ctx.Member.span');
			case [Add(la, ra, spa), Add(lb, rb, spb)], [Sub(la, ra, spa), Sub(lb, rb, spb)],
				[Mul(la, ra, spa), Mul(lb, rb, spb)], [Div(la, ra, spa), Div(lb, rb, spb)],
				[Mod(la, ra, spa), Mod(lb, rb, spb)], [BitAnd(la, ra, spa), BitAnd(lb, rb, spb)],
				[BitXor(la, ra, spa), BitXor(lb, rb, spb)], [BitOr(la, ra, spa), BitOr(lb, rb, spb)],
				[ShiftLeft(la, ra, spa), ShiftLeft(lb, rb, spb)], [ShiftRight(la, ra, spa), ShiftRight(lb, rb, spb)],
				[UnsignedShiftRight(la, ra, spa), UnsignedShiftRight(lb, rb, spb)],
				[Less(la, ra, spa), Less(lb, rb, spb)], [LessEqual(la, ra, spa), LessEqual(lb, rb, spb)],
				[Greater(la, ra, spa), Greater(lb, rb, spb)], [GreaterEqual(la, ra, spa), GreaterEqual(lb, rb, spb)],
				[Equal(la, ra, spa), Equal(lb, rb, spb)], [NotEqual(la, ra, spa), NotEqual(lb, rb, spb)],
				[And(la, ra, spa), And(lb, rb, spb)], [Or(la, ra, spa), Or(lb, rb, spb)],
				[Extractor(la, ra, spa), Extractor(lb, rb, spb)], [Range(la, ra, spa), Range(lb, rb, spb)],
				[Index(la, ra, spa), Index(lb, rb, spb)]:
				assertExprEq(la, lb, '$ctx.bin.left');
				assertExprEq(ra, rb, '$ctx.bin.right');
				assertSpanEq(spa, spb, '$ctx.bin.span');
			case [Negate(va, spa), Negate(vb, spb)], [Not(va, spa), Not(vb, spb)],
				[Spread(va, spa), Spread(vb, spb)], [ThrowExpression(va, spa), ThrowExpression(vb, spb)],
				[Propagate(va, spa), Propagate(vb, spb)], [TextOf(va, spa), TextOf(vb, spb)]:
				assertExprEq(va, vb, '$ctx.un.val');
				assertSpanEq(spa, spb, '$ctx.un.span');
			case [Conditional(ca, ta, fa, spa), Conditional(cb, tb, fb, spb)]:
				assertExprEq(ca, cb, '$ctx.Conditional.cond');
				assertExprEq(ta, tb, '$ctx.Conditional.then');
				assertExprEq(fa, fb, '$ctx.Conditional.else');
				assertSpanEq(spa, spb, '$ctx.Conditional.span');
			case [BlockExpression(sa, ra, spa), BlockExpression(sb, rb, spb)]:
				assertStmtsEq(sa, sb, '$ctx.BlockExpression.stmts');
				assertExprEq(ra, rb, '$ctx.BlockExpression.result');
				assertSpanEq(spa, spb, '$ctx.BlockExpression.span');
			case [Capture(na, pa, spa), Capture(nb, pb, spb)]:
				assert(na == nb, '$ctx.Capture.name');
				assertExprEq(pa, pb, '$ctx.Capture.pattern');
				assertSpanEq(spa, spb, '$ctx.Capture.span');
			case [NamedArgument(na, va, spa), NamedArgument(nb, vb, spb)]:
				assert(na == nb, '$ctx.NamedArgument.name');
				assertExprEq(va, vb, '$ctx.NamedArgument.value');
				assertSpanEq(spa, spb, '$ctx.NamedArgument.span');
			case [Cast(ea, ta, spa), Cast(eb, tb, spb)]:
				assertExprEq(ea, eb, '$ctx.Cast.expr');
				assertTypeEq(ta, tb, '$ctx.Cast.target');
				assertSpanEq(spa, spb, '$ctx.Cast.span');
			case [CheckType(ea, ta, spa), CheckType(eb, tb, spb)]:
				assertExprEq(ea, eb, '$ctx.CheckType.expr');
				assertTypeEq(ta, tb, '$ctx.CheckType.type');
				assertSpanEq(spa, spb, '$ctx.CheckType.span');
			case [IsType(ea, ta, spa, nsa), IsType(eb, tb, spb, nsb)]:
				assertExprEq(ea, eb, '$ctx.IsType.expr');
				assertTypeEq(ta, tb, '$ctx.IsType.type');
				assertSpanEq(spa, spb, '$ctx.IsType.span');
				assertSpanEq(nsa, nsb, '$ctx.IsType.nameSpan');
			case [SafeCast(ea, ta, spa), SafeCast(eb, tb, spb)]:
				assertExprEq(ea, eb, '$ctx.SafeCast.expr');
				assertTypeEq(ta, tb, '$ctx.SafeCast.type');
				assertSpanEq(spa, spb, '$ctx.SafeCast.span');
			case [SwitchExpression(ea, ca, da, spa), SwitchExpression(eb, cb, db, spb)]:
				assertExprEq(ea, eb, '$ctx.SwitchExpression.expr');
				assert(ca.length == cb.length, '$ctx.SwitchExpression.cases.length');
				for (i in 0...ca.length) {
					assertExprsEq(ca[i].patterns, cb[i].patterns, '$ctx.SwitchExpression.case[$i].patterns');
					assertOptExprEq(ca[i].guard, cb[i].guard, '$ctx.SwitchExpression.case[$i].guard');
					assertExprEq(ca[i].result, cb[i].result, '$ctx.SwitchExpression.case[$i].result');
					assertSpanEq(ca[i].span, cb[i].span, '$ctx.SwitchExpression.case[$i].span');
				}
				assertOptExprEq(da, db, '$ctx.SwitchExpression.default');
				assertSpanEq(spa, spb, '$ctx.SwitchExpression.span');
			case [ObjectLiteral(fa, spa), ObjectLiteral(fb, spb)]:
				assert(fa.length == fb.length, '$ctx.ObjectLiteral.length');
				for (i in 0...fa.length) {
					assert(fa[i].name == fb[i].name, '$ctx.ObjectLiteral[$i].name');
					assertExprEq(fa[i].value, fb[i].value, '$ctx.ObjectLiteral[$i].value');
					assertSpanEq(fa[i].span, fb[i].span, '$ctx.ObjectLiteral[$i].span');
				}
				assertSpanEq(spa, spb, '$ctx.ObjectLiteral.span');
			case [ObjectInitializer(ta, fa, spa, ua), ObjectInitializer(tb, fb, spb, ub)]:
				assert(ua == ub, '$ctx.ObjectInitializer.isUpdate');
				assertExprEq(ta, tb, '$ctx.ObjectInitializer.target');
				assert(fa.length == fb.length, '$ctx.ObjectInitializer.length');
				for (i in 0...fa.length) {
					assert(fa[i].name == fb[i].name, '$ctx.ObjectInitializer[$i].name');
					assertExprEq(fa[i].value, fb[i].value, '$ctx.ObjectInitializer[$i].value');
					assertSpanEq(fa[i].span, fb[i].span, '$ctx.ObjectInitializer[$i].span');
				}
				assertSpanEq(spa, spb, '$ctx.ObjectInitializer.span');
			case [ArrayLiteral(va, spa), ArrayLiteral(vb, spb)]:
				assertExprsEq(va, vb, '$ctx.ArrayLiteral');
				assertSpanEq(spa, spb, '$ctx.ArrayLiteral.span');
			case [MapLiteral(ea, spa), MapLiteral(eb, spb)]:
				assert(ea.length == eb.length, '$ctx.MapLiteral.length');
				for (i in 0...ea.length) {
					assertExprEq(ea[i].key, eb[i].key, '$ctx.MapLiteral[$i].key');
					assertExprEq(ea[i].value, eb[i].value, '$ctx.MapLiteral[$i].value');
					assertSpanEq(ea[i].span, eb[i].span, '$ctx.MapLiteral[$i].span');
				}
				assertSpanEq(spa, spb, '$ctx.MapLiteral.span');
			case [
				ArrayComprehension(ka, va, ia, ca, vala, fa, spa, ksa, vsa),
				ArrayComprehension(kb, vb, ib, cb, valb, fb, spb, ksb, vsb)
			]:
				assert(ka == kb && va == vb && fa == fb, '$ctx.ArrayComprehension');
				assertExprEq(ia, ib, '$ctx.ArrayComprehension.iter');
				assertOptExprEq(ca, cb, '$ctx.ArrayComprehension.cond');
				assertExprEq(vala, valb, '$ctx.ArrayComprehension.value');
				assertSpanEq(spa, spb, '$ctx.ArrayComprehension.span');
				assertSpanEq(ksa, ksb, '$ctx.ArrayComprehension.keySpan');
				assertSpanEq(vsa, vsb, '$ctx.ArrayComprehension.valueSpan');
			case [
				MapComprehension(ka, va, ia, ca, keya, vala, spa, ksa, vsa),
				MapComprehension(kb, vb, ib, cb, keyb, valb, spb, ksb, vsb)
			]:
				assert(ka == kb && va == vb, '$ctx.MapComprehension');
				assertExprEq(ia, ib, '$ctx.MapComprehension.iter');
				assertOptExprEq(ca, cb, '$ctx.MapComprehension.cond');
				assertExprEq(keya, keyb, '$ctx.MapComprehension.key');
				assertExprEq(vala, valb, '$ctx.MapComprehension.value');
				assertSpanEq(spa, spb, '$ctx.MapComprehension.span');
				assertSpanEq(ksa, ksb, '$ctx.MapComprehension.keySpan');
				assertSpanEq(vsa, vsb, '$ctx.MapComprehension.valueSpan');
			case [Call(na, aa, spa, ra), Call(nb, ab, spb, rb)]:
				assert(na == nb, '$ctx.Call.name');
				assertExprsEq(aa, ab, '$ctx.Call.args');
				assertSpanEq(spa, spb, '$ctx.Call.span');
				assertRefEq(ra, rb, '$ctx.Call.ref');
			case [NativeLayoutQuery(ka, ta, fa, spa), NativeLayoutQuery(kb, tb, fb, spb)]:
				assert(ka == kb && fa == fb, '$ctx.NativeLayoutQuery');
				assertTypeEq(ta, tb, '$ctx.NativeLayoutQuery.type');
				assertSpanEq(spa, spb, '$ctx.NativeLayoutQuery.span');
			case [KeyPathLiteral(ra, fa, spa), KeyPathLiteral(rb, fb, spb)]:
				assertTypeEq(ra, rb, '$ctx.KeyPathLiteral.root');
				assert(fa.length == fb.length, '$ctx.KeyPathLiteral.fields.length');
				for (i in 0...fa.length)
					assert(fa[i] == fb[i], '$ctx.KeyPathLiteral.fields[$i]');
				assertSpanEq(spa, spb, '$ctx.KeyPathLiteral.span');
			case [ClosureCall(ca, aa, spa), ClosureCall(cb, ab, spb)]:
				assertExprEq(ca, cb, '$ctx.ClosureCall.callee');
				assertExprsEq(aa, ab, '$ctx.ClosureCall.args');
				assertSpanEq(spa, spb, '$ctx.ClosureCall.span');
			case [MethodCall(oa, na, aa, spa), MethodCall(ob, nb, ab, spb)]:
				assert(na == nb, '$ctx.MethodCall.name');
				assertExprEq(oa, ob, '$ctx.MethodCall.obj');
				assertExprsEq(aa, ab, '$ctx.MethodCall.args');
				assertSpanEq(spa, spb, '$ctx.MethodCall.span');
			case [GenericCall(ca, ta, spa), GenericCall(cb, tb, spb)]:
				assertExprEq(ca, cb, '$ctx.GenericCall.call');
				assert(ta.length == tb.length, '$ctx.GenericCall.types.length');
				for (i in 0...ta.length)
					assertTypeEq(ta[i], tb[i], '$ctx.GenericCall.types[$i]');
				assertSpanEq(spa, spb, '$ctx.GenericCall.span');
			case [New(na, aa, spa), New(nb, ab, spb)]:
				assert(na == nb, '$ctx.New.typeName');
				assertExprsEq(aa, ab, '$ctx.New.args');
				assertSpanEq(spa, spb, '$ctx.New.span');
			case [NewGeneric(na, ta, aa, spa), NewGeneric(nb, tb, ab, spb)]:
				assert(na == nb && ta.length == tb.length, '$ctx.NewGeneric');
				for (i in 0...ta.length)
					assertTypeEq(ta[i], tb[i], '$ctx.NewGeneric.types[$i]');
				assertExprsEq(aa, ab, '$ctx.NewGeneric.args');
				assertSpanEq(spa, spb, '$ctx.NewGeneric.span');
			case [NewArray(ea, la, spa), NewArray(eb, lb, spb)]:
				assertTypeEq(ea, eb, '$ctx.NewArray.elem');
				assertExprEq(la, lb, '$ctx.NewArray.len');
				assertSpanEq(spa, spb, '$ctx.NewArray.span');
			case [NewMap(ka, va, spa), NewMap(kb, vb, spb)]:
				assertTypeEq(ka, kb, '$ctx.NewMap.key');
				assertTypeEq(va, vb, '$ctx.NewMap.val');
				assertSpanEq(spa, spb, '$ctx.NewMap.span');
			case [PostfixIncrement(ta, da, spa), PostfixIncrement(tb, db, spb)]:
				assert(da == db, '$ctx.PostfixIncrement.delta');
				assertExprEq(ta, tb, '$ctx.PostfixIncrement.target');
				assertSpanEq(spa, spb, '$ctx.PostfixIncrement.span');
			case [AssignmentValue(sa, spa), AssignmentValue(sb, spb)]:
				assertStmtEq(sa, sb, '$ctx.AssignmentValue.stmt');
				assertSpanEq(spa, spb, '$ctx.AssignmentValue.span');
			case [Lambda(aa, sa, ia, spa, inla, nama, gena), Lambda(ab, sb, ib, spb, inlb, namb, genb)]:
				assert(ia == ib && aa.length == ab.length, '$ctx.Lambda');
				assertOptBoolEq(inla, inlb, '$ctx.Lambda.isInline');
				assertOptBoolEq(nama, namb, '$ctx.Lambda.isNamed');
				assert(gena == genb, '$ctx.Lambda.generic');
				for (i in 0...aa.length) {
					assert(aa[i].name == ab[i].name && aa[i].optional == ab[i].optional
						&& aa[i].local == ab[i].local && aa[i].metadata == ab[i].metadata, '$ctx.Lambda.arg[$i]');
					assertTypeEq(aa[i].type, ab[i].type, '$ctx.Lambda.arg[$i].type');
					assertSpanEq(aa[i].span, ab[i].span, '$ctx.Lambda.arg[$i].span');
					assertSpanEq(aa[i].nameSpan, ab[i].nameSpan, '$ctx.Lambda.arg[$i].nameSpan');
					assertOptExprEq(aa[i].defaultValue, ab[i].defaultValue, '$ctx.Lambda.arg[$i].default');
					assertSpanEq(aa[i].defaultValueSpan, ab[i].defaultValueSpan, '$ctx.Lambda.arg[$i].defaultSpan');
					assertOptBoolEq(aa[i].escapesByDefault, ab[i].escapesByDefault, '$ctx.Lambda.arg[$i].escapes');
				}
				assertStmtsEq(sa, sb, '$ctx.Lambda.stmts');
				assertSpanEq(spa, spb, '$ctx.Lambda.span');
			default:
				assert(false, '$ctx: AstExpression variant mismatch ($a vs $b)');
		}
	}

	static function testSyntheticAllVariants(builder:AstBodyBuilder):Void {
		var file = new SourceFile("synthetic.hx", "var x = 1; // synthetic roundtrip coverage");
		var genView = file.generatedView("astbody-test");
		var s0 = new SourceSpan(file, 0, 10);
		var s1 = new SourceSpan(file, 4, 5);
		var sGen = new SourceSpan(genView, 2, 8);
		var temps = new TemporaryNumbers(TemporaryNumbers.SYNTAX);
		var tmp = temps.make("tmp0");
		var refBare = AstReference.BARE;
		var refQual = new AstReference(false, null);
		var refRenBare = new AstReference(true, "Orig");
		var refRenQual = new AstReference(false, "pack.Orig");

		var eInt = IntegerLiteral(42, s0);
		var eVar = Variable("x", s1, refBare);
		var eAllExprs:Array<AstExpression> = [
			AnnotatedExpression(PrivateAccess, eVar, s0),
			AnnotatedExpression(NullSafetyOff, eInt, sGen),
			AnnotatedExpression(NullableOnly, BoolLiteral(true, s1), s0),
			IntegerLiteral(-123456, s0),
			HexBitsLiteral(cast 0xDEADBEEF, s1),
			Int64Literal(std.Int64.make(0x12345678, cast 0x9ABCDEF0), s0),
			FloatLiteral(-0.0, s0),
			FloatLiteral(Math.NaN, s1),
			FloatLiteral(3.14159265358979, sGen),
			StringLiteral("hello\nworld", s0),
			BoolLiteral(false, s1),
			NullLiteral(s0),
			Unreachable(sGen),
			EmptyExpression(s0),
			ErrorExpression(s1),
			Variable("a", s0, null),
			Variable("b", s1, refBare),
			Variable("c", s0, refQual),
			Variable("d", s1, refRenBare),
			Variable("e", sGen, refRenQual),
			TemporaryVariable(tmp, s0),
			DeclaredVariable("localX", 17, s1),
			Member(eVar, "field", s0),
			Add(eInt, eVar, s0),
			Sub(eInt, eVar, s0),
			Mul(eInt, eVar, s0),
			Div(eInt, eVar, s0),
			Mod(eInt, eVar, s0),
			BitAnd(eInt, eVar, s0),
			BitXor(eInt, eVar, s0),
			BitOr(eInt, eVar, s0),
			ShiftLeft(eInt, eVar, s0),
			ShiftRight(eInt, eVar, s0),
			UnsignedShiftRight(eInt, eVar, s0),
			Negate(eInt, s0),
			Less(eInt, eVar, s0),
			LessEqual(eInt, eVar, s0),
			Greater(eInt, eVar, s0),
			GreaterEqual(eInt, eVar, s0),
			Equal(eInt, eVar, s0),
			NotEqual(eInt, eVar, s0),
			Not(BoolLiteral(true, s0), s1),
			And(BoolLiteral(true, s0), BoolLiteral(false, s1), sGen),
			Or(BoolLiteral(false, s0), BoolLiteral(true, s1), s0),
			Conditional(BoolLiteral(true, s0), eInt, eVar, sGen),
			BlockExpression([VarDeclaration("inner", IntType, eInt, s0, s1)], eVar, sGen),
			Capture("cap", eVar, s0),
			Extractor(eVar, eInt, s0),
			Spread(eVar, s0),
			NamedArgument("argName", eInt, s0),
			DefaultArgument(sGen),
			ThrowExpression(StringLiteral("boom", s0), s1),
			Propagate(eVar, s0),
			BreakExpression(s0),
			ContinueExpression(s1),
			Cast(eVar, null, s0),
			Cast(eVar, NamedType("Foo"), s1),
			CheckType(eVar, IntType, s0),
			IsType(eVar, NamedType("Bar"), s1, s0),
			SafeCast(eVar, NamedType("Bar"), s1),
			TextOf(eInt, s0),
			SwitchExpression(eVar, [{
				patterns: [eInt, IntegerLiteral(7, s1)],
				guard: BoolLiteral(true, sGen),
				result: StringLiteral("ok", s0),
				span: s1
			}], StringLiteral("def", s0), sGen),
			ObjectLiteral([{name: "k", value: eInt, span: s1}], s0),
			ObjectInitializer(eVar, [{name: "k", value: eInt, span: s1}], s0),
			ObjectInitializer(eVar, [{name: "k", value: eInt, span: s1}, {name: "l", value: eVar, span: s0}], sGen,
				true),
			ObjectInitializer(eVar, [], s0, true),
			ArrayLiteral([eInt, eVar], s0),
			MapLiteral([{key: StringLiteral("a", s0), value: eInt, span: s1}], sGen),
			ArrayComprehension("k", "v", eVar, BoolLiteral(true, s0), eInt, true, s0, s1, sGen),
			ArrayComprehension("x", null, eVar, null, eInt, false, s0, s1, null),
			MapComprehension("k", "v", eVar, BoolLiteral(true, s0), eVar, eInt, s0, s1, sGen),
			Range(IntegerLiteral(0, s0), IntegerLiteral(10, s1), sGen),
			Call("f0", [], s0, null),
			Call("f1", [eInt], s1, refBare),
			Call("f2", [eInt, eVar], s0, refRenBare),
			NativeLayoutQuery(SizeOf, IntType, null, s0),
			NativeLayoutQuery(AlignOf, FloatType, null, s0),
			NativeLayoutQuery(OffsetOf, NamedType("Point"), "y", s1),
			NativeLayoutQuery(TypeInfo, StringType, null, sGen),
			KeyPathLiteral(NamedType("User"), ["profile", "name"], s0),
			ClosureCall(eVar, [eInt], s0),
			MethodCall(eVar, "m0", [], s0),
			MethodCall(eVar, "m1", [eInt, eVar], s1),
			GenericCall(Call("decode", [eVar], s0, refBare), [NamedType("User"), IntType], s1),
			New("Box", [eInt], s0),
			NewGeneric("Pair", [IntType, StringType], [eInt, StringLiteral("s", s1)], sGen),
			NewArray(IntType, eInt, s0),
			NewMap(StringType, IntType, s0),
			Index(eVar, eInt, s0),
			PostfixIncrement(eVar, 1, s0),
			AssignmentValue(Assignment("x", eInt, s0, true, refBare), s1),
			Lambda([{
				name: "p",
				type: IntType,
				span: s0,
				nameSpan: s1,
				optional: true,
				defaultValue: eInt,
				defaultValueSpan: sGen,
				local: tmp,
				metadata: null,
				escapesByDefault: true
			}], [Return(eVar, s0)], "fn#0", sGen, true, false, null),
		];

		var stmts:Array<AstStatement> = [
			AnnotatedStatement(PrivateAccess, ReturnVoid(s0), sGen),
			ErrorStatement(s1),
			UninitializedDeclaration("u", FloatType, s0, s1),
			VarDeclaration("v1", null, eInt, s0, s1),
			VarDeclaration("v2", IntType, eVar, s0, sGen),
			VarDeclaration("f1", null, eInt, s0, s1, true),
			VarDeclaration("f2", IntType, eVar, s0, sGen, true),
			ScopedDeclaration("f1", null, eInt, s0, s1),
			ScopedDeclaration("f2", StringType, StringLiteral("s", s0), s0, s1),
			Assignment("a", eInt, s0),
			Assignment("b", eInt, s0, false, refBare),
			Assignment("c", eInt, s0, true, refRenQual),
			TemporaryDeclaration(tmp, null, eInt, s0),
			TemporaryDeclaration(tmp, BoolType, BoolLiteral(true, s0), sGen),
			TemporaryAssignment(tmp, eVar, s0),
			DeclaredAssignment("d", 99, eInt, s1),
			IndexAssignment(eVar, eInt, eInt, s0),
			FieldAssignment(eVar, "prop", eInt, s1),
			Return(eInt, s0),
			ReturnVoid(s1),
			Throw(StringLiteral("err", s0), sGen),
			Defer([ReturnVoid(s0)], s1),
			Try([ReturnVoid(s0)], [{
				name: "e",
				nameSpan: s1,
				type: StringType,
				statements: [Throw(eVar, s0)],
				span: sGen
			}], s0),
			If(BoolLiteral(true, s0), [ReturnVoid(s1)], [], s0),
			If(BoolLiteral(false, s0), [ReturnVoid(s1)], [Break(sGen)], s0),
			While(BoolLiteral(true, s0), [Continue(s1)], s0),
			DoWhile([Break(s0)], BoolLiteral(false, s1), sGen),
			ForIn("i", null, eVar, [Continue(s0)], s0, s1, null),
			ForIn("k", "v", eVar, [Break(s0)], s0, s1, sGen),
			Break(s0),
			Continue(s1),
			Switch(eVar, [{
				patterns: [eInt],
				guard: BoolLiteral(true, s0),
				statements: [Return(eInt, s1)],
				span: sGen
			}], [ReturnVoid(s0)], true, s0),
			Increment("i", 1, s0, refBare),
			Increment("j", -1, s1, refRenBare),
		];
		for (e in eAllExprs)
			stmts.push(Expression(e, s0));

		// Nested typing may reuse the builder while earlier expression bodies are still live.
		var refs = [for (e in eAllExprs) AstExprRef.ofSyntax(e, builder)];
		var body = AstBody.encode(stmts, builder);
		for (i in 0...refs.length) {
			var ref = refs[i];
			assert(ref.body.rootStatementCount() == 0, "standalone expression has no wrapper statement");
			assertExprEq(eAllExprs[i], ref.body.decodeExpression(ref.id), 'standalone expression $i');
			ref.body.release();
		}
		var decoded = body.decode();
		assertStmtsEq(stmts, decoded, "synthetic");

		// Verify walk() visits all reachable statements and expressions.
		var walkedStmts = 0;
		var walkedExprs = 0;
		body.walk(_ -> walkedStmts++, _ -> walkedExprs++, true);
		assert(walkedStmts == body.stmtCount(),
			'walkedStmts ($walkedStmts) != stmtCount (${body.stmtCount()})');
		assert(walkedExprs == body.exprCount,
			'walkedExprs ($walkedExprs) != exprCount (${body.exprCount})');

		// Verify direct builder emitters.
		builder.reset();
		var e1 = builder.emitIntLiteral(10, s0);
		var e2 = builder.emitVariable("x", s1, refBare);
		var sum = builder.emitBinary(KAdd, e1, e2, sGen);
		var sDecl = builder.emitVarDeclaration("y", null, sum, s0, s1);
		var sRet = builder.emitReturn(builder.emitVariable("y", s1, refBare), s0);
		var rootStart = builder.reservePool(2);
		builder.setPool(rootStart, sDecl);
		builder.setPool(rootStart + 1, sRet);
		var directBody = builder.finish(rootStart, 2);
		var directExpected:Array<AstStatement> = [
			VarDeclaration("y", null, Add(IntegerLiteral(10, s0), Variable("x", s1, refBare), sGen), s0, s1),
			Return(Variable("y", s1, refBare), s0),
		];
		assertStmtsEq(directExpected, directBody.decode(), "direct-emit");
		directBody.release();

		assertScannerParity(stmts, body, "synthetic");
		assertCanonicalizerParity(stmts, body, "synthetic", builder);

		// Verify release() drops storage and throws on subsequent read.
		body.release();
		assert(body.exprCount == 0 && body.stmtCount() == 0 && body.rootCount == 0, "release() did not reset AstBody");
		var threw = false;
		try {
			var _ = body.decode();
		} catch (_:InternalError) {
			threw = true;
		}
		assert(threw, "reading a released AstBody must throw InternalError");
	}

	static function assertMapEq(a:Map<String, Bool>, b:Map<String, Bool>, label:String):Void {
		for (k in a.keys())
			assert(b.exists(k), '$label: columnar missing key "$k"');
		for (k in b.keys())
			assert(a.exists(k), '$label: columnar extra key "$k"');
	}

	/**
	 * The body scanners read the columns (`encoded`) as the statement walkers, which field initializers and syntax the typer
	 * builds still use, read the statements (`statements`) the columns encode.
	 */
	static function assertScannerParity(statements:Array<AstStatement>, encoded:AstBody, label:String):Void {
		assert(encoded.isEmpty() == (statements.length == 0), '$label: isEmpty mismatch');
		assert(encoded.rootStatementCount() == statements.length, '$label: rootStatementCount mismatch');

		// DependencyScanner parity (including BodyReferences).
		var treeDeps = new ScannedDependencies(true);
		var colDeps = new ScannedDependencies(true);
		for (statement in statements)
			DependencyScanner.scanStatement(statement, treeDeps);
		DependencyScanner.scanBody(encoded, colDeps);
		assertMapEq(treeDeps.required, colDeps.required, '$label: deps.required');
		assertMapEq(treeDeps.optional, colDeps.optional, '$label: deps.optional');
		assertMapEq(treeDeps.companionOwners, colDeps.companionOwners, '$label: deps.companionOwners');
		var treeRef = treeDeps.references;
		var colRef = colDeps.references;
		if (treeRef != null && colRef != null) {
			assertMapEq(treeRef.names, colRef.names, '$label: refs.names');
			assertMapEq(treeRef.types, colRef.types, '$label: refs.types');
			assertMapEq(treeRef.methods, colRef.methods, '$label: refs.methods');
		}

		// LambdaCollector parity.
		var treeLambdas:Map<String, Map<String, Bool>> = [];
		var colLambdas:Map<String, Map<String, Bool>> = [];
		LambdaCollector.collect(statements, label, "TestMod", treeLambdas);
		LambdaCollector.collectBody(encoded, label, "TestMod", colLambdas);
		var treeMod = treeLambdas.get("TestMod");
		var colMod = colLambdas.get("TestMod");
		if (treeMod == null)
			assert(colMod == null, '$label: columnar found extra lambdas');
		else {
			assert(colMod != null, '$label: columnar missed lambdas');
			if (colMod != null)
				assertMapEq(treeMod, colMod, '$label: lambdas');
		}

		// AstScan parity.
		assert(AstScan.returns(statements) == AstScan.returnsBody(encoded), '$label: AstScan.returnsBody mismatch');
		assert(AstScan.returnsValue(statements) == AstScan.returnsValueBody(encoded),
			'$label: AstScan.returnsValueBody mismatch');
	}

	static function assertCanonicalizerParity(original:Array<AstStatement>, encoded:AstBody, label:String,
			builder:AstBodyBuilder):Void {
		// 1. No-op canonicalization (empty locals, no aliases): verify COW zero-alloc identity when tree is unchanged.
		var emptyLocals = LocalScope.ofNames([]);
		var treeNoop = ModuleCanonicalizer.canonicalBlock(original, "pkg.Mod", emptyLocals, null);
		var colNoop = ModuleCanonicalizer.canonicalizeBody(encoded, "pkg.Mod", emptyLocals, false, null,
			builder);
		assertStmtsEq(treeNoop, colNoop.decode(), '$label: canonicalizeBody(noop) parity');
		if (treeNoop == original)
			assert(colNoop == encoded, '$label: COW identity violated on unchanged body');
		if (colNoop != encoded)
			colNoop.release();

		// 2. Non-trivial aliases + module locals: verify 100% structural parity with tree canonicalization.
		var locals = LocalScope.ofNames([]);
		locals.set("helper", true);
		locals.set("modVar", true);
		locals.set("x", false);
		var aliases = new AliasTable();
		aliases.set("Foo", "pack.Foo");
		aliases.set("Bar", "pack.Bar");
		aliases.set("SourceSpan", "compiler.core.Source.SourceSpan");
		aliases.set("InternalError", "compiler.core.InternalError");
		aliases.set("AstBody", "compiler.syntax.AstBody");
		aliases.set("AstStatement", "compiler.syntax.Ast.AstStatement");
		aliases.set("AstExpression", "compiler.syntax.Ast.AstExpression");
		ModuleCanonicalizer.addExpressionAlias(aliases, "SomeCtor", "pack.MyEnum.SomeCtor");
		var treeCanon = ModuleCanonicalizer.canonicalBlock(original, "pkg.Mod", locals, aliases);
		var colCanon = ModuleCanonicalizer.canonicalizeBody(encoded, "pkg.Mod", locals, false, aliases,
			builder);
		assertStmtsEq(treeCanon, colCanon.decode(), '$label: canonicalizeBody(aliases) parity');
		if (treeCanon == original)
			assert(colCanon == encoded, '$label: COW identity violated on unchanged body with aliases');
		if (colCanon != encoded)
			colCanon.release();
	}

	static function collectBodies(program:AstProgram, out:Array<{name:String, body:AstBody}>):Void {
		for (fn in program.functions)
			out.push({name: fn.name, body: fn.body});
		for (c in program.classes)
			for (m in c.methods)
				out.push({name: '${c.name}.${m.name}', body: m.body});
		for (a in program.abstracts)
			for (m in a.methods)
				out.push({name: '${a.name}.${m.name}', body: m.body});
		for (e in program.enums)
			if (e.methods != null)
				for (m in e.methods)
					out.push({name: '${e.name}.${m.name}', body: m.body});
		for (iface in program.interfaces)
			for (m in iface.methods)
				out.push({name: '${iface.name}.${m.name}', body: m.body});
	}

	/**
	 * A body held packed (`AstBody.pack`) reads as it did, the first time and once packed again, and so do bodies several
	 * threads read at once, each the first to read some of them.
	 */
	static function testPacking(bodies:Array<{name:String, body:AstBody}>, path:String):Int {
		var scratch = new compiler.core.Lz4Scratch(), packed = 0;
		var before = [for (entry in bodies) entry.body.decode()];
		for (index => entry in bodies) {
			var body = entry.body, freed = body.pack(scratch);
			if (freed > 0)
				packed++;
			assertStmtsEq(before[index], body.decode(), '$path:${entry.name}: packed');
			assert(body.pack(scratch) == freed, '$path:${entry.name}: packing again frees what packing did');
			assert(body.pack(scratch) == 0, '$path:${entry.name}: a packed body has nothing more to free');
			assertStmtsEq(before[index], body.decode(), '$path:${entry.name}: packed again');
			body.pack(scratch);
		}
		assert(packed > 0, 'expected a body of $path large enough to pack');
		// Every body is packed here; each thread starts at another and reads them all.
		var threads = 6, sums = [for (_ in 0...threads) 0];
		function sum(body:AstBody):Int {
			var total = 0;
			body.walk(id -> total = total * 31 + (body.stmtKindAt(id):Int) + body.stmtArg0At(id),
				id -> total = total * 31 + (body.exprKindAt(id):Int) + body.exprArg1At(id), true);
			return total;
		}
		compiler.core.Parallel.forEach(threads, threads, thread -> {
			var total = 0;
			for (step in 0...bodies.length)
				total += sum(bodies[(step + thread * 7) % bodies.length].body);
			sums[thread] = total;
		});
		var expected = 0;
		for (entry in bodies)
			expected += sum(entry.body);
		for (thread in 0...threads)
			assert(sums[thread] == expected, '$path: thread $thread read other columns than one thread reads');
		return packed;
	}

	static function main():Void {
		var builder = new AstBodyBuilder();
		testSyntheticAllVariants(builder);
		var packedBodies = 0;

		var totalBodies = 0;
		var totalStmts = 0;
		var totalExprs = 0;
		var totalBytes = 0;

		for (path in COMPILER_FILES) {
			var source = HostFiles.readText(path);
			var file = new SourceFile(path, source);
			var conditional = ConditionalCompilation.process(file, ["haxeon" => "1"]);
			var program = new Parser(new Lexer(file, conditional.text).tokenizeTable()).parseProgram();
			var bodies:Array<{name:String, body:AstBody}> = [];
			collectBodies(program, bodies);
			assert(bodies.length > 0, 'expected functions in $path');

			for (entry in bodies) {
				var original = entry.body.decode();
				var encoded = AstBody.encode(original, builder);
				var decoded = encoded.decode();
				assertStmtsEq(original, decoded, '$path:${entry.name}');

				var walkedStmts = 0;
				var walkedExprs = 0;
				encoded.walk(_ -> walkedStmts++, _ -> walkedExprs++, true);
				assert(walkedStmts == encoded.stmtCount(),
					'$path:${entry.name}: walkedStmts ($walkedStmts) != stmtCount (${encoded.stmtCount()})');
				assert(walkedExprs == encoded.exprCount,
					'$path:${entry.name}: walkedExprs ($walkedExprs) != exprCount (${encoded.exprCount})');
				assertScannerParity(original, encoded, '$path:${entry.name}');
				assertCanonicalizerParity(original, encoded, '$path:${entry.name}', builder);

				totalBodies++;
				totalStmts += encoded.stmtCount();
				totalExprs += encoded.exprCount;
				totalBytes += encoded.encodedBytes();
				encoded.release();
			}
			packedBodies += testPacking(bodies, path);
		}

		builder.release();
		var totalNodes = totalStmts + totalExprs;
		var bytesPerNode = totalNodes > 0 ? Math.round((totalBytes / totalNodes) * 10.0) / 10.0 : 0.0;
		println('PASS: AstBodyRoundTripMain (${COMPILER_FILES.length} files, $totalBodies bodies, '
			+ '$totalStmts stmts, $totalExprs exprs, $totalBytes encoded bytes, $bytesPerNode B/node, $packedBodies packed and read again)');
	}
}
