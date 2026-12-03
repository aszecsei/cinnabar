package render

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:slice"

import "cinnabar:core"
import "cinnabar:core/gpu"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// The fumes' shadows (see docs/rendering/fumes.md#shadows). Each light that reaches a volume that casts gets a shadow
// view: a square slot of the fumes' own atlas, which holds, at each texel, the optical depth of the volumes along the
// texel's ray from the light and four power moments of where along the ray that depth is. A lookup at any point solves
// them for the share of the light that reaches the point, as the transparency does at each pixel, turned to face the
// light (see fume_shadow.hlsli). light_falloff takes it, so a volume shadows itself, the other volumes, the world, the
// fog and the sprites.
//
// Each frame, the frame's own view plans the views: which lights have one, the slot of each, and which views are due
// because what they hold changed. The most important of the due views march, up to the budget, and a commit makes each
// ready with its record when the frame executes. A due view that does not march keeps its old record and its old
// texels, so its shadow is a few frames old, and in the right place for what it shows.

FUME_SHADOW_SHADER :: #load("../content/shaders/fume_shadow_march.hlsl.meta", string)

// The most casters that a shadow view marches, the nearest first.
FUME_SHADOW_CASTERS :: 8
// The most shadow views, which Fume_Shadow_Params.views is at most.
MAX_FUME_SHADOW_VIEWS :: 32
// A light with a view has the view's index plus 1 in these 8 bits of its flags, above the flags that Light_Flag names.
// Match FUME_SHADOW_VIEW_SHIFT in fume_shadow.hlsli.
FUME_SHADOW_VIEW_SHIFT :: 16
FUME_SHADOW_VIEW_MASK :: u32(0xff) << FUME_SHADOW_VIEW_SHIFT
// The atlas's zeroth moment, the optical depth, and its four moments. The march rounds the zeroth to a half float
// itself, so that the four over it are those that it summed (see fume_shadow_store).
FUME_SHADOW_ZEROTH_FORMAT :: gpu.Format.R16_Float
FUME_SHADOW_MOMENTS_FORMAT :: gpu.Format.RGBA32_Float
// How far the lookup pulls the moments toward an even spread of depths, and the share of the weight at a point's own
// depth that dims it: the screen's moments' constants until the shadows' moments are quantized. Match fume_shadow.hlsli.
FUME_SHADOW_BIAS :: 5e-7
FUME_SHADOW_BIAS_VECTOR :: [4]f32{0, 0.375, 0, 0.375}
FUME_SHADOW_OVERESTIMATION :: 0.25
// Below this optical depth, the lookup finds no smoke between a point and the light: that of an opacity of 0.001.
FUME_SHADOW_MIN :: 0.00100050033
// The largest value of a half float, which the march clamps the zeroth moment to.
@(private = "file")
HALF_MAX :: 65504

// Fume_Shadow_Params are the shadows' at a level: the atlas's side, the smallest and the largest slot, the most views
// and the most that march in a frame, and the march's step, in voxels of the copy that it reads, with the most steps
// that a ray takes through a caster, which the step grows past.
Fume_Shadow_Params :: struct {
	atlas:    int,
	min_slot: int,
	max_slot: int,
	views:    int,
	updates:  int,
	step:     f32,
	steps:    u32,
}

// Each level's shadows (see docs/rendering/fumes.md#levels). The frame's own view's level chooses them for every view.
// Each level's views are at most MAX_FUME_SHADOW_VIEWS, which fume_shadows_init checks.
@(rodata)
FUME_SHADOW_PARAMS := [Quality_Level]Fume_Shadow_Params {
	.Low = {
		atlas = 512,
		min_slot = 64,
		max_slot = 128,
		views = 8,
		updates = 4,
		step = 2,
		steps = 128,
	},
	.Medium = {
		atlas = 1024,
		min_slot = 64,
		max_slot = 256,
		views = 16,
		updates = 8,
		step = 2,
		steps = 128,
	},
	.High = {
		atlas = 1024,
		min_slot = 64,
		max_slot = 256,
		views = 24,
		updates = 12,
		step = 2,
		steps = 128,
	},
	.Ultra = {
		atlas = 2048,
		min_slot = 128,
		max_slot = 512,
		views = 32,
		updates = 16,
		step = 2,
		steps = 128,
	},
}

// Fume_Shadow_Kind is a view's shape. Matches FUME_SHADOW_DIRECTIONAL, FUME_SHADOW_SPOT and FUME_SHADOW_POINT in
// fume_shadow_view.hlsli.
Fume_Shadow_Kind :: enum u32 {
	// An orthographic square around the casters' boxes, whose depth runs from the nearest of them to the farthest.
	Directional,
	// A square perspective view as wide as the cone, whose depth is the distance from the light over its range.
	Spot,
	// One octahedral map of every direction, from a point light, or from an area light's middle.
	Point,
}

// Fume_Shadow_World is a view in the world: its kind, where it starts (a directional view's near side at its middle,
// or the light), its axes, its scale (over a directional view's half side, or over the tangent of a spot's half angle)
// and the depth that its moments span. A ready view keeps it, so a move of the render origin changes no texel, and
// each view of a frame writes its record relative to its own camera.
Fume_Shadow_World :: struct {
	kind:    Fume_Shadow_Kind,
	origin:  ecs.World_Position,
	right:   [3]f32,
	up:      [3]f32,
	forward: [3]f32,
	scale:   f32,
	depth:   f32,
}

// Fume_Shadow_Shape is what a light's view is made from before its slot's size is known: a directional view's axes and
// its casters' boxes along them, relative to the render origin, or a spot or a point light's place, axes, scale and
// range.
Fume_Shadow_Shape :: struct {
	kind:    Fume_Shadow_Kind,
	origin:  ecs.World_Position,
	right:   [3]f32,
	up:      [3]f32,
	forward: [3]f32,
	low:     [3]f32,
	high:    [3]f32,
	scale:   f32,
	depth:   f32,
}

