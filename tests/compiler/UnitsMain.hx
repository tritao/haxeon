import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.Formatter;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * End-to-end verification of Phase 1 `std.units` physical quantities: unit constructors/accessors, SI canonical
 * storage, cross-dimension `@:op` algebra, `approxEqual`, `Equatable`/`Hashable`/`Comparable`/`Flat`/`Portable`
 * conformance, `Time` <-> `Duration` bridge, negative compile-error rejection of mismatched dimensions and implicit
 * `Float` conversions, across HashLink (with and without inlining) and Wasm32 / WasmGC.
 */
class UnitsMain {
	static final DOMAIN_DIMS = "/** Custom pixel dimension (non-SI). */\n"
		+ "dimension Pixel;\n"
		+ "/** Custom stepper motor step dimension (non-SI). */\n"
		+ "dimension Step;\n"
		+ "\n"
		+ "abstract Pixels(Float) dimension Pixel {\n"
		+ "\tunit px = 1.0;\n"
		+ "\tinline function new(v:Float) this = v;\n"
		+ "\tpublic static inline function px(v:Float):Pixels return new Pixels(v);\n"
		+ "\tpublic inline function toPx():Float return this;\n"
		+ "}\n"
		+ "\n"
		+ "abstract Steps(Float) dimension Step {\n"
		+ "\tunit step = 1.0;\n"
		+ "\tunit steps = 1.0;\n"
		+ "\tinline function new(v:Float) this = v;\n"
		+ "\tpublic static inline function count(v:Float):Steps return new Steps(v);\n"
		+ "\tpublic inline function toSteps():Float return this;\n"
		+ "}\n";

	static final TORQUE_API = "import std.units.Energy;\n"
		+ "import std.units.Torque;\n"
		+ "\n"
		+ "function torqueNm(t:Torque):Float return t.toNm();\n"
		+ "function optionalTorqueNm(t:Null<Torque>):Float return t == null ? -1.0 : t.toNm();\n"
		+ "function makeTorque(nm:Float):Torque return Torque.nm(nm);\n"
		+ "function makeEnergy(j:Float):Energy return Energy.j(j);\n";

	// Deliberately does NOT import `std.units.Torque` or `std.units.*`, so `power / speed` has anonymous `TQuantity(...)`.
	static final NO_TORQUE_SCOPE = "import TorqueApi.*;\n"
		+ "import std.units.AngularVelocity;\n"
		+ "import std.units.Power;\n"
		+ "\n"
		+ "function passAnonymousTorque(power:Power, speed:AngularVelocity):Float {\n"
		+ "\tfinal raw = power / speed;\n"
		+ "\treturn torqueNm(raw);\n"
		+ "}\n"
		+ "\n"
		+ "function passNullableAnonymousTorque(power:Power, speed:AngularVelocity, present:Bool):Float {\n"
		+ "\tfinal raw = power / speed;\n"
		+ "\tfinal maybeRaw = present ? raw : null;\n"
		+ "\tfinal a = optionalTorqueNm(raw);\n"
		+ "\tfinal b = optionalTorqueNm(maybeRaw);\n"
		+ "\treturn present ? (a + b) * 0.5 : b;\n"
		+ "}\n"
		+ "\n"
		+ "function acceptTorqueIntoAnonymousQuantity(power:Power, speed:AngularVelocity, useNamed:Bool):Float {\n"
		+ "\tvar raw = power / speed;\n"
		+ "\tif (useNamed)\n"
		+ "\t\traw = makeTorque(5.0);\n"
		+ "\tfinal picked = useNamed ? makeTorque(2.5) : (power / speed);\n"
		+ "\treturn torqueNm(raw) + torqueNm(picked);\n"
		+ "}\n";

