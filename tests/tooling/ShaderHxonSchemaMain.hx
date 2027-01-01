import LspTestSupport.request;
import build.generator.HxonSchemaGenerator;
import build.shader.ShaderHxonSchema;
import build.shader.ShaderSchema;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.core.UsageError;
import editor.lsp.DesktopLspHostExtensions;
import editor.lsp.LspProtocol;
import platform.HostFiles;
import runtime.DynamicAccess;
import runtime.SystemRandom;
import runtime.ValueText;
import std.document.Block;
import std.document.Document;
import std.expression.Context;
import std.fs.FileTree;
import std.schema.Schema;
import workspace.FileUri;

/**
 * End-to-end tests for generating `.schema.hxon` from `nkgpu-shader-reflection/1` JSON,
 * validating human-authored `.material.hxon` files with `packages/schema`, codegen compatibility
 * with `HxonSchemaGenerator`, and automatic LSP schema discovery from `build/host/generated/shaders/`.
 */
class ShaderHxonSchemaMain {
	static function main():Void {
		testFullReflectionAndMaterialValidation();
		testDeterministicOrdering();
		testSingleProgramDefaultsAndComputeStorage();
		testCollisionAvoidanceAndConflictDetection();
		testLspAutoDiscoveryForGeneratedShaderSchema();
		println("PASS: shader reflection generates valid deterministic .schema.hxon and validates .material.hxon");
	}

