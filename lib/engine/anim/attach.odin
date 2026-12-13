package anim

import "core:log"
import "core:math/linalg"
import "core:mem"

import anim_graph "cinnabar:engine/anim/graph"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// Joint attach points and pose queries (see docs/animation/design.md#attach-points-and-pose-queries). A Joint_Attach
// keeps its entity, a child of an Animator's entity, on a joint of the Animator's skeleton: tick_attached places it for
// a fixed tick, and present_attached for the frame that is drawn.

JOINT_ATTACH_ID :: ecs.Component_Id(84)

// Joint_Attach keeps its entity on the joint that joint names, in the skin of its parent's Animator, and writes the
// entity's Local_Transform from it (see docs/animation/design.md#attach-points-and-pose-queries). The entity stands
// where the joint's frame is, in the model's space, with the joint's turn and not its scale, then offset, rotation and
// scale move it in the joint's frame. The entity is a child of the Animator's entity, and it is drawn only where a
// joint places it: while the Animator's graph loads, and for a joint that the skin does not have, its scale is 0.
Joint_Attach :: struct {
	// The skin's joint by its name.
	joint:    ecs.Short_Text,
	// Where the entity is in the joint's frame, in meters, and how it is turned and scaled there.
	offset:   [3]f32,
	rotation: quaternion128,
	scale:    [3]f32,
	// What joint found, once for each name and graph. Only place writes it.
	binding:  Maybe(Joint_Binding) `editor:"-" script:"-"`,
}
#assert(size_of(Joint_Attach) <= ecs.MAX_COMPONENT_SIZE)

DEFAULT_JOINT_ATTACH :: Joint_Attach {
	rotation = 1,
	scale    = 1,
}

// Joint_Binding is what a Joint_Attach's joint name found for the skin that key is of. It holds while the name and the
// key are the same, so the name is looked up again only when one of them changes, and a name that the skin does not
// have is reported once.
Joint_Binding :: struct {
	name:   ecs.Short_Text,
	key:    u64,
	result: Joint_Result,
}

Joint_Result :: union {
	Joint_Found,
	Joint_Unknown,
	Joint_Unowned,
}

// Joint_Found is the joint's index in the skin.
Joint_Found :: struct {
	index: u16,
}

// Joint_Unknown is a name that the skin has no joint of.
Joint_Unknown :: struct {}

// Joint_Unowned is an entity whose parent has no Animator.
Joint_Unowned :: struct {}

// When an attach is placed: at a fixed tick, which gives the pose at its end, or for a frame that is drawn, which gives
// the pose between the last two ticks that the skin is drawn in.
Place_Moment :: enum u8 {
	Tick,
	Frame,
}

// tick_pose is an Animator's pose at the last tick, which is its pose at alpha 1: each joint's matrix in the model's
// space, in the order of the skin's joints. It samples every clip of the instance, so it costs what a presented pose
// does. It reads the instance, the frame's table from prepare, and inverse kinematics targets between ticks' end, so it
// is safe in Fixed systems' jobs that read Animator, with the job's temporary allocator, and the matrices are in
// allocator. has_root_motion is whether the entity has a Root_Motion, which takes the root's motion out of the pose, and
// targets are its Ik_Targets, or nil. A driver's driven clips are not in it. It is not ok while the Animator's graph is
// not ready.
tick_pose :: proc(
	s: ^State,
	a: ^Animator,
	has_root_motion := false,
	targets: ^Ik_Targets = nil,
	allocator := context.temp_allocator,
) -> (
	models: []matrix[4, 4]f32,
	ok: bool,
) {
	r := ready_graph(s, a) or_return
	posed := r^
	make_pose_data(&posed, allocator)
	joints := format.skin_joints(posed.skin_data, posed.skin)
	rest := make([]anim_graph.Joint_Pose, len(joints), allocator)
	scratch := make([]anim_graph.Joint_Pose, anim_graph.PRESENT_SCRATCH * len(joints), allocator)
	locals := make([]anim_graph.Joint_Pose, len(joints), allocator)
	anim_graph.rest_pose(joints, rest)
	graph_locals(&posed, a, has_root_motion, 1, rest, scratch, locals)
	if targets != nil {
		solve_goals(&posed, joints, targets, 1, locals)
	}
	return model_matrices(joints, locals, allocator), true
}

// joint_index is the index of an Animator's skin's joint by its name, in the frame's table. It compares the name's hash
// with each joint's, and the strings once, for the joint that it found, so it is safe in Fixed systems' jobs, and it
// does not compare strings for every joint. A system that asks every tick keeps the index, which stays right while the
// Animator's graph and skin do.
joint_index :: proc(s: ^State, a: ^Animator, name: string) -> (index: int, ok: bool) {
	r := ready_graph(s, a) or_return
	hash := format.animation_graph_hash(name)
	joints := format.skin_joints(r.skin_data, r.skin)
	for h, i in r.joint_hashes {
		if h == hash && format.blob_string(r.skin_data, joints[i].name) == name {
			return i, true
		}
	}
	return
}

