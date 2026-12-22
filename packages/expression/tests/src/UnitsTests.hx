import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;
import std.expression.Units;
import std.expression.Value;
import std.test.Expect;

function expectNumber(value:Value, expected:Float, dimension:String, tolerance:Float = 1e-9):Void {
	switch value {
		case Number(amount, dim):
			Expect.equal(dim, dimension);
			Expect.that(Math.abs(amount - expected) <= tolerance);
		default:
			Expect.that(false);
	}
}

@:test function siConversions():Void {
	final bindings:Map<String, Expression> = [
		"len_m" => Decimal("2", "m"),
		"len_cm" => Decimal("50", "cm"),
		"len_mm" => Decimal("250", "mm"),
		"len_um" => Decimal("1000", "um"),
		"len_in" => Decimal("10", "in"),
		"len_ft" => Decimal("1", "ft"),
		"len_sum" => Binary("+", Path(["len_m"]), Path(["len_mm"])),
		"area_cm2" => Decimal("100", "cm2"),
		"vol_cm3" => Decimal("1000", "cm3"),
		"ang_deg" => Decimal("180", "deg"),
		"ang_mrad" => Decimal("500", "mrad"),
		"dt" => Decimal("20", "ms"),
		"freq" => Call("frequency", [Path(["dt"])]),
		"per" => Call("period", [Decimal("50", "Hz")]),
		"khz" => Decimal("2", "kHz"),
		"mass" => Decimal("500", "g"),
		"force" => Decimal("2.5", "kN"),
		"torque" => Decimal("12", "Nm"),
		"pressure" => Decimal("2", "bar"),
		"mpa" => Decimal("1.5", "MPa"),
		"kp" => Decimal("40", "Nm_rad"),
		"kd" => Decimal("1.5", "Nms_rad"),
		"vel" => Decimal("500", "mm_s"),
		"w" => Decimal("180", "deg_s"),
		"acc" => Decimal("1000", "mm_s2"),
		"alpha" => Decimal("90", "deg_s2")
	];
	final ev = new Evaluator(Units.si(), bindings);
	expectNumber(ev.resolve("len_m").unwrap(), 2.0, Units.LENGTH);
	expectNumber(ev.resolve("len_cm").unwrap(), 0.5, Units.LENGTH);
	expectNumber(ev.resolve("len_mm").unwrap(), 0.25, Units.LENGTH);
	expectNumber(ev.resolve("len_um").unwrap(), 0.001, Units.LENGTH);
	expectNumber(ev.resolve("len_in").unwrap(), 0.254, Units.LENGTH);
	expectNumber(ev.resolve("len_ft").unwrap(), 0.3048, Units.LENGTH);
	expectNumber(ev.resolve("len_sum").unwrap(), 2.25, Units.LENGTH);
	expectNumber(ev.resolve("area_cm2").unwrap(), 0.01, Units.AREA);
	expectNumber(ev.resolve("vol_cm3").unwrap(), 0.001, Units.VOLUME);
	expectNumber(ev.resolve("ang_deg").unwrap(), Math.PI, Units.ANGLE);
	expectNumber(ev.resolve("ang_mrad").unwrap(), 0.5, Units.ANGLE);
	expectNumber(ev.resolve("freq").unwrap(), 50.0, Units.FREQUENCY);
	expectNumber(ev.resolve("per").unwrap(), 0.02, Units.TIME);
	expectNumber(ev.resolve("khz").unwrap(), 2000.0, Units.FREQUENCY);
	expectNumber(ev.resolve("mass").unwrap(), 0.5, Units.MASS);
	expectNumber(ev.resolve("force").unwrap(), 2500.0, Units.FORCE);
	expectNumber(ev.resolve("torque").unwrap(), 12.0, Units.TORQUE);
	expectNumber(ev.resolve("pressure").unwrap(), 2e5, Units.PRESSURE);
	expectNumber(ev.resolve("mpa").unwrap(), 1.5e6, Units.PRESSURE);
	expectNumber(ev.resolve("kp").unwrap(), 40.0, Units.STIFFNESS);
	expectNumber(ev.resolve("kd").unwrap(), 1.5, Units.DAMPING);
	expectNumber(ev.resolve("vel").unwrap(), 0.5, Units.LINEAR_VELOCITY);
	expectNumber(ev.resolve("w").unwrap(), Math.PI, Units.ANGULAR_VELOCITY);
	expectNumber(ev.resolve("acc").unwrap(), 1.0, Units.LINEAR_ACCELERATION);
	expectNumber(ev.resolve("alpha").unwrap(), Math.PI / 2.0, Units.ANGULAR_ACCELERATION);
}

