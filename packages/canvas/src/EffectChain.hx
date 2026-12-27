package haxeon.canvas;

import haxeon.canvas.VisualEffect.ColorMatrixEffect;
import haxeon.canvas.VisualEffect.VisualEffect;

/** Ordered, value-semantic collection of post-layout visual effects. */
class EffectChain {
	/** The effects, applied in order. */
	public final effects:Array<VisualEffect>;

	function new(effects:Array<VisualEffect> = null) {
		this.effects = [];
		if (effects != null) {
			for (effect in effects) {
				if (effect == null)
					throw Exception("VisualEffect chains cannot contain null effects");
				this.effects.push(effect.copy());
			}
		}
	}

	/** A chain of no effects. */
	public static function empty():EffectChain
		return EffectChain();

	/** Registered on demand by `EffectChain.of` so apps without effects tree-shake interpolation. */
	@:allow(haxeon.ui.style.StyleProperty)
	static var interpolator:Null<(EffectChain, EffectChain, Float) -> EffectChain> = null;

	/** A chain of `effects`. Throws when one is null. */
	public static function of(effects:Array<VisualEffect>):EffectChain {
		if (effects != null && effects.length > 0 && interpolator == null)
			interpolator = interpolate;
		return EffectChain(effects);
	}

	/** A chain of the same effects. */
	public function copy():EffectChain
		return EffectChain(effects);

	/** Whether `other` has equal effects in the same order. */
	public function isEqual(other:EffectChain):Bool {
		if (other == null || effects.length != other.effects.length)
			return false;
		for (index in 0...effects.length) {
			if (!effects[index].isEqual(other.effects[index]))
				return false;
		}
		return true;
	}

	/**
	 * Interpolates chains with the same effect shape. Chains that change shape
	 * switch at the midpoint, since a value-only chain cannot cross-fade a
	 * variable number of compositor passes.
	 */
	public static function interpolate(left:EffectChain, right:EffectChain,
			amount:Float):EffectChain {
		if (left == null)
			return right == null ? empty() : right.copy();
		if (right == null)
			return left.copy();
		if (left.effects.length != right.effects.length)
			return amount < 0.5 ? left.copy() : right.copy();
		var result:Array<VisualEffect> = [];
		for (index in 0...left.effects.length) {
			var from = left.effects[index];
			var to = right.effects[index];
			if (from.kind != to.kind)
				return amount < 0.5 ? left.copy() : right.copy();
			result.push(from.interpolate(to, amount));
		}
		return EffectChain(result);
	}

	/** Returns the total extent needed when the chain is applied in order. */
	public function inkOverflow():InkOverflow {
		var result = InkOverflow.zero();
		for (effect in effects)
			result = result.added(effect.inkOverflow());
		return result;
	}

	var cachedNormalized:Null<EffectChain> = null;

	/**
	 * Produces the native semantic program for this chain. Adjacent color
	 * adjustments are folded into one matrix while every geometry-changing or
	 * renderer-owned operation remains in its original position.
	 */
	public function normalized():EffectChain {
		var cached = cachedNormalized;
		if (cached != null) return cached;
		var result:Array<VisualEffect> = [];
		var matrix:Null<Array<Float>> = null;
		for (effect in effects) {
			var next = effect.colorMatrixOrNull();
			if (next != null) {
				matrix = matrix == null ? next : multiply(next, matrix);
				continue;
			}
			if (matrix != null) {
				result.push(ColorMatrixEffect(matrix));
				matrix = null;
			}
			result.push(effect);
		}
		if (matrix != null)
			result.push(ColorMatrixEffect(matrix));
		var chain = EffectChain(result);
		chain.cachedNormalized = chain;
		cachedNormalized = chain;
		return chain;
	}

	/**
	 * Collapses a matrix-only chain into one row-major 4x5 matrix. Use
	 * normalized() when the chain also contains ordered non-matrix operations.
	 */
	public function colorMatrix():Array<Float> {
		var result = identityMatrix();
		for (effect in effects) {
			var next = effect.colorMatrixOrNull();
			if (next == null)
				throw Exception("This effect is not supported by the color-matrix pass");
			result = multiply(next, result);
		}
		return result;
	}

	static function identityMatrix():Array<Float> {
		var result:Array<Float> = [];
		for (row in 0...4) {
			for (column in 0...5)
				result.push(row == column ? 1.0 : 0.0);
		}
		return result;
	}

	internal static function brightnessMatrix(factor:Float):Array<Float>
		return [
			factor,
			0.0,
			0.0,
			0.0,
			0.0,
			0.0,
			factor,
			0.0,
			0.0,
			0.0,
			0.0,
			0.0,
			factor,
			0.0,
			0.0,
			0.0,
			0.0,
			0.0,
			1.0,
			0.0
		];

	internal static function contrastMatrix(factor:Float):Array<Float> {
		var bias = 0.5 * (1.0 - factor);
		return [
			factor,
			0.0,
			0.0,
			0.0,
			bias,
			0.0,
			factor,
			0.0,
			0.0,
			bias,
			0.0,
			0.0,
			factor,
			0.0,
			bias,
			0.0,
			0.0,
			0.0,
			1.0,
			0.0
		];
	}

	internal static function saturateMatrix(factor:Float):Array<Float> {
		var red = 0.2126;
		var green = 0.7152;
		var blue = 0.0722;
		var inverse = 1.0 - factor;
		return [
			red * inverse + factor,
			green * inverse,
			blue * inverse,
			0.0,
			0.0,
			red * inverse,
			green * inverse + factor,
			blue * inverse,
			0.0,
			0.0,
			red * inverse,
			green * inverse,
			blue * inverse + factor,
			0.0,
			0.0,
			0.0,
			0.0,
			0.0,
			1.0,
			0.0
		];
	}

	internal static function hueRotateMatrix(degrees:Float):Array<Float> {
		var radians = degrees * Float.PI / 180.0;
		var cosine = radians.cos();
		var sine = radians.sin();
		return [
			0.213 + cosine * 0.787 - sine * 0.213,
			0.715 - cosine * 0.715 - sine * 0.715,
			0.072 - cosine * 0.072 + sine * 0.928,
			0.0,
			0.0,
			0.213 - cosine * 0.213 + sine * 0.143,
			0.715 + cosine * 0.285 + sine * 0.140,
			0.072 - cosine * 0.072 - sine * 0.283,
			0.0,
			0.0,
			0.213 - cosine * 0.213 - sine * 0.787,
			0.715 - cosine * 0.715 + sine * 0.715,
			0.072 + cosine * 0.928 + sine * 0.072,
			0.0,
			0.0,
			0.0,
			0.0,
			0.0,
			1.0,
			0.0
		];
	}

	/** Returns left * right for row-major 4x5 color matrices. */
	static function multiply(left:Array<Float>, right:Array<Float>):Array<Float> {
		var result:Array<Float> = [];
		for (row in 0...4) {
			for (column in 0...5) {
				var value = column == 4 ? left[row * 5 + 4] : 0.0;
				for (inner in 0...4)
					value += left[row * 5 + inner] * right[inner * 5 + column];
				result.push(value);
			}
		}
		return result;
	}

	/** Stable cache/inspection key for a resolved chain. */
	public function key():String {
		var values:Array<String> = [];
		for (effect in effects)
			values.push(effect.describe());
		return values.join("|");
	}

	/** A description for inspection. */
	public function toString():String
		return "[" + key() + "]";
}
