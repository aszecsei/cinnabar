set dotenv-load
set windows-shell := ["C:/Program Files/Git/bin/bash.exe", "-c"]
# Multi-line recipes are [script] recipes, which run through this interpreter. A shebang would need cygpath, which only
# Git Bash has on its PATH, so the recipes would fail from other shells.
set script-interpreter := ["C:/Program Files/Git/bin/bash.exe"]

# =================================
# Configuration
# =================================
# The engine's version: an SDK package's name, `cinnabar --version`, and the release that the release workflow
# publishes when it changes (see docs/overview/building-and-running.md#releases-of-the-engine).
version := trim(read("VERSION"))
game := "mygame"
# The game's project: its settings, its content and, when it has Odin, its game package (see
# docs/world/game-package.md). A project without a game/ folder runs the standard game, standard.dll.
project_dir := "samples/" + game
has_game_code := path_exists(project_dir + "/game")
# The DLL that the development host runs: the project's own, or the standard game's.
game_dll_name := if has_game_code == "true" { game } else { "standard" }
# The game package that the release links: the project's own game/, or the standard game's, which the project
# collection names (see lib/engine/game/runtime/main.odin).
release_project := if has_game_code == "true" { project_dir } else { "lib/engine/game/standard" }
# The build's layout (see docs/overview/building-and-running.md#build-layout): each thing you run is a folder of its
# own, with the content and the runtime libraries it needs beside its executable, and obj holds the intermediates.
build_dir := "build"
dev_dir := build_dir + "/dev"
release_dir := build_dir + "/release"
tools_dir := build_dir + "/tools"
obj_dir := build_dir + "/obj"
gpu_backend := "d3d12"
# The D3D12 Agility SDK. Its minor version must match AGILITY_SDK_VERSION in lib/core/gpu/d3d12.
agility_version := "1.619.6"
agility_dir := "vendor/agility/" + agility_version
# The cooker compiles shaders with this DXC release.
dxc_version := "1.9.2609"
dxc_release := "dxc_2026_09_29"
dxc := "vendor/dxc/" + dxc_version + "/dxc.exe"
# The AMD FSR SDK, whose FidelityFX API runs FSR (see docs/gpu/upscalers.md#fsr). Its version must match
# FFX_SDK_VERSION in lib/core/gpu/d3d12/ffx.odin.
fidelityfx_version := "2.3.0"
fidelityfx_dir := "vendor/fidelityfx/" + fidelityfx_version
# NVIDIA's Real-Time Denoisers, whose ReLAX the D3D12 backend runs (see docs/gpu/denoisers.md#nrd). NRD is under the
# NVIDIA RTX SDKs license, not MIT, so it is opt-in: just install does not fetch it, and without just install-nrd there is
# no cinnabar_nrd.dll and no ReLAX. NRD's own build pins the NRI it wraps the device with.
nrd_version := "4.17.3"
nrd_src := build_dir + "/vendor/nrd"
nrd_dir := obj_dir + "/nrd"
# The physics backend that release builds and tests link (see docs/physics/backends.md#loading): jolt, or null for a
# game without physics. The development host and game DLL take the plugin loader instead, which loads the project's
# physics.backend, physics_<name>.dll beside the host.
physics_backend := "jolt"
collections := "-collection:cinnabar=lib -collection:gpu_backend=lib/core/gpu/" + gpu_backend + " -collection:physics_backend=lib/core/physics/" + physics_backend
dev_collections := "-collection:cinnabar=lib -collection:gpu_backend=lib/core/gpu/" + gpu_backend + " -collection:physics_backend=lib/core/physics/plugin"
# The development host on the null GPU backend, which the editor's end-to-end test runs without a GPU (see
# docs/editor/processes-and-projects.md#the-end-to-end-test).
null_dev_collections := "-collection:cinnabar=lib -collection:gpu_backend=lib/core/gpu/null -collection:physics_backend=lib/core/physics/plugin"
# Luau's experimental direct field access for engine userdata (see docs/scripting/embedding.md#direct-field-access). Off unless
# CINNABAR_DIRECT_ACCESS=true.
direct_access := env("CINNABAR_DIRECT_ACCESS", "false")
luau_features := "-define:LUAU_DIRECT_ACCESS=" + direct_access
# A debug mode in which retired frame and level memory faults, so a pointer kept past its arena's lifetime fails where it
# is used (see docs/core/jobs-and-memory.md#retired-memory). Off unless CINNABAR_RETIRED_MEMORY=true.
retired_memory := env("CINNABAR_RETIRED_MEMORY", "false")
# The development host and game DLL share luau.dll (see docs/scripting/embedding.md#embedding). Everything else links Luau statically.
dev_defines := "-define:LUAU_SHARED=true " + luau_features + " -define:RETIRED_MEMORY_FAULTS=" + retired_memory
# lib/core/luau/luau.odin and the cooker link their libraries from build/obj, so obj_dir must stay "build/obj".
luau_dir := obj_dir + "/luau"
# lib/core/physics/jolt/jolt.odin links its libraries from build/obj/jolt.
jolt_dir := obj_dir + "/jolt"
# lib/core/audio/plugin's tests load the mixer's library from here.
audio_dir := obj_dir + "/audio"
# The Visual Studio that CMake builds the C and C++ libraries with. CINNABAR_CMAKE_GENERATOR names another, such as
# "Visual Studio 18 2026", which the release workflow sets to the runner's.
cmake_generator := env("CINNABAR_CMAKE_GENERATOR", "Visual Studio 17 2022")
compressonator_dir := obj_dir + "/compressonator"
meshoptimizer_dir := obj_dir + "/meshoptimizer"
opus_dir := obj_dir + "/opus"
# lib/core/lz4/lz4.odin links its library from build/obj/lz4.
lz4_dir := obj_dir + "/lz4"
vorbis_dir := obj_dir + "/vorbis"
clusterlod_dir := obj_dir + "/clusterlod"
# LightUSD (TinyUSDZ) and the cooker's interface to it, tools/cook/usd, which tools/cook/usd.odin links from here.
lightusd_dir := obj_dir + "/lightusd"
# OpenVDB, oneTBB, zlib and the cooker's interface to them, tools/cook/vdb, which tools/cook/vdb.odin links from here.
openvdb_dir := obj_dir + "/openvdb"
# msdfgen's core and the cooker's interface to it, tools/cook/msdfgen, which tools/cook/msdf.odin links from here.
msdfgen_dir := obj_dir + "/msdfgen"
# Recast and the cooker's interface to it, tools/cook/recast, which tools/cook/recast.odin links from here.
recast_dir := obj_dir + "/recast"
# What tools/cook/compressonator builds from vendor/compressonator, which is checked out sparsely.
compressonator_paths := "cmp_core license applications/_libs/cmp_math"
# The cooker puts this in every script's cache key, so a Luau update cooks every script again.
luau_version := `git -C vendor/luau describe --tags --always`
# The cooker puts this in every texture's cache key, so a Compressonator update cooks every texture again.
compressonator_version := `git -C vendor/compressonator describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in every mesh's cache key, so a meshoptimizer update cooks every mesh again.
meshoptimizer_version := `git -C vendor/meshoptimizer describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in every mesh's cache key too, so an LZ4 update cooks every mesh again.
lz4_version := `git -C vendor/lz4 describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in every stage's keys, so a LightUSD update cooks every stage again.
lightusd_version := `git -C vendor/lightusd describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in the key of every fume that reads frames, so an OpenVDB update cooks them again. It is empty
# when vendor/openvdb is not checked out, and the cooker is then built without OpenVDB (see docs/content/kinds/fumes.md).
openvdb_version := `[ -f vendor/openvdb/CMakeLists.txt ] && git -C vendor/openvdb describe --tags --always 2>/dev/null || echo ""`
# Odin takes no empty define, so a cooker without OpenVDB is built without this one, and OPENVDB_VERSION is then "".
openvdb_define := if openvdb_version == "" { "" } else { "-define:OPENVDB_VERSION=" + openvdb_version }
# The cooker puts these in every sound's cache key, so an update of either cooks every sound again.
opus_version := `git -C vendor/opus describe --tags --always 2>/dev/null || echo unknown`
vorbis_version := `git -C vendor/vorbis describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in every font's cache key, so an msdfgen update cooks every font again.
msdfgen_version := `git -C vendor/msdfgen describe --tags --always 2>/dev/null || echo unknown`
# The cooker puts this in every navmesh tile's cache key, so a Recast update bakes every navmesh again.
recast_version := `git -C vendor/recastnavigation describe --tags --always 2>/dev/null || echo unknown`
content_root := project_dir + "/content"
# Every cook takes the game's content root and the engine's, so one scan gives every asset its .meta file.
roots := "--root game=" + content_root + " --root engine=lib/engine/content"
# What the cooker compiles shaders and materials with: DXC, the directory of the fixed header, cinnabar.hlsli, and the
# engine's material templates and SMAA's reference shader (vendor/smaa).
shader_tools := "--dxc " + dxc + " --include lib/core/gpu/shaders --include lib/engine/content/shaders --include vendor/smaa"
# The development loose cache, which the host reads from beside itself; the release loose cache, which the release cooks
# into; and the release's content beside its executable: the bundles that the package step writes from the release
# cache (see docs/content/blobs-and-loading.md#bundles).
cache_dir := dev_dir + "/content"
release_cache := obj_dir + "/release-cache/" + game
release_content := release_dir + "/content"
# The scripts' Luau definition file, which the cooker type checks against and luau-lsp reads.
script_types := obj_dir + "/script-types/cinnabar.d.luau"
# check, vet and lint take the standard game's package as the release entry point's project collection.
check_collections := collections + " -collection:project=lib/engine/game/standard"
packages := "lib/core lib/core/layout lib/core/math lib/core/profile lib/core/jobs lib/core/capture lib/core/gpu lib/core/gpu/null lib/core/gpu/" + gpu_backend + " lib/core/luau lib/core/physics lib/core/physics/host lib/core/physics/null lib/core/physics/jolt lib/core/physics/plugin lib/core/physics/conformance lib/core/audio lib/core/audio/host lib/core/audio/null lib/core/audio/adpcm lib/core/audio/opus lib/core/lz4 lib/core/audio/codec lib/core/audio/mixer lib/core/audio/plugin lib/core/audio/dll lib/core/audio/conformance lib/core/script lib/engine lib/engine/asset lib/engine/asset/format lib/engine/asset/cook_link lib/engine/wire lib/engine/wire/serve lib/engine/wire/servetest lib/engine/render lib/engine/debug lib/engine/ecs lib/engine/script lib/engine/scene lib/engine/streaming lib/engine/volume lib/engine/cut lib/engine/random lib/engine/nav lib/engine/ai lib/engine/ai/behavior_tree lib/engine/ai/utility lib/engine/ai/goap lib/engine/ai/goap/search lib/engine/ai/htn lib/engine/physics lib/engine/audio lib/engine/anim lib/engine/anim/graph lib/engine/cutscene lib/engine/camera lib/engine/sprite lib/engine/ui lib/engine/project lib/engine/save lib/engine/editor lib/engine/editor/link lib/engine/game lib/engine/game/standard/game lib/engine/game/runtime src/host tools/viewer tools/cook tools/cinnabar tools/ltc_fit tools/cloud_scatter tools/stbn tools/editorctl tools/refdiff samples/mygame/game"

# =================================
# Help
# =================================
[private]
default:
    @just --list

# =================================
# Setup
# =================================

# Install dependencies
install: install-agility install-dxc install-fidelityfx install-compressonator
    git submodule update --init --recursive
    # The sample's fumes' OpenVDB frames are in Git LFS (see docs/content/kinds/fumes.md#git-lfs). The release workflow,
    # which cooks no sample, sets CINNABAR_NO_LFS and does not fetch them.
    [ -n "${CINNABAR_NO_LFS:-}" ] || git lfs install --local > /dev/null
    [ -n "${CINNABAR_NO_LFS:-}" ] || git lfs pull

# Fetch Compressonator's block compression core at the commit that the repository pins. The repository is over 700 MB,
# so this is a blobless clone that checks out only what tools/cook/compressonator builds. .gitmodules marks the
# submodule `update = none`, so `git submodule update` never checks out the rest.
[script]
install-compressonator:
    set -euo pipefail
    dir=vendor/compressonator
    commit=$(git ls-files --stage "$dir" | awk '{print $2}')
    if [ ! -e "$dir/.git" ]; then
        rmdir "$dir" 2>/dev/null || true
        git clone --quiet --filter=blob:none --no-checkout --sparse "$(git config -f .gitmodules submodule.$dir.url)" "$dir"
        git submodule absorbgitdirs "$dir"
        git -C "$dir" sparse-checkout set --cone {{compressonator_paths}}
        # The clone has an empty index, which an ordinary checkout would keep as the deletion of every file.
        git -C "$dir" fetch --quiet --filter=blob:none origin "$commit"
        git -C "$dir" -c advice.detachedHead=false checkout --quiet --force --detach "$commit"
    fi
    git -C "$dir" sparse-checkout set --cone {{compressonator_paths}}
    if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)" != "$commit" ]; then
        git -C "$dir" fetch --quiet --filter=blob:none origin "$commit"
        git -C "$dir" -c advice.detachedHead=false checkout --quiet "$commit"
    fi
    echo "✓ Compressonator $(git -C "$dir" describe --tags --always)"

# Download the D3D12 Agility SDK runtime
[script]
install-agility:
    set -euo pipefail
    [ -f "{{agility_dir}}/D3D12Core.dll" ] && [ -f "{{agility_dir}}/LICENSE.txt" ] && exit 0
    mkdir -p "{{agility_dir}}"
    curl -sSfL -o "{{agility_dir}}/d3d12.nupkg" "https://www.nuget.org/api/v2/package/Microsoft.Direct3D.D3D12/{{agility_version}}"
    # A nupkg is a zip. Windows' own tar reads one: GitHub's runner image has no unzip from 20261207 on, and Git's tar is
    # GNU tar, which does not read a zip. It cannot drop an entry's folders and keep its name, so the DLLs, four folders
    # deep, and the files at the top come out in two calls.
    tar="$(cygpath -u "$SYSTEMROOT")/System32/tar.exe"
    "$tar" -xf "{{agility_dir}}/d3d12.nupkg" -C "{{agility_dir}}" --strip-components 4 build/native/bin/x64/D3D12Core.dll build/native/bin/x64/d3d12SDKLayers.dll
    # The licence and the list of the files that it lets a game redistribute go with an SDK package (just sdk).
    "$tar" -xf "{{agility_dir}}/d3d12.nupkg" -C "{{agility_dir}}" LICENSE.txt "distributable files.txt"
    rm "{{agility_dir}}/d3d12.nupkg"
    echo "✓ Agility SDK {{agility_version}}"

# Download the DirectX Shader Compiler
[script]
install-dxc:
    set -euo pipefail
    dir="$(dirname "{{dxc}}")"
    [ -f "{{dxc}}" ] && [ -f "$dir/LICENSE-MS.txt" ] && exit 0
    mkdir -p "$dir"
    curl -sSfL -o "$dir/dxc.zip" "https://github.com/microsoft/DirectXShaderCompiler/releases/download/v{{dxc_version}}/{{dxc_release}}.zip"
    # Windows' own tar, as in install-agility. It reads the archive's backslash separators as folders, so the DLLs come
    # out of bin/x64 in one call and the licences at the top in another. The licences go with an SDK package (just sdk).
    tar="$(cygpath -u "$SYSTEMROOT")/System32/tar.exe"
    "$tar" -xf "$dir/dxc.zip" -C "$dir" --strip-components 2 bin/x64/dxc.exe bin/x64/dxcompiler.dll bin/x64/dxil.dll
    "$tar" -xf "$dir/dxc.zip" -C "$dir" 'LICEN?E-*.txt'
    rm "$dir/dxc.zip"
    echo "✓ DXC {{dxc_version}}"

# Download the FidelityFX API's loader and FSR's library, both MIT-licensed (see vendor/fidelityfx/README.md)
[script]
install-fidelityfx:
    set -euo pipefail
    [ -f "{{fidelityfx_dir}}/amd_fidelityfx_upscaler_dx12.dll" ] && exit 0
    mkdir -p "{{fidelityfx_dir}}"
    base="https://raw.githubusercontent.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/v{{fidelityfx_version}}/Kits/FidelityFX/signedbin"
    for dll in amd_fidelityfx_loader_dx12.dll amd_fidelityfx_upscaler_dx12.dll; do
        curl -sSfL -o "{{fidelityfx_dir}}/$dll.part" "$base/$dll"
        mv "{{fidelityfx_dir}}/$dll.part" "{{fidelityfx_dir}}/$dll"
    done
    echo "✓ FidelityFX {{fidelityfx_version}}"

# Opt in to ReLAX: fetch NRD, which is under the NVIDIA RTX SDKs license, for cinnabar_nrd.dll (see vendor/nrd/README.md)
[script]
install-nrd:
    set -euo pipefail
    if [ -d "{{nrd_src}}/.git" ] && [ "$(git -C "{{nrd_src}}" describe --tags 2> /dev/null)" = "v{{nrd_version}}" ]; then exit 0; fi
    rm -rf "{{nrd_src}}" "{{nrd_dir}}"
    git clone -q -c advice.detachedHead=false --depth 1 --branch "v{{nrd_version}}" https://github.com/NVIDIA-RTX/NRD.git "{{nrd_src}}"
    echo "✓ NRD {{nrd_version}}, under the NVIDIA RTX SDKs license in {{nrd_src}}/LICENSE.txt"

# Setup project for first time
setup: install
    echo "✓ Project ready"

# Update all vendored submodules
update: update-luau update-compressonator update-meshoptimizer update-jolt update-lightusd update-openvdb update-opus update-vorbis update-msdfgen update-lz4 update-recast

# Update Luau to a release tag (default: latest)
[script]
update-luau tag="":
    set -euo pipefail
    git -C vendor/luau fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/luau tag --list '0.*' --sort=-v:refname | head -n 1)
    git -C vendor/luau checkout --quiet "$tag"
    git add vendor/luau
    echo "✓ Luau at $tag"

# Update Jolt to a release tag (default: latest)
[script]
update-jolt tag="":
    set -euo pipefail
    git -C vendor/jolt fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/jolt tag --list 'v*' --sort=-v:refname | head -n 1)
    git -C vendor/jolt -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/jolt
    echo "✓ Jolt at $tag"

# Update meshoptimizer to a release tag (default: latest)
[script]
update-meshoptimizer tag="":
    set -euo pipefail
    git -C vendor/meshoptimizer fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/meshoptimizer tag --list 'v*' --sort=-v:refname | head -n 1)
    git -C vendor/meshoptimizer -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/meshoptimizer
    echo "✓ meshoptimizer at $tag"

# Update LightUSD to a release tag (default: latest, release candidates included)
[script]
update-lightusd tag="":
    set -euo pipefail
    git -C vendor/lightusd fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/lightusd tag --list 'v*' --sort=-v:refname | head -n 1)
    git -C vendor/lightusd -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/lightusd
    echo "✓ LightUSD at $tag"

# Update OpenVDB to a release tag (default: latest). oneTBB and zlib stay where they are pinned: move them by hand with
# git -C vendor/tbb checkout <tag> when OpenVDB's minimum versions rise (see docs/content/kinds/fumes.md#the-build).
[script]
update-openvdb tag="":
    set -euo pipefail
    git -C vendor/openvdb fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/openvdb tag --list 'v*' --sort=-v:refname | grep -v -- '-' | head -n 1)
    git -C vendor/openvdb -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/openvdb
    rm -rf "{{openvdb_dir}}"
    echo "✓ OpenVDB at $tag"

# Update Opus to a release tag (default: latest)
[script]
update-opus tag="":
    set -euo pipefail
    git -C vendor/opus fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/opus tag --list 'v*' --sort=-v:refname | grep -vE 'alpha|beta|rc' | head -n 1)
    git -C vendor/opus -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/opus
    echo "✓ Opus at $tag"

# Update LZ4 to a release tag (default: latest)
[script]
update-lz4 tag="":
    set -euo pipefail
    git -C vendor/lz4 fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/lz4 tag --list 'v*' --sort=-v:refname | head -n 1)
    git -C vendor/lz4 -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/lz4
    echo "✓ LZ4 at $tag"

# Update libogg and libvorbis to release tags (default: latest)
[script]
update-vorbis tag="" ogg_tag="":
    set -euo pipefail
    git -C vendor/vorbis fetch --tags --quiet
    git -C vendor/ogg fetch --tags --quiet
    tag="{{tag}}"
    ogg_tag="{{ogg_tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/vorbis tag --list 'v*' --sort=-v:refname | grep -vE 'alpha|beta|rc' | head -n 1)
    [ -z "$ogg_tag" ] && ogg_tag=$(git -C vendor/ogg tag --list 'v*' --sort=-v:refname | grep -vE 'alpha|beta|rc' | head -n 1)
    git -C vendor/vorbis -c advice.detachedHead=false checkout --quiet "$tag"
    git -C vendor/ogg -c advice.detachedHead=false checkout --quiet "$ogg_tag"
    git add vendor/vorbis vendor/ogg
    echo "✓ libvorbis at $tag, libogg at $ogg_tag"

# Update msdfgen to a release tag (default: latest)
[script]
update-msdfgen tag="":
    set -euo pipefail
    git -C vendor/msdfgen fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/msdfgen tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9.]+$' | head -n 1)
    git -C vendor/msdfgen -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/msdfgen
    echo "✓ msdfgen at $tag"

# Update Recast to a release tag (default: latest)
[script]
update-recast tag="":
    set -euo pipefail
    git -C vendor/recastnavigation fetch --tags --quiet
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/recastnavigation tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9.]+$' | head -n 1)
    git -C vendor/recastnavigation -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/recastnavigation
    echo "✓ Recast at $tag"

# Update Compressonator to a release tag (default: latest)
[script]
update-compressonator tag="": install-compressonator
    set -euo pipefail
    git -C vendor/compressonator fetch --tags --quiet --filter=blob:none
    tag="{{tag}}"
    [ -z "$tag" ] && tag=$(git -C vendor/compressonator tag --list 'V*' --sort=-v:refname | head -n 1)
    git -C vendor/compressonator -c advice.detachedHead=false checkout --quiet "$tag"
    git add vendor/compressonator
    echo "✓ Compressonator at $tag"

# =================================
# Development
# =================================

alias b := build

# Build the host and the game DLL, and cook the game's scripts and scenes
build: host game-dll script-types scripts scenes shaders textures models meshes stages instance-sets materials effects animation_graphs audio fonts ui sprite_sheets navmeshes blackboards decisions perceptions worlds cutscenes fumes

# Build the development host
host: (agility-runtime dev_dir) (fidelityfx-runtime dev_dir) (nrd-runtime dev_dir) luau jolt opus lz4
    mkdir -p "{{dev_dir}}"
    odin build src/host {{dev_collections}} {{dev_defines}} -out:"{{dev_dir}}/host.exe" -debug

# Build the development host on the null GPU backend, which runs the editor's end-to-end test on a machine without a GPU. It
# runs the game's DLL and content beside it, as host.exe does.
null-host: luau jolt opus lz4
    mkdir -p "{{dev_dir}}"
    odin build src/host {{null_dev_collections}} {{dev_defines}} -out:"{{dev_dir}}/null-host.exe" -debug

# Build Luau: luau.dll for development, and static libraries for release builds, tests and the cooker
[script]
luau:
    set -euo pipefail
    for kind in static shared; do
        dir="{{luau_dir}}/$kind"
        shared=$([ "$kind" = shared ] && echo ON || echo OFF)
        [ -f "$dir/CMakeCache.txt" ] || cmake -S lib/core/luau -B "$dir" -G "{{cmake_generator}}" -A x64 -DCINNABAR_LUAU_SHARED=$shared > /dev/null
        targets=$([ "$kind" = shared ] && echo luau || echo "luau_shim luau_tools")
        cmake --build "$dir" --config Release --target $targets -- -m -nologo -v:quiet
    done
    # A running host keeps luau.dll locked. Luau is host code, so a changed luau.dll needs a host restart anyway.
    mkdir -p "{{dev_dir}}"
    cmp -s "{{luau_dir}}/shared/out/luau.dll" "{{dev_dir}}/luau.dll" || cp "{{luau_dir}}/shared/out/luau.dll" "{{dev_dir}}/"

# NRD's own build fetches NRI, ShaderMake, MathLib and the DXC that compiles its shaders.
# Build cinnabar_nrd.dll, which runs ReLAX, from the NRD that just install-nrd fetched, if it did
[script]
nrd:
    set -euo pipefail
    [ -f "{{nrd_src}}/Include/NRD.h" ] || exit 0
    [ -f "{{nrd_dir}}/CMakeCache.txt" ] || cmake -S lib/core/gpu/d3d12/nrd -B "{{nrd_dir}}" -G "{{cmake_generator}}" -A x64 -DNRD_DIR="$PWD/{{nrd_src}}" > /dev/null
    cmake --build "{{nrd_dir}}" --config Release --target cinnabar_nrd -- -m -nologo -v:quiet
    # The license goes where the DLL does.
    cp "{{nrd_src}}/LICENSE.txt" "{{nrd_dir}}/out/nvidia_nrd_LICENSE.txt"

# Build Jolt and its backend: physics_jolt.dll for development, and static libraries for release builds and tests
[script]
jolt:
    set -euo pipefail
    for kind in static shared; do
        dir="{{jolt_dir}}/$kind"
        shared=$([ "$kind" = shared ] && echo ON || echo OFF)
        [ -f "$dir/CMakeCache.txt" ] || cmake -S lib/core/physics/jolt -B "$dir" -G "{{cmake_generator}}" -A x64 -DCINNABAR_JOLT_SHARED=$shared > /dev/null
        cmake --build "$dir" --config Release --target physics_jolt -- -m -nologo -v:quiet
    done
    # A running host keeps physics_jolt.dll locked. The backend is host code, so a change needs a host restart anyway.
    mkdir -p "{{dev_dir}}"
    cmp -s "{{jolt_dir}}/shared/out/physics_jolt.dll" "{{dev_dir}}/physics_jolt.dll" || cp "{{jolt_dir}}/shared/out/physics_jolt.dll" "{{dev_dir}}/"

# Build the mixer as a library, audio_cinnabar.dll, as another audio backend would be (see
# docs/audio/backends.md#loading). The host links the mixer itself, so only --audio cinnabar and the tests load this.
[script]
audio-plugin: opus
    set -euo pipefail
    mkdir -p "{{audio_dir}}" "{{dev_dir}}"
    odin build lib/core/audio/dll -collection:cinnabar=lib -build-mode:dll -out:"{{audio_dir}}/audio_cinnabar.dll" -o:speed
    # A running host keeps the library locked. A backend is host code, so a change needs a host restart anyway.
    cmp -s "{{audio_dir}}/audio_cinnabar.dll" "{{dev_dir}}/audio_cinnabar.dll" || cp "{{audio_dir}}/audio_cinnabar.dll" "{{dev_dir}}/"

# Build Compressonator's block compression core for the cooker
compressonator: install-compressonator
    [ -f "{{compressonator_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/compressonator -B "{{compressonator_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{compressonator_dir}}" --config Release -- -m -nologo -v:quiet

# Build meshoptimizer and its cluster LOD builder for the cooker, with the static CRT that Odin links
meshoptimizer:
    [ -f "{{meshoptimizer_dir}}/CMakeCache.txt" ] || cmake -S vendor/meshoptimizer -B "{{meshoptimizer_dir}}" -G "{{cmake_generator}}" -A x64 -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded -DMESHOPT_INSTALL=OFF > /dev/null
    cmake --build "{{meshoptimizer_dir}}" --config Release -- -m -nologo -v:quiet
    [ -f "{{clusterlod_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/clusterlod -B "{{clusterlod_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{clusterlod_dir}}" --config Release -- -m -nologo -v:quiet

# Build Opus for the cooker and the runtime, with the static CRT that Odin links
opus:
    [ -f "{{opus_dir}}/CMakeCache.txt" ] || cmake -S vendor/opus -B "{{opus_dir}}" -G "{{cmake_generator}}" -A x64 -DOPUS_STATIC_RUNTIME=ON -DOPUS_INSTALL_PKG_CONFIG_MODULE=OFF -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF > /dev/null
    cmake --build "{{opus_dir}}" --config Release --target opus -- -m -nologo -v:quiet

# Build LZ4's block codec for the cooker and the runtime, with the static CRT that Odin links
lz4:
    [ -f "{{lz4_dir}}/CMakeCache.txt" ] || cmake -S lib/core/lz4 -B "{{lz4_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{lz4_dir}}" --config Release -- -m -nologo -v:quiet

# Build libogg and libvorbis's encoder for the cooker. The runtime decodes with vendor:stb/vorbis.
vorbis:
    [ -f "{{vorbis_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/vorbis -B "{{vorbis_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{vorbis_dir}}" --config Release -- -m -nologo -v:quiet

# Build LightUSD and the cooker's interface to it, with the static CRT that Odin links
lightusd:
    [ -f "{{lightusd_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/usd -B "{{lightusd_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{lightusd_dir}}" --config Release --target cn_usd -- -m -nologo -v:quiet

# Build OpenVDB's core library, oneTBB and zlib, and the cooker's interface to them, with the static CRT that Odin links.
# Without vendor/openvdb it builds nothing, and the cooker cooks no fume that reads frames.
openvdb:
    [ ! -f vendor/openvdb/CMakeLists.txt ] || [ -f "{{openvdb_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/vdb -B "{{openvdb_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    [ ! -f vendor/openvdb/CMakeLists.txt ] || cmake --build "{{openvdb_dir}}" --config Release --target cn_vdb -- -m -nologo -v:quiet

# Build msdfgen's core and the cooker's interface to it, with the static CRT that Odin links
msdfgen:
    [ -f "{{msdfgen_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/msdfgen -B "{{msdfgen_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{msdfgen_dir}}" --config Release -- -m -nologo -v:quiet

# Build Recast and the cooker's interface to it, with the static CRT that Odin links
recast:
    [ -f "{{recast_dir}}/CMakeCache.txt" ] || cmake -S tools/cook/recast -B "{{recast_dir}}" -G "{{cmake_generator}}" -A x64 > /dev/null
    cmake --build "{{recast_dir}}" --config Release -- -m -nologo -v:quiet

# Build the cooker
cook: luau compressonator meshoptimizer lightusd openvdb opus vorbis msdfgen lz4 recast
    mkdir -p "{{tools_dir}}"
    odin build tools/cook -collection:cinnabar=lib -define:LUAU_VERSION="{{luau_version}}" -define:COMPRESSONATOR_VERSION="{{compressonator_version}}" -define:MESHOPTIMIZER_VERSION="{{meshoptimizer_version}}" -define:LIGHTUSD_VERSION="{{lightusd_version}}" {{openvdb_define}} -define:OPUS_VERSION="{{opus_version}}" -define:LZ4_VERSION="{{lz4_version}}" -define:VORBIS_VERSION="{{vorbis_version}}" -define:MSDFGEN_VERSION="{{msdfgen_version}}" -define:RECAST_VERSION="{{recast_version}}" -out:"{{tools_dir}}/cook.exe" -o:speed

# Cook the game's scripts into the loose cache of the configuration. A script without a .meta file gets one: commit it.
scripts config="dev": cook
    "./{{tools_dir}}/cook.exe" scripts --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} --definitions "{{script_types}}" {{roots}}

# Cook the game's scenes into the loose cache of the configuration. A scene without a .meta file gets one: commit it.
scenes config="dev": cook
    "./{{tools_dir}}/cook.exe" scenes --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Bake the navmeshes of the game's scenes into the loose cache of the configuration, from the static colliders inside
# their navigation volumes (see docs/content/kinds/nav-meshes.md). Run it after the scenes and the meshes cook.
navmeshes config="dev": cook
    "./{{tools_dir}}/cook.exe" navmeshes --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Run the cook daemon, which cooks the game's and the engine's content into build/dev/content whenever they change, until
# it is stopped. A running game swaps the new blobs (see docs/content/daemon-and-operations.md#cook-daemon).
watch: cook install-dxc
    "./{{tools_dir}}/cook.exe" daemon --cache "{{cache_dir}}" --definitions "{{script_types}}" {{shader_tools}} {{roots}}

# Write the scripts' type definitions from the game's bindings
script-types: host game-dll
    "./{{dev_dir}}/host.exe" "{{dev_dir}}/{{game_dll_name}}.dll" --emit-script-types "{{script_types}}"

# Cook the game's textures and the engine's into the loose cache of the configuration. A texture without a .meta file
# gets one, with its usage guessed from its name: commit it.
textures config="dev": cook
    "./{{tools_dir}}/cook.exe" textures --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the shading models, materials and material instances of the game and the engine into the loose cache of the
# configuration: each material compiles a variant for each set of static switches that it or an instance uses.
materials config="dev": install-dxc cook
    "./{{tools_dir}}/cook.exe" materials --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{shader_tools}} {{roots}}

# Cook the game's models and the engine's into the loose cache of the configuration: each glTF mesh becomes a mesh with
# its own GUID in its model's .meta file. A model without a .meta file gets one: commit it, with the GUIDs it gains.
models config="dev": cook
    "./{{tools_dir}}/cook.exe" models --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's mesh files and the engine's into the loose cache of the configuration: each .mesh file is a mesh with
# its own GUID (see docs/content/kinds/meshes.md#mesh-files). A mesh without a .meta file gets one: commit it.
meshes config="dev": cook
    "./{{tools_dir}}/cook.exe" meshes --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's USD stages into the loose cache of the configuration: each stage's meshes and textures, and the text of
# its material instances and its prefab, which `just materials` and `just scenes` cook (see
# docs/content/kinds/stages.md#stages). A stage without a .meta file gets one: commit it, with the GUIDs it gains.
stages config="dev": cook
    "./{{tools_dir}}/cook.exe" stages --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's effects and the engine's into the loose cache of the configuration (see
# docs/content/kinds/effects.md#effects). An effect without a .meta file gets one: commit it.
effects config="dev": cook
    "./{{tools_dir}}/cook.exe" effects --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's fumes and the engine's into the loose cache of the configuration (see docs/content/kinds/fumes.md#fumes).
# A fume without a .meta file gets one: commit it.
fumes config="dev": cook
    "./{{tools_dir}}/cook.exe" fumes --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's sounds into the loose cache of the configuration (see docs/content/kinds/audio.md#audio). A sound without
# a .meta file gets one: commit it.
audio config="dev": cook
    "./{{tools_dir}}/cook.exe" audio --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's animation graphs into the loose cache of the configuration (see
# docs/content/kinds/animation-graphs.md#animation-graphs). A graph without a .meta file gets one: commit it.
animation_graphs config="dev": cook
    "./{{tools_dir}}/cook.exe" animation_graphs --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's instance sets, its .instances files, into the loose cache of the configuration (see
# docs/content/kinds/instance-sets.md). An instance set without a .meta file gets one: commit it.
instance-sets config="dev": cook
    "./{{tools_dir}}/cook.exe" instance-sets --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's blackboards into the loose cache of the configuration (see docs/content/kinds/blackboards.md#blackboards).
# A blackboard without a .meta file gets one: commit it.
blackboards config="dev": cook
    "./{{tools_dir}}/cook.exe" blackboards --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's decisions into the loose cache of the configuration, against their blackboards (see
# docs/content/kinds/decisions.md#decisions). A decision without a .meta file gets one: commit it.
decisions config="dev": cook
    "./{{tools_dir}}/cook.exe" decisions --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's perceptions into the loose cache of the configuration (see docs/content/kinds/perceptions.md#perceptions).
# A perception without a .meta file gets one: commit it.
perceptions config="dev": cook
    "./{{tools_dir}}/cook.exe" perceptions --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's worlds, the lists of scenes that stream, into the loose cache of the configuration (see
# docs/content/kinds/worlds.md#worlds). A world without a .meta file gets one: commit it.
worlds config="dev": cook
    "./{{tools_dir}}/cook.exe" worlds --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's cutscenes, their bindings and tracks on one time axis, into the loose cache of the configuration (see
# docs/content/kinds/cutscenes.md#cutscenes). A cutscene without a .meta file gets one: commit it.
cutscenes config="dev": cook
    "./{{tools_dir}}/cook.exe" cutscenes --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's fonts and their atlases into the loose cache of the configuration (see docs/content/kinds/fonts.md#fonts).
# A font without a .meta file gets one: commit it.
fonts config="dev": cook
    "./{{tools_dir}}/cook.exe" fonts --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's sprite sheets and the atlases of those that pack images into the loose cache of the configuration (see
# docs/content/kinds/sprite-sheets.md#sprite-sheets). A sheet without a .meta file gets one: commit it.
sprite_sheets config="dev": cook
    "./{{tools_dir}}/cook.exe" sprite_sheets --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's UI documents into the loose cache of the configuration (see docs/content/kinds/ui-documents.md#ui-documents).
# A document without a .meta file gets one: commit it.
ui config="dev": cook
    "./{{tools_dir}}/cook.exe" ui --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{roots}}

# Cook the game's shaders and the engine's into the loose cache of the configuration: each <name>.hlsl becomes one blob
# with an entry for each stage. A shader without a .meta file gets one: commit it.
shaders config="dev": install-dxc cook
    "./{{tools_dir}}/cook.exe" shaders --cache "{{ if config == "release" { release_cache } else { cache_dir } }}" --config {{config}} {{shader_tools}} {{roots}}

# Build the game DLL: the project's game package, or the standard game's when the project has no Odin (see
# docs/world/game-package.md). A running host picks it up and hot-reloads it.
game-dll: luau jolt opus lz4
    mkdir -p "{{dev_dir}}" "{{obj_dir}}/pdb"
    odin build "{{ if has_game_code == "true" { project_dir + "/game" } else { "lib/engine/game/standard/game" } }}" {{dev_collections}} {{dev_defines}} -build-mode:dll \
        -out:"{{dev_dir}}/{{game_dll_name}}.dll" \
        -pdb-name:"{{obj_dir}}/pdb/{{game_dll_name}}_$(date +%s%N).pdb" \
        -debug

# Build everything that a project outside the repository builds and runs with (see
# docs/overview/getting-started.md#the-engine): the host, the cooker, the standard game, the editor and cinnabar.exe.
engine: host cook engine-runtime editor cinnabar install-dxc

# Build cinnabar.exe, which builds, runs, edits and exports a project with this checkout (see
# docs/overview/getting-started.md)
cinnabar:
    mkdir -p "{{tools_dir}}"
    odin build tools/cinnabar -collection:cinnabar=lib -define:DXC_VERSION="{{dxc_version}}" -define:CINNABAR_VERSION="{{version}}" -out:"{{tools_dir}}/cinnabar.exe" -o:speed

# Package the engine for game developers without a checkout: build/sdk/cinnabar-<version>/ and its zip (see
# docs/overview/getting-started.md#the-engine). The package keeps the checkout's paths, so cinnabar.exe and the editor
# find its files as they find a checkout's. It holds what `just engine` builds, the editor as a self-contained publish
# in build/editor, the Odin source and the libraries that a project's game/ builds and links against, and the licences.
# Files are copied by name, never as whole build folders, which hold PDBs, logs and the hosts' DLL copies.
[script]
sdk: engine
    set -euo pipefail
    name="cinnabar-{{version}}"
    out="{{build_dir}}/sdk/$name"
    rm -rf "$out" "{{build_dir}}/sdk/$name.zip"
    mkdir -p "$out"
    put() { # put <file> [<path in the package>]
        mkdir -p "$(dirname "$out/${2:-$1}")"
        cp "$1" "$out/${2:-$1}"
    }
    for f in host.exe standard.dll luau.dll physics_jolt.dll D3D12/D3D12Core.dll D3D12/d3d12SDKLayers.dll \
        amd_fidelityfx_loader_dx12.dll amd_fidelityfx_upscaler_dx12.dll amd_fidelityfx_LICENSE.txt; do
        put "{{dev_dir}}/$f"
    done
    put "{{build_dir}}/runtime/runtime.exe"
    put "{{tools_dir}}/cook.exe"
    put "{{tools_dir}}/cinnabar.exe"
    for f in dxc.exe dxcompiler.dll dxil.dll; do put "$(dirname "{{dxc}}")/$f"; done
    # What a project's game/ links: the Luau, Jolt, Opus and LZ4 libraries that lib/'s foreign imports name.
    for f in luau/shared/out/luau.lib opus/Release/opus.lib lz4/out/cn_lz4.lib \
        jolt/static/out/physics_jolt.lib jolt/static/out/Jolt.lib; do
        put "{{obj_dir}}/$f"
    done
    for f in Luau.VM Luau.CodeGen Luau.Compiler Luau.Ast Luau.Bytecode Luau.Common luau_shim; do
        put "{{obj_dir}}/luau/static/out/$f.lib"
    done
    # The engine's Odin source, content, shaders and templates, as the repository has them, without the tests.
    git ls-files -z lib | while IFS= read -r -d '' f; do
        case "$f" in *_test.odin|*/testdata/*) continue ;; esac
        put "$f"
    done
    for f in SMAA.hlsl area.bin search.bin; do put "vendor/smaa/$f"; done
    dotnet publish src/editor/Cinnabar.Editor -nologo -v:quiet -c Release -r win-x64 --self-contained \
        -p:Version="{{version}}" -o "$out/build/editor"
    rm -f "$out"/build/editor/*.pdb
    put LICENSE
    put VERSION
    # The licences of the third-party parts that the package holds or that its programs link.
    licence() { # licence <part> <file>...
        local part="$1"; shift
        for f in "$@"; do put "$f" "licenses/$part/$(basename "$f")"; done
    }
    licence luau vendor/luau/LICENSE.txt vendor/luau/lua_LICENSE.txt
    licence jolt vendor/jolt/LICENSE
    licence opus vendor/opus/COPYING
    licence lz4 vendor/lz4/lib/LICENSE
    licence smaa vendor/smaa/LICENSE.txt
    licence fidelityfx vendor/fidelityfx/LICENSE.txt
    licence agility "{{agility_dir}}/LICENSE.txt" "{{agility_dir}}/distributable files.txt"
    licence dxc "$(dirname "{{dxc}}")"/LICEN?E-*.txt
    # The cooker's parts, which cook.exe links statically.
    licence meshoptimizer vendor/meshoptimizer/LICENSE.md
    licence msdfgen vendor/msdfgen/LICENSE.txt
    licence recastnavigation vendor/recastnavigation/License.txt
    licence lightusd vendor/lightusd/LICENSE vendor/lightusd/LICENSE.3rdparty
    licence openvdb vendor/openvdb/LICENSE vendor/openvdb/ext/THIRD-PARTY.md
    licence tbb vendor/tbb/LICENSE.txt vendor/tbb/third-party-programs.txt
    licence zlib vendor/zlib/LICENSE
    licence ogg vendor/ogg/COPYING
    licence vorbis vendor/vorbis/COPYING
    licence compressonator vendor/compressonator/license/license.txt vendor/compressonator/license/corelicense.txt
    # Odin's core library and the vendor libraries that the engine's programs compile in.
    odin_root="$(odin root)"
    licence odin "$odin_root/LICENSE"
    licence kb_text_shape "$odin_root/vendor/kb_text_shape/src/LICENSE"
    mkdir -p "$out/licenses/stb"
    sed -n '/This software is available under 2 licenses/,$p' "$odin_root/vendor/stb/src/stb_image.h" > "$out/licenses/stb/LICENSE.txt"
    # The editor's .NET runtime and its NuGet packages: each package's licence file where it has one, and every
    # package's licence as its .nuspec names it.
    dotnet_root="$(dirname "$(dirname "$(command -v dotnet)")")"
    [ -f "$dotnet_root/LICENSE.txt" ] || dotnet_root="$(dirname "$(command -v dotnet)")"
    licence dotnet "$dotnet_root/LICENSE.txt" "$dotnet_root/ThirdPartyNotices.txt"
    packages="$(cygpath -u "${NUGET_PACKAGES:-$USERPROFILE/.nuget/packages}")"
    list="$out/licenses/editor-packages.txt"
    echo "The editor's NuGet packages, and the licence that each one's .nuspec names." > "$list"
    dotnet list src/editor/Cinnabar.Editor package --include-transitive | awk '$1 == ">" {print $2, $NF}' | sort -u |
        while read -r id ver; do
            dir="$packages/${id,,}/$ver"
            spec="$(sed -n 's:.*<license type="expression">\(.*\)</license>.*:\1:p; s:.*<licenseUrl>\(.*\)</licenseUrl>.*:\1:p' "$dir/${id,,}.nuspec" 2>/dev/null | head -n 1)"
            echo "$id $ver: ${spec:-see the package}" >> "$list"
            for f in "$dir"/LICENSE* "$dir"/THIRD-PARTY-NOTICES*; do
                if [ -f "$f" ]; then put "$f" "licenses/nuget/$id/$(basename "$f")"; fi
            done
        done
    printf '%s\n' \
        "Cinnabar {{version}}: the engine, built, for making a game without the engine's repository." \
        "" \
        "Make a project:  build/tools/cinnabar.exe new <dir>" \
        "Open it:         build/tools/cinnabar.exe edit <dir>, or build/editor/editor.exe" \
        "" \
        "Put build/tools on the PATH, or name this folder with CINNABAR_ROOT. A project with a game/ folder of" \
        "Odin also needs Odin on the PATH. This folder can be read-only: everything that a build writes goes in" \
        "the project's build/ folder. LICENSE is the engine's licence, and licenses/ holds the third-party parts'." \
        > "$out/README.txt"
    # Windows' tar writes zip archives; Git Bash's does not.
    /c/Windows/System32/tar.exe -a -c -f "{{build_dir}}/sdk/$name.zip" -C "{{build_dir}}/sdk" "$name"
    echo "✓ $out ($(du -sh "$out" | cut -f1)), $out.zip ($(du -sh "$out.zip" | cut -f1))"

# Build what a project without Odin runs: the standard game's DLL for development, build/dev/standard.dll, and its
# release executable, build/runtime/runtime.exe, which an export copies beside the project's bundles under the game's
# name (see docs/world/game-package.md#releases).
engine-runtime: luau jolt opus lz4
    mkdir -p "{{dev_dir}}" "{{build_dir}}/runtime" "{{obj_dir}}/pdb"
    odin build lib/engine/game/standard/game {{dev_collections}} {{dev_defines}} -build-mode:dll         -out:"{{dev_dir}}/standard.dll" -pdb-name:"{{obj_dir}}/pdb/standard_$(date +%s%N).pdb" -debug
    odin build lib/engine/game/runtime {{collections}} -collection:project=lib/engine/game/standard {{luau_features}} -define:DEBUG_DRAW=false -define:PROFILE=false -define:MEMORY_STATS=false -define:BUNDLES=true -subsystem:windows -out:"{{build_dir}}/runtime/runtime.exe" -o:speed

# Copy the Agility SDK runtime next to an executable, where D3D12SDKPath points. The debug layer's library is for
# development only: a release turns the layer off.
[private]
agility-runtime dir layers="true": install-agility
    mkdir -p "{{dir}}/D3D12"
    cp "{{agility_dir}}/D3D12Core.dll" "{{dir}}/D3D12/"
    if [ "{{layers}}" = true ]; then cp "{{agility_dir}}/d3d12SDKLayers.dll" "{{dir}}/D3D12/"; else rm -f "{{dir}}/D3D12/d3d12SDKLayers.dll"; fi

# Copy cinnabar_nrd.dll next to an executable, where the D3D12 backend loads it, with NVIDIA's license, when it was
# built. Otherwise remove them, so a folder holds NRD only while it is opted in. A running host keeps the DLL loaded,
# so only a changed one is copied.
[private]
[script]
nrd-runtime dir: nrd
    set -euo pipefail
    mkdir -p "{{dir}}"
    if [ -f "{{nrd_dir}}/out/cinnabar_nrd.dll" ]; then
        cmp -s "{{nrd_dir}}/out/cinnabar_nrd.dll" "{{dir}}/cinnabar_nrd.dll" || cp "{{nrd_dir}}/out/cinnabar_nrd.dll" "{{dir}}/"
        cp "{{nrd_dir}}/out/nvidia_nrd_LICENSE.txt" "{{dir}}/"
    else
        rm -f "{{dir}}/cinnabar_nrd.dll" "{{dir}}/nvidia_nrd_LICENSE.txt"
    fi

# Copy FSR's libraries next to an executable, where the D3D12 backend loads them, with their license. A running host
# keeps them loaded, so only changed ones are copied.
[private]
fidelityfx-runtime dir: install-fidelityfx
    mkdir -p "{{dir}}"
    for dll in amd_fidelityfx_loader_dx12.dll amd_fidelityfx_upscaler_dx12.dll; do cmp -s "{{fidelityfx_dir}}/$dll" "{{dir}}/$dll" || cp "{{fidelityfx_dir}}/$dll" "{{dir}}/"; done
    cp vendor/fidelityfx/LICENSE.txt "{{dir}}/amd_fidelityfx_LICENSE.txt"

# Build and run the game in the development host, with the sample's project settings
dev: build
    "./{{dev_dir}}/host.exe" "{{dev_dir}}/{{game_dll_name}}.dll" --project "{{project_dir}}/project.settings"

# Build the viewer, which shows a host's shared frames in place of the editor's viewport
viewer: opus lz4
    mkdir -p "{{tools_dir}}"
    odin build tools/viewer {{collections}} -out:"{{tools_dir}}/viewer.exe" -debug

# Build editorctl, which drives a running editor from a terminal (see docs/editor/capture.md#automation)
editorctl:
    mkdir -p "{{tools_dir}}"
    odin build tools/editorctl -collection:cinnabar=lib -out:"{{tools_dir}}/editorctl.exe" -o:speed

# Build flickerstat, which measures how a still view changes over a directory of screenshots (see
# docs/editor/capture.md#flicker)
flickerstat:
    mkdir -p "{{tools_dir}}"
    odin build tools/flickerstat -collection:cinnabar=lib -out:"{{tools_dir}}/flickerstat.exe" -o:speed

# Build refdiff, which compares a screenshot with a path traced reference in linear light (see
# docs/rendering/reference-scenes.md)
refdiff:
    mkdir -p "{{tools_dir}}"
    odin build tools/refdiff -collection:cinnabar=lib -out:"{{tools_dir}}/refdiff.exe" -o:speed

# Compare the running editor's Game view of a reference scene with its path traced reference: open it with
# just edit reference_<name> first (see docs/rendering/reference-scenes.md). It sets the Game view to the reference's
# size, with the lit view, no tone mapping, bloom or post effects and the sun where the scene has it, at a quality
# preset, waits for the light to settle, takes screenshots into build/captures/reference/<name>, and compares their
# mean. Extra arguments go to refdiff, such as --probe 900,360. REFERENCE_STOPS=3 takes the screenshots 3 stops
# brighter, and tells refdiff, so that 8-bit codes round less of the dark parts' light.
[script]
reference name="room" preset="Ultra" settle="20" shots="8" *args: editorctl refdiff
    set -euo pipefail
    stops="${REFERENCE_STOPS:-0}"
    exposure=$(awk "BEGIN { print 2 * 2 ^ ($stops) }")
    ctl="./{{tools_dir}}/editorctl.exe"
    ref="samples/{{game}}/reference/{{name}}/reference.png"
    out="build/captures/reference/{{name}}"
    mkdir -p "$out"
    rm -f "$out"/shot-*.png "$out"/shot-*.json
    "$ctl" viewport --viewport 4 --set shown=true --set size=1280x720 --set qualityPreset={{preset}} \
        --set debugView=Lit --set exposureOffset="$stops" --set noToneMapping=true --set noBloom=true --set noPostEffects=true --set sunYaw=0 > /dev/null
    sleep {{settle}}
    shots=()
    for i in $(seq -w 1 {{shots}}); do
        "$ctl" screenshot --viewport 4 --out "$(pwd -W 2>/dev/null || pwd)/$out/shot-$i.png" > /dev/null
        shots+=("$out/shot-$i.png")
        sleep 0.25
    done
    "./{{tools_dir}}/refdiff.exe" "$ref" "${shots[@]}" --capture-exposure "$exposure" --out "$out/{{preset}}" {{args}}

# Write a screenshot of the running editor's viewport, with a JSON sidecar, and print the files: just screenshot --view depth
screenshot *args: editorctl
    "./{{tools_dir}}/editorctl.exe" screenshot {{args}}

# Write the last five seconds of the running editor's viewport as a GIF, and print the files
gif *args: editorctl
    "./{{tools_dir}}/editorctl.exe" gif {{args}}

# Fit the area lights' lookup tables to the Lit shading model's specular, into lib/engine/render/ltc_ggx.bin (see
# docs/rendering/lighting-and-shadows.md#area-lights). Run it after changing Lit's specular, and commit the table.
ltc-fit:
    mkdir -p "{{tools_dir}}"
    odin run tools/ltc_fit -o:speed -out:"{{tools_dir}}/ltc_fit.exe" -- lib/engine/render/ltc_ggx.bin

# Measure the clouds' sun term against a Monte Carlo reference, fit the diffusion floor to it, and print the comparison and
# the reference (see docs/rendering/clouds.md#multiple-scattering). Run it after changing the clouds' phase or
# sun term, and copy what it prints into the shaders, clouds.odin and clouds_test.odin.
cloud-scatter:
    mkdir -p "{{tools_dir}}"
    odin run tools/cloud_scatter -o:speed -out:"{{tools_dir}}/cloud_scatter.exe"

# Make the spatiotemporal blue noise that the ambient occlusion and the screen-space reflections sample, into
# lib/engine/content/textures/stbn_vec2.png (see docs/rendering/lighting-and-shadows.md#screen-space-reflections). It is
# the same for the same seed; commit the texture.
stbn:
    mkdir -p "{{tools_dir}}"
    odin run tools/stbn -collection:cinnabar=lib -o:speed -out:"{{tools_dir}}/stbn.exe" -- lib/engine/content/textures/stbn_vec2.png

# Run the game in shared mode, as the editor will, and show its frames in the viewer
[script]
dev-shared name="cinnabar": build viewer
    set -euo pipefail
    "./{{dev_dir}}/host.exe" "{{dev_dir}}/{{game_dll_name}}.dll" --project "{{project_dir}}/project.settings" --shared "{{name}}" &
    host=$!
    trap 'kill $host 2>/dev/null || true' EXIT
    # The viewer opens the shared objects, so the host must create them first.
    sleep 2
    "./{{tools_dir}}/viewer.exe" "{{name}}"

# Write the editor link's and the cook link's schemas, which the editor's source generator reads (see
# docs/editor/link.md#editor-link)
link-schema: host cook
    "./{{dev_dir}}/host.exe" --emit-link-schema "{{obj_dir}}/link/link-schema.json"
    "./{{tools_dir}}/cook.exe" --emit-link-schema "{{obj_dir}}/link/cook-schema.json"

# Build the editor (see docs/editor/processes-and-projects.md#c-projects)
editor: link-schema
    dotnet build src/editor -nologo -v:quiet

# Build everything and run the game in the editor, on a scene of the content's scenes: just edit reference_room
edit scene="main": build editor
    "./{{obj_dir}}/dotnet/bin/Cinnabar.Editor/debug/editor.exe" --host "{{dev_dir}}/host.exe" --game "{{dev_dir}}/{{game_dll_name}}.dll" --scene "{{content_root}}/scenes/{{scene}}.scene" \
        --cook "{{tools_dir}}/cook.exe" --cache "{{cache_dir}}" --definitions "{{script_types}}" {{shader_tools}} {{roots}} \
        --project "{{project_dir}}/project.settings"

# Build the statically linked release executable into build/release, with its content's bundles and project settings
# beside it, so the folder runs from anywhere as it is. The executable is a Windows application, without a console: it
# logs to %LOCALAPPDATA%\<game.name>\log.txt (see docs/world/game-package.md#releases). A project.user.settings beside it
# goes, so that the folder does not give every player one machine's settings.
# The release cache is the game's own, and the cook in one pass deletes the blobs of assets that left its content, so the
# bundles hold only its content's (see docs/content/blobs-and-loading.md#bundles).
release: (agility-runtime release_dir "false") (fidelityfx-runtime release_dir) (nrd-runtime release_dir) luau jolt opus lz4 script-types cook install-dxc
    "./{{tools_dir}}/cook.exe" all --cache "{{release_cache}}" --config release --definitions "{{script_types}}" {{shader_tools}} --prune {{roots}}
    mkdir -p "{{release_dir}}"
    rm -f "{{release_dir}}"/*.exe "{{release_dir}}/project.user.settings"
    cp "{{project_dir}}/project.settings" "{{release_dir}}/project.settings"
    rm -rf "{{release_content}}"
    "./{{tools_dir}}/cook.exe" package --cache "{{release_cache}}" --out "{{release_content}}" --project "{{project_dir}}/project.settings"
    odin build lib/engine/game/runtime {{collections}} -collection:project="{{release_project}}" {{luau_features}} -define:DEBUG_DRAW=false -define:PROFILE=false -define:MEMORY_STATS=false -define:CAPTURE=false -define:BUNDLES=true -subsystem:windows -out:"{{release_dir}}/{{game}}.exe" -o:speed

# Build and run the release executable
run-release: release
    "./{{release_dir}}/{{game}}.exe"

# =================================
# Code Quality
# =================================

check:
    for p in {{packages}}; do odin check "$p" {{check_collections}} -no-entry-point || exit 1; done

vet:
    for p in {{packages}}; do odin check "$p" {{check_collections}} -no-entry-point -vet -vet-tabs -vet-style -vet-semicolon || exit 1; done

lint:
    for p in {{packages}}; do odin check "$p" {{check_collections}} -no-entry-point -vet -vet-tabs -vet-style -strict-style -warnings-as-errors || exit 1; done
    # The cooker again with OpenVDB's code, which the loop above leaves out. A check links nothing, so it needs no
    # vendor/openvdb and runs in CI too.
    odin check tools/cook {{check_collections}} -no-entry-point -vet -vet-tabs -vet-style -strict-style -warnings-as-errors -define:OPENVDB_VERSION=lint

# Check that every docs/<path>.md#<section> link in the source, the justfile and the docs resolves to a heading
docs-check:
    python -I tools/check_docs.py .

# Write the sample's generated sounds (see docs/content/kinds/audio.md#the-samples-sounds). Commit what it writes.
sample-audio:
    python -I tools/audio_samples.py .

# Write the sample's generated textures, such as the bricks' height map (see docs/rendering/materials.md#parallax-occlusion-mapping).
# Commit what it writes.
sample-textures:
    python -I tools/surface_textures.py .

# Write the samples' weather maps, the clouds' coverage, precipitation and type (see docs/rendering/clouds.md#weather).
# Commit what it writes.
sample-weather:
    python -I tools/weather_map.py .

# odinfmt takes one path a call, so each folder is its own line.
fmt:
    odinfmt lib -w
    odinfmt src -w
    odinfmt samples -w
    odinfmt tools -w

# =================================
# Intel sample
# =================================

# Unpack the Intel sample's downloads, the zips in samples/intel/downloads, into samples/intel/content/.unpacked, where
# its stages read them (see samples/intel/README.md). It leaves out the files that no stage reads: the 3ds Max, FBX,
# Blender and glTF versions and the renders. A missing zip is skipped with a note, so either scene can come first.
[script]
intel-unpack:
    set -euo pipefail
    src=samples/intel/downloads
    dst=samples/intel/content/.unpacked
    mkdir -p "$dst"
    # Windows' own tar, as in install-agility.
    tar="$(cygpath -u "$SYSTEMROOT")/System32/tar.exe"
    for zip in main_sponza.zip pkg_a_curtains.zip JungleRuins_1_0_1b.zip; do
        if [ ! -f "$src/$zip" ]; then
            echo "skipped $zip: not in $src (see samples/intel/README.md)"
            continue
        fi
        echo "unpacking $zip"
        # An --exclude pattern matches a file in any folder, so it leaves files out by extension wherever they are.
        "$tar" -xf "$src/$zip" -C "$dst" --exclude '*.max' --exclude '*.fbx' --exclude '*.blend' --exclude '*.blend1' --exclude '*.gltf' --exclude '*.bin' --exclude '*.pdf' --exclude '*/Render_*.png' --exclude '*/desktop.ini'
    done

# Report what the Intel sample's stages make, against the renderer's limits (see docs/rendering/assets.md#gpu-residency)
intel-report: cook
    "./{{tools_dir}}/cook.exe" stage-report samples/intel/content/sponza/sponza_main.usda samples/intel/content/sponza/sponza_curtains.usda samples/intel/content/jungle/jungle_ruins.usda

# =================================
# Testing
# =================================

# The cooker's tests compile shaders, so they need DXC.
test: luau jolt opus lz4 vorbis audio-plugin compressonator meshoptimizer lightusd openvdb msdfgen recast link-schema install-dxc
    for p in lib/core lib/core/testlog lib/core/layout lib/core/math lib/core/profile lib/core/jobs lib/core/capture lib/core/gpu lib/core/gpu/null lib/core/physics lib/core/physics/host lib/core/physics/null lib/core/physics/jolt lib/core/physics/plugin lib/core/audio/host lib/core/audio/null lib/core/audio/adpcm lib/core/audio/codec lib/core/audio/mixer lib/core/audio/plugin lib/core/lz4 lib/core/script lib/engine/asset lib/engine/asset/format lib/engine/asset/cook_link lib/engine/wire lib/engine/wire/serve lib/engine/render lib/engine/debug lib/engine/ecs lib/engine/script lib/engine/scene lib/engine/streaming lib/engine/volume lib/engine/cut lib/engine/random lib/engine/nav lib/engine/ai lib/engine/ai/behavior_tree lib/engine/ai/utility lib/engine/ai/goap lib/engine/ai/htn lib/engine/physics lib/engine/audio lib/engine/anim lib/engine/anim/graph lib/engine/cutscene lib/engine/camera lib/engine/sprite lib/engine/ui lib/engine/project lib/engine/save lib/engine/editor lib/engine/editor/link lib/engine/game src/host tools/cook tools/cinnabar tools/ltc_fit tools/cloud_scatter tools/stbn tools/flickerstat tools/refdiff; do odin test "$p" {{collections}} -define:LUAU_VERSION="{{luau_version}}" -define:COMPRESSONATOR_VERSION="{{compressonator_version}}" -define:MESHOPTIMIZER_VERSION="{{meshoptimizer_version}}" -define:LIGHTUSD_VERSION="{{lightusd_version}}" {{openvdb_define}} -define:OPUS_VERSION="{{opus_version}}" -define:LZ4_VERSION="{{lz4_version}}" -define:VORBIS_VERSION="{{vorbis_version}}" -define:MSDFGEN_VERSION="{{msdfgen_version}}" -define:RECAST_VERSION="{{recast_version}}" -define:DXC_VERSION="{{dxc_version}}" || exit 1; done
    # The optional direct field access path must behave the same (see docs/scripting/embedding.md#direct-field-access).
    odin test lib/engine/script {{collections}} -define:LUAU_DIRECT_ACCESS=true
    # Release builds have no profiler, and everything must still run (see docs/core/profiling.md#builds).
    for p in lib/core/profile lib/core/jobs; do odin test "$p" {{collections}} -define:PROFILE=false || exit 1; done
    # Nor do they count memory (see docs/core/jobs-and-memory.md#measuring-memory).
    odin test lib/core {{collections}} -define:MEMORY_STATS=false
    # The debug mode in which retired memory faults must keep frame and level memory working (see
    # docs/core/jobs-and-memory.md#retired-memory).
    odin test lib/core {{collections}} -define:RETIRED_MEMORY_FAULTS=true
    # The editor's unit tests start no process (see docs/overview/conventions.md#tests); just test-e2e runs the one that does.
    dotnet test --project src/editor/Cinnabar.Editor.Tests

# The editor's end-to-end test: the null host, with no audio, and the cook daemon, driven over their links (see
# docs/editor/processes-and-projects.md#the-end-to-end-test). It needs the game, its content and the cooker built.
test-e2e: build null-host cook
    dotnet test --project src/editor/Cinnabar.Editor.EndToEnd

# Time the creation of thousands of resources on the D3D12 device (see docs/gpu/resources-and-pipelines.md#memory) and
# streams through the staging ring and through buffers of their own (see docs/gpu/queues-streaming-readback.md#streaming),
# and run ReLAX on it when cinnabar_nrd.dll is built (see docs/gpu/denoisers.md#nrd). It needs a GPU, so just test leaves
# it out. The Agility SDK sits beside the executable, as beside the host.
gpu-bench: (agility-runtime obj_dir + "/gpu-bench" "false") (fidelityfx-runtime obj_dir + "/gpu-bench") (nrd-runtime obj_dir + "/gpu-bench")
    odin test lib/core/gpu/d3d12 {{collections}} -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=gpu_d3d12.resource_creation,gpu_d3d12.stream_staging,gpu_d3d12.relax_denoises_on_the_device -out:"{{obj_dir}}/gpu-bench/gpu-bench.exe"

# =================================
# Cleanup
# =================================

clean:
    rm -rf "{{build_dir}}"

# =================================
# Utilities
# =================================

all: clean fmt lint test build release

info:
    odin version
    odin report
    @echo ""
    @just --list

# Tag main's commit with VERSION's version and push the tag. The release workflow pushes the same annotated tag itself
# when VERSION changes on main (see docs/overview/building-and-running.md#releases-of-the-engine), and publishes the
# release on a tag that this pushed first.
[script]
add-tag:
    set -euo pipefail
    version="{{version}}"
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
        echo "error: VERSION must hold a semantic version such as 1.2.3, not '$version'" >&2
        exit 1
    fi
    if git rev-parse -q --verify "refs/tags/v$version" > /dev/null; then
        echo "error: the tag v$version is already there. Change VERSION first." >&2
        exit 1
    fi
    git push origin main
    git tag -a "v$version" -m "Release v$version"
    git push origin "v$version"