// Fume_Caster_Key is what a caster gives a view: its entity, its pose, its asset, the frame that it draws, its blob's
// version, the copy's mip and its density. The asset is in it since every asset's first version is 1, so a renderer
// whose asset changes to another that is resident at once would otherwise keep its key.
Fume_Caster_Key :: struct {
	entity:  ecs.Entity,
	pose:    ecs.Transform,
	fume:    format.Guid,
	frame:   u32,
	version: u32,
	mip:     u32,
	density: f32,
}

// Fume_Shadow_Key is what a view holds: the view, and its casters. A view whose key is not the plan's is due.
Fume_Shadow_Key :: struct {
	view:    Fume_Shadow_World,
	casters: [FUME_SHADOW_CASTERS]Fume_Caster_Key,
	count:   int,
}

// Fume_View_Slot is a shadow view's state: free (nil); pending, a view that has a slot and has not marched yet, whose
// light is not flagged; or ready, with the view as it was marched and the key of what it holds. commit_fume_shadows is
// its one writer, when a frame executes, so a frame that fails leaves every slot as it was. The one exception is a new
// atlas that goes, which frees every slot with the texels that it held (change_fume_shadow_atlas).
Fume_View_Slot :: union {
	Fume_View_Pending,
	Fume_View_Ready,
}

// Fume_Shadow_Light is the light that owns a slot: its entity and its type, since an entity can have a light of each
// type, and each has a view of its own.
Fume_Shadow_Light :: struct {
	entity: ecs.Entity,
	type:   Light_Type,
}

Fume_View_Pending :: struct {
	light: Fume_Shadow_Light,
	slot:  Atlas_Slot,
}

// Fume_View_Ready is a view whose texels hold its key, as marched in frame marched.
Fume_View_Ready :: struct {
	light:   Fume_Shadow_Light,
	slot:    Atlas_Slot,
	key:     Fume_Shadow_Key,
	marched: u64,
}

