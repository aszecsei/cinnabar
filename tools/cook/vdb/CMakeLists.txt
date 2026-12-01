# Builds OpenVDB's core library (vendor/openvdb) with oneTBB (vendor/tbb) and zlib (vendor/zlib), and cn_vdb.cpp, its C
# interface, for tools/cook (see docs/content/kinds/fumes.md#openvdb). `just openvdb` configures it. It puts cn_vdb.lib in
# <build dir>/out, and the three libraries in <build dir>/prefix/lib, where tools/cook/vdb.odin looks for them.
#
# OpenVDB's CMake project reads CMAKE_SOURCE_DIR as its own, so it cannot be a subdirectory of this one: zlib, oneTBB and
# OpenVDB are external projects, each installed into the prefix before the next one configures.
cmake_minimum_required(VERSION 3.24)
project(cinnabar_vdb LANGUAGES C CXX)

include(ExternalProject)

# Odin links the static CRT, so the libraries must use it too.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")
set(CMAKE_CXX_STANDARD 17)
# Odin's linker does not take link-time code generation objects.
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION OFF)

set(out "${CMAKE_BINARY_DIR}/out")
foreach(kind ARCHIVE LIBRARY RUNTIME)
    set(CMAKE_${kind}_OUTPUT_DIRECTORY "${out}")
    set(CMAKE_${kind}_OUTPUT_DIRECTORY_RELEASE "${out}")
endforeach()

set(vendor "${CMAKE_CURRENT_SOURCE_DIR}/../../../vendor")
set(prefix "${CMAKE_BINARY_DIR}/prefix")

# What every external project is built with: Release, static libraries, the static CRT and no link-time code
# generation. zlib's CMakeLists asks for a CMake older than 3.5, which CMake 4 refuses without the policy minimum.
# __TBB_NO_IMPLICIT_LINKAGE keeps TBB's headers from naming a library for the linker: Odin names each one.
set(common_args
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX=${prefix}
    -DCMAKE_PREFIX_PATH=${prefix}
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    -DCMAKE_POLICY_DEFAULT_CMP0091=NEW
    -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded
    -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF
    -DBUILD_SHARED_LIBS=OFF
    "-DCMAKE_CXX_FLAGS=/DWIN32 /D_WINDOWS /EHsc /D__TBB_NO_IMPLICIT_LINKAGE=1 /W0"
    "-DCMAKE_C_FLAGS=/DWIN32 /D_WINDOWS /W0")
set(build_args --config Release)

# zlib is compiled here from its sources: its own CMake project renames zconf.h in the source tree, which would leave the
# submodule changed. The library and its two headers go into the prefix, where OpenVDB's configure finds them.
set(zlib_sources adler32 compress crc32 deflate gzclose gzlib gzread gzwrite infback inffast inflate inftrees trees
    uncompr zutil)
list(TRANSFORM zlib_sources PREPEND "${vendor}/zlib/")
list(TRANSFORM zlib_sources APPEND ".c")
add_library(zlibstatic STATIC ${zlib_sources})
target_compile_definitions(zlibstatic PRIVATE _CRT_SECURE_NO_DEPRECATE _CRT_NONSTDC_NO_DEPRECATE)
target_compile_options(zlibstatic PRIVATE /W0)
set_target_properties(zlibstatic PROPERTIES
    ARCHIVE_OUTPUT_DIRECTORY "${prefix}/lib" ARCHIVE_OUTPUT_DIRECTORY_RELEASE "${prefix}/lib")
file(COPY "${vendor}/zlib/zlib.h" "${vendor}/zlib/zconf.h" DESTINATION "${prefix}/include")

ExternalProject_Add(vdb_tbb
    SOURCE_DIR "${vendor}/tbb"
    BINARY_DIR "${CMAKE_BINARY_DIR}/tbb"
    CMAKE_ARGS ${common_args} -DTBB_TEST=OFF -DTBB_EXAMPLES=OFF -DTBB_STRICT=OFF -DTBBMALLOC_BUILD=OFF
        -DTBBMALLOC_PROXY_BUILD=OFF -DTBB_ENABLE_IPO=OFF -DTBB_DISABLE_HWLOC_AUTOMATIC_SEARCH=ON
    BUILD_COMMAND ${CMAKE_COMMAND} --build <BINARY_DIR> ${build_args}
    INSTALL_COMMAND ${CMAKE_COMMAND} --install <BINARY_DIR> --config Release
    UPDATE_COMMAND "" PATCH_COMMAND "")

# The core library alone, static, with zlib for the files that Houdini and Blender write with zip. OpenVDB carries
# Blosc and LZ4 inside it, and Zstd is not needed to read either.
ExternalProject_Add(vdb_openvdb
    DEPENDS zlibstatic vdb_tbb
    SOURCE_DIR "${vendor}/openvdb"
    BINARY_DIR "${CMAKE_BINARY_DIR}/openvdb"
    CMAKE_ARGS ${common_args}
        -DOPENVDB_BUILD_CORE=ON -DOPENVDB_BUILD_BINARIES=OFF -DOPENVDB_BUILD_PYTHON_MODULE=OFF
        -DOPENVDB_BUILD_UNITTESTS=OFF -DOPENVDB_BUILD_DOCS=OFF -DOPENVDB_BUILD_NANOVDB=OFF -DOPENVDB_BUILD_AX=OFF
        -DOPENVDB_CORE_SHARED=OFF -DOPENVDB_CORE_STATIC=ON -DOPENVDB_ENABLE_UNINSTALL=OFF
        -DOPENVDB_FUTURE_DEPRECATION=OFF -DOPENVDB_INSTALL_CMAKE_MODULES=OFF
        -DUSE_ZLIB=ON -DUSE_ZSTD=OFF -DUSE_EXR=OFF -DUSE_IMATH_HALF=OFF -DUSE_CCACHE=OFF
        -DUSE_EXPLICIT_INSTANTIATION=OFF -DCONCURRENT_MALLOC=None
        -DUSE_STATIC_DEPENDENCIES=ON -DTBB_ROOT=${prefix} -DZLIB_ROOT=${prefix} -DZLIB_USE_STATIC_LIBS=ON
    BUILD_COMMAND ${CMAKE_COMMAND} --build <BINARY_DIR> ${build_args} --target openvdb_static
    INSTALL_COMMAND ${CMAKE_COMMAND} --install <BINARY_DIR> --config Release
    UPDATE_COMMAND "" PATCH_COMMAND "")

add_library(cn_vdb STATIC cn_vdb.cpp)
add_dependencies(cn_vdb vdb_openvdb)
target_include_directories(cn_vdb PRIVATE "${prefix}/include")
target_compile_definitions(cn_vdb PRIVATE OPENVDB_STATICLIB __TBB_NO_IMPLICIT_LINKAGE=1 NOMINMAX)
# OpenVDB's headers are not ours to clean up: resampleToMatch narrows a double to the grid's float.
target_compile_options(cn_vdb PRIVATE /EHsc /bigobj /W3 /wd4244)
