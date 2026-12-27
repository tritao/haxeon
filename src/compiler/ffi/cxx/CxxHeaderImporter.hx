package compiler.ffi.cxx;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.ffi.clang.ClangAstTools;
import compiler.ffi.clang.ClangFrontend;
import compiler.ffi.clang.ClangInvocation;
import compiler.ffi.clang.ClangRecordLayouts.RecordLayout;
import compiler.ffi.clang.ClangVtableLayouts.VtableLayout;
import compiler.ffi.cxx.CxxModel.CxxAlias;
import compiler.ffi.cxx.CxxModel.CxxBase;
import compiler.ffi.cxx.CxxModel.CxxEnum;
import compiler.ffi.cxx.CxxModel.CxxEnumValue;
import compiler.ffi.cxx.CxxModel.CxxField;
import compiler.ffi.cxx.CxxModel.CxxFunction;
import compiler.ffi.cxx.CxxModel.CxxMethod;
import compiler.ffi.cxx.CxxModel.CxxModel;
import compiler.ffi.cxx.CxxModel.CxxParameter;
import compiler.ffi.cxx.CxxModel.CxxRecord;
import compiler.ffi.cxx.CxxModel.CxxSpanElement;
import compiler.ffi.cxx.CxxModel.CxxType;
import compiler.ffi.hxi.HxiAbi.HxiAbi;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiNativeSignature;
import compiler.ffi.hxi.HxiNativeSignature.HxiFunctionAbi;
import haxe.io.Path;
import sys.FileSystem;

typedef CxxImportResult = {
	final model:CxxModel;
	final hxi:HxiInterface;
	final plans:Array<HxiFunctionAbi>;
}

private typedef CxxSelectionClosure = {
	final declarations:Map<String, Bool>;
	final types:Map<String, Bool>;
	final byValue:Map<String, Bool>;
}

/** Imports the supported C++ source semantics and immediately lowers them to HXI. */
class CxxHeaderImporter {
	public static function importHeader(header:String, target:String, includes:Array<String>, clang:String = "clang++",
			?library:String,
			?interfaceName:String, ?dependencies:Array<String>, ?excludedHeaders:Array<String>,
			standard:String = "c++20", ?defines:Array<String>,
			?compileCommands:String, trivialValues:Bool = false, lifetimes:Bool = false, virtualDispatch:Bool = false,
			cxxThunks:Bool = false,
			?selectedDeclarations:Array<String>, ?cxxOwnership:Map<String, String>):CxxImportResult {
		ClangAstTools.beginImport();
		var frontend = ClangFrontend.run({
			header: header,
			target: target,
			language: "c++",
			standard: standard,
			includes: includes,
			defines: defines == null ? [] : defines,
			clang: clang,
			compileCommands: compileCommands,
			useHostTarget: ClangInvocation.isHostTarget(target, clang)
		});
		var sourcePath = FileSystem.fullPath(header),
			roots = [FileSystem.fullPath(Path.directory(sourcePath))];
		for (include in includes)
			roots.push(FileSystem.fullPath(include));
		var excluded:Array<String> = [];
		if (excludedHeaders != null)
			for (excludedHeader in excludedHeaders)
				excluded.push(ClangAstTools.pathKey(FileSystem.fullPath(excludedHeader)));
		var builder = new CxxAstBuilder(sourcePath, target, roots, excluded, frontend.layouts, frontend.vtableLayouts,
			selectedDeclarations, cxxOwnership);
		builder.visit(frontend.ast, [], null, sourcePath);
		var model = builder.finish(target);
		CxxSubsetValidator.throwIfInvalid(model, trivialValues, lifetimes, virtualDispatch, cxxThunks, cxxOwnership);
		var hxi = CxxAbiLowerer.lower(model, target, library, interfaceName, dependencies, trivialValues, lifetimes,
			virtualDispatch, cxxThunks, cxxOwnership);
		return {
			model: model,
			hxi: hxi,
			plans: HxiNativeSignature.lower(hxi, HxiAbi.forInterface(hxi), null, CxxAbiLowerer.dispatches(model))
		};
	}
}

