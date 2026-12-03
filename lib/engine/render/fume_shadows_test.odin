package render

import "core:math"
import "core:testing"

import "cinnabar:engine/ecs"

// slab_shadow is what the shadow march stores for a texel's ray through an even slab from depth near to far, of optical
// depth depth, in steps, each sampled at its middle as fume_shadow_march.hlsl samples them.
@(private = "file")
slab_shadow :: proc(depth, near, far: f32, steps: int) -> (b0: f32, moments: [4]f32) {
	for k in 0 ..< steps {
		z := near + (far - near) * (f32(k) + 0.5) / f32(steps)
		fume_shadow_sum(&b0, &moments, depth / f32(steps), z)
	}
	return fume_shadow_store(b0, moments)
}

// A ray through an even slab of smoke, from z = -0.5 to 0.25 of the view's depth, as the shadow march sums and stores it
// and the lookup solves it: a point in front of the slab takes almost all of the light, a point past its far end takes
// the whole slab's transmittance, at any distance, and a point inside it a bound near the slab's share in front of it.
// The transmittance never grows with the depth.
@(test)
a_slabs_shadow_is_its_transmittance_in_front_of_it_inside_it_and_past_it :: proc(t: ^testing.T) {
	NEAR :: f32(-0.5)
	FAR :: f32(0.25)
	for depth in ([]f32{0.5, 2, 6}) {
		b0, moments := slab_shadow(depth, NEAR, FAR, 48)
		whole := math.exp(-depth)
		front := fume_shadow_transmittance(b0, moments, -0.9)
		testing.expectf(t, front > 0.99, "depth %v: %v in front of the slab", depth, front)
		// Just past the far end, the bound is still a little above it: 0.14 against 0.135 at a depth of 2 and z = 0.4.
		for z in ([]f32{0.6, 1}) {
			at := fume_shadow_transmittance(b0, moments, z)
			testing.expectf(
				t,
				abs(at - whole) <= 0.02 * whole + 1e-4,
				"depth %v: %v at %v, not %v",
				depth,
				at,
				z,
				whole,
			)
		}
		middle := (NEAR + FAR) / 2
		inside := fume_shadow_transmittance(b0, moments, middle)
		exact := math.exp(-depth / 2)
		testing.expectf(
			t,
			abs(inside - exact) <= 0.1,
			"depth %v: %v in the middle, not %v",
			depth,
			inside,
			exact,
		)
		last := f32(1)
		for i in 0 ..= 40 {
			z := -1 + f32(i) / 20
			at := fume_shadow_transmittance(b0, moments, z)
			testing.expectf(
				t,
				at <= last + 1e-5,
				"depth %v: %v at %v after %v",
				depth,
				at,
				z,
				last,
			)
			last = at
		}
	}
	testing.expect_value(t, fume_shadow_transmittance(0, {}, 0), 1)
}

// The store rounds the zeroth moment to a value that a half float holds, so the texture holds it exactly, and scales the
// four moments by the same ratio. The four over the zeroth are then those that the march summed, also after a bilinear
// blend of two texels whose rays met the same spread of depths.
@(test)
the_shadow_store_keeps_the_moments_over_the_zeroth :: proc(t: ^testing.T) {
	spread := [4]f32{0.1, 0.3, 0.05, 0.2}
	a, b := f32(0.33371), f32(1234.567)
	a0, am := fume_shadow_store(a, spread * a)
	b0, bm := fume_shadow_store(b, spread * b)
	for stored in ([]f32{a0, b0}) {
		testing.expectf(t, f32(f16(stored)) == stored, "%v is not a half float", stored)
	}
	testing.expect(t, a0 != a && b0 != b, "the values round")
	for weight in ([]f32{0, 0.3, 1}) {
		blended := (am * (1 - weight) + bm * weight) / (a0 * (1 - weight) + b0 * weight)
		for k in 0 ..< 4 {
			testing.expectf(
				t,
				abs(blended[k] - spread[k]) <= 1e-6,
				"weight %v: moment %d is %v, not %v",
				weight,
				k + 1,
				blended[k],
				spread[k],
			)
		}
	}
	none, none_moments := fume_shadow_store(0, {})
	testing.expect(t, none == 0 && none_moments == {})
}

