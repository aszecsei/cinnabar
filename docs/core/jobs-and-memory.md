# Jobs and memory

The two services everything else is built on: the fiber job system in `lib/core/jobs`, and the memory arenas that `core` owns so that they survive a code reload. The rules here (frame-scoped jobs, no thread-local state, no OS locks across a yield) are the ones [World](../world/README.md) and [Rendering](../rendering/README.md) rely on.

**In this document:** [Job system](#job-system) · [Memory](#memory)

## Job system

The job system in `lib/core/jobs` has one worker thread per core and a pool of fibers. Jobs wait on atomic counters. Job entry procedures can come from the game DLL.

- **Interface:** a `Job` is a procedure and a data pointer. `jobs_run(jobs, &counter)` starts jobs and adds them to a `Counter`. `jobs_wait(&counter)` suspends the calling fiber until the counter is zero. A zero `Counter` is ready to use, and it can live on the stack of the fiber that waits for it.
- **Game access:** the game calls the job system through `Platform_API`. The game DLL contains its own copy of `lib/core/jobs` for the types, but that copy's scheduler is not running.
- **Main thread:** the frame runs on the main thread's own fiber. While that fiber waits, the main thread runs jobs. The main fiber resumes only on the main thread, so window calls from the frame code stay on the window's thread.
- **Jobs are frame-scoped.** A job must not stay suspended across a frame boundary. A suspended fiber's stack holds return addresses into the DLL, so the [reload sequence](../overview/hot-reload.md#reload-sequence) requires a drained job system. `core` waits for all frame jobs at the end of each frame, and logs an error if any were still running. Logic that spans frames belongs in [scripts](../scripting/README.md).
- **Background jobs:** `jobs.run_background` starts jobs that may run across frames. They must run only host code, so the host can never unload code that they run. The GPU backend compiles pipelines this way, and the host reads file ranges for the game this way ([Platform](platform.md#file-reads)). Background jobs are not part of `Platform_API`.
- **No thread-local state in jobs.** A fiber can resume on a different thread. Jobs must not use `@thread_local` variables or the runtime's default `context.temp_allocator`. Each job's fiber has its own scratch arena as `context.temp_allocator`. It is freed when the next job starts on the fiber (see [Temporary memory](#temporary-memory)).
- **No OS locks across a yield.** An OS lock blocks its thread, so a fiber that waits while it holds one can deadlock the workers. Use the fiber-aware `jobs.Mutex` (`jobs_lock` and `jobs_unlock`) for any section that waits. A fiber that finds the mutex locked suspends, and its thread runs other jobs. The unlocking fiber hands the mutex to the oldest waiter. An OS lock is still fine for a short section that never waits.

### How the engine uses it

The pattern is the same everywhere: split work into chunks, start one job per batch of chunks, wait on one counter. The ECS's systems start a job per batch of 4 chunks with a driver job per system ([World](../world/ecs.md#systems)); render extraction and the render graph's passes run a job per chunk or per pass piece ([World](../world/render-extraction.md#render-extraction), [GPU](../gpu/render-graph.md#render-graph)); the GPU backend translates each command buffer on its own job ([GPU](../gpu/command-buffers.md#submission)); the cooker compresses each texture mip's rows across every core ([Content pipeline](../content/identity-and-cooking.md#cooking)). Anything a job writes goes to memory that the job's data pointer names, usually frame memory, never to a global or a thread-local.

## Memory

`core` reserves large virtual address ranges at startup and hands out arenas with distinct lifetimes:

| Arena | Lifetime | Survives code reload |
|---|---|---|
| Permanent | Process | Yes |
| Frame | One frame, double-buffered | Not applicable |
| Level | Until the level unloads, with the GPU `Level` scope (see [Level memory](#level-memory)) | Yes |
| Scene | One for each loaded scene, until that scene or the level unloads, with the scene's GPU scope (see [Scene memory](#scene-memory)) | Yes |
| Asset | Managed by the asset runtime, which allocates from `asset_allocator` (the host's heap, counted, see [Measuring memory](#measuring-memory)) | Yes |
| Script heap | Managed by the script VM | Yes |

All arenas belong to the host. Game-side code allocates from them through allocators passed in `context` or held in `Game_State`.

Game-side stores that must not move, such as world storage, reserve virtual memory directly with `memory_reserve` and `memory_commit` in `Platform_API`. They hold no allocator, so they survive code reload. `core` releases every reservation that the game still holds at a soft restart.

Frame memory is where almost everything transient goes: command buffers, the render graph, extraction records, the editor's messages for the game, and each job's scratch. It is double-buffered because the GPU backend's translation jobs of frame N can still be reading command buffers when frame N+1 starts recording. A pointer kept longer reads zeros or another frame's data, and the debug mode in [Retired memory](#retired-memory) makes it fault.

### Temporary memory

`context.temp_allocator` holds scratch for the code that runs now. It is freed when that code's next unit of work starts, and which arena it is depends on where the code runs:

| Where the code runs | `context.temp_allocator` | Freed |
|---|---|---|
| The main fiber: the game's frame code, and the host's code between frames | The main thread's runtime arena | When the next `begin_frame` starts |
| A job | The fiber's scratch arena | When the next job starts on the fiber |
| A thread of its own, such as the capture worker or the cook daemon | The thread's own runtime arena | When the thread frees it |

- **Keep nothing past the free.** Data that a later frame reads goes in scene, level or permanent memory, or the heap. This includes a path that the loop checks on each frame, and a request that waits for the GPU. `begin_frame` zeroes the arena's first block and gives the others back to the heap. A pointer kept past the free reads zeros or another frame's data from the first block, with no error. In a later block, it is a use after free.
- **The game's allocations go to the host's arena.** `Game_API` procedures take the host's context, so `begin_frame` frees what the game DLL's frame code allocated. `log` rewinds the temporary memory that a log line takes, but only in the image whose runtime owns the arena, and only once the arena has its first block. The DLL has its own copy of the runtime, so a log line in game code holds its text until the frame ends.
- **A thread of its own frees its own.** Its loop calls `free_all(context.temp_allocator)` on each pass, as the capture worker does after each job. Or it formats into stack buffers, as the editor link's threads and the audio mixer do.
- **A context restored on another thread drops the first thread's temporary allocator.** A backend calls the host from its own threads and from jobs, with a context that the host captured on the main thread. The audio and physics hosts restore it with no temporary allocator, and give a backend's log line to the logger as it is. The audio device's callbacks give the backend's thread its own arena, which only a refused writer's one log line takes from.
- **The Resource Monitor shows it.** The host reports the most that the main thread's arena held when a frame freed it, and the process's private memory, which grows when any memory leaks. Temporary memory is part of the uncounted memory, so a leak of it makes that line grow too (see [Measuring memory](#measuring-memory)).

### Level memory

The Level arena holds data that lives as long as the loaded level. The game allocates from it through `level_allocator` in `Platform_API`. `level_unload` frees all of it at once and destroys the GPU resources in the `Level` scope (see [GPU](../gpu/resources-and-pipelines.md#resources)), so a level that unloads leaves no holes in the heap. Freeing one allocation does nothing.

- **Who unloads it:** a level is every scene that the world holds ([World: Scenes](../world/scenes.md#the-level)). `scene.unload_level` despawns every entity, forgets every scene, and calls `level_unload`. `scene.load` calls it before it adds a scene, and so does the editor's load of its scenes (see [Editor](../editor/document-and-scenes.md#document-model)). A soft restart unloads the level too, because the level belongs to the game that loaded it.
- **One scene:** scenes load into the level and unload from it one at a time (`scene.add_scene`, `scene.unload_scene`). Neither unloads the level. Each loaded scene has its own memory (see [Scene memory](#scene-memory)), which holds its map from scene ID to entity. So a scene that unloads frees its data, and a game that streams many scenes in one level does not grow the Level arena.
- **When:** between frames, outside the script phase, when no job holds level memory.
- **Holders:** `level_generation` counts the unloads. A holder of level data keeps the generation that it allocated in. When the generation changes, its data is gone, and it drops its pointers before it reads them. With `RETIRED_MEMORY_FAULTS`, a holder that reads them anyway faults (see [Retired memory](#retired-memory)). The map of a scene that came into the world without `scene.add_scene` is level data, and it follows this rule (`maps` in `lib/engine/scene/scenes.odin`).

### Scene memory

Each loaded scene has its own memory and GPU scope, beside the level's. A scene that unloads frees them while the other scenes' data stays.

- **What it is:** `core` keeps a table of `MAX_SCENE_MEMORY` (128) slots in the host (`Scene_Memories` in `lib/core/scene_memory.odin`). `scene_memory_open` in `Platform_API` gives a free slot an arena that reserves its own 256 MB range of addresses, and returns a `Scene_Memory` handle. `scene_memory_allocator` gives the arena's allocator. `scene_memory_close` releases the range and destroys the GPU resources in the scene's scope (`scene_memory_scope`, see [GPU](../gpu/resources-and-pipelines.md#resources)). Freeing one allocation does nothing.
- **Why a range for each scene:** a closed scene gives its pages and its addresses back to the operating system, so the heap gets no holes and an unloaded scene keeps no committed memory. A pool of reused chunk arenas would keep a large scene's pages after it unloads, or need a free list of chunks that can fragment. 64 bits of address space make one range for each scene cheap. Only the pages that a scene uses are committed. Each part of a sublevel takes a slot, which is why the table has 128 ([Sublevels: Scene memory](../world/sublevels.md#scene-memory)).
- **Who opens and closes it:** `scene.add_scene` opens a scene's memory, and `scene.unload_scene` closes it. `scene.memory_of` and `scene.allocator_of` give it to game code. `add_scene` refuses a scene when every slot is open. `level_unload` closes every scene's memory too, so a soft restart and `scene.unload_level` free it.
- **When:** between frames, outside the script phase, when no job holds the scene's memory.
- **Holders:** a `Scene_Memory` has a generation for its slot. A holder of scene data keeps the handle beside its data. When `scene_memory_alive` returns false, the scene unloaded, and the holder drops its pointers before it reads them. A slot that opens again has a new generation, so an old handle never becomes alive again. The scenes' maps from scene ID to entity follow this rule (`maps` in `lib/engine/scene/scenes.odin`).
- **Code reload:** the table is the host's, so a scene's memory survives a code reload.

### Measuring memory

The host sends its memory to the editor's [Resource Monitor](../editor/shell-and-panels.md#resource-monitor) four times a second. `core.memory_stats` reads it between frames.

| Line | What it is |
|---|---|
| Private memory | The process's private memory, from Windows: the heap, the arenas' committed pages, every thread's temporary memory, the driver's memory and the stacks |
| Uncounted memory | The private memory less the pages that the lines below commit: the permanent, frame and Level arenas, the scenes, the fibers' scratch and the game's reservations |
| Permanent, Level and Scene memory | Each arena's bytes in use, and each open scene memory's, by its slot |
| Frame memory, most, and Temp memory, most | The most that a frame's arena used, with the 10 call sites that took the most of it, and the most that the main thread's temporary memory held when a frame freed it |
| Fiber scratch | What the fibers' scratch arenas hold, all of them and the most that one holds |
| Game reservations | The pages that the game committed in the memory it reserved, out of the addresses that it reserved |
| Heap a frame | The operations on the host's heap, and the bytes that they asked for, for each frame of the interval, and each user's part |

- **Uncounted memory finds leaks.** It is what no other line knows about: the heap, every thread's temporary memory, the driver's memory and the stacks. A leak of any of them makes it grow, as the main thread's temporary memory grew before `begin_frame` freed it. It leaves temporary memory in on purpose, so that leak shows. Its size says little: in the sample's scene it is 3.2 GB of the 3.3 GB of private memory. Its growth over time finds a leak.
- **Pages, not bytes in use.** Private memory counts committed pages, so the uncounted line takes away each arena's committed pages. A static arena keeps its pages when it is freed, so they are the most that it ever used. A fiber's scratch commits each block in full, and keeps its blocks until the next job on the fiber starts. The arenas' lines show their bytes in use.
- **The game's reservations** are asked of Windows (`VirtualQuery`), because the game commits pages without telling `core`.
- **Fibers' scratch** is read under each arena's lock, because background jobs allocate between frames.
- **The heap is counted, not measured.** `core.counted_heap` wraps the process's heap and counts each user's allocations, resizes and frees, with atomics, and the bytes that the allocations and resizes asked for. It cannot count the bytes that are live: a `free` of a pointer passes no size. The users are the context's allocator (`Other`: the host's main thread, the jobs and the game's code, which run with the host's context), `heap_allocator` (`Game`), `asset_allocator` (`Assets`), the GPU backend (`Gpu`) and the physics backend (`Physics`). The physics backend runs on the jobs, so its operations for each frame show whether the heap's lock is worth a faster heap. The script VM's heap, the audio host, the file reads and the audio ring call the heap directly, and a thread that starts with a default context, such as the capture worker, uses it too, so none of these are counted. The allocator is host code, because an allocator holds a procedure (see [Hot reload](../overview/hot-reload.md#rules)).
- **Frame memory by call site.** Every allocator call gets its caller's location, and frame memory is never freed piece by piece, so a table of bytes and counts for each call site is enough. It keeps no live allocations, as `mem.Tracking_Allocator` does. `begin_frame` gives the game a frame allocator whose data is a slot for its arena. The slot points at the arena's table, and the allocator adds each allocation's size to its site's row, or a resize's growth when it grows in place. A site is its file's string, its line and its column. Jobs allocate at the same time, so a row is claimed with a compare-and-swap and its counts are atomics. The thread that claims a row copies the site's file and procedure into the table's own memory, so a row never points into the game DLL's image, and a reload changes nothing. A table has 4096 rows, and the sites that find no room add up in one row, which the panel shows as `Other sites`. There is a table for each frame arena, and one for the peak. When `begin_frame` frees an arena whose frame used more than any since the last read, that arena's table becomes the peak and the old peak's table, cleared, takes its place. Otherwise the arena's table is cleared. `memory_stats` gives the peak's 10 largest sites, so they are the sites of the frame that `Frame memory, most` reports (`lib/core/frame_sites.odin`). The sample's frames make about 790 allocations at about 150 sites. A frame like that, on one thread, costs about 39 µs more in the dev host's `-debug` build, under 1% of the sample's 4.4 ms frame, and about 15 µs more with `-o:speed`. Threads that allocate at the same sites at once pay more: 80 to 130 ns an allocation, with 8 threads and `-o:speed`.
- **A release counts nothing.** The counts and the frame memory's call sites are behind `MEMORY_STATS`, on by default, as the profiler is. `just release` and `just engine-runtime` build with `-define:MEMORY_STATS=false`, so the heap is the runtime's own, and the release has no editor to read them.

### Retired memory

A host built with `-define:RETIRED_MEMORY_FAULTS=true` faults at the read or write that uses a pointer kept past its frame or its level. Turn it on when data reads as zeros or as another frame's or level's data, or to check that new code keeps nothing past its arena. `CINNABAR_RETIRED_MEMORY=true just build` builds the host, the null host and the game DLL with it. Other builds do not change.

- **Frame memory:** the host cycles through 8 frame arenas in place of 2, and frame N uses arena N mod 8. Frames N and N-1 stay readable, as the double buffer needs. When `begin_frame` starts frame N, it makes frame N-2's arena no-access, so a pointer 2 to 7 frames stale faults. An arena becomes readable and writable again just before its next turn, and `begin_frame` frees it as before.
- **The first page:** a frame arena's first page holds its header, which `memory_stats` reads, and the first 4 KB of its data. It is read-only, so a stale write there faults and a stale read does not.
- **Level memory:** `level_unload` decommits the whole Level arena, its header included, and the level continues in a new arena. Any access to the old one faults. The host keeps the addresses of the last 8 retired arenas, so that no later reservation takes them, and releases older ones. A retired arena has no pages, so it costs only addresses.
- **Scene memory** needs no mode: `scene_memory_close` releases the scene's range, so a stale pointer faults unless a later reservation takes the same addresses.
- **What a fault says:** when an access violation is in retired memory, the host writes one line to stderr, which the editor shows. The line gives the address, and the frame that used the memory and how many frames ago, or the level generation that held it and how many unloads ago. The fault then goes on to the debugger, or ends the process, as before. The host does this in a vectored exception handler (`lib/core/retired_memory_windows.odin`).
- **No fill pattern:** the arena's `.Alloc` does not zero memory. It relies on the zeroing when the arena is freed. Retired memory filled with a pattern would reach callers that expect zeros, so the mode changes the pages' protection and writes nothing.
- **Cost:** three `VirtualProtect` calls a frame, and the retired frame arenas' committed pages. The Resource Monitor counts them with the frame arenas.
- **Not covered:** memory that is freed one block at a time, such as the heap and the GPU backend's allocator, and temporary memory and the fibers' scratch. A stale pointer into them does not fault.
