-- Discord: @miranha0 | Roblox: HOMEMARANHA06
--!strict
----------------------------------------
-- Roblox Services
local PathfindingService = game:GetService("PathfindingService")

----------------------------------------
-- Settings

-- Wall Avoidance
local WALL_CLEARANCE = 6 -- how far from walls waypoints try to stay
local MAX_PUSH = 6 -- max distance a waypoint can be changed away from a wall
local RAY_COUNT = 16 -- number of rays cast around a waypoint to detect walls
local RAY_HEIGHT = 2 -- height above the waypoint where the rays start

-- Pathfinding
local REPATH_DISTANCE = 4 -- base distance the target must move before the path is recalculated
local REPATH_SPEED_FACTOR = 0.1 -- extra repath distance per unit of WalkSpeed (fewer repaths when fast)
local REPATH_COOLDOWN = 0.35 -- minimum time (seconds) between repaths

local WAYPOINT_TIMEOUT = 1.25 -- max seconds to reach a waypoint before giving up
local WAYPOINT_REACH_DISTANCE = 2.5 -- minimum horizontal distance that counts as "reached"
local REACH_SPEED_FACTOR = 0.12 -- reach radius grows with speed (50 speed => 6 studs)
local PASS_TOLERANCE = 1.5 -- how far the monster must move away from a waypoint to count as "reached"

-- Patrol
local PATROL_WAIT = 1 -- seconds the monster waits at each patrol point

-- Speed
local PATROL_SPEED = 15 -- walk speed while patrolling
local HUNT_START_SPEED = 20 -- walk speed when a hunt begins
local HUNT_MAX_SPEED = 50 -- walk speed limit while hunting
local HUNT_ACCELERATION = 1 -- studs/s gained per second while hunting

-- Debug
local ShowPath = true -- draw the current path waypoints in the workspace

local Monster = script.Parent
local MonsterHumanoid = Monster:WaitForChild("Humanoid")
local MonsterHRP = Monster:WaitForChild("HumanoidRootPart")
local TargetValue = Monster:WaitForChild("TargetBasePart") :: ObjectValue 
MonsterHumanoid.WalkSpeed = PATROL_SPEED
-- Roblox auto-assigns network ownership to the nearest player, which makes the monster stutter and desync
-- from the server pathfinding. nil keeps it on the server.
MonsterHRP:SetNetworkOwner(nil)

-- Path Visualization
local VisualFolder = Instance.new("Folder")
VisualFolder.Name = "PathVisualization"
VisualFolder.Parent = workspace

-- Patrol Points
local PatrolPoints: { BasePart } = {}
for _, point in workspace:WaitForChild("PatrolPoints"):GetChildren() do
	if point:IsA("BasePart") then -- ignore non-part children (folders, scripts) so .Position never errors
		table.insert(PatrolPoints, point)
	end
end

local PatrolIndex = 1

-- Path Params
local PathParams = {
	AgentRadius = (math.max(MonsterHRP.Size.X, MonsterHRP.Size.Z) / 2) + 1.5,
	AgentHeight = MonsterHRP.Size.Y,
	AgentCanJump = false,
	WaypointSpacing = 8,
}

-- Ray Params
local RayParams = RaycastParams.new()
RayParams.FilterType = Enum.RaycastFilterType.Exclude
RayParams.RespectCanCollide = true -- rays pass through CanCollide = false parts (triggers, invisible zones)

-- Precomputed so sin/cos isnt redone on every PushAwayFromWalls call
local RayDirections = {}
for i = 0, RAY_COUNT - 1 do
	local angle = (i / RAY_COUNT) * math.pi * 2
	RayDirections[i + 1] = Vector3.new(math.cos(angle), 0, math.sin(angle)) * WALL_CLEARANCE
end

local PathStartTime = 0
local Destination: BasePart

--------------------------------------------------------
-- Local Helper Functions
-- Horizontal only, so height differences (stairs, jumping players) dont affect "reached" or "moved" checks
local function GetHorizontalDistance(a: Vector3, b: Vector3)
	return (Vector3.new(a.X, 0, a.Z) - Vector3.new(b.X, 0, b.Z)).Magnitude
end
-- The "reached" radius grows with WalkSpeed: a fast monster slides in turns
local function GetReachDistance()
	return math.max(WAYPOINT_REACH_DISTANCE, MonsterHumanoid.WalkSpeed * REACH_SPEED_FACTOR)
end
-- Gets the target BasePart, either from a Player Character or directly from the target
local function GetDestination(): BasePart?
	local value = TargetValue.Value
	if not value then return nil end

	-- Player is checked first, a Player is not a BasePart, and its Character can be nil while respawning
	-- Returning nil in that case makes the monster go back to patrol instead of erroring
	if value:IsA("Player") then
		local char = value.Character
		return char and (char:FindFirstChild("HumanoidRootPart") :: BasePart?)
	end

	if value:IsA("BasePart") then
		return value
	end

	return nil
