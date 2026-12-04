package cook

import "core:math"

// A blackbody's light, which a fume's `emission = blackbody` bakes into its emission row (see
// docs/content/kinds/fumes.md#a-blackbody). Its brightness is Blender's Principled Volume's: the Stefan-Boltzmann law's
// T⁴ at Cycles' scale. Its color is Planck's spectrum seen through the CIE 1931 2° observer, in linear Rec. 709.

// BLACKBODY_SIGMA is Cycles' scale of the Stefan-Boltzmann law, σ × 1e-6 / π (svm_node_principled_volume), so a
// blackbody's light is in the units of Blender's, as a light's intensity is.
BLACKBODY_SIGMA :: 5.670373e-8 * 1e-6 / math.PI

// Below BLACKBODY_HELD_KELVIN a blackbody's color is the color at it, as Cycles holds its own below 800 K. A body so cool
// is dim by T⁴ anyway, and the hold keeps Planck's exponent in range.
BLACKBODY_HELD_KELVIN :: 800

// Planck's second radiation constant, h × c / k, in meter kelvins.
@(private = "file")
PLANCK_C2 :: 1.4388e-2

// XYZ_TO_REC709 takes CIE XYZ to linear Rec. 709, the engine's working space, with D65's white (IEC 61966-2-1).
@(private = "file")
XYZ_TO_REC709 := matrix[3, 3]f64{
	3.2404542, -1.5371385, -0.4985314,
	-0.9692660, 1.8760108, 0.0415560,
	0.0556434, -0.2040259, 1.0572252,
}

// blackbody_light is the light of a blackbody at a temperature in kelvins, for each unit of a fume's opacity: intensity ×
// BLACKBODY_SIGMA × T⁴ × its color, as Blender's Principled Volume gives it at a Blackbody Intensity of 1. A temperature or
// an intensity of 0 or less, or one that is not a number, gives none, with no sum of the color.
blackbody_light :: proc(kelvin, intensity: f64) -> [3]f64 {
	if !(kelvin > 0) || !(intensity > 0) {
		return 0
	}
	squared := kelvin * kelvin
	return intensity * BLACKBODY_SIGMA * squared * squared * blackbody_color(kelvin)
}

// blackbody_color is a blackbody's color in linear Rec. 709, at a luminance of 1, with each channel clamped to 0 or more:
// a body below 1,900 K is redder than Rec. 709's red, which needs a negative blue, and below 964 K a negative green.
blackbody_color :: proc(kelvin: f64) -> [3]f64 {
	rgb := XYZ_TO_REC709 * blackbody_xyz(kelvin)
	return {max(rgb.r, 0), max(rgb.g, 0), max(rgb.b, 0)}
}

// blackbody_xyz is a blackbody's color in CIE XYZ, at Y = 1: Planck's law summed over CIE_1931_2DEG's wavelengths. A
// temperature below BLACKBODY_HELD_KELVIN, or one that is not a number, is held there.
blackbody_xyz :: proc(kelvin: f64) -> [3]f64 {
	t := kelvin > BLACKBODY_HELD_KELVIN ? kelvin : BLACKBODY_HELD_KELVIN
	sum: [3]f64
	for row, i in CIE_1931_2DEG {
		meters := (CIE_1931_FIRST + f64(i) * CIE_1931_STEP) * 1e-9
		// Planck's spectral radiance times c₂ / T, a factor that every wavelength shares and the division by Y takes
		// out: x / (e^x - 1) / λ⁴. It is 1 / λ⁴ at x = 0, so an infinite temperature has Rayleigh and Jeans' color.
		x := PLANCK_C2 / (meters * t)
		// e^x - 1 loses every digit to the subtraction at the small x of a very hot body, where its series does not.
		share := x < 1e-3 ? 1 / (1 + x * (0.5 + x / 6)) : x / (math.exp(x) - 1)
		sum += row * share / (meters * meters * meters * meters)
	}
	return sum / sum.y
}

// The wavelength in nanometers of CIE_1931_2DEG's first row, and between its rows.
@(private = "file")
CIE_1931_FIRST :: 360
@(private = "file")
CIE_1931_STEP :: 5

