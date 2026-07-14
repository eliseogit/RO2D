-- Bootstraps one FP render worker inside its Actor (parallel Luau).
-- This TEMPLATE copy under PlayerScripts idles forever: ParallelSurfaces / ParallelWalls
-- clone the Actor, set the BandIndex (+ Role) attributes and Container ObjectValue BEFORE
-- parenting the clone, and only configured clones run a worker. The Role attribute picks
-- the module: "walls" boots the vertical wall/sprite strip renderer, anything else the
-- horizontal floor/ceiling band renderer. All rendering logic lives in the shared modules;
-- this script only boots one in the Actor's VM.
local actor = script:GetActor()
if actor and actor:GetAttribute("BandIndex") ~= nil then
	local RS = game:GetService("ReplicatedStorage")
	local core = RS:WaitForChild("Shared"):WaitForChild("TDFrame"):WaitForChild("Core")
	local role = actor:GetAttribute("Role")
	if role == "walls" then
		require(core:WaitForChild("WallStripWorker")).Run(actor)
	elseif role == "overlay" then
		require(core:WaitForChild("OverlayBandWorker")).Run(actor)
	else
		require(core:WaitForChild("SurfaceBandWorker")).Run(actor)
	end
end
