--!strict
-- Walks its fox back and forth by its animation graph's speed (see docs/animation/design.md#scripts). Its speed rises
-- from standing to a run and falls back over each cycle, and the graph blends the fox's walk and run by it; halfway up,
-- it pulls the look trigger, and the fox stops to look about. While it walks or runs, it turns up the graph's head
-- layer, so the fox looks about with its head as its legs walk; standing, the whole fox looks about, and the layer goes
-- down. The graph only reports what it did: this behaviour moves the fox, and logs the graph's events, its footsteps and
-- its states' entries and exits.
--
-- It also gives the fox a ragdoll (see docs/physics/design.md#ragdolls), whose bodies follow its bones while it walks.
-- R knocks it over: the ragdoll simulates, and a knock to its chest the tick after topples it onto the floor. After a
-- few seconds, or on R again, the pose blends from where it lies back to the animation, and it walks on from there.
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
	-- Seconds it lies as a ragdoll before it gets up, and the seconds that getting up blends over.
	lie = Field.number(3),
	get_up = Field.number(0.8),
	-- The knock to its chest, in newton seconds: sideways, and up.
	knock = Field.number(6),
	knock_up = Field.number(4),
})

-- The ragdoll: the hip, the spine, the neck and the head, two parts of the tail, and two of each leg, on the physics
-- layer that ignores itself (see project.settings), so the parts that meet at the hip and the chest do not push each
-- other apart. Each capsule runs to the bone's child joint.
local RAGDOLL = {
	{ joint = "b_Hip_01", radius = 0.07 },
	{ joint = "b_Spine01_02", radius = 0.08 },
	{ joint = "b_Spine02_03", radius = 0.08 },
	{ joint = "b_Neck_04", radius = 0.05 },
	{ joint = "b_Head_05", radius = 0.08 },
	{ joint = "b_Tail01_012", radius = 0.04 },
	{ joint = "b_Tail02_013", radius = 0.05 },
	{ joint = "b_LeftUpperArm_09", radius = 0.035 },
	{ joint = "b_LeftForeArm_010", radius = 0.03 },
	{ joint = "b_RightUpperArm_06", radius = 0.035 },
	{ joint = "b_RightForeArm_07", radius = 0.03 },
	{ joint = "b_LeftLeg01_015", radius = 0.04 },
	{ joint = "b_LeftLeg02_016", radius = 0.03 },
	{ joint = "b_RightLeg01_019", radius = 0.04 },
	{ joint = "b_RightLeg02_020", radius = 0.03 },
}

function FoxWalker:start()
	self.home = self.entity.transform.position
	self.facing = self.entity.transform.rotation
	self.built = false
	self.toggle = false
	self.knocked = false
	self.lying = 0
	self.clock = 0
	self.walked = 0
	self.logged = 0
	self.looked = false
	self.gaze = 0
end

function FoxWalker:update(dt: number)
	if not Ui.wants_input() and Input.was_pressed(Key.R) then
		self.toggle = true
	end
end

-- ragdoll builds the ragdoll once the graph has loaded, knocks the fox over on R and gets it up again, and is whether
-- the ragdoll has the fox, so that it does not walk.
function FoxWalker:ragdoll(dt: number): boolean
	if not self.built then
		self.built = Ragdoll.build(self.entity, RAGDOLL, "Ragdoll")
		return false
	end
	local toggle = self.toggle
	self.toggle = false
	local state = Ragdoll.state(self.entity)
	if state == "animated" then
		if toggle then
			Ragdoll.simulate(self.entity)
			-- It gets up standing, and starts its cycle again from there.
			Animation.set_float(self.entity, "speed", 0)
			self.clock = 0
			self.knocked = false
			self.lying = 0
			return true
		end
		return false
	elseif state == "simulated" then
		-- The parts are dynamic from the tick after simulate, so the knock waits a tick.
		if not self.knocked then
			self.knocked = true
			local chest = Ragdoll.part(self.entity, "b_Spine02_03")
			if chest then
				local right = self.entity.transform.right
				Physics.add_impulse(chest, right * self.knock + vector.create(0, self.knock_up, 0))
			end
		end
		self.lying += dt
		if toggle or self.lying > self.lie then
			Ragdoll.blend(self.entity, self.get_up)
		end
	end
	return true
end

function FoxWalker:fixed_update(dt: number)
	if self:ragdoll(dt) then
		return
	end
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
			self.entity:teleport(self.home, self.facing)
		end
	end
end

function FoxWalker:on_animation_event(name: string, side: string?)
	self.logged += 1
	if self.logged <= self.limit then
		Debug.log("fox", name, side or "", "in", Animation.state(self.entity) or "")
	end
end

return FoxWalker
