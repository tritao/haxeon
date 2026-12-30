package compiler.types;

import compiler.core.QualifiedName;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.DimensionFactor;
import std.collections.ReadonlyArray;

/**
 * Pure compile-time algebra over canonical sorted sparse `(dimension, exponent)` vectors.
 *
 * Invariants on every vector returned by this module:
 * - Sorted strictly ascending by `dimension.name` (no duplicate dimensions).
 * - Every `exponent` is strictly non-zero (`exponent != 0`).
 * - The empty vector `[]` represents dimensionless `Float`.
 */
class DimensionAlgebra {
	public static final EMPTY:ReadonlyArray<DimensionFactor> = [];

	/** Canonicalize an arbitrary factor list: sort by dimension name, merge duplicates, drop zeros. */
	public static function canonical(factors:ReadonlyArray<DimensionFactor>):ReadonlyArray<DimensionFactor> {
		if (factors.length == 0)
			return EMPTY;
		var sorted = factors.copy();
		sorted.sort((left, right) -> std.Comparison.compare(left.dimension.name, right.dimension.name));
		var result:Array<DimensionFactor> = [];
		var i = 0;
		while (i < sorted.length) {
			var dim = sorted[i].dimension;
			var exp = sorted[i].exponent;
			i++;
			while (i < sorted.length && sorted[i].dimension == dim) {
				exp += sorted[i].exponent;
				i++;
			}
			if (exp != 0)
				result.push({dimension: dim, exponent: exp});
		}
		return result.length == 0 ? EMPTY : result;
	}

	/** Componentwise equality of two canonical sparse dimension vectors. */
	public static function equals(left:ReadonlyArray<DimensionFactor>, right:ReadonlyArray<DimensionFactor>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i].dimension != right[i].dimension || left[i].exponent != right[i].exponent)
				return false;
		return true;
	}

	/** Componentwise addition of exponents (`left * right`), dropping zero sums. */
	public static function multiply(left:ReadonlyArray<DimensionFactor>,
			right:ReadonlyArray<DimensionFactor>):ReadonlyArray<DimensionFactor>
		return combine(left, right, 1);

	/** Componentwise subtraction of exponents (`left / right`), dropping zero differences. */
	public static function divide(left:ReadonlyArray<DimensionFactor>,
			right:ReadonlyArray<DimensionFactor>):ReadonlyArray<DimensionFactor>
		return combine(left, right, -1);

	/** Raise every exponent in `base` by integer `exponent`. */
	public static function power(base:ReadonlyArray<DimensionFactor>, exponent:Int):ReadonlyArray<DimensionFactor> {
		if (exponent == 0 || base.length == 0)
			return EMPTY;
		if (exponent == 1)
			return base;
		return [for (f in base) {dimension: f.dimension, exponent: f.exponent * exponent}];
	}

	/** Halve every exponent if all exponents are even; returns null if any exponent is odd. */
	public static function sqrt(dims:ReadonlyArray<DimensionFactor>):Null<ReadonlyArray<DimensionFactor>> {
		for (f in dims)
			if ((f.exponent & 1) != 0)
				return null;
		if (dims.length == 0)
			return EMPTY;
		return [for (f in dims) {dimension: f.dimension, exponent: Math.trunc(f.exponent / 2)}];
	}

	/** First factor with an odd exponent (for clear `sqrt` diagnostics), or null if all are even. */
	public static function firstOdd(dims:ReadonlyArray<DimensionFactor>):Null<DimensionFactor> {
		for (f in dims)
			if ((f.exponent & 1) != 0)
				return f;
		return null;
	}

	/** Deterministic canonical signature key for `SemanticSignature`, hashing, and codecs. */
	public static function key(dims:ReadonlyArray<DimensionFactor>):String {
		if (dims.length == 0)
			return "";
		var parts = [for (f in dims) f.dimension.name + ":" + f.exponent];
		return parts.join(",");
	}

	/**
	 * Human-readable dimension notation for diagnostics and hover (e.g. `Length^4`, `Pixel / Length`,
	 * `Length^2 * Mass / Time^2`, `Time^-1`).
	 */
	public static function display(dims:ReadonlyArray<DimensionFactor>, ?labelOf:(DeclarationId) -> String):String {
		if (dims.length == 0)
			return "Float";
		inline function formatFactor(f:DimensionFactor, exp:Int):String {
			var label = labelOf != null ? labelOf(f.dimension) : QualifiedName.last(f.dimension.name);
			return exp == 1 ? label : '$label^$exp';
		}
		var positives:Array<DimensionFactor> = [],
			negatives:Array<DimensionFactor> = [];
		for (f in dims)
			if (f.exponent > 0)
				positives.push(f);
			else
				negatives.push(f);
		if (positives.length == 0)
			return [for (f in negatives) formatFactor(f, f.exponent)].join(" * ");
		var numerator = [for (f in positives) formatFactor(f, f.exponent)].join(" * ");
		if (negatives.length == 0)
			return numerator;
		var denominator = [for (f in negatives) formatFactor(f, -f.exponent)].join(" * ");
		return negatives.length == 1 ? '$numerator / $denominator' : '$numerator / ($denominator)';
	}

	static function combine(left:ReadonlyArray<DimensionFactor>, right:ReadonlyArray<DimensionFactor>,
			sign:Int):ReadonlyArray<DimensionFactor> {
		if (left.length == 0 && sign == 1)
			return right;
		if (right.length == 0)
			return left;
		var result:Array<DimensionFactor> = [],
			i = 0,
			j = 0;
		while (i < left.length && j < right.length) {
			var a = left[i], b = right[j];
			if (a.dimension == b.dimension) {
				var sum = a.exponent + sign * b.exponent;
				if (sum != 0)
					result.push({dimension: a.dimension, exponent: sum});
				i++;
				j++;
			} else if (a.dimension.name < b.dimension.name) {
				result.push(a);
				i++;
			} else {
				result.push({dimension: b.dimension, exponent: sign * b.exponent});
				j++;
			}
		}
		while (i < left.length)
			result.push(left[i++]);
		while (j < right.length) {
			var b = right[j++];
			result.push({dimension: b.dimension, exponent: sign * b.exponent});
		}
		return result.length == 0 ? EMPTY : result;
	}
}