end
-- Target if there is one, otherwise the current patrol point
local function GetCurrentDestination(): BasePart?
	return GetDestination() or PatrolPoints[PatrolIndex]
end
local function ShouldRecalculatePath(lastPosition)
	-- Compared by reference: a respawned player has a new HumanoidRootPart
	-- It skips the cooldown on purpose, a different target must be reacted to immediately
	if GetCurrentDestination() ~= Destination then return true end
	if os.clock() - PathStartTime < REPATH_COOLDOWN then return false end
	-- The threshold scales with speed so a zig-zag target doesnt make a fast monster
	-- throw away its path constantly
	local threshold = REPATH_DISTANCE + MonsterHumanoid.WalkSpeed * REPATH_SPEED_FACTOR
	return GetHorizontalDistance(lastPosition, Destination.Position) >= threshold
end
--------------------------------------------------------
-- Local Functions
local function DrawWaypoints(positions)
	if not ShowPath then return end

	VisualFolder:ClearAllChildren()

	for index, position in positions do
		local point = Instance.new("Part")
		point.Name = "Waypoint_" .. index
		point.Shape = Enum.PartType.Ball
		point.Size = Vector3.one * 0.7
		point.Position = position
		point.Anchored = true
		point.CanCollide = false
		point.CanQuery = false
		point.CanTouch = false
		point.Material = Enum.Material.Neon
		point.Color = Color3.fromRGB(0, 255, 0)
		point.Parent = VisualFolder
	end
end
local function NextPatrolPoint()
	if #PatrolPoints > 0 then 
		PatrolIndex = PatrolIndex % #PatrolPoints + 1
	end
end
-- Only runs while patrolling, waits at the point, then moves to the next one
local function CheckPatrolArrival()
	if GetDestination() then return end
	if GetHorizontalDistance(MonsterHRP.Position, Destination.Position) > WAYPOINT_REACH_DISTANCE then return end

	local waitStart = os.clock()
	while os.clock() - waitStart < PATROL_WAIT do
		if GetDestination() then return end -- a target appeared while waiting, stop waiting and let the hunt start
		task.wait()
	end

	NextPatrolPoint()
end
-- Changes a position away from nearby walls using rays around it
local function PushAwayFromWalls(position: Vector3)
	-- Rays start at RAY_HEIGHT so they hit walls instead of floor
	local origin = position + Vector3.yAxis * RAY_HEIGHT
	local push = Vector3.zero

	for _, direction in RayDirections do
		local result = workspace:Raycast(origin, direction, RayParams)

		if result then
			-- The closer the wall, the stronger the push
			local penetration = WALL_CLEARANCE - (result.Position - origin).Magnitude
			local normal = Vector3.new(result.Normal.X, 0, result.Normal.Z)
			-- A near-zero normal (ray hit a floor or ceiling) cant be normalized, so .Unit would give NaN
			if normal.Magnitude > 0.01 then
				push += normal.Unit * penetration
			end
		end
	end

	-- Limit the push so a waypoint in a narrow spot isnt thrown far from real path
	if push.Magnitude > MAX_PUSH then
		push = push.Unit * MAX_PUSH
	end

	return position + Vector3.new(push.X, 0, push.Z)
end

-- Returns pushed waypoint only if the change is safe (no wall in betwee)
local function GetSafeWaypoint(waypoint: PathWaypoint)
	local original = waypoint.Position

	local adjusted = PushAwayFromWalls(original)
	if (adjusted - original).Magnitude < 0.1 then return original end -- nothing to push, skip extra raycasts

	-- If a wall lies between the original and the pushed position, the push would move the waypoint
	-- into another corridor, so keep the original
	local from = original + Vector3.yAxis * RAY_HEIGHT
	local to = adjusted + Vector3.yAxis * RAY_HEIGHT
	if workspace:Raycast(from, to - from, RayParams) then return original end

	-- Make sure the pushed position still has floor under it (no ledges or holes)
	local ground = workspace:Raycast(adjusted + Vector3.yAxis * 3, Vector3.new(0, -8, 0), RayParams)
	if not ground then return original end

	-- Keep the original Y, pathfinding already computed correct height for this waypoint
	return Vector3.new(adjusted.X, original.Y, adjusted.Z)