// CIE_1931_2DEG is the CIE 1931 2° standard observer's color matching functions x̄, ȳ and z̄, every 5 nm of the CIE's
// 1 nm table from 360 to 830 nm (CIE 018:2019, as colour-science's DATA_CMFS_STANDARD_OBSERVER holds it). From 800 K to
// 10,000 K, every 5 nm gives the 1 nm table's chromaticity to 5 decimals.
@(private = "file")
CIE_1931_2DEG := [?][3]f64 {
	{0.0001299, 3.917e-06, 0.0006061}, // 360 nm
	{0.0002321, 6.965e-06, 0.001086}, // 365 nm
	{0.0004149, 1.239e-05, 0.001946}, // 370 nm
	{0.0007416, 2.202e-05, 0.003486}, // 375 nm
	{0.001368, 3.9e-05, 0.00645}, // 380 nm
	{0.002236, 6.4e-05, 0.01055}, // 385 nm
	{0.004243, 0.00012, 0.02005}, // 390 nm
	{0.00765, 0.000217, 0.03621}, // 395 nm
	{0.01431, 0.000396, 0.06785}, // 400 nm
	{0.02319, 0.00064, 0.1102}, // 405 nm
	{0.04351, 0.00121, 0.2074}, // 410 nm
	{0.07763, 0.00218, 0.3713}, // 415 nm
	{0.13438, 0.004, 0.6456}, // 420 nm
	{0.21477, 0.0073, 1.03905}, // 425 nm
	{0.2839, 0.0116, 1.3856}, // 430 nm
	{0.3285, 0.01684, 1.62296}, // 435 nm
	{0.34828, 0.023, 1.74706}, // 440 nm
	{0.34806, 0.0298, 1.7826}, // 445 nm
	{0.3362, 0.038, 1.77211}, // 450 nm
	{0.3187, 0.048, 1.7441}, // 455 nm
	{0.2908, 0.06, 1.6692}, // 460 nm
	{0.2511, 0.0739, 1.5281}, // 465 nm
	{0.19536, 0.09098, 1.28764}, // 470 nm
	{0.1421, 0.1126, 1.0419}, // 475 nm
	{0.09564, 0.13902, 0.81295}, // 480 nm
	{0.05795, 0.1693, 0.6162}, // 485 nm
	{0.03201, 0.20802, 0.46518}, // 490 nm
	{0.0147, 0.2586, 0.3533}, // 495 nm
	{0.0049, 0.323, 0.272}, // 500 nm
	{0.0024, 0.4073, 0.2123}, // 505 nm
	{0.0093, 0.503, 0.1582}, // 510 nm
	{0.0291, 0.6082, 0.1117}, // 515 nm
	{0.06327, 0.71, 0.07825}, // 520 nm
	{0.1096, 0.7932, 0.05725}, // 525 nm
	{0.1655, 0.862, 0.04216}, // 530 nm
	{0.22575, 0.91485, 0.02984}, // 535 nm
	{0.2904, 0.954, 0.0203}, // 540 nm
	{0.3597, 0.9803, 0.0134}, // 545 nm
	{0.43345, 0.99495, 0.00875}, // 550 nm
	{0.51205, 1, 0.00575}, // 555 nm
	{0.5945, 0.995, 0.0039}, // 560 nm
	{0.6784, 0.9786, 0.00275}, // 565 nm
	{0.7621, 0.952, 0.0021}, // 570 nm
	{0.8425, 0.9154, 0.0018}, // 575 nm
	{0.9163, 0.87, 0.00165}, // 580 nm
	{0.9786, 0.8163, 0.0014}, // 585 nm
	{1.0263, 0.757, 0.0011}, // 590 nm
	{1.0567, 0.6949, 0.001}, // 595 nm
	{1.0622, 0.631, 0.0008}, // 600 nm
	{1.0456, 0.5668, 0.0006}, // 605 nm
	{1.0026, 0.503, 0.00034}, // 610 nm
	{0.9384, 0.4412, 0.00024}, // 615 nm
	{0.85445, 0.381, 0.00019}, // 620 nm
	{0.7514, 0.321, 0.0001}, // 625 nm
	{0.6424, 0.265, 5e-05}, // 630 nm
	{0.5419, 0.217, 3e-05}, // 635 nm
	{0.4479, 0.175, 2e-05}, // 640 nm
	{0.3608, 0.1382, 1e-05}, // 645 nm
	{0.2835, 0.107, 0}, // 650 nm
	{0.2187, 0.0816, 0}, // 655 nm
	{0.1649, 0.061, 0}, // 660 nm
	{0.1212, 0.04458, 0}, // 665 nm
	{0.0874, 0.032, 0}, // 670 nm
	{0.0636, 0.0232, 0}, // 675 nm
	{0.04677, 0.017, 0}, // 680 nm
	{0.0329, 0.01192, 0}, // 685 nm
	{0.0227, 0.00821, 0}, // 690 nm
	{0.01584, 0.005723, 0}, // 695 nm
	{0.0113592, 0.004102, 0}, // 700 nm
	{0.00811092, 0.002929, 0}, // 705 nm
	{0.00579035, 0.002091, 0}, // 710 nm
	{0.00410946, 0.001484, 0}, // 715 nm
	{0.00289933, 0.001047, 0}, // 720 nm
	{0.00204919, 0.00074, 0}, // 725 nm
	{0.00143997, 0.00052, 0}, // 730 nm
	{0.000999949, 0.0003611, 0}, // 735 nm
	{0.000690079, 0.0002492, 0}, // 740 nm
	{0.000476021, 0.0001719, 0}, // 745 nm
	{0.000332301, 0.00012, 0}, // 750 nm
	{0.000234826, 8.48e-05, 0}, // 755 nm
	{0.000166151, 6e-05, 0}, // 760 nm
	{0.000117413, 4.24e-05, 0}, // 765 nm
	{8.30753e-05, 3e-05, 0}, // 770 nm
	{5.87065e-05, 2.12e-05, 0}, // 775 nm
	{4.15099e-05, 1.499e-05, 0}, // 780 nm
	{2.93533e-05, 1.06e-05, 0}, // 785 nm
	{2.06738e-05, 7.4657e-06, 0}, // 790 nm
	{1.45598e-05, 5.2578e-06, 0}, // 795 nm
	{1.0254e-05, 3.7029e-06, 0}, // 800 nm
	{7.22146e-06, 2.6078e-06, 0}, // 805 nm
	{5.08587e-06, 1.8366e-06, 0}, // 810 nm
	{3.58165e-06, 1.2934e-06, 0}, // 815 nm
	{2.52253e-06, 9.1093e-07, 0}, // 820 nm
	{1.77651e-06, 6.4153e-07, 0}, // 825 nm
	{1.25114e-06, 4.5181e-07, 0}, // 830 nm
}