private class CxxAstBuilder {
	final sourcePath:String;
	final darwinTarget:Bool;
	final roots:Array<String>;
	final excluded:Array<String>;
	final layouts:Map<String, RecordLayout>;
	final vtableLayouts:Map<String, VtableLayout>;
	final records:Array<CxxRecord> = [];
	final enums:Array<CxxEnum> = [];
	final aliases:Array<CxxAlias> = [];
	final functions:Array<CxxFunction> = [];
	final recordNames:Map<String, Bool> = [];
	final enumNames:Map<String, Bool> = [];
	final aliasNames:Map<String, Bool> = [];
	final functionSymbols:Map<String, Bool> = [];
	final selectedDeclarations:Null<Array<String>>;
	final cxxOwnership:Null<Map<String, String>>;

	public function new(sourcePath:String, target:String, roots:Array<String>, excluded:Array<String>,
			layouts:Map<String, RecordLayout>,
			vtableLayouts:Map<String, VtableLayout>, selectedDeclarations:Null<Array<String>>,
			?cxxOwnership:Map<String, String>) {
		this.sourcePath = sourcePath;
		var lowerTarget = target.toLowerCase();
		this.darwinTarget = lowerTarget.indexOf("darwin") >= 0 || lowerTarget.indexOf("apple") >= 0;
		this.roots = roots;
		this.excluded = excluded;
		this.layouts = layouts;
		this.vtableLayouts = vtableLayouts;
		this.selectedDeclarations = selectedDeclarations;
		this.cxxOwnership = cxxOwnership;
	}

	public function visit(node:Dynamic, namespaces:Array<String>, owner:Null<String>, currentFile:String):Void {
		if (node == null)
			return;
		currentFile = ClangAstTools.updateFile(node, currentFile);
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			user = ClangAstTools.isUserDeclaration(node, roots, currentFile)
				&& excluded.indexOf(ClangAstTools.pathKey(currentFile)) < 0;
		switch kind {
			case "TranslationUnitDecl" | "LinkageSpecDecl" | "ExternCContextDecl":
				for (child in ClangAstTools.children(node))
					visit(child, namespaces, owner, currentFile);
			case "NamespaceDecl":
				var nested = namespaces.copy();
				if (name != null && name.length != 0)
					nested.push(name);
				for (child in ClangAstTools.children(node))
					visit(child, nested, owner, currentFile);
			case "CXXRecordDecl":
				if (name != null
					&& name.length != 0
					&& !ClangAstTools.boolField(node, "isImplicit")
					&& (user || selectedRecord(qualify(name, namespaces)))) {
					var qualified = qualify(name, namespaces),
						record = makeRecord(node, qualified, namespaces);
					if (!recordNames.exists(qualified)) {
						recordNames.set(qualified, true);
						records.push(record);
					}
				}
				// Nested records and declarations are still traversed, but methods and
				// fields of this record are handled together to preserve access sections.
				for (child in ClangAstTools.children(node))
					if (ClangAstTools.stringField(child, "kind") == "CXXRecordDecl")
						visit(child, namespaces, name == null ? owner : qualify(name, namespaces), currentFile);
			case "EnumDecl":
				if (name != null
					&& name.length != 0
					&& !ClangAstTools.boolField(node, "isImplicit")
					&& (user || explicitlySelected(qualify(name, namespaces)))) {
					var enumModel = makeEnum(node, name, qualify(name, namespaces));
					if (!enumNames.exists(enumModel.qualifiedName)) {
						enumNames.set(enumModel.qualifiedName, true);
						enums.push(enumModel);
					}
				}
			case "TypedefDecl" | "TypeAliasDecl":
				if (name != null
					&& name.length != 0
					&& !ClangAstTools.boolField(node, "isImplicit")
					&& ((user
					&& ClangAstTools.isSpelledInRoots(node, roots, currentFile))
					|| explicitlySelected(qualify(name, namespaces)))) {
					var alias = makeAlias(node, name, qualify(name, namespaces), namespaces, owner);
					if (!aliasNames.exists(alias.qualifiedName)) {
						aliasNames.set(alias.qualifiedName, true);
						aliases.push(alias);
					}
				}
			case "FunctionDecl":
				if (owner == null
					&& name != null
					&& !ClangAstTools.boolField(node, "isImplicit")
					&& (user || explicitlySelected(qualify(name, namespaces)))) {
					var functionModel = makeFunction(node, name, qualify(name, namespaces));
					if (!functionSymbols.exists(functionModel.symbol)) {
						functionSymbols.set(functionModel.symbol, true);
						functions.push(functionModel);
					}
				}
			case _:
		}
		// A record's child declarations are not visited through the generic path;
		// all supported member declarations are parsed by makeRecord above.
	}

