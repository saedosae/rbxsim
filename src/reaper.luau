--!nonstrict
-- Started by the CLI supervisor (src/cli.luau) with a pipe that closes when the supervisor dies.
-- Ends the simulation child it left behind: a script stuck in a loop would otherwise use a core forever.
-- The child is found by the unique tag on its command line, because Lune exposes no process id.
local process = require("@lune/process")
local tag = string.match(require("@lune/stdio").readToEnd(), "rbxsim%-run%-[%d%-]+")
if not tag then
	return
end
if process.os == "windows" then
	process.exec("powershell", { "-NoProfile", "-Command",
		"Get-CimInstance Win32_Process -Filter \"Name<>'powershell.exe' and CommandLine like '%" .. tag .. "%'\""
			.. " | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }" })
else
	process.exec("pkill", { "-KILL", "-f", tag })
end
local fs = require("@lune/fs")
local temp = process.env.TEMP or process.env.TMP or (if process.os == "windows" then "." else "/tmp")
pcall(fs.removeDir, temp .. "/rbxsim-runs/" .. tag)
pcall(fs.removeFile, temp .. "/rbxsim-runs/" .. tag .. ".done")