@:test function metricMmConversions():Void {
	final bindings:Map<String, Expression> = [
		"m" => Decimal("1.5", "m"),
		"cm" => Decimal("2", "cm"),
		"mm" => Decimal("10", "mm"),
		"um" => Decimal("500", "um"),
		"inch" => Decimal("1", "in"),
		"ft" => Decimal("1", "ft"),
		"area" => Decimal("2", "cm2"),
		"vol" => Decimal("3", "cm3"),
		"total" => Binary("+", Path(["m"]), Path(["mm"]))
	];
	final ev = new Evaluator(Units.metricMm(), bindings);
	expectNumber(ev.resolve("m").unwrap(), 1500.0, Units.LENGTH);
	expectNumber(ev.resolve("cm").unwrap(), 20.0, Units.LENGTH);
	expectNumber(ev.resolve("mm").unwrap(), 10.0, Units.LENGTH);
	expectNumber(ev.resolve("um").unwrap(), 0.5, Units.LENGTH);
	expectNumber(ev.resolve("inch").unwrap(), 25.4, Units.LENGTH);
	expectNumber(ev.resolve("ft").unwrap(), 304.8, Units.LENGTH);
	expectNumber(ev.resolve("area").unwrap(), 200.0, Units.AREA);
	expectNumber(ev.resolve("vol").unwrap(), 3000.0, Units.VOLUME);
	expectNumber(ev.resolve("total").unwrap(), 1510.0, Units.LENGTH);
}

@:test function extensibleContextsAndValidation():Void {
	final custom = Units.registerMetricMm(new Context());
	custom.units.set("mil", {factor: 0.0254, dimension: Units.LENGTH});
	final bindings:Map<String, Expression> = [
		"trace" => Decimal("10", "mil"),
		"bad_period_dim" => Call("period", [Decimal("10", "ms")]),
		"bad_period_zero" => Call("period", [Decimal("0", "Hz")]),
		"bad_period_neg" => Call("period", [Negative(Decimal("5", "Hz"))]),
		"bad_period_arity" => Call("period", [Decimal("5", "Hz"), Decimal("1", "Hz")]),
		"bad_freq_dim" => Call("frequency", [Decimal("10", "Hz")]),
		"bad_freq_zero" => Call("frequency", [Decimal("0", "s")]),
		"bad_freq_arity" => Call("frequency", [])
	];
	final ev = new Evaluator(custom, bindings);
	expectNumber(ev.resolve("trace").unwrap(), 0.254, Units.LENGTH);
	for (key in [
		"bad_period_dim",
		"bad_period_zero",
		"bad_period_neg",
		"bad_period_arity",
		"bad_freq_dim",
		"bad_freq_zero",
		"bad_freq_arity"
	]) {
		Expect.that(ev.resolve(key).isErr());
	}

	Expect.that(Units.canonicalSuffix(Units.si(), Units.LENGTH) == "m");
	Expect.that(Units.canonicalSuffix(Units.metricMm(), Units.LENGTH) == "mm");
	Expect.that(Units.canonicalSuffix(Units.si(), Units.STIFFNESS) == "Nm_rad");
	Expect.that(Units.canonicalSuffix(Units.si(), Units.DAMPING) == "Nms_rad");
	Expect.that(Units.canonicalSuffix(Units.si(), "unknown") == null);
}

@:test function valueConstructors():Void {
	expectNumber(Units.lengthMm(25.0), 25.0, Units.LENGTH);
	expectNumber(Units.lengthM(1.2), 1.2, Units.LENGTH);
	expectNumber(Units.area(4.0), 4.0, Units.AREA);
	expectNumber(Units.volume(8.0), 8.0, Units.VOLUME);
	expectNumber(Units.angle(0.5), 0.5, Units.ANGLE);
	expectNumber(Units.angleDeg(90.0), Math.PI / 2.0, Units.ANGLE);
	expectNumber(Units.time(0.02), 0.02, Units.TIME);
	expectNumber(Units.frequency(50.0), 50.0, Units.FREQUENCY);
	expectNumber(Units.mass(3.5), 3.5, Units.MASS);
	expectNumber(Units.force(100.0), 100.0, Units.FORCE);
	expectNumber(Units.torque(15.0), 15.0, Units.TORQUE);
	expectNumber(Units.pressure(101325.0), 101325.0, Units.PRESSURE);
	expectNumber(Units.stiffness(80.0), 80.0, Units.STIFFNESS);
	expectNumber(Units.damping(2.0), 2.0, Units.DAMPING);
	expectNumber(Units.linearVelocity(1.5), 1.5, Units.LINEAR_VELOCITY);
	expectNumber(Units.angularVelocity(3.0), 3.0, Units.ANGULAR_VELOCITY);
	expectNumber(Units.linearAcceleration(9.81), 9.81, Units.LINEAR_ACCELERATION);
	expectNumber(Units.angularAcceleration(2.5), 2.5, Units.ANGULAR_ACCELERATION);
}
