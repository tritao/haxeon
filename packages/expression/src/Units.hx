package std.expression;

/**
 * Standard SI and metric-millimetre engineering unit presets for expression evaluation.
 *
 * - `Units.si()` uses canonical metres (`m`), square metres (`m2`), and cubic metres (`m3`)
 *   for lengths, areas, and volumes (physics, robotics, policies).
 * - `Units.metricMm()` uses canonical millimetres (`mm`), `mm2`, and `mm3` (CAD, BIM, assemblies).
 */
class Units {
	public static inline final LENGTH:String = "length";
	public static inline final AREA:String = "area";
	public static inline final VOLUME:String = "volume";
	public static inline final ANGLE:String = "angle";
	public static inline final TIME:String = "time";
	public static inline final FREQUENCY:String = "frequency";
	public static inline final MASS:String = "mass";
	public static inline final FORCE:String = "force";
	public static inline final ENERGY:String = "energy";
	public static inline final TORQUE:String = "torque";
	public static inline final POWER:String = "power";
	public static inline final PRESSURE:String = "pressure";
	public static inline final VOLTAGE:String = "voltage";
	public static inline final CURRENT:String = "current";
	public static inline final STIFFNESS:String = "stiffness";
	public static inline final ROTATIONAL_STIFFNESS:String = "rotational_stiffness";
	public static inline final DAMPING:String = "damping";
	public static inline final LINEAR_VELOCITY:String = "linear_velocity";
	public static inline final ANGULAR_VELOCITY:String = "angular_velocity";
	public static inline final LINEAR_ACCELERATION:String = "linear_acceleration";
	public static inline final ANGULAR_ACCELERATION:String = "angular_acceleration";

	/** Build a fresh SI expression context (canonical length `m`, angle `rad`, time `s`). */
	public static function si():Context return registerSi(new Context());

	/** Build a fresh metric-millimetre context (canonical length `mm`, angle `rad`, time `s`). */
	public static function metricMm():Context return registerMetricMm(new Context());

	/** Register SI engineering units and `period`/`frequency` helpers onto `context`. */
	public static function registerSi(context:Context):Context {
		context.units.set("m", {factor: 1.0, dimension: LENGTH});
		context.units.set("cm", {factor: 0.01, dimension: LENGTH});
		context.units.set("mm", {factor: 0.001, dimension: LENGTH});
		context.units.set("um", {factor: 1e-6, dimension: LENGTH});
		context.units.set("km", {factor: 1e3, dimension: LENGTH});
		context.units.set("in", {factor: 0.0254, dimension: LENGTH});
		context.units.set("ft", {factor: 0.3048, dimension: LENGTH});

		context.units.set("m2", {factor: 1.0, dimension: AREA});
		context.units.set("cm2", {factor: 1e-4, dimension: AREA});
		context.units.set("mm2", {factor: 1e-6, dimension: AREA});
		context.units.set("in2", {factor: 0.0254 * 0.0254, dimension: AREA});
		context.units.set("ft2", {factor: 0.3048 * 0.3048, dimension: AREA});

		context.units.set("m3", {factor: 1.0, dimension: VOLUME});
		context.units.set("cm3", {factor: 1e-6, dimension: VOLUME});
		context.units.set("mm3", {factor: 1e-9, dimension: VOLUME});
		context.units.set("in3", {factor: 0.0254 * 0.0254 * 0.0254, dimension: VOLUME});
		context.units.set("ft3", {factor: 0.3048 * 0.3048 * 0.3048, dimension: VOLUME});

		registerShared(context);
		return context;
	}

	/** Register metric-millimetre CAD/BIM units and `period`/`frequency` helpers onto `context`. */
	public static function registerMetricMm(context:Context):Context {
		context.units.set("mm", {factor: 1.0, dimension: LENGTH});
		context.units.set("um", {factor: 1e-3, dimension: LENGTH});
		context.units.set("cm", {factor: 10.0, dimension: LENGTH});
		context.units.set("m", {factor: 1000.0, dimension: LENGTH});
		context.units.set("km", {factor: 1e6, dimension: LENGTH});
		context.units.set("in", {factor: 25.4, dimension: LENGTH});
		context.units.set("ft", {factor: 304.8, dimension: LENGTH});

		context.units.set("mm2", {factor: 1.0, dimension: AREA});
		context.units.set("cm2", {factor: 100.0, dimension: AREA});
		context.units.set("m2", {factor: 1e6, dimension: AREA});
		context.units.set("in2", {factor: 25.4 * 25.4, dimension: AREA});
		context.units.set("ft2", {factor: 304.8 * 304.8, dimension: AREA});

		context.units.set("mm3", {factor: 1.0, dimension: VOLUME});
		context.units.set("cm3", {factor: 1000.0, dimension: VOLUME});
		context.units.set("m3", {factor: 1e9, dimension: VOLUME});
		context.units.set("in3", {factor: 25.4 * 25.4 * 25.4, dimension: VOLUME});
		context.units.set("ft3", {factor: 304.8 * 304.8 * 304.8, dimension: VOLUME});

		registerShared(context);
		return context;
	}

