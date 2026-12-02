-- When RelayConnection dials one target again and what the player hears (moved out of
-- RelayConnection.lua unchanged in 1.2.0). Normal targets retry every 5 s and say each new error once
-- (the 1.1.0 behaviour). Auto targets say their first failure only, remind once a minute in, then
-- retry every 15 s, and give up after giveUpMs without a welcome.
local RetryPlan = {}
RetryPlan.__index = RetryPlan

RetryPlan.RETRY_MS = 5000
RetryPlan.RECONNECT_MS = 1000     -- the first redial after a drop from online
RetryPlan.AUTO_PATIENCE_MS = 60000 -- an auto target silent this long: say so once, then retry slower
RetryPlan.AUTO_RETRY_MS = 15000

---@param auto boolean     dialed by auto-connect
---@param giveUpMs number  how long an auto target keeps trying without a welcome
function RetryPlan.new(auto, giveUpMs)
    return setmetatable({ auto = auto, _giveUpMs = giveUpMs, _since = nil, _lastKey = nil, _failed = false,
        _reminded = false }, RetryPlan)
end

-- A run of attempts starts: a new dial, a redial, or a drop from online.
function RetryPlan:begin(now)
    self._since, self._failed, self._reminded = now, false, false
end

-- Welcomed: the run is over.
function RetryPlan:welcomed()
    self._since, self._lastKey, self._failed, self._reminded = nil, nil, false, false
end

-- Records a failure (key: the error); true when the player should hear about it.
function RetryPlan:isNews(key)
    local news
    if self.auto then news = not self._failed else news = key ~= self._lastKey end
    self._failed, self._lastKey = true, key
    return news
end

function RetryPlan:delay(now, wasOnline)
    if wasOnline then return RetryPlan.RECONNECT_MS end
    if self.auto and self._since and now - self._since >= RetryPlan.AUTO_PATIENCE_MS then return RetryPlan.AUTO_RETRY_MS end
    return RetryPlan.RETRY_MS
end

-- nil, "remind" (once, a minute in) or "give up". Auto targets in a run only.
function RetryPlan:milestone(now)
    if not self.auto or not self._since then return nil end
    local waited = now - self._since
    if waited >= self._giveUpMs then return "give up" end
    if waited >= RetryPlan.AUTO_PATIENCE_MS and not self._reminded then
        self._reminded = true
        return "remind"
    end
    return nil
end

return RetryPlan
