import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeMap;

/** An IR type's identity text is fixed by the compiler, not by how the runtime that built it prints enums and arrays. */
class IrTypeIdentityMain {
	static function main():Void {
		var cases:Array<{type:IrType, text:String}> = [
			{type: I32, text: "I32"},
			{type: Nullable(Bool), text: "Nullable(Bool)"},
			{type: Array(Array(F64)), text: "Array(Array(F64))"},
			{type: Obj(SymbolTable.intern("pkg.Name")), text: "Obj(pkg.Name)"},
			{type: Iterator(EnumTag(SymbolTable.intern("pkg.Color"))), text: "Iterator(EnumTag(pkg.Color))"},
			{type: Function([], Void), text: "Function([],Void)"},
			{
				type: Function([
					I32,
					Obj(SymbolTable.intern("pkg.Name")),
					Function([Dyn, Virtual(SymbolTable.intern("pkg.Shape"))], Abstract(SymbolTable.intern("hl_x")))
				],
					Nullable(Function([F32], Bytes))),
				text: "Function([I32,Obj(pkg.Name),Function([Dyn,Virtual(pkg.Shape)],Abstract(hl_x))],Nullable(Function([F32],Bytes)))"
			},
			{
				type: Array(Function([RawPtr, ManagedBytes, TypeRef, I64], Enum(SymbolTable.intern("pkg.E")))),
				text: "Array(Function([RawPtr,ManagedBytes,TypeRef,I64],Enum(pkg.E)))"
			}
		];
		for (entry in cases) {
			var text = IrTypeIdentity.text(entry.type);
			if (text != entry.text)
				throw 'identity text of ${entry.text} is $text';
		}
		if (IrTypeIdentity.listText([I32, Array(Bool)]) != "[I32,Array(Bool)]")
			throw 'list text is ${IrTypeIdentity.listText([I32, Array(Bool)])}';
		if (IrTypeIdentity.id(Obj(SymbolTable.intern("pkg.A"))) == IrTypeIdentity.id(Obj(SymbolTable.intern("pkg.B"))))
			throw "distinct types share an identity number";
		checkMap();
	}

	static function checkMap():Void {
		var types = new IrTypeMap<Int>();
		for (index in 0...32)
			types.set(Function([Array(Obj(SymbolTable.intern('pkg.Type$index')))], Void), index);
		types.set(Array(Enum(SymbolTable.intern("pkg.Type0"))), 32);
		types.set(Array(Obj(SymbolTable.intern("pkg.Type0"))), 33);
		var copy = types.copy();
		types.clear();
		for (index in 0...32) {
			var type = Function([Array(Obj(SymbolTable.intern('pkg.Type$index')))], Void);
			if (types.exists(type) || copy.get(type) != index)
				throw 'type map lost its structural key for pkg.Type$index';
		}
		if (copy.get(Array(Enum(SymbolTable.intern("pkg.Type0")))) != 32
			|| copy.get(Array(Obj(SymbolTable.intern("pkg.Type0")))) != 33)
			throw "type map confused different kinds with the same name";
	}
}
