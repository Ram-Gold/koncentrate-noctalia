--!nonstrict
-- Shared constants, color helpers, time/deadline formatters, and task-tree utilities
-- for Koncentrate (1:1 port of the KDE Plasma 6 Koncentrate widget).

local M = {}

M.PLUGIN_ID = "ram-gold/koncentrate"
M.PANEL_ID = "ram-gold/koncentrate:panel"

M.STATE_TIMER = "koncentrate.timer"
M.STATE_TASKS = "koncentrate.tasks"
M.STATE_CMD = "koncentrate.cmd"
M.STATE_PANEL_INTENT = "koncentrate.panel_intent"

-- Exact 12 color tags from Plasma Koncentrate (Default + 11 palette colors).
-- Plasma stored "#40RRGGBB" for translucent tint and replaced "#40" -> "#ff" for solid accent.
-- Noctalia UiColor uses "#RRGGBB/alpha" (or solid "#RRGGBB"), so we store both cleanly.
M.COLORS = {
    { id = "",       labelKey = "colors.default", hex = ""        },
    { id = "red",    labelKey = "colors.red",     hex = "#ff6b6b" },
    { id = "green",  labelKey = "colors.green",   hex = "#51cf66" },
    { id = "blue",   labelKey = "colors.blue",    hex = "#339af0" },
    { id = "yellow", labelKey = "colors.yellow",  hex = "#fcc419" },
    { id = "purple", labelKey = "colors.purple",  hex = "#ae3ec9" },
    { id = "orange", labelKey = "colors.orange",  hex = "#f76707" },
    { id = "teal",   labelKey = "colors.teal",    hex = "#08979c" },
    { id = "pink",   labelKey = "colors.pink",    hex = "#d6336c" },
    { id = "indigo", labelKey = "colors.indigo",  hex = "#4263eb" },
    { id = "brown",  labelKey = "colors.brown",   hex = "#8d6e63" },
    { id = "gray",   labelKey = "colors.gray",    hex = "#495057" },
}

local COLOR_HEX_BY_ID = {}
for _, entry in ipairs(M.COLORS) do
    if entry.id ~= "" then
        COLOR_HEX_BY_ID[entry.id] = entry.hex
    end
end

-- Normalize either a color id ("red"), a Noctalia hex ("#ff6b6b"), or a legacy Plasma
-- "#40ff6b6b" string into a 6-digit "#rrggbb" hex string (or "" for default).
function M.resolveColorHex(raw: string?): string
    if type(raw) ~= "string" or raw == "" then
        return ""
    end
    if COLOR_HEX_BY_ID[raw] then
        return COLOR_HEX_BY_ID[raw]
    end
    if string.sub(raw, 1, 1) == "#" then
        if #raw == 9 then
            -- Legacy Plasma #AARRGGBB -> #RRGGBB
            return "#" .. string.sub(raw, 4, 9)
        elseif #raw == 7 then
            return raw
        end
    end
    return ""
end

function M.colorIdFromHex(raw: string?): string
    local hex = string.lower(M.resolveColorHex(raw))
    if hex == "" then
        return ""
    end
    for _, entry in ipairs(M.COLORS) do
        if entry.hex ~= "" and string.lower(entry.hex) == hex then
            return entry.id
        end
    end
    return ""
end

-- Phase color roles matching Koncentrate's semantic colors:
--   Focus (Pomodoro) -> error / on_error     (Plasma negativeTextColor)
--   Short Break      -> primary / on_primary (Plasma positiveTextColor)
--   Long Break       -> secondary / on_secondary (Plasma neutralTextColor)
function M.isBreak(stateVal: number): boolean
    return (stateVal % 2) == 0
end

function M.isLongBreak(stateVal: number, numberOfSessions: number): boolean
    return stateVal == (numberOfSessions * 2)
end