	static function registerShared(context:Context):Void {
		context.units.set("rad", {factor: 1.0, dimension: ANGLE});
		context.units.set("mrad", {factor: 1e-3, dimension: ANGLE});
		context.units.set("deg", {factor: Math.PI / 180.0, dimension: ANGLE});
		context.units.set("rev", {factor: 2.0 * Math.PI, dimension: ANGLE});

		context.units.set("s", {factor: 1.0, dimension: TIME});
		context.units.set("ms", {factor: 1e-3, dimension: TIME});
		context.units.set("us", {factor: 1e-6, dimension: TIME});
		context.units.set("ns", {factor: 1e-9, dimension: TIME});
		context.units.set("min", {factor: 60.0, dimension: TIME});

		context.units.set("Hz", {factor: 1.0, dimension: FREQUENCY});
		context.units.set("kHz", {factor: 1e3, dimension: FREQUENCY});
		context.units.set("MHz", {factor: 1e6, dimension: FREQUENCY});

		context.units.set("kg", {factor: 1.0, dimension: MASS});
		context.units.set("g", {factor: 1e-3, dimension: MASS});
		context.units.set("mg", {factor: 1e-6, dimension: MASS});

		context.units.set("N", {factor: 1.0, dimension: FORCE});
		context.units.set("mN", {factor: 1e-3, dimension: FORCE});
		context.units.set("kN", {factor: 1e3, dimension: FORCE});

		context.units.set("J", {factor: 1.0, dimension: ENERGY});
		context.units.set("mJ", {factor: 1e-3, dimension: ENERGY});
		context.units.set("kJ", {factor: 1e3, dimension: ENERGY});
		context.units.set("MJ", {factor: 1e6, dimension: ENERGY});
		context.units.set("Wh", {factor: 3600.0, dimension: ENERGY});
		context.units.set("kWh", {factor: 3.6e6, dimension: ENERGY});

		context.units.set("Nm", {factor: 1.0, dimension: TORQUE});
		context.units.set("mNm", {factor: 1e-3, dimension: TORQUE});
		context.units.set("Nmm", {factor: 1e-3, dimension: TORQUE});

		context.units.set("W", {factor: 1.0, dimension: POWER});
		context.units.set("mW", {factor: 1e-3, dimension: POWER});
		context.units.set("kW", {factor: 1e3, dimension: POWER});
		context.units.set("MW", {factor: 1e6, dimension: POWER});

		context.units.set("Pa", {factor: 1.0, dimension: PRESSURE});
		context.units.set("kPa", {factor: 1e3, dimension: PRESSURE});
		context.units.set("MPa", {factor: 1e6, dimension: PRESSURE});
		context.units.set("GPa", {factor: 1e9, dimension: PRESSURE});
		context.units.set("bar", {factor: 1e5, dimension: PRESSURE});

		context.units.set("V", {factor: 1.0, dimension: VOLTAGE});
		context.units.set("mV", {factor: 1e-3, dimension: VOLTAGE});
		context.units.set("kV", {factor: 1e3, dimension: VOLTAGE});

		context.units.set("A", {factor: 1.0, dimension: CURRENT});
		context.units.set("mA", {factor: 1e-3, dimension: CURRENT});
		context.units.set("uA", {factor: 1e-6, dimension: CURRENT});

		context.units.set("Nm_rad", {factor: 1.0, dimension: ROTATIONAL_STIFFNESS});
		context.units.set("N_m", {factor: 1.0, dimension: STIFFNESS});
		context.units.set("N_mm", {factor: 1e3, dimension: STIFFNESS});
		context.units.set("Nms_rad", {factor: 1.0, dimension: DAMPING});
		context.units.set("Ns_m", {factor: 1.0, dimension: DAMPING});

		context.units.set("m_s", {factor: 1.0, dimension: LINEAR_VELOCITY});
		context.units.set("mm_s", {factor: 1e-3, dimension: LINEAR_VELOCITY});
		context.units.set("rad_s", {factor: 1.0, dimension: ANGULAR_VELOCITY});
		context.units.set("deg_s", {factor: Math.PI / 180.0, dimension: ANGULAR_VELOCITY});
		context.units.set("rpm", {factor: Math.PI / 30.0, dimension: ANGULAR_VELOCITY});
		context.units.set("m_s2", {factor: 1.0, dimension: LINEAR_ACCELERATION});
		context.units.set("mm_s2", {factor: 1e-3, dimension: LINEAR_ACCELERATION});
		context.units.set("rad_s2", {factor: 1.0, dimension: ANGULAR_ACCELERATION});
		context.units.set("deg_s2", {factor: Math.PI / 180.0, dimension: ANGULAR_ACCELERATION});

		context.functions.set("period", args -> {
			if (args.length != 1) return Err("period() expects one frequency argument");
			return switch args[0] {
				case Number(hz, dim) if (dim == FREQUENCY):
					if (!(hz > 0.0) || !hz.isFinite()) Err("period() requires a positive finite frequency");
					else Ok(Value.Number(1.0 / hz, TIME));
				default:
					Err("period() expects a frequency quantity (e.g. 50Hz)");
			};
		});
		context.functions.set("frequency", args -> {
			if (args.length != 1) return Err("frequency() expects one time argument");
			return switch args[0] {
				case Number(dt, dim) if (dim == TIME):
					if (!(dt > 0.0) || !dt.isFinite()) Err("frequency() requires a positive finite time");
					else Ok(Value.Number(1.0 / dt, FREQUENCY));
				default:
					Err("frequency() expects a time quantity (e.g. 20ms)");
			};
		});
	}