	static final PROGRAM = "import DomainDims.*;\n"
		+ "import NoTorqueScope.*;\n"
		+ "import std.Comparison;\n"
		+ "import std.Equality;\n"
		+ "import std.Hashing;\n"
		+ "import std.time.Duration;\n"
		+ "import std.units.*;\n"
		+ "\n"
		+ "@:annotation struct Range<T> {\n"
		+ "\tpublic final min:T;\n"
		+ "\tpublic final max:T;\n"
		+ "}\n"
		+ "@:annotation struct BoreSpec {\n"
		+ "\tpublic final nominal:Length;\n"
		+ "}\n"
		+ "abstract ElectronEnergy(Float) {\n"
		+ "\tpublic static inline final DIMENSION:String = \"energy\";\n"
		+ "\tunit eV = 1.602176634e-19;\n"
		+ "\tinline function new(j:Float) this = j;\n"
		+ "\tpublic inline function toJ():Float return this;\n"
		+ "}\n"
		+ "abstract CustomA(Float) {\n"
		+ "\tunit u = 2.0;\n"
		+ "\tinline function new(v:Float) this = v;\n"
		+ "\tpublic inline function raw():Float return this;\n"
		+ "}\n"
		+ "abstract CustomB(Float) {\n"
		+ "\tunit u = 5.0;\n"
		+ "\tinline function new(v:Float) this = v;\n"
		+ "\tpublic inline function raw():Float return this;\n"
		+ "}\n"
		+ "struct ServoConfig {\n"
		+ "\t@:Range(min: 6mm, max: 60mm)\n"
		+ "\t@:BoreSpec(nominal: 14mm)\n"
		+ "\tpublic final shaftDiameter:Length = 14mm;\n"
		+ "\t@:Range(min: 50W, max: 2kW)\n"
		+ "\tpublic final ratedPower:Power = 400W;\n"
		+ "\t@:Range(min: -180deg, max: 180deg)\n"
		+ "\tpublic final travelLimit:Angle = -30deg;\n"
		+ "\tpublic final optionalOffset:Null<Length> = 5mm;\n"
		+ "}\n"
		+ "\n"
		+ "@:flat @:portable struct MotorSpec implements Hashable {\n"
		+ "\tpublic final bore:Length;\n"
		+ "\tpublic final power:Power;\n"
		+ "\tpublic final speed:AngularVelocity;\n"
		+ "\tpublic final maxTorque:Torque;\n"
		+ "}\n"
		+ "struct ClearanceSpec implements Hashable {\n"
		+ "\tpublic final optionalClearance:Null<Length>;\n"
		+ "}\n"
		+ "\n"
		+ "function close(a:Float, b:Float, tol:Float = 1e-9):Bool\n"
		+ "\treturn (a - b).abs() <= tol;\n"
		+ "\n"
		+ "function requiredTorque(power:Power, speed:AngularVelocity, safetyFactor:Float):Torque\n"
		+ "\treturn (power / speed) * safetyFactor;\n"
		+ "\n"
		+ "function cantileverDeflection(load:Force, span:Length, modulus:Pressure, width:Length, height:Length):Length {\n"
		+ "\tfinal inertia = width * height * height * height / 12.0;\n"
		+ "\treturn (load * span * span * span) / (3.0 * modulus * inertia);\n"
		+ "}\n"
		+ "\n"
		+ "function main():Int {\n"
		+ "\t// 1. Length conversions, operators, comparisons, and helpers\n"
		+ "\tfinal bore = Length.mm(14);\n"
		+ "\tfinal span = Length.m(1.2);\n"
		+ "\tfinal inch = Length.inches(1);\n"
		+ "\tfinal foot = Length.feet(1);\n"
		+ "\tif (!close(bore.toM(), 0.014) || !close(bore.toMm(), 14.0) || !close(bore.toCm(), 1.4)\n"
		+ "\t\t|| !close(bore.toUm(), 14000.0) || !close(Length.km(1.5).toM(), 1500.0)\n"
		+ "\t\t|| !close(Length.km(1.5).toKm(), 1.5)) return 1;\n"
		+ "\tif (!close(inch.toMm(), 25.4) || !close(inch.toInches(), 1.0)\n"
		+ "\t\t|| !close(foot.toM(), 0.3048) || !close(foot.toFeet(), 1.0)) return 2;\n"
		+ "\tif (!(bore + Length.mm(6.0)).approxEqual(Length.cm(2.0), Length.um(0.001))) return 3;\n"
		+ "\tif (!(span - Length.cm(20.0)).approxEqual(Length.m(1.0), Length.um(0.001))) return 4;\n"
		+ "\tif (!close((bore * 2).toMm(), 28.0) || !close((2 * bore).toMm(), 28.0)\n"
		+ "\t\t|| !close((2.5 * bore).toMm(), 35.0) || !close((bore * 2.5).toMm(), 35.0)\n"
		+ "\t\t|| !close((bore / 2).toMm(), 7.0) || !close((bore / 2.0).toMm(), 7.0)\n"
		+ "\t\t|| !close((-bore).toMm(), -14.0) || !close(bore / Length.mm(7.0), 2.0)) return 5;\n"
		+ "\tif (!(bore < span) || !(bore <= bore) || !(span > bore) || !(span >= span)\n"
		+ "\t\t|| !(bore == Length.m(0.014)) || !(bore != span)) return 6;\n"
		+ "\tif (!(-bore).abs().approxEqual(bore, Length.um(1e-6))\n"
		+ "\t\t|| bore.min(span) != bore || bore.max(span) != span\n"
		+ "\t\t|| Length.mm(50.0).clamp(Length.mm(10.0), Length.mm(30.0)) != Length.mm(30.0)\n"
		+ "\t\t|| !Length.zero().isZero() || !bore.isFinite() || bore.isNaN()) return 7;\n"
		+ "\tif ('$bore' != '0.014m') return 8;\n"
		+ "\n"
		+ "\t// 2. Geometry: Length * Length -> Area, Area.sqrt() -> Length, Area * Length -> Volume\n"
		+ "\tfinal plateArea:Area = Length.mm(14.0) * Length.mm(20.0);\n"
		+ "\tif (!plateArea.approxEqual(Area.mm2(280.0), Area.mm2(1e-6))) return 9;\n"
		+ "\tif (!(plateArea / Length.mm(14.0)).approxEqual(Length.mm(20.0), Length.um(1e-3))) return 10;\n"
		+ "\tif (!Area.m2(9.0).sqrt().approxEqual(Length.m(3.0), Length.um(1e-3))) return 11;\n"
		+ "\tfinal blockVol:Volume = plateArea * Length.mm(10.0);\n"
		+ "\tfinal blockVolLeft:Volume = Length.mm(10.0) * plateArea;\n"
		+ "\tif (!blockVol.approxEqual(Volume.mm3(2800.0), Volume.mm3(1e-3))\n"
		+ "\t\t|| !blockVolLeft.approxEqual(blockVol, Volume.mm3(1e-3))\n"
		+ "\t\t|| !close(Volume.litres(2.0).toCm3(), 2000.0)\n"
		+ "\t\t|| !close(Volume.litres(2.0).toLitres(), 2.0)) return 12;\n"
		+ "\tif (!(blockVol / plateArea).approxEqual(Length.mm(10.0), Length.um(1e-3))\n"
		+ "\t\t|| !(blockVol / Length.mm(10.0)).approxEqual(plateArea, Area.mm2(1e-6))) return 13;\n"
		+ "\n"
		+ "\t// 3. Angle & trigonometry\n"
		+ "\tfinal rightAngle = Angle.deg(90.0);\n"
		+ "\tif (!close(rightAngle.toRad(), Math.PI / 2.0) || !close(rightAngle.toDeg(), 90.0)\n"
		+ "\t\t|| !close(Angle.rev(0.5).toDeg(), 180.0) || !close(Angle.mrad(500.0).toRad(), 0.5)) return 14;\n"
		+ "\tif (!close(rightAngle.sin(), 1.0) || !close(rightAngle.cos(), 0.0, 1e-12)\n"
		+ "\t\t|| !close(Angle.deg(45.0).tan(), 1.0)\n"
		+ "\t\t|| !Angle.asin(1.0).approxEqual(rightAngle, Angle.rad(1e-9))\n"
		+ "\t\t|| !Angle.acos(0.0).approxEqual(rightAngle, Angle.rad(1e-9))\n"
		+ "\t\t|| !Angle.atan(1.0).approxEqual(Angle.deg(45.0), Angle.rad(1e-9))\n"
		+ "\t\t|| !Angle.atan2(1.0, 0.0).approxEqual(rightAngle, Angle.rad(1e-9))) return 15;\n"
		+ "\n"
		+ "\t// 4. Time, Frequency, Duration bridge, Speed, AngularVelocity\n"
		+ "\tfinal dt = Time.ms(20.0);\n"
		+ "\tfinal freq:Frequency = dt.frequency();\n"
		+ "\tif (!freq.approxEqual(Frequency.hz(50.0), Frequency.hz(1e-9))\n"
		+ "\t\t|| !freq.period().approxEqual(dt, Time.ns(1.0))\n"
		+ "\t\t|| !close(dt * freq, 1.0) || !close(freq * dt, 1.0)\n"
		+ "\t\t|| !close(Time.minutes(2.0).toS(), 120.0)) return 16;\n"
		+ "\tfinal dur:Duration = dt.toDuration();\n"
		+ "\tif (!close(dur.inMilliseconds(), 20.0)\n"
		+ "\t\t|| !Time.fromDuration(dur).approxEqual(dt, Time.ns(1.0))) return 17;\n"
		+ "\tvar threwForever = false;\n"
		+ "\ttry { Time.fromDuration(Duration.forever()); } catch (_:Exception) { threwForever = true; }\n"
		+ "\tif (!threwForever) return 18;\n"
		+ "\tfinal v:Speed = Length.m(10.0) / Time.s(2.0);\n"
		+ "\tif (!close(v.toMps(), 5.0) || !close(v.toMmps(), 5000.0) || !close(v.toKmh(), 18.0)\n"
		+ "\t\t|| !Speed.kmh(36.0).approxEqual(Speed.mps(10.0), Speed.mmps(1e-6))) return 19;\n"
		+ "\tif (!(v * Time.s(3.0)).approxEqual(Length.m(15.0), Length.um(1.0))\n"
		+ "\t\t|| !(Time.s(3.0) * v).approxEqual(Length.m(15.0), Length.um(1.0))\n"
		+ "\t\t|| !(Length.m(15.0) / v).approxEqual(Time.s(3.0), Time.ns(1.0))) return 20;\n"
		+ "\tfinal omega:AngularVelocity = Angle.rev(50.0) / Time.s(1.0);\n"
		+ "\tif (!omega.approxEqual(AngularVelocity.rpm(3000.0), AngularVelocity.radPerSec(1e-9))\n"
		+ "\t\t|| !close(omega.toRpm(), 3000.0)\n"
		+ "\t\t|| !(omega * Time.s(0.5)).approxEqual(Angle.rev(25.0), Angle.rad(1e-9))\n"
		+ "\t\t|| !(Time.s(0.5) * omega).approxEqual(Angle.rev(25.0), Angle.rad(1e-9))\n"
		+ "\t\t|| !(Angle.rev(25.0) / omega).approxEqual(Time.s(0.5), Time.ns(1.0))) return 21;\n"
		+ "\n"
		+ "\t// 5. Mechanics: Force, Energy, Torque (Angle^-1), RotationalStiffness, Power, Pressure, Stiffness, Mass\n"
		+ "\tfinal load = Force.kn(2.5);\n"
		+ "\tfinal arm = Length.mm(200.0);\n"
		+ "\tfinal work:Energy = load * arm;\n"
		+ "\tfinal workLeft:Energy = arm * load;\n"
		+ "\tif (!work.approxEqual(Energy.j(500.0), Energy.mj(1e-3))\n"
		+ "\t\t|| !workLeft.approxEqual(work, Energy.mj(1e-3))\n"
		+ "\t\t|| !Energy.wh(1.0).approxEqual(Energy.kj(3.6), Energy.mj(1e-3))\n"
		+ "\t\t|| !Energy.kwh(1.0).approxEqual(Energy.megajoules(3.6), Energy.j(1e-3))) return 22;\n"
		+ "\tfinal tau:Torque = Torque.fromLever(load, arm);\n"
		+ "\tif (!tau.approxEqual(Torque.nm(500.0), Torque.mnm(1e-6))\n"
		+ "\t\t|| !Torque.nmm(1270.0).approxEqual(Torque.nm(1.27), Torque.mnm(1e-6))\n"
		+ "\t\t|| !tau.forceAtArm(arm).approxEqual(load, Force.mn(1e-3))\n"
		+ "\t\t|| !tau.armForForce(load).approxEqual(arm, Length.um(1e-3))) return 47;\n"
		+ "\tfinal rotWork:Energy = tau * Angle.rad(2.0);\n"
		+ "\tfinal rotStiff:RotationalStiffness = tau / Angle.rad(0.5);\n"
		+ "\tif (!rotWork.approxEqual(1kJ, 1e-6J)\n"
		+ "\t\t|| !rotStiff.approxEqual(1000Nm_rad, RotationalStiffness.nmPerRad(1e-6))\n"
		+ "\t\t|| !(rotStiff * Angle.rad(0.5)).approxEqual(tau, Torque.mnm(1e-6))\n"
		+ "\t\t|| !(1.5kWh / 1.5kW).approxEqual(Time.minutes(60.0), Time.ms(1.0))) return 48;\n"
		+ "\tfinal motorPower = Power.watts(400.0);\n"
		+ "\tfinal motorSpeed = AngularVelocity.rpm(3000.0);\n"
		+ "\tfinal motorTorque:Torque = requiredTorque(motorPower, motorSpeed, 1.0);\n"
		+ "\tif (!close(motorTorque.toNm(), 400.0 / (100.0 * Math.PI), 1e-9)\n"
		+ "\t\t|| !(motorTorque * motorSpeed).approxEqual(motorPower, Power.mw(1e-6))\n"
		+ "\t\t|| !(motorSpeed * motorTorque).approxEqual(motorPower, Power.mw(1e-6))\n"
		+ "\t\t|| !(motorPower / motorTorque).approxEqual(motorSpeed, AngularVelocity.radPerSec(1e-9))) return 23;\n"
		+ "\tfinal linPower:Power = Force.n(100.0) * Speed.mps(4.0);\n"
		+ "\tif (!linPower.approxEqual(Power.watts(400.0), Power.mw(1e-6))\n"
		+ "\t\t|| !(Speed.mps(4.0) * Force.n(100.0)).approxEqual(linPower, Power.mw(1e-6))\n"
		+ "\t\t|| !(linPower / Speed.mps(4.0)).approxEqual(Force.n(100.0), Force.mn(1e-3))\n"
		+ "\t\t|| !(linPower / Force.n(100.0)).approxEqual(Speed.mps(4.0), Speed.mmps(1e-3))\n"
		+ "\t\t|| !close(Power.kw(1.5).toWatts(), 1500.0) || !close(Power.kw(1.5).toKw(), 1.5)) return 24;\n"
		+ "\tfinal stress:Pressure = Force.kn(25.0) / Area.mm2(100.0);\n"
		+ "\tif (!stress.approxEqual(Pressure.mpa(250.0), Pressure.pa(1e-3))\n"
		+ "\t\t|| !close(stress.toMpa(), 250.0) || !close(Pressure.bar(2.0).toKpa(), 200.0)\n"
		+ "\t\t|| !close(Pressure.gpa(200.0).toMpa(), 200000.0)\n"
		+ "\t\t|| !(stress * Area.mm2(100.0)).approxEqual(Force.kn(25.0), Force.mn(1e-3))\n"
		+ "\t\t|| !(Area.mm2(100.0) * stress).approxEqual(Force.kn(25.0), Force.mn(1e-3))\n"
		+ "\t\t|| !(Force.kn(25.0) / stress).approxEqual(Area.mm2(100.0), Area.mm2(1e-6))) return 25;\n"
		+ "\tfinal spring:Stiffness = Force.n(500.0) / Length.mm(20.0);\n"
		+ "\tif (!spring.approxEqual(Stiffness.nPerMm(25.0), Stiffness.nPerM(1e-6))\n"
		+ "\t\t|| !close(spring.toNPerM(), 25000.0) || !close(spring.toKnPerM(), 25.0)\n"
		+ "\t\t|| !(spring * Length.mm(20.0)).approxEqual(Force.n(500.0), Force.mn(1e-3))\n"
		+ "\t\t|| !(Length.mm(20.0) * spring).approxEqual(Force.n(500.0), Force.mn(1e-3))\n"
		+ "\t\t|| !(Force.n(500.0) / spring).approxEqual(Length.mm(20.0), Length.um(1e-3))) return 26;\n"
		+ "\tif (!close(Mass.g(500.0).toKg(), 0.5) || !close(Mass.mg(250.0).toG(), 0.25)\n"
		+ "\t\t|| !close(Mass.tonnes(1.2).toKg(), 1200.0)) return 27;\n"
		+ "\n"
		+ "\t// 6. Electrical: Voltage * Current -> Power\n"
		+ "\tfinal busV = Voltage.volts(48.0);\n"
		+ "\tfinal busI = Current.amps(10.0);\n"
		+ "\tfinal elecP:Power = busV * busI;\n"
		+ "\tif (!elecP.approxEqual(Power.watts(480.0), Power.mw(1e-6))\n"
		+ "\t\t|| !(busI * busV).approxEqual(elecP, Power.mw(1e-6))\n"
		+ "\t\t|| !(elecP / busV).approxEqual(busI, Current.ua(1.0))\n"
		+ "\t\t|| !(elecP / busI).approxEqual(busV, Voltage.mv(1e-3))\n"
		+ "\t\t|| !close(Voltage.mv(500.0).toVolts(), 0.5) || !close(Current.ma(250.0).toAmps(), 0.25)) return 28;\n"
		+ "\n"
		+ "\t// 7. Equatable / Hashable / Comparable / Map / Comparison.sort / Flat struct / Null<Length>\n"
		+ "\tfinal specA = new MotorSpec(Length.mm(14.0), Power.watts(400.0), AngularVelocity.rpm(3000.0), Torque.nm(1.27));\n"
		+ "\tfinal specB = new MotorSpec(Length.m(0.014), Power.kw(0.4), AngularVelocity.rpm(3000.0), Torque.nmm(1270.0));\n"
		+ "\tif (specA != specB || !Equality.equals(specA, specB) || Hashing.hash(specA) != Hashing.hash(specB)) return 29;\n"
		+ "\tfinal clrA = new ClearanceSpec(Length.mm(0.5));\n"
		+ "\tfinal clrB = new ClearanceSpec(Length.um(500.0));\n"
		+ "\tfinal clrNone = new ClearanceSpec(null);\n"
		+ "\tif (clrA != clrB || clrA == clrNone || Hashing.hash(clrA) != Hashing.hash(clrB)) return 34;\n"
		+ "\tfinal specMap:Map<Length, String> = [Length.mm(14.0) => 'shaft'];\n"
		+ "\tif (specMap.get(Length.m(0.014)) != 'shaft') return 30;\n"
		+ "\tfinal lengths = [Length.m(1.0), Length.mm(5.0), Length.cm(20.0)];\n"
		+ "\tComparison.sort(lengths);\n"
		+ "\tif (lengths[0] != Length.mm(5.0) || lengths[1] != Length.cm(20.0) || lengths[2] != Length.m(1.0)) return 31;\n"
		+ "\tvar maybeLen:Null<Length> = Length.mm(14.0);\n"
		+ "\tif (maybeLen == null || maybeLen != Length.m(0.014)) return 32;\n"
		+ "\tmaybeLen = null;\n"
		+ "\tif (maybeLen != null) return 33;\n"
		+ "\n"
		+ "\t// 8. Suffixed unit literals, constant folding, exponent disambiguation, contextual tie-breaking\n"
		+ "\tfinal litBore:Length = 14mm;\n"
		+ "\tfinal litNegAngle:Angle = -30deg;\n"
		+ "\tfinal litPower:Power = 400W;\n"
		+ "\tfinal litTorque:Torque = 1.27Nm;\n"
		+ "\tfinal litRpm:AngularVelocity = 3000rpm;\n"
		+ "\tfinal litStiff:Stiffness = 100N_mm;\n"
		+ "\tfinal litInch:Length = 1.5in;\n"
		+ "\tfinal litSci:Length = 1.5e3mm;\n"
		+ "\tfinal litSep:Length = 1_500mm;\n"
		+ "\tfinal litEv:ElectronEnergy = 5eV;\n"
		+ "\tfinal hexVal = 0xff;\n"
		+ "\tfinal binVal = 0b1010;\n"
		+ "\tif (hexVal != 255 || binVal != 10) return 35;\n"
		+ "\tif (!close(litBore.toM(), 0.014) || !close(litNegAngle.toDeg(), -30.0)\n"
		+ "\t\t|| !close(litPower.toWatts(), 400.0) || !close(litTorque.toNm(), 1.27)\n"
		+ "\t\t|| !close(litRpm.toRpm(), 3000.0) || !close(litStiff.toNPerMm(), 100.0)\n"
		+ "\t\t|| !close(litInch.toMm(), 38.1) || !close(litSci.toM(), 1.5)\n"
		+ "\t\t|| !close(litSep.toM(), 1.5) || !close(litEv.toJ(), 5.0 * 1.602176634e-19, 1e-30)) return 36;\n"
		+ "\tfinal litTorqueFromPower:Torque = requiredTorque(400W, 3000rpm, 1.5);\n"
		+ "\tif (!close(litTorqueFromPower.toNm(), (400.0 / (100.0 * Math.PI)) * 1.5, 1e-9)) return 37;\n"
		+ "\tfinal litArea:Area = 14mm * 20mm;\n"
		+ "\tif (!litArea.approxEqual(280mm2, 1e-6mm2)) return 38;\n"
		+ "\tfinal tieA:CustomA = 3u;\n"
		+ "\tfinal tieB:Null<CustomB> = 3u;\n"
		+ "\tif (!close(tieA.raw(), 6.0) || tieB == null || !close(tieB.raw(), 15.0)) return 39;\n"
		+ "\n"
		+ "\t// 9. typeInfo<T>() quantity metadata, defaults, and @:Range annotations\n"
		+ "\tfinal servoInfo = typeInfo<ServoConfig>();\n"
		+ "\tfinal shaftField = servoInfo.fields[0];\n"
		+ "\tif (shaftField.quantity == null || shaftField.quantity.dimension != \"length\"\n"
		+ "\t\t|| shaftField.quantity.canonicalUnit != \"m\") return 40;\n"
		+ "\tif (shaftField.defaultValue == null || !close((cast shaftField.defaultValue.value:Float), 0.014)) return 41;\n"
		+ "\tif (shaftField.annotationValues.length != 2 || shaftField.annotationValues[0].name != \"Range\"\n"
		+ "\t\t|| !close((cast shaftField.annotationValues[0].arguments[0].value:Float), 0.006)\n"
		+ "\t\t|| !close((cast shaftField.annotationValues[0].arguments[1].value:Float), 0.06)\n"
		+ "\t\t|| shaftField.annotationValues[1].name != \"BoreSpec\"\n"
		+ "\t\t|| !close((cast shaftField.annotationValues[1].arguments[0].value:Float), 0.014)) return 43;\n"
		+ "\tfinal travelField = servoInfo.fields[2];\n"
		+ "\tif (travelField.quantity == null || travelField.quantity.dimension != \"angle\"\n"
		+ "\t\t|| travelField.quantity.canonicalUnit != \"rad\") return 44;\n"
		+ "\tif (travelField.defaultValue == null || !close((cast travelField.defaultValue.value:Float), -Math.PI / 6.0)) return 45;\n"
		+ "\tif (!close((cast travelField.annotationValues[0].arguments[0].value:Float), -Math.PI)\n"
		+ "\t\t|| !close((cast travelField.annotationValues[0].arguments[1].value:Float), Math.PI)) return 46;\n"
		+ "\n"
		+ "\t// 10. H5b sparse dimension algebra: cantilever deflection (m^4 intermediate -> Length) and sqrt\n"
		+ "\tfinal tipDefl:Length = cantileverDeflection(100N, 500mm, 200GPa, 20mm, 10mm);\n"
		+ "\t// Expected: F*L^3 / (3*E*(b*h^3/12)) = 100 * 0.5^3 / (3 * 2e11 * (0.02 * 0.01^3 / 12)) = 0.0125 m = 12.5 mm\n"
		+ "\tif (!close(tipDefl.toMm(), 12.5, 1e-9)) return 49;\n"
		+ "\tfinal m4 = 2m * 3m * 3m * 2m;\n"
		+ "\tfinal m4Added = m4 + m4;\n"
		+ "\tif (!(m4Added > m4) || !(m4 == m4) || !(m4 < m4Added)) return 50;\n"
		+ "\tfinal rootFromM4:Area = m4.sqrt();\n"
		+ "\tfinal rootFromM4Math:Area = Math.sqrt(m4);\n"
		+ "\tfinal rootFromAreaMath:Length = Math.sqrt(Area.m2(16.0));\n"
		+ "\tif (!close(rootFromM4.toM2(), 6.0) || !close(rootFromM4Math.toM2(), 6.0)\n"
		+ "\t\t|| !close(rootFromAreaMath.toM(), 4.0)) return 51;\n"
		+ "\tfinal invFreq:Frequency = 1.0 / 20ms;\n"
		+ "\tif (!invFreq.approxEqual(50Hz, Frequency.hz(1e-9))) return 52;\n"
		+ "\n"
		+ "\t// 11. H5b custom user-declared domain dimensions (Pixel, Step — zero SI hardcoding)\n"
		+ "\tfinal dpi = 300px / 1in;\n"
		+ "\tfinal bannerWidth:Pixels = dpi * 2in;\n"
		+ "\tif (!close(bannerWidth.toPx(), 600.0, 1e-9)) return 53;\n"
		+ "\tfinal stepsPerRev = 200steps / 1rev;\n"
		+ "\tfinal stepRate = stepsPerRev * 3000rpm;\n"
		+ "\tfinal totalSteps:Steps = stepRate * 2s;\n"
		+ "\tif (!close(totalSteps.toSteps(), 20000.0, 1e-6)) return 54;\n"
		+ "\tfinal pxRoot:Pixels = (9px * 4px).sqrt();\n"
		+ "\tif (!close(pxRoot.toPx(), 6.0, 1e-9)) return 55;\n"
		+ "\n"
		+ "\t// 12. Anonymous TQuantity <-> dimensional TAbstract(Float) casts across modules (Torque not imported at call site)\n"
		+ "\tfinal expectedNm = 400.0 / (100.0 * Math.PI);\n"
		+ "\tif (!close(passAnonymousTorque(400W, 3000rpm), expectedNm, 1e-9)) return 56;\n"
		+ "\tif (!close(passNullableAnonymousTorque(400W, 3000rpm, true), expectedNm, 1e-9)\n"
		+ "\t\t|| !close(passNullableAnonymousTorque(400W, 3000rpm, false), -1.0, 1e-9)) return 57;\n"
		+ "\tif (!close(acceptTorqueIntoAnonymousQuantity(400W, 3000rpm, true), 7.5, 1e-9)\n"
		+ "\t\t|| !close(acceptTorqueIntoAnonymousQuantity(400W, 3000rpm, false), 2.0 * expectedNm, 1e-9)) return 58;\n"
		+ "\treturn 42;\n"
		+ "}\n";