	public function finish(target:String):CxxModel {
		var selectedRecords = records.copy(),
			selectedEnums = enums.copy(),
			selectedAliases = aliases.copy(),
			selectedFunctions = functions.copy();
		if (selectedDeclarations != null) {
			var closure = selectionClosure(), missing:Array<String> = [];
			for (name in closure.types.keys())
				if (!recordNames.exists(name) && !enumNames.exists(name) && !aliasNames.exists(name))
					missing.push(name);
			if (missing.length > 0) {
				missing.sort(Reflect.compare);
				throw new InternalError("CXX019 " + sourcePath
					+ ": selected C++ declarations require unavailable type dependencies: "
					+ missing.join(", "));
			}
			selectedRecords = [];
			for (record in records)
				if (closure.declarations.exists(record.qualifiedName)) {
					if (!selectedRecordExactly(record.qualifiedName)) {
						var index = record.methods.length - 1;
						while (index >= 0) {
							if (!selectedMethodExactly(record.methods[index].qualifiedName))
								record.methods.splice(index, 1);
							index--;
						}
					}
					selectedRecords.push(record);
				}
			selectedEnums = [
				for (enumModel in enums)
					if (closure.declarations.exists(enumModel.qualifiedName)) enumModel
			];
			selectedAliases = [
				for (alias in aliases)
					if (closure.declarations.exists(alias.qualifiedName)) alias
			];
			selectedFunctions = [
				for (functionModel in functions)
					if (closure.declarations.exists(functionModel.qualifiedName)) functionModel
			];
		}
		selectedRecords.sort((left, right) -> Reflect.compare(left.qualifiedName, right.qualifiedName));
		selectedEnums.sort((left, right) -> Reflect.compare(left.qualifiedName, right.qualifiedName));
		selectedAliases.sort((left, right) -> Reflect.compare(left.qualifiedName, right.qualifiedName));
		selectedFunctions.sort((left, right) -> Reflect.compare(left.symbol, right.symbol));
		var source = new SourceFile(sourcePath,
			FileSystem.exists(sourcePath) ? sys.io.File.getContent(sourcePath) : "");
		return new CxxModel(target, sourcePath, source.span(0, source.bytes.length), selectedRecords, selectedEnums,
			selectedAliases, selectedFunctions);
	}

	function explicitlySelected(name:String):Bool {
		if (selectedDeclarations != null && selectedDeclarations.indexOf(name) >= 0)
			return true;
		var ownership = cxxOwnership;
		if (ownership != null) {
			if (ownership.exists(name))
				return true;
			for (ownerName in ownership.keys())
				if (ownership.get(ownerName) == name)
					return true;
		}
		return false;
	}

	function selectedRecord(name:String):Bool {
		if (selectedDeclarations == null)
			return false;
		for (selection in selectedDeclarations)
			if (selection == name || StringTools.startsWith(selection, name + "::"))
				return true;
		return false;
	}

	function selectedRecordExactly(name:String):Bool
		return selectedDeclarations != null && selectedDeclarations.indexOf(name) >= 0;

	function selectedMethodExactly(name:String):Bool
		return selectedDeclarations != null && selectedDeclarations.indexOf(name) >= 0;

