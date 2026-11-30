// Int and Float methods (std.builtin.IntMethods, FloatMethods, ADR 0007 section 24) and std.math.Constants, with their edges:
// NaN, signed zero, rounding halves and truncating toward zero.
import std.math.Constants;

function throws(action:Void->Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function main():Int {
	if ((-5).abs() != 5 || 3.min(7) != 3 || 3.max(7) != 7 || 15.clamp(0, 10) != 10 || (-4).sign() != -1
		|| 0.sign() != 0)
		return 1;
	if (!throws(() -> 1.clamp(5, 0)))
		return 2;
	if (2.7.toInt() != 2 || (-2.7).toInt() != -2 || Constants.NaN.toInt() != 0 || 1e20.toInt() != 2147483647
		|| (-1e20).toInt() != -2147483648 || 2.7.floor().toInt() != 2)
		return 9;
	if (1e20.floor() != 1e20 || 4503599627370497.0.floor() != 4503599627370497.0 || !Constants.NaN.round().isNaN()
		|| Constants.NEGATIVE_INFINITY.ceil() != Constants.NEGATIVE_INFINITY || (-0.5).floor() != -1.0)
		return 10;
	if ((-2.5).abs() != 2.5 || 2.7.floor() != 2 || (-2.7).floor() != -3 || 2.1.ceil() != 3 || 2.5.round() != 3
		|| (-2.5).round() != -2 || (-2.7).truncate() != -2 || 2.7.truncate() != 2)
		return 3;
	if (9.0.sqrt() != 3 || 2.0.pow(10) != 1024 || 0.0.exp() != 1 || 1.0.log() != 0 || 0.0.sin() != 0 || 0.0.cos() != 1)
		return 4;
	if ((1.0).atan2(0.0) != Constants.PI / 2 || Constants.E.log() != 1)
		return 5;
	if (!Constants.NaN.isNaN() || 1.0.isNaN() || Constants.POSITIVE_INFINITY.isFinite() || !1.0.isFinite())
		return 6;
	if (!1.0.min(Constants.NaN).isNaN() || 1 / (-0.0).min(0.0) > 0 || 1 / (-0.0).max(0.0) < 0)
		return 7;
	if (7.5.clamp(0.0, 5.0) != 5.0 || !Constants.NaN.clamp(0.0, 1.0).isNaN())
		return 8;
	return 42;
}
