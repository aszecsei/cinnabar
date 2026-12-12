# Animation design

The animation graph poses a skeleton from clips. It takes at most one transition between states each tick, fades between them, and blends clips by a parameter. Layers over its base play state machines of their own on part of the skeleton, or add their motion to it. It also raises events at clips' times and as states change, and reports the root joint's motion. When a frame is presented, inverse kinematics turns the pose's legs and head toward targets that gameplay gives. This document covers:
- what the graph does and does not do;
- the instance that it keeps for each entity;
- how it ticks and how a pose is presented between ticks;
- transitions and fades, blends, layers, events and root motion;
- inverse kinematics, and where its targets come from;
- the components and systems that run graphs on entities;
- pose queries for gameplay, and entities that hang on joints.

Read [World: Time](../world/time.md#fixed-and-variable-rate) and [Content: Animation graphs](../content/kinds/animation-graphs.md#animation-graphs) first.

**In this document:** [Design](#design) · [The instance](#the-instance) · [Ticks and presentation](#ticks-and-presentation) · [Transitions and fades](#transitions-and-fades) · [Blends](#blends) · [Layers](#layers) · [Events](#events) · [Root motion](#root-motion) · [Inverse kinematics](#inverse-kinematics) · [The ECS](#the-ecs) · [Driving an Animator](#driving-an-animator) · [Attach points and pose queries](#attach-points-and-pose-queries) · [Events in the world](#events-in-the-world) · [Scripts](#scripts) · [The sample](#the-sample)

## Design

1. **The graph reads only what it is given.** `lib/engine/anim/graph` imports `core:math`, `core:math/linalg` and `asset/format`, and nothing from the world, scripts or the renderer. Its inputs are:
   - the graph blob and its clips' blobs;
   - an instance;
   - a tick's seconds;
   - when a pose is presented, the inverse kinematics targets, in the model's space.

   Its outputs are the instance's next state, a `Tick_Output` with the tick's events and root motion, and the pose that `present` writes. It does not read gameplay state, and it does not move an entity. Gameplay sets parameters, reads the outputs, and acts on them. The package cannot name `ecs.World` or `Transform`, so the compiler keeps this rule.
2. **A tick makes samples, and presentation poses them.** A tick does not pose the skeleton. It keeps up to `MAX_SAMPLES` (16) samples among its layers: each is a clip, its time, the last tick's step, and its weight after the tick and before it. `present` samples each clip between the last two ticks and blends them, so a pose is posed once a presented frame, not once a tick, and only for what is drawn. A fixed tick's pose would not fit in a component: a skeleton of 24 joints is about 1 KiB a pose, and interpolating needs two. A ragdoll is an exception: `tick_ragdolls` poses its Animator once a tick, at the tick, for where its parts go, with a table of graphs of its own in frame memory. So is an Animator that has an entity attached to one of its joints, and a query for a joint's place: each poses the Animator when it is asked, and keeps nothing ([Attach points and pose queries](#attach-points-and-pose-queries)). The pose is not kept, and an Animator that none of these asks about is never posed in a tick ([Physics: Ragdolls](../physics/design.md#ragdolls)).
3. **The instance is plain data of a fixed size.** `Instance` (768 bytes) has the parameters, each layer's state, fade and weight, and the samples. It holds no pointer and no allocation, so it can live in a component, survive a code reload, and be copied.
4. **A trigger is seen by one tick.** A tick tests its transitions with the triggers that are set and then clears them all, whether a transition took them or not. A trigger does not wait in a state where nothing takes it.
5. **Root motion is reported, never applied.** A tick gives the root's move and turn. `remove_root_motion` takes them out of a pose. What moves the entity is gameplay's.

## The instance

| Field | What it holds |
|---|---|
| `key` | The graph blob's key that the instance was made for. A new blob makes the instance again. |
| `parameters`, `triggers` | Each parameter's value: a float, or 1 and 0 for a bool. Each trigger is a bit. |
| `layers` | A `Layer` for each of the graph's layers, the base first, up to `MAX_LAYERS` (4). Its fields are in the rows below. |
| `state`, `progress` | The layer's current state, and its plays from its entry: 2.5 is halfway through the third. |
| `source`, `source_progress` | The state that the current one fades from, or `NONE`. |
| `fade`, `fade_duration` | Seconds into the fade, and its length. |
| `transition` | The node ID of the last transition that it took, or 0, which an [editor](../editor/animation-graph-editor.md#animation-graph-editor) shows it by. The blob's order is not the text's, so an index would not name it. |
| `weight`, `ticked_weight`, `previous_weight` | The weight that gameplay set, which the next tick takes, and the weights after the last tick and the one before it, which presentation interpolates. The base's are always 1. |
| `hash` | The layer's name's hash, so a new graph finds the weights of the layers that it still has. |
| `first_sample`, `sample_count` | The layer's run of `samples`. |
| `samples` | Up to `MAX_SAMPLES` (16) samples, in a run for each layer. |

`init` starts each layer in its entry state, at its default weight, with the parameters at their defaults, and makes its samples, so it presents before its first tick. `keep_parameters` keeps the values of the parameters, and the weights of the layers, whose names the new graph still has. A graph without a blob plays one clip, looping or held: an `Animator`'s clip without a graph.

## Ticks and presentation

`advance(g, inst, dt, out)` moves an instance by a tick of `dt` seconds, which the caller has scaled by its speed. It takes the layers in order, the base first, and in each:

1. **The first tick** raises the entry state's enter event.
2. **Transitions:** it takes at most one, from the parameters, the triggers, and the progress after the last tick (see [Transitions and fades](#transitions-and-fades)).
3. **Progress:** the current state, and the source if there is one, move by `dt` times the state's speed, over the duration of one play. A motion without a duration counts its plays in seconds.
4. **The fade** moves by `dt`. When it reaches its length, the source stops.
5. **The weight:** a layer over the base takes the weight that gameplay last set.
6. **Samples:** it makes them (below).
7. **Markers:** it raises them (see [Events](#events)).

Then it clears the triggers, so each layer sees the same ones, and one trigger can take a transition in each. Last, it gives the tick's root motion, from the base only (see [Root motion](#root-motion)).

**Samples.** The current state's clips weigh their blend weight times the fade's fraction, `fade / fade_duration`, or 1 with no fade. The source's clips weigh their blend weight times the rest, and frozen samples weigh their weight when they froze times the rest. A clip's time is the motion's phase times its duration. Its step is how far the phase moved times its duration: the whole distance when it loops, so a step can cross the wrap, and up to the end when it holds.

A sample is named from tick to tick by its state and its point in the state's motion, and whether it is frozen:
- **A sample that was there** keeps its old weight as its weight before the tick.
- **A new one** starts from 0.
- **One that is gone** stays a tick at weight 0, with its old weight before it, so presentation fades it out over the tick rather than cutting.
- **Past the layer's share,** the samples that weigh least, before and after the tick, are dropped, a later one before an earlier. A layer keeps at most `MAX_LAYER_SAMPLES` (8), and leaves `LAYER_RESERVE` (2) of the instance's samples for each layer above it. So the base keeps 8, and each layer above keeps at least 2.

**Presentation.** `present(g, inst, alpha, rest, scratch, locals)` takes each sample:
- at its time less its step times `1 - alpha`, wrapped when it loops and held when it does not;
- at its weight between its two, by `alpha`.

It samples the base layer's clips over the rest pose and adds each pose by its weight. A rotation joins the sum on the sum's side, so a rotation and its negation do not cancel. The sum divides by its total weight, with its rotations normalized. With no weight, the rest pose holds. Each layer above the base then changes the pose, by its weight between its two by `alpha` (see [Layers](#layers)). A pose is up to one tick late, as every presented pose is.

**Driven samples.** A driver outside the graph, such as a cutscene, can give an `Animator` up to `MAX_DRIVEN` (2) driven samples. Each sample is a clip, a time and a weight (see [Driving an Animator](#driving-an-animator)). They work as follows:
- **The time is absolute.** It is in seconds into the clip and is held to the clip's length. It does not tick and raises no events, so seek, scrub and skip all pose the same way.
- **The blend.** `present` blends the driven samples over the graph's presented pose, with its layers: the pose by `1 - W`, and each clip by its weight, where `W` is the sum of the weights. When the weights add up to more than 1, they are scaled to add up to 1.
- **No interpolation.** A driven clip is sampled at its time with no interpolation between ticks, because the driver gives the time and the tick does not step it.
- **The graph keeps its ticks** under the driven samples, so its state is right when the driver lets go. With `hold`, its time stops and it keeps its triggers, as `playing = false` does.

## Transitions and fades

- **Order.** A tick tries the current state's own transitions in their order, then those from any state, and takes the first whose conditions all hold. A transition from any state to the current state is skipped.
- **Exit time.** With an exit time, a transition can also be taken only once the state's progress reaches it: 1 is the end of its first play.
- **Events.** Taking a transition raises the old state's exit event, then the new state's enter event.
- **Progress.** The new state starts at progress 0 and moves by the tick that entered it.

What happens to the old state depends on the fade:

| Fade | What plays |
|---|---|
| No `duration` | The old state stops at once. Its samples fade out over the tick, as any sample that is gone does. |
| A `duration`, with no fade under way | The old state becomes the source and plays on as it fades out. |
| A `duration`, while a fade is under way | Every sample that weighs anything freezes where it is, at its weight then, and fades out by what is left of the new fade. There is no source. A frozen sample does not move and raises no event. |

## Blends

A `Blend_1D` state weighs its clips by a float parameter:
- **Between two thresholds**, the two clips blend by how near the parameter is to each.
- **Beyond the first or the last threshold**, that clip plays alone.

The clips stay in step. A play of the blend lasts its clips' durations by their weights, and each clip is at the same share of its own duration. A walk of a second and a run of half a second, halfway between, last 0.75 s, and their feet fall together.

## Layers

A layer is a state machine over the layers below it, which poses part of the skeleton or adds its motion to it: a fox can walk with its legs while it looks about with its head. The base layer is the states without a `layer` line, and it poses the whole skeleton. The layers over it are in the order of their blocks in the text, up to `MAX_LAYERS` (4) with the base (see [Content: Animation graphs](../content/kinds/animation-graphs.md#the-text)). Each has its own states, transitions, fade and samples, and ticks as the base does.

- **Weight.** A layer weighs from 0 to 1, from its default in the text. Gameplay sets it with `set_layer_weight`, and the next tick takes it, so presentation interpolates it between the last two ticks, as it does a sample's weight. A layer at 0 changes no joint, but it still ticks: its states move, take transitions and raise events. The base always weighs 1.
- **Mask.** A mask gives each joint a weight from 0 to 1. Its text names joints, and when the graph loads, each joint of the skin takes the weight of the nearest joint at or above it that the mask names, or 0. So a named joint brings its children, and a child named at 0 leaves its branch out. A layer without a mask has every joint at 1. A joint takes the layer by the layer's weight times the mask's.
- **Override.** The layer's samples blend over the pose below, not over the rest pose, so a joint that its clips do not move keeps the pose below. Each joint then moves from the pose below toward the layer's: its translation and scale by a lerp, and its rotation by a slerp.
- **Additive.** Each sample adds its clip's difference from its reference: the pose at time 0 of the clip that the clip's `reference` names, or of the clip itself. A nod's difference from its first frame is the nod alone, so it adds to whatever the pose below does. The difference is the translation less the reference's, the rotation after the reference's is undone, and the scale over the reference's. The samples' differences blend by their weights, and each joint adds that part of the move, the turn and the scale.

`present` takes `scratch` as `PRESENT_SCRATCH` (3) poses of the skeleton: a clip's, a layer's, and a reference's.

## Events

A tick's events are in `Tick_Output.events`, in the order that they happened, up to `MAX_TICK_EVENTS` (32); past it, `dropped` counts them. Each is a `Fired`: its kind (`Exit`, `Enter` or `Marker`), the state that raised it, and its index into the graph blob's events, with their names and arguments. Each layer raises its own events, whatever its weight, and the layers' events are in the layers' order. States' names are unique in a graph, so the state names the layer too.

**Markers.** Only each layer's current state's heaviest clip raises its markers, the first among equals. A marker is raised in the tick whose interval holds it. The interval runs from after the clip's time before the tick, up to and at its time after:
- **A state that began in the tick** starts its interval at the clip's start, so a marker at 0 is raised.
- **Across a loop's wrap,** the end of the clip and then its start. A tick wraps once at most, so a marker is raised once a tick at most.
- **A clip that holds** reaches its end once, so a marker at its end is raised once.

So a step that two blended clips both mark is raised once. When the heaviest clip changes, a marker near the change can be missed or raised twice. A state that fades out raises nothing after its transition.

## Root motion

With a root joint, which the graph's `root_motion` names, each tick reports the base layer's root motion; the layers above it move none:
- **`translation`**: the root's move over the tick, in the model's space turned to the root's heading at the tick's start, along x and z only;
- **`yaw`**: its turn about y, in radians.

Each sample that moved adds its clip's root motion over its step by its share of the weight. Across a wrap, the end of the move and then its start count, turned by the first part's turn, so the root never jumps back. Frozen samples and samples that are gone move nothing.

A driven sample's root motion is reported in the same way, or is taken out of the pose (see [Driving an Animator](#driving-an-animator)).

`remove_root_motion` takes the motion out of a pose before it is composed. The root keeps its rest place along x and z in the model's space, and its rest heading, but keeps its height and tilt. The entity moves instead, if gameplay moves it, so the mesh does not walk away from its entity.

## Inverse kinematics

Inverse kinematics turns a presented pose's joints so that feet stand on the ground under them, a hand reaches a point, and a head looks at one. The graph's text names each goal's joints (see [Content: Animation graphs](../content/kinds/animation-graphs.md#the-text)). Gameplay gives each goal a target in `Ik_Targets`, and `present` solves the goals after the layers and the driven samples, before the pose is composed. A tick reads none of it, so a goal changes only the drawn pose, and not the graph's states, events or root motion.

A graph has up to `MAX_ANIMATION_GRAPH_IK` (8) goals, each of one of three kinds:

| Kind | Joints | Target | What it does |
|---|---|---|---|
| `two_bone` | A root, a middle and an end, each an ancestor of the next, such as a shoulder, an elbow and a wrist | A point for the end to reach, and a pole: the direction that the middle bends toward, or zero to bend as the pose does | Turns the root and the middle so that the end reaches the point. Past the chain's length, the chain points straight at it; nearer than the bones' difference, the chain folds. The end keeps its turn in the model's space. |
| `foot` | As `two_bone`'s, from the hip to the ankle | A point on the ground under the foot, and the ground's normal, or zero for up | Stands the foot on the ground, and moves the pelvis (below). |
| `look_at` | One joint | A point | Turns the joint so that its forward, the direction that it looks along at rest, points at the point, by at most the goal's limit from the pose. |

- **Bending.** A chain bends toward its target's pole. Without one, it bends as the pose bends it, and where the pose holds it straight, toward the goal's pole from the text.
- **Weight.** Each target has a weight from 0 to 1. At 0 the goal changes nothing, and at 1 it is solved. Between them, a chain's joints turn by that share of their turn, and a look-at turns by that share of its limited turn.
- **Order.** `solve_ik` places the feet first, then solves the other goals in the graph's order. So a look-at sees the body where the feet put it, and a neck's goal before a head's turns the neck first and leaves the rest of the turn to the head.

**Feet.** Each foot stands on the plane through its target's point, across its target's normal:
1. **Height.** The end joint keeps the height over the plane that the pose gives it over the model's ground, y = 0, and at least the goal's foot height. So a step lifts a foot off a slope as far as off flat ground, and a foot that the pose lowers past its foot height stops there.
2. **Pelvis.** The joint that the graph's `pelvis` names moves up or down by the smallest of the feet's moves, each times its weight. So the foot over the lowest ground reaches it, and the other legs bend.
3. **Legs.** Each leg is then a two-bone chain to its foot's place, which bends as the pose bends it.

A ground whose normal's y is below 0.1, steeper than 84 degrees, is a wall, and its foot keeps its pose.

**Targets.** `Ik_Targets` holds a target for each goal, by the goal's index in the graph, in the model's space: the entity's space, by its `Transform`. Gameplay writes the targets in a tick, as it writes a `Transform`, and presentation interpolates them as it does transforms:
- At the tick's start, `animate` copies `targets` to `previous`, as the tick copies `Transform` to `Previous_Transform`.
- A `Fixed` system or a script's `fixed_update` then writes the tick's targets.
- `present` takes each target between `previous` and `targets` by the clock's alpha. A target at weight 0 takes the other's point and direction, so a goal that starts or stops fades where it is. A target in the model's space moves with the entity between ticks.
- A new blob of the graph clears both, since its goals' indices can differ. Scenes do not save the targets.

**Where targets come from.** The graph reads nothing of the world, so gameplay finds each target and gives it:
- **A foot's ground** comes from a physics query, such as a ray down under each paw, that a script or a native `Fixed` system makes. The hit's point and normal are the target. Where the query finds no ground, gameplay sets the foot's weight to 0.
- **A look-at's point** is a place in the world, such as the camera's position.
- **Native code** finds a goal with `ik_goal(s, animator, name)`, which gives its index and kind, and writes `Ik_Targets` with `set_ik_target` and `set_ik_weight`. `model_point` and `model_direction` take a world position and a direction into the entity's model space by its `Transform`. A normal scales the other way from a direction, so it stays across a surface that a scale stretches.
- **Scripts** give positions and directions in the world, and `Animation.set_ik_target` takes them into the model's space (see [Scripts](#scripts)).

**Joints.** When `present` loads the graph, each goal finds its joints in the skin by their names, as a mask does, and so does the pelvis. A goal whose joint the skin does not have, or whose chain's joints are not each an ancestor of the next, changes nothing, and `prepare` warns of it.

## The ECS

`lib/engine/anim` runs graphs on entities. It copies parameters in and outputs out, and it is the only part that touches the world.

| Component | ID | Fields |
|---|---|---|
| `Animator` | 80 | `graph`, an animation graph; `clip`, a clip that plays without a graph; `speed`, which scales each tick; `loop`, for the clip without a graph; `playing`. The editor shows `state` and `time`, the base layer's current state's index and its clip's time. The instance is a field that scenes do not save and the inspector does not show. So is `driven`, the samples of a driver that holds it. |
| `Root_Motion` | 81 | Written only by `animate`. `translation` and `yaw` are the last tick's; `frame_translation` and `frame_yaw` are the frame's ticks one after another. An entity with it has the root motion taken out of its pose; one without it keeps the motion in the pose. |
| `Ik_Targets` | 82 | `targets`, a target for each of the graph's inverse kinematics goals, which gameplay writes, and `previous`, the last tick's, which `animate` copies (see [Inverse kinematics](#inverse-kinematics)). Scenes do not save them, and the inspector does not show them. An entity without it gets no inverse kinematics. |
| `Ragdoll` | 83 | Runtime only, and never saved: the ragdoll that `build_ragdoll` gives an Animator's entity, its parts' entities and joints, and whether it animates, simulates or blends back ([Physics: Ragdolls](../physics/design.md#ragdolls)). |
| `Joint_Attach` | 84 | `joint`, a name; `offset`, `rotation` and `scale`, which place the entity in the joint's frame. The entity is a child of an Animator's entity, and the placement writes its `Local_Transform`. The editor shows the four fields, and scripts get them as `JointAttach` ([Attach points and pose queries](#attach-points-and-pose-queries)). |

The frame code calls the package around the ticks:

| Call | When | What it does |
|---|---|---|
| `prepare` | Before the ticks | Loads each Animator's graph, its clips, their skin and its driven clips into tables in frame memory, so the system's jobs read no assets. An Animator whose graph's key differs from its instance's starts again in the entry states, with `keep_parameters`, and with its `Ik_Targets` cleared. It gives the warnings that the cooker could not give: a root motion joint, a mask's joint, an inverse kinematics goal's joint or the pelvis that the skin does not have, a goal's chain whose joints are not each an ancestor of the next, and markers past their clips' ends. It starts each `Root_Motion`'s frame from nothing. |
| `begin_frame` | Before the ticks | Clears the frame's events. |
| `animate` | The `Fixed` system | Copies each `Ik_Targets`' targets to `previous`. Moves each playing Animator whose graph is ready by `dt` times `speed`, writes its `Root_Motion`, and records its events in its job's buffer. A stopped Animator, and a driven one with `hold`, holds its pose and keeps its triggers. An Animator spawned during the ticks waits for the next `prepare`. |
| `end_frame` | At the end of the frame code, before `asset.poll` | Lets the frame's table go, since `poll` can free the blobs that it points into. Until the next `prepare`, an Animator has no graph, so a script that runs between frames, such as a main script that a reload starts or an editor's scene load, finds none. |
| `tick_ragdolls` | In each tick, after the scripts' fixed step and before the physics tick | Poses each ragdoll's Animator at the tick, with its inverse kinematics goals solved, and moves its parts to their joints, moves a blend on, or moves a simulating ragdoll's entity to where its parts lie ([Physics: Ragdolls](../physics/design.md#ragdolls)). |
| `send_events` | After each tick's physics events | Sends the tick's events to behaviours (see [Events in the world](#events-in-the-world)). |
| `tick_attached` | In each tick, after the scripts' fixed step and before the tick's propagation | Places the entities that hang on joints, from their Animators' poses at the tick ([Attach points and pose queries](#attach-points-and-pose-queries)). |
| `present_attached` | Once a frame, after the `Late` stage | Places them in the pose that `present` draws, and propagates again so their children follow. |
| `present` | At render, after `asset.poll` | Loads the blobs again, since `poll` may have changed them, and gives each mask a weight for each of the skin's joints, which only a pose reads. It also finds each inverse kinematics goal's joints. It poses each Animator whose instance fits its graph's key, blends its driven samples over the pose, and solves its inverse kinematics goals toward its targets between their two by alpha. A simulating ragdoll then gives its parts' joints the parts' poses, and a blend moves from them back toward this pose. The result is a `render.Skin_Pose` for `Frame_Desc.skins`. It runs in every mode, so a driven pose shows in the editor's Edit, where no ticks run. |

**Gameplay sets parameters, and reads outputs.**
- A `Fixed` system finds a parameter with `parameter(s, animator, name)` and sets it with `set_parameter` or `fire`. It finds a layer over the base with `layer(s, animator, name)` and sets its weight with `set_layer_weight`, which keeps it from 0 to 1. It writes `Animator`, so it does not run beside `animate`, and its registration order or `after` says which tick reads the value. The two systems never run at once.
- A `Fixed` system after `animate` finds an inverse kinematics goal with `ik_goal` and writes its target in `Ik_Targets` with `set_ik_target` and `set_ik_weight`, as it would write a `Transform`.
- Scripts' `fixed_update` runs after the `Fixed` systems, so what a script sets is read by the next tick, and the targets that it sets are the tick's. The root motion of a tick is in `Root_Motion` for that tick's `fixed_update`.
- `root_motion_world(w, e)` turns an entity's last tick of root motion into the world, by the entity's `Transform`. Applying it is gameplay's: move a kinematic body, or a character, by it.

**Hot reload.** The instance is plain data in the component, and the table is remade each frame, so a code reload keeps every Animator's state. A graph's new blob has a new key, so its Animators start again with the parameters and the layers' weights that it still has. The system and the job buffer are registrations, made again by `register` in `on_reload`; the system finds the package's state through its `data` (see [World: ECS](../world/ecs.md#systems)).

## Driving an Animator

A system outside the graph can pose an `Animator` with up to two driven clips, at the times that it chooses. A cutscene's animation track does this to keep a character in sync with its timeline (see [Ticks and presentation](#ticks-and-presentation) and [Cinematics: Animation tracks](../cinematics/tracks.md#animation-tracks)). The driven state is one value, `Animator.driven: Maybe(Driven)`. Only three calls write it, and a driver holds it through a token (see [State with a lifecycle](../overview/conventions.md#state-with-a-lifecycle)):

| Call | What it does |
|---|---|
| `begin_drive(s, w, entity, hold)` | Starts a hold on the entity's `Animator` and gives a `Drive_Token`, with a generation that `State` counts up. A driver that held the `Animator` before loses it: its token goes stale. With `hold`, the graph's time stops. |
| `drive(w, token, samples)` | Sets the driven samples, up to `MAX_DRIVEN`. The samples that it does not give weigh nothing. It returns false, and writes nothing, through a stale token, so a driver learns that it lost the `Animator`. |
| `end_drive(w, token)` | Ends the hold: the weights go to 0, and the graph's pose shows again. Through a stale token, it does nothing. |
| `is_driving(w, token)` | Whether the token still holds its `Animator`. |

A driver also reads the clips that it drives, without a token:

| Call | What it does |
|---|---|
| `clip_length(s, clip)` | A loaded clip's duration in seconds. It loads nothing. |
| `clip_motion_of(s, w, entity, clip, allocator)` and `clip_motion(m, from, to)` | A clip's root motion between two of its times, measured with the root joint of the entity's graph, as a tick reports it: in the model's space turned to the root's heading at the first time, and its turn about y. False without a root joint, or for a clip of another skin. |
| `clip_markers(s, w, entity, clip)` | The markers that the entity's graph puts on a clip: those of the first of its clips that plays it. Empty outside a frame. |
| `raise_marker(s, w, entity, marker)` | Raises a marker as the graph raises one, from its current state, for the driven clips, which raise none of their own. The tick's flush puts it before the graph's own events ([Events in the world](#events-in-the-world)). |

- **A `Driven_Sample`** is a clip, a time in seconds, a weight from 0 to 1, and `root_motion`, a `Driven_Root_Motion`. The clip must be of the skin that the graph's clips are of. A clip of another skin, or one that has not loaded, is left out.
- **Without a graph.** An `Animator` with no ready graph, or no graph or clip at all, is posed from its skin's rest pose, with the driven clips over it.
- **Root motion.** The graph's root joint names the joint that root motion uses.
  - `Reported`: each tick reports the clip's move since the last tick in `Root_Motion`, by its weight, beside the graph's move by `1 - W`. The pose then leaves the move out, as the graph's pose does when the entity has a `Root_Motion`. A tick whose clip changed, or whose time did not move forward, reports nothing from that sample. So a scrub back or a new clip does not move the entity.
  - `In_Place` (the zero value): the clip plays in place, and the ticks report nothing from it. A cutscene uses this when a transform track moves the entity, or when it moves the entity by the clip's motion itself.
  - `In_Pose`: the pose keeps the move, whether or not the entity has a `Root_Motion`, and the ticks report nothing from it. A cutscene's baked root motion uses this, so the root moves in the mesh.
  - An `Animator` that plays only a clip has no root joint, so its driven clips keep their motion in the pose.
- **Edit and saving.** `present` poses driven samples in every mode, so the editor can scrub in Edit with no `Update` systems running. `driven` is hidden from the field walker, so scenes do not save it and the editor does not send it as a document edit. Writes to it do not mark the component as changed.

## Attach points and pose queries

Gameplay asks where a joint is, and hangs entities on joints: a sword in a hand, a hitbox on a forearm, a gun in a view model's hands. Two moments need a joint's place, and they need different poses:
- **A fixed tick** needs it for hitboxes and traces, at the tick's end.
- **A frame that is drawn** needs it for what is drawn with the skin, in the pose that `present` gives between the last two ticks and by the Transform that the Animator's entity has when the frame ends. A gun in a first-person view model is placed by a script that moves the arms in `update`, in each frame, so a place that is a tick old swims in the hands.

**Pose queries.** None of them keeps a pose. Each samples every clip of the instance, as presenting one pose does, so a system that needs several joints calls `tick_pose` once.

| Call | What it gives |
|---|---|
| `tick_pose(s, a, has_root_motion, targets, allocator)` | An Animator's pose at the last tick, which is its pose at alpha 1: each joint's matrix in the model's space, in the skin's order. `has_root_motion` is whether the entity has a `Root_Motion`, whose root motion the pose leaves out, and `targets` are its `Ik_Targets`, or nil. It reads the instance and the frame's table, and the matrices are in `allocator`, so it is safe in `Fixed` systems' jobs that read `Animator`, with the job's temporary allocator. A driver's driven clips are not in it. It is not ok while the graph is not ready. |
| `joint_index(s, a, name)` | A joint's index in the skin. `prepare` and `present` hash each joint's name when a graph loads, so the call compares integers, and compares the strings once, for the joint that it found. It is safe in jobs. A system that asks every tick keeps the index, which stays right while the graph and the skin do. |
| `joint_model(s, a, name, has_root_motion, targets, allocator)` | One joint's matrix: `joint_index` and `tick_pose` together. |
| `joint_world(s, w, entity, index)` | The joint's place in the world, and the turn of its frame without its scale, by the entity's `Transform`. It is for frame code and scripts. |

The pose is the one that `present` gives at alpha 1, which a test pins: `tick_pose` and `present` use the same procedures for the graph's pose, the root motion and the goals. In a `Fixed` system after `animate`, it is the tick that the system runs in. In a script's `fixed_update` it is also that tick's, since `animate` runs before the scripts.

**`Joint_Attach`.** The component keeps its entity on a joint of its parent's Animator's skin:

| Field | What it holds |
|---|---|
| `joint` | The joint's name in the skin, of at most 64 bytes. |
| `offset`, `rotation`, `scale` | Where the entity is in the joint's frame, in meters, and how it is turned and scaled there. They default to the joint's own frame. |
| `binding` | Runtime only: what the name found, for the name and the skin and graph that it was found for. `Joint_Found`, `Joint_Unknown` or `Joint_Unowned`, and nothing before the first placement. |

```
entity 00000000000000b2
name = "Gun"
parent = @00000000000000a1
component 2 Local_Transform
component 84 Joint_Attach
	joint = "weapon"
	offset = [0, 0, 0]
	rotation = [0, 0, 0, 1]
	scale = [1, 1, 1]
```

- **A child of the Animator's entity.** `Parent` names the owner, so the entity is active when the owner is, goes with it when it is despawned, and has its `Transform` composed with the owner's by the usual propagation. The placement writes its `Local_Transform`, and nothing else: an entity of a `Joint_Attach` that has a `Local_Transform` of its own gets it overwritten, so `offset` is where to move it. Its own children follow it as they follow any parent, in the same frame.
- **The joint's place and turn, not its scale.** The entity stands where the joint is in the model's space, with the joint's frame, and `offset` moves it in that frame. The joint's scale is left out, so a rig in other units, or a joint that a clip squashes, does not scale what hangs on it. The entity has the owner's scale, as the skin does. A joint whose axes a clip scales to nothing leaves the entity with no size, so a clip hides what is on a joint as it hides the joint.
- **The joint's frame is the skin's.** A joint whose bone points along +y in the rest pose gives the entity +y along the bone. The prop joints of the fps sample have the engine's axes at rest, so a mesh on one needs no turn; a bone of another rig needs `rotation`.
- **Drawn only where a joint places it.** Until the owner has a pose, the entity's `Local_Transform` has no scale, and so have its children's `Transform`. That is while the Animator's graph loads, in the frame that starts an Animator, for a name that the skin does not have, and for a parent without an Animator. So the entity is never drawn at the owner's origin. Entities that are inactive, as an owner that is not active makes them, are not placed, and the Animator does not tick.
- **Resolved once.** `binding` holds the joint's index for the name and for the key of the graph and skin. The name is looked up again when either changes, so a script that sets `joint`, a hot reload of the graph and a new skin all rebind, and nothing compares strings in the frames between. A name that the skin does not have, and a parent without an Animator, are logged when the binding changes to them, so once.
- **No `Previous_Transform`.** The placement draws the entity where the skin has its joint, so it has no tick state to interpolate. An entity of a `Joint_Attach`, and its children, do not take a `Previous_Transform`: it would draw them between two placed poses.

**When it is placed.** The issue asked for the entity's `Transform` from the joint in each tick, after `animate`, with a `Previous_Transform` to interpolate it. That gives a pose that is up to a tick old, and `Transform` and `Previous_Transform` in the owner's world, which an owner that moves each frame does not have. So there are two placements, each with its own pose, and one writer for the `Local_Transform`:

| Call | Pose | The owner's `Transform` | Who sees it |
|---|---|---|---|
| `tick_attached`, in each tick after `script.fixed_update` and before the propagation | The pose at the tick's end, the same as `tick_pose`'s | The one that the tick's scripts left, since the tick's propagation composes it after they moved the owner | The physics tick, the tick's events, and `Update` systems and scripts. A hitbox on a forearm is on it in the tick that it hits in. |
| `present_attached`, once a frame after `Late` and before the audio, the cameras and the frame | The pose that `present` draws: between the last two ticks by the clock's alpha, with the driven clips and the ragdoll as `present` has them | The one that this frame's scripts and systems left. An owner that has a `Previous_Transform` is drawn between its two, and the `Local_Transform` puts the entity at the drawn place | What is drawn, and the audio and the cameras of the frame. Its children follow in the same frame, since it propagates again, and only when an entity is attached |

- **The arms of a view model** are moved by a script in `update`, and the frame's placement reads that move, so a gun and its `muzzle` and `sight` are in the hands of the frame's skin. No tick or frame lags, at 60 Hz ticks or at 144 Hz frames.
- **In `fixed_update` and `Fixed` systems,** the entity is where the last frame placed it. The tick's own place is `joint_world`'s.
- **A simulating ragdoll** moves its entity after the tick's placement, so what hangs on it is a tick behind in the physics tick, and where the ragdoll's parts are in the frame.
- **Cost.** Each placement poses each Animator that has an attached entity once, with its graph, layers, driven clips and goals: in each tick and in each frame, besides the `present` of the frame. An Animator that nothing hangs on, and that no query asks about, is never posed in a tick. A query's cost is a pose.
- **The editor.** The placement runs in Edit too, so the viewport shows an entity on its joint, and a drag of the entity changes nothing that lasts: the `Local_Transform` is written again in the next frame, and `offset` is what to edit. The panel shows `joint` as a box to type in, with no list of the skin's joints.

## Events in the world

- **Recording.** A job of `animate` records its Animators' events in a job buffer. After the tick's `Fixed` systems, the flush takes the buffers in system order, then job order. Within a job, entities are in chunk order. So events never depend on the jobs' timing, and are never ordered by entity handle.
- **A driver's markers.** `raise_marker` makes the marker's `Event` at once, from the graph of its frame, and queues it for the next flush. The flush puts the queued events before the jobs' events, in the order of the calls. A frame without a tick, such as one of a real-clock cutscene while the game is paused, leaves them for the next tick, up to `MAX_RAISED` (256). The flush runs only when a job asked for a buffer, so `animate` asks for one while markers wait.
- **Lists.** The flush turns each event into an `Event`: the entity, the kind, the event's name, the state that raised it, and its arguments. Each `Event` owns its strings, which outlive `asset.poll`.
  - `tick_events` are the last tick's, which the next tick's `Fixed` systems see.
  - `frame_events` are every tick's since `begin_frame`, which `Update` and `Late` systems see.
  - A tick that raised nothing makes `tick_events` empty.
- **Scripts.** `send_events` sends each event to its entity's behaviours as `on_animation_event(name, ...)`, with the event's arguments. `script.fixed_events` delivers them in the same tick, after physics's. Each event goes through one handler, so an authored name never meets an engine event's, such as `collision_enter`. `wait_event(entity, "animation_event")` resumes on them too.

## Scripts

`anim.register_scripts(r, &state)`, which the game's `Register_Proc` calls, defines the `Animation` library and the `Ragdoll` library ([Physics: Ragdolls](../physics/design.md#ragdolls)), and exposes `Animator`, `Root_Motion` (read-only), `IkTargets`, whose targets a script sets only through the calls below, and `JointAttach`:

| Call | What it does |
|---|---|
| `Animation.set_float(entity, name, value)`, `set_bool` | Sets a float or a bool parameter, which the next tick reads. |
| `Animation.trigger(entity, name)`, `reset_trigger` | Sets a trigger for the next tick, or clears it. |
| `Animation.get_float(entity, name)`, `get_bool` | A parameter's value. |
| `Animation.state(entity)` | The base layer's current state's name, or `nil` without a graph. |
| `Animation.set_layer_weight(entity, layer, weight)` | Sets a layer's weight, from 0 to 1, which the next tick takes. The base has no name, so it is not one of them. |
| `Animation.root_motion(entity)` | The last tick's root motion in the world, by the entity's `Transform`, and its turn about y in radians, for the script to apply. |
| `Animation.set_ik_target(entity, goal, position, direction?)` | Sets an inverse kinematics goal's target: a `WorldPosition`, and a `vector` in the world, a two-bone goal's pole or a foot's ground's normal, or none. It takes them into the model's space by the entity's `Transform`. |
| `Animation.set_ik_weight(entity, goal, weight)` | Sets a goal's weight, from 0 to 1. A goal starts at 0. |
| `Animation.joint_position(entity, joint)` | The joint's place in the world at the last tick, a `WorldPosition`, by the entity's `Transform`, or `nil` while the graph loads. |
| `Animation.joint_rotation(entity, joint)` | The turn of the joint's frame in the world at the last tick, a `Quaternion`, or `nil` while the graph loads. |

- **Errors.** An entity without an `Animator`, a parameter, a layer, an inverse kinematics goal or a joint that the graph or its skin does not have, a parameter of another kind, and an entity without `IkTargets` for the inverse kinematics calls raise errors.
- **Loading.** While a graph loads, a call does nothing, and the graph starts with its defaults.
- **Names.** The calls find a parameter or a layer by its name's hash in the frame's table, so they run between `prepare` and `end_frame`, as all script phases do. Between frames, the calls find no graph.
- **Events.** A behaviour gets the graph's events as `on_animation_event(name, ...)`, with the event's arguments.

## The sample

The sample's animation scene, which F7 cycles to, has two foxes:
- **The walking fox** plays `models/fox/fox.animation_graph`:
  - `idle` looks about.
  - `move` blends the walk at 1 m/s and the run at 3 m/s by `speed`, with footstep markers where each hind foot is lowest.
  - The `look` trigger stops it to look about once.
  - The `head` layer plays the look about over the base under the `head` mask: the neck and head, the upper spine at 0.4, and not the front legs. Its weight starts at 0.
  - Four `foot` goals stand the paws on the ground, with `b_Hip_01` as the pelvis. A foot's end is its ankle, and its foot height is the lowest that the walk and the run put that ankle over flat ground: 0.09 m behind and 0.045 m in front.
  - Two `look_at` goals turn the neck by at most 40 degrees, and then the head by at most 60.
- **`fox_walker.luau`**, the walking fox's behaviour:
  - It ramps `speed` from standing to a run and back over each cycle, and pulls `look` partway up.
  - It moves the fox along its facing by `speed` while the graph is in `move`.
  - It turns the `head` layer up while the fox moves, and down while it stands, by 2 a second, so the fox looks about with its head as it walks.
  - Each tick, it casts a ray down from above the fox and moves the fox to the ground's height. It casts a ray down under each paw, and gives that foot's goal the hit's point and normal at weight 1, or weight 0 where the ray hits nothing.
  - It gives the `neck` and `head` goals the camera's position, at half and the whole of the weight that the `head` layer does not have. So the fox looks at the camera while it stands, and looks about while it walks.
  - A cutscene that possesses the fox stops the behaviour, so its `on_disable` sets every goal's weight to 0, and the cutscene's path poses the feet and the head.
  - It logs the events.
  - It builds the fox's ragdoll of 15 parts, whose bodies follow its bones, so its rays look for the `Default` layer only and pass through them. R knocks the fox over and lets every goal go. It gets up again after three seconds or on R. Over the blend, it moves from the height of its lowest part to the ground's, a share of what is left each tick, so the pose that it lay in does not jump and the pose that it blends to has its feet on the ground ([Physics: Ragdolls](../physics/design.md#ragdolls)).
- **The Khronos Fox's clips are in place**, so the graph names no root motion joint: the behaviour, not the clips, moves the fox.
- **The hill.** The walking fox's path crosses a hill of two 10 degree slopes, 4.2 m from its start. The floor and the slopes have colliders for the rays. The floor is 24 m square, so the walk stays on it when the fox gets up from its ragdoll facing another way. The intro cutscene walks the fox 4 m from where it stands with the behaviour stopped, so its feet keep the clip's pose and do not follow the hill: from the fox's start, that path ends before the hill.
- **The running fox** plays its clip without a graph.

Above its head hangs a small marker cube, `Head Marker`, a child of the walking fox with a `Joint_Attach` on `b_Head_05`, 0.25 m up its frame's +y, and its own child, a smaller cube on top of it, which follows in the same frame. The placement moves them as the head turns toward the camera.

The guard scene's fox plays `models/fox/guard.animation_graph`, the walking fox's states with a `bark` state that the `bark` trigger enters from any state. It plays the survey clip quickly once, under a second name with a `bark` marker, whose event plays the bark's sound. The agent's body sets `speed` from the velocity that the crowd chose ([AI: The sample](../ai/README.md#the-sample)).