	function selectionClosure():CxxSelectionClosure {
		var declarations:Map<String, Bool> = [],
			types:Map<String, Bool> = [],
			byValue:Map<String, Bool> = [];
		var selected = selectedDeclarations;
		if (selected != null)
			for (selection in selected) {
				declarations.set(selection, true);
				for (record in records)
					if (selection == record.qualifiedName
						|| StringTools.startsWith(selection, record.qualifiedName + "::"))
						declarations.set(record.qualifiedName, true);
			}
		if (cxxOwnership != null)
			for (ownerName => releaseName in cxxOwnership) {
				declarations.set(ownerName, true);
				declarations.set(releaseName, true);
			}
		var changed = true;
		while (changed) {
			changed = false;
			for (alias in aliases)
				if (declarations.exists(alias.qualifiedName))
					changed = markType(alias.target, byValue.exists(alias.qualifiedName), declarations, types, byValue)
						|| changed;
			for (enumModel in enums)
				if (declarations.exists(enumModel.qualifiedName))
					changed = markType(enumModel.underlying, true, declarations, types, byValue) || changed;
			for (record in records)
				if (declarations.exists(record.qualifiedName)) {
					if (byValue.exists(record.qualifiedName)) {
						for (base in record.bases)
							changed = markName(base.name, true, declarations, types, byValue) || changed;
						for (field in record.fields)
							changed = markType(field.type, true, declarations, types, byValue) || changed;
					}
					var allMethods = selectedRecordExactly(record.qualifiedName);
					for (method in record.methods)
						if (allMethods || selectedMethodExactly(method.qualifiedName)) {
							changed = markType(method.result, true, declarations, types, byValue) || changed;
							for (parameter in method.parameters)
								changed = markType(parameter.type, true, declarations, types, byValue) || changed;
						}
				}
			for (functionModel in functions)
				if (declarations.exists(functionModel.qualifiedName)) {
					changed = markType(functionModel.result, true, declarations, types, byValue) || changed;
					for (parameter in functionModel.parameters)
						changed = markType(parameter.type, true, declarations, types, byValue) || changed;
				}
		}
		return {declarations: declarations, types: types, byValue: byValue};
	}

	function markName(name:String, byValueRequired:Bool, declarations:Map<String, Bool>, types:Map<String, Bool>,
			byValue:Map<String, Bool>):Bool {
		var changed = false;
		if (!declarations.exists(name)) {
			declarations.set(name, true);
			changed = true;
		}
		if (!types.exists(name)) {
			types.set(name, true);
			changed = true;
		}
		if (byValueRequired && !byValue.exists(name)) {
			byValue.set(name, true);
			changed = true;
		}
		return changed;
	}

	function markType(type:CxxType, byValueRequired:Bool, declarations:Map<String, Bool>, types:Map<String, Bool>,
			byValue:Map<String, Bool>):Bool {
		return switch type {
			case CxxType.CxxConst(element): markType(element, byValueRequired, declarations, types, byValue);
			case CxxType.CxxPointer(element) | CxxType.CxxReference(element) | CxxType.CxxRValueReference(element):
				markType(element, false, declarations, types, byValue);
			case CxxType.CxxFunctionPointer(parameters, result, _):
				var changed = markType(result, true, declarations, types, byValue);
				for (parameter in parameters)
					changed = markType(parameter, false, declarations, types, byValue) || changed;
				changed;
			case CxxType.CxxNamed(name): markName(name, byValueRequired, declarations, types, byValue);
			case _: false;
		};
	}