// joint_model is one joint's matrix in the model's space at the last tick (see tick_pose). It poses the whole
// skeleton, so a system that asks for several joints calls tick_pose once.
joint_model :: proc(
	s: ^State,
	a: ^Animator,
	name: string,
	has_root_motion := false,
	targets: ^Ik_Targets = nil,
	allocator := context.temp_allocator,
) -> (
	m: matrix[4, 4]f32,
	ok: bool,
) {
	index := joint_index(s, a, name) or_return
	models := tick_pose(s, a, has_root_motion, targets, allocator) or_return
	return models[index], true
}

// joint_world is where a joint is in the world at the last tick: the position, and the turn of its frame without its
// scale, by the entity's Transform, whose Animator it is. index is the joint's, from joint_index. It reads the
// entity's components, so it is for frame code and scripts, and its matrices are in the frame's memory.
joint_world :: proc(
	s: ^State,
	w: ^ecs.World,
	entity: ecs.Entity,
	index: int,
) -> (
	position: ecs.World_Position,
	rotation: quaternion128,
	ok: bool,
) {
	if !ecs.is_alive(w, entity) {
		return
	}
	a := ecs.get(w, entity, Animator)
	if a == nil {
		return
	}
	models := tick_pose(
		s,
		a,
		ecs.has(w, entity, Root_Motion),
		ecs.get(w, entity, Ik_Targets),
		w.platform.frame_allocator,
	) or_return
	if index < 0 || index >= len(models) {
		return
	}
	t := ecs.TRANSFORM_IDENTITY
	if p := ecs.get(w, entity, ecs.Transform); p != nil {
		t = p^
	}
	offset, turn := rigid(models[index])
	position = ecs.position_offset(
		t.position,
		linalg.quaternion_mul_vector3(t.rotation, offset * t.scale),
	)
	return position, t.rotation * turn, true
}

// tick_attached places the entities that a Joint_Attach keeps on a joint for a fixed tick, from the Animators' poses at
// its end: it writes their Local_Transform, which the tick's next propagation composes with their Animators'
// Transform. Call it in each tick after the scripts' fixed step, which can move the Animators' entities and set their
// targets, and before the tick's update_transforms, so physics and the tick's events see the entities where the
// joints are.
tick_attached :: proc(s: ^State, w: ^ecs.World) {
	place_attached(s, w, .Tick)
}

// present_attached places the entities that a Joint_Attach keeps on a joint for the frame that is drawn, in the pose
// that present gives the Animators between the last two ticks, and then propagates the transforms, so the entities'
// own children follow in the same frame. Call it once a frame after the scripts' update phase and the Late systems,
// which move the Animators' entities, and before anything reads or draws the entities' Transform. It runs in every
// mode, so the editor's viewport shows an entity on its joint.
present_attached :: proc(s: ^State, w: ^ecs.World) {
	if place_attached(s, w, .Frame) > 0 {
		ecs.update_transforms(w)
	}
}

// Owner_State is what place knows of an Animator's entity, which it finds once for each entity that it places.
@(private = "file")
Owner_State :: enum u8 {
	// It has no Animator.
	Unowned,
	// Its Animator has no pose to draw yet: the graph is loading, or the Animator started this frame.
	Waiting,
	Posed,
}

// Owner is an Animator's entity's pose, as place needs it.
@(private = "file")
Owner :: struct {
	state:   Owner_State,
	posed:   Posed,
	// Each joint's matrix in the model's space.
	models:  []matrix[4, 4]f32,
	// Its Transform, and where it is drawn: its Transform interpolated by alpha if it has a Previous_Transform.
	current: ecs.Transform,
	shown:   ecs.Transform,
}

// place_attached writes the Local_Transform of each entity that a Joint_Attach keeps on a joint, from the pose of its
// parent's Animator at the moment, and gives the number of them. An entity that is Inactive is not among them.
@(private)
place_attached :: proc(s: ^State, w: ^ecs.World, moment: Place_Moment) -> (count: int) {
	allocator := w.platform.frame_allocator
	table := make([dynamic]Resolved, allocator)
	owners := make(map[ecs.Entity]Owner, allocator)
	alpha: f32 = 1 if moment == .Tick else w.clock.alpha
	it := ecs.query_iter(w, s.attached)
	for view in ecs.query_next(&it) {
		entities := ecs.entities(view)
		parents := ecs.column(view, 1, ecs.Parent)
		locals := ecs.column(view, 2, ecs.Local_Transform)
		for &at, i in ecs.column(view, 0, Joint_Attach) {
			count += 1
			parent := parents[i].entity
			owner, known := owners[parent]
			if !known {
				owner = pose_owner(s, w, &table, parent, alpha, allocator)
				owners[parent] = owner
			}
			local := HIDDEN
			switch owner.state {
			case .Unowned:
				bind(w, entities[i], &at, owner.posed.key, Joint_Unowned{}, owner)
			case .Waiting:
			case .Posed:
				found, is_found := bind(
					w,
					entities[i],
					&at,
					owner.posed.key,
					nil,
					owner,
				).(Joint_Found)
				if is_found {
					local = attached_local(owner, &at, int(found.index))
				}
			}
			if locals[i] != local {
				ecs.get_write(w, entities[i], ecs.Local_Transform)^ = local
			}
		}
	}
	return
}

