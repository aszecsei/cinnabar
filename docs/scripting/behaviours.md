# Behaviours

A behaviour is Unity's `MonoBehaviour`: a script class whose instances are attached to entities, receive events and own coroutines. This document covers the class, its lifecycle, enabled state, coroutines and events, and the script phase that runs them.

**In this document:** [Behaviours](#behaviours) · [Frame](#frame) · [Edit mode](#edit-mode)

## Behaviours

A behaviour is Unity's `MonoBehaviour`: a script class whose instances are attached to entities, receive events and own coroutines.

```luau
--!strict
local Door = Behaviour.define("Door", {
	open_angle = Field.number(90),
	speed = Field.number(2),
	open_effect = Field.asset("prefab"),
	trigger = Field.entity(),
})

function Door:start()
	self.closed_rotation = self.transform.rotation
end

function Door:on_trigger_enter(other: Entity)
	if other:has(Player) then
		self:start_coroutine(self.open)
	end
end

function Door:open()
	World.spawn(self.open_effect, self.transform.position)
	local target = self.closed_rotation * Quaternion.euler(vector.create(0, self.open_angle, 0))
	while not self.transform.rotation:approx(target) do
		self.transform.rotation = self.transform.rotation:rotate_towards(target, self.speed * Time.delta)
		wait_frames(1)
	end
end

return Door
```

- **A behaviour module returns its class.** `Behaviour.define` and `Field` are engine globals. `Behaviour.define` takes the class name and its fields. Fields are what Unity serializes: the editor shows them, scenes and prefabs store their values, and the instance gets them as plain table fields. Other table fields are runtime state.
- **Options:** `Behaviour.define` takes a table of options after the fields. `edit_mode = true` makes the class run in the editor's Edit mode too (see [Edit mode](#edit-mode)). `category` names the folder of the Add Component picker, such as `"Tools/Layout"`, as a native component's category does ([Editor](../editor/shell-and-panels.md#properties)), and `"-"` leaves the class out of it. An option that `Behaviour.define` does not know, or a value of the wrong type, raises an error, and the cooker reports it as a cook error.
- **Field kinds:** `Field.number(default?)`, `Field.boolean(default?)`, `Field.string(default?)`, `Field.vector(default?)`, `Field.entity()` and `Field.asset(kind?)`, an `Asset` reference, such as a prefab for `World.spawn`. The properties panel's picker offers assets of the kind, such as `"prefab"`, or any without one, and a scene writes the value as `$` and the GUID. `entity`, `transform` and `enabled` are reserved names. A `Field.entity()` can name an entity of another scene. It reads nil until that scene is loaded, and nil again when it unloads. `Scene.pending(self, "field")` returns that scene as an `Asset`, so `Scene.load` can load it, and returns nil when the field waits for no scene ([World: Scenes](../world/scenes.md#references-across-scenes)).
- **The cooker reads the fields.** For a script that calls `Behaviour.define`, it runs the top level in a sandboxed VM that has the Luau libraries and the prelude, but no engine, and stores the class name and the fields in the blob (see [Content pipeline](../content/kinds/scripts.md#scripts)). Such a top level must therefore only require modules and define classes. Reading an engine global, such as `World`, raises "World is not available when the cooker reads a behaviour's fields", and a top level that runs for more than 2 s is stopped. Both are cook errors. A script without `Behaviour.define`, such as a main script for `spawn_script`, is not run.
- **Attaching:** `entity:add(Door, values?)` from a script, a `behaviour` block in a scene, or `script.attach_script(r, entity, guid, fields)` from native code. The scene loader skips a field value that the class does not declare, or of the wrong kind, with a warning. `values` is a table of field values, and `enabled = false` starts the instance disabled. A value for a field that the class does not declare, or of the wrong kind, raises an error. `entity:get(Door)`, `entity:has(Door)` and `entity:remove(Door)` work as for components.
- **Storage:** an entity with behaviours has the native `Behaviours` component (ID 16, registered by `script.register_components`), which holds a `lua_ref` to the entity's record table. The record lists the instances in the order they were added, and maps each class to its instance. An entity has at most one instance of a class, so `entity:get(Door)` has one answer. The native side of each instance (its lifecycle flags) is a slot in the runtime, at most 4096.
- **Instance members:** `self.entity` (Unity's `gameObject`), `self.transform`, `self.enabled`, `self:start_coroutine(fn, ...)`, `self:stop_coroutine(co)` and `self:stop_all_coroutines()`.
- **Classes are metatables.** An instance is a table whose metatable is its class. The class's `__index` finds methods in the class first, so a method call never reaches the engine. `enabled` is never stored in the instance, so its reads and writes reach the engine through `__index` and `__newindex`. Luau's `class` syntax is experimental (behind `DebugLuauUserDefinedClasses`), so the engine does not use it, and the flag stays off in the cooker and in the VM.

### Lifecycle

| Callback | Unity | When |
|---|---|---|
| `awake()` | `Awake` | Once, the first time the entity is active after the instance is created. For a script spawn of an active entity, this is before `spawn` returns. For a native spawn or a scene load, it is in the next script phase. |
| `on_enable()` | `OnEnable` | Each time the instance becomes enabled and its entity becomes active in the hierarchy, starting just after `awake` |
| `start()` | `Start` | Once, at the start of the first script phase in which the instance is enabled and active, before its first `update` |
| `update(dt)` | `Update` | Every script phase while enabled and active, if the class defines it. Opt-in, see below. |
| `fixed_update(dt)` | `FixedUpdate` | Every fixed tick while enabled and active, after the `Fixed` systems, if the class defines it. Opt-in, as `update` is. See [Fixed step](#fixed-step). |
| `on_disable()` | `OnDisable` | Each time the instance stops being enabled or active, and before `on_destroy` if its last callback of the two was `on_enable` |
| `on_destroy()` | `OnDestroy` | In the script phase after the despawn is applied, if `awake` ran. The instance's table fields are intact, but the entity's components are gone. |
| `on_reload()` | none | After a script hot reload patched the class (see [Script hot reload](tooling-and-hot-reload.md#script-hot-reload)) |
| `on_<event>(...)` | `OnTriggerEnter` and similar | When the event is delivered (see [Events](#events)) |

- **`update` is opt-in.** The script phase calls `update` only on instances whose class defines it, in instance slot order. Calling into Luau for every entity every frame is expensive at scale. The profiler shows the cost of each class's `update`, and of its other callbacks and coroutines ([Profiling](../core/profiling.md#frames-and-costs)), and the API favors events and coroutines.
- **`fixed_update` is opt-in too,** and a frame can run up to four ticks, so the profiler shows its cost per class as `fixed_update`. Use it for what must happen once per tick: moving something that is interpolated, or a force that must not depend on the frame rate. Logic that is heavy and runs every tick is a native `Fixed` system.
- **Despawn notification:** the world logs each removed `Behaviours` component with its record reference (see `ecs.watch` and `ecs.take_log`), from `ecs.apply` and from the immediate `despawn`. The script phase drains the log at its start, and again after it applies its own commands, so `on_destroy` runs in the same frame as a script's `destroy`. A `destroy` outside a phase drains it at once (see [Outside a phase](#outside-a-phase)).
- **Callbacks** run on the main thread in a protected call, under the watchdog. An error logs the message with a traceback, and the other callbacks still run. A callback cannot wait: it is not a coroutine.

### Enabled state

Unity has two switches, and so does cinnabar:

| Switch | Unity | cinnabar | Scope |
|---|---|---|---|
| Behaviour | `behaviour.enabled` | `self.enabled` | One instance |
| Entity | `SetActive`, `activeSelf`, `activeInHierarchy` | `entity:set_active(b)`, `entity.active_self`, `entity.active_in_hierarchy` | The entity and its descendants |

- **`enabled`** is a serialized field of every behaviour, `true` by default. A disabled instance gets no `update` and no events. Its coroutines keep running, as in Unity.
- **Inactive entities still move with their parents.** Transform propagation includes them, as in Unity, so an entity is in the right place when it becomes active.
- **Entity activity is native.** `set_active(false)` adds the `Disabled` tag to the entity. The world gives the `Inactive` tag to every entity that has `Disabled` or an inactive ancestor, so `active_in_hierarchy` is `not entity:has(Inactive)`. See [World](../world/ecs.md#queries) for how native systems skip inactive entities.
- **Deactivating an entity** stops the coroutines of every behaviour on it and on its descendants, and calls `on_disable` on the enabled ones. `start_coroutine` on an inactive entity raises an error, as in Unity.
- `set_active` is a structural change. From a script it takes effect at once, and the callbacks run before `set_active` returns. Activity changes from native code take effect when their buffer is applied, and the callbacks run in the next script phase.
- Only one callback runs for each change of state. Setting `enabled` to its current value does nothing.
- **`on_enable` and `on_disable` always alternate.** Each instance records which of the two its script got last, and a callback runs only when the instance's state differs from that record.
- **Suspension.** A holder, such as a cutscene that possesses the entity, can suspend its behaviours with `ecs.suspend` ([Cinematics: Possession](../cinematics/possession.md#behaviours)). A suspended instance acts as one with `enabled = false`: it gets `on_disable`, no `start`, `update`, `fixed_update` or events, and `on_enable` when the last holder resumes it. Its coroutines keep running. `self.enabled` does not change. The change reaches the scripts through the world's log, so the callbacks run in the next script phase, as for a native activity change.
- **Across a quiet period**, as in the editor's Edit mode for a class without `edit_mode` and in its Paused mode ([Editor](../editor/document-and-scenes.md#modes)), neither callback runs, and the record keeps what the script last got. When quiet ends, `script.set_callbacks` sends each instance, in slot order, the callback that it missed: `on_disable` to one that stopped being enabled and active, and `on_enable` to an awake one that became enabled and active. An instance that changed and changed back gets neither. One that has not woken gets `awake` and `on_enable` in the next script phase, as after a native spawn.

Script actions are classes too, which `Action.define` makes, but they are not behaviours: agents' decisions start them by name, and an entity cannot add one ([AI: Agents: Script actions](../ai/agents.md#script-actions)).

### Coroutines

- `self:start_coroutine(fn, ...)` starts a Luau thread that the instance owns, as in Unity's `StartCoroutine`. It runs until its first wait before `start_coroutine` returns the thread, which `self:stop_coroutine(co)` stops. A destroyed or deactivated entity stops its coroutines. A coroutine that was stopped does not start again when the entity comes back, as in Unity.
- An input context that a behaviour pushes with `Input.push_context`, in a callback or a coroutine, is popped when the behaviour is destroyed (see [Input: Contexts](../core/input.md#contexts)).
- Inside a coroutine: `wait(seconds)` (world time), `wait_realtime(seconds)`, `wait_frames(n)`, `wait_until(predicate)` (called each frame), `wait_event(entity, name)`, which returns the event's arguments, `wait_cutscene(cutscene)`, which returns whether a skip ended the cutscene ([Cinematics: Scripts: Waiting](../cinematics/scripts.md#waiting)), and `wait_fixed()`, Unity's `WaitForFixedUpdate`, which resumes at the end of the next fixed tick ([Fixed step](#fixed-step)). A plain `coroutine.yield()` waits one frame. A wait outside of a coroutine that the engine runs raises an error.
- A script from `spawn_script` is a coroutine of the scheduler too, which the main script owns instead of a behaviour. `spawn_script` returns a `Main_Script`, which `script.stop` ends. The script also ends when its thread returns or fails, even on its first resume. `script.stop` on a script that ended does nothing, and `spawn_script` can start it again, with the same handle. The module names its thread by the scheduler's entry and that entry's start number, so a later coroutine that gets the same entry or the same `lua_ref` is never taken for it.
- The scheduler is native and lives in `Game_State`, at most 4096 threads. Each frame it resumes the threads that are due, ordered by wake time and then by start order, so resume order is deterministic. Each entry holds a `lua_ref` to its thread.
- Each entry has one status: `Free`, `Waiting`, `Running` while its thread or its `wait_until` predicate runs, or `Stopping` when it was stopped while it ran. A stop frees a waiting entry at once. A running one is freed when its code returns, so a predicate that stops its own coroutine and starts another does not give the new one its entry: the new coroutine is not resumed for the predicate's answer, and a predicate that then fails ends only the coroutine that waited. Its wait is one value, a union of the seven waits with what each needs.
- **A wait on a light userdata.** `Wait_Light` is the wait of `wait_cutscene`, through `script.wait_light(L, value)`. It holds only the `Light_Value`. Each frame, the poll that the type's package registered with `script.light_poll` says whether the wait is over, and pushes the values that the coroutine resumes with. A code reload clears the polls with the bindings, and the register procedure adds them again. Until then, the wait goes on.
- An event resumes the coroutines that waited for it before it came. A coroutine that the event's handler or a resumed coroutine starts, waiting for the same event, waits for the next one. In the same way, a coroutine that a `wait_until` predicate starts is first looked at in the next frame, whichever entry it takes.
- An error in a coroutine logs the message with a traceback and stops only that coroutine.

### Events

- Native code queues an event with `script.send(r, entity, name, args...)`, whose arguments are numbers, booleans, strings, vectors, entities, world positions or asset GUIDs, which arrive as assets. Call it from the frame code: the queue is not safe for jobs. Physics contacts arrive this way as `on_collision_enter`, `on_trigger_enter` and the rest, sent by `physics.send_events` in each tick ([Physics: Events](../physics/design.md#events)). An animation graph's events arrive as `on_animation_event(name, ...)`, sent by `anim.send_events` in each tick ([Animation: Events in the world](../animation/design.md#events-in-the-world)). What an agent perceives arrives as `on_perceive(entity, sense)` and `on_forget(entity)`, sent by `ai.send_events` in each tick ([AI: Perception: Memory](../ai/perception.md#memory)). A cutscene's event track sends its keys to a binding's behaviours as `on_<name>`, and its ranges as `on_<name>_begin` and `on_<name>_end` ([Cinematics: Tracks: Event tracks](../cinematics/tracks.md#event-tracks)). A cutscene's player sends `on_cutscene_started`, `on_cutscene_finished` and `on_cutscene_failed` to its bindings' and its caller's behaviours, after its tracks' events ([Cinematics: Scripts: Events](../cinematics/scripts.md#events)).
- Native code queues an event for every behaviour with `script.broadcast(r, name, args...)`. The script phase calls `on_<name>` on every enabled instance whose class defines it, on any active entity, in slot order. No coroutine's `wait_event` waits for it. The game's sublevel events arrive this way as `on_sublevel_loading(name)` and the rest, sent by `game_update` before the script phase ([World: Sublevels: Scripts](../world/sublevels.md#scripts)). So do the events of a cutscene's event track without a binding ([Cinematics: Tracks: Event tracks](../cinematics/tracks.md#event-tracks)).
- `entity:send(name, ...)` queues a script event, like Unity's `SendMessage`. It is delivered in the same script phase: events are delivered before `update` and again after the coroutines. Events that handlers send are delivered in the next round, for up to 16 rounds.
- The script phase calls `on_<name>` on every enabled instance on the entity that defines it, in the order that the instances were added. An inactive entity gets no events.
- An error in a handler logs the message with a traceback. The other handlers still run.
- The cooker records each behaviour class's handlers, the `on_<name>` methods of the local that `Behaviour.define` returns, with their lines and their parameters' annotated kinds. The cutscene editor lists them as the names of event keys and opens them with Jump to Handler ([Editor: Cutscene editor: Events](../editor/cutscene-editor.md#events)).

## Frame

The game runs the script phase with one call, `script.run_phase(r, dt, platform.input())`, between the `Update` and `Late` stages. It covers phases 5 and 6 of [Frame](../overview/architecture.md#frame), in Unity's order:

1. Set `Time` and `Input`.
2. Drain the world's log: `on_disable` and `on_destroy` for despawned behaviours, and `awake`, `on_enable` or `on_disable` for activity changes from native code. While the runtime is quiet, as in the editor's edit mode, `script.settle` drains it instead, with none of these callbacks (see [Editor](../editor/document-and-scenes.md#modes)).
3. `awake` and `on_enable` for instances that native code attached.
4. `start` for instances that are enabled and active and have not started.
5. Deliver the events that the fixed ticks and the `Update` systems queued.
6. `update` for the classes that define it.
7. Resume the coroutines that are due.
8. Deliver the events that `update` and the coroutines sent.
9. Apply the scripts' structural changes, such as `destroy`, drain the log again, and run the collector's step.

`begin_phase` and `end_phase` run steps 1 and 9 alone, for tests and tools.

### Fixed step

Scripts also run in each fixed tick, in two calls that the game's frame code makes in its tick loop (see [Physics: Scripts in fixed ticks](../physics/design.md#scripts-in-fixed-ticks)):

```odin
ticks := ecs.begin_ticks(&s.world, dt)
for ecs.next_tick(&ticks) {
	ecs.run_tick_systems(&ticks, s)
	script.fixed_update(&s.scripts, &ticks, input)
	ecs.update_transforms(&s.world)
	anim.tick_ragdolls(&s.animation, &s.world)
	physics.tick(&s.physics, &s.world)
	physics.send_events(&s.physics, &s.world, &s.scripts)
	script.fixed_events(&s.scripts)
	ecs.update_transforms(&s.world)
}
```

`script.fixed_update`, after the tick's `Fixed` systems:

1. Set `Time` for the tick: `delta` is the tick's duration, `time` the world time at its end, and `in_fixed` is true.
2. Set `Input` for the tick. The first tick of a frame gets the frame's edges and typed text, with those of earlier frames that ran no tick; the others get none, so `Input.was_pressed`, `Input.gamepad_was_pressed`, `Input.action_pressed`, `Input.any_pressed` and `Input.text` in `fixed_update` see each press and each character exactly once ([Time](../world/time.md#fixed-and-variable-rate)).
3. Drain the world's log, then `awake`, `on_enable` and `start` as in the script phase, so an instance's `start` comes before its first `fixed_update`.
4. `fixed_update` for the classes that define it, in instance slot order.
5. The fixed hook, which `lib/engine/ai` sets: the script actions start, tick and stop ([AI: Agents: Script actions](../ai/agents.md#script-actions)).
6. Deliver the events that it sent, and apply its structural changes.

`script.fixed_events`, at the end of the tick: deliver the tick's events, resume the coroutines that wait in `wait_fixed`, in the order they started, deliver what they sent, and apply their structural changes. The tick's physics contacts are delivered here, after `physics.send_events` queues them ([Physics: Events](../physics/design.md#events)).

What stays per frame: `update`, the other waits, events that `Update` systems queue, and the collector's step. The editor's edit mode runs no ticks, so no `fixed_update`, not even for a class with `edit_mode`, and a paused step runs one.

### Outside a phase

The runtime records which step runs: none, the script phase (`begin_phase` to `end_phase`), a fixed step (`fixed_update` or `fixed_events`), or the edit phase (`run_edit_phase`). A step begins only when no other step runs, and its command buffer is empty when it begins. The step ends when it applies its structural changes, before the callbacks for them run.

Script code also runs outside these steps:

- A main script's top level, when `script.spawn_script` runs it at init.
- `on_reload`, and a main script that restarts, in `script.reload_changed` at the end of the frame.
- A module's top level that `attach_script` runs, as when the editor attaches a script.
- The `on_disable` and `on_destroy` callbacks that the end of a step runs for the changes that it applied.
- The `on_enable` and `on_disable` callbacks that `script.set_callbacks` runs when quiet ends (see [Enabled state](#enabled-state)).

There, `entity:destroy()` despawns the entity and its descendants at once, and their `on_disable` and `on_destroy` run before `destroy` returns, as the callbacks of `entity:set_active` do. While the runtime is quiet, none of them run. The entity is not alive after the call: `is_alive` is false, and its components are gone.

## Edit mode

A class with `edit_mode = true` runs in the editor's Edit mode too, as Unity's `ExecuteInEditMode` does, so a tool such as a procedural placer works while the scene is edited. Every other class stays silent in Edit, as before.

```luau
local Ring = Behaviour.define("Ring", {
	radius = Field.number(2),
}, {
	edit_mode = true,
	category = "Tools/Layout",
})
```

- **Which behaviours run:** `script.set_callbacks` sets one level, `Callbacks`: `.All`, as in Play and without an editor; `.Edit_Mode`, as in Edit, where only the instances of classes with `edit_mode` get callbacks; or `.None`, as while the editor pauses. A silent instance gets no callbacks, as across a quiet period (see [Enabled state](#enabled-state)). When the level changes, each instance that was silent and no longer is gets the `on_enable` or `on_disable` that it missed.
- **The edit phase:** in Edit, the game calls `script.run_edit_phase(r, dt)` each frame in place of the script phase. It runs the steps of the script phase (see [Frame](#frame)) for the classes with `edit_mode`: the world's log, `awake`, `on_enable` and `start`, events, `update`, their coroutines, and their structural changes. It sets `Time` with the frame's `delta`, and an empty `Input`: the game's input is not the editor's. It runs no fixed step, no main script and no script action.
- **Coroutines:** only the coroutines of the instances that get callbacks resume, in the edit phase and for events. The world's clock stands still in Edit, so `wait(seconds)` does not end there; `wait_frames`, `wait_realtime`, `wait_until` and `wait_event` do.
- **`World.editing()`** is true while the level is `.Edit_Mode`, so a script can tell Edit from Play.
- **Hot reload:** `patch_module` reads `edit_mode` again from the new class. An instance whose class gains it runs from the next edit phase, with `on_reload` at once, and one whose class loses it goes silent.
- **Play:** an instance that woke in Edit keeps running in Play, and does not wake again. Stop replaces the world with the editor's scene, so its instances start again.
- **When it runs:** only once the editor's scene is the world, and not while the editor has not answered the last edits, so `update` runs once for each answer while a behaviour writes. A behaviour must settle: one that writes after every frame or every undo fills the undo history (see [Editor: Behaviours' edits](../editor/document-and-scenes.md#behaviours-edits)).
- **The sample:** `samples/mygame/content/scripts/ring.luau` lays out its entity's children on a circle of its `radius`, in the Add Component picker's Tools/Layout folder.

### Writes in Edit mode

In Edit, the editor owns the scene: the world is a copy of its document ([Editor](../editor/document-and-scenes.md#document-model)). A write to the world would be lost at the next scene load, so an edit-mode behaviour's writes to the document's entities do not change the world. The runtime records them, and the game sends them to the editor, which applies them to its document as edits and sends them back, as it does a game command's operations ([Editor: Behaviours' edits](../editor/document-and-scenes.md#behaviours-edits)).

- **What is recorded:** a write while an edit-mode behaviour's code runs in Edit, in a callback or in one of its coroutines, to an entity with a scene ID, the component that `scene.register_scripts` names with `script.set_document_component`. The runtime keeps the edits in frame memory (`script.take_edits`), and the game takes them in the frame that made them.
- **Fields:** the first write to a component makes a copy of it, and the writes and the reads of that behaviour, and of every other, go to the copy until the game takes the edits. So a script reads back what it wrote, and `entity:move` twice moves twice. A write that leaves the component as it was is no edit. A child's pose is its `Local_Transform`, as the editor edits it.
- **Structure:** `entity:add(Component, values)` records the whole component, which reads as added until the edits are taken. `entity:remove`, `entity:destroy`, `entity:set_parent` (which keeps the pose in the world) and `entity:set_active` record what they would do, and the world shows it when the editor's edit comes back. `entity:set_name` records a rename, which `entity.name` reads back at once. `entity:add(Class, values)` records the class's script and the values, and returns nil: the behaviour starts when the edit comes back. A class that no script returns cannot be added.
- **New entities:** `World.spawn(position, rotation)` makes a draft: an entity in the world that the behaviour builds with ordinary writes, which apply to it at once. The game reads the draft's components, its name (from `set_name`), parent and active state when it takes the edits, then despawns it, so the handle is dead after that. A behaviour that the script adds to a draft is not part of the new entity, and a field that names a draft spawned after it does not resolve. `World.spawn(prefab, position, rotation)` makes a stand-in that carries the pose, the parent and the active state of an instance of the prefab; `add`, `remove` and `set_name` on it raise an error.
- **What stays raw:** a write to an entity without a scene ID, such as a draft or one that the game spawned, and a write from a main script, as in Play. The bindings of other packages, such as `Physics.set_velocity`, write the world directly. A behaviour's own fields, such as `self.count = 5`, are instance state, not the document's.
- **Leaving Edit** drops the edits that the game has not taken.

