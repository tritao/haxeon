package compiler.ffi.hxi;

/** A generated Haxe module emitted from an HXI projection. */
typedef HxiProjectedModule = {
	final path:String;
	final source:String;
	final origins:Map<String, compiler.core.Source.SourceSpan>;
}