	function makeRecord(node:Dynamic, qualified:String, namespaces:Array<String>):CxxRecord {
		var rawName:Null<String> = ClangAstTools.stringField(node, "name"),
			name:String = rawName == null ? "" : rawName,
			tagUsed:Null<String> = ClangAstTools.stringField(node, "tagUsed"),
			definitionData:Dynamic = ClangAstTools.field(node, "definitionData"),
			layout = layouts.get(qualified);
		if (layout == null)
			layout = layouts.get(name);
		var fields:Array<CxxField> = [],
			methods:Array<CxxMethod> = [],
			bases:Array<CxxBase> = [],
			access = tagUsed == "struct" ? "public" : "private",
			hasVirtual = ClangAstTools.boolField(definitionData, "isPolymorphic");
		var rawBases:Null<Array<Dynamic>> = ClangAstTools.arrayField(node, "bases");
		if (rawBases != null)
			for (base in rawBases)
				bases.push({
					name: qualifyType(stringOr(ClangAstTools.stringField(ClangAstTools.field(base, "type"), "qualType"),
						""), namespaces, qualified),
					access: stringOr(ClangAstTools.stringField(base, "access"), "private"),
					isVirtual: ClangAstTools.boolField(base, "isVirtual"),
					span: ClangAstTools.sourceSpan(node, sourcePath)
				});
		for (child in ClangAstTools.children(node)) {
			var childKind:Null<String> = ClangAstTools.stringField(child, "kind");
			if (childKind == "AccessSpecDecl") {
				access = stringOr(ClangAstTools.stringField(child, "access"), access);
				continue;
			}
			if (childKind == "FieldDecl") {
				var fieldName:Null<String> = ClangAstTools.stringField(child, "name");
				if (fieldName != null)
					fields.push({
						name: (fieldName: String),
						type: parseType(typeName(child), namespaces, qualified),
						offset: layout == null ? null : layout.offsets.get(fieldName),
						bitfield: ClangAstTools.boolField(child, "isBitfield"),
						span: ClangAstTools.sourceSpan(child, sourcePath)
					});
				continue;
			}
			if (childKind == "CXXMethodDecl" || childKind == "CXXConstructorDecl" || childKind == "CXXDestructorDecl") {
				if (ClangAstTools.boolField(child, "isImplicit"))
					continue;
				var method = makeMethod(child, qualified, access, namespaces);
				methods.push(method);
				hasVirtual = hasVirtual || method.isVirtual;
			}
		}
		var vtable = vtableLayouts.get(qualified);
		if (vtable != null)
			for (method in methods)
				if (method.isVirtual)
					for (entry in vtable.entries)
						if (entry.owner == method.owner && entry.method == method.name) {
							method.virtualAbi = {vtableIndex: entry.index, thisAdjustment: entry.thisAdjustment};
							break;
						}
		return new CxxRecord(name, qualified, tagUsed == null ? "class" : tagUsed,
			ClangAstTools.boolField(node, "completeDefinition"),
			ClangAstTools.boolField(definitionData, "isAbstract"), layout == null ? 0 : layout.size,
			layout == null ? 0 : layout.align,
			ClangAstTools.boolField(definitionData, "isStandardLayout"),
			ClangAstTools.boolField(definitionData, "isTriviallyCopyable"), hasVirtual,
			bases, fields, methods, ClangAstTools.sourceSpan(node, sourcePath));
	}

	function normalizeSymbol(symbol:String):String {
		// Clang's AST mangledName on Mach-O/Darwin includes the assembler's leading `_` prefix,
		// whereas dlsym() prepends `_` itself.
		return darwinTarget && symbol.length > 1 && StringTools.startsWith(symbol, "_") ? symbol.substr(1) : symbol;
	}

	function makeMethod(node:Dynamic, owner:String, access:String, namespaces:Array<String>):CxxMethod {
		var kind:Null<String> = ClangAstTools.stringField(node, "kind"),
			name:Null<String> = ClangAstTools.stringField(node, "name"),
			type:Dynamic = ClangAstTools.field(node, "type"),
			qualifiedType:String = stringOr(ClangAstTools.stringField(type, "qualType"), "void ()"),
			symbol:String = normalizeSymbol(stringOr(ClangAstTools.stringField(node, "mangledName"), "")),
			constructor = kind == "CXXConstructorDecl",
			destructor = kind == "CXXDestructorDecl";
		return new CxxMethod(owner, name == null ? "" : name, owner + "::" + (name == null ? "" : name), symbol, access,
			ClangAstTools.stringField(node, "storageClass") == "static", isConstMethod(qualifiedType),
			qualifiedType.indexOf("noexcept") >= 0,
			ClangAstTools.boolField(node, "virtual"),
			parameters(node, namespaces, owner),
			constructor || destructor ? CxxType.CxxVoid : parseType(resultType(qualifiedType), namespaces, owner),
			ClangAstTools.sourceSpan(node, sourcePath),
			constructor, destructor);
	}