function M.phaseColors(stateVal: number, numberOfSessions: number): (string, string)
    if M.isLongBreak(stateVal, numberOfSessions) then
        return "secondary", "on_secondary"
    elseif M.isBreak(stateVal) then
        return "primary", "on_primary"
    else
        return "error", "on_error"
    end
end

function M.phaseStatusKey(stateVal: number, numberOfSessions: number): string
    if M.isLongBreak(stateVal, numberOfSessions) then
        return "timer.resting"
    elseif M.isBreak(stateVal) then
        return "timer.break"
    else
        return "timer.focusing"
    end
end

function M.formatTime(totalSeconds: number): string
    local secs = math.max(0, math.floor(totalSeconds or 0))
    local hours = math.floor(secs / 3600)
    local minutes = math.floor((secs % 3600) / 60)
    local seconds = secs % 60
    local base = string.format("%02d:%02d", minutes, seconds)
    if hours > 0 then
        return tostring(hours) .. ":" .. base
    end
    return base
end

-- Overlay each UTF-8 character with U+0336 (combining long stroke overlay)
-- because ui.label has no strikethrough prop.
function M.strike(text: string): string
    if type(text) ~= "string" or text == "" then
        return ""
    end
    if utf8.len(text) == nil then
        return text
    end
    local out = {}
    for _, code in utf8.codes(text) do
        table.insert(out, utf8.char(code))
        table.insert(out, "\u{0336}")
    end
    return table.concat(out)
end

-- Task stats helpers matching Plasma Koncentrate's getTaskStats() / getGroupStats()
function M.getTaskStats(taskTree: any): (number, number)
    if type(taskTree) ~= "table" then
        return 0, 0
    end
    local done = 0
    local total = 0
    for _, item in ipairs(taskTree) do
        if item.type == "task" then
            total += 1
            if item.done then
                done += 1
            end
        elseif item.type == "group" and type(item.children) == "table" then
            for _, child in ipairs(item.children) do
                total += 1
                if child.done then
                    done += 1
                end
            end
        end
    end
    return done, total
end

function M.getGroupStats(group: any): (number, number)
    if type(group) ~= "table" or group.type ~= "group" or type(group.children) ~= "table" then
        return 0, 0
    end
    local done = 0
    local total = #group.children
    for _, child in ipairs(group.children) do
        if child.done then
            done += 1
        end
    end
    return done, total
end

-- ── Deadline parsing & formatting (1:1 with Plasma Koncentrate) ──────────────

M.MONTH_NAMES = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
M.DAY_NAMES = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }

local function daysInMonth(year: number, month: number): number
    -- Day 0 of next month gives the last day of `month`
    local t = os.time({ year = year, month = month + 1, day = 0, hour = 12 })
    local d = os.date("*t", t)
    return d and d.day or 31
end

-- Parse stored "MM/DD HH:MM" into { month, day, hour, minute } (1-based month, or 0 if empty)
function M.parseDeadline(deadline: string?): { month: number, day: string, hour: string, minute: string }
    if type(deadline) ~= "string" or deadline == "" then
        return { month = 0, day = "", hour = "", minute = "" }
    end
    local mStr, dStr, hStr, minStr = string.match(deadline, "^(%d+)/(%d+)%s+(%d+):(%d+)$")
    if mStr then
        return {
            month = tonumber(mStr) or 0,
            day = dStr,
            hour = hStr,
            minute = minStr,
        }
    end
    local mOnly, dOnly = string.match(deadline, "^(%d+)/(%d+)$")
    if mOnly then
        return {
            month = tonumber(mOnly) or 0,
            day = dOnly,
            hour = "",
            minute = "",
        }
    end
    return { month = 0, day = "", hour = "", minute = "" }
end

