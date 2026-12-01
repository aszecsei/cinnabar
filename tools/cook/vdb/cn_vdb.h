// The cooker's C interface to OpenVDB (vendor/openvdb), which tools/cook/vdb.odin binds. One handle holds one open
// .vdb file and the grids taken from it, which stay valid until cn_vdb_close. A handle is for one thread at a time;
// several threads may each hold their own. No function throws: a failure sets the handle's error. See
// docs/content/kinds/fumes.md#openvdb.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Cn_Vdb Cn_Vdb;
typedef struct Cn_Vdb_Grid Cn_Vdb_Grid;

typedef struct {
	const char *ptr;
	size_t len;
} Cn_Vdb_String;

// A grid's map from its index space to the file's space. A point is a row vector: p_file = p_index * index_to_file,
// whose fourth row is the translation, as OpenVDB's Mat4 is.
typedef struct {
	double index_to_file[16];
	// The size of a voxel in the file's units on each axis.
	double voxel[3];
	// Whether the map is affine. A frustum map is not.
	int32_t linear;
} Cn_Vdb_Transform;

// Opens the file and reads its grids' descriptions. It returns a handle even when it fails: check cn_vdb_error.
Cn_Vdb *cn_vdb_open(const char *path);
void cn_vdb_close(Cn_Vdb *vdb);
// Empty while nothing failed.
Cn_Vdb_String cn_vdb_error(Cn_Vdb *vdb);
// The scalar grid of that name, as floats: a float, half or double grid. Null, with the error set, when the file has
// no grid of that name or it is not scalar.
Cn_Vdb_Grid *cn_vdb_grid(Cn_Vdb *vdb, const char *name);
void cn_vdb_transform(Cn_Vdb_Grid *grid, Cn_Vdb_Transform *transform);
// The box of the active voxels, inclusive, in index space. 0 when the grid has none.
int32_t cn_vdb_active_box(Cn_Vdb_Grid *grid, int32_t min[3], int32_t max[3]);
// The values of the box from min to max inclusive, x fastest, into out, which holds its volume.
void cn_vdb_read(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, const int32_t min[3], const int32_t max[3], float *out);
// The grid resampled by a box filter onto a linear map of cubic voxels of that size in the file's units, whose index
// 0 is at the file's origin. Null, with the error set, on a failure.
Cn_Vdb_Grid *cn_vdb_resample(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, double voxel);
// OpenVDB's version, such as "14.0.0".
Cn_Vdb_String cn_vdb_version(void);

#ifdef __cplusplus
}
#endif
