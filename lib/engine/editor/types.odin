package editor

import "base:runtime"

import "cinnabar:engine/ecs"
import "cinnabar:engine/editor/link"
import "cinnabar:engine/render"
import "cinnabar:engine/scene"

// component_types describes every registered component, with the fields that scenes can set. Strings and slices are
// in allocator.
@(private)
component_types :: proc(w: ^ecs.World, allocator: runtime.Allocator) -> link.Component_Types {
	types := make([]link.Component_Type, w.registry.count, allocator)
	for info, i in w.registry.infos[:w.registry.count] {
		fields := scene.component_fields(info.type, allocator)
		infos := make([]link.Field_Info, len(fields), allocator)
		for f, j in fields {
			values := make([]link.Enum_Value, len(f.enum_values), allocator)
			for v, k in f.enum_values {
				values[k] = {
					name  = v.name,
					value = v.value,
				}
			}
			infos[j] = {
				name            = f.name,
				offset          = f.offset,
				kind            = link.Field_Kind(f.kind),
				enum_base       = link.Field_Kind(f.enum_base),
				enum_values     = values,
				read_only       = f.read_only,
				has_range       = f.has_range,
				range_min       = f.range_min,
				range_max       = f.range_max,
				color           = f.color,
				has_override    = f.has_override,
				override_offset = f.override_offset,
				asset_kind      = f.asset_kind,
			}
		}
		types[i] = {
			id       = u64(info.id),
			name     = info.name,
			category = info.category,
			size     = u32(info.size),
			fields   = infos,
		}
	}
	return {types = types}
}

#assert(len(ecs.Field_Kind) == len(link.Field_Kind))
#assert(int(ecs.Field_Kind.Entity) == int(link.Field_Kind.Entity))
#assert(int(ecs.Field_Kind.Enum) == int(link.Field_Kind.Enum))
#assert(int(ecs.Field_Kind.Asset) == int(link.Field_Kind.Asset))
#assert(int(ecs.Field_Kind.Vector2) == int(link.Field_Kind.Vector2))
#assert(int(ecs.Field_Kind.Text) == int(link.Field_Kind.Text))
#assert(len(render.Debug_View) == len(link.Debug_View))
#assert(int(render.Debug_View.Shadow_Cascades) == int(link.Debug_View.Shadow_Cascades))
#assert(int(render.Debug_View.Luminance) == int(link.Debug_View.Luminance))
#assert(int(render.Debug_View.Lod_Depth) == int(link.Debug_View.Lod_Depth))
#assert(int(render.Debug_View.Emission) == int(link.Debug_View.Emission))
#assert(int(render.Debug_View.Gi_Probes) == int(link.Debug_View.Gi_Probes))
#assert(int(render.Debug_View.Quad_Overdraw) == int(link.Debug_View.Quad_Overdraw))
#assert(int(render.Debug_View.Shadow_Virtual) == int(link.Debug_View.Shadow_Virtual))
#assert(int(render.Debug_View.Roughness) == int(link.Debug_View.Roughness))
#assert(int(render.Debug_View.Reflection_Probes) == int(link.Debug_View.Reflection_Probes))
#assert(int(render.Debug_View.Reflections) == int(link.Debug_View.Reflections))
#assert(int(render.Debug_View.Clouds) == int(link.Debug_View.Clouds))
#assert(
	int(render.Debug_View.Shadow_Virtual_Invalidated) ==
	int(link.Debug_View.Shadow_Virtual_Invalidated),
)
#assert(int(render.Debug_View.Circle_Of_Confusion) == int(link.Debug_View.Circle_Of_Confusion))
#assert(int(render.Debug_View.Fume_Rate) == int(link.Debug_View.Fume_Rate))
#assert(int(render.Debug_View.Fumes) == int(link.Debug_View.Fumes))
