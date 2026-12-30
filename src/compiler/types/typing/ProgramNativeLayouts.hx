package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ffi.NativeLayout;
import compiler.ffi.hxi.HxiAbi.HxiTypeLayout;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstMetadata;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedNativeLayout;
import runtime.ValueText;

/**
 * Native value and flat struct layout preparation, multi-target layout computation,
 * and `@:assertLayout` validation for `ProgramTyper`.
 */
@:allow(compiler.types.typing)
class ProgramNativeLayouts {
	static function layoutNativeClasses(session:TypingSession, classes:Array<TypedClass>,
			?keptClasses:Array<TypedClass>):Array<TypedClass> {
		var hasAny = false;
		for (classDecl in classes)
			if (classDecl.isNativeValue || classDecl.isFlat) {
				hasAny = true;
				break;
			}
		if (!hasAny)
			return classes;
		var byName = new SymbolMap<TypedClass>(),
			layoutsByTarget = new SymbolMap<SymbolMap<TypedNativeLayout>>(),
			targets = [
				"portable-abi32",
				"portable-abi64",
				"wasm32-wasi",
				"x86_64-pc-linux-gnu",
				"aarch64-unknown-linux-gnu"
			];
		if (targets.indexOf(session.nativeAbiTarget) < 0)
			targets.push(session.nativeAbiTarget);
		if (keptClasses != null)
			for (classDecl in keptClasses)
				byName.set(SymbolTable.intern(classDecl.name), classDecl);
		for (classDecl in classes)
			byName.set(SymbolTable.intern(classDecl.name), classDecl);
		var changed = new SymbolMap<Bool>();
		if (keptClasses != null)
			for (classDecl in classes)
				changed.set(SymbolTable.intern(classDecl.name), true);
		for (target in targets) {
			var layouts = new SymbolMap<TypedNativeLayout>();
			if (keptClasses != null)
				for (classDecl in keptClasses)
					// A kept class can be of the declaration an edit replaced: its layout is worked out again.
					if ((classDecl.isNativeValue || classDecl.isFlat)
						&& !changed.exists(SymbolTable.intern(classDecl.name)))
						for (layout in classDecl.nativeLayouts)
							if (layout.target == target) {
								layouts.set(SymbolTable.intern(classDecl.name), layout);
								break;
							}
			for (classDecl in classes)
				if (classDecl.isNativeValue || classDecl.isFlat)
					computeNativeLayout(session, classDecl.name, target, byName, layouts, new SymbolMap());
			layoutsByTarget.set(SymbolTable.intern(target), layouts);
		}
		return [for (classDecl in classes) {
			var hasNativeLayout = classDecl.isNativeValue || classDecl.isFlat;
			if (!hasNativeLayout) classDecl else {
				var nativeLayouts:Array<TypedNativeLayout> = [
					for (target in targets)
						requiredNativeLayout(layoutsByTarget, target, classDecl.name)
				];
				session.registerNativeLayout(classDecl.name,
					requiredNativeLayout(layoutsByTarget, session.nativeAbiTarget, classDecl.name));
				{
					name: classDecl.name,
					genericParameters: classDecl.genericParameters,
					isValue: classDecl.isValue,
					isFlat: classDecl.isFlat,
					isPortable: classDecl.isPortable,
					isNativeValue: classDecl.isNativeValue,
					isNullSafe: classDecl.isNullSafe,
					nativeLayouts: nativeLayouts,
					base: classDecl.base,
					erasedStorage: classDecl.erasedStorage,
					interfaces: classDecl.interfaces,
					fields: classDecl.fields,
					methods: classDecl.methods,
					span: classDecl.span
				};
			}
		}];
	}