// Fume_Shadows is the shadows' state between frames, in Fumes: the march's pipeline, the atlas, made when a light first
// wants a view, the own view's level's parameters, which every view's records take, the views' slots and the stats of
// the last frame that executed.
Fume_Shadows :: struct {
	march:          Shader_Pipeline,
	// nil until a light first wants a view. change_fume_shadow_atlas is its one writer.
	atlas:          Maybe(Fume_Shadow_Atlas),
	params:         Fume_Shadow_Params,
	slots:          [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot,
	frame:          u64,
	stats:          Fume_Shadow_Stats,
	// Logged once: a view with more casters than it marches.
	casters_logged: bool,
}

// Fume_Shadow_Stats are a plan's views: those with a slot, those whose lights are flagged and those that wait for
// their first march, the views that march, the views that want a slot and found none, and the most frames that a
// flagged view's texels are old.
Fume_Shadow_Stats :: struct {
	views:   int,
	ready:   int,
	pending: int,
	marched: int,
	dropped: int,
	wait:    u64,
}

// Fume_Shadow_Want is a light that wants a view, in its order of importance: the light and its record in the own view's
// lights, its casters' coverage of the screen, its shape, and its casters, with their places in the frame's shown
// renderers.
Fume_Shadow_Want :: struct {
	light:    Fume_Shadow_Light,
	record:   int,
	coverage: f32,
	shape:    Fume_Shadow_Shape,
	casters:  [FUME_SHADOW_CASTERS]Fume_Caster_Key,
	shown:    [FUME_SHADOW_CASTERS]int,
	count:    int,
}

// Fume_Shadow_Outcome is what the plan does with a want: no slot, a slot that waits for its first march with its light
// not flagged, a ready view that keeps its texels, or a view that marches this frame. A light is flagged when its view
// is kept or marches.
Fume_Shadow_Outcome :: enum u8 {
	Dropped,
	Pending,
	Kept,
	Marches,
}

// Fume_Shadow_Planned is what the plan gives a want: its outcome, its slot's index and its slot of the atlas, but for
// Dropped, the view that its record gives, and whether its slot's old texels were valid for it.
Fume_Shadow_Planned :: struct {
	outcome: Fume_Shadow_Outcome,
	slot:    int,
	atlas:   Atlas_Slot,
	view:    Fume_Shadow_World,
	valid:   bool,
}

// Fume_Shadow_Plan is a frame's plan: the slots that the commit makes, what each want gets, and the stats.
Fume_Shadow_Plan :: struct {
	next:    [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot,
	planned: []Fume_Shadow_Planned,
	stats:   Fume_Shadow_Stats,
}

// Fume_Shadow_View matches Fume_Shadow_View in fume_shadow_view.hlsli: a view relative to a camera. rect is the UV of
// the slot's first texel's middle and from it to the last's, and size the slot's side in texels.
Fume_Shadow_View :: struct {
	origin:  [3]f32,
	kind:    Fume_Shadow_Kind,
	right:   [3]f32,
	scale:   f32,
	up:      [3]f32,
	depth:   f32,
	forward: [3]f32,
	size:    u32,
	rect:    [4]f32,
}

#assert(size_of(Fume_Shadow_View) == 80)

// Fume_Shadow_Push matches Fume_Shadow_Push in fume_shadow_march.hlsl.
@(private = "file")
Fume_Shadow_Push :: struct {
	corner:         [2]u32,
	pool:           u32,
	casters:        u32,
	casters_offset: u32,
	caster_count:   u32,
	views:          u32,
	views_offset:   u32,
	view:           u32,
	zeroth:         u32,
	moments:        u32,
	size:           u32,
	step:           f32,
	steps:          u32,
}

#assert(size_of(Fume_Shadow_Push) <= gpu.MAX_PUSH_CONSTANTS_SIZE)

// Fume_Shadow_March is a view that marches this frame: its slot's index and its slot of the atlas, and its casters'
// records relative to the own view's camera.
@(private = "file")
Fume_Shadow_March :: struct {
	view:    u32,
	slot:    Atlas_Slot,
	casters: gpu.Upload,
	count:   u32,
}

// Fume_Shadow_Frame is a view's shadows this frame, in frame memory: the atlas in its graph, 0 without views, and its
// views' records relative to its camera, by slot. The own view also has its plan, the wants that it planned from, and
// the views that march.
@(private)
Fume_Shadow_Frame :: struct {
	renderer: ^Renderer,
	// The view's lights read no view (begin_fume_shadows' hidden). The own view may still march the views for the
	// others, but its light loop neither binds nor reads the atlas.
	hidden:   bool,
	zeroth:   Texture,
	moments:  Texture,
	views:    gpu.Upload,
	plan:     Fume_Shadow_Plan,
	wants:    []Fume_Shadow_Want,
	marches:  []Fume_Shadow_March,
	pool:     Buffer,
}

fume_shadows_init :: proc(s: ^Fume_Shadows) {
	s.march = shader_pipeline(FUME_SHADOW_SHADER)
	for p in FUME_SHADOW_PARAMS {
		assert(
			p.views <= MAX_FUME_SHADOW_VIEWS,
			"render: a level has more fume shadow views than there are slots",
		)
	}
}

fume_shadows_destroy :: proc(s: ^Fume_Shadows, platform: ^core.Platform_API) {
	change_fume_shadow_atlas(s, platform, nil)
	destroy_shader_pipeline(&s.march, platform)
	s^ = {}
}

// fume_shadow_view_of is the index of a light's view, from its flags, or -1 without one.
fume_shadow_view_of :: proc(record: Light_Record) -> int {
	return int((transmute(u32)record.flags & FUME_SHADOW_VIEW_MASK) >> FUME_SHADOW_VIEW_SHIFT) - 1
}

// set_fume_shadow_view flags a light with its view's index, or clears the flag with -1. The flags that Light_Flag
// names do not change.
set_fume_shadow_view :: proc(record: ^Light_Record, view: int) {
	bits := transmute(u32)record.flags &~ FUME_SHADOW_VIEW_MASK
	if view >= 0 {
		bits |= u32(view + 1) << FUME_SHADOW_VIEW_SHIFT
	}
	record.flags = transmute(bit_set[Light_Flag;u32])bits
}

// fume_shadow_atlas_params are the Shadow_Params that atlas_place takes for the fumes' atlas: its side and its slots'.
fume_shadow_atlas_params :: proc(p: Fume_Shadow_Params) -> Shadow_Params {
	return {atlas = p.atlas, cell = p.max_slot, min_slot = p.min_slot, max_slot = p.max_slot}
}

// fume_shadow_world is a light's view at its slot's size. A directional view's square is the casters' boxes along the
// light, with a margin of two texels, its half side in whole sixteenths of a meter, and its middle snapped to its
// texels in the render origin's space, as a cascade's is, so its texels stay still while its casters do. Its depth runs
// from the nearest of the boxes to the farthest, in whole sixteenths of a meter, with one more on each side.
fume_shadow_world :: proc(shape: Fume_Shadow_Shape, size: int) -> (w: Fume_Shadow_World) {
	w.kind, w.right, w.up, w.forward = shape.kind, shape.right, shape.up, shape.forward
	w.origin, w.scale, w.depth = shape.origin, shape.scale, shape.depth
	if shape.kind != .Directional {
		return
	}
	spans := f32(max(size, 2) - 1)
	extent := max(shape.high.x - shape.low.x, shape.high.y - shape.low.y) * 0.5
	half := max(math.ceil((extent + 4 * extent / spans) * 16) / 16, 1.0 / 16)
	texel := 2 * half / spans
	middle := (shape.low.xy + shape.high.xy) * 0.5
	snapped := [2]f32{math.round(middle.x / texel) * texel, math.round(middle.y / texel) * texel}
	near := math.floor(shape.low.z * 16) / 16 - 1.0 / 16
	far := math.ceil(shape.high.z * 16) / 16 + 1.0 / 16
	w.origin = ecs.position_offset(
		shape.origin,
		shape.right * snapped.x + shape.up * snapped.y + shape.forward * near,
	)
	w.scale, w.depth = 1 / half, far - near
	return
}

// fume_shadow_view_record is a view's record relative to a camera, in its slot of an atlas of a side.
fume_shadow_view_record :: proc(
	w: Fume_Shadow_World,
	slot: Atlas_Slot,
	atlas: int,
	camera: ecs.World_Position,
) -> Fume_Shadow_View {
	side := f32(atlas)
	return {
		origin = ecs.position_sub(w.origin, camera),
		kind = w.kind,
		right = w.right,
		scale = w.scale,
		up = w.up,
		depth = w.depth,
		forward = w.forward,
		size = u32(slot.size),
		rect = {
			(f32(slot.x) + 0.5) / side,
			(f32(slot.y) + 0.5) / side,
			f32(slot.size - 1) / side,
			f32(slot.size - 1) / side,
		},
	}
}

// fume_view_slot_light is a slot's light and its slot of the atlas, false for a free slot.
@(private = "file")
fume_view_slot_light :: proc(
	s: Fume_View_Slot,
) -> (
	light: Fume_Shadow_Light,
	slot: Atlas_Slot,
	ok: bool,
) {
	switch v in s {
	case Fume_View_Pending:
		return v.light, v.slot, true
	case Fume_View_Ready:
		return v.light, v.slot, true
	}
	return
}

// fume_shadow_plan is a frame's plan of the views from the slots as the last frame that executed left them, for the
// wants in their order of importance. It is pure, so a test runs it.
//
// - Each want keeps the slot of its light, and atlas_place gives it its slot of the atlas, by its coverage. A want that
//   finds no room has no view, and a light that wants none frees its slot.
// - A view is due when its texels do not hold its key: it is pending, its slot of the atlas moved, or its key changed.
// - The due views march up to p.updates: first those whose texels are not valid, by importance, since a moved view's
//   old texels may be another's now; then the ready ones, by their weight, 1 over their place in the order plus 1,
//   times the frames since they marched, so the least important march too, less often.
// - A ready view that does not march keeps its old record, and its light is flagged. A view without valid texels that
//   does not march is pending, and its light is not.
fume_shadow_plan :: proc(
	slots: ^[MAX_FUME_SHADOW_VIEWS]Fume_View_Slot,
	p: Fume_Shadow_Params,
	wants: []Fume_Shadow_Want,
	frame: u64,
	allocator := context.allocator,
) -> (
	plan: Fume_Shadow_Plan,
) {
	plan.planned = make([]Fume_Shadow_Planned, len(wants), allocator)
	sp := fume_shadow_atlas_params(p)
	held := make([]int, len(wants), context.temp_allocator)
	takers := make([]Atlas_Taker, len(wants), context.temp_allocator)
	claimed: [MAX_FUME_SHADOW_VIEWS]bool
	for want, i in wants {
		held[i] = -1
		takers[i] = {
			coverage = want.coverage,
			faces    = 1,
		}
		for slot, j in slots {
			light, atlas, ok := fume_view_slot_light(slot)
			if ok && light == want.light && !claimed[j] {
				held[i], takers[i].held[0], claimed[j] = j, atlas, true
				break
			}
		}
	}
	grid := atlas_grid(sp, 0)
	placed, moved := atlas_place(&grid, sp, takers, context.temp_allocator)
	used: [MAX_FUME_SHADOW_VIEWS]bool
	for &planned, i in plan.planned {
		planned.slot = -1
		if placed[i][0].size > 0 && held[i] >= 0 {
			planned.slot = held[i]
			used[held[i]] = true
		}
	}
	for &planned, i in plan.planned {
		if placed[i][0].size == 0 || held[i] >= 0 {
			continue
		}
		for j in 0 ..< MAX_FUME_SHADOW_VIEWS {
			if !used[j] {
				planned.slot = j
				used[j] = true
				break
			}
		}
	}
	Due :: struct {
		want:  int,
		valid: bool,
		score: f32,
	}
	dues := make([dynamic]Due, 0, len(wants), context.temp_allocator)
	keys := make([]Fume_Shadow_Key, len(wants), context.temp_allocator)
	for &planned, i in plan.planned {
		if planned.slot < 0 {
			continue
		}
		planned.atlas = placed[i][0]
		want := wants[i]
		keys[i] = {
			view    = fume_shadow_world(want.shape, int(planned.atlas.size)),
			casters = want.casters,
			count   = want.count,
		}
		ready, is_ready := slots[planned.slot].(Fume_View_Ready)
		planned.valid = held[i] == planned.slot && is_ready && !moved[i]
		if planned.valid && ready.key == keys[i] {
			planned.outcome, planned.view = .Kept, ready.key.view
			continue
		}
		due := Due {
			want  = i,
			valid = planned.valid,
		}
		if planned.valid {
			due.score = f32(frame - ready.marched) / f32(i + 1)
		}
		append(&dues, due)
	}
	slice.sort_by(dues[:], proc(a, b: Due) -> bool {
		if a.valid != b.valid {
			return !a.valid
		}
		if a.score != b.score {
			return a.score > b.score
		}
		return a.want < b.want
	})
	for due, k in dues {
		planned := &plan.planned[due.want]
		switch {
		case k < p.updates:
			planned.outcome, planned.view = .Marches, keys[due.want].view
		case due.valid:
			planned.outcome, planned.view = .Kept, slots[planned.slot].(Fume_View_Ready).key.view
		case:
			planned.outcome = .Pending
		}
	}
	for planned, i in plan.planned {
		switch planned.outcome {
		case .Dropped:
		case .Pending:
			plan.next[planned.slot] = Fume_View_Pending {
				light = wants[i].light,
				slot  = planned.atlas,
			}
		case .Kept:
			plan.next[planned.slot] = slots[planned.slot]
		case .Marches:
			plan.next[planned.slot] = Fume_View_Ready {
				light   = wants[i].light,
				slot    = planned.atlas,
				key     = keys[i],
				marched = frame,
			}
		}
	}
	plan.stats = fume_shadow_plan_stats(plan, frame)
	return
}

// fume_shadow_plan_stats are a plan's stats, from what it gives each want and the slots that it makes.
@(private = "file")
fume_shadow_plan_stats :: proc(plan: Fume_Shadow_Plan, frame: u64) -> (stats: Fume_Shadow_Stats) {
	for planned in plan.planned {
		switch planned.outcome {
		case .Dropped:
			stats.dropped += 1
		case .Pending:
			stats.pending += 1
		case .Kept:
			stats.ready += 1
		case .Marches:
			stats.ready += 1
			stats.marched += 1
		}
	}
	stats.views = stats.ready + stats.pending
	for slot in plan.next {
		if ready, ok := slot.(Fume_View_Ready); ok {
			stats.wait = max(stats.wait, frame - ready.marched)
		}
	}
	return
}

// demote_fume_shadow_march is the one way that a view the plan marches does not march after all, as when its casters'
// records find no room: it keeps its slot's old texels when they were valid for it, and waits as pending otherwise.
@(private = "file")
demote_fume_shadow_march :: proc(
	plan: ^Fume_Shadow_Plan,
	slots: ^[MAX_FUME_SHADOW_VIEWS]Fume_View_Slot,
	want: Fume_Shadow_Want,
	i: int,
	frame: u64,
) {
	planned := &plan.planned[i]
	if planned.valid {
		planned.outcome = .Kept
		planned.view = slots[planned.slot].(Fume_View_Ready).key.view
		plan.next[planned.slot] = slots[planned.slot]
	} else {
		planned.outcome = .Pending
		plan.next[planned.slot] = Fume_View_Pending {
			light = want.light,
			slot  = planned.atlas,
		}
	}
	plan.stats = fume_shadow_plan_stats(plan^, frame)
}

// Fume_Caster_Box is a caster's sequence's box in the world: its middle, its half size along its pose's axes, and its
// pose's rotation.
@(private = "file")
Fume_Caster_Box :: struct {
	shown:    int,
	center:   ecs.World_Position,
	half:     [3]f32,
	rotation: quaternion128,
}

// fume_shadow_wants are the lights that want a view this frame, in the own view, in their order: the directional
// lights first, then the others by their light in view, as assign_shadows ranks them, up to p.views. A light wants one
// when it has light, its Light_Options leave fume_shadows on, and its reach meets the box of a shown renderer that
// casts: a directional light's, the casters within the shadows' distance of a view of the frame, and any other light's,
// the casters that its range's sphere meets. Whether it casts the meshes' shadows does not count.
@(private = "file")
fume_shadow_wants :: proc(
	f: ^Frame,
	shown: []Fume_Shown,
	p: Fume_Shadow_Params,
) -> []Fume_Shadow_Want {
	r := f.renderer
	fs := &r.fumes.shadows
	lf := f.lights
	allocator := r.platform.frame_allocator
	boxes := make([dynamic]Fume_Caster_Box, allocator)
	for s, i in shown {
		// A caster with no volume, as at a scale of about 0, would take a caster's place and widen a directional view.
		if !s.cast_shadows || !fume_shown_drawable(s) {
			continue
		}
		local, half := fume_local_box(s.bounds_min, s.bounds_max, s.pose.scale)
		center := ecs.position_offset(
			s.pose.position,
			linalg.quaternion128_mul_vector3(s.pose.rotation, local),
		)
		append(&boxes, Fume_Caster_Box{i, center, half, s.pose.rotation})
	}
	if len(boxes) == 0 || lf == nil {
		return nil
	}
	distance := f.shadow_settings.distance > 0 ? f.shadow_settings.distance : SHADOW_DISTANCE
	cameras := make([dynamic]ecs.World_Position, allocator)
	append(&cameras, f.view.position)
	if f.world != nil {
		append(&cameras, ..f.world.cameras)
	}
	lod, near := lod_scale(f.view, f.size.y, 1)
	_, flat := f.view.projection.(Orthographic)
	sp := fume_shadow_atlas_params(p)
	origin := r.scene.origin

	Ranked :: struct {
		want:       Fume_Shadow_Want,
		importance: f32,
	}
	Near :: struct {
		box:      int,
		distance: f32,
		entity:   ecs.Entity,
	}
	ranked := make([dynamic]Ranked, allocator)
	near_boxes := make([dynamic]Near, allocator)
	for record, i in lf.records {
		if max(record.color.r, record.color.g, record.color.b) <= 0 ||
		   !lf.options[i].fume_shadows {
			continue
		}
		clear(&near_boxes)
		for box, b in boxes {
			d: f32
			if record.type == .Directional {
				d = math.F32_MAX
				for camera in cameras {
					d = min(
						d,
						fume_box_distance(
							ecs.position_sub(box.center, camera),
							box.half,
							box.rotation,
						),
					)
				}
				// Written so that a distance that is not a number is out of reach.
				if !(d <= distance) {
					continue
				}
			} else {
				d = fume_box_distance(
					ecs.position_sub(box.center, lf.positions[i]),
					box.half,
					box.rotation,
				)
				if !(d <= record.range) {
					continue
				}
			}
			append(&near_boxes, Near{b, d, shown[box.shown].entity})
		}
		if len(near_boxes) == 0 {
			continue
		}
		slice.sort_by(near_boxes[:], proc(a, b: Near) -> bool {
			return a.distance < b.distance || (a.distance == b.distance && a.entity < b.entity)
		})
		if len(near_boxes) > FUME_SHADOW_CASTERS && !fs.casters_logged {
			log.warnf(
				"render: a light reaches more than %d fume renderers that cast shadows, so the farthest do not shadow its light",
				FUME_SHADOW_CASTERS,
			)
			fs.casters_logged = true
		}
		want := Fume_Shadow_Want {
			light  = {lf.entities[i], record.type},
			record = i,
		}
		// A point view has no axes of its own, so its key has none that can change.
		want.shape = {
			kind    = .Point,
			origin  = lf.positions[i],
			right   = {1, 0, 0},
			up      = {0, 1, 0},
			forward = {0, 0, 1},
			scale   = 1,
			depth   = record.range,
		}
		#partial switch record.type {
		case .Directional:
			forward := linalg.normalize(record.direction)
			want.shape.right, want.shape.up = light_basis(forward)
			want.shape.kind, want.shape.origin, want.shape.forward = .Directional, origin, forward
			want.shape.low = {math.F32_MAX, math.F32_MAX, math.F32_MAX}
			want.shape.high = -want.shape.low
		case .Spot:
			forward := linalg.normalize(record.direction)
			want.shape.right, want.shape.up = light_basis(forward)
			// The cone's half angle is where the falloff reaches 0: cos = -offset / scale.
			cone := math.acos(clamp(-record.spot_offset / record.spot_scale, -1, 1))
			want.shape.kind, want.shape.forward = .Spot, forward
			want.shape.scale = 1 / math.tan(clamp(cone, 1e-4, math.to_radians(f32(85))))
		}
		right, up, forward := want.shape.right, want.shape.up, want.shape.forward
		// The key keeps the nearest casters in their entities' order, so a camera that moves, and changes which caster is
		// nearer to it, does not make a directional view due.
		chosen := near_boxes[:min(len(near_boxes), FUME_SHADOW_CASTERS)]
		slice.sort_by(chosen, proc(a, b: Near) -> bool {
			return a.entity < b.entity
		})
		for n in chosen {
			box := boxes[n.box]
			s := shown[box.shown]
			want.casters[want.count] = {
				entity  = s.entity,
				pose    = s.pose,
				fume    = s.fume,
				frame   = s.index,
				version = s.version,
				mip     = s.mip,
				density = s.density,
			}
			want.shown[want.count] = box.shown
			want.count += 1
			at := ecs.position_sub(box.center, f.view.position)
			want.coverage = max(
				want.coverage,
				atlas_light_coverage(
					at,
					linalg.length(box.half),
					math.PI / 2,
					lod,
					near,
					flat,
					sp,
				),
			)
			if record.type == .Directional {
				middle := ecs.position_sub(box.center, origin)
				for c in fume_box_corners(middle, box.half, box.rotation) {
					q := [3]f32{linalg.dot(c, right), linalg.dot(c, up), linalg.dot(c, forward)}
					want.shape.low = linalg.min(want.shape.low, q)
					want.shape.high = linalg.max(want.shape.high, q)
				}
			}
		}
		importance: f32
		if record.type != .Directional {
			importance =
				max(record.color.r, record.color.g, record.color.b) /
				max(linalg.length2(record.position), 1)
		}
		append(&ranked, Ranked{want, importance})
	}
	// The directional lights come first in the lights' order, and keep it, since their importance is 0.
	slice.stable_sort_by(ranked[:], proc(a, b: Ranked) -> bool {
		directional_a := a.want.shape.kind == .Directional
		directional_b := b.want.shape.kind == .Directional
		if directional_a != directional_b {
			return directional_a
		}
		return a.importance > b.importance
	})
	wants := make([]Fume_Shadow_Want, min(len(ranked), p.views), allocator)
	for &want, i in wants {
		want = ranked[i].want
	}
	return wants
}

// Fume_Shadow_Atlas is the atlas's two textures, the zeroth moment's and the four moments', and the side that they were
// made at.
Fume_Shadow_Atlas :: struct {
	zeroth:  gpu.Texture,
	moments: gpu.Texture,
	size:    int,
}

// change_fume_shadow_atlas is the one writer of the atlas. An atlas that goes destroys its textures, which the GPU
// releases once it is done with them, and every slot's view goes with it, since its texels were in them, with the stats
// of those views. That is no work of a frame, so it does not wait for a commit: a frame that fails leaves the slots
// free, with no atlas.
@(private = "file")
change_fume_shadow_atlas :: proc(
	s: ^Fume_Shadows,
	platform: ^core.Platform_API,
	atlas: Maybe(Fume_Shadow_Atlas),
) {
	if old, made := s.atlas.?; made {
		platform.gpu_destroy_texture(old.zeroth)
		platform.gpu_destroy_texture(old.moments)
		s.slots, s.stats = {}, {}
	}
	s.atlas = atlas
}

// follow_fume_shadow_level takes the own view's level's parameters. An atlas of another size goes, and is made again at
// the new size when a light next wants a view.
@(private = "file")
follow_fume_shadow_level :: proc(
	s: ^Fume_Shadows,
	platform: ^core.Platform_API,
	p: Fume_Shadow_Params,
) {
	if atlas, made := s.atlas.?; made && atlas.size != p.atlas {
		change_fume_shadow_atlas(s, platform, nil)
	}
	s.params = p
}

// ensure_fume_shadow_atlas makes the atlas's two textures when a light first wants a view. It is false while they cannot
// be made.
@(private = "file")
ensure_fume_shadow_atlas :: proc(r: ^Renderer, p: Fume_Shadow_Params) -> bool {
	s := &r.fumes.shadows
	if _, made := s.atlas.?; made {
		return true
	}
	size := u32(p.atlas)
	texture :: proc(r: ^Renderer, size: u32, format: gpu.Format, label: string) -> gpu.Texture {
		return r.platform.gpu_create_texture(
			{size = {size, size}, format = format, usage = {.Sampled, .Storage}, label = label},
			nil,
		)
	}
	zeroth := texture(r, size, FUME_SHADOW_ZEROTH_FORMAT, "fume shadow zeroth")
	moments := texture(r, size, FUME_SHADOW_MOMENTS_FORMAT, "fume shadow moments")
	if zeroth == {} || moments == {} {
		for t in ([2]gpu.Texture{zeroth, moments}) {
			if t != {} {
				r.platform.gpu_destroy_texture(t)
			}
		}
		return false
	}
	change_fume_shadow_atlas(s, r.platform, Fume_Shadow_Atlas{zeroth, moments, p.atlas})
	return true
}

// fume_shadows_read is whether one of the extra views that draw reads the fumes' shadow views: one with neither its
// Shadows nor its Fumes toggle off.
@(private)
fume_shadows_read :: proc(views: []Extra_View) -> bool {
	for v in views {
		if v.disable & {.Shadows, .Fumes} == {} {
			return true
		}
	}
	return false
}

// begin_fume_shadows gives a view its lights' shadow views of the fumes, after begin_fumes and before the lights are
// uploaded. The frame's own view plans them, and its commit makes the plan the slots' state when the frame executes,
// also when no light wants a view, as without casters or without the march's pipeline: then every slot is free. Each
// view flags the lights that have a view with its index, and writes the views' records relative to its camera: the own
// view from its plan, and the other views from the slots as the own view's commit left them, so they read the atlas as
// the own view left it. No view flags a light whose Light_Options turn fume_shadows off. A view with hidden, the
// viewport's Shadows or Fumes toggle off, flags no light, so it reads no view. The own view still plans and marches
// them for the other views, unless read is false: no view of the frame reads them, so it plans none and frees every
// slot, as without casters.
@(private)
begin_fume_shadows :: proc(f: ^Frame, hidden: bool, read: bool) {
	r := f.renderer
	s := &r.fumes.shadows
	platform := r.platform
	if !f.extra {
		follow_fume_shadow_level(s, platform, FUME_SHADOW_PARAMS[f.fume_settings.level])
	}
	p := s.params
	sf := new(Fume_Shadow_Frame, platform.frame_allocator)
	sf.renderer, sf.hidden = r, hidden
	f.fume_shadows = sf
	lf := f.lights
	records := make([]Fume_Shadow_View, MAX_FUME_SHADOW_VIEWS, platform.frame_allocator)
	count := 0
	if f.extra {
		if lf == nil || hidden {
			return
		}
		for slot, j in s.slots {
			ready := slot.(Fume_View_Ready) or_continue
			for &record, i in lf.records {
				// After an own view that failed, a light whose fume_shadows went off still has its ready slot.
				if !lf.options[i].fume_shadows {
					continue
				}
				if (Fume_Shadow_Light{lf.entities[i], record.type}) == ready.light {
					set_fume_shadow_view(&record, j)
					records[j] = fume_shadow_view_record(
						ready.key.view,
						ready.slot,
						p.atlas,
						f.view.position,
					)
					count = j + 1
				}
			}
		}
	} else {
		s.frame += 1
		if read && f.world != nil && len(f.world.fumes) > 0 && pipeline_ready(platform, &s.march) {
			sf.wants = fume_shadow_wants(f, f.world.fumes, p)
			if len(sf.wants) > 0 && !ensure_fume_shadow_atlas(r, p) {
				sf.wants = nil
			}
		}
		sf.plan = fume_shadow_plan(&s.slots, p, sf.wants, s.frame, platform.frame_allocator)
		on_executed(f.graph, commit_fume_shadows, sf)
		fume_shadow_marches(f, sf)
		for planned, i in sf.plan.planned {
			if planned.outcome != .Kept && planned.outcome != .Marches {
				continue
			}
			if !hidden {
				set_fume_shadow_view(&lf.records[sf.wants[i].record], planned.slot)
			}
			records[planned.slot] = fume_shadow_view_record(
				planned.view,
				planned.atlas,
				p.atlas,
				f.view.position,
			)
			count = max(count, planned.slot + 1)
		}
	}
	// A hidden own view uploads the records only for its marches.
	if count == 0 || (hidden && len(sf.marches) == 0) {
		return
	}
	ok: bool
	if sf.views, ok = upload_bytes(platform, slice.to_bytes(records[:count])); !ok {
		// Without the records, no light reads a view and nothing marches. The own view's commit leaves the slots as the
		// last frame left them, since their texels still hold their keys.
		for &record in lf.records {
			set_fume_shadow_view(&record, -1)
		}
		if !f.extra {
			sf.wants, sf.marches = nil, nil
			sf.plan = {
				next  = s.slots,
				stats = s.stats,
			}
		}
		return
	}
	// The atlas rests in the storage layout that it is made in, as the cloud shadow map does. A slot's view is ready only
	// while the atlas that holds its texels is made.
	atlas := s.atlas.? or_else {}
	sf.zeroth = import_texture(f.graph, atlas.zeroth, .Storage)
	sf.moments = import_texture(f.graph, atlas.moments, .Storage)
}

// fume_shadow_marches finds the views that the own view's plan marches, with their casters' records relative to its
// camera. A caster whose scale is about 0 on an axis has no record, and adds nothing to the view. A view whose records
// find no room in the upload ring does not march (see demote_fume_shadow_march).
@(private = "file")
fume_shadow_marches :: proc(f: ^Frame, sf: ^Fume_Shadow_Frame) {
	r := f.renderer
	platform := r.platform
	marches := make([dynamic]Fume_Shadow_March, platform.frame_allocator)
	for planned, i in sf.plan.planned {
		if planned.outcome != .Marches {
			continue
		}
		want := sf.wants[i]
		casters: [FUME_SHADOW_CASTERS]Fume_Record
		count := 0
		for k in want.shown[:want.count] {
			casters[count] = fume_record(f.world.fumes[k], f.view.position) or_continue
			count += 1
		}
		march := Fume_Shadow_March {
			view  = u32(planned.slot),
			slot  = planned.atlas,
			count = u32(count),
		}
		if count > 0 {
			ok: bool
			if march.casters, ok = upload_bytes(platform, slice.to_bytes(casters[:count])); !ok {
				demote_fume_shadow_march(
					&sf.plan,
					&r.fumes.shadows.slots,
					want,
					i,
					r.fumes.shadows.frame,
				)
				continue
			}
		}
		append(&marches, march)
	}
	sf.marches = marches[:]
}

// commit_fume_shadows makes a frame's plan the slots' state, once the frame executes.
@(private = "file")
commit_fume_shadows :: proc(data: rawptr) {
	sf := (^Fume_Shadow_Frame)(data)
	s := &sf.renderer.fumes.shadows
	s.slots = sf.plan.next
	s.stats = sf.plan.stats
}

// fume_shadow_stats are the shadows' views as the last frame that executed planned them.
fume_shadow_stats :: proc(r: ^Renderer) -> Fume_Shadow_Stats {
	return r.fumes.shadows.stats
}

// fume_shadow_constants gives a view's Frame_Constants its shadow views of the fumes: none in a frame without them,
// as a preview's.
@(private)
fume_shadow_constants :: proc(c: ^Frame_Constants, f: ^Frame) {
	sf := f.fume_shadows
	if sf == nil || sf.zeroth == 0 || sf.hidden {
		return
	}
	atlas := f.renderer.fumes.shadows.atlas.? or_else {}
	r := f.renderer
	c.fume_shadow_zeroth = gpu.read_index(atlas.zeroth)
	c.fume_shadow_moments = gpu.read_index(atlas.moments)
	c.fume_shadow_sampler = gpu.sampler_index(r.post.sampler)
	c.fume_shadow_views, c.fume_shadow_views_offset =
		gpu.read_index(sf.views.buffer), sf.views.offset
}

// declare_fume_shadow declares that a pass reads the fumes' shadow atlas, which it does through the light loop
// (fume_shadow.hlsli), where it declares the cloud shadow's: the forward passes of the opaque, the transparent and the
// sorted surfaces, the sprites and the fumes' march (declare_lighting), the fog's injection (add_fog_passes), the global
// illumination's hit light (add_hit_light_passes) and the voxel cones' injection (add_gi_voxel_passes).
@(private)
declare_fume_shadow :: proc(f: ^Frame, p: Pass) {
	if sf := f.fume_shadows; sf != nil && sf.zeroth != 0 && !sf.hidden {
		read(f.graph, p, sf.zeroth)
		read(f.graph, p, sf.moments)
	}
}

// add_fume_shadow_passes adds the march of the views that the own view's plan marches, on the compute queue, after
// the ray scene's build and before the prepass. The views need only the volumes and the lights, so they run beside the
// prepass. Each view's casters' records are relative to the own view's camera, as its record is.
@(private)
add_fume_shadow_passes :: proc(f: ^Frame) {
	sf := f.fume_shadows
	if f.extra || sf == nil || sf.zeroth == 0 || len(sf.marches) == 0 {
		return
	}
	sf.pool = import_buffer(f.graph, fume_pool_buffer(&f.renderer.fumes))
	g := f.graph
	pass := add_compute_pass(g, "fume shadows", run_fume_shadows, sf, queue = .Compute)
	read(g, pass, sf.pool)
	write(g, pass, sf.zeroth)
	write(g, pass, sf.moments)
}

@(private = "file")
run_fume_shadows :: proc(ctx: ^Pass_Context) {
	sf := (^Fume_Shadow_Frame)(ctx.data)
	g := ctx.graph
	p := sf.renderer.fumes.shadows.params
	gpu.cmd_set_pipeline(ctx.cb, sf.renderer.fumes.shadows.march.pipeline)
	for m in sf.marches {
		push := Fume_Shadow_Push {
			corner       = {u32(m.slot.x), u32(m.slot.y)},
			pool         = gpu.read_index(gpu_buffer(g, sf.pool)),
			caster_count = m.count,
			views        = gpu.read_index(sf.views.buffer),
			views_offset = sf.views.offset,
			view         = m.view,
			zeroth       = gpu.write_index(gpu_texture(g, sf.zeroth)),
			moments      = gpu.write_index(gpu_texture(g, sf.moments)),
			size         = u32(m.slot.size),
			step         = p.step,
			steps        = p.steps,
		}
		if m.count > 0 {
			push.casters, push.casters_offset = gpu.read_index(m.casters.buffer), m.casters.offset
		}
		gpu.cmd_push_constants(ctx.cb, &push)
		size := u32(m.slot.size)
		gpu.cmd_dispatch(ctx.cb, groups({size, size}, 8))
	}
}

// fume_shadow_sum adds one step of the shadow march, of optical depth tau at depth z in [-1, 1], to a texel's zeroth
// moment and its four moments, as fume_shadow_march.hlsl does.
fume_shadow_sum :: proc(b0: ^f32, moments: ^[4]f32, tau, z: f32) {
	b0^ += tau
	z2 := z * z
	moments^ += [4]f32{z, z2, z2 * z, z2 * z2} * tau
}

// fume_shadow_store is what the shadow march stores for a texel's sums: its zeroth moment, rounded to a half float, and
// its four moments scaled by the same ratio, so that the four over the zeroth are those that it summed.
fume_shadow_store :: proc(b0: f32, moments: [4]f32) -> (stored: f32, scaled: [4]f32) {
	stored = f32(f16(min(b0, HALF_MAX)))
	if b0 > 0 {
		scaled = moments * (stored / b0)
	}
	return
}

// fume_shadow_transmittance is the share of light that gets through optical depth b0 in front of depth z, from its
// four moments, with the shadows' constants: transmittance_from in moments.hlsli, line by line, as fume_shadow takes
// it. 1 below FUME_SHADOW_MIN.
fume_shadow_transmittance :: proc(b0: f32, moments: [4]f32, z: f32) -> f32 {
	if b0 < FUME_SHADOW_MIN {
		return 1
	}
	b := moments / b0
	b += (FUME_SHADOW_BIAS_VECTOR - b) * FUME_SHADOW_BIAS
	l21_d11 := -b.x * b.y + b.z
	d11 := -b.x * b.x + b.y
	inverse_d11 := 1 / d11
	l21 := l21_d11 * inverse_d11
	squared_variance := -b.y * b.y + b.w
	d22 := -l21_d11 * l21 + squared_variance
	c := [3]f32{1, z, z * z}
	c.y -= b.x
	c.z -= b.y + l21 * c.y
	c.y *= inverse_d11
	c.z /= d22
	c.y -= l21 * c.z
	c.x -= c.y * b.x + c.z * b.y
	p := c.y / c.z
	q := c.x / c.z
	r := math.sqrt(max(p * p * 0.25 - q, 0))
	roots := [3]f32{z, -p * 0.5 - r, -p * 0.5 + r}
	weight := [3]f32{FUME_SHADOW_OVERESTIMATION, roots.y < z ? 1 : 0, roots.z < z ? 1 : 0}
	f01 := (weight.y - weight.x) / (roots.y - roots.x)
	f12 := (weight.z - weight.y) / (roots.z - roots.y)
	f012 := (f12 - f01) / (roots.z - roots.x)
	newton := f01 - f012 * roots.y
	polynomial := [3]f32{weight.x - newton * roots.x, newton - f012 * roots.x, f012}
	absorbance := polynomial.x + b.x * polynomial.y + b.y * polynomial.z
	return clamp(math.exp(-b0 * absorbance), 0, 1)
}
