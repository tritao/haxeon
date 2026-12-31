package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.doc.DeclarationComments;
import compiler.doc.Documentation;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstType;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.NativeTypeDescriptor;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationArgument;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue.*;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorDefault;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import compiler.types.StructProperties;
import compiler.types.Type.AnonymousField;
import compiler.types.typing.ConstantDefaults;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.generators.TypeInfoGenerator;
import compiler.types.typing.generators.WireCodecGenerator;

/** Native layout queries, typeInfo descriptors, and `@:annotation` checking for `ExpressionTyper`. */
@:allow(compiler.types.typing)
class ExpressionNativeDescriptorTyper {
	static function typeNativeLayoutQueryId(typer:ExpressionTyper, kind:compiler.syntax.Ast.NativeLayoutQueryKind,
			type:AstType, field:Null<String>, span:SourceSpan, scope:Scope):TypedExprId {
		var resolved = typer.session.declarations.resolve(type, span, typer.session.currentContext.typeSubstitutions);
		if (kind == TypeInfo)
			return typeNativeTypeInfoId(typer, resolved, span);
		// The layout of a type parameter, or of a struct that holds one, is its representation's: the elaboration pass makes the
		// query (`layoutQueryId`).
		if (typer.session.flatLayouts.namesParameter(resolved))
			return typer.bodyTyper.activeBuilder.emitParameterOperationIds(LayoutQuery(kind, resolved, field), 0, 0,
				TInt, span);
		return layoutQueryId(typer, kind, resolved, field, span);
	}