	/**
	 * Gives the session the native layouts of the flat and native-value classes before any body is typed, as `layoutNativeClasses`
	 * computes them again once the classes are typed: a body can read them, and an unannotated declaration's initializer or body is
	 * typed when its type is first needed, which can be while the classes are typed. A layout needs only the field types of those
	 * classes, so a value class's fields must be annotated: their types are its layout.
	 */
	static function prepareNativeLayouts(session:TypingSession, externTyper:ExternTyper, declarations:Array<AstClass>,
			?keptClasses:Array<TypedClass>):Void {
		var valueClasses:Array<{declaration:AstClass, isNativeValue:Bool}> = [];
		// The kept classes gave the session the last build's layouts, and a class of `declarations` may have none now.
		if (keptClasses != null)
			for (classDecl in declarations)
				session.forgetNativeLayout(classDecl.name);
		for (classDecl in declarations) {
			if (classDecl.isExtern == true || externTyper.nativeLibrary(classDecl.name, classDecl.metadata) != null)
				continue;
			var requestedValue = classDecl.isStruct == true
				|| ProgramDeclarationValidator.hasMetadata(classDecl.metadata, "value"),
				isNativeValue = ProgramDeclarationValidator.validateRepresentationMetadata(classDecl.metadata,
					requestedValue);
			if (!requestedValue && !isNativeValue) {
				if (ProgramDeclarationValidator.hasMetadata(classDecl.metadata, "assertLayout"))
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout requires a native layout",
						classDecl.span);
				continue;
			}
			for (field in classDecl.fields)
				if (!field.isStatic && field.type == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'${isNativeValue ? "Native value" : "Value"} field "${classDecl.name}.${field.name}" needs a type annotation: its type is part of the layout',
						field.span);
			// A generic value class is rejected when the class is typed: it has no layout.
			if (classDecl.typeParameters.length == 0)
				valueClasses.push({declaration: classDecl, isNativeValue: isNativeValue});
		}
		var records:Array<TypedClass> = [];
		for (entry in valueClasses) {
			var classDecl = entry.declaration,
				isFlat = StructProperties.evaluate(session.declarations,
					TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), [])).native;
			if (!entry.isNativeValue && !isFlat)
				continue;
			records.push({
				name: classDecl.name,
				isValue: !entry.isNativeValue,
				isFlat: isFlat,
				isPortable: false,
				isNativeValue: entry.isNativeValue,
				nativeLayouts: [],
				base: null,
				interfaces: [],
				fields: [for (field in classDecl.fields) if (!field.isStatic) {
					name: field.name,
					metadata: field.metadata,
					type: session.declarations.types.fieldType(classDecl.name, field),
					initializer: null,
					inlineValue: null,
					readAccess: field.readAccess,
					writeAccess: field.writeAccess,
					isStatic: false,
					isInline: field.isInline,
					isFinal: field.isFinal,
					span: field.span,
					nullSafetyOff: NullSafety.turnsOff(field.metadata)
				}],
				methods: [],
				span: classDecl.span
			});
		}
		layoutNativeClasses(session, records, keptClasses);
		for (entry in valueClasses) {
			var declaration = entry.declaration;
			for (metadata in declaration.metadata)
				if (metadata.name == "assertLayout")
					validateLayoutAssertion(session, declaration.name, metadata);
		}
	}

	static function validateLayoutAssertion(session:TypingSession, name:String, metadata:AstMetadata):Void {
		var native = session.nativeLayoutsByName.get(name),
			// A flat struct that holds a generic one has no native layout, and lies as every other flat value does.
			layout:Null<{size:Int, fields:Array<{name:String, offset:Int}>}> = native != null
				? {size: native.size, fields: [for (field in native.fields) {name: field.name, offset: field.offset}]}
				: flatLayout(session, name);
		if (layout == null)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout requires a native layout", metadata.span);
		else {
			var args = metadata.arguments;
			if (args.length == 0 || args.length % 2 == 0)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					"@:assertLayout expects a size followed by field names and offsets", metadata.span);

			function expected(index:Int):Int {
				return switch args[index] {
					case IntegerLiteral(value, _) if (value >= 0): value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout expects a non-negative integer",
							metadata.span);
						0;
				}
			}

			var size = expected(0);
			if (layout.size != size)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'sizeof<$name>() is ${layout.size}, expected $size',
					metadata.span);
			for (index in 0...Math.trunc(args.length / 2)) {
				var argument = 1 + index * 2;
				var field = switch args[argument] {
					case StringLiteral(value, _): value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout expects a field name string",
							metadata.span);
						"";
				}
				var actual = layout.fields.find(candidate -> candidate.name == field);
				if (actual == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Record "$name" has no field "$field"',
						metadata.span);
				else {
					var offset = expected(argument + 1);
					if (actual.offset != offset)
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
							'offsetof<$name>("$field") is ${actual.offset}, expected $offset',
							metadata.span);
				}
			}
		}
	}

	static function flatLayout(session:TypingSession, name:String):Null<{
		size:Int,
		fields:Array<{name:String,
			offset:Int}>
	}> {
		var record = session.flatLayouts.structLayout(TInstance(NominalKind.Class, DeclarationId.of(name), []));
		return record == null ? null : {
			size: record.size,
			fields: [for (field in record.fields) {name: field.name, offset: field.offset}]
		};
	}

	static function requiredNativeLayout(layoutsByTarget:SymbolMap<SymbolMap<TypedNativeLayout>>, target:String,
			name:String):TypedNativeLayout {
		var targetSym = SymbolTable.known(target),
			layouts = targetSym.isNone() ? null : layoutsByTarget.get(targetSym);
		if (layouts == null)
			throw new InternalError('Missing native layout target "$target"');
		var nameSym = SymbolTable.known(name),
			layout = nameSym.isNone() ? null : layouts.get(nameSym);
		if (layout == null)
			throw new InternalError('Missing native layout for "$name" on target "$target"');
		return layout;
	}

	static function computeNativeLayout(session:TypingSession, name:String, target:String,
			classes:SymbolMap<TypedClass>, layouts:SymbolMap<TypedNativeLayout>,
			visiting:SymbolMap<Bool>):TypedNativeLayout {
		var nameSym = SymbolTable.intern(name),
			cached = layouts.get(nameSym);
		if (cached != null)
			return cached;
		var keySym = SymbolTable.intern(target + ":" + name), declaration = classes.get(nameSym);
		if (declaration == null || (!declaration.isNativeValue && !declaration.isFlat))
			throw new InternalError('Missing flat or native value record "$name"');
		if (visiting.exists(keySym))
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Flat value record "$name" contains a by-value layout cycle',
				declaration.span);
		visiting.set(keySym, true);
		var nested:Map<String, HxiTypeLayout> = [];
		// A property without storage takes no room, as in a generic struct (`FlatLayouts`).
		var stored = [
			for (field in declaration.fields)
				if (!field.isStatic
				&& StructProperties.storesValue(field.readAccess, field.writeAccess, field.metadata)) field
		];
		for (field in stored)
			collectNestedNativeDeclarations(session, field.type, target, classes, layouts, visiting, nested,
				field.span);
		var layout:TypedNativeLayout = try NativeLayout.record(target, name, [for (field in stored)
			{
				name: field.name, type: StructProperties.isTagEnum(session.declarations,
					field.type) ? TInt : field.type, span: field.span
			}], nested, declaration.span) catch (error:Exception) {
				visiting.remove(keySym);
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Invalid flat value record "$name": ${ValueText.of(error)}',
					declaration.span);
				cast null;
			};
		visiting.remove(keySym);
		layouts.set(nameSym, layout);
		return layout;
	}

	static function collectNestedNativeDeclarations(session:TypingSession, type:CompilerType, target:String,
			classes:SymbolMap<TypedClass>, layouts:SymbolMap<TypedNativeLayout>, visiting:SymbolMap<Bool>,
			result:Map<String, HxiTypeLayout>, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				collectNestedNativeDeclarations(session, representation, target, classes, layouts, visiting, result,
					span);
			case TInstance(NominalKind.NativeValue, name, arguments):
				if (arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Generic native value field "$name" has no fixed layout', span);
				addNestedNativeDeclaration(session, name.name, target, classes, layouts, visiting, result);
			case TInstance(NominalKind.Class, name, arguments):
				if (arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Generic struct field "$name" has no fixed layout',
						span);
				addNestedNativeDeclaration(session, name.name, target, classes, layouts, visiting, result);
			case _:
		}
	}

	static function addNestedNativeDeclaration(session:TypingSession, name:String, target:String,
			classes:SymbolMap<TypedClass>, layouts:SymbolMap<TypedNativeLayout>, visiting:SymbolMap<Bool>,
			result:Map<String, HxiTypeLayout>):Void {
		var nested = computeNativeLayout(session, name, target, classes, layouts, visiting);
		result.set(name, {size: nested.size, align: nested.alignment});
	}
}