	static function compileAndVerify(target:BackendTarget, inlining:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({
			checkIrBody: true,
			inlining: inlining
		});
		if (target != HashLink) {
			var name = switch target {
				case HashLinkC: "hlc";
				case WasmGc: "wasm-gc";
				default: "wasm32";
			};
			compiler.configure('std-units-$name', 'std-units-$name', BackendTargets.defines(name));
		}
		compiler.update("DomainDims.hx", DOMAIN_DIMS);
		compiler.update("TorqueApi.hx", TORQUE_API);
		compiler.update("NoTorqueScope.hx", NO_TORQUE_SCOPE);
		compiler.update("Main.hx", PROGRAM);
		var result = compiler.compile("Main");
		if (target == HashLink) {
			var exit = GeneratedProgramRunner.exitCode(result);
			if (exit != 42)
				throw new haxe.Exception('std.units (inlining=$inlining) failed with exit $exit');
		} else if (target == HashLinkC) {
			if (result.artifact.c().files.length == 0)
				throw new haxe.Exception('std.units ($target) emitted empty HLC C output');
		} else {
			var bytes = new WasmBackend().compile(result.ir, {target: target, debugNames: true}).bytes;
			if (bytes.length == 0)
				throw new haxe.Exception('std.units ($target) emitted empty Wasm module');
		}
	}