	/** `sizeof`, `alignof`, `offsetof` or `typeInfo` (`kind`) of `resolved`, which is no type parameter. */
	static function layoutQueryId(typer:ExpressionTyper, kind:compiler.syntax.Ast.NativeLayoutQueryKind,
			resolved:CompilerType, field:Null<String>, span:SourceSpan):TypedExprId {
		if (kind == TypeInfo)
			return typeNativeTypeInfoId(typer, resolved, span);
		var b = typer.bodyTyper.activeBuilder;
		if (kind == OffsetOf)
			return b.emitIntLiteral(fieldOffset(typer, resolved, field, span), TInt, span);
		var layout = typer.session.flatLayouts.layout(resolved);
		if (layout == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "${SemanticSignature.display(resolved)}" has no fixed native ABI layout for "${typer.session.nativeAbiTarget}"',
				span));
		return b.emitIntLiteral(kind == SizeOf ? layout.size : layout.align, TInt, span);
	}

	/** Where the field `field` of `type`, a flat struct or a native record, lies. */
	static function fieldOffset(typer:ExpressionTyper, type:CompilerType, field:Null<String>, span:SourceSpan):Int {
		var layouts = typer.session.flatLayouts,
			flat = layouts.structLayout(type),
			native = layouts.nativeLayout(type);
		if (flat == null && native == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "offsetof requires a flat struct or native value record type", span);
		if (field == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "offsetof requires a field name", span);
		if (flat != null) {
			for (candidate in flat.fields)
				if (candidate.name == field)
					return candidate.offset;
		} else if (native != null)
			for (candidate in native.fields)
				if (candidate.name == field)
					return candidate.offset;
		throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
			'Record "${SemanticSignature.display(type)}" has no field "$field"', span));
	}

	/**
	 * Whether a layout query (`sizeof<T>()`, `alignof<T>()`, `offsetof`, `typeInfo<T>()`) is of a type parameter, whose layout is
	 * each specialization's: a body is typed with its type parameters as themselves only to be checked (a generic function or an
	 * abstract's member nothing calls) or for its signature, and no code comes from it, so the query gives a placeholder there
	 * and is checked in each specialization.
	 */
	static function deferredLayout(type:CompilerType):Bool
		return type.match(TTypeParameter(_, _));

	static function hasCRepresentation(declaration:compiler.syntax.Ast.AstClass):Bool {
		for (metadata in declaration.metadata)
			if (metadata.name == "repr" && metadata.arguments.length == 1)
				switch metadata.arguments[0] {
					case compiler.syntax.Ast.AstExpression.StringLiteral("C", _):
						return true;
					case _:
				}
		return false;
	}

	/** The type of `typeInfo<T>()`'s value, which the module that makes it declares. */
	static function typeInfoType(typer:ExpressionTyper, span:SourceSpan):CompilerType {
		if (typer.session.declarations.aliases.entry(StdlibNames.TYPE_INFO) == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "typeInfo requires the standard library", span);
		return typer.session.declarations.resolve(NamedType(StdlibNames.TYPE_INFO), span);
	}

	static function typeNativeTypeInfoId(typer:ExpressionTyper, resolved:CompilerType, span:SourceSpan):TypedExprId {
		var type = typeInfoType(typer, span);
		// A type parameter's descriptor is its representation's: the elaboration pass makes it (`layoutQuery`).
		if (deferredLayout(resolved))
			return typer.bodyTyper.activeBuilder.emitParameterOperationIds(LayoutQuery(TypeInfo, resolved, null), 0, 0,
				type, span);
		// The helper makes the descriptor; describing the type here checks it where it is asked for, and types the caller again
		// with an edit that changes the descriptor.
		requireNativeTypeDescriptor(typer, resolved, span);
		return typer.bodyTyper.activeBuilder.emitCallIds(TypeInfoGenerator.request(typer.session, resolved, span), 0, 0,
			type, span);
	}

	/** The descriptor `typeInfo` gives of `resolved`, an error at `span` when it has none. */
	static function requireNativeTypeDescriptor(typer:ExpressionTyper, resolved:CompilerType,
			span:SourceSpan):NativeTypeDescriptorData {
		var recordId = descriptorRecordId(typer, resolved);
		if (recordId == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'typeInfo requires a struct or legacy C value record, got "${SemanticSignature.display(resolved)}"',
				span));
		return buildNativeTypeDescriptor(typer, resolved)
			?? throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
			'Value "${recordId.name}" has no source declaration for typeInfo', span));
	}

	/**
	 * Descriptors for every source struct and legacy C record in this typed program, but not borrowed views: nothing can store
	 * one, so no schema describes one, and `std.bytes.BytesView` is loaded with `std.bytes.Bytes` whether a program uses it or not.
	 *
	 * Only a build writes them (`emitted`). An analysis describes each record all the same, for the errors that gives, but reads
	 * no doc comment, hashes nothing and gives none.
	 */
	static function nativeTypeDescriptors(typer:ExpressionTyper, emitted:Bool):Array<NativeTypeDescriptorData> {
		var session = typer.session;
		// A generic struct has no native layout to describe: it has one for each instantiation.
		var names = [
			for (name in session.classDecls.withoutReads().keys())
				if (isStructDeclaration(session.classDecls.get(name))
				&& session.classDecls.get(name).typeParameters.length == 0
				&& !hasMetadata(session.classDecls.get(name).metadata, compiler.types.analysis.BorrowedViews.METADATA))
				name
		];
		std.Comparison.sort(names);
		var descriptors:Array<NativeTypeDescriptorData> = [];
		typer.checksDescriptorsOnly = !emitted;
		for (name in names) {
			var declaration = session.classDecls.get(name),
				kind = hasCRepresentation(declaration) ? NominalKind.NativeValue : NominalKind.Class,
				descriptor = buildNativeTypeDescriptor(typer, TInstance(kind, DeclarationId.of(name), []));
			if (descriptor != null && emitted)
				descriptors.push(descriptor);
		}
		typer.checksDescriptorsOnly = false;
		return descriptors;
	}

	/** Type-checks declared annotations on struct declarations and stored fields and records their constant values. */
	static function prepareNativeTypeAnnotations(typer:ExpressionTyper, program:AstProgram,
			?semantic:compiler.semantic.SemanticProgram):Void {
		var session = typer.session;
		typer.typedAnnotationValues = [];
		if (semantic != null && semantic.hasNativeAnnotations == false)
			return;
		var structSchemas:Map<String, AstClass> = [],
			abstractSchemas:Map<String, AstAbstract> = [];
		for (declaration in program.classes)
			if (hasMetadata(declaration.metadata, "annotation")) {
				validateAnnotationMarker(declaration.metadata);
				if (declaration.isStruct != true)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:annotation requires a value struct declaration',
						declaration.span);
				if (declaration.methods.length != 0)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation struct "${declaration.name}" cannot declare methods', declaration.span);
				for (field in declaration.fields)
					if (field.isStatic || field.type == null)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation struct "${declaration.name}" requires explicitly typed instance fields',
							field.span);
				if (abstractSchemas.exists(declaration.name))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate annotation declaration "${declaration.name}"',
						declaration.span);
				structSchemas.set(declaration.name, declaration);
			}
		for (declaration in program.abstracts) {
			var metadata = declaration.metadata;
			if (declaration.values != null && metadata != null && hasMetadata(metadata, "annotation")) {
				if (structSchemas.exists(declaration.name))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate annotation declaration "${declaration.name}"',
						declaration.span);
				validateAnnotationMarker(metadata);
				var underlying = session.declarations.resolve(declaration.underlying, declaration.span);
				if (!isAnnotationScalar(underlying))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation enum abstract "${declaration.name}" must use a supported scalar representation',
						declaration.span);
				abstractSchemas.set(declaration.name, declaration);
			}
		}

		var annotationNames:Map<String, Bool> = [];
		var anyAnnotation = false;
		for (name in structSchemas.keys()) {
			annotationNames.set(name, true);
			anyAnnotation = true;
		}
		for (name in abstractSchemas.keys()) {
			annotationNames.set(name, true);
			anyAnnotation = true;
		}
		if (!anyAnnotation) {
			for (declaration in program.classes)
				if (isStructDeclaration(session.classDecls.get(declaration.name))) {
					if (declaration.metadata.length > 0)
						typeAnnotationUses(typer, declaration.metadata, declaration.name, annotationNames,
							structSchemas, abstractSchemas, null);
					for (field in declaration.fields)
						if (!field.isStatic && field.metadata.length > 0)
							typeAnnotationUses(typer, field.metadata, declaration.name + "." + field.name,
								annotationNames, structSchemas, abstractSchemas, null);
				}
			if (semantic != null)
				semantic.hasNativeAnnotations = false;
			return;
		}
		if (semantic != null)
			semantic.hasNativeAnnotations = true;
		for (name in structSchemas.keys()) {
			var schema = structSchemas.get(name);
			if (schema == null)
				continue;
			if (schema.typeParameters.length > 1)
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Annotation struct "$name" supports at most one type parameter', schema.span);
			var paramSubs:Null<Map<String, CompilerType>> = null;
			var typeParam:Null<String> = null;
			if (schema.typeParameters.length == 1) {
				typeParam = schema.typeParameters[0];
				paramSubs = [typeParam => TTypeParameter(DeclarationId.of(name), typeParam)];
			}
			for (field in schema.fields) {
				var fieldType = field.type;
				if (fieldType == null)
					throw new InternalError('Annotation field "$name.${field.name}" is missing a type');
				var expected = session.declarations.resolve(fieldType, field.span, paramSubs);
				if (!isAnnotationScalar(expected)
					&& !(typeParam != null && isAnnotationTypeParameter(expected, name, typeParam)))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation field "${name}.${field.name}" must use a supported scalar type',
						field.span);
				var fieldInit = field.initializer;
				if (fieldInit != null && (typeParam == null || !isAnnotationTypeParameter(expected, name, typeParam)))
					typeAnnotationArgument(typer, field.name, expected, fieldInit, {
						name: name,
						arguments: [],
						span: field.span
					});
			}
		}

		for (declaration in program.classes)
			if (isStructDeclaration(session.classDecls.get(declaration.name))) {
				typeAnnotationUses(typer, declaration.metadata, declaration.name, annotationNames, structSchemas,
					abstractSchemas, null);
				var declSubs:Null<Map<String, CompilerType>> = declaration.typeParameters.length == 0 ? null : [
					for (param in declaration.typeParameters)
						param => TTypeParameter(DeclarationId.of(declaration.name), param)
				];
				for (field in declaration.fields)
					if (!field.isStatic && field.metadata.length > 0) {
						var fieldType = field.type == null ? null : session.declarations.resolve(field.type,
							field.span, declSubs);
						typeAnnotationUses(typer, field.metadata, declaration.name + "." + field.name, annotationNames,
							structSchemas, abstractSchemas, fieldType);
					}
			}
	}

	static function typeAnnotationUses(typer:ExpressionTyper, metadata:Array<AstMetadata>, owner:String,
			annotationNames:Map<String, Bool>, structSchemas:Map<String, AstClass>,
			abstractSchemas:Map<String, AstAbstract>, targetFieldType:Null<CompilerType>):Void {
		var session = typer.session, bodyTyper = typer.bodyTyper;
		var seen:Map<String, Bool> = [];
		for (annotation in metadata) {
			if (annotation.name == "annotation" || isBuiltInMetadata(annotation.name))
				continue;
			// A struct may declare an annotation with the name of one of these, which is then both.
			if (!annotationNames.exists(annotation.name)
				&& (annotation.name == "name" || WireCodecGenerator.isConstraint(annotation.name)))
				continue;
			if (!annotationNames.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
					annotation.span);
			if (seen.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Annotation "${annotation.name}" is repeated on "$owner"',
					annotation.span);
			seen.set(annotation.name, true);
			var arguments:Array<NativeTypeAnnotationArgument> = [];
			var structSchema = structSchemas.get(annotation.name);
			if (structSchema != null) {
				var fields = [for (field in structSchema.fields) if (!field.isStatic) field],
					fieldsByName:Map<String, AstField> = [for (field in fields) field.name => field],
					argumentsByName:Map<String, AstExpression> = [],
					namedSeen = false,
					positionalCount = 0;
				for (argument in annotation.arguments) {
					var named = namedAnnotationArgument(argument);
					if (named != null) {
						namedSeen = true;
						if (!fieldsByName.exists(named.name))
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" has unknown named argument "${named.name}"',
								named.span);
						if (argumentsByName.exists(named.name))
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Duplicate named argument "${named.name}" for annotation "${annotation.name}"',
								named.span);
						argumentsByName.set(named.name, named.value);
					} else {
						if (namedSeen)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								"Positional annotation arguments cannot follow named arguments",
								annotation.span);
						if (positionalCount >= fields.length)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" expects ${fields.length} arguments, got ${annotation.arguments.length}',
								annotation.span);
						argumentsByName.set(fields[positionalCount].name, argument);
						positionalCount++;
					}
				}
				var typeSubs:Null<Map<String, CompilerType>> = null;
				if (structSchema.typeParameters.length == 1) {
					if (targetFieldType == null)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Generic annotation "${annotation.name}" can only be applied to a typed field',
							annotation.span);
					var substituted = switch targetFieldType {
						case TNullable(inner) if (isAnnotationScalar(inner)): inner;
						default: targetFieldType;
					};
					if (!isAnnotationScalar(substituted))
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Generic annotation "${annotation.name}" requires a scalar field type on "$owner"',
							annotation.span);
					typeSubs = [structSchema.typeParameters[0] => substituted];
				}
				for (index in 0...fields.length) {
					var field = fields[index],
						fieldType = field.type;
					if (fieldType == null)
						throw new InternalError('Annotation field "${annotation.name}.${field.name}" is missing a type');
					var expected = session.declarations.resolve(fieldType, field.span, typeSubs),
						expression = argumentsByName.get(field.name);
					if (expression == null)
						expression = field.initializer;
					if (expression == null) {
						if (!namedSeen && annotation.arguments.length < fields.length)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" expects ${fields.length} arguments, got ${annotation.arguments.length}',
								annotation.span);
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation "${annotation.name}" is missing required argument "${field.name}"',
							annotation.span);
					} else
						arguments.push(typeAnnotationArgument(typer, field.name, expected, expression, annotation));
				}
			} else {
				var schema = abstractSchemas.get(annotation.name);
				if (schema == null)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
						annotation.span);
				else {
					var expected = session.declarations.resolve(schema.underlying, schema.span);
					if (annotation.arguments.length != 1)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation "${annotation.name}" expects one argument, got ${annotation.arguments.length}',
							annotation.span);
					var nominal = TAbstract(DeclarationId.of(schema.name), [], expected),
						b = bodyTyper.pushBuilder(),
						value:NativeTypeAnnotationValue;
					try {
						var typedId = bodyTyper.coerceId(bodyTyper.typeExpressionId(annotation.arguments[0],
							new Scope(), nominal), nominal, 'annotation argument "value"',
							DiagnosticCode.ANNOTATION_OR_SCHEMA);
						value = annotationConstantId(b, typedId, annotation);
						bodyTyper.abortBuilder();
					} catch (error:Exception) {
						bodyTyper.abortBuilder();
						throw error;
					}
					arguments.push({
						name: "value",
						type: SemanticSignature.type(expected),
						value: value
					});
				}
			}
			typer.typedAnnotationValues.set(metadataKey(annotation), [{name: annotation.name, arguments: arguments}]);
		}
	}

	static function namedAnnotationArgument(expression:AstExpression):Null<{
		name:String,
		value:AstExpression,
		span:SourceSpan
	}> {
		return switch expression {
			case NamedArgument(assignedName, value, span): {
				name: assignedName,
				value: value,
				span: span
			};
			case AssignmentValue(compiler.syntax.Ast.AstStatement.Assignment(assignedName, value, _), span): {
				name: assignedName,
				value: value,
				span: span
			};
			case _: null;
		};
	}

	static function typeAnnotationArgument(typer:ExpressionTyper, name:String, expected:CompilerType,
			expression:AstExpression, annotation:AstMetadata):NativeTypeAnnotationArgument {
		var bodyTyper = typer.bodyTyper,
			b = bodyTyper.pushBuilder(),
			value:NativeTypeAnnotationValue;
		try {
			var typedId = bodyTyper.coerceId(bodyTyper.typeExpressionId(expression, new Scope(), expected), expected,
				'annotation argument "$name"', DiagnosticCode.ANNOTATION_OR_SCHEMA);
			value = annotationConstantId(b, typedId, annotation);
			bodyTyper.abortBuilder();
		} catch (error:Exception) {
			bodyTyper.abortBuilder();
			throw error;
		}
		return {name: name, type: SemanticSignature.type(expected), value: value};
	}

	static function annotationConstantId(b:TypedBodyBuilder, id:TypedExprId,
			annotation:AstMetadata):NativeTypeAnnotationValue
		return switch b.exprKindAt(id) {
			case KIntLiteral: IntValue(b.exprArg0At(id));
			case KFloatLiteral if (Math.isFinite(b.floatAt(b.exprArg0At(id)))): FloatValue(b.floatAt(b.exprArg0At(id)));
			case KStringLiteral: StringValue(b.stringAt(b.exprArg0At(id)));
			case KBoolLiteral: BoolValue(b.exprArg0At(id) != 0);
			case KNullLiteral: NullValue;
			case KNullableWrap | KAbiCast | KParameterConversion:
				annotationConstantId(b, b.exprArg0At(id), annotation);
			case KNegate:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KIntLiteral: IntValue(-b.exprArg0At(innerId));
					case KFloatLiteral if (Math.isFinite(b.floatAt(b.exprArg0At(innerId)))):
						FloatValue(-b.floatAt(b.exprArg0At(innerId)));
					case _: invalidAnnotationConstant(annotation);
				}
			case KIntToFloat:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KIntLiteral: FloatValue(b.exprArg0At(innerId));
					case KNegate:
						var negatedId = b.exprArg0At(innerId);
						switch b.exprKindAt(negatedId) {
							case KIntLiteral: FloatValue(-b.exprArg0At(negatedId));
							case _: invalidAnnotationConstant(annotation);
						}
					case _: invalidAnnotationConstant(annotation);
				}
			case KFloatToInt:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KFloatLiteral: IntValue(Math.trunc(b.floatAt(b.exprArg0At(innerId))));
					case _: invalidAnnotationConstant(annotation);
				}
			case _: invalidAnnotationConstant(annotation);
		};

	static function invalidAnnotationConstant(annotation:AstMetadata):NativeTypeAnnotationValue
		return throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
			"Annotation values must be compile-time scalar constants",
			annotation.span));

	static function typedMetadata(typer:ExpressionTyper, metadata:Array<AstMetadata>):Array<NativeTypeAnnotationData> {
		var session = typer.session;
		var result:Array<NativeTypeAnnotationData> = [];
		for (annotation in metadata) {
			if (annotation.name == "renamedFrom") {
				if (annotation.arguments.length != 1)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:renamedFrom requires exactly one string literal",
						annotation.span);
				var oldName = switch annotation.arguments[0] {
					case StringLiteral(value, _): value;
					case _: throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"@:renamedFrom requires exactly one string literal", annotation.span));
				};
				if (oldName.isEmpty())
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:renamedFrom cannot name an empty field",
						annotation.span);
				result.push({
					name: "renamedFrom",
					arguments: [{name: "value", type: "String", value: StringValue(oldName)}]
				});
				continue;
			}
			if (annotation.name == "rename") {
				if (annotation.arguments.length != 1)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:rename requires exactly one string literal",
						annotation.span);
				var renamed = switch annotation.arguments[0] {
					case StringLiteral(value, _): value;
					case _: throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"@:rename requires exactly one string literal", annotation.span));
				};
				result.push({
					name: "rename",
					arguments: [{name: "value", type: "String", value: StringValue(renamed)}]
				});
				continue;
			}
			var values = typer.typedAnnotationValues.get(metadataKey(annotation));
			if (values != null) {
				// The values were typed against the annotation's declaration (`prepareNativeTypeAnnotations`): using them reads it.
				var recorder = session.declarations.reads;
				if (recorder != null) {
					recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Members, annotation.name);
					var declaration = session.classDecls.entry(annotation.name);
					if (declaration != null)
						for (field in declaration.fields)
							if (field.initializer != null)
								recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Initializer,
									annotation.name + "." + field.name);
				}
				for (value in values)
					result.push(value);
			} else if (annotation.name == "name" && annotation.arguments.length == 1) {
				switch annotation.arguments[0] {
					case StringLiteral(value, _):
						result.push({
							name: "name",
							arguments: [{name: "value", type: "String", value: StringValue(value)}]
						});
					case _:
				}
			}
		}
		return result;
	}

	static function metadataKey(metadata:AstMetadata):String
		return metadata.span.file.path + ":" + metadata.span.start;

	static function hasMetadata(metadata:Array<AstMetadata>, name:String):Bool {
		for (annotation in metadata)
			if (annotation.name == name)
				return true;
		return false;
	}

	static function validateAnnotationMarker(metadata:Array<AstMetadata>):Void
		for (annotation in metadata)
			if (annotation.name == "annotation" && annotation.arguments.length != 0)
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:annotation does not accept arguments", annotation.span);

	static function isAnnotationScalar(type:CompilerType):Bool
		return switch type {
			case TInt | TFloat | TString | TBool: true;
			case TNullable(element): isAnnotationScalar(element);
			case TAbstract(_, _, representation): isAnnotationScalar(representation);
			case _: false;
		};

	static function isAnnotationTypeParameter(type:CompilerType, owner:String, param:String):Bool
		return switch type {
			case TTypeParameter(o, p) if (o.name == owner && p == param): true;
			case TNullable(inner): isAnnotationTypeParameter(inner, owner, param);
			default: false;
		};

	static function isBuiltInMetadata(name:String):Bool
		return switch name {
			case "access" | "allow" | "annotation" | "arrayAccess" | "assertLayout" | "borrowed" | "borrowedView"
				| "cNative"
				| "escaping" | "expose"
				| "flat"
				| "forward" | "from" | "hiddenUnless" | "hlNative" | "hlType" | "id" | "isVar" | "keep" | "nonBlocking"
				| "metadata"
				| "noCompletion" | "noGc" | "noInline" | "nullSafety" | "omitNull" | "op" | "optional" | "portable"
				| "privateAccess"
				| "pure"
				| "rename" | "renamedFrom" | "repr" | "value" | "wire": true;
			case _: false;
		};

	static function buildNativeTypeDescriptor(typer:ExpressionTyper,
			resolved:CompilerType):Null<NativeTypeDescriptorData> {
		var id = descriptorRecordId(typer, resolved);
		if (id == null)
			return null;
		var name = id.name, declaration = typer.session.classDecls.getById(id.symbol);
		if (declaration == null)
			return null;
		var root = descriptorNode(typer, name, resolved, null, [for (metadata in declaration.metadata) metadata.name],
			typedMetadata(typer, declaration.metadata), []),
			identity = SemanticSignature.type(resolved),
			sourceKind = descriptorSourceKind(declaration),
			interfaces = descriptorInterfaces(typer, resolved);
		return {
			version: NativeTypeDescriptor.VERSION,
			name: root.name,
			type: root.type,
			sourceKind: sourceKind,
			interfaces: interfaces,
			flat: root.flat,
			portable: root.portable,
			size: root.size,
			alignment: root.alignment,
			annotations: root.annotations,
			annotationValues: root.annotationValues,
			fields: root.fields,
			arguments: root.arguments,
			hash: typer.checksDescriptorsOnly
				? "" : NativeTypeDescriptor.contentHash(identity, name, root.type, sourceKind,
				interfaces, root.flat, root.portable, root.size, root.alignment, root.annotations,
				root.annotationValues,
				root.fields, root.arguments)
		};
	}

	static function descriptorSourceKind(declaration:AstClass):String
		return if (declaration.isStruct == true) "struct" else if (hasCRepresentation(declaration)) "native-value"
			else "class";

	static function descriptorInterfaces(typer:ExpressionTyper, type:CompilerType):Array<String> {
		var unique:Map<String, Bool> = [], values:Array<String> = [];
		for (interfaceType in typer.session.declarations.inheritance.inheritedInterfaces(type)) {
			var identity = SemanticSignature.type(interfaceType);
			if (!unique.exists(identity)) {
				unique.set(identity, true);
				values.push(identity);
			}
		}
		std.Comparison.sort(values);
		return values;
	}

	static function comments(typer:ExpressionTyper):DeclarationComments {
		var cached = typer.declarationComments;
		if (cached == null)
			typer.declarationComments = cached = new DeclarationComments(typer.session.env.written);
		return cached;
	}

	/** The prose of the doc comment `comment` gives, of a declaration at `span`; none is looked for in a check. */
	static function descriptorDoc(typer:ExpressionTyper, comment:() -> Documentation, span:SourceSpan):Null<String> {
		var reads = typer.session.declarations.reads;
		if (reads != null && span.file.origin.byteLength > 0)
			reads.read(compiler.semantic.DeclarationFacts.FactAspect.Snapshot, span.file.path);
		if (typer.checksDescriptorsOnly)
			return null;
		var prose = DeclarationComments.prose(comment());
		return prose.isEmpty() ? null : prose;
	}

	static function descriptorEnumValues(typer:ExpressionTyper, type:CompilerType):Null<Array<String>> {
		switch type {
			case TAbstract(_, _, _):
				if (!TypeRelations.abstractRepresentation(type).match(TString))
					return null;
				var closed = typer.bodyTyper.closedEnumAbstractValues(type);
				if (closed == null || closed.length == 0)
					return null;
				var values:Array<String> = [];
				for (entry in closed) {
					if (!entry.key.startsWith("string:"))
						return null;
					var raw = entry.key.removePrefix("string:");
					if (values.indexOf(raw) < 0)
						values.push(raw);
				}
				return values.length == 0 ? null : values;
			default:
				return null;
		}
	}

	static function descriptorNode(typer:ExpressionTyper, fieldName:String, type:CompilerType, offset:Null<Int>,
			annotations:Array<String>, annotationValues:Array<NativeTypeAnnotationData>, visiting:Array<String>,
			defaultValue:Null<NativeTypeDescriptorDefault> = null, doc:Null<String> = null,
			hasDefault:Bool = false):NativeTypeDescriptorField {
		var session = typer.session,
			id = descriptorRecordId(typer, type),
			record = id == null ? null : descriptorRecordType(type),
			declaration = id == null ? null : session.classDecls.getById(id.symbol),
			generic = declaration != null && declaration.typeParameters.length > 0,
			// An anonymous structure is a record too, one for each shape: its name spells the fields it has.
			structure = descriptorStructure(type),
			// A generic struct is a record of its own for each instantiation.
			name = id != null ? (generic && record != null ? SemanticSignature.type(record) : id.name)
				: structure?.name,
			recursive = name != null && visiting.indexOf(name) >= 0,
			facts = StructProperties.evaluate(session.declarations, type),
			layout = facts.flat ? session.flatLayouts.layout(type) : null,
			// A generic struct is described by its fields when it is flat, by its type and arguments alone otherwise: it may then hold
			// ever larger instances of itself.
			described = structure != null || (declaration != null && record != null
				&& (!generic || StructProperties.evaluate(session.declarations, record).flat)),
			nested = recursive || name == null || !described ? [] : structure != null
				? descriptorStructureFields(typer, name, structure.fields, visiting)
				: declaration == null || record == null
				? [] : descriptorFields(typer, record, name, declaration, visiting),
			arguments = descriptorArguments(typer, type, visiting),
			directId = directDescriptorRecordId(typer, type),
			directDeclaration = directId == null ? null : session.classDecls.getById(directId.symbol),
			recordAnnotations = directDeclaration == null ? null : [
				for (metadata in directDeclaration.metadata)
					metadata.name
			],
			recordAnnotationValues = directDeclaration == null ? null : typedMetadata(typer,
				directDeclaration.metadata),
			recordDoc = if (directDeclaration == null) null else {
				final decl = directDeclaration;
				descriptorDoc(typer, () -> comments(typer).ofType(decl.name, decl.span, decl.metadata), decl.span);
			};
		return {
			name: fieldName,
			type: SemanticSignature.type(type),
			flat: facts.flat,
			portable: facts.portable,
			size: layout == null ? null : layout.size,
			alignment: layout == null ? null : layout.align,
			offset: offset,
			defaultValue: defaultValue,
			computedDefault: hasDefault && defaultValue == null,
			annotations: annotations,
			annotationValues: annotationValues,
			fields: nested,
			arguments: arguments,
			recursive: recursive,
			quantity: AbstractUnits.quantityDescriptor(session, typer.bodyTyper, type),
			enumValues: descriptorEnumValues(typer, type),
			doc: doc,
			record: described ? name : null,
			recordAnnotations: recordAnnotations,
			recordAnnotationValues: recordAnnotationValues,
			recordDoc: recordDoc
		};
	}

	/** The fields of `record`, an instance of `declaration` known to `visiting` as `key`. */
	static function descriptorFields(typer:ExpressionTyper, record:CompilerType, key:String, declaration:AstClass,
			visiting:Array<String>):Array<NativeTypeDescriptorField> {
		var session = typer.session,
			name = declaration.name,
			native = session.flatLayouts.nativeLayout(record),
			flat = native == null ? session.flatLayouts.structLayout(record) : null,
			offsets:Map<String, Int> = [];
		if (native != null)
			for (field in native.fields)
				offsets.set(field.name, field.offset);
		if (flat != null)
			for (field in flat.fields)
				offsets.set(field.name, field.offset);
		var nestedVisiting = visiting.concat([key]),
			fields:Array<NativeTypeDescriptorField> = [];
		for (field in declaration.fields)
			if (!field.isStatic && descriptorFieldHasStorage(field) && field.type != null) {
				var fieldType = declaration.typeParameters.length > 0 ? session.representation.resolveField(record,
					field.name, field.span).semantic : session.declarations.resolve(field.type, field.span,
					session.currentContext.typeSubstitutions),
					fieldAnnotations = [for (metadata in field.metadata) metadata.name],
					defaultValue = descriptorDefaultValue(typer, name, field.name, fieldType, field.initializer,
						field.span),
					fieldDoc = descriptorDoc(typer,
						() -> comments(typer).ofMember(name, field.name, field.span, field.metadata), field.span);
				fields.push(descriptorNode(typer, field.name, fieldType, offsets.get(field.name), fieldAnnotations,
					typedMetadata(typer, field.metadata), nestedVisiting, defaultValue, fieldDoc,
					field.initializer != null));
			}
		return fields;
	}

	/** The anonymous structure `type` is or holds, through `Null` and abstracts; null for another type. */
	static function descriptorStructure(type:CompilerType):Null<{name:String, fields:Array<AnonymousField>}>
		return switch descriptorRecordType(type) {
			case TAnonymous(name, fields): {name: name, fields: fields};
			case _: null;
		};

	/** The fields of the anonymous structure known to `visiting` as `key`: its type alone, with no offsets, defaults or metadata. */
	static function descriptorStructureFields(typer:ExpressionTyper, key:String, fields:Array<AnonymousField>,
			visiting:Array<String>):Array<NativeTypeDescriptorField> {
		var nestedVisiting = visiting.concat([key]);
		return [for (field in fields) descriptorNode(typer, field.name, field.type, null, [], [], nestedVisiting)];
	}

	static function descriptorDefaultValue(typer:ExpressionTyper, owner:String, fieldName:String, type:CompilerType,
			initializer:Null<AstExpression>, span:SourceSpan):Null<NativeTypeDescriptorDefault> {
		if (initializer == null)
			return null;
		// The descriptor holds the default: the unit asking for it reads the field's initializer.
		var recorder = typer.session.declarations.reads;
		if (recorder != null)
			recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Initializer, owner + "." + fieldName);
		var value = descriptorDefaultConstant(typer, type, initializer);
		// A default that is not constant runs in the struct's memberwise initializer, so the descriptor only says there is one; a
		// literal it cannot hold is an error.
		if (value == null && !isLiteralDefault(initializer))
			return null;
		if (value == null) {
			var reason = switch initializer {
				case NullLiteral(_) if (!isNullableDefaultType(type))
					: "null requires an explicitly nullable field type";
				case _:
					var nativeInteger = switch type {
						case TNativeScalar(name): {name: name};
						case _: null;
					};
					var integer = integerDefaultLiteral(initializer);
					if (nativeInteger != null
						&& integer != null
						&& !NativeTypeDescriptor.integerDefaultFits('native-scalar:${nativeInteger.name}',
						integer)) 'integer literal $integer is outside the range of native scalar ${nativeInteger.name}'
					else "only scalar literal defaults are supported; executable and computed defaults are unsupported";
			};
			throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Native descriptor field "$owner.$fieldName" has an unsupported default: $reason', span));
		}
		var valueType = switch value {
			case IntValue(_): "Int";
			case FloatValue(_): "Float";
			case StringValue(_): "String";
			case BoolValue(_): "Bool";
			case NullValue: "Null";
		};
		return {type: valueType, value: value};
	}

	static function descriptorDefaultConstant(typer:ExpressionTyper, type:CompilerType,
			initializer:AstExpression):Null<NativeTypeAnnotationValue>
		return switch type {
			case TNullable(element):
				switch initializer {
					case NullLiteral(_): NullValue;
					case _: descriptorDefaultConstant(typer, element, initializer);
				};
			case TAbstract(_, _, representation):
				switch initializer {
					case QuantityLiteral(spelling, suffix, span):
						var resolved = AbstractUnits.resolveQuantityLiteral(typer.session, typer.bodyTyper, spelling,
							suffix, type, span);
						TypeRelations.equals(resolved.type, type) ? FloatValue(resolved.value) : null;
					case Negate(QuantityLiteral(spelling, suffix, span), _):
						var resolved = AbstractUnits.resolveQuantityLiteral(typer.session, typer.bodyTyper, spelling,
							suffix, type, span);
						TypeRelations.equals(resolved.type, type) ? FloatValue(-resolved.value) : null;
					case _: descriptorDefaultConstant(typer, representation, initializer);
				};
			case TNativeScalar("f32"):
				var value = floatDefaultLiteral(initializer);
				if (value == null) null;
				else {
					var rounded = NativeTypeDescriptor.float32DefaultValue(value);
					if (rounded == null)
						null
							else FloatValue(cast rounded);
				};
			case TNativeScalar(name): var integer = integerDefaultLiteral(initializer);
				(integer == null || !NativeTypeDescriptor.integerDefaultFits('native-scalar:$name',
					integer)) ? null : IntValue(integer);
			case TInt:
				switch ConstantDefaults.fold(initializer) {
					case IntValue(value): IntValue(value);
					case _: null;
				};
			case TFloat:
				switch ConstantDefaults.fold(initializer) {
					case IntValue(value): FloatValue(value);
					case FloatValue(value) if (Math.isFinite(value)): FloatValue(value);
					case _: null;
				};
			case TString:
				switch ConstantDefaults.fold(initializer) {
					case StringValue(value): StringValue(value);
					case _: null;
				};
			case TBool:
				switch ConstantDefaults.fold(initializer) {
					case BoolValue(value): BoolValue(value);
					case _: null;
				};
			case _: null;
		};

	static function floatDefaultLiteral(initializer:AstExpression):Null<Float>
		return switch initializer {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case FloatLiteral(value, _): value;
			case Negate(IntegerLiteral(value, _) | HexBitsLiteral(value, _), _): -value;
			case Negate(FloatLiteral(value, _), _): -value;
			case _: null;
		};

	static function integerDefaultLiteral(initializer:AstExpression):Null<Int>
		return switch initializer {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case Negate(IntegerLiteral(value, _) | HexBitsLiteral(value, _), _): -value;
			case _: null;
		};

	static function isLiteralDefault(initializer:AstExpression):Bool
		return switch initializer {
			case NullLiteral(_) | BoolLiteral(_, _) | StringLiteral(_, _) | QuantityLiteral(_, _, _)
				| Negate(QuantityLiteral(_, _, _), _): true;
			case _: floatDefaultLiteral(initializer) != null;
		};

	static function isNullableDefaultType(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			case TAbstract(_, _, representation): isNullableDefaultType(representation);
			case _: false;
		};

	static function descriptorArguments(typer:ExpressionTyper, type:CompilerType,
			visiting:Array<String>):Array<NativeTypeDescriptorField> {
		var session = typer.session;
		var arguments:Array<{name:String, type:CompilerType}> = switch type {
			case TNullable(element) | TArray(element) | TIterator(element): [{name: "element", type: element}];
			case TMap(key, value): [{name: "key", type: key}, {name: "value", type: value}];
			case TFunction(parameters, result, _):
				[for (index in 0...parameters.length)
					{
						name: 'parameter$index', type: parameters[index]
					}].concat([{
						name: "result",
						type: result
					}]);
			case TAbstract(_, parameters, representation):
				var values = [for (index in 0...parameters.length)
					{
						name: 'argument$index', type: parameters[index]
					}];
				if (parameters.length == 0 && SemanticSignature.type(representation) != SemanticSignature.type(type))
					values.push({name: "representation", type: representation});
				values;
			case TInstance(_, _, parameters): [for (index in 0...parameters.length)
				{
					name: 'argument$index', type: parameters[index]
				}];
			case _: [];
		};
		return [for (argument in arguments) {
			var argId = directDescriptorRecordId(typer, argument.type),
				argDecl = argId == null ? null : session.classDecls.getById(argId.symbol),
				argAnnotations = argDecl == null ? [] : [for (metadata in argDecl.metadata) metadata.name],
				argAnnotationValues = argDecl == null ? [] : typedMetadata(typer, argDecl.metadata),
				argDoc = if (argDecl == null) null else {
					final decl = argDecl;
					descriptorDoc(typer, () -> comments(typer).ofType(decl.name, decl.span, decl.metadata), decl.span);
				};
			descriptorNode(typer, argument.name, argument.type, null, argAnnotations, argAnnotationValues, visiting,
				null, argDoc);
		}];
	}

	static function directDescriptorRecordId(typer:ExpressionTyper, type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.NativeValue, name, _): name;
			case TInstance(NominalKind.Class, name,
				_) if (isStructDeclaration(typer.session.classDecls.headerById(name.symbol))): name;
			case _: null;
		};

	/** The record `type` is or holds: a struct or native record itself, through `Null` and abstracts. */
	static function descriptorRecordType(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): descriptorRecordType(element);
			case TAbstract(_, _, representation): descriptorRecordType(representation);
			case _: type;
		};

	static function descriptorRecordId(typer:ExpressionTyper, type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.NativeValue, name, _): name;
			case TInstance(NominalKind.Class, name,
				_) if (isStructDeclaration(typer.session.classDecls.headerById(name.symbol))): name;
			case TNullable(element): descriptorRecordId(typer, element);
			case TAbstract(_, _, representation): descriptorRecordId(typer, representation);
			case _: null;
		};

	static function isStructDeclaration(declaration:Null<compiler.syntax.Ast.AstClass>):Bool
		return declaration != null && (declaration.isStruct == true || hasCRepresentation(declaration));

	static function descriptorFieldHasStorage(field:compiler.syntax.Ast.AstField):Bool {
		if (descriptorHasDirectAccess(field.readAccess) || descriptorHasDirectAccess(field.writeAccess))
			return true;
		for (metadata in field.metadata)
			if (metadata.name == "isVar")
				return true;
		return false;
	}

	static function descriptorHasDirectAccess(access:Null<compiler.syntax.Ast.AstFieldAccess>):Bool
		return switch access {
			case compiler.syntax.Ast.AstFieldAccess.GetAccess | compiler.syntax.Ast.AstFieldAccess.SetAccess
				| compiler.syntax.Ast.AstFieldAccess.NeverAccess: false;
			case _: true;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
