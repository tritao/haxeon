import compiler.core.Parallel;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.semantic.SemanticSignature;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Monomorphs;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.MonomorphCell;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.typing.DeclarationTypeTable;
import compiler.types.typing.GenericElaboration;
import std.regex.Regex;

class CompilerTypeInternMain {
	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw 'Assertion failed: $message';
	}

	static function testGroundSingletons():Void {
		assert(TypeRelations.equals(CompilerTypes.nullable(TInt), CompilerTypes.NULLABLE_INT), "nullable(TInt)");
		assert(TypeRelations.equals(CompilerTypes.nullable(TInt64), CompilerTypes.NULLABLE_INT64), "nullable(TInt64)");
		assert(TypeRelations.equals(CompilerTypes.nullable(TBool), CompilerTypes.NULLABLE_BOOL), "nullable(TBool)");
		assert(TypeRelations.equals(CompilerTypes.nullable(TFloat), CompilerTypes.NULLABLE_FLOAT), "nullable(TFloat)");
		assert(TypeRelations.equals(CompilerTypes.nullable(TString), CompilerTypes.NULLABLE_STRING),
			"nullable(TString)");
		assert(TypeRelations.equals(CompilerTypes.nullable(TDynamic), CompilerTypes.NULLABLE_DYNAMIC),
			"nullable(TDynamic)");
		// Idempotent Null<Null<T>> == Null<T>.
		assert(TypeRelations.equals(CompilerTypes.nullable(CompilerTypes.nullable(TInt)), CompilerTypes.NULLABLE_INT),
			"nullable idempotent");

		assert(TypeRelations.equals(CompilerTypes.array(TInt), CompilerTypes.ARRAY_INT), "array(TInt)");
		assert(TypeRelations.equals(CompilerTypes.array(TString), CompilerTypes.ARRAY_STRING), "array(TString)");
		assert(TypeRelations.equals(CompilerTypes.array(TDynamic), CompilerTypes.ARRAY_DYNAMIC), "array(TDynamic)");

		assert(TypeRelations.equals(CompilerTypes.iterator(TInt), CompilerTypes.ITERATOR_INT), "iterator(TInt)");
		assert(TypeRelations.equals(CompilerTypes.iterator(TString), CompilerTypes.ITERATOR_STRING),
			"iterator(TString)");

		assert(TypeRelations.equals(CompilerTypes.map(TString, TInt), CompilerTypes.MAP_STRING_INT),
			"map(String, Int)");
		assert(TypeRelations.equals(CompilerTypes.map(TInt, TString), CompilerTypes.MAP_INT_STRING),
			"map(Int, String)");

		assert(TypeRelations.equals(CompilerTypes.nativeScalar("u32"), CompilerTypes.NATIVE_SCALAR_U32),
			"nativeScalar(u32)");
		assert(TypeRelations.equals(CompilerTypes.nativeScalar("f32"), CompilerTypes.NATIVE_SCALAR_F32),
			"nativeScalar(f32)");

		// Bare instances share EMPTY_TYPES.
		var decl = DeclarationId.of("test.intern.Point");
		var bare1 = CompilerTypes.bareInstance(NominalKind.Class, decl);
		var bare2 = CompilerTypes.instance(NominalKind.Class, decl, []);
		assert(TypeRelations.equals(bare1, bare2), "bareInstance equals instance([])");
		switch [bare1, bare2] {
			case [TInstance(_, _, a1), TInstance(_, _, a2)]:
				assert(a1 == CompilerTypes.EMPTY_TYPES && a2 == CompilerTypes.EMPTY_TYPES,
					"bare instances share EMPTY_TYPES");
			default:
				assert(false, "expected TInstance");
		}

		// Canonicalizing freshly constructed duplicates returns equal canonical types sharing EMPTY_TYPES.
		var dupBare = TInstance(NominalKind.Class, decl, []);
		var canonBare = CompilerTypes.canonical(dupBare);
		switch canonBare {
			case TInstance(_, _, args):
				assert(args == CompilerTypes.EMPTY_TYPES, "canonical(dupBare) shares EMPTY_TYPES");
			default:
				assert(false, "expected TInstance");
		}
		var dupNullableBare = TNullable(TInstance(NominalKind.Class, decl, []));
		assert(TypeRelations.equals(CompilerTypes.canonical(dupNullableBare),
			CompilerTypes.nullable(bare1)), "canonical nullable bare");
		var dupArrayBare = TArray(TInstance(NominalKind.Class, decl, []));
		assert(TypeRelations.equals(CompilerTypes.canonical(dupArrayBare), CompilerTypes.array(bare1)),
			"canonical array bare");

		// Canonical void->void function shares EMPTY_TYPES and EMPTY_FLAGS.
		var fn1 = CompilerTypes.fn([], TVoid, []);
		switch fn1 {
			case TFunction(args, TVoid, flags):
				assert(args == CompilerTypes.EMPTY_TYPES && flags == CompilerTypes.EMPTY_FLAGS,
					"void->void shares empty arrays");
			default:
				assert(false, "expected TFunction");
		}
	}

	static function testEqualityParity():Void {
		var aDecl = DeclarationId.of("test.intern.Alpha");
		var bDecl = DeclarationId.of("test.intern.Beta");
		assert(TypeRelations.equals(TInt, TInt), "TInt == TInt");
		assert(!TypeRelations.equals(TInt, TFloat), "TInt != TFloat");
		assert(!TypeRelations.equals(TString, TDynamic), "TString != TDynamic");
		assert(TypeRelations.equals(CompilerTypes.bareInstance(NominalKind.Class, aDecl),
			TInstance(NominalKind.Class, aDecl, [])), "canonical bare == fresh bare");
		assert(!TypeRelations.equals(CompilerTypes.bareInstance(NominalKind.Class, aDecl),
			CompilerTypes.bareInstance(NominalKind.Interface, aDecl)), "different nominal kind");
		assert(!TypeRelations.equals(CompilerTypes.bareInstance(NominalKind.Class, aDecl),
			CompilerTypes.bareInstance(NominalKind.Class, bDecl)), "different declaration");

		var tp1 = CompilerTypes.typeParameter(aDecl, "T");
		var tp2 = CompilerTypes.typeParameter(aDecl, "T");
		var tp3 = CompilerTypes.typeParameter(aDecl, "U");
		assert(TypeRelations.equals(tp1, tp2), "same type parameter");
		assert(!TypeRelations.equals(tp1, tp3), "different type parameter");

		// Monomorph equality: unbound equals itself, bound follows to target.
		var span = new SourceSpan(new SourceFile("test.hx", ""), 0, 0);
		var cell1 = new MonomorphCell("m1", span);
		var cell2 = new MonomorphCell("m2", span);
		var m1 = TMonomorph(cell1);
		var m2 = TMonomorph(cell2);
		assert(TypeRelations.equals(m1, m1), "unbound monomorph equals itself");
		assert(!TypeRelations.equals(m1, m2), "distinct unbound monomorphs differ");
		cell1.bound = CompilerTypes.NULLABLE_STRING;
		assert(TypeRelations.equals(m1, TNullable(TString)), "bound monomorph equals target");
		assert(TypeRelations.equals(Monomorphs.resolve(CompilerTypes.array(m1)),
			CompilerTypes.array(CompilerTypes.NULLABLE_STRING)), "Monomorphs.resolve canonicalizes");

		// Recursive anonymous structure equality.
		var fields1:Array<AnonymousField> = [];
		var tree1 = TAnonymous("Tree", fields1);
		fields1.push({name: "children", type: CompilerTypes.array(tree1), optional: false, isFinal: false});
		var fields2:Array<AnonymousField> = [];
		var tree2 = TAnonymous("Tree", fields2);
		fields2.push({name: "children", type: CompilerTypes.array(tree2), optional: false, isFinal: false});
		assert(TypeRelations.equals(tree1, tree2), "recursive anonymous equality");
	}

	static function testSubstitutionCow():Void {
		var owner = DeclarationId.of("test.intern.Box");
		var tpT = CompilerTypes.typeParameter(owner, "T");
		var tpU = CompilerTypes.typeParameter(owner, "U");
		var subs:Map<String, CompilerType> = ["T" => TInt];

		// Unchanged generic instance preserves exact arguments array identity (zero-allocation COW).
		var unchangedArgs:Array<CompilerType> = [TString, tpU];
		var unchangedInst = TInstance(NominalKind.Class, owner, unchangedArgs);
		var after1 = DeclarationTypeTable.substitute(unchangedInst, subs);
		switch after1 {
			case TInstance(_, _, args):
				assert(args == unchangedArgs, "DeclarationTypeTable.substitute COW preserves args array");
			default:
				assert(false, "expected TInstance");
		}

		// Changed generic instance substitutes T -> Int.
		var changedInst = TInstance(NominalKind.Class, owner, [tpT, tpU]);
		var after2 = DeclarationTypeTable.substitute(changedInst, subs);
		assert(TypeRelations.equals(after2, TInstance(NominalKind.Class, owner, [TInt, tpU])),
			"DeclarationTypeTable.substitute replaces T");

		// A body-inferred record must have the same identity as a literal at the concrete type.
		var fields:Array<AnonymousField> = [{name: "value", type: tpT, optional: false, isFinal: true}];
		var record = TAnonymous(SemanticSignature.anonymousTypeName(fields), fields);
		var expected =
			SemanticSignature.anonymousTypeName([{name: "value", type: TInt, optional: false, isFinal: true}]);
		// The name is short and holds only what every backend writes as it is; diagnostics show the fields.
		assert(Regex.compile("^\\$anon:[0-9A-Za-z]{16}$").unwrap().isMatch(expected),
			"a structure's name is a compact digest");
		assert(SemanticSignature.display(record) == "{value:T}", "a structure is shown by its fields");
		switch DeclarationTypeTable.substitute(record, subs) {
			case TAnonymous(name, concrete):
				assert(name == expected && concrete[0].type.match(TInt),
					"inferred record uses substituted field types for its name");
				assert(concrete[0].isFinal && TypeRelations.equals(fields[0].type, tpT),
					"substitution preserves field flags and the original declaration");
			default: assert(false, "expected an anonymous record");
		}

		// GenericElaboration COW preserves unchanged args array and collapses Null<Null<Int>>.
		var after3 = GenericElaboration.substitute(unchangedInst, [owner.name], subs);
		switch after3 {
			case TInstance(_, _, args):
				assert(args == unchangedArgs, "GenericElaboration.substitute COW preserves args array");
			default:
				assert(false, "expected TInstance");
		}
		var nullableSubs:Map<String, CompilerType> = ["T" => CompilerTypes.NULLABLE_INT];
		var collapsed = GenericElaboration.substitute(CompilerTypes.nullable(tpT), [owner.name], nullableSubs);
		assert(TypeRelations.equals(collapsed, CompilerTypes.NULLABLE_INT),
			"GenericElaboration.substitute collapses Null<Null<Int>>");
	}

	static function testParallelInterning():Void {
		var taskCount = 48;
		var sharedCount = 64;
		var sharedDecls = [for (i in 0...sharedCount) DeclarationId.of('test.intern.Parallel_$i')];
		var bareResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];
		var nullResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];
		var arrResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];
		var tpResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];
		var classValResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];
		var enumValResults:Array<Array<CompilerType>> = [for (_ in 0...taskCount) []];

		Parallel.forEach(taskCount, 8, function(taskIndex:Int):Void {
			var localsBare:Array<CompilerType> = [];
			var localsNull:Array<CompilerType> = [];
			var localsArr:Array<CompilerType> = [];
			var localsTp:Array<CompilerType> = [];
			var localsClassVal:Array<CompilerType> = [];
			var localsEnumVal:Array<CompilerType> = [];
			for (i in 0...sharedCount) {
				var decl = sharedDecls[(i + taskIndex * 5) % sharedCount];
				var kind = (i & 1) == 0 ? NominalKind.Class : NominalKind.Enum;
				var bare = CompilerTypes.bareInstance(kind, decl);
				localsBare.push(bare);
				localsNull.push(CompilerTypes.nullable(bare));
				localsArr.push(CompilerTypes.array(bare));
				localsTp.push(CompilerTypes.typeParameter(decl, (i & 1) == 0 ? "T" : "V"));
				localsClassVal.push(CompilerTypes.classValue(decl));
				localsEnumVal.push(CompilerTypes.enumValue(decl));
			}
			bareResults[taskIndex] = localsBare;
			nullResults[taskIndex] = localsNull;
			arrResults[taskIndex] = localsArr;
			tpResults[taskIndex] = localsTp;
			classValResults[taskIndex] = localsClassVal;
			enumValResults[taskIndex] = localsEnumVal;
		});

		for (taskIndex in 0...taskCount) {
			for (i in 0...sharedCount) {
				var decl = sharedDecls[(i + taskIndex * 5) % sharedCount];
				var kind = (i & 1) == 0 ? NominalKind.Class : NominalKind.Enum;
				var expectedBare = CompilerTypes.bareInstance(kind, decl);
				assert(TypeRelations.equals(bareResults[taskIndex][i], expectedBare), "parallel bare mismatch");
				assert(TypeRelations.equals(nullResults[taskIndex][i], CompilerTypes.nullable(expectedBare)),
					"parallel nullable mismatch");
				assert(TypeRelations.equals(arrResults[taskIndex][i], CompilerTypes.array(expectedBare)),
					"parallel array mismatch");
				assert(TypeRelations.equals(tpResults[taskIndex][i],
					CompilerTypes.typeParameter(decl, (i & 1) == 0 ? "T" : "V")), "parallel typeParameter mismatch");
				assert(TypeRelations.equals(classValResults[taskIndex][i], CompilerTypes.classValue(decl)),
					"parallel classValue mismatch");
				assert(TypeRelations.equals(enumValResults[taskIndex][i], CompilerTypes.enumValue(decl)),
					"parallel enumValue mismatch");
			}
		}
		assert(TypeRelations.equals(CompilerTypes.nullable(CompilerTypes.ARRAY_STRING),
			CompilerTypes.NULLABLE_ARRAY_STRING), "nullable(Array<String>) singleton");
		assert(TypeRelations.equals(CompilerTypes.array(CompilerTypes.NULLABLE_STRING),
			CompilerTypes.ARRAY_NULLABLE_STRING), "array(Null<String>) singleton");
		Parallel.releaseWorkers();
	}

	public static function main():Void {
		testGroundSingletons();
		testEqualityParity();
		testSubstitutionCow();
		testParallelInterning();
		println("CompilerTypeInternMain: OK");
	}
}
