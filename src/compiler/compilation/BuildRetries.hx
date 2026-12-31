package compiler.compilation;

/**
 * Internal retry signal raised when on-demand IR generation reaches a restored deferred function without a stored body. `missing`
 * holds each such function, and the function it is made with when it is no unit of its own: a dispatch entry's method.
 */
class DemandBodiesNeeded extends Exception {
	public final missing:Array<{module:String, name:String}>;

	public function new(missing:Array<{module:String, name:String}>) {
		super("on-demand IR walk requires retyping restored deferred bodies");
		this.missing = missing;
	}
}

/**
 * Internal retry signal raised when a boot function has to be made again from a static field restored without its initializer: the
 * retry types every declaration again (`CompilationContext.typesStaticInitializers`).
 */
class StaticInitializersNeeded extends Exception {
	public function new(name:String)
		super('the boot function "$name" needs static initializers a store restored without');
}