	static function expectRejected(label:String, body:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.update("Main.hx", "import std.units.*;\nfunction main():Void {\n" + body + "\n}\n");
		try {
			compiler.compile("Main");
			throw new haxe.Exception('Expected compile error for "$label", but program compiled');
		} catch (_:CompileError) {
			// Expected dimensional or implicit-conversion rejection.
		}
	}

	static function expectRejectedProgram(label:String, source:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.update("Main.hx", source);
		try {
			compiler.compile("Main");
			throw new haxe.Exception('Expected compile error for "$label", but program compiled');
		} catch (_:CompileError) {
			// Expected compile error.
		}
	}

	static function expectRejectedModules(label:String, modules:Array<{path:String, source:String}>,
			entry:String):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		for (module in modules)
			compiler.update(module.path, module.source);
		try {
			compiler.compile(entry);
			throw new haxe.Exception('Expected compile error for "$label", but program compiled');
		} catch (_:CompileError) {
			// Expected compile error.
		}
	}

	static function verifyFormatterRoundTrip():Void {
		var source = "import std.units.*;\n\n"
			+ "dimension Pixel;\n\n"
			+ "abstract CustomLen(Float) dimension Length {\n"
			+ "\tunit m = 1.0;\n"
			+ "\tunit in = 0.0254;\n"
			+ "}\n\n"
			+ "abstract CustomTorque(Float) dimension Length^2 * Mass * Time^-2 * Angle^-1 {\n"
			+ "\tunit Nm = 1.0;\n"
			+ "}\n\n"
			+ "abstract CustomRotStiff(Float) dimension Torque / Angle {\n"
			+ "\tunit Nm_rad = 1.0;\n"
			+ "}\n\n"
			+ "struct Motor {\n"
			+ "\t@:Range(min: 6mm, max: 60mm)\n"
			+ "\tpublic final bore:Length = 14mm;\n"
			+ "}\n\n"
			+ "function demo():Void {\n"
			+ "\tfinal a = 14mm;\n"
			+ "\tfinal b = -30deg;\n"
			+ "\tfinal c = 1.27Nm;\n"
			+ "\tfinal d = 1.5e3mm;\n"
			+ "\tfinal e = 5eV;\n"
			+ "\tfinal f = 1.5in;\n"
			+ "\tfinal g = 100N_mm;\n"
			+ "\tfinal h = 14mm - 2mm;\n"
			+ "}\n";
		var config = compiler.formatter.FormatConfig.FormatConfigTools.make(4, false);
		var formatted = Formatter.format(source, config);
		if (formatted == null)
			throw new haxe.Exception("Formatter returned null on quantity literals");
		var second = Formatter.format(formatted, config);
		if (formatted != second)
			throw new haxe.Exception('Formatter not idempotent on quantity literals:\n$formatted\n---\n$second');
		for (expected in [
			"dimension Pixel;",
			"abstract CustomLen(Float) dimension Length {",
			"abstract CustomTorque(Float) dimension Length^2 * Mass * Time^-2 * Angle^-1 {",
			"abstract CustomRotStiff(Float) dimension Torque / Angle {",
			"14mm",
			"-30deg",
			"1.27Nm",
			"1.5e3mm",
			"5eV",
			"1.5in",
			"100N_mm",
			"unit in = 0.0254;",
			"14mm - 2mm"
		])
			if (formatted.indexOf(expected) < 0)
				throw new haxe.Exception('Formatter mangled "$expected" in:\n$formatted');
	}

	static function main():Void {
		compileAndVerify(HashLink, true);
		compileAndVerify(HashLink, false);
		compileAndVerify(HashLinkC, true);
		compileAndVerify(Wasm32, true);
		compileAndVerify(WasmGc, true);
		verifyFormatterRoundTrip();

		expectRejected("Length + Angle", "\tfinal x = Length.mm(14.0) + Angle.deg(30.0);");
		expectRejected("Length + Float", "\tfinal x = Length.mm(14.0) + 5.0;");
		expectRejected("implicit Float -> Length", "\tfinal x:Length = 1.0;");
		expectRejected("implicit Length -> Float", "\tfinal x:Float = Length.m(1.0);");
		expectRejected("Length == Angle", "\tfinal x = Length.mm(14.0) == Angle.rad(14.0);");
		expectRejected("Power < Torque", "\tfinal x = Power.watts(400.0) < Torque.nm(2.0);");
		expectRejected("unknown unit suffix", "\tfinal x = 14bogus;");
		expectRejectedProgram("ambiguous unit suffix",
			"abstract A(Float) { unit u = 1.0; }\n"
			+ "abstract B(Float) { unit u = 2.0; }\n"
			+ "function main():Void { final x = 1u; }\n");
		expectRejectedProgram("dimension mismatch in @:Range",
			"import std.units.*;\n"
			+ "@:annotation struct Range<T> { public final min:T; public final max:T; }\n"
			+ "struct BadMotor { @:Range(min: 6deg, max: 60deg) public final shaft:Length; }\n"
			+ "function main():Void { final info = typeInfo<BadMotor>(); }\n");
		expectRejectedProgram("unit on class",
			"class Bad { unit m = 1.0; }\nfunction main():Void {}\n");
		expectRejectedProgram("unit on struct",
			"struct Bad { unit m = 1.0; public final x:Int; }\nfunction main():Void {}\n");
		expectRejectedProgram("unit on enum",
			"enum Bad { unit m = 1.0; A; }\nfunction main():Void {}\n");
		expectRejectedProgram("unit on non-Float abstract",
			"abstract Bad(Int) { unit m = 1.0; }\nfunction main():Void {}\n");
		expectRejectedProgram("negative unit factor",
			"abstract Bad(Float) { unit m = -1.0; }\nfunction main():Void {}\n");
		expectRejectedProgram("zero unit factor",
			"abstract Bad(Float) { unit m = 0.0; }\nfunction main():Void {}\n");
		expectRejectedProgram("non-constant unit factor",
			"function runtimeVal():Float return 1.0;\n"
			+ "abstract Bad(Float) { unit m = runtimeVal(); }\nfunction main():Void {}\n");

		// H5b negative checks: odd sqrt exponents, Torque vs Energy, cross-domain dims, invalid dimension declarations
		expectRejected("odd sqrt exponent Length.sqrt()", "\tfinal x = (14mm).sqrt();");
		expectRejected("odd sqrt exponent Math.sqrt(Length)", "\tfinal x = Math.sqrt(14mm);");
		expectRejected("odd sqrt exponent Volume.sqrt()", "\tfinal x = (2m * 2m * 2m).sqrt();");
		expectRejected("Torque + Energy", "\tfinal x = 1.27Nm + 1.27J;");
		expectRejected("Torque == Energy", "\tfinal x = 1.27Nm == 1.27J;");
		expectRejected("Force * Length is Energy, not Torque", "\tfinal x:Torque = 100N * 2m;");
		expectRejected("AngularVelocity + Frequency", "\tfinal x = 3000rpm + 50Hz;");
		expectRejected("AngularVelocity == Frequency", "\tfinal x = 3000rpm == 50Hz;");
		expectRejected("Stiffness + RotationalStiffness", "\tfinal x = 100N_m + 100Nm_rad;");
		expectRejectedProgram("Length + Pixel",
			"import std.units.*;\n"
			+ "dimension Pixel;\n"
			+ "abstract Pixels(Float) dimension Pixel { unit px = 1.0; }\n"
			+ "function main():Void { final x = 14mm + 10px; }\n");
		expectRejectedProgram("unknown dimension in clause",
			"abstract Bad(Float) dimension NoSuchDim {}\nfunction main():Void {}\n");
		expectRejectedProgram("cyclic dimension clauses",
			"abstract A(Float) dimension B {}\n"
			+ "abstract B(Float) dimension A {}\n"
			+ "function main():Void {}\n");
		expectRejectedProgram("dimensionless abstract dimension clause",
			"dimension D;\n"
			+ "abstract Bad(Float) dimension D / D {}\nfunction main():Void {}\n");
		expectRejectedProgram("dimension clause on non-Float abstract",
			"dimension D;\n"
			+ "abstract Bad(Int) dimension D {}\nfunction main():Void {}\n");
		expectRejectedProgram("duplicate dimension declaration",
			"dimension D;\ndimension D;\nfunction main():Void {}\n");
		expectRejectedModules("incompatible anonymous TQuantity (Energy) -> Torque parameter", [
			{path: "TorqueApi.hx", source: TORQUE_API},
			{
				path: "Main.hx",
				source: "import TorqueApi.*;\n"
					+ "import std.units.Force;\n"
					+ "import std.units.Length;\n"
					+ "function main():Void {\n"
					+ "\tfinal raw = Force.n(100.0) * Length.m(2.0);\n"
					+ "\ttorqueNm(raw);\n"
					+ "}\n"
			}
		], "Main");
		expectRejectedModules("incompatible Energy -> anonymous TQuantity (Torque)", [
			{path: "TorqueApi.hx", source: TORQUE_API},
			{
				path: "Main.hx",
				source: "import TorqueApi.*;\n"
					+ "import std.units.AngularVelocity;\n"
					+ "import std.units.Power;\n"
					+ "function main():Void {\n"
					+ "\tvar raw = Power.watts(400.0) / AngularVelocity.rpm(3000.0);\n"
					+ "\traw = makeEnergy(10.0);\n"
					+ "}\n"
			}
		], "Main");
		expectRejectedProgram("anonymous TQuantity -> non-dimensional abstract(Float)",
			"import std.units.AngularVelocity;\n"
			+ "import std.units.Power;\n"
			+ "abstract PlainFloat(Float) {}\n"
			+ "function main():Void {\n"
			+ "\tfinal raw = Power.watts(400.0) / AngularVelocity.rpm(3000.0);\n"
			+ "\tfinal p:PlainFloat = raw;\n"
			+ "}\n");
		expectRejectedProgram("anonymous TQuantity -> Float",
			"import std.units.AngularVelocity;\n"
			+ "import std.units.Power;\n"
			+ "function main():Void {\n"
			+ "\tfinal raw = Power.watts(400.0) / AngularVelocity.rpm(3000.0);\n"
			+ "\tfinal f:Float = raw;\n"
			+ "}\n");

		Sys.println("PASS: std.units H5a+H5b sparse dimensions, F#-lite algebra, unit literals, annotations, TypeInfo, formatter, and negative checks verified across HL, Wasm32, WasmGC");
	}
}
