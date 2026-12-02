--[[
	Opens the syntax highlighting preset viewer when the test place runs in
	Play mode. The viewer itself lives in ReplicatedStorage.ScriptViewer so
	the test suite can mount it too.
]]

const Players = game:GetService("Players")
const ReplicatedStorage = game:GetService("ReplicatedStorage")

const ScriptViewer = require(ReplicatedStorage:WaitForChild("ScriptViewer"))

const screenGui = Instance.new("ScreenGui")
screenGui.Name = "ScriptViewer"
-- The viewer opens once per session, so it must survive respawns.
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")

ScriptViewer.mount(screenGui)