	function makeFunction(node:Dynamic, name:String, qualified:String):CxxFunction {
		var qualifiedType:String = stringOr(ClangAstTools.stringField(ClangAstTools.field(node, "type"), "qualType"),
			"void ()");
		return new CxxFunction(name, qualified,
			normalizeSymbol(stringOr(ClangAstTools.stringField(node, "mangledName"), "")),
			parameters(node, namespaceOf(qualified), null),
			parseType(resultType(qualifiedType), namespaceOf(qualified), null),
			qualifiedType.indexOf("noexcept") >= 0, ClangAstTools.sourceSpan(node, sourcePath));
	}

	function makeEnum(node:Dynamic, name:String, qualified:String):CxxEnum {
		var fixed:Null<String> = ClangAstTools.stringField(ClangAstTools.field(node, "fixedUnderlyingType"),
			"qualType"),
			underlying = fixed == null ? CxxType.CxxPrimitive("c_int") : parseType(fixed, namespaceOf(qualified), null),
			values:Array<CxxEnumValue> = [];
		for (child in ClangAstTools.children(node)) {
			var valueName:Null<String> = ClangAstTools.stringField(child, "name");
			if (ClangAstTools.stringField(child, "kind") == "EnumConstantDecl" && valueName != null)
				values.push({
					name: (valueName: String),
					value: stringOr(constantValue(child), "0"),
					span: ClangAstTools.sourceSpan(child, sourcePath)
				});
		}
		return new CxxEnum(name, qualified,
			ClangAstTools.field(node, "scopedEnumTag") != null, underlying, values,
			ClangAstTools.sourceSpan(node, sourcePath));
	}

	function makeAlias(node:Dynamic, name:String, qualified:String, namespaces:Array<String>,
			owner:Null<String>):CxxAlias
		return new CxxAlias(name, qualified,
			parseType(stringOr(ClangAstTools.stringField(ClangAstTools.field(node, "type"), "qualType"), "void"),
			namespaces,
			owner),
			ClangAstTools.sourceSpan(node, sourcePath));

	function parameters(node:Dynamic, namespaces:Array<String>, owner:Null<String>):Array<CxxParameter> {
		var result:Array<CxxParameter> = [], index = 0;
		for (child in ClangAstTools.children(node))
			if (ClangAstTools.stringField(child, "kind") == "ParmVarDecl") {
				var name:Null<String> = ClangAstTools.stringField(child, "name");
				result.push({
					name: name == null ? 'arg$index' : name,
					type: parseType(typeName(child), namespaces, owner),
					retained: ClangAstTools.hasAnnotation(child, "hxi:retained", sourcePath),
					span: ClangAstTools.sourceSpan(child, sourcePath)
				});
				index++;
			}
		return result;
	}

