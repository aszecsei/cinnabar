// The cooker's C interface to OpenVDB. See cn_vdb.h.
#include "cn_vdb.h"

#include <openvdb/openvdb.h>
#include <openvdb/tools/Dense.h>
#include <openvdb/tools/GridTransformer.h>

#include <exception>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

struct Cn_Vdb_Grid {
	openvdb::FloatGrid::Ptr grid;
};

struct Cn_Vdb {
	std::unique_ptr<openvdb::io::File> file;
	std::vector<std::unique_ptr<Cn_Vdb_Grid>> grids;
	std::string error;
};

namespace {

std::once_flag initialized;

Cn_Vdb_String string_of(const std::string &s) {
	return Cn_Vdb_String{s.data(), s.size()};
}

// The grid's values as floats, on the same tree, whatever scalar type the file holds.
template <typename Grid>
openvdb::FloatGrid::Ptr as_float(const Grid &source) {
	auto grid = openvdb::FloatGrid::create(float(source.background()));
	grid->setTransform(source.transform().copy());
	auto access = grid->getAccessor();
	for (auto it = source.cbeginValueOn(); it; ++it) {
		if (it.isVoxelValue()) {
			access.setValue(it.getCoord(), float(*it));
		} else {
			openvdb::CoordBBox box;
			it.getBoundingBox(box);
			grid->tree().fill(box, float(*it), true);
		}
	}
	return grid;
}

Cn_Vdb_Grid *keep(Cn_Vdb *vdb, openvdb::FloatGrid::Ptr grid) {
	vdb->grids.push_back(std::make_unique<Cn_Vdb_Grid>(Cn_Vdb_Grid{std::move(grid)}));
	return vdb->grids.back().get();
}

void fail(Cn_Vdb *vdb, const char *what) {
	if (vdb->error.empty()) {
		vdb->error = what;
	}
}

// The grid resampled by BoxSampler onto a new grid of that map, kept by the handle. It throws as OpenVDB does.
Cn_Vdb_Grid *resample_onto(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, openvdb::math::Transform::Ptr transform) {
	// resampleToMatch rebuilds a level set's narrow band instead of sampling it, so the grid is taken as a plain field.
	// The grid is this handle's own.
	if (grid->grid->getGridClass() == openvdb::GRID_LEVEL_SET) {
		grid->grid->setGridClass(openvdb::GRID_UNKNOWN);
	}
	auto target = openvdb::FloatGrid::create(0.0f);
	target->setTransform(transform);
	openvdb::tools::resampleToMatch<openvdb::tools::BoxSampler>(*grid->grid, *target);
	return keep(vdb, target);
}

} // namespace

