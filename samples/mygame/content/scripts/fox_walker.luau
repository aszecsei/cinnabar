--!strict
-- Walks its fox back and forth by its animation graph's speed (see docs/animation/design.md#scripts). Its speed rises
-- from standing to a run and falls back over each cycle, and the graph blends the fox's walk and run by it; halfway up,
-- it pulls the look trigger, and the fox stops to look about. While it walks or runs, it turns up the graph's head
-- layer, so the fox looks about with its head as its legs walk; standing, the whole fox looks about, and the layer goes
-- down. The graph only reports what it did: this behaviour moves the fox, and logs the graph's events, its footsteps and
-- its states' entries and exits.
--
-- It keeps the fox on the ground and gives the graph's inverse kinematics its goals (see
-- docs/animation/design.md#inverse-kinematics). Each tick, a ray down from above the fox puts it at the ground's
-- height, and a ray under each paw gives that foot's goal the ground there, where it hits and the way that it faces. A
-- foot over no ground lets go of its goal. While it stands, the fox turns its neck and head to the camera, as the head
-- layer goes down; while it walks, it lets go, and the head layer looks about.
local FoxWalker = Behaviour.define("FoxWalker", {
	-- Meters a second at the top of a cycle, which the graph reaches its run at.
	top_speed = Field.number(3),
	-- Seconds of one cycle, from standing to the top speed and back.
	cycle = Field.number(12),
	-- Meters it walks from its start before it goes back there.
	distance = Field.number(8),
	-- How many events it logs, so the log does not fill.
	limit = Field.number(24),
	-- How fast the head layer's weight moves, from 0 to 1, a second.
	gaze_rate = Field.number(2),
	-- The name of the entity that the fox looks at while it stands.
	look_at = Field.string("Camera"),
})

-- Where each paw is on the ground, from the fox's position: meters along its right and along its forward.
local FEET = {
	{ goal = "hind_left", right = -0.07, forward = -0.33 },
	{ goal = "hind_right", right = 0.07, forward = -0.33 },
	{ goal = "front_left", right = -0.07, forward = 0.18 },
	{ goal = "front_right", right = 0.07, forward = 0.18 },
}
-- A ray starts this far above the fox and goes down twice as far, so it finds ground a slope's height above or below.
local ABOVE = vector.create(0, 0.5, 0)
local DOWN = vector.create(0, -1, 0)

function FoxWalker:start()
	self.home = self.entity.transform.position
	self.clock = 0
	self.walked = 0
	self.logged = 0
	self.looked = false
	self.gaze = 0
end

function FoxWalker:fixed_update(dt: number)
	self.clock += dt
	local phase = (self.clock % self.cycle) / self.cycle
	if phase < 0.1 then
		self.looked = false
	end
	local speed = self.top_speed * 0.5 * (1 - math.cos(phase * 2 * math.pi))
	Animation.set_float(self.entity, "speed", speed)
	if not self.looked and phase > 0.25 then
		self.looked = true
		Animation.trigger(self.entity, "look")
	end
	local moving = Animation.state(self.entity) == "move"
	local turn = self.gaze_rate * dt
	self.gaze = math.clamp(self.gaze + (if moving then turn else -turn), 0, 1)
	Animation.set_layer_weight(self.entity, "head", self.gaze)
	-- It moves only while the graph walks or runs: standing and looking about, it stays where it is.
	if moving then
		local step = speed * dt
		self.entity:move(self.entity.transform.forward * step)
		self.walked += step
		if self.walked > self.distance then
			self.walked = 0
			self.entity:teleport(self.home)
		end
	end
	self:stand()
	self:look(1 - self.gaze)
end

-- Puts the fox at the height of the ground under it, and each foot's goal on the ground under its paw. move and
-- teleport change the Transform at once, so the goals, which the fox's Transform takes to its model space, are where
-- the fox is now.
function FoxWalker:stand()
	local transform = self.entity.transform
	local ground = Physics.raycast(transform.position + ABOVE, DOWN, 2 * ABOVE.y)
	if ground then
		self.entity:move(vector.create(0, (ground.position - transform.position).y, 0))
	end
	for _, foot in FEET do
		local paw = transform.position + transform.right * foot.right + transform.forward * foot.forward + ABOVE
		local hit = Physics.raycast(paw, DOWN, 2 * ABOVE.y)
		if hit then
			Animation.set_ik_target(self.entity, foot.goal, hit.position, hit.normal)
		end
		Animation.set_ik_weight(self.entity, foot.goal, if hit then 1 else 0)
	end
end

-- Turns the fox's neck and head toward the entity that it looks at: the head by weight, and the neck by half of it.
function FoxWalker:look(weight: number)
	local target = World.find(self.look_at)
	local transform = if target then target.transform else nil
	if transform then
		Animation.set_ik_target(self.entity, "neck", transform.position)
		Animation.set_ik_target(self.entity, "head", transform.position)
	else
		weight = 0
	end
	Animation.set_ik_weight(self.entity, "neck", weight * 0.5)
	Animation.set_ik_weight(self.entity, "head", weight)
end

-- A cutscene that possesses the fox stops this behaviour, and moves the fox on its own path: the feet and the head let
-- go, so the goals of where the fox stood do not move with it.
function FoxWalker:on_disable()
	if not self.entity:is_alive() then
		return
	end
	for _, foot in FEET do
		Animation.set_ik_weight(self.entity, foot.goal, 0)
	end
	Animation.set_ik_weight(self.entity, "neck", 0)
	Animation.set_ik_weight(self.entity, "head", 0)
end

function FoxWalker:on_animation_event(name: string, side: string?)
	self.logged += 1
	if self.logged <= self.limit then
		Debug.log("fox", name, side or "", "in", Animation.state(self.entity) or "")
	end
end

return FoxWalker