	/** Find a canonical (unit-factor `1.0`) suffix for `dimension` registered on `context`, if any. */
	public static function canonicalSuffix(context:Context, dimension:String):Null<String> {
		final preferred = switch dimension {
			case STIFFNESS: "N_m";
			case ROTATIONAL_STIFFNESS: "Nm_rad";
			case DAMPING: "Nms_rad";
			default: null;
		};
		if (preferred != null) {
			final unit = context.units.get(preferred);
			if (unit != null && unit.dimension == dimension && unit.factor == 1.0) return preferred;
		}
		var best:Null<String> = null;
		for (suffix => unit in context.units) {
			if (unit.dimension == dimension && unit.factor == 1.0) {
				if (best == null || suffix < best) best = suffix;
			}
		}
		return best;
	}

	/** Construct a length quantity in canonical millimetres (`metricMm()`). */
	public static inline function lengthMm(mm:Float):Value return Value.Number(mm, LENGTH);

	/** Construct a length quantity in canonical metres (`si()`). */
	public static inline function lengthM(metres:Float):Value return Value.Number(metres, LENGTH);

	/** Construct an area quantity in the context's canonical area unit. */
	public static inline function area(value:Float):Value return Value.Number(value, AREA);

	/** Construct a volume quantity in the context's canonical volume unit. */
	public static inline function volume(value:Float):Value return Value.Number(value, VOLUME);

	/** Construct an angle quantity in canonical radians. */
	public static inline function angle(rad:Float):Value return Value.Number(rad, ANGLE);

	/** Construct an angle quantity from degrees (converted to canonical radians). */
	public static inline function angleDeg(deg:Float):Value return Value.Number(deg * Math.PI / 180.0, ANGLE);

	/** Construct a time quantity in canonical seconds. */
	public static inline function time(seconds:Float):Value return Value.Number(seconds, TIME);

	/** Construct a frequency quantity in canonical hertz. */
	public static inline function frequency(hz:Float):Value return Value.Number(hz, FREQUENCY);

	/** Construct a mass quantity in canonical kilograms. */
	public static inline function mass(kg:Float):Value return Value.Number(kg, MASS);

	/** Construct a force quantity in canonical newtons. */
	public static inline function force(newtons:Float):Value return Value.Number(newtons, FORCE);

	/** Construct an energy quantity in canonical joules. */
	public static inline function energy(joules:Float):Value return Value.Number(joules, ENERGY);

	/** Construct a torque quantity in canonical newton-metres. */
	public static inline function torque(newtonMetres:Float):Value return Value.Number(newtonMetres, TORQUE);

	/** Construct a power quantity in canonical watts. */
	public static inline function power(watts:Float):Value return Value.Number(watts, POWER);

	/** Construct a pressure quantity in canonical pascals. */
	public static inline function pressure(pascals:Float):Value return Value.Number(pascals, PRESSURE);

	/** Construct a voltage quantity in canonical volts. */
	public static inline function voltage(volts:Float):Value return Value.Number(volts, VOLTAGE);

	/** Construct a current quantity in canonical amperes. */
	public static inline function current(amperes:Float):Value return Value.Number(amperes, CURRENT);

	/** Construct a linear stiffness quantity in canonical N/m. */
	public static inline function stiffness(newtonsPerMetre:Float):Value return Value.Number(newtonsPerMetre,
		STIFFNESS);

	/** Construct a rotational stiffness quantity in canonical Nm/rad. */
	public static inline function rotationalStiffness(nmPerRad:Float):Value return Value.Number(nmPerRad,
		ROTATIONAL_STIFFNESS);

	/** Construct a damping quantity in canonical Nms/rad (or Ns/m). */
	public static inline function damping(nmsPerRad:Float):Value return Value.Number(nmsPerRad, DAMPING);

	/** Construct a linear velocity quantity in canonical m/s. */
	public static inline function linearVelocity(mPerS:Float):Value return Value.Number(mPerS, LINEAR_VELOCITY);

	/** Construct an angular velocity quantity in canonical rad/s. */
	public static inline function angularVelocity(radPerS:Float):Value return Value.Number(radPerS, ANGULAR_VELOCITY);

	/** Construct a linear acceleration quantity in canonical m/s^2. */
	public static inline function linearAcceleration(mPerS2:Float):Value return Value.Number(mPerS2,
		LINEAR_ACCELERATION);

	/** Construct an angular acceleration quantity in canonical rad/s^2. */
	public static inline function angularAcceleration(radPerS2:Float):Value return Value.Number(radPerS2,
		ANGULAR_ACCELERATION);
}
