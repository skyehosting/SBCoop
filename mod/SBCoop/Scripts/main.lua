-- SBCoop: see your friends in Stellar Blade. Player replication only: every player keeps their own
-- single-player world; others appear as collision-free puppets with their outfit, weapon and
-- every animation, on the same level. Commands: open the console (F10 or ~) and type coop_help.
local MOD_VERSION = "1.3.1"

local scriptDir = (debug.getinfo(1, "S").source:sub(2):match("(.*[\\/])")) or "./"
-- UE4SS reports the folder as "scripts" (lowercase): match it in any case.
local modDir = scriptDir:gsub("[\\/][Ss][Cc][Rr][Ii][Pp][Tt][Ss][\\/]$", "\\")
package.path = scriptDir .. "?.lua;" .. package.path

local CodeText = require("CodeText")
local Config = require("Config")
local Log = require("Log")
local NativeLibrary = require("NativeLibrary")
local NetLink = require("NetLink")
local PoseLink = require("PoseLink")

-- UE4SS.log never gets a full invite or reply code (SBJ1-...-XXXX) nor a full IP address (a.b.x.x).
local log = Log.new("[SBCoop] ", print, Config.Debug, CodeText.forLog)

local api, nativeError = NativeLibrary.load(modDir .. "Native/SBCoopNet.dll")
if not api then
    log:warn("SBCoop is disabled: %s", tostring(nativeError))
    return
end

math.randomseed(os.time())
-- Not UE4SS's UEHelpers: its GetPlayerController asks a kept controller IsValid() at every call, which reads freed
-- memory after a level change (PlayerLookup finds the player instead).
require("Bootstrap").start({
    FName = FName,
    EFindName = EFindName,
    StaticFindObject = StaticFindObject,
    LoadAsset = LoadAsset,
    FindAllOf = FindAllOf,
    RegisterConsoleCommandGlobalHandler = RegisterConsoleCommandGlobalHandler,
    LoopAsync = LoopAsync,
    ExecuteInGameThread = ExecuteInGameThread,
    RegisterHook = RegisterHook,
    UnregisterHook = UnregisterHook,
    RegisterKeyBind = RegisterKeyBind, -- 1.2.27: coop_enemykey (KeyBinds: the callback only notes the press)
    Key = Key,
    getenv = os.getenv,
    io = io,
    os = os,
}, NetLink.new(api), PoseLink.new(api), Config, log, modDir, MOD_VERSION)

log:info("SBCoop %s loaded (%s). Open the console and type coop_help.", MOD_VERSION, api.SBNet_Version())
