// An array literal or a conditional whose structures differ takes the fields they share, in either order, and each element or
// branch is the object it was written as (docs/design/STRUCTURE_VALUES.md, slice 4).
import runtime.DynamicAccess;

class Main {
	static function main() {
		var narrowFirst = [{a: 1}, {a: 2, b: 3}];
		var wideFirst = [{a: 4, b: 5}, {a: 6}];
		println(narrowFirst[0].a + narrowFirst[1].a + wideFirst[0].a + wideFirst[1].a);
		println(DynamicAccess.hasField(narrowFirst[1], "b") + " " + DynamicAccess.hasField(wideFirst[1], "b"));
		var flag = narrowFirst.length > 5;
		var first = flag ? {a: 1} : {a: 2, b: 3};
		var second = flag ? {a: 4, b: 5} : {a: 6};
		println(first.a + " " + second.a);
		var nested = [{p: {a: 1}}, {p: {a: 2, b: 3}}];
		println(nested[1].p.a);
	}
}