	function parseType(raw:String, namespaces:Array<String>, owner:Null<String>):CxxType {
		var value = StringTools.trim(raw);
		if (value.length == 0)
			return CxxType.CxxUnsupported(raw, "empty type");
		if (value.indexOf("volatile") >= 0)
			return CxxType.CxxUnsupported(value, "volatile-qualified types are not supported");
		var functionPointer = parseFunctionPointer(value);
		if (functionPointer != null) {
			var parameters = functionPointer.arguments.length == 1 && functionPointer.arguments[0] == "void" ? [] : [
				for (argument in functionPointer.arguments)
					parseType(argument, namespaces, owner)
			];
			return CxxType.CxxFunctionPointer(parameters, parseType(functionPointer.result, namespaces, owner),
				functionPointer.isNoexcept);
		}
		if (StringTools.endsWith(value, "&&"))
			return CxxType.CxxRValueReference(parseType(StringTools.trim(value.substring(0, value.length - 2)),
				namespaces, owner));
		if (StringTools.endsWith(value, "&"))
			return CxxType.CxxReference(parseType(StringTools.trim(value.substring(0, value.length - 1)), namespaces,
				owner));
		if (StringTools.endsWith(value, "]"))
			return CxxType.CxxUnsupported(value, "array types are not supported");
		if (StringTools.endsWith(value, "* const"))
			value = StringTools.trim(value.substring(0, value.length - 6));
		if (StringTools.endsWith(value, "*"))
			return CxxType.CxxPointer(parseType(StringTools.trim(value.substring(0, value.length - 1)), namespaces,
				owner));
		if (StringTools.startsWith(value, "const "))
			return CxxType.CxxConst(parseType(StringTools.trim(value.substring(6)), namespaces, owner));
		if (StringTools.startsWith(value, "class ") || StringTools.startsWith(value, "struct ")
			|| StringTools.startsWith(value, "enum "))
			value = StringTools.trim(value.substring(value.indexOf(" ") + 1));
		if (isStringViewName(value))
			return CxxType.CxxStringView;
		var spanElement = byteSpanElement(value);
		if (spanElement != null)
			return CxxType.CxxByteSpan(spanElement);
		if (StringTools.startsWith(compactType(value), "std::span<"))
			return CxxType.CxxUnsupported(value, "only dynamic read-only byte spans are supported");
		if (value.indexOf("<") >= 0 || value.indexOf(">") >= 0)
			return CxxType.CxxUnsupported(value, "dependent or template types are not supported");
		var primitive = primitiveType(value);
		return primitive == null
			? CxxType.CxxNamed(qualifyType(value, namespaces, owner)) : CxxType.CxxPrimitive(primitive);
	}

	static function primitiveType(value:String):Null<String> {
		return switch StringTools.replace(StringTools.trim(value), "  ", " ") {
			case "void": "void";
			case "bool": "c_bool";
			case "char": "c_char";
			case "signed char": "c_schar";
			case "unsigned char": "c_uchar";
			case "short" | "short int": "c_short";
			case "unsigned short" | "unsigned short int": "c_ushort";
			case "int": "c_int";
			case "unsigned" | "unsigned int": "c_uint";
			case "long" | "long int": "c_long";
			case "unsigned long" | "unsigned long int": "c_ulong";
			case "long long" | "long long int": "c_long_long";
			case "unsigned long long" | "unsigned long long int": "c_ulong_long";
			case "float": "f32";
			case "double": "f64";
			case "int8_t": "i8";
			case "uint8_t": "u8";
			case "int16_t": "i16";
			case "uint16_t": "u16";
			case "int32_t": "i32";
			case "uint32_t": "u32";
			case "int64_t": "i64";
			case "uint64_t": "u64";
			case "intptr_t": "isize";
			case "uintptr_t" | "size_t" | "std::size_t": "usize";
			case "wchar_t": "c_wchar";
			case _: null;
		};
	}

	static function isStringViewName(value:String):Bool {
		value = normalizeStdlibImplementationNamespace(compactType(value));
		if (value == "std::string_view" || value == "std::basic_string_view<char>")
			return true;
		var prefix = "std::basic_string_view<";
		if (!StringTools.startsWith(value, prefix) || !StringTools.endsWith(value, ">"))
			return false;
		var arguments = splitTypeList(value.substring(prefix.length, value.length - 1));
		return arguments.length == 2 && arguments[0] == "char" && arguments[1] == "std::char_traits<char>";
	}

	static function byteSpanElement(value:String):Null<CxxSpanElement> {
		value = normalizeStdlibImplementationNamespace(compactType(value));
		var prefix = "std::span<const";
		if (!StringTools.startsWith(value, prefix) || !StringTools.endsWith(value, ">"))
			return null;
		var contents = value.substring(prefix.length, value.length - 1),
			comma = contents.indexOf(","),
			element = comma < 0 ? contents : contents.substring(0, comma),
			extent = comma < 0 ? "" : contents.substring(comma + 1);
		if (extent.length != 0 && extent != "std::dynamic_extent" && extent != "18446744073709551615"
			&& extent != "18446744073709551615UL")
			return null;
		return switch element {
			case "std::byte": CxxSpanElement.CxxStdByte;
			case "uint8_t" | "std::uint8_t" | "unsignedchar": CxxSpanElement.CxxUInt8;
			case _: null;
		};
	}

