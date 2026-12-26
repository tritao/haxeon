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
	expectNumber(ev.resolve("kp").unwrap(), 40.0, Units.ROTATIONAL_STIFFNESS);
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
	Expect.that(Units.canonicalSuffix(Units.si(), Units.STIFFNESS) == "N_m");
	Expect.that(Units.canonicalSuffix(Units.si(), Units.ROTATIONAL_STIFFNESS) == "Nm_rad");
	Expect.that(Units.canonicalSuffix(Units.si(), Units.ENERGY) == "J");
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
	expectNumber(Units.energy(250.0), 250.0, Units.ENERGY);
	expectNumber(Units.torque(15.0), 15.0, Units.TORQUE);
	expectNumber(Units.power(400.0), 400.0, Units.POWER);
	expectNumber(Units.pressure(101325.0), 101325.0, Units.PRESSURE);
	expectNumber(Units.voltage(24.0), 24.0, Units.VOLTAGE);
	expectNumber(Units.current(16.5), 16.5, Units.CURRENT);
	expectNumber(Units.stiffness(80.0), 80.0, Units.STIFFNESS);
	expectNumber(Units.rotationalStiffness(40.0), 40.0, Units.ROTATIONAL_STIFFNESS);
	expectNumber(Units.damping(2.0), 2.0, Units.DAMPING);
	expectNumber(Units.linearVelocity(1.5), 1.5, Units.LINEAR_VELOCITY);
	expectNumber(Units.angularVelocity(3.0), 3.0, Units.ANGULAR_VELOCITY);
	expectNumber(Units.linearAcceleration(9.81), 9.81, Units.LINEAR_ACCELERATION);
	expectNumber(Units.angularAcceleration(2.5), 2.5, Units.ANGULAR_ACCELERATION);
}

@:test function alignedEngineeringUnits():Void {
	final bindings:Map<String, Expression> = [
		"km" => Decimal("1.5", "km"),
		"rev" => Decimal("0.5", "rev"),
		"ns" => Decimal("500", "ns"),
		"min" => Decimal("2", "min"),
		"mg" => Decimal("250", "mg"),
		"mn" => Decimal("500", "mN"),
		"j" => Decimal("120", "J"),
		"mj" => Decimal("500", "mJ"),
		"kj" => Decimal("2.5", "kJ"),
		"megaj" => Decimal("1.5", "MJ"),
		"wh" => Decimal("2", "Wh"),
		"kwh" => Decimal("0.5", "kWh"),
		"mnm" => Decimal("450", "mNm"),
		"nmm" => Decimal("1270", "Nmm"),
		"w" => Decimal("400", "W"),
		"mw" => Decimal("250", "mW"),
		"kw" => Decimal("1.5", "kW"),
		"megaw" => Decimal("2", "MW"),
		"power_sum" => Binary("+", Path(["w"]), Path(["kw"])),
		"gpa" => Decimal("200", "GPa"),
		"rpm" => Decimal("3000", "rpm"),
		"stiff_nmm" => Decimal("25", "N_mm"),
		"v" => Decimal("48", "V"),
		"mv" => Decimal("500", "mV"),
		"kv" => Decimal("1.2", "kV"),
		"a" => Decimal("10", "A"),
		"ma" => Decimal("250", "mA"),
		"ua" => Decimal("1000", "uA")
	];
	final si = Units.si();
	final ev = new Evaluator(si, bindings);
	expectNumber(ev.resolve("km").unwrap(), 1500.0, Units.LENGTH);
	expectNumber(ev.resolve("rev").unwrap(), Math.PI, Units.ANGLE);
	expectNumber(ev.resolve("ns").unwrap(), 5e-7, Units.TIME);
	expectNumber(ev.resolve("min").unwrap(), 120.0, Units.TIME);
	expectNumber(ev.resolve("mg").unwrap(), 2.5e-4, Units.MASS);
	expectNumber(ev.resolve("mn").unwrap(), 0.5, Units.FORCE);
	expectNumber(ev.resolve("j").unwrap(), 120.0, Units.ENERGY);
	expectNumber(ev.resolve("mj").unwrap(), 0.5, Units.ENERGY);
	expectNumber(ev.resolve("kj").unwrap(), 2500.0, Units.ENERGY);
	expectNumber(ev.resolve("megaj").unwrap(), 1.5e6, Units.ENERGY);
	expectNumber(ev.resolve("wh").unwrap(), 7200.0, Units.ENERGY);
	expectNumber(ev.resolve("kwh").unwrap(), 1.8e6, Units.ENERGY);
	expectNumber(ev.resolve("mnm").unwrap(), 0.45, Units.TORQUE);
	expectNumber(ev.resolve("nmm").unwrap(), 1.27, Units.TORQUE);
	expectNumber(ev.resolve("w").unwrap(), 400.0, Units.POWER);
	expectNumber(ev.resolve("mw").unwrap(), 0.25, Units.POWER);
	expectNumber(ev.resolve("kw").unwrap(), 1500.0, Units.POWER);
	expectNumber(ev.resolve("megaw").unwrap(), 2e6, Units.POWER);
	expectNumber(ev.resolve("power_sum").unwrap(), 1900.0, Units.POWER);
	expectNumber(ev.resolve("gpa").unwrap(), 2e11, Units.PRESSURE);
	expectNumber(ev.resolve("rpm").unwrap(), 100.0 * Math.PI, Units.ANGULAR_VELOCITY);
	expectNumber(ev.resolve("stiff_nmm").unwrap(), 25000.0, Units.STIFFNESS);
	expectNumber(ev.resolve("v").unwrap(), 48.0, Units.VOLTAGE);
	expectNumber(ev.resolve("mv").unwrap(), 0.5, Units.VOLTAGE);
	expectNumber(ev.resolve("kv").unwrap(), 1200.0, Units.VOLTAGE);
	expectNumber(ev.resolve("a").unwrap(), 10.0, Units.CURRENT);
	expectNumber(ev.resolve("ma").unwrap(), 0.25, Units.CURRENT);
	expectNumber(ev.resolve("ua").unwrap(), 1e-3, Units.CURRENT);

	Expect.that(Units.canonicalSuffix(si, Units.POWER) == "W");
	Expect.that(Units.canonicalSuffix(si, Units.TORQUE) == "Nm");
	Expect.that(Units.canonicalSuffix(si, Units.ANGULAR_VELOCITY) == "rad_s");
	Expect.that(Units.canonicalSuffix(si, Units.FORCE) == "N");
	Expect.that(Units.canonicalSuffix(si, Units.MASS) == "kg");
	Expect.that(Units.canonicalSuffix(si, Units.PRESSURE) == "Pa");
	Expect.that(Units.canonicalSuffix(si, Units.VOLTAGE) == "V");
	Expect.that(Units.canonicalSuffix(si, Units.CURRENT) == "A");

	final mmEv = new Evaluator(Units.metricMm(), ["km" => Decimal("1.5", "km")]);
	expectNumber(mmEv.resolve("km").unwrap(), 1.5e6, Units.LENGTH);
}
