# ECS

Entities, the component registry, archetype storage, queries, systems and their stages, and the command buffers that defer structural changes. The script view at the end is how [Scripting](../scripting/README.md) sees the same world.

**In this document:** [ECS](#ecs) · [The script view](#the-script-view)

## ECS

- **Entities** are generational handles: a 32-bit index and a 32-bit generation. A handle to a destroyed entity is detected; it is never reused silently. A slot whose generation would wrap is retired.
- **Component types have stable IDs.** The ID is a hash of the type's name, or an explicit value. It is never a `typeid` (see [Hot reload](../overview/hot-reload.md#rules), rule 3). Cooked scenes, the editor link and scripts all identify component types by this ID.
- **Native systems** run as jobs on the job system. Engine systems (transforms, render extraction) and performance-critical game logic are native.
- **Structural changes are deferred.** Spawning, destroying, and adding or removing components go into command buffers. The buffers are applied at fixed points in the frame. Scripts are the exception: the script phase is serial, so they change the structure at once, except for despawns (see [Scripting](../scripting/api.md#structural-changes)).
- **Resources are not entities.** World-wide state, such as the active camera or the physics settings, is a plain field in `Game_State`.

### Component registry

- `on_reload` rebuilds the registry, like every other registration. An entry holds the stable ID, the size, the alignment, the `typeid`, the name, the layout hash and the category of the type. The `typeid`, the name and the category point into the DLL image, so they are valid only in this table. Persistent world data refers to a component type only by its ID.
- The default ID is the hash of `package.Type`. Renaming a type or its package changes the ID, so give an explicit ID to a type that cooked content already uses.
- **Category:** `register_component` takes a `category`, the folder in which the editor's Add Component picker offers the type, with `/` between folders, such as `"Physics/Joints"` (see [Editor: Properties](../editor/shell-and-panels.md#properties)). Without one, the category is the name of the type's package, so a game's own types have a folder of their own. `NO_CATEGORY` (`"-"`) is for a type that the engine adds and removes itself, such as a backend's handle, and the picker leaves it out. The category is for people. It is not in the layout hash, so a change of it changes no scene.
- **Field kinds:** `Field_Kind` (`fields.odin`) is the kind of a component field that scenes, cutscenes, scripts and the editor read and write. `field_kind_of` gives a type's kind from its type info, and each package keeps its own rule for which fields it shows: the `editor` tag for scenes and the editor (`scene.component_fields`), the `script` tag for scripts. `Text` is a `Short_Text`, a name of at most 64 bytes that the component holds zero-padded, and a scene writes it as a string. `FIELD_TRAITS`, a constant table indexed by the kind, gives each kind's size and alignment and whether it is an integer, signed or continuous, in place of a switch in each package. `read_integer` and `write_integer` take an `Overflow`, so each caller states what a value outside the kind's range does. A scene refuses it, and keeps a `u64`'s bits in an `i64` so that a loaded value writes back the same bytes. A cutscene's property track clamps it, since a blend can step past either end. The editor link's `link.Field_Kind` is a mirror, with asserts in `editor/types.odin`.
- Component storage is untyped bytes, so the `Game_State` layout hash does not see component layouts. The game's `layout_hash` therefore mixes in `registry_layout_hash`. A changed component causes a soft restart (see [Hot reload](../overview/hot-reload.md#reload-sequence)). `layout_hash` has no state, so the game registers its components in one procedure. It calls this procedure on the world's registry in `init` and `on_reload`, and on a `Registry` on the stack in `layout_hash`.
- **Engine IDs** are small explicit numbers, registered by `register_engine_components` and the packages' own `register_components`: the transforms and activity tags, `Loading` (10, which marks the entities of a scene that is still loading), `Suspended` (11, the holders that suspend systems on an entity, see [Cinematics: Possession](../cinematics/possession.md#suspension)), `Behaviours` (16), `Camera` (32), `Mesh_Renderer` (33), the lights (34 to 36, 39 to 41), `View_Model` (37), `Fog` (38), `Volume` (42), the renderer's settings (43 to 50), `Reflection_Probe` (54), `Sprite_Renderer` (56), `Tint` (57), `Decal` (61), `Decal_Receiver` (62), physics's (64 to 79) animation's (80 to 95, of which `Animator` is 80, `Root_Motion` 81, `Ik_Targets` 82, `Ragdoll` 83 and `Joint_Attach` 84, see [Animation: The ECS](../animation/design.md#the-ecs)) audio's (96 to 111, of which `Audio_Source` is 96 and `Audio_Listener` 97, see [Audio: Design](../audio/design.md#sources-and-the-listener)) the UI's (112 to 127, of which `Ui_Document` is 112, see [UI: Design](../ui/design.md#documents)) and the AI's (128 to 143, of which `Nav_Mesh_Volume` is 128, see [Content: Navmeshes](../content/kinds/nav-meshes.md#the-volume), `Nav_Path` 129, see [AI: Navigation](../ai/navigation.md#path-requests), `Agent` 130 and `Agent_State` 131, see [AI: Agents](../ai/agents.md#agents), `Perceiver` 132 and `Perceivable` 133, see [AI: Perception](../ai/perception.md#components), and `Nav_Agent` 134 and `Nav_Agent_State` 135, see [AI: Navigation](../ai/navigation.md#crowds)), the streaming's (144 to 159: `World_Streamer` 144 and `Stream_Source` 145, see [World streaming](streaming.md#world-streamer)), the cinematics' (160 to 175, of which `Cinematic_Camera` is 160, see [Cinematics: Camera cut tracks](../cinematics/tracks.md#camera-cut-tracks)) and level design's (176 to 191: `Mesh_Cutter` 176 and `Cut_Target` 177, see [Editor: Cutters and cut targets](../editor/mesh-editing.md#cutters-and-cut-targets)). The cooker reads a few of them from a scene's text, by these IDs and their fields' names, so their structs and defaults are in `lib/engine/asset/format/components.odin`: `Transform`'s and `Local_Transform`'s rotation and scale, which a scene that leaves them out gets as the identity, `Volume`, `Rigid_Body`, `Collider`, `Nav_Mesh_Volume`, `Mesh_Cutter` and `Cut_Target`. The sample's components start at 1001. Pick explicit IDs for a game from a range of its own.

### Storage

- Entities with the same set of component types share an **archetype**. An archetype stores its entities in **chunks** of 16 KiB. A chunk is struct-of-arrays: one column per component type.
- All world storage is in virtual memory that the game reserves through `Platform_API` (see [Core](../core/jobs-and-memory.md#memory)). The reservations never move, so world data holds no allocators and no pointers. Chunks come from a pool in one reservation, and a freed chunk goes back to the pool.
- Removing an entity moves the last row of its archetype into its place.
- Tags (zero-size components) select the archetype but take no column space.
- A chunk is the unit of work for a job.
- Each chunk has a [change version](#change-versions) for each column and for its entity handles. They are in a table beside the chunks, so a test of them does not touch the chunk's data.

### Queries

- A query is a set of terms. Each term names a component ID and an access: read, write, optional or excluded.
- A query caches the archetypes that match it, and the column of each term in each archetype. Archetypes are created only when command buffers are applied, so the cache is updated only then. Iteration writes only the change versions of the columns that have write access, so jobs can iterate at the same time.
- Iteration gives chunks. A system gets a typed slice of each column from the chunk. In debug builds, the column type is checked against the term.
- Iteration can start at a chunk index and stop after a number of chunks. This is how a system divides its work into jobs.
- Queries are registrations. `reload` clears them, and the game creates them again in `on_reload`.
- **Inactive entities:** a query excludes the `Inactive` tag unless it names `Inactive` in a term. Render extraction, physics and game systems therefore skip inactive entities without extra terms. `ecs.collect` skips them the same way. `Disabled` marks an entity that was deactivated itself. `Loading` marks an entity of a scene that is still loading, and hides it the same way; the loader removes it when the scene is ready ([World streaming](streaming.md#loading-in-stages)). The world adds `Inactive` to an entity with either, and to its descendants. `ecs.set_active` updates them at once, and `apply` updates them for the changes in its buffers. Native code that adds or removes `Parent`, `Disabled` or `Loading` directly calls `update_activity` before the next query. Activity is the scripts' `set_active` (see [Scripting](../scripting/behaviours.md#enabled-state)).
- **Suspended entities** stay active, and queries find them. `Suspended` counts the holders, such as cutscenes, that suspend each of a few systems on the entity: behaviours, AI, navigation, physics and UI. Each of those systems skips or changes a suspended entity itself, with `ecs.suspended`. `ecs.suspend` and `ecs.resume` are its only writers ([Cinematics: Possession](../cinematics/possession.md#suspension)).
- **The log:** `ecs.watch` makes the world log the removal of chosen components, with their first 8 bytes, every change of `Inactive`, and each time that the behaviours of an entity are suspended or resumed. The script runtime watches `Behaviours`, and drains the log with `take_log` each script phase. A world that nothing watches logs nothing.

### Change versions

Consumers that look at the whole world can ask for only the chunks that changed, as in Unity's DOTS. The editor's deltas and the GPU scene's upload do this.

- **The version.** `ecs.take_version` gives a version, and every later write is newer than it. Call it while no job runs. Each consumer keeps the version that it last took. The version 0 is older than every chunk, so it means everything.
- **What marks a column.** A query iteration marks the columns of its `write` terms in each chunk that it gives, so a system marks what it runs over. A row that is added, or that moves into a chunk, marks all the chunk's columns and its entity handles. `ecs.add` on a component that the entity has marks its column.
- **Pointers.** `ecs.get` returns a pointer to read. A write through it, or through a `read` term's column, is not seen. To write through a pointer, use `ecs.get_write`, or call `ecs.mark_changed` after the write. Odin cannot enforce this, so a consumer depends on every writer of its columns doing it.
- **A chunk, not an entity.** A consumer gets a whole chunk, so it can see entities that did not change. A mark says that a writer had access, not that a value changed: a system with a `write` term marks every chunk that it runs over.
- **Removal.** A row that leaves marks nothing unless the last row moves into its place. A consumer that needs to know of deaths uses something else: `World.despawned` counts every despawn.
- **What does not mark.** `propagate` and the copy to `Previous_Transform` run every tick, and they mark a column only when the value changed, so a world that does not move does not look changed. `World.snapshot_version` is the version at the last copy. A `Transform` that is newer can differ from its `Previous_Transform`, so the pose between them moves with the clock's `alpha`.
- **Simulation state does not depend on versions.** Only derived work is skipped, so a missed mark gives a consumer a stale view, and not a wrong simulation. Physics compares values and does not use versions.

To ask for chunks:

- `ecs.changed(term)` makes a term filter a query. `ecs.query_iter(w, q, since = version)` leaves out each chunk where no `changed` term's column is newer than the version. The chunks that it leaves out still count in `first` and `count`, so jobs split the same chunks. A term that is both `changed` and `write` marks its own column, so every chunk that it gives passes the next time too.
- `ecs.changed_since(view, term, version)` tests one term of a chunk, for code that visits every chunk but can skip part of its work.
- `ecs.world_iter_changed(w, version, ids)` walks the entities of the chunks where a row arrived or a column in `ids` was written, inactive ones too.
- `ecs.collect(w, ids, &out, version)` collects the entities of the chunks where a column in `ids` was written.

### Systems

- A system is a procedure and its declared access: the components and resources that it reads and writes. `on_reload` registers systems.
- Each system has a **stage**:

  | Stage | Runs | Use for |
  |---|---|---|
  | `Fixed` | Once per fixed tick, zero or more times per frame | Movement and gameplay that must be deterministic; physics steps after them ([Physics](../physics/design.md#scripts-in-fixed-ticks)) |
  | `Update` | Once per frame, before the script phase | Input response, UI, camera, effects |
  | `Late` | Once per frame, after the script phase | Work that must see the results of scripts |

- A system runs after the systems that it names in `after`. Otherwise registration order is kept. A system waits for every earlier system in its stage whose access conflicts with its own. Other systems run at the same time. A cycle of `after` names is an error, and the schedule then does not run.
- Access is the read and write terms of the system's query, and the extra `reads` and `writes` that it declares. A resource in `Game_State` is named with `component_id`, like a component.
- An **exclusive** system (`System_Desc.exclusive`) runs alone in its stage. It waits for every system before it, and every system after it waits for it, whatever their access. Use it for a system that writes components that it cannot name before it runs, such as the cutscenes' tracks ([Cinematics: Evaluation](../cinematics/evaluation.md#the-order-in-the-frame)).
- A system's jobs get the `Game_State` as `ctx.user` and the system's `data` as `ctx.data`. An engine package's system finds the package's state in `Game_State` by `data`, as `anim`'s `animate` does.
- A system divides its chunks into batches (4 chunks by default) and starts one job per batch. A system without terms runs as one job.
- Each system gets a driver job. The driver waits for the systems before it, then starts the batches. All drivers start in run order, so a driver can wait for the counter of an earlier driver at once.
- Systems are registrations, like queries. Their procedures and names point into the DLL image, so `reload` clears them.
- Each batch is a profiler zone named after its system, so the editor's profiler shows each system's time ([Profiling](../core/profiling.md#zones)). `register_system` interns the name.
- The game drives the stages from its frame code:

  ```odin
  ticks := ecs.begin_ticks(&s.world, dt)  // phase 2: the ticks that are due
  for ecs.next_tick(&ticks) {
      ecs.run_tick_systems(&ticks, s)     // Previous_Transform, the Fixed systems, apply
      // the scripts' fixed step (see docs/scripting/behaviours.md#fixed-step)
      ecs.update_transforms(&s.world)
  }
  ecs.run_stage(&s.world, .Update, dt, s) // phases 3 and 4
  // phase 5: scripts, then ecs.apply with their buffers (phase 6)
  ecs.run_stage(&s.world, .Late, dt, s)   // phase 7, then transform propagation
  ```

  A game whose ticks run only the `Fixed` systems calls `ecs.run_fixed(&s.world, dt, s)` in place of the loop. While a tick runs, the clock's `tick` is its number, `ecs.tick_time` the world time at its end, and `ecs.first_tick` says whether it is the first of the frame.

### Command buffers

- Each job records into its own command buffer, in frame memory. The job gets the buffer through its data pointer, never through thread-local state (see [Core](../core/jobs-and-memory.md#job-system)).
- To spawn, a job calls `reserve`, which takes an entity index with one atomic. Later commands in the same buffer can use the new handle. `apply` creates every reserved entity first.
- A command for an entity that is no longer alive does nothing.
- The buffers are applied in system order and then job order, not in the order that jobs finish. This keeps the world deterministic.
- **Job buffers** give other packages the same rule. A package registers a kind with `register_job_buffer`: a `make` that makes a buffer in frame memory, and a `flush` that takes a stage's buffers. A job gets its own with `job_buffer(ctx, kind)`, made the first time it asks, and after the stage, or after a tick's `Fixed` systems, the world hands the kind's `flush` the buffers of the jobs that asked, in system order and then job order. Kinds are registrations, like systems. Physics records the effects that systems have on bodies this way ([Physics: Scripts](../physics/design.md#scripts)).
- The slot index that a reservation gets depends on timing. Do not order or hash anything by entity handle value.

### Names

- **`Name`** is an entity's name, for people and for lookups: the outliner, logs, the editor in Play mode and scripts. It is 8 bytes and holds no pointer. As Unreal's `FName` does, it holds `id`, an index into the world's table of interned text, and `number`, a suffix plus one. `0` means no suffix.
- **Suffix:** `ecs.intern(w, text)` splits a final `_N` off the text when `N` is digits with no leading zero and the base is not empty. `"StaticMesh_212"` is `{id("StaticMesh"), 213}`, so every `StaticMesh_N` shares one entry of the table. `"Door_01"`, `"Door_"` and `"_7"` stay whole. `ecs.name_text` gives the text back exactly. A text longer than `MAX_NAME_LENGTH` (255 bytes) is cut at a character boundary first. Two names are equal when their two integers are equal.
- **Default names** have fixed ids, as Unreal's `EName` gives them. `Default_Name` lists them, and `init` interns them first, in order. `None` is id 0, so `NAME_NONE` is the zero `Name`. `intern("")` and `intern("None")` both give it, and an entity with `NAME_NONE` counts as unnamed. Add a default name only at the end of the list. A code reload checks the list and interns a new name at the end only if the world has no other name after the old list. Otherwise the new name waits for a restart.
- **The table** is in the world's virtual memory regions. It keeps its ids across a code reload, and its text is valid until `destroy`. Interned text is never freed. The world holds at most `MAX_NAMES` (65,536) base texts in `MAX_NAME_TEXT` (16 MB). Past that, `intern` logs an error once and gives `NAME_NONE`. A script that makes a new base name each frame fills the table. A new number on a known base, such as `Bullet_1234`, costs nothing.
- **The index** maps a `Name` to the entities that have it. `add_raw`, `remove_raw` and despawn keep it up to date, so `apply` keeps it up to date too, and a lookup never scans. The index has 131,072 buckets, and each bucket lists its entities in the order that they were named. `ecs.find(w, text)` returns the active entity that was named first, or nil. `ecs.find_all(w, text, &out)` returns all of them. Both skip `Inactive` entities, as queries do, and neither interns. `ecs.lookup` interns nothing and gives false for a text that no name has.
- **Change a `Name` only with `add` or `remove`.** A write through `get` or `get_write` does not reach the index. `find` checks each entity's name, so such a write cannot give a wrong entity. The index still does not know the new name.
- `ecs.name_of(w, e, allocator)` gives an entity's name, or `""`. A name with a number is formatted into the allocator. A name without a number points into the table.

## The script view

Details: [Scripting](../scripting/api.md#the-entity-and-component-view).

- Scripts hold entity handles and access components through them, for example `entity:get(Health)`. An entity is a light userdata whose payload is the handle, so it does not allocate and works as a table key. Scripts never hold pointers into component storage, because storage can move when components are added or removed.
- A behaviour is a script class, like Unity's `MonoBehaviour`. The native `Behaviours` component holds a reference to the entity's record of behaviour instances. Behaviours receive events (`on_trigger_enter`), own coroutines and hold the script-side state of the entity. Native systems cannot query that state efficiently, so state that needs performance is a native component.
- Per-entity `update` is opt-in for each class. Calling into Luau for every entity every frame is too expensive at scale. The API favors events, coroutines and batch operations.
- Scripts run once per frame, between the `Update` and `Late` stages. A script that affects the simulation (for example, a force) writes a component, and the next tick uses it.
