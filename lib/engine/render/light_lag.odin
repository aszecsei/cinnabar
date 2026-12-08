package render

// The world pass reads last frame's global illumination and reflections, so it runs beside this frame's on the compute
// queue (see docs/rendering/global-illumination.md#last-frames-light). Their passes still run every frame, and the next
// frame reads what they write. A pixel finds its surface in last frame's light by its velocity and last frame's depth
// (see light_place in material_forward.hlsli).

// LIGHT_LAG_DEPTH_TOLERANCE is how far last frame's depth at a pixel's place may be from its surface's, as a share of
// the surface's view depth, for last frame's light there to be the surface's. Match LIGHT_LAG_DEPTH_TOLERANCE in
// material_forward.hlsli. It is ReSTIR GI's tolerance for last frame's reservoirs (RESTIR_DEPTH_TOLERANCE).
LIGHT_LAG_DEPTH_TOLERANCE :: 0.1

// lag_light makes the world pass read last frame's global illumination and reflections in place of this frame's, after
// their passes are added. It needs last frame's of every one that the frame has, and last frame's depth: a frame
// without one of them reads this frame's, as the first frame does, and so does a frame whose global illumination's
// light is not a history (the vendor's denoise). It returns whether the frame reads last frame's.
@(private)
lag_light :: proc(f: ^Frame) -> bool {
	if f.previous_depth == 0 {
		return false
	}
	diffuse, specular, reflections: Texture
	if gf := f.gi; gf != nil && f.gi_diffuse != 0 {
		light := gf.filtered.current != 0 ? gf.filtered : gf.diffuse
		if f.gi_diffuse != light.current ||
		   f.gi_specular != gf.specular.current ||
		   !light.valid ||
		   !gf.specular.valid {
			return false
		}
		diffuse, specular = light.previous, gf.specular.previous
	}
	if sf := f.ssr; sf != nil && f.reflections != 0 {
		if f.reflections != sf.history.current || !sf.history.valid {
			return false
		}
		reflections = sf.history.previous
	}
	if diffuse == 0 && reflections == 0 {
		return false
	}
	if diffuse != 0 {
		f.gi_diffuse, f.gi_specular = diffuse, specular
	}
	if reflections != 0 {
		f.reflections = reflections
	}
	return true
}