	static function testFullReflectionAndMaterialValidation():Void {
		var reflection = pbrReflectionJson();
		var schemaText = ShaderHxonSchema.fromReflectionJson("shaders.Pbr", reflection, "glsl410");

		// Generated schema must parse cleanly and produce zero schema diagnostics.
		var schemaDoc = switch Document.parse(schemaText) {
			case Ok(doc): doc;
			case Err(problem): throw 'Generated .schema.hxon failed to parse: ${problem.describe(schemaText)}';
		};
		var schemaProblems = Schema.diagnoseSchema(schemaDoc);
		expect(schemaProblems.length == 0,
			'Expected 0 schema problems, found ${schemaProblems.length}: ${[for (p in schemaProblems) p.message].join("; ")}');

		var contract = switch Schema.parse(schemaText) {
			case Ok(parsed): parsed;
			case Err(error): throw 'Schema.parse rejected generated .schema.hxon: $error';
		};
		expect(contract.root == "PbrMaterial", 'Expected root PbrMaterial, got ${contract.root}');

		// Verify generated schema also feeds cleanly into Haxeon's compile-time HxonSchemaGenerator.
		var generatedCode = HxonSchemaGenerator.generate(schemaText, "Pbr.schema.hxon", "demo.materials",
			"PbrMaterialSchema");
		expect(generatedCode.contains("struct HxonPbrMaterial"), "Expected HxonPbrMaterial struct");
		expect(generatedCode.contains("struct HxonPbrMaterialMaterialParams"),
			"Expected HxonPbrMaterialMaterialParams struct");

		// Verify uniform descriptions preserve GLSL types, vector dimensions, offsets, and strides.
		var baseColorRule = contract.fieldRule("material_params", "base_color");
		expect(baseColorRule != null && baseColorRule.type == "List<Float>",
			"Expected material_params.base_color to have type List<Float>");
		expect(baseColorRule != null && baseColorRule.description != null
			&& baseColorRule.description.contains("Vec4")
			&& Needed.present(baseColorRule.description, "description").contains("offset 0"),
			"Expected Vec4 and std140 offset in base_color description");

		var weightsRule = contract.fieldRule("material_params", "weights");
		expect(weightsRule != null && weightsRule.type == "List<List<Float>>",
			"Expected material_params.weights to have type List<List<Float>>");
		expect(weightsRule != null && weightsRule.description != null
			&& weightsRule.description.contains("vec4[2]")
			&& Needed.present(weightsRule.description, "description").contains("stride 16"),
			"Expected vec4[2] and stride 16 in weights description");

		var transformRule = contract.fieldRule("vs_params", "transform");
		expect(transformRule != null && transformRule.type == "List<Float>",
			"Expected vs_params.transform to have type List<Float>");
		expect(transformRule != null && transformRule.description != null
			&& transformRule.description.contains("Mat4"),
			"Expected Mat4 in transform description");

		var albedoRule = contract.fieldRule("textures", "albedo");
		expect(albedoRule != null && albedoRule.type == "String", "Expected textures.albedo to have type String");
		expect(albedoRule != null && albedoRule.description != null
			&& albedoRule.description.contains("albedo_smp"),
			"Expected paired sampler name in albedo description");

		var samplerRule = contract.fieldRule("samplers", "smp");
		expect(samplerRule != null && samplerRule.type == "String", "Expected samplers.smp to have type String");

		// Validate a full human-authored `.material.hxon` document against the generated schema.
		var validMaterial = 'PbrMaterial "NeonFloor" {\n'
			+ '  program = "pbr"\n'
			+ '  variant = "alpha_cutout"\n'
			+ '  vs_params {\n'
			+ '    transform = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]\n'
			+ '    uv_scale = [2.0, 2.0]\n'
			+ '  }\n'
			+ '  material_params {\n'
			+ '    base_color = [0.95, 0.25, 0.75, 1.0]\n'
			+ '    emissive = [0.1, 0.2, 0.3]\n'
			+ '    roughness = 0.35\n'
			+ '    flags = 3\n'
			+ '    grid = [4, 4]\n'
			+ '    tile_bounds = [0, 0, 16, 16]\n'
			+ '    lod_biases = [0.0, 0.5, 1.0, 1.5]\n'
			+ '    weights = [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0]]\n'
			+ '  }\n'
			+ '  textures {\n'
			+ '    albedo = "textures/neon_floor_albedo.png"\n'
			+ '    env_cube = "textures/studio_env.ktx2"\n'
			+ '  }\n'
			+ '  samplers {\n'
			+ '    smp = "linear_repeat"\n'
			+ '  }\n'
			+ '}\n';
		var ctx = new Context();
		var validDoc = Document.parse(validMaterial).unwrap();
		var model = switch contract.validate(validDoc, ctx, blockPath) {
			case Ok(evaluator): evaluator;
			case Err(error): throw 'Expected valid .material.hxon to pass validation, got: $error';
		};
		expect(model.resolve("PbrMaterial.variant").unwrap().match(Text("alpha_cutout")),
			"Expected evaluated variant alpha_cutout");
		expect(model.resolve("material_params.roughness").unwrap().match(Number(0.35, "")),
			"Expected evaluated roughness 0.35");
		expect(model.resolve("textures.albedo").unwrap().match(Text("textures/neon_floor_albedo.png")),
			"Expected evaluated albedo texture path");

		// Validate a minimal `.material.hxon` relying on default variant and omitting optional uniform blocks.
		var minimalMaterial = 'PbrMaterial "SimpleMat" {\n'
			+ '  program = "pbr"\n'
			+ '  material_params {\n'
			+ '    roughness = 0.8\n'
			+ '  }\n'
			+ '}\n';
		var minimalModel = contract.validate(Document.parse(minimalMaterial).unwrap(), ctx, blockPath).unwrap();
		expect(minimalModel.resolve("PbrMaterial.variant").unwrap().match(Text("default")),
			"Expected omitted variant to default to default");

		// Invalid `.material.hxon` documents must all be rejected by `packages/schema`.
		var invalidCases:Array<{label:String, source:String, expectedSubstring:String}> = [
			{
				label: "unknown variant",
				source: 'PbrMaterial "Bad" { program = "pbr" variant = "wireframe" }',
				expectedSubstring: "wireframe"
			},
			{
				label: "unknown program",
				source: 'PbrMaterial "Bad" { program = "bogus" }',
				expectedSubstring: "bogus"
			},
			{
				label: "missing required program when shader has multiple programs",
				source: 'PbrMaterial "Bad" { material_params { roughness = 0.5 } }',
				expectedSubstring: "Missing"
			},
			{
				label: "typo uniform field name",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params { roughnes = 0.5 } }',
				expectedSubstring: "roughnes"
			},
			{
				label: "string assigned to float uniform",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params { roughness = "shiny" } }',
				expectedSubstring: "Expected Float"
			},
			{
				label: "float assigned to int uniform",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params { flags = 1.5 } }',
				expectedSubstring: "Expected Int"
			},
			{
				label: "scalar assigned to vec4 uniform",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params { base_color = 1.0 } }',
				expectedSubstring: "Expected List<Float>"
			},
			{
				label: "flat list assigned to vec4[2] array uniform",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params { weights = [1.0, 2.0] } }',
				expectedSubstring: "Expected List<List<Float>>"
			},
			{
				label: "unknown uniform block",
				source: 'PbrMaterial "Bad" { program = "pbr" bogus_params { x = 1.0 } }',
				expectedSubstring: "Unexpected bogus_params"
			},
			{
				label: "unknown texture slot",
				source: 'PbrMaterial "Bad" { program = "pbr" textures { missing_tex = "a.png" } }',
				expectedSubstring: "missing_tex"
			},
			{
				label: "numeric texture path",
				source: 'PbrMaterial "Bad" { program = "pbr" textures { albedo = 42 } }',
				expectedSubstring: "Expected String"
			},
			{
				label: "unexpected label on uniform block",
				source: 'PbrMaterial "Bad" { program = "pbr" material_params "extra" { roughness = 0.2 } }',
				expectedSubstring: "Wrong label count"
			}
		];
		for (item in invalidCases) {
			var doc = Document.parse(item.source).unwrap();
			switch contract.validate(doc, ctx, blockPath) {
				case Ok(_):
					throw 'Expected invalid .material.hxon (${item.label}) to fail validation';
				case Err(message):
					expect(message.contains(item.expectedSubstring),
						'Invalid case "${item.label}" produced unexpected error: $message');
			}
		}
	}

	static function testDeterministicOrdering():Void {
		var programs = ShaderSchema.parseJson(pbrReflectionJson(), "glsl410");
		var first = ShaderHxonSchema.generate("shaders.Pbr", programs);
		var reversed = programs.copy();
		reversed.reverse();
		var second = ShaderHxonSchema.generate("shaders.Pbr", reversed);
		expect(first == second, "ShaderHxonSchema.generate must be deterministic regardless of entry order");
	}

	static function testSingleProgramDefaultsAndComputeStorage():Void {
		var computeJson = DynamicJson.stringify({
			schema: "nkgpu-shader-reflection/1",
			sources: {
				shader_step_glsl430_compute: "#version 430\nvoid main() {}\n"
			},
			programs: {
				step: {
					"default": {
						defines: [],
						dependencies: ["Step.glsl"],
						targets: {
							glsl430: {
								threads: {x: 64, y: 1, z: 1},
								attributes: [],
								uniform_blocks: [
									{
										slot: 0,
										binding: 0,
										stage: "compute",
										name: "step_params",
										size: 16,
										members: [{name: "dt", type: "float", array_count: 1, offset: 0}],
										gl_uniforms: [{name: "step_params", type: "vec4", array_count: 1}]
									}
								],
								images: [],
								samplers: [],
								image_sampler_pairs: [],
								storage_buffers: [
									{slot: 0, stage: "compute", name: "particles", readonly: false}
								],
								stages: {
									compute: {entry_point: "main", source: "shader_step_glsl430_compute"}
								}
							}
						}
					}
				}
			}
		});
		var schemaText = ShaderHxonSchema.fromReflectionJson("shaders.Step", computeJson, "glsl430");
		var contract = Schema.parse(schemaText).unwrap();
		var ctx = new Context();
		// Single program defaults both `program` and `variant`, and allows `storage_buffers`.
		var doc =
			Document.parse('StepMaterial {\n  step_params { dt = 0.016 }\n  storage_buffers { particles = "sim_buf" }\n}\n')
			.unwrap();
		var model = contract.validate(doc, ctx, blockPath).unwrap();
		expect(model.resolve("StepMaterial.program").unwrap().match(Text("step")),
			"Expected single-program default step");
		expect(model.resolve("StepMaterial.variant").unwrap().match(Text("default")),
			"Expected single-variant default");
		expect(model.resolve("storage_buffers.particles").unwrap().match(Text("sim_buf")),
			"Expected storage_buffers.particles binding");
	}

	static function testCollisionAvoidanceAndConflictDetection():Void {
		// Uniform block literally named "textures" must not collide with the texture slot block.
		var collidingJson = DynamicJson.stringify({
			schema: "nkgpu-shader-reflection/1",
			sources: {
				v: "#version 410\nvoid main() {}\n",
				f: "#version 410\nvoid main() {}\n"
			},
			programs: {
				quad: {
					"default": {
						defines: [],
						dependencies: ["Collide.glsl"],
						targets: {
							glsl410: {
								threads: {},
								attributes: [],
								uniform_blocks: [
									{
										slot: 0,
										binding: 0,
										stage: "fragment",
										name: "textures",
										size: 16,
										members: [{name: "exposure", type: "float", array_count: 1, offset: 0}],
										gl_uniforms: [{name: "textures", type: "vec4", array_count: 1}]
									}
								],
								images: [
									{
										slot: 0,
										binding: 0,
										stage: "fragment",
										name: "albedo",
										type: "2d",
										sample_type: "float",
										multisampled: false
									}
								],
								samplers: [
									{slot: 0, binding: 0, stage: "fragment", name: "smp", type: "filtering"}
								],
								image_sampler_pairs: [{image_slot: 0, sampler_slot: 0, name: "albedo_smp"}],
								storage_buffers: [],
								stages: {
									vertex: {entry_point: "main", source: "v"},
									fragment: {entry_point: "main", source: "f"}
								}
							}
						}
					}
				}
			}
		});
		var collidingSchema = ShaderHxonSchema.fromReflectionJson("shaders.Collide", collidingJson, "glsl410");
		var parsed = Schema.parse(collidingSchema).unwrap();
		expect(parsed.rule("textures") != null && parsed.rule("shader_textures") != null,
			"Expected uniform block 'textures' and fallback 'shader_textures' block without collision");

		// Conflicting uniform layouts across variants must fail with UsageError.
		var conflictingJson = DynamicJson.stringify({
			schema: "nkgpu-shader-reflection/1",
			sources: {
				v: "#version 410\nvoid main() {}\n",
				f: "#version 410\nvoid main() {}\n"
			},
			programs: {
				quad: {
					"default": {
						defines: [],
						dependencies: ["Bad.glsl"],
						targets: {
							glsl410: {
								threads: {},
								attributes: [],
								uniform_blocks: [
									{
										slot: 0,
										binding: 0,
										stage: "vertex",
										name: "vs_params",
										size: 16,
										members: [{name: "scale", type: "float", array_count: 1, offset: 0}],
										gl_uniforms: [{name: "vs_params", type: "vec4", array_count: 1}]
									}
								],
								images: [],
								samplers: [],
								image_sampler_pairs: [],
								storage_buffers: [],
								stages: {
									vertex: {entry_point: "main", source: "v"},
									fragment: {entry_point: "main", source: "f"}
								}
							}
						}
					},
					preview: {
						defines: ["PREVIEW"],
						dependencies: ["Bad.glsl"],
						targets: {
							glsl410: {
								threads: {},
								attributes: [],
								uniform_blocks: [
									{
										slot: 0,
										binding: 0,
										stage: "vertex",
										name: "vs_params",
										size: 32,
										members: [{name: "scale", type: "vec4", array_count: 1, offset: 0}],
										gl_uniforms: [{name: "vs_params", type: "vec4", array_count: 2}]
									}
								],
								images: [],
								samplers: [],
								image_sampler_pairs: [],
								storage_buffers: [],
								stages: {
									vertex: {entry_point: "main", source: "v"},
									fragment: {entry_point: "main", source: "f"}
								}
							}
						}
					}
				}
			}
		});
		var threw = false;
		try {
			ShaderHxonSchema.fromReflectionJson("shaders.Bad", conflictingJson, "glsl410");
		} catch (error:UsageError) {
			threw = error.message.contains("Conflicting layouts for vs_params");
		}
		expect(threw, "Expected conflicting uniform block layouts to throw UsageError");
	}

	static function testLspAutoDiscoveryForGeneratedShaderSchema():Void {
		var root = HostFiles.absolutePath(SuiteOutput.path("shader-hxon-lsp-" + SystemRandom.next(0x7fffffff)));
		try {
			var schemaText = ShaderHxonSchema.fromReflectionJson("shaders.Pbr", pbrReflectionJson(), "glsl410");
			writeFile(root, "haxeon.toml", 'version = 1\n[package]\nname = "shader-lsp-test"\n');
			HostFiles.createDirectory(Paths.join([root, "src"]));
			writeFile(root, "build/host/generated/shaders/Pbr.schema.hxon", schemaText);

			var validSource = 'PbrMaterial "Floor" {\n  program = "pbr"\n  material_params { roughness = 0.25 }\n}\n';
			var brokenSource =
				'PbrMaterial "Broken" {\n  program = "pbr"\n  variant = "nope"\n  material_params { roughnes = 0.25 }\n}\n';
			writeFile(root, "materials/floor.material.hxon", validSource);
			writeFile(root, "materials/broken.material.hxon", brokenSource);

			var protocol = new LspProtocol("stdlib", () -> throw "HXON LSP must not start compiler", false,
				new DesktopLspHostExtensions());
			request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 1,
				method: "initialize",
				params: {rootUri: FileUri.fromPath(root)}
			}));

			var validUri = FileUri.fromPath(Paths.join([root, "materials/floor.material.hxon"]));
			protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: validUri, languageId: "hxon", version: 1, text: validSource}}
			}));
			var validDiagResp = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 2,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: validUri}}
			}));
			var validItems:Array<Dynamic> = cast validDiagResp.result.items;
			expect(validItems.length == 0,
				'Expected 0 LSP diagnostics on valid .material.hxon, got ${DynamicJson.stringify(validItems)}');

			var brokenUri = FileUri.fromPath(Paths.join([root, "materials/broken.material.hxon"]));
			protocol.handle(DynamicJson.stringify({
				jsonrpc: "2.0",
				method: "textDocument/didOpen",
				params: {textDocument: {uri: brokenUri, languageId: "hxon", version: 1, text: brokenSource}}
			}));
			var brokenDiagResp = request(protocol, DynamicJson.stringify({
				jsonrpc: "2.0",
				id: 3,
				method: "textDocument/diagnostic",
				params: {textDocument: {uri: brokenUri}}
			}));
			var brokenItems:Array<Dynamic> = cast brokenDiagResp.result.items;
			var messages = [for (item in brokenItems) ValueText.of(DynamicAccess.field(item, "message"))].join(" | ");
			expect(brokenItems.length >= 2, 'Expected >=2 LSP diagnostics on broken .material.hxon, got: $messages');
			expect(messages.contains("nope") && messages.contains("roughnes"),
				'Expected LSP diagnostics to flag invalid variant and typo uniform, got: $messages');
			FileTree.removeAll(root).unwrap();
		} catch (error:Exception) {
			if (HostFiles.exists(root))
				FileTree.removeAll(root).unwrap();
			throw error;
		}
	}

	static function writeFile(root:String, relative:String, content:String):Void {
		var full = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}

	static function blockPath(block:Block):String
		return block.kind;

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw "FAIL: " + message;
	}

	static function pbrReflectionJson():String {
		var sharedTarget = {
			threads: {},
			attributes: [
				{slot: 0, name: "position", format: "float3", semantic: {name: "TEXCOORD", index: 0}}
			],
			uniform_blocks: [
				{
					slot: 1,
					binding: 1,
					stage: "fragment",
					name: "material_params",
					size: 112,
					members: [
						{name: "base_color", type: "vec4", array_count: 1, offset: 0},
						{name: "emissive", type: "vec3", array_count: 1, offset: 16},
						{name: "roughness", type: "float", array_count: 1, offset: 28},
						{name: "flags", type: "int", array_count: 1, offset: 32},
						{name: "grid", type: "ivec2", array_count: 1, offset: 40},
						{name: "tile_bounds", type: "ivec4", array_count: 1, offset: 48},
						{name: "lod_biases", type: "float", array_count: 4, offset: 64, array_stride: 16},
						{name: "weights", type: "vec4", array_count: 2, offset: 80, array_stride: 16}
					],
					gl_uniforms: [{name: "material_params", type: "vec4", array_count: 7}]
				},
				{
					slot: 0,
					binding: 0,
					stage: "vertex",
					name: "vs_params",
					size: 80,
					members: [
						{name: "transform", type: "mat4", array_count: 1, offset: 0},
						{name: "uv_scale", type: "vec2", array_count: 1, offset: 64}
					],
					gl_uniforms: [{name: "vs_params", type: "vec4", array_count: 5}]
				}
			],
			images: [
				{
					slot: 0,
					binding: 0,
					stage: "fragment",
					name: "albedo",
					type: "2d",
					sample_type: "float",
					multisampled: false
				},
				{
					slot: 1,
					binding: 1,
					stage: "fragment",
					name: "env_cube",
					type: "cube",
					sample_type: "float",
					multisampled: false
				}
			],
			samplers: [
				{slot: 0, binding: 0, stage: "fragment", name: "smp", type: "filtering"}
			],
			image_sampler_pairs: [
				{image_slot: 0, sampler_slot: 0, name: "albedo_smp"},
				{image_slot: 1, sampler_slot: 0, name: "env_cube_smp"}
			],
			storage_buffers: [],
			stages: {
				vertex: {entry_point: "main", source: "shader_pbr_glsl410_vertex"},
				fragment: {entry_point: "main", source: "shader_pbr_glsl410_fragment"}
			}
		};
		return DynamicJson.stringify({
			schema: "nkgpu-shader-reflection/1",
			sources: {
				shader_pbr_glsl410_vertex: "#version 410\nvoid main() {}\n",
				shader_pbr_glsl410_fragment: "#version 410\nvoid main() {}\n"
			},
			programs: {
				pbr: {
					"default": {
						defines: [],
						dependencies: ["Pbr.glsl"],
						targets: {glsl410: sharedTarget}
					},
					alpha_cutout: {
						defines: ["ALPHA_CUTOUT"],
						dependencies: ["Pbr.glsl"],
						targets: {glsl410: sharedTarget}
					},
					skinned: {
						defines: ["SKINNED"],
						dependencies: ["Pbr.glsl"],
						targets: {glsl410: sharedTarget}
					}
				},
				shadow: {
					"default": {
						defines: [],
						dependencies: ["Pbr.glsl"],
						targets: {glsl410: sharedTarget}
					}
				}
			}
		});
	}
}
