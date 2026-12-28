package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.HxonEmbed;
import compiler.core.HxonEmbed.HxonConstant;
import compiler.core.HxonEmbed.HxonConstantField;
import compiler.core.HxonEmbed.HxonValue;
import compiler.core.HxonParser.HxonBlock;
import compiler.core.QualifiedName;
import compiler.core.Source.SourceSpan;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.ImplicitConstructors;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Monomorphs;
import compiler.types.NativeTypeDescriptor;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationArgument;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.calls.CallResolver;
import compiler.types.typing.calls.ConstructionCalls;
import haxe.Int64;

private typedef FieldConstraints = {
	final ?choices:Array<String>;
	final ?min:Float;
	final ?max:Float;
	final ?quantityDimension:String;
	final ?referenceKind:String;
}

private typedef TargetField = {
	final name:String;
	final externalName:String;
	final type:CompilerType;
	final optional:Bool;
	final isHeader:Bool;
	final isChildBlock:Bool;
	final initializer:Null<AstExpression>;
	final span:SourceSpan;
	final constraints:FieldConstraints;
}

/**
 * Lowers `Embed.hxon<T>("path.hxon")` and type-inferred `final x:T = Embed.hxon("path.hxon")` directly to typed constant
 * expressions (struct constructors, anonymous object literals, array literals, primitives, enum literals). Validates the
 * document against `T` and its schema annotations (`@:Block`, `@:Labels`, `BlockHeader`, `@:rename`, `@:Choice`, `@:Range`,
 * `@:Quantity`, `@:Reference`, optional/`Null<T>`/default fields, `enum:String` / `enum abstract`) with exact `file:line:col`
 * diagnostics. Zero runtime HXON parsing and zero raw `.hxon` text remains in typed output.
 */
class HxonTyper {
	static final NO_CONSTRAINTS:FieldConstraints = {};

	public static function typeId(calls:CallResolver, session:TypingSession, bodyTyper:BodyTyping,
			arguments:AstExprList, span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var written:Map<String, CompilerType> = [];
		var hasExplicit = calls.callArguments.bindTypeArguments("Embed.hxon", ["T"], written, span);
		var rawTarget:Null<CompilerType> = hasExplicit ? written.get("T") : expectedType;
		var targetType:Null<CompilerType> = rawTarget == null ? null : Monomorphs.follow(rawTarget);
		if (targetType == null || targetType.match(TMonomorph(_)) || targetType.match(TNull)
			|| targetType.match(TDynamic))
			throw error(DiagnosticCode.TYPE_CONSTRAINT,
				'Embed.hxon needs a target type: write Embed.hxon<T>("path.hxon") or give the destination a type',
				span);
		var document = loadFromArguments(arguments, span);
		var context = new HxonTyper(session, bodyTyper, document, span);
		var isNullableTarget = targetType.match(TNullable(_));
		var innerTarget = switch targetType {
			case TNullable(inner): Monomorphs.follow(inner);
			default: targetType;
		};
		var lowered = context.lowerRoot(innerTarget);
		if (isNullableTarget)
			return context.wrapNullable(lowered, targetType, span);
		return lowered;
	}

	/** Reconstructs the `HxonEmbed` document from the `(name, text)` string-literal argument pairs emitted by `Parser`. */
	static function loadFromArguments(arguments:AstExprList, span:SourceSpan):HxonEmbed {
		if (arguments.length < 2 || (arguments.length & 1) != 0)
			throw error(DiagnosticCode.CALL_FORM, "Invalid compiler-generated Embed.hxon payload", span);
		var files:Map<String, String> = [];
		var mainName = "";
		var index = 0;
		while (index < arguments.length) {
			var name = stringLiteralArg(arguments.syntax(index), span);
			var text = stringLiteralArg(arguments.syntax(index + 1), span);
			if (index == 0)
				mainName = name;
			files.set(name, text);
			index += 2;
		}
		return HxonEmbed.load(mainName, span, (path, at) -> {
			var content = files.get(path);
			if (content == null)
				throw error(DiagnosticCode.SYNTAX_ERROR, 'Could not read embedded text "$path"', at);
			return content;
		});
	}

	static function stringLiteralArg(expr:AstExpression, span:SourceSpan):String
		return switch expr {
			case StringLiteral(value, _): value;
			default: throw error(DiagnosticCode.CALL_FORM, "Invalid compiler-generated Embed.hxon payload", span);
		};

	final session:TypingSession;
	final bodyTyper:BodyTyping;
	final document:HxonEmbed;
	final site:SourceSpan;
	final emptyScope:Scope = new Scope(null);
	final anonymousTypes:AnonymousTypeRegistry;

	function new(session:TypingSession, bodyTyper:BodyTyping, document:HxonEmbed, site:SourceSpan) {
		this.session = session;
		this.bodyTyper = bodyTyper;
		this.document = document;
		this.site = site;
		this.anonymousTypes = new AnonymousTypeRegistry(session);
	}