-- Build normalized "MM/DD HH:MM" with exact year-rollover & day clamping from Plasma Koncentrate
function M.buildDeadline(monthNum: number, dayText: string, hourText: string, minuteText: string): string
    local dTrim = noctalia.string.trim(dayText or "")
    if (monthNum or 0) <= 0 or dTrim == "" then
        return ""
    end
    local mVal = math.max(1, math.min(12, math.floor(monthNum)))
    local dVal = tonumber(dTrim) or 0
    local hVal = tonumber(noctalia.string.trim(hourText or "")) or 0
    local minVal = tonumber(noctalia.string.trim(minuteText or "")) or 0

    local now = os.date("*t")
    local y = now.year
    if mVal < now.month then
        y += 1
    end
    local maxDays = daysInMonth(y, mVal)
    dVal = math.max(1, math.min(maxDays, math.floor(dVal)))
    hVal = math.max(0, math.min(23, math.floor(hVal)))
    minVal = math.max(0, math.min(59, math.floor(minVal)))

    return string.format("%02d/%02d %02d:%02d", mVal, dVal, hVal, minVal)
end

-- Format deadline badge identically to Plasma Koncentrate:
--   Today 〡 H:MM | Tomorrow 〡 H:MM | Mon 〡 H:MM (within 7 days) | Mon DD 〡 H:MM
function M.formatDeadlineBadge(deadline: string?): string
    if type(deadline) ~= "string" or deadline == "" then
        return ""
    end
    local parts = M.parseDeadline(deadline)
    if parts.month < 1 or parts.month > 12 or parts.day == "" then
        return deadline
    end
    local monthNum = parts.month
    local dayNum = tonumber(parts.day) or 1
    local hourNum = tonumber(parts.hour) or 0
    local minNum = tonumber(parts.minute) or 0

    local now = os.date("*t")
    local y = now.year
    if monthNum < now.month then
        y += 1
    end

    local timeDisplay = ""
    if not (hourNum == 0 and minNum == 0) then
        timeDisplay = string.format(" 〡 %d:%02d", hourNum, minNum)
    end

    local todayStart = os.time({ year = now.year, month = now.month, day = now.day, hour = 0, min = 0, sec = 0 })
    local deadlineDayStart = os.time({ year = y, month = monthNum, day = dayNum, hour = 0, min = 0, sec = 0 })
    local dayDiff = math.floor(((deadlineDayStart - todayStart) / 86400) + 0.5)

    if dayDiff == 0 then
        return noctalia.tr("deadline.today") .. timeDisplay
    elseif dayDiff == 1 then
        return noctalia.tr("deadline.tomorrow") .. timeDisplay
    elseif dayDiff > 1 and dayDiff <= 7 then
        local targetDate = os.date("*t", deadlineDayStart)
        local wday = targetDate and targetDate.wday or 1
        return (M.DAY_NAMES[wday] or "") .. timeDisplay
    end

    local monthLabel = M.MONTH_NAMES[monthNum] or tostring(monthNum)
    return string.format("%s %d%s", monthLabel, dayNum, timeDisplay)
end

-- Send a command to the service with a unique nonce so identical consecutive commands fire.
local cmdSeq = 0
function M.sendCmd(op: string, payload: { [string]: any }?)
    cmdSeq += 1
    local msg: { [string]: any } = {
        op = op,
        nonce = tostring(math.floor(noctalia.nowMs())) .. "-" .. tostring(cmdSeq),
    }
    if type(payload) == "table" then
        for k, v in pairs(payload) do
            msg[k] = v
        end
    end
    noctalia.state.set(M.STATE_CMD, msg)
end

-- Send an intent to the panel (e.g. from desktop widget to open panel and start creating/editing)
local intentSeq = 0
function M.sendPanelIntent(action: string, payload: { [string]: any }?)
    intentSeq += 1
    local msg: { [string]: any } = {
        action = action,
        nonce = tostring(math.floor(noctalia.nowMs())) .. "-" .. tostring(intentSeq),
    }
    if type(payload) == "table" then
        for k, v in pairs(payload) do
            msg[k] = v
        end
    end
    noctalia.state.set(M.STATE_PANEL_INTENT, msg)
end

return M