	static function compactType(value:String):String
		return StringTools.replace(StringTools.trim(value), " ", "");

	/** Hide standard-library inline implementation namespaces from source semantics. */
	static function normalizeStdlibImplementationNamespace(value:String):String {
		value = StringTools.replace(value, "std::__1::", "std::");
		value = StringTools.replace(value, "std::__2::", "std::");
		return StringTools.replace(value, "std::__cxx11::", "std::");
	}

	static function typeName(node:Dynamic):String {
		var type:Dynamic = ClangAstTools.field(node, "type"),
			qualified:Null<String> = ClangAstTools.stringField(type, "qualType"),
			desugared:Null<String> = ClangAstTools.stringField(type, "desugaredQualType");
		// Preserve a named function-pointer alias such as `Callback` while still
		// using Clang's desugared spelling for ordinary aliases and platform types.
		if (qualified != null && (parseFunctionPointer(qualified) != null || (desugared != null
			&& parseFunctionPointer(desugared) != null)))
			return qualified;
		return stringOr(desugared, stringOr(qualified, ""));
	}

	static function parseFunctionPointer(value:String):Null<{result:String, arguments:Array<String>, isNoexcept:Bool}> {
		value = StringTools.trim(value);
		var pattern = ~/^(.+)\(\s*\*\s*\)\s*\((.*)\)(?:\s+noexcept)?$/;
		if (!pattern.match(value))
			return null;
		return {
			result: StringTools.trim(pattern.matched(1)),
			arguments: splitTypeList(pattern.matched(2)),
			isNoexcept: StringTools.endsWith(value, "noexcept")
		};
	}

	static function splitTypeList(value:String):Array<String> {
		value = StringTools.trim(value);
		if (value.length == 0)
			return [];
		var result:Array<String> = [], start = 0, angle = 0, parentheses = 0, brackets = 0;
		for (index in 0...value.length) {
			switch value.charAt(index) {
				case "<":
					angle++;
				case ">":
					angle--;
				case "(":
					parentheses++;
				case ")":
					parentheses--;
				case "[":
					brackets++;
				case "]":
					brackets--;
				case "," if (angle == 0 && parentheses == 0 && brackets == 0):
					result.push(StringTools.trim(value.substring(start, index)));
					start = index + 1;
				case _:
			}
		}
		result.push(StringTools.trim(value.substring(start)));
		return result;
	}

	static function resultType(signature:String):String {
		var open = signature.indexOf("(");
		return open < 0 ? signature : StringTools.trim(signature.substring(0, open));
	}

	static function isConstMethod(signature:String):Bool {
		var close = signature.lastIndexOf(")");
		return close >= 0 && signature.substring(close + 1).indexOf("const") >= 0;
	}

	static function qualify(name:String, namespaces:Array<String>):String
		return (name.indexOf("::") >= 0
			|| namespaces.length == 0) ? StringTools.startsWith(name, "::")
			? name.substring(2) : name : namespaces.join("::") + "::" + name;

	static function qualifyType(name:String, namespaces:Array<String>, owner:Null<String>):String {
		name = StringTools.trim(name);
		if (name.indexOf("::") >= 0 || StringTools.startsWith(name, "::"))
			return StringTools.startsWith(name, "::") ? name.substring(2) : name;
		if (owner != null && owner.indexOf("::") >= 0)
			return owner.substring(0, owner.lastIndexOf("::")) + "::" + name;
		return qualify(name, namespaces);
	}

	static function namespaceOf(qualified:String):Array<String> {
		var split = qualified.lastIndexOf("::");
		return split < 0 ? [] : qualified.substring(0, split).split("::");
	}

	static function constantValue(node:Dynamic):Null<String> {
		var value:Null<String> = ClangAstTools.stringField(node, "value");
		if (value != null)
			return value;
		for (child in ClangAstTools.children(node)) {
			value = constantValue(child);
			if (value != null)
				return value;
		}
		return null;
	}

	static function stringOr(value:Null<String>, fallback:String):String
		return value == null ? fallback : value;
}
