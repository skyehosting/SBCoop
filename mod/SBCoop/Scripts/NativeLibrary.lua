-- Loads SBCoopNet.dll. Its luaopen function registers the SBNet_* and SBPose_* globals, which
-- NetLink (networking) and PoseLink (pose transfer) wrap.
local NativeLibrary = {}

-- Returns the table holding the registered functions (the globals), or nil and the reason.
function NativeLibrary.load(dllPath, globals)
    local loader, err = package.loadlib(dllPath, "luaopen_SBCoopNet")
    if not loader then return nil, "cannot load " .. dllPath .. ": " .. tostring(err) end
    local ok, failure = pcall(loader)
    if not ok then return nil, "SBCoopNet init failed: " .. tostring(failure) end
    globals = globals or _G
    if type(globals.SBNet_Version) ~= "function" or type(globals.SBPose_Apply) ~= "function" then
        return nil, "SBCoopNet did not register its functions"
    end
    return globals
end

return NativeLibrary