// HIDDEN is the Local_Transform of an entity that no joint places: it has no size, so nothing of it or of its children
// is drawn.
@(private = "file")
HIDDEN :: ecs.Local_Transform {
	rotation = 1,
}

// pose_owner poses an Animator's entity as a moment needs it.
@(private = "file")
pose_owner :: proc(
	s: ^State,
	w: ^ecs.World,
	table: ^[dynamic]Resolved,
	entity: ecs.Entity,
	alpha: f32,
	allocator: mem.Allocator,
) -> (
	o: Owner,
) {
	if !ecs.is_alive(w, entity) {
		return
	}
	a := ecs.get(w, entity, Animator)
	current := ecs.get(w, entity, ecs.Transform)
	if a == nil || current == nil {
		return
	}
	o.state = .Waiting
	targets := ecs.get(w, entity, Ik_Targets)
	posed, ok := pose_animator(
		s,
		table,
		a,
		ecs.has(w, entity, Root_Motion),
		targets,
		alpha,
		allocator,
	)
	if !ok {
		return
	}
	if ragdoll := ecs.get(w, entity, Ragdoll); ragdoll != nil {
		present_ragdoll(w, entity, ragdoll, posed, alpha, allocator)
	}
	o.state = .Posed
	o.posed = posed
	o.models = model_matrices(posed.joints, posed.locals, allocator)
	o.current = current^
	o.shown, _ = ecs.presented_at(w, entity, alpha)
	return
}

// bind gives what an attach's joint name found in its owner's skin, and finds it again only when the name or the key
// of the graph and skin changed, writing the binding. A name that the skin does not have, and a parent without an
// Animator, are logged when the binding changes to them, so once. unowned is Joint_Unowned for an entity without an
// owner, and nil otherwise.
@(private = "file")
bind :: proc(
	w: ^ecs.World,
	entity: ecs.Entity,
	at: ^Joint_Attach,
	key: u64,
	unowned: Joint_Result,
	owner: Owner,
) -> Joint_Result {
	if b, bound := at.binding.?; bound && b.name == at.joint && b.key == key {
		return b.result
	}
	result := unowned
	name := ecs.short_text_string(&at.joint)
	if result == nil {
		index := -1
		if name != "" {
			index = joint_named(owner.posed.skin_data, owner.posed.joints, name)
		}
		if index >= 0 {
			result = Joint_Found{u16(index)}
		} else {
			result = Joint_Unknown{}
		}
	}
	switch _ in result {
	case Joint_Found:
	case Joint_Unknown:
		log.warnf(
			"anim: the Joint_Attach of entity %x names the joint %q, which its parent's skin does not have",
			u64(entity),
			name,
		)
	case Joint_Unowned:
		log.warnf(
			"anim: entity %x has a Joint_Attach, but its parent has no Animator",
			u64(entity),
		)
	}
	ecs.get_write(w, entity, Joint_Attach).binding = Joint_Binding{at.joint, key, result}
	return result
}

// attached_local is the Local_Transform that puts an entity on a joint of its owner's pose: the joint's place and turn,
// without its scale, then the attach's offset, rotation and scale in the joint's frame. When the owner is drawn
// elsewhere than its Transform, as an owner that moves in ticks and has a Previous_Transform is between two of them,
// the Local_Transform is the one that puts the entity where the drawn skin has the joint. A joint with no size, or an
// owner with none, leaves the entity without any.
@(private = "file")
attached_local :: proc(o: Owner, at: ^Joint_Attach, index: int) -> ecs.Local_Transform {
	m := o.models[index]
	if size := scale_of(m); min(size.x, size.y, size.z) < MIN_JOINT_SIZE {
		return HIDDEN
	}
	place, turn := rigid(m)
	local := ecs.Local_Transform {
		offset   = place + linalg.quaternion_mul_vector3(turn, at.offset),
		rotation = linalg.normalize(turn * at.rotation),
		scale    = at.scale,
	}
	if o.shown == o.current {
		return local
	}
	if o.current.scale.x == 0 || o.current.scale.y == 0 || o.current.scale.z == 0 {
		return HIDDEN
	}
	drawn := ecs.compose(o.shown, local)
	return local_from(o.current, drawn, drawn.scale / o.current.scale)
}

// A joint whose axes are shorter than this, in the model's space, has no size: a clip can scale a joint to 0 to hide
// what is on it.
@(private = "file")
MIN_JOINT_SIZE :: 1e-6