extern "C" {

Cn_Vdb *cn_vdb_open(const char *path) {
	Cn_Vdb *vdb = new Cn_Vdb();
	// A file that is not there, or that does not start with OpenVDB's magic number, fails here and not in OpenVDB: the
	// cooker's test runner stops a test at any C++ exception, also one that is caught.
	{
		std::ifstream in(path, std::ios::binary);
		if (!in) {
			vdb->error = "the file cannot be opened";
			return vdb;
		}
		int64_t magic = 0;
		in.read(reinterpret_cast<char *>(&magic), sizeof(magic));
		if (!in || magic != openvdb::OPENVDB_MAGIC) {
			vdb->error = "not an OpenVDB file";
			return vdb;
		}
	}
	try {
		std::call_once(initialized, [] { openvdb::initialize(); });
		vdb->file = std::make_unique<openvdb::io::File>(path);
		vdb->file->open();
	} catch (const std::exception &e) {
		vdb->file.reset();
		fail(vdb, e.what());
	} catch (...) {
		vdb->file.reset();
		fail(vdb, "OpenVDB failed");
	}
	return vdb;
}

void cn_vdb_close(Cn_Vdb *vdb) {
	if (vdb == nullptr) {
		return;
	}
	try {
		if (vdb->file && vdb->file->isOpen()) {
			vdb->file->close();
		}
	} catch (...) {
	}
	delete vdb;
}

Cn_Vdb_String cn_vdb_error(Cn_Vdb *vdb) {
	return string_of(vdb->error);
}

Cn_Vdb_Grid *cn_vdb_grid(Cn_Vdb *vdb, const char *name, int32_t *status) {
	*status = CN_VDB_GRID_FAILED;
	if (!vdb->file) {
		return nullptr;
	}
	try {
		if (!vdb->file->hasGrid(name)) {
			*status = CN_VDB_GRID_MISSING;
			fail(vdb, "no grid of that name");
			return nullptr;
		}
		// The metadata first, so that a grid of another type, such as a large velocity grid, is refused before its
		// voxels are read.
		openvdb::GridBase::Ptr meta = vdb->file->readGridMetadata(name);
		if (!meta) {
			fail(vdb, "OpenVDB read no grid of that name");
			return nullptr;
		}
		if (!meta->isType<openvdb::FloatGrid>() && !meta->isType<openvdb::HalfGrid>() &&
			!meta->isType<openvdb::DoubleGrid>()) {
			*status = CN_VDB_GRID_NOT_SCALAR;
			vdb->error = "the grid of that name is a " + meta->valueType() + " grid, not a float grid";
			return nullptr;
		}
		openvdb::GridBase::Ptr base = vdb->file->readGrid(name);
		if (!base) {
			fail(vdb, "OpenVDB read no grid of that name");
			return nullptr;
		}
		Cn_Vdb_Grid *grid = nullptr;
		if (auto f = openvdb::gridPtrCast<openvdb::FloatGrid>(base)) {
			grid = keep(vdb, f);
		} else if (auto h = openvdb::gridPtrCast<openvdb::HalfGrid>(base)) {
			grid = keep(vdb, as_float(*h));
		} else if (auto d = openvdb::gridPtrCast<openvdb::DoubleGrid>(base)) {
			grid = keep(vdb, as_float(*d));
		}
		if (grid != nullptr) {
			*status = CN_VDB_GRID_FOUND;
			return grid;
		}
		*status = CN_VDB_GRID_NOT_SCALAR;
		vdb->error = "the grid of that name is a " + base->valueType() + " grid, not a float grid";
	} catch (const std::exception &e) {
		fail(vdb, e.what());
	} catch (...) {
		fail(vdb, "OpenVDB failed");
	}
	return nullptr;
}

void cn_vdb_transform(Cn_Vdb_Grid *grid, Cn_Vdb_Transform *transform) {
	*transform = {};
	const openvdb::math::Transform &t = grid->grid->transform();
	openvdb::Vec3d voxel = t.voxelSize();
	for (int i = 0; i < 3; i++) {
		transform->voxel[i] = voxel[i];
	}
	transform->linear = t.isLinear() ? 1 : 0;
	if (t.isLinear()) {
		openvdb::Mat4d m = t.baseMap()->getAffineMap()->getMat4();
		for (int r = 0; r < 4; r++) {
			for (int c = 0; c < 4; c++) {
				transform->index_to_file[r * 4 + c] = m(r, c);
			}
		}
	}
}

int32_t cn_vdb_active_box(Cn_Vdb_Grid *grid, int32_t min[3], int32_t max[3]) {
	openvdb::CoordBBox box = grid->grid->evalActiveVoxelBoundingBox();
	if (box.empty()) {
		return 0;
	}
	for (int i = 0; i < 3; i++) {
		min[i] = box.min()[i];
		max[i] = box.max()[i];
	}
	return 1;
}

void cn_vdb_read(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, const int32_t min[3], const int32_t max[3], float *out) {
	try {
		openvdb::CoordBBox box(openvdb::Coord(min[0], min[1], min[2]), openvdb::Coord(max[0], max[1], max[2]));
		openvdb::tools::Dense<float, openvdb::tools::LayoutXYZ> dense(box, out);
		dense.fill(0.0f);
		openvdb::tools::copyToDense(*grid->grid, dense);
	} catch (const std::exception &e) {
		fail(vdb, e.what());
	} catch (...) {
		fail(vdb, "OpenVDB failed");
	}
}

Cn_Vdb_Grid *cn_vdb_resample(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, double voxel) {
	try {
		return resample_onto(vdb, grid, openvdb::math::Transform::createLinearTransform(voxel));
	} catch (const std::exception &e) {
		fail(vdb, e.what());
	} catch (...) {
		fail(vdb, "OpenVDB failed");
	}
	return nullptr;
}

Cn_Vdb_Grid *cn_vdb_resample_like(Cn_Vdb *vdb, Cn_Vdb_Grid *grid, Cn_Vdb_Grid *like) {
	try {
		return resample_onto(vdb, grid, like->grid->transform().copy());
	} catch (const std::exception &e) {
		fail(vdb, e.what());
	} catch (...) {
		fail(vdb, "OpenVDB failed");
	}
	return nullptr;
}

} // extern "C"
