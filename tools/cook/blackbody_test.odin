package cook

import "core:math"
import "core:testing"

// A blackbody's chromaticity is on the Planckian locus. The locus here was computed outside the cooker, in double
// precision, from the CIE's 1 nm table of the 1931 2° observer over 360 to 830 nm, with c₂ = 1.4388e-2. The cooker's
// table is every 5 nm of it, so this checks its rows, its sum and its constants, not only its arithmetic.
@(test)
the_blackbody_color_is_plancks :: proc(t: ^testing.T) {
	locus := []struct {
		kelvin, x, y: f64,
	} {
		{1000, 0.65275, 0.34446},
		{1500, 0.58572, 0.39312},
		{2000, 0.52668, 0.41330},
		{3000, 0.43693, 0.40408},
		{4000, 0.38044, 0.37675},
		{6500, 0.31353, 0.32363},
	}
	for p in locus {
		xyz := blackbody_xyz(p.kelvin)
		sum := xyz.x + xyz.y + xyz.z
		testing.expectf(
			t,
			abs(xyz.x / sum - p.x) < 0.0005 && abs(xyz.y / sum - p.y) < 0.0005,
			"%v K: (%v, %v) against (%v, %v)",
			p.kelvin,
			xyz.x / sum,
			xyz.y / sum,
			p.x,
			p.y,
		)
		testing.expect(t, abs(xyz.y - 1) < 1e-12)
	}
	// 6,500 K is about D65's white.
	white := blackbody_color(6500)
	for c in white {
		testing.expectf(t, abs(c - 1) < 0.05, "6500 K: %v", white)
	}
	// A fire's temperatures are red, then orange, then yellow, and below about 2,000 K blue is clamped to 0.
	for kelvin in ([]f64{1000, 1500, 2000, 3000}) {
		c := blackbody_color(kelvin)
		testing.expectf(t, c.r > c.g && c.g > c.b && c.b >= 0, "%v K: %v", kelvin, c)
	}
	testing.expect_value(t, blackbody_color(1500).b, 0)
	// Below 800 K, the color is held.
	held := blackbody_color(BLACKBODY_HELD_KELVIN)
	testing.expect_value(t, blackbody_color(300), held)
	testing.expect_value(t, blackbody_color(0), held)
	testing.expect_value(t, blackbody_color(math.nan_f64()), held)
	// A very hot body's color is finite: e^x - 1 keeps its digits. An infinite temperature's is the limit of a hot one's.
	hot := blackbody_color(1e12)
	testing.expect(t, !math.is_nan(hot.b) && hot.b > 1)
	infinite := blackbody_color(math.inf_f64(1))
	for c, i in infinite {
		testing.expectf(
			t,
			abs(c - hot[i]) < 1e-6,
			"an infinite temperature: %v against %v",
			infinite,
			hot,
		)
	}
	// 0 K, below and not a number give no light, and so does an intensity of 0, even at an infinite temperature.
	testing.expect_value(t, blackbody_light(0, 1), [3]f64{})
	testing.expect_value(t, blackbody_light(-5, 1), [3]f64{})
	testing.expect_value(t, blackbody_light(math.nan_f64(), 1), [3]f64{})
	testing.expect_value(t, blackbody_light(1000, 0), [3]f64{})
	testing.expect_value(t, blackbody_light(math.inf_f64(1), 0), [3]f64{})
	testing.expect_value(t, blackbody_light(1000, math.nan_f64()), [3]f64{})
}