end
-- Skips nearby waypoints so the monster doesnt move toward points it has reached
local function GetStartIndex(points)
	local reach = GetReachDistance()

	-- Starts from waypoint 2 because waypoint 1 represents the monster starting position
	for i = 2, #points - 1 do
		local distance = GetHorizontalDistance(MonsterHRP.Position, points[i])

		-- Skip waypoints within the monster current reach distance
		-- Returns the first waypoint that is still far enough to require movement
		if distance > reach then return i end
	end

	-- If all intermediate waypoints are within reach, move directly to the final waypoint
	return #points
end
-- Moves the monster toward a waypoint and check its progress
local function WalkTo(targetPos: Vector3, pathDestination: Vector3): boolean
	MonsterHumanoid:MoveTo(targetPos)

	local startTime = os.clock()
	local bestDistance = math.huge

	local flat = Vector3.new(1, 0, 1)
	local direction = (targetPos - MonsterHRP.Position) * flat

	-- Store the initial movement direction for overshoot detection
	if direction.Magnitude > 0.01 then
		direction = direction.Unit
	end

	while os.clock() - startTime < WAYPOINT_TIMEOUT do
		local pos = MonsterHRP.Position
		local distance = GetHorizontalDistance(pos, targetPos)
		local reach = GetReachDistance()

		-- Consider the waypoint reached when the monster enters its current reach radius
		if distance <= reach then return true end

		-- Detect when the monster has moved past the waypoint along its initial movement direction
		local passedDistance = ((pos - targetPos) * flat):Dot(direction)
		if passedDistance > PASS_TOLERANCE then return true end

		-- Track the closest distance reached to check movement progress
		if distance < bestDistance then
			bestDistance = distance
		end

		-- Stop following the current waypoint if the destination has moved enough to require a new path
		if ShouldRecalculatePath(pathDestination) then
			return false
		end

		task.wait()
	end

	return false
end

--------------------------------------------------------
-- Main Loop
-- Speed loop: increases gradually while hunting, resets only when the target is cleared (back to patrol)
-- It runs in its own thread because the main loop spends most of its time blocked inside waits
task.spawn(function()
	local hunting = false -- tracks the state so switching targets mid-hunt doesnt reset the speed

	while MonsterHRP.Parent do -- stops by itself when the monster is destroyed
		local dt = task.wait(0.1) -- task.wait returns the real time waited, so the increase stays accurate

		-- Checks TargetValue instead of the character, so respawning targets dont stops the hunt
		if TargetValue.Value then
			local speed = hunting and MonsterHumanoid.WalkSpeed + HUNT_ACCELERATION * dt or HUNT_START_SPEED
			MonsterHumanoid.WalkSpeed = math.min(speed, HUNT_MAX_SPEED)
			hunting = true
		elseif hunting then
			hunting = false
			MonsterHumanoid.WalkSpeed = PATROL_SPEED
		end
	end
end)

while true do
	local Target = GetCurrentDestination()

	-- Only happens with no target and no patrol points
	if not Target then
		VisualFolder:ClearAllChildren()
		task.wait(0.2)
		continue
	end

	Destination = Target

	-- Ignore the target character (or just the part) so raycasts dont hit the target itself.
	local model = Target.Parent
	local ignore = (model and model:FindFirstChildOfClass("Humanoid")) and model or Target
	RayParams.FilterDescendantsInstances = { Monster, ignore, VisualFolder }
	
	-- Keep moving toward the target while the path computes. Without this, the previous MoveTo
	-- (an old waypoint) stays active and a fast monster overshoots it and circles around it.
	MonsterHumanoid:MoveTo(Destination.Position)

	local path = PathfindingService:CreatePath(PathParams)
	-- This yields, so the target can change while it computes
	path:ComputeAsync(MonsterHRP.Position, Destination.Position)

	if path.Status ~= Enum.PathStatus.Success then
		if GetDestination() then
			-- Never leave the monster frozen on an old waypoint while hunting: chase directly and retry soon
			MonsterHumanoid:MoveTo(Destination.Position)
		else
			NextPatrolPoint() -- skip unreachable patrol points
		end
		task.wait(0.2) 
		continue
	end

	local waypoints = path:GetWaypoints()
	local safeWaypoints = {}
	for i, waypoint in waypoints do
		-- The last waypoint is never pushed so the monster ends exactly on the target
		safeWaypoints[i] = i == #waypoints and waypoint.Position or GetSafeWaypoint(waypoint)
	end

	DrawWaypoints(safeWaypoints)

	-- Snapshot of where the target was when this path was made, used to know when it has moved too far
	local pathDestination = Destination.Position
	PathStartTime = os.clock()

	for i = GetStartIndex(safeWaypoints), #safeWaypoints do
		if ShouldRecalculatePath(pathDestination) then break end
		if not WalkTo(safeWaypoints[i], pathDestination) then break end
	end

	-- Runs after the walk so the patrol only advances once the monster actually arrived
	CheckPatrolArrival()
end