package haxeon.canvas;

import haxeon.canvas.CustomEffect.CustomEffectDefinition;

import nativekit.ffi.NativeKitCanvas;

/**
 * Native shader implementation for a typed custom effect definition.
 *
 * The sources are final backend shader fragments supplied by the application;
 * the Haxe style object only carries the definition and values.
 */
class CustomEffectRegistration {
	/** The effect's contract: its ID, parameters and overflow. */
	public final definition:CustomEffectDefinition;

	/** Its fragment shader for desktop OpenGL (GLSL 4.10). */
	public final glsl410Fragment:Null<String>;

	/** Its fragment shader for WebGL and OpenGL ES (GLSL 3.00 ES). */
	public final glsl300esFragment:Null<String>;

	/** Its fragment shader for Direct3D (HLSL 5). */
	public final hlsl5Fragment:Null<String>;

	/** Its fragment shader for Metal on macOS. */
	public final metalMacosFragment:Null<String>;

	/**
	 * A registration of `definition` with its shader for each backend; a backend without one cannot draw the effect.
	 */
	public function new(definition:CustomEffectDefinition, glsl410Fragment:Null<String> = null,
			glsl300esFragment:Null<String> = null, hlsl5Fragment:Null<String> = null,
			metalMacosFragment:Null<String> = null) {
		if (definition == null)
			throw new Exception("Custom effect registrations require a definition");
		if (glsl410Fragment == null && glsl300esFragment == null && hlsl5Fragment == null && metalMacosFragment == null)
			throw new Exception("Custom effect registrations require at least one shader fragment");
		this.definition = definition;
		this.glsl410Fragment = glsl410Fragment;
		this.glsl300esFragment = glsl300esFragment;
		this.hlsl5Fragment = hlsl5Fragment;
		this.metalMacosFragment = metalMacosFragment;
	}

	@:allow(haxeon.canvas.Renderer)
	private function nativeValue():nkcanvas_custom_effect_registration {
		var result = new nkcanvas_custom_effect_registration();
		result.set_registration_id(definition.id);
		result.set_name(definition.name);
		result.set_glsl410_fragment(glsl410Fragment);
		result.set_glsl300es_fragment(glsl300esFragment);
		result.set_hlsl5_fragment(hlsl5Fragment);
		result.set_metal_macos_fragment(metalMacosFragment);
		result.set_parameter_components(definition.componentCount);
		// The current native contract is one source-sampling pass. Keep the
		// wire fields explicit while reserving broader custom graphs for later.
		result.set_pass_count(1);
		result.set_sampling_inputs(1);
		result.set_ink_overflow(0, definition.overflow.left);
		result.set_ink_overflow(1, definition.overflow.top);
		result.set_ink_overflow(2, definition.overflow.right);
		result.set_ink_overflow(3, definition.overflow.bottom);
		return result;
	}
}
