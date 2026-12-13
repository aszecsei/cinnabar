package render

import "core:math"
import "core:math/linalg"
import "core:testing"

import "cinnabar:engine/ecs"

// A decal's box is its extent times its Transform's scale each way, along the Transform's axes, and a box with no size
// on an axis is none.
@(test)
a_decal_box_is_its_extent_times_the_scale :: proc(t: ^testing.T) {
	pose := ecs.Transform {
		rotation = linalg.quaternion_angle_axis(math.PI / 2, [3]f32{0, 0, 1}),
		scale    = {2, -3, 1},
	}
	axes, half, ok := decal_axes(Decal{extent = {0.5, 1, 0.25}}, pose)
	testing.expect(t, ok)
	testing.expect_value(t, half, [3]f32{1, 3, 0.25})
	testing.expect(t, linalg.length(axes[0] - [3]f32{0, 1, 0}) < 1e-5)
	testing.expect(t, linalg.length(axes[1] - [3]f32{-1, 0, 0}) < 1e-5)
	testing.expect(t, linalg.length(axes[2] - [3]f32{0, 0, 1}) < 1e-5)
	_, _, ok = decal_axes(Decal{extent = {0.5, 0, 0.25}}, pose)
	testing.expect(t, !ok)
	_, _, ok = decal_axes(
		Decal{extent = {0.5, 1, 0.25}},
		ecs.Transform{rotation = 1, scale = {1, 0, 1}},
	)
	testing.expect(t, !ok)
}

// A surface takes the decal in full up to 75% of max_angle between its normal and the decal's -z, and none at max_angle.
@(test)
a_decal_fades_by_the_angle_of_the_surface :: proc(t: ^testing.T) {
	for max_angle in ([]f32{0.5, 1.396, math.PI}) {
		scale, bias := decal_angle_fade(max_angle)
		at :: proc(scale, bias, angle: f32) -> f32 {
			return clamp(math.cos(angle) * scale + bias, 0, 1)
		}
		testing.expectf(t, abs(at(scale, bias, 0) - 1) < 1e-5, "%v", max_angle)
		testing.expectf(t, abs(at(scale, bias, max_angle * 0.75) - 1) < 1e-4, "%v", max_angle)
		testing.expectf(t, abs(at(scale, bias, max_angle)) < 1e-4, "%v", max_angle)
		half_way := at(scale, bias, max_angle * 0.875)
		testing.expectf(t, half_way > 0.1 && half_way < 0.9, "%v: %v", max_angle, half_way)
	}
	// A max_angle of 0 does not divide by zero.
	scale, bias := decal_angle_fade(0)
	testing.expect(t, !math.is_nan(scale) && !math.is_inf(scale) && !math.is_nan(bias))
}

// A decal fades out as its box shrinks on the screen, from 4 pixels across to 2.
@(test)
a_small_decal_fades_out_by_its_size_on_the_screen :: proc(t: ^testing.T) {
	testing.expect_value(t, decal_pixel_fade(1), 0)
	testing.expect_value(t, decal_pixel_fade(2), 0)
	testing.expect_value(t, decal_pixel_fade(3), 0.5)
	testing.expect_value(t, decal_pixel_fade(4), 1)
	testing.expect_value(t, decal_pixel_fade(400), 1)
}

// The cluster pass bins a decal's box as it bins a probe's: the shader's box test is this one, which a probe's box test
// reduces to.
@(test)
a_box_reaches_the_clusters_that_hold_its_turned_box :: proc(t: ^testing.T) {
	right, up, forward := [3]f32{1, 0, 0}, [3]f32{0, 1, 0}, [3]f32{0, 0, 1}
	// A box turned 45 degrees about y, 1 m half size along x and z: it reaches sqrt(2) each way.
	s := f32(math.SQRT_TWO) / 2
	axes := [3][3]f32{{s, 0, -s}, {0, 1, 0}, {s, 0, s}}
	half := [3]f32{1, 0.5, 1}
	center := [3]f32{0, 0, 10}
	reaches :: proc(center: [3]f32, axes: [3][3]f32, half: [3]f32, lo, hi: [3]f32) -> bool {
		return box_reaches_box(center, axes, half, {}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1}, lo, hi)
	}
	testing.expect(t, reaches(center, axes, half, {1.3, -1, 9}, {2, 1, 11}))
	testing.expect(t, !reaches(center, axes, half, {1.5, -1, 9}, {2, 1, 11}))
	testing.expect(t, !reaches(center, axes, half, {-1, 0.6, 9}, {1, 2, 11}))
	testing.expect(t, !reaches(center, axes, half, {-1, -1, 11.5}, {1, 1, 12}))
	_, _, _ = right, up, forward
}