	function lowerRoot(targetType:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return switch targetType {
			case TArray(elem):
				var elemType = Monomorphs.follow(elem);
				var items:Array<TypedExprId> = [
					for (root in document.roots)
						lowerBlock(root, elemType, NO_CONSTRAINTS)
				];
				var start = items.length == 0 ? 0 : b.commitExprIds(items);
				b.emitArrayLiteralIds(start, items.length, targetType, site);
			case TInstance(NominalKind.Class, _, _) | TAnonymous(_, _):
				if (document.roots.length != 1) {
					var at = document.roots.length > 1 ? HxonEmbed.kindSpan(document.roots[1]) : site;
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Expected a single root block for "${SemanticSignature.display(targetType)}", found ${document.roots.length}',
						at);
				}
				lowerBlock(document.roots[0], targetType, NO_CONSTRAINTS);
			default:
				throw error(DiagnosticCode.TYPE_CONSTRAINT,
					'Embed.hxon target type "${SemanticSignature.display(targetType)}" must be a struct, class, record/typedef, or Array of them',
					site);
		};
	}

	function lowerBlock(block:HxonBlock, targetType:CompilerType, _constraints:FieldConstraints):TypedExprId {
		var resolved = resolveTargetShape(targetType, HxonEmbed.kindSpan(block));
		var blockSpan = HxonEmbed.kindSpan(block);
		if (resolved.expectedKind != null && block.kind != resolved.expectedKind)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Expected block "${resolved.expectedKind}", found "${block.kind}"', blockSpan);
		if (resolved.expectedLabels != null && block.labels.length != resolved.expectedLabels)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Block "${block.kind}" expects ${resolved.expectedLabels} label${resolved.expectedLabels == 1 ? "" : "s"}, found ${block.labels.length}',
				blockSpan);

		var fieldByExternal:Map<String, TargetField> = [];
		var childByExternal:Map<String, TargetField> = [];
		for (field in resolved.fields) {
			if (field.isHeader)
				continue;
			if (field.isChildBlock) {
				if (childByExternal.exists(field.externalName) || fieldByExternal.exists(field.externalName))
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Duplicate member "${field.externalName}" on "${resolved.displayName}"', field.span);
				childByExternal.set(field.externalName, field);
			} else {
				if (fieldByExternal.exists(field.externalName) || childByExternal.exists(field.externalName))
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Duplicate field "${field.externalName}" on "${resolved.displayName}"', field.span);
				fieldByExternal.set(field.externalName, field);
			}
		}

		// Index authored fields and reject unknown ones.
		var authoredFields:Map<String, compiler.core.HxonParser.HxonField> = [];
		for (field in block.fields) {
			if (!fieldByExternal.exists(field.name))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Unknown field "${field.name}" in block "${block.kind}"',
					block.file.span(field.start, field.start + field.name.length));
			authoredFields.set(field.name, field);
		}

		// Index authored child blocks and reject unknown ones.
		var authoredChildren:Map<String, Array<HxonBlock>> = [];
		for (child in block.children) {
			if (!childByExternal.exists(child.kind))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Unknown child block "${child.kind}" in block "${block.kind}"', HxonEmbed.kindSpan(child));
			var bucket = authoredChildren.get(child.kind);
			if (bucket == null) {
				bucket = [];
				authoredChildren.set(child.kind, bucket);
			}
			bucket.push(child);
		}

		var b = bodyTyper.activeBuilder;
		var values:Array<TypedExprId> = [];
		var fieldNames:Array<String> = [];
		for (field in resolved.fields) {
			fieldNames.push(field.name);
			var valueId:TypedExprId;
			if (field.isHeader) {
				valueId = emitBlockHeader(block, field.type, blockSpan);
			} else if (field.isChildBlock) {
				var children = authoredChildren.get(field.externalName);
				var elemType = switch Monomorphs.follow(field.type) {
					case TArray(elem): Monomorphs.follow(elem);
					case other: other;
				};
				if (children == null || children.length == 0) {
					if (field.initializer != null)
						valueId = emitDefaultInitializer(resolved.ownerName, field, blockSpan);
					else
						valueId = b.emitArrayLiteralIds(0, 0, field.type, blockSpan);
				} else {
					var childIds:Array<TypedExprId> = [
						for (child in children)
							lowerBlock(child, elemType, field.constraints)
					];
					var start = b.commitExprIds(childIds);
					valueId = b.emitArrayLiteralIds(start, childIds.length, field.type, blockSpan);
				}
			} else {
				var authored = authoredFields.get(field.externalName);
				if (authored != null) {
					var constant = document.evaluate(authored.value, block.file, HxonEmbed.siUnit);
					valueId = lowerConstant(constant, field.type, field.constraints,
						'${block.kind}.${field.externalName}');
				} else if (field.initializer != null) {
					valueId = emitDefaultInitializer(resolved.ownerName, field, blockSpan);
				} else if (field.optional || Monomorphs.follow(field.type).match(TNullable(_))) {
					valueId = emitNull(field.type, blockSpan);
				} else {
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Missing required field "${field.externalName}" in block "${block.kind}"', blockSpan);
				}
			}
			values.push(valueId);
		}
		return emitRecordValue(resolved, targetType, fieldNames, values, blockSpan);
	}

	function lowerRecord(fields:Array<HxonConstantField>, targetType:CompilerType, at:SourceSpan,
			contextName:String):TypedExprId {
		var resolved = resolveTargetShape(targetType, at);
		var fieldByExternal:Map<String, TargetField> = [];
		for (field in resolved.fields) {
			if (field.isHeader)
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Block type "${resolved.displayName}" requires a block, not an inline record', at);
			if (fieldByExternal.exists(field.externalName))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Duplicate field "${field.externalName}" on "${resolved.displayName}"', field.span);
			fieldByExternal.set(field.externalName, field);
		}
		var authoredFields:Map<String, HxonConstantField> = [];
		for (field in fields) {
			if (!fieldByExternal.exists(field.name))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Unknown field "${field.name}" in record for "$contextName"',
					spanOfConstant(fields[0].constant, field.start, field.start + field.name.length));
			authoredFields.set(field.name, field);
		}
		var values:Array<TypedExprId> = [];
		var fieldNames:Array<String> = [];
		for (field in resolved.fields) {
			fieldNames.push(field.name);
			var authored = authoredFields.get(field.externalName);
			var valueId:TypedExprId;
			if (authored != null) {
				valueId = lowerConstant(authored.constant, field.type, field.constraints,
					'$contextName.${field.externalName}');
			} else if (field.initializer != null) {
				valueId = emitDefaultInitializer(resolved.ownerName, field, at);
			} else if (field.optional || Monomorphs.follow(field.type).match(TNullable(_))) {
				valueId = emitNull(field.type, at);
			} else {
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Missing required field "${field.externalName}" in record for "$contextName"', at);
			}
			values.push(valueId);
		}
		return emitRecordValue(resolved, targetType, fieldNames, values, at);
	}

	function emitRecordValue(resolved:TargetShape, targetType:CompilerType, fieldNames:Array<String>,
			values:Array<TypedExprId>, at:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (resolved.isAnonymous) {
			anonymousTypes.register(targetType);
			var start = values.length == 0 ? 0 : b.commitExprIds(values);
			return b.emitObjectLiteralIds(resolved.ownerName, fieldNames, start, false, targetType, at);
		}
		var start = values.length == 0 ? 0 : b.commitExprIds(values);
		return b.emitNewIds(resolved.ownerName, resolved.hasRuntimeConstructor, start, values.length, targetType, at);
	}

	function emitBlockHeader(block:HxonBlock, headerType:CompilerType, at:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var headerName = switch Monomorphs.follow(headerType) {
			case TInstance(NominalKind.Class, id, _): id.name;
			default: throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Expected BlockHeader struct type for header field, found "${SemanticSignature.display(headerType)}"',
				at);
		};
		var decl = session.classDecls.header(headerName);
		var constructor = session.signatureOf(headerName + ".new");
		var hasRuntimeCtor = ConstructionCalls.hasRuntimeConstructor(constructor != null, decl);
		var kindId = b.emitStringLiteral(block.kind, TString, at);
		var labelIds:Array<TypedExprId> = [
			for (label in block.labels)
				b.emitStringLiteral(label, TString, at)
		];
		var labelsStart = labelIds.length == 0 ? 0 : b.commitExprIds(labelIds);
		var labelsId = b.emitArrayLiteralIds(labelsStart, labelIds.length, TArray(TString), at);
		var idId = block.id == null
			? emitNull(TNullable(TString), at)
			: wrapNullable(b.emitStringLiteral(block.id, TString, at), TNullable(TString), at);
		var argsStart = b.commitExprIds([kindId, labelsId, idId]);
		return b.emitNewIds(headerName, hasRuntimeCtor, argsStart, 3, headerType, at);
	}

	function emitDefaultInitializer(ownerName:String, field:TargetField, at:SourceSpan):TypedExprId {
		var recorder = session.declarations.reads;
		if (recorder != null && ownerName.length > 0)
			recorder.read(FactAspect.Initializer, ownerName + "." + field.name);
		var init = field.initializer;
		if (init == null)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Missing default initializer for "${field.externalName}"', at);
		var exprId = bodyTyper.typeExpressionId(init, emptyScope, field.type);
		return bodyTyper.coerceId(exprId, field.type, 'default value of "${field.externalName}"',
			DiagnosticCode.ASSIGNMENT_OR_BINDING);
	}

	function lowerConstant(constant:HxonConstant, targetType:CompilerType, constraints:FieldConstraints,
			contextName:String):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var at = constant.file.span(constant.start, constant.end);
		var type = Monomorphs.follow(targetType);
		switch type {
			case TNullable(element):
				if (constant.value.match(Nil))
					return emitNull(type, at);
				return wrapNullable(lowerConstant(constant, element, constraints, contextName), type, at);
			case TBool:
				return switch constant.value {
					case Boolean(flag): b.emitBoolLiteral(flag, TBool, at);
					case other: throw mismatch(contextName, "a boolean", other, at);
				};
			case TString:
				return switch constant.value {
					case Text(text):
						checkChoices(text, constraints.choices, contextName, at);
						checkReference(text, constraints.referenceKind, contextName, at);
						b.emitStringLiteral(text, TString, at);
					case other: throw mismatch(contextName, "text", other, at);
				};
			case TInt:
				return lowerInteger(constant, type, -2147483648.0, 2147483647.0, constraints, contextName, at);
			case TNativeScalar("i8"):
				return lowerInteger(constant, type, -128.0, 127.0, constraints, contextName, at);
			case TNativeScalar("u8"):
				return lowerInteger(constant, type, 0.0, 255.0, constraints, contextName, at);
			case TNativeScalar("i16"):
				return lowerInteger(constant, type, -32768.0, 32767.0, constraints, contextName, at);
			case TNativeScalar("u16"):
				return lowerInteger(constant, type, 0.0, 65535.0, constraints, contextName, at);
			case TNativeScalar("i32"):
				return lowerInteger(constant, type, -2147483648.0, 2147483647.0, constraints, contextName, at);
			case TNativeScalar("u32"):
				return lowerInteger(constant, type, 0.0, 4294967295.0, constraints, contextName, at);
			case TInt64:
				return switch constant.value {
					case Number(amount, ""):
						if (!Math.isFinite(amount) || Math.floor(amount) != amount
							|| amount < -9007199254740991.0 || amount > 9007199254740991.0)
							throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Expected an Int64 value for "$contextName", found $amount', at);
						checkRange(amount, constraints, contextName, at);
						var value = Int64.fromFloat(amount);
						b.emitInt64Literal(value.high, value.low, TInt64, at);
					case other: throw mismatch(contextName, "an Int64", other, at);
				};
			case TFloat | TNativeScalar("f32"):
				return switch constant.value {
					case Number(amount, dimension):
						var expectedDim = constraints.quantityDimension;
						if (expectedDim != null) {
							if (dimension == "")
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Expected a quantity of $expectedDim for "$contextName", found a plain number',
									at);
							if (dimension != expectedDim)
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Quantity dimension mismatch for "$contextName": expected $expectedDim, found $dimension',
									at);
						} else if (dimension != "") {
							throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Unexpected quantity of $dimension for plain number field "$contextName"', at);
						}
						checkRange(amount, constraints, contextName, at);
						b.emitFloatLiteral(amount, type, at);
					case other: throw mismatch(contextName, expectedDimLabel(constraints.quantityDimension), other, at);
				};
			case TAbstract(declId, _, representation):
				var qty = AbstractUnits.quantityDescriptor(session, bodyTyper, type);
				if (qty != null) {
					return switch constant.value {
						case Number(amount, dimension):
							if (dimension == "")
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Expected a quantity of ${qty.dimension} for "$contextName", found a plain number',
									at);
							if (dimension != qty.dimension)
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Quantity dimension mismatch for "$contextName": expected ${qty.dimension}, found $dimension',
									at);
							if (constraints.quantityDimension != null
								&& constraints.quantityDimension != qty.dimension)
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Conflicting @:Quantity("${constraints.quantityDimension}") on ${qty.dimension} field "$contextName"',
									at);
							var canonical = HxonEmbed.siUnit(qty.canonicalUnit);
							var converted = canonical == null ? amount : amount / canonical.factor;
							if (!Math.isFinite(converted))
								throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Non-finite quantity conversion for "$contextName"', at);
							checkRange(converted, constraints, contextName, at);
							b.emitFloatLiteral(converted, type, at);
						case other: throw mismatch(contextName, 'a quantity of ${qty.dimension}', other, at);
					};
				}
				var closed = bodyTyper.closedEnumAbstractValues(type);
				if (closed != null && closed.length > 0) {
					var rep = TypeRelations.abstractRepresentation(type);
					if (rep.match(TString)) {
						return switch constant.value {
							case Text(text):
								var allowed:Array<String> = [];
								var matched = false;
								for (entry in closed)
									if (StringTools.startsWith(entry.key, "string:")) {
										var raw = entry.key.substr("string:".length);
										if (allowed.indexOf(raw) < 0)
											allowed.push(raw);
										if (raw == text)
											matched = true;
									}
								if (!matched)
									throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
										'Invalid value "$text" for "$contextName": expected one of ${allowed.join(", ")}',
										at);
								checkChoices(text, constraints.choices, contextName, at);
								checkReference(text, constraints.referenceKind, contextName, at);
								b.emitStringLiteral(text, type, at);
							case other: throw mismatch(contextName, 'a value of ${QualifiedName.last(declId.name)}',
								other, at);
						};
					}
					if (rep.match(TInt)) {
						return switch constant.value {
							case Number(amount, ""):
								if (!Math.isFinite(amount) || Math.floor(amount) != amount
									|| amount < -2147483648.0 || amount > 2147483647.0)
									throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
										'Expected an Int value for "$contextName", found $amount', at);
								var intVal = Std.int(amount);
								var allowed:Array<String> = [];
								var matched = false;
								for (entry in closed)
									if (StringTools.startsWith(entry.key, "int:")) {
										var raw = entry.key.substr("int:".length);
										if (allowed.indexOf(raw) < 0)
											allowed.push(raw);
										if (raw == Std.string(intVal))
											matched = true;
									}
								if (!matched)
									throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
										'Invalid value $intVal for "$contextName": expected one of ${allowed.join(", ")}',
										at);
								checkRange(amount, constraints, contextName, at);
								b.emitIntLiteral(intVal, type, at);
							case other: throw mismatch(contextName, 'a value of ${QualifiedName.last(declId.name)}',
								other, at);
						};
					}
				}
				var innerId = lowerConstant(constant, representation, constraints, contextName);
				return b.cloneExprWithType(innerId, type);
			case TInstance(NominalKind.Enum, declId, _):
				var enumDecl = session.enumDecls.getById(declId.symbol);
				if (enumDecl == null)
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Unknown enum "${declId.name}" for "$contextName"', at);
				return switch constant.value {
					case Text(text):
						checkChoices(text, constraints.choices, contextName, at);
						var foundIndex = -1;
						var nullaryNames:Array<String> = [];
						for (index in 0...enumDecl.cases.length) {
							var c = enumDecl.cases[index];
							if (c.params.length == 0) {
								nullaryNames.push(c.name);
								if (c.name == text) {
									foundIndex = index;
									break;
								}
							}
						}
						if (foundIndex < 0)
							throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Invalid value "$text" for enum "${QualifiedName.last(declId.name)}" in "$contextName": expected one of ${nullaryNames.join(", ")}',
								at);
						session.enumRepresentations.discover(type);
						b.emitEnumLiteral(declId.name, foundIndex, type, at);
					case other: throw mismatch(contextName, 'an enum case name for ${QualifiedName.last(declId.name)}',
						other, at);
				};
			case TArray(elem):
				return switch constant.value {
					case List(items):
						var elemType = Monomorphs.follow(elem);
						var ids:Array<TypedExprId> = [
							for (i in 0...items.length)
								lowerConstant(items[i], elemType, constraints, '$contextName[$i]')
						];
						var start = ids.length == 0 ? 0 : b.commitExprIds(ids);
						b.emitArrayLiteralIds(start, ids.length, type, at);
					case other: throw mismatch(contextName, "a list", other, at);
				};
			case TInstance(NominalKind.Class, _, _) | TAnonymous(_, _):
				return switch constant.value {
					case Record(fields): lowerRecord(fields, type, at, contextName);
					case other: throw mismatch(contextName, "a record", other, at);
				};
			default:
				throw error(DiagnosticCode.TYPE_CONSTRAINT,
					'Unsupported field type "${SemanticSignature.display(type)}" for "$contextName" in Embed.hxon',
					at);
		}
	}

	function emitNull(type:CompilerType, at:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var target = Monomorphs.follow(type);
		return target.match(TNullable(_)) ? b.emitNullableWrapId(b.emitNullLiteral(TNull, at), target, at)
			: b.emitNullLiteral(target, at);
	}

	function wrapNullable(id:TypedExprId, targetType:CompilerType, at:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var target = Monomorphs.follow(targetType);
		if (TypeRelations.equals(b.exprTypeAt(id), target))
			return id;
		return target.match(TNullable(_)) ? b.emitNullableWrapId(id, target, at) : b.cloneExprWithType(id, target);
	}

	function lowerInteger(constant:HxonConstant, type:CompilerType, minVal:Float, maxVal:Float,
			constraints:FieldConstraints, contextName:String, at:SourceSpan):TypedExprId {
		return switch constant.value {
			case Number(amount, ""):
				if (!Math.isFinite(amount) || Math.floor(amount) != amount || amount < minVal || amount > maxVal)
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Expected an integer in [$minVal, $maxVal] for "$contextName", found $amount', at);
				checkRange(amount, constraints, contextName, at);
				bodyTyper.activeBuilder.emitIntLiteral(Std.int(amount), type, at);
			case other: throw mismatch(contextName, "an integer", other, at);
		};
	}

	function checkChoices(value:String, choices:Null<Array<String>>, contextName:String, at:SourceSpan):Void {
		if (choices != null && choices.indexOf(value) < 0)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Value "$value" is not allowed for "$contextName": expected one of ${choices.join(", ")}', at);
	}

	function checkRange(value:Float, constraints:FieldConstraints, contextName:String, at:SourceSpan):Void {
		var min = constraints.min;
		if (min != null && value < min)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Value $value for "$contextName" is below minimum $min', at);
		var max = constraints.max;
		if (max != null && value > max)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Value $value for "$contextName" exceeds maximum $max', at);
	}

	function checkReference(id:String, referenceKind:Null<String>, contextName:String, at:SourceSpan):Void {
		if (referenceKind == null)
			return;
		var target = document.byId(id);
		if (target == null)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'No block has the ID #$id for reference field "$contextName"', at);
		if (referenceKind != "" && target.kind != referenceKind)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Reference "$contextName" expects block kind "$referenceKind", but #$id is "${target.kind}"', at);
	}

	function resolveTargetShape(targetType:CompilerType, at:SourceSpan):TargetShape {
		var type = Monomorphs.follow(targetType);
		switch type {
			case TAnonymous(name, anonFields):
				var fields:Array<TargetField> = [];
				for (field in anonFields) {
					var fieldType = Monomorphs.follow(field.type);
					fields.push({
						name: field.name,
						externalName: field.name,
						type: fieldType,
						optional: field.optional,
						isHeader: isBlockHeader(fieldType),
						isChildBlock: isChildBlockType(fieldType),
						initializer: null,
						span: at,
						constraints: NO_CONSTRAINTS
					});
				}
				return {
					ownerName: name,
					displayName: name.length > 0 ? name : SemanticSignature.display(type),
					isAnonymous: true,
					hasRuntimeConstructor: false,
					expectedKind: null,
					expectedLabels: null,
					fields: fields
				};
			case TInstance(NominalKind.Class, declId, typeArgs):
				var decl = session.classDecls.getById(declId.symbol);
				if (decl == null)
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Unknown type "${declId.name}" in Embed.hxon', at);
				var recorder = session.declarations.reads;
				if (recorder != null)
					recorder.read(FactAspect.Members, decl.name);
				var substitutions:Map<String, CompilerType> = [];
				if (decl.typeParameters.length > 0) {
					if (decl.typeParameters.length != typeArgs.length)
						throw error(DiagnosticCode.TYPE_CONSTRAINT,
							'Type "${decl.name}" expects ${decl.typeParameters.length} type arguments, got ${typeArgs.length}',
							at);
					for (i in 0...decl.typeParameters.length)
						substitutions.set(decl.typeParameters[i], typeArgs[i]);
					ConversionResolver.recordTypeParameterInstantiations(session, decl.name, decl.typeParameters,
						substitutions);
				}
				var constructor = session.signatureOf(decl.name + ".new");
				if (constructor == null && decl.isStruct != true)
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Class "${decl.name}" has no memberwise constructor for Embed.hxon', at);
				if (constructor != null && !ImplicitConstructors.isMemberwise(constructor))
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Type "${decl.name}" has a custom constructor; Embed.hxon requires a struct with a memberwise constructor or a typedef/record',
						at);
				var classAnns = readAnnotations(decl.metadata, decl.span);
				var expectedKind = blockKindOf(classAnns);
				var expectedLabels = labelsCountOf(classAnns, decl.name, decl.span);
				var fields:Array<TargetField> = [];
				for (field in decl.fields) {
					if (field.isStatic || !fieldHasStorage(field) || field.type == null)
						continue;
					var fieldType = Monomorphs.follow(session.declarations.resolve(field.type, field.span,
						substitutions));
					var anns = readAnnotations(field.metadata, field.span);
					var externalName = renameOf(anns, '${decl.name}.${field.name}', field.span) ?? field.name;
					var constraints = fieldConstraintsOf(anns, '${decl.name}.$externalName', fieldType, field.span);
					fields.push({
						name: field.name,
						externalName: externalName,
						type: fieldType,
						optional: fieldType.match(TNullable(_)),
						isHeader: field.name == "header" && isBlockHeader(fieldType),
						isChildBlock: isChildBlockType(fieldType),
						initializer: field.initializer,
						span: field.span,
						constraints: constraints
					});
				}
				return {
					ownerName: decl.name,
					displayName: QualifiedName.last(decl.name),
					isAnonymous: false,
					hasRuntimeConstructor: ConstructionCalls.hasRuntimeConstructor(constructor != null, decl),
					expectedKind: expectedKind,
					expectedLabels: expectedLabels,
					fields: fields
				};
			default:
				throw error(DiagnosticCode.TYPE_CONSTRAINT,
					'Expected a struct, class, or record/typedef, found "${SemanticSignature.display(type)}"', at);
		}
	}

	function isBlockHeader(type:CompilerType):Bool
		return switch Monomorphs.follow(type) {
			case TInstance(NominalKind.Class, id, _):
				id.name == "std.schema.BlockHeader" || id.name == "BlockHeader";
			default: false;
		};

	function isChildBlockType(type:CompilerType):Bool {
		var elem = switch Monomorphs.follow(type) {
			case TArray(inner): Monomorphs.follow(inner);
			default: return false;
		};
		return switch elem {
			case TInstance(NominalKind.Class, declId, _):
				var decl = session.classDecls.getById(declId.symbol);
				if (decl == null)
					return false;
				for (field in decl.fields)
					if (!field.isStatic && field.name == "header" && field.type != null) {
						var ft = session.declarations.resolve(field.type, field.span);
						if (isBlockHeader(ft))
							return true;
					}
				for (meta in decl.metadata)
					if (QualifiedName.last(meta.name) == "Block")
						return true;
				false;
			default: false;
		};
	}

	function fieldHasStorage(field:AstField):Bool {
		if (hasDirectAccess(field.readAccess) || hasDirectAccess(field.writeAccess))
			return true;
		for (meta in field.metadata)
			if (meta.name == "isVar")
				return true;
		return false;
	}

	static function hasDirectAccess(access:Null<AstFieldAccess>):Bool
		return switch access {
			case null | DefaultAccess | NullAccess: true;
			default: false;
		};

	/** Reads typed annotation values via `ExpressionNativeDescriptorTyper`, falling back to literal AST metadata for standalone schema annotations. */
	function readAnnotations(metadata:Array<AstMetadata>, fallbackSpan:SourceSpan):Array<NativeTypeAnnotationData> {
		var typed = bodyTyper.typedMetadata(metadata);
		var seen:Map<String, Bool> = [];
		for (entry in typed)
			seen.set(QualifiedName.last(entry.name), true);
		var result = typed.copy();
		for (meta in metadata) {
			var short = QualifiedName.last(meta.name);
			if (seen.exists(short))
				continue;
			if (short != "Block" && short != "Labels" && short != "Choice" && short != "Range" && short != "Quantity"
				&& short != "Reference" && short != "rename" && short != "name")
				continue;
			var args:Array<NativeTypeAnnotationArgument> = [];
			for (i in 0...meta.arguments.length) {
				var parsed = parseFallbackArg(meta.arguments[i], i, short, meta.span ?? fallbackSpan);
				if (parsed != null)
					args.push(parsed);
			}
			result.push({name: meta.name, arguments: args});
		}
		return result;
	}

	static function parseFallbackArg(expr:AstExpression, index:Int, annName:String,
			at:SourceSpan):Null<NativeTypeAnnotationArgument> {
		var name = 'arg$index';
		var valueExpr = expr;
		switch expr {
			case NamedArgument(argName, inner, _):
				name = argName;
				valueExpr = inner;
			default:
		}
		return switch valueExpr {
			case StringLiteral(v, _): {name: name, type: "String", value: StringValue(v)};
			case IntegerLiteral(v, _): {name: name, type: "Int", value: IntValue(v)};
			case Negate(IntegerLiteral(v, _), _): {name: name, type: "Int", value: IntValue(-v)};
			case FloatLiteral(v, _): {name: name, type: "Float", value: FloatValue(v)};
			case Negate(FloatLiteral(v, _), _): {name: name, type: "Float", value: FloatValue(-v)};
			case BoolLiteral(v, _): {name: name, type: "Bool", value: BoolValue(v)};
			case NullLiteral(_): {name: name, type: "Null", value: NullValue};
			default:
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Unsupported non-literal argument in @:$annName', at);
		};
	}

	static function findAnnotation(anns:Array<NativeTypeAnnotationData>, name:String):Null<NativeTypeAnnotationData> {
		for (ann in anns)
			if (QualifiedName.last(ann.name) == name)
				return ann;
		return null;
	}

	static function argValue(ann:NativeTypeAnnotationData, names:Array<String>,
			index:Int):Null<NativeTypeAnnotationValue> {
		for (preferred in names)
			for (arg in ann.arguments)
				if (arg.name == preferred)
					return arg.value;
		return index < ann.arguments.length ? ann.arguments[index].value : null;
	}

	static function argString(ann:NativeTypeAnnotationData, names:Array<String>, index:Int = 0):Null<String>
		return switch argValue(ann, names, index) {
			case StringValue(v): v;
			default: null;
		};

	static function argInt(ann:NativeTypeAnnotationData, names:Array<String>, index:Int = 0):Null<Int>
		return switch argValue(ann, names, index) {
			case IntValue(v): v;
			default: null;
		};

	static function argFloat(ann:NativeTypeAnnotationData, names:Array<String>, index:Int):Null<Float>
		return switch argValue(ann, names, index) {
			case IntValue(v): v * 1.0;
			case FloatValue(v): v;
			default: null;
		};

	static function blockKindOf(anns:Array<NativeTypeAnnotationData>):Null<String> {
		var ann = findAnnotation(anns, "Block");
		return ann == null ? null : argString(ann, ["kind", "name", "value"], 0);
	}

	static function labelsCountOf(anns:Array<NativeTypeAnnotationData>, owner:String, at:SourceSpan):Null<Int> {
		var ann = findAnnotation(anns, "Labels");
		if (ann == null)
			return null;
		var count = argInt(ann, ["count", "value"], 0);
		if (count == null || count < 0)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Invalid @:Labels count on "$owner"', at);
		return count;
	}

	static function renameOf(anns:Array<NativeTypeAnnotationData>, qualified:String, at:SourceSpan):Null<String> {
		var renamed:Null<String> = null;
		for (ann in anns) {
			var short = QualifiedName.last(ann.name);
			if (short != "rename" && short != "name")
				continue;
			if (renamed != null)
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate @:$short annotation on "$qualified"', at);
			var value = argString(ann, ["name", "value"], 0);
			if (value == null || StringTools.trim(value) == "")
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Empty @:$short value on "$qualified"', at);
			renamed = value;
		}
		return renamed;
	}

	function fieldConstraintsOf(anns:Array<NativeTypeAnnotationData>, qualified:String, fieldType:CompilerType,
			at:SourceSpan):FieldConstraints {
		var choices:Null<Array<String>> = null;
		var choiceAnn = findAnnotation(anns, "Choice");
		if (choiceAnn != null) {
			var raw = argString(choiceAnn, ["values", "options", "choices", "value"], 0);
			if (raw == null || StringTools.trim(raw) == "")
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Expected non-empty values in @:Choice on "$qualified"', at);
			var parsed:Array<String> = [];
			for (part in raw.split(",")) {
				var trimmed = StringTools.trim(part);
				if (trimmed == "")
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Empty option in @:Choice on "$qualified"', at);
				if (parsed.indexOf(trimmed) >= 0)
					throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Duplicate value "$trimmed" in @:Choice on "$qualified"', at);
				parsed.push(trimmed);
			}
			choices = parsed;
		}
		var min:Null<Float> = null;
		var max:Null<Float> = null;
		var rangeAnn = findAnnotation(anns, "Range");
		if (rangeAnn != null) {
			min = argFloat(rangeAnn, ["min", "floor"], 0);
			max = argFloat(rangeAnn, ["max", "ceiling"], 1);
			if (min != null && !Math.isFinite(min))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Non-finite min in @:Range on "$qualified"', at);
			if (max != null && !Math.isFinite(max))
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Non-finite max in @:Range on "$qualified"', at);
			if (min != null && max != null && min > max)
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Invalid @:Range on "$qualified": min ($min) exceeds max ($max)', at);
		}
		var quantityDimension:Null<String> = null;
		var qtyAnn = findAnnotation(anns, "Quantity");
		if (qtyAnn != null) {
			var dim = argString(qtyAnn, ["dimension", "dim", "value"], 0);
			if (dim == null || StringTools.trim(dim) == "")
				throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Empty dimension in @:Quantity on "$qualified"', at);
			quantityDimension = StringTools.trim(dim);
		}
		var referenceKind:Null<String> = null;
		var refAnn = findAnnotation(anns, "Reference");
		if (refAnn != null) {
			var kind = argString(refAnn, ["kind", "target", "value"], 0);
			referenceKind = kind == null ? "" : StringTools.trim(kind);
		}
		if (quantityDimension != null && referenceKind != null)
			throw error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Field "$qualified" cannot have both @:Quantity and @:Reference', at);
		return {
			choices: choices,
			min: min,
			max: max,
			quantityDimension: quantityDimension,
			referenceKind: referenceKind
		};
	}

	static function expectedDimLabel(dimension:Null<String>):String
		return dimension == null ? "a number" : 'a quantity of $dimension';

	static function spanOfConstant(constant:HxonConstant, start:Int, end:Int):SourceSpan
		return constant.file.span(start, end);

	static function mismatch(contextName:String, expected:String, actual:HxonValue, at:SourceSpan):CompileError
		return error(DiagnosticCode.ANNOTATION_OR_SCHEMA,
			'Expected $expected for "$contextName", found ${HxonEmbed.describe(actual)}', at);

	static function error(code:DiagnosticCode, message:String, span:SourceSpan):CompileError
		return new CompileError(new Diagnostic(code, message, span));
}

private typedef TargetShape = {
	final ownerName:String;
	final displayName:String;
	final isAnonymous:Bool;
	final hasRuntimeConstructor:Bool;
	final expectedKind:Null<String>;
	final expectedLabels:Null<Int>;
	final fields:Array<TargetField>;
}