// test_want is a light's want of a view, with one caster, at a coverage: a point light's, unless it says otherwise.
@(private = "file")
test_want :: proc(
	light: ecs.Entity,
	coverage: f32,
	type := Light_Type.Point,
) -> (
	w: Fume_Shadow_Want,
) {
	w.light, w.coverage, w.count = {light, type}, coverage, 1
	w.shape = {
		kind    = .Point,
		origin  = ecs.position_offset({}, {f32(light), 0, 0}),
		right   = {1, 0, 0},
		up      = {0, 1, 0},
		forward = {0, 0, 1},
		scale   = 1,
		depth   = 10,
	}
	w.casters[0] = {
		entity = 100,
		pose = {rotation = 1, scale = 1},
		density = 1,
	}
	return
}

// replan plans a frame and commits it, as a frame that executes does.
@(private = "file")
replan :: proc(
	slots: ^[MAX_FUME_SHADOW_VIEWS]Fume_View_Slot,
	p: Fume_Shadow_Params,
	wants: []Fume_Shadow_Want,
	frame: u64,
) -> Fume_Shadow_Plan {
	plan := fume_shadow_plan(slots, p, wants, frame, context.temp_allocator)
	slots^ = plan.next
	return plan
}

// A view marches when it is new, and again only when what it holds changes: here its caster's frame, then its caster's
// asset. Between, its light reads its old texels. A light that wants no view frees its slot.
@(test)
a_shadow_view_marches_again_only_when_what_it_holds_changes :: proc(t: ^testing.T) {
	slots: [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot
	p := FUME_SHADOW_PARAMS[.High]
	wants := []Fume_Shadow_Want{test_want(1, 64)}
	plan := replan(&slots, p, wants, 1)
	first := plan.planned[0]
	testing.expect(t, first.outcome == .Marches && first.slot >= 0)
	testing.expect_value(t, first.atlas.size, 64)
	_, ready := slots[first.slot].(Fume_View_Ready)
	testing.expect(t, ready)

	plan = replan(&slots, p, wants, 2)
	testing.expect_value(t, plan.planned[0].outcome, Fume_Shadow_Outcome.Kept)
	testing.expect_value(t, plan.planned[0].slot, first.slot)
	testing.expect_value(t, plan.planned[0].view, first.view)
	testing.expect_value(t, plan.stats.wait, 1)

	wants[0].casters[0].frame = 1
	plan = replan(&slots, p, wants, 3)
	testing.expect_value(t, plan.planned[0].outcome, Fume_Shadow_Outcome.Marches)
	testing.expect_value(t, plan.stats.marched, 1)
	// Every asset's first version is 1, so the asset itself is in the key.
	wants[0].casters[0].fume = {
		0 = 1,
	}
	plan = replan(&slots, p, wants, 4)
	testing.expect_value(t, plan.planned[0].outcome, Fume_Shadow_Outcome.Marches)

	plan = replan(&slots, p, nil, 5)
	testing.expect_value(t, slots, [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot{})
	testing.expect_value(t, plan.stats, Fume_Shadow_Stats{})
}

// With a budget of one, the views without texels march first, in their order, and their lights wait unflagged. Once
// each has texels and all are due, the one that has waited longest for its weight marches, and the others read their
// old views.
@(test)
the_budget_marches_views_without_texels_first_then_the_furthest_behind_for_their_weight :: proc(
	t: ^testing.T,
) {
	slots: [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot
	p := FUME_SHADOW_PARAMS[.High]
	p.updates = 1
	wants := []Fume_Shadow_Want{test_want(1, 64), test_want(2, 64), test_want(3, 64)}
	for frame in 1 ..= 3 {
		plan := replan(&slots, p, wants, u64(frame))
		for planned, i in plan.planned {
			expected := i == frame - 1 ? Fume_Shadow_Outcome.Marches : i < frame ? .Kept : .Pending
			testing.expectf(t, planned.outcome == expected, "frame %d: view %d", frame, i)
		}
		testing.expect_value(t, plan.stats.pending, 3 - frame)
	}
	old := [3]Fume_Shadow_World{}
	for &w, i in old {
		w = slots[i].(Fume_View_Ready).key.view
	}
	// Every view is due. View 0 marched 3 frames ago at a weight of 1, view 1 2 frames ago at 1/2 and view 2 1 frame
	// ago at 1/3.
	for &want in wants {
		want.casters[0].frame = 1
	}
	plan := replan(&slots, p, wants, 4)
	testing.expect_value(t, plan.planned[0].outcome, Fume_Shadow_Outcome.Marches)
	for i in 1 ..< 3 {
		testing.expect_value(t, plan.planned[i].outcome, Fume_Shadow_Outcome.Kept)
		testing.expect_value(t, plan.planned[i].view, old[i])
	}
}

// A view whose slot moves, here as it grows, has no valid texels, since another view may march over them. When the
// budget leaves it out, it waits as pending and its light is not flagged, while a view that keeps its slot and is due
// still reads its old texels.
@(test)
a_view_whose_slot_moves_waits_as_pending_when_the_budget_leaves_it_out :: proc(t: ^testing.T) {
	slots: [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot
	p := FUME_SHADOW_PARAMS[.High]
	wants := []Fume_Shadow_Want{test_want(1, 64), test_want(2, 64)}
	replan(&slots, p, wants, 1)
	p.updates = 0
	wants[0].coverage = 256
	wants[1].casters[0].frame = 1
	plan := replan(&slots, p, wants, 2)
	testing.expect_value(t, plan.planned[0].outcome, Fume_Shadow_Outcome.Pending)
	testing.expect_value(t, plan.planned[0].atlas.size, 256)
	_, pending := slots[plan.planned[0].slot].(Fume_View_Pending)
	testing.expect(t, pending)
	testing.expect_value(t, plan.planned[1].outcome, Fume_Shadow_Outcome.Kept)
	testing.expect_value(
		t,
		plan.stats,
		Fume_Shadow_Stats{views = 2, ready = 1, pending = 1, wait = 1},
	)
}

// An entity with a light of two types has a view for each, in a slot of its own, which each keeps. With one slot for
// the entity, each light would read the other's texels.
@(test)
two_lights_of_one_entity_keep_a_view_each :: proc(t: ^testing.T) {
	slots: [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot
	p := FUME_SHADOW_PARAMS[.High]
	wants := []Fume_Shadow_Want{test_want(1, 64), test_want(1, 64, .Spot)}
	first := replan(&slots, p, wants, 1)
	testing.expect(t, first.planned[0].slot != first.planned[1].slot)
	testing.expect(t, first.planned[0].atlas != first.planned[1].atlas)
	plan := replan(&slots, p, wants, 2)
	for planned, i in plan.planned {
		testing.expect_value(t, planned.outcome, Fume_Shadow_Outcome.Kept)
		testing.expect_value(t, planned.slot, first.planned[i].slot)
		ready := slots[planned.slot].(Fume_View_Ready)
		testing.expect_value(t, ready.light, wants[i].light)
	}
}

// When every view is due in every frame, as a playing sequence's are, every view still marches: at each budget, the
// most frames that a view waits grows with its place in the order, and is bounded.
@(test)
every_view_marches_within_a_wait_that_its_place_bounds :: proc(t: ^testing.T) {
	VIEWS :: 24
	FRAMES :: 400
	for updates in ([]int{1, 3, 6, 12}) {
		slots: [MAX_FUME_SHADOW_VIEWS]Fume_View_Slot
		p := FUME_SHADOW_PARAMS[.High]
		p.updates = updates
		wants: [VIEWS]Fume_Shadow_Want
		for &want, i in wants {
			want = test_want(ecs.Entity(i + 1), 64)
		}
		waits: [VIEWS]u64
		for frame in 1 ..= FRAMES {
			for &want in wants {
				want.casters[0].frame = u32(frame)
			}
			plan := replan(&slots, p, wants[:], u64(frame))
			if frame <= 100 {
				continue
			}
			for planned, i in plan.planned {
				testing.expect(t, planned.outcome == .Kept || planned.outcome == .Marches)
				ready := slots[planned.slot].(Fume_View_Ready)
				waits[i] = max(waits[i], u64(frame) - ready.marched)
			}
		}
		testing.expectf(t, waits[0] <= waits[VIEWS - 1], "updates %d: %v", updates, waits)
		testing.expectf(
			t,
			waits[VIEWS - 1] < FRAMES / 4,
			"updates %d: the last view waits %d frames",
			updates,
			waits[VIEWS - 1],
		)
	}
}
