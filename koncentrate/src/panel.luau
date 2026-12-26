--!nonstrict
-- Popup panel for Koncentrate.
-- Full 1:1 recreation of the KDE Plasma Koncentrate widget:
--   * Pomodoro Timer (phase pills, circle ring or progress bar, session dots, +1/reset/play/skip/-1)
--   * Grouped To-Do List with inline editing, deadlines, 12 right-click color tags,
--     drag-and-drop reordering/nesting, collapse/expand groups, and clear completed.

local common = require("./src/common.luau")
local timerUi = require("./src/timer_ui.luau")

local DRAG_TASK = "koncentrate-task"
local DRAG_GROUP = "koncentrate-group"

local timerData: any = nil
local tasksData: any = nil

-- Local inline editing state (supports editing an existing item OR creating a new task/group)
local editMode: string? = nil -- "edit" | "new_task" | "new_group"
local editTargetId: string? = nil
local editIsGroup = false
local draftName = ""
local draftMonth = 0 -- 0 = none, 1..12 = Jan..Dec
local draftDay = ""
local draftHour = ""
local draftMinute = ""

local lastIntentNonce = ""
local render: () -> ()

local function clearEdit()
    editMode = nil
    editTargetId = nil
    editIsGroup = false
    draftName = ""
    draftMonth = 0
    draftDay = ""
    draftHour = ""
    draftMinute = ""
end

local function findItemInTree(id: string): (any?, any?)
    local tree = (tasksData and tasksData.tree) or {}
    for _, item in ipairs(tree) do
        if item.id == id then
            return item, nil
        end
        if item.type == "group" and type(item.children) == "table" then
            for _, child in ipairs(item.children) do
                if child.id == id then
                    return child, item
                end
            end
        end
    end
    return nil, nil
end

local function beginEditExisting(item: any)
    editMode = "edit"
    editTargetId = item.id
    editIsGroup = (item.type == "group")
    draftName = item.taskName or ""
    if not editIsGroup then
        local parsed = common.parseDeadline(item.deadline)
        draftMonth = parsed.month
        draftDay = parsed.day
        draftHour = parsed.hour
        draftMinute = parsed.minute
    else
        draftMonth = 0
        draftDay = ""
        draftHour = ""
        draftMinute = ""
    end
    render()
end

local function beginNewTask()
    editMode = "new_task"
    editTargetId = "__new_task__"
    editIsGroup = false
    draftName = ""
    draftMonth = 0
    draftDay = ""
    draftHour = ""
    draftMinute = ""
    render()
end

local function beginNewGroup()
    editMode = "new_group"
    editTargetId = "__new_group__"
    editIsGroup = true
    draftName = ""
    draftMonth = 0
    draftDay = ""
    draftHour = ""
    draftMinute = ""
    render()
end

local function commitEdit()
    if editMode == nil then
        return
    end
    local trimmed = noctalia.string.trim(draftName)
    local deadline = editIsGroup and "" or common.buildDeadline(draftMonth, draftDay, draftHour, draftMinute)

    if editMode == "new_task" then
        if trimmed ~= "" then
            common.sendCmd("task_add", { taskName = trimmed, deadline = deadline })
        end
    elseif editMode == "new_group" then
        if trimmed ~= "" then
            common.sendCmd("group_add", { taskName = trimmed })
        end
    elseif editMode == "edit" and editTargetId ~= nil then
        -- Empty name removes the item, 1:1 with Plasma commitEdit()
        common.sendCmd("item_update", {
            id = editTargetId,
            taskName = trimmed,
            deadline = editIsGroup and nil or deadline,
        })
    end

    clearEdit()
    render()
end

-- ── Right-Click Context Menu (all 12 Koncentrate color tags + quick actions) ─

local function openItemMenu(item: any)
    local isGroup = item.type == "group"
    local currentColorId = common.colorIdFromHex(item.backgroundColor)
    local entries = {}

    if type(item.taskName) == "string" and item.taskName ~= "" then
        local title = item.taskName
        if #title > 28 then
            title = string.sub(title, 1, 25) .. "..."
        end
        table.insert(entries, { kind = "header", label = title })
    end

    table.insert(entries, { id = "edit", label = noctalia.tr("menu.edit") })
    if isGroup then
        table.insert(entries, {
            id = "toggle_group",
            label = item.isCollapsed and noctalia.tr("menu.expand") or noctalia.tr("menu.collapse"),
        })
    else
        table.insert(entries, {
            id = "toggle_done",
            label = item.done and noctalia.tr("menu.mark_undone") or noctalia.tr("menu.mark_done"),
        })
    end

    table.insert(entries, { kind = "separator" })
    table.insert(entries, { kind = "header", label = noctalia.tr("menu.color") })
    for _, c in ipairs(common.COLORS) do
        local prefix = (currentColorId == c.id) and "● " or ""
        table.insert(entries, {
            id = "color:" .. c.id,
            label = prefix .. noctalia.tr(c.labelKey),
        })
    end

    table.insert(entries, { kind = "separator" })
    table.insert(entries, { id = "delete", label = noctalia.tr("menu.delete") })

    panel.openContextMenu({
        onActivate = "onItemMenuActivate",
        context = item.id,
        items = entries,
    })
end

function onItemMenuActivate(actionId: string, itemId: string)
    if type(itemId) ~= "string" or itemId == "" then
        return
    end
    local item = findItemInTree(itemId)
    if not item then
        return
    end

    if actionId == "edit" then
        beginEditExisting(item)
    elseif actionId == "toggle_done" then
        common.sendCmd("task_toggle", { id = itemId })
    elseif actionId == "toggle_group" then
        common.sendCmd("group_toggle", { id = itemId })
    elseif actionId == "delete" then
        if editTargetId == itemId then
            clearEdit()
        end
        common.sendCmd("item_remove", { id = itemId })
    elseif string.sub(actionId, 1, 6) == "color:" then
        local colorId = string.sub(actionId, 7)
        common.sendCmd("item_set_color", { id = itemId, backgroundColor = colorId })
    end
end

-- ── Drag and Drop Handler ────────────────────────────────────────────────────

-- Drop zone values:
--   "root:<index>"          -> insert dragged item at root position <index>
--   "nest:<groupId>"        -> append dragged task inside <groupId>
--   "child:<groupId>:<idx>" -> insert dragged task inside <groupId> at child <idx>
function onItemDropped(payload: string, value: string)
    if type(payload) ~= "string" or type(value) ~= "string" then
        return
    end
    local rootIdx = string.match(value, "^root:(%d+)$")
    if rootIdx then
        common.sendCmd("item_move", {
            dragId = payload,
            targetKind = "root",
            index = tonumber(rootIdx),
        })
        return
    end
    local nestGroupId = string.match(value, "^nest:(.+)$")
    if nestGroupId then
        common.sendCmd("item_move", {
            dragId = payload,
            targetKind = "nest",
            groupId = nestGroupId,
        })
        return
    end
    local childGroupId, childIdx = string.match(value, "^child:(.+):(%d+)$")
    if childGroupId and childIdx then
        common.sendCmd("item_move", {
            dragId = payload,
            targetKind = "child",
            groupId = childGroupId,
            index = tonumber(childIdx),
        })
    end
end

-- ── Inline Editor Card ───────────────────────────────────────────────────────

local function monthOptions(): { string }
    local opts = { noctalia.tr("deadline.none") }
    for _, name in ipairs(common.MONTH_NAMES) do
        table.insert(opts, name)
    end
    return opts
end

local function editorCard(keySuffix: string, isGroup: boolean, isChild: boolean, tintColor: string?)
    local rows = {
        ui.row({
            key = "edit-top-" .. keySuffix,
            gap = 6,
            align = "center",
        }, {
            ui.input({
                key = "edit-name-" .. keySuffix,
                value = draftName,
                placeholder = isGroup and noctalia.tr("todo.group_placeholder") or noctalia.tr("todo.task_placeholder"),
                controlSize = "sm",
                flexGrow = 1,
                focus = true,
                onChange = function(v)
                    draftName = v or ""
                end,
                onSubmit = function(v)
                    draftName = v or ""
                    commitEdit()
                end,
            }),
            ui.button({
                key = "edit-save-" .. keySuffix,
                glyph = "check",
                variant = "primary",
                controlSize = "sm",
                tooltip = noctalia.tr("todo.save"),
                onClick = function()
                    commitEdit()
                end,
            }),
            ui.button({
                key = "edit-cancel-" .. keySuffix,
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr("todo.cancel"),
                onClick = function()
                    clearEdit()
                    render()
                end,
            }),
        }),
    }

    -- Deadline row for tasks (Month select | Day | Hour : Minute | Clear)
    if not isGroup then
        local hasDeadline = (draftMonth > 0) or (draftDay ~= "") or (draftHour ~= "") or (draftMinute ~= "")
        local deadlineControls = {
            ui.glyph({ name = "clock", size = 13, color = "on_surface/0.5" }),
            ui.select({
                key = "edit-month-" .. keySuffix,
                options = monthOptions(),
                selectedIndex = draftMonth,
                controlSize = "sm",
                width = 82,
                onChange = function(idx)
                    draftMonth = tonumber(idx) or 0
                    render()
                end,
            }),
            ui.input({
                key = "edit-day-" .. keySuffix,
                value = draftDay,
                placeholder = noctalia.tr("deadline.day"),
                controlSize = "sm",
                width = 44,
                onChange = function(v)
                    draftDay = string.gsub(v or "", "%D", "")
                    if #draftDay > 2 then
                        draftDay = string.sub(draftDay, 1, 2)
                    end
                end,
                onSubmit = function()
                    commitEdit()
                end,
            }),
            ui.label({ text = "〡", fontSize = 11, color = "on_surface/0.35" }),
            ui.input({
                key = "edit-hour-" .. keySuffix,
                value = draftHour,
                placeholder = noctalia.tr("deadline.hour"),
                controlSize = "sm",
                width = 44,
                onChange = function(v)
                    draftHour = string.gsub(v or "", "%D", "")
                    if #draftHour > 2 then
                        draftHour = string.sub(draftHour, 1, 2)
                    end
                end,
                onSubmit = function()
                    commitEdit()
                end,
            }),
            ui.label({ text = ":", fontSize = 11, color = "on_surface/0.45" }),
            ui.input({
                key = "edit-min-" .. keySuffix,
                value = draftMinute,
                placeholder = noctalia.tr("deadline.minute"),
                controlSize = "sm",
                width = 44,
                onChange = function(v)
                    draftMinute = string.gsub(v or "", "%D", "")
                    if #draftMinute > 2 then
                        draftMinute = string.sub(draftMinute, 1, 2)
                    end
                end,
                onSubmit = function()
                    commitEdit()
                end,
            }),
        }

        if hasDeadline then
            table.insert(deadlineControls, ui.button({
                key = "edit-clear-dl-" .. keySuffix,
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr("deadline.clear"),
                onClick = function()
                    draftMonth = 0
                    draftDay = ""
                    draftHour = ""
                    draftMinute = ""
                    render()
                end,
            }))
        end

        table.insert(rows, ui.row({
            key = "edit-deadline-" .. keySuffix,
            gap = 4,
            align = "center",
        }, deadlineControls))
    end

    return ui.column({
        key = "edit-card-" .. keySuffix,
        gap = 6,
        padding = 8,
        radius = isChild and 8 or 12,
        fill = tintColor or "surface_container_high",
        border = "primary/0.45",
        borderWidth = 1,
        align = "stretch",
    }, rows)
end

-- ── Task & Group Rows ────────────────────────────────────────────────────────

local function effectiveColors(item: any, parentGroup: any?, phaseColor: string): (string, string)
    local hex = common.resolveColorHex(item.backgroundColor)
    if hex == "" and parentGroup then
        hex = common.resolveColorHex(parentGroup.backgroundColor)
    end
    if hex ~= "" then
        return hex .. "/0.22", hex
    end
    return "surface_container", phaseColor
end

local function taskRow(task: any, parentGroup: any?, phaseColor: string, onPhaseColor: string)
    local isChild = parentGroup ~= nil
    local tintColor, accentColor = effectiveColors(task, parentGroup, phaseColor)

    if editMode == "edit" and editTargetId == task.id then
        return editorCard(task.id, false, isChild, tintColor)
    end

    local isDone = task.done == true
    local titleText = isDone and common.strike(task.taskName or "") or (task.taskName or "")
    local deadlineBadge = common.formatDeadlineBadge(task.deadline)

    local checkbox = ui.row({
        key = "chk-" .. task.id .. (isDone and "-1" or "-0"),
        width = 16,
        height = 16,
        radius = 4,
        align = "center",
        justify = "center",
        fill = isDone and accentColor or "surface_container/0.0",
        border = isDone and accentColor or "on_surface/0.45",
        borderWidth = 1,
        onClick = function()
            common.sendCmd("task_toggle", { id = task.id })
        end,
    }, isDone and {
        ui.glyph({ name = "check", size = 11, color = onPhaseColor }),
    } or {})

    local textStack = {
        ui.label({
            key = "lbl-" .. task.id,
            text = titleText,
            fontSize = 13,
            color = isDone and "on_surface/0.48" or "on_surface",
            maxLines = 2,
        }),
    }

    if deadlineBadge ~= "" then
        table.insert(textStack, ui.row({
            key = "dl-wrap-" .. task.id,
            gap = 4,
            align = "center",
        }, {
            ui.row({
                key = "dl-pill-" .. task.id,
                paddingH = 7,
                paddingV = 1,
                radius = 8,
                fill = "on_surface/0.12",
                onClick = function()
                    beginEditExisting(task)
                end,
            }, {
                ui.label({
                    text = deadlineBadge,
                    fontSize = 10,
                    color = "on_surface/0.7",
                    maxLines = 1,
                }),
            }),
        }))
    end

    local rowFill = isChild
        and (common.resolveColorHex(task.backgroundColor) ~= "" and tintColor or "surface_container/0.0")
        or tintColor

    local rowChildren = {}
    if isChild then
        table.insert(rowChildren, ui.box({ width = 10 }))
    end
    table.insert(rowChildren, ui.dragSource({
            key = "grip-" .. task.id,
            dragType = DRAG_TASK,
            payload = task.id,
            previewAncestor = 1,
            liftFromLayout = true,
            width = 16,
            height = 20,
            align = "center",
            justify = "center",
            tooltip = noctalia.tr("todo.drag_hint"),
        }, {
            ui.glyph({ name = "grip-vertical", size = 13, color = "on_surface/0.32" }),
        }))
    table.insert(rowChildren, checkbox)
    table.insert(rowChildren, ui.column({
            key = "txt-" .. task.id,
            flexGrow = 1,
            gap = 2,
            onClick = function()
                beginEditExisting(task)
            end,
            onRightClick = function()
                openItemMenu(task)
            end,
        }, textStack))
    table.insert(rowChildren, ui.row({
            key = "del-" .. task.id,
            width = 20,
            height = 20,
            radius = 6,
            align = "center",
            justify = "center",
            tooltip = noctalia.tr("menu.delete"),
            onClick = function()
                common.sendCmd("item_remove", { id = task.id })
            end,
        }, {
            ui.glyph({ name = "x", size = 13, color = "on_surface/0.4" }),
        }))

    return ui.row({
        key = "task-row-" .. task.id .. (isDone and "-d" or "") .. (task.backgroundColor or ""),
        gap = 8,
        align = "center",
        paddingV = 6,
        paddingH = 8,
        radius = isChild and 8 or 12,
        fill = rowFill,
        border = isChild and nil or "outline_variant/0.25",
        borderWidth = isChild and 0 or 1,
        onRightClick = function()
            openItemMenu(task)
        end,
    }, rowChildren)
end

local function childInsertZone(groupId: string, index: number)
    return ui.dropZone({
        key = string.format("cdrop-%s-%d", groupId, index),
        accepts = { DRAG_TASK },
        value = string.format("child:%s:%d", groupId, index),
        onDrop = "onItemDropped",
        height = 2,
        radius = 4,
        expandOnDrag = true,
        hitSlop = 12,
    })
end

local function groupCard(group: any, phaseColor: string, onPhaseColor: string)
    local tintColor, accentColor = effectiveColors(group, nil, phaseColor)
    local doneCount, totalCount = common.getGroupStats(group)
    local isCollapsed = group.isCollapsed == true
    local children = type(group.children) == "table" and group.children or {}

    local headerNode
    if editMode == "edit" and editTargetId == group.id then
        headerNode = editorCard(group.id, true, false, tintColor)
    else
        headerNode = ui.dropZone({
            key = "grp-nest-" .. group.id,
            accepts = { DRAG_TASK },
            value = "nest:" .. group.id,
            onDrop = "onItemDropped",
            radius = 10,
            align = "stretch",
        }, {
            ui.row({
                key = "grp-hdr-" .. group.id .. (isCollapsed and "-c" or "-o") .. (group.backgroundColor or ""),
                gap = 6,
                align = "center",
                paddingV = 7,
                paddingH = 8,
                onRightClick = function()
                    openItemMenu(group)
                end,
            }, {
                ui.dragSource({
                    key = "grip-" .. group.id,
                    dragType = DRAG_GROUP,
                    payload = group.id,
                    previewAncestor = 2,
                    liftFromLayout = true,
                    width = 16,
                    height = 20,
                    align = "center",
                    justify = "center",
                    tooltip = noctalia.tr("todo.drag_hint"),
                }, {
                    ui.glyph({ name = "grip-vertical", size = 13, color = "on_surface/0.32" }),
                }),
                ui.row({
                    key = "chev-" .. group.id,
                    width = 18,
                    height = 18,
                    align = "center",
                    justify = "center",
                    onClick = function()
                        common.sendCmd("group_toggle", { id = group.id })
                    end,
                }, {
                    ui.glyph({
                        name = isCollapsed and "chevron-right" or "chevron-down",
                        size = 14,
                        color = "on_surface/0.65",
                    }),
                }),
                ui.row({
                    key = "fld-" .. group.id,
                    width = 18,
                    height = 18,
                    align = "center",
                    justify = "center",
                    onClick = function()
                        common.sendCmd("group_toggle", { id = group.id })
                    end,
                }, {
                    ui.glyph({
                        name = isCollapsed and "folder" or "folder-open",
                        size = 15,
                        color = accentColor,
                    }),
                }),
                ui.column({
                    key = "gtitle-" .. group.id,
                    flexGrow = 1,
                    onClick = function()
                        beginEditExisting(group)
                    end,
                    onRightClick = function()
                        openItemMenu(group)
                    end,
                }, {
                    ui.label({
                        text = group.taskName or "",
                        fontSize = 13,
                        fontWeight = "bold",
                        color = "on_surface",
                        maxLines = 1,
                    }),
                }),
                ui.row({
                    key = "gbadge-" .. group.id,
                    paddingH = 7,
                    paddingV = 1,
                    radius = 9,
                    fill = phaseColor .. "/0.85",
                    align = "center",
                    justify = "center",
                }, {
                    ui.label({
                        text = string.format("%d/%d", doneCount, totalCount),
                        fontSize = 10,
                        fontWeight = "bold",
                        color = onPhaseColor,
                        maxLines = 1,
                    }),
                }),
                ui.row({
                    key = "gdel-" .. group.id,
                    width = 20,
                    height = 20,
                    radius = 6,
                    align = "center",
                    justify = "center",
                    tooltip = noctalia.tr("menu.delete"),
                    onClick = function()
                        common.sendCmd("item_remove", { id = group.id })
                    end,
                }, {
                    ui.glyph({ name = "x", size = 13, color = "on_surface/0.4" }),
                }),
            }),
        })
    end

    local cardChildren = { headerNode }
    if not isCollapsed and #children > 0 then
        for idx, child in ipairs(children) do
            table.insert(cardChildren, childInsertZone(group.id, idx))
            table.insert(cardChildren, taskRow(child, group, phaseColor, onPhaseColor))
        end
        table.insert(cardChildren, childInsertZone(group.id, #children + 1))
    end

    return ui.column({
        key = "grp-card-" .. group.id .. (isCollapsed and "-c" or "-o") .. (group.backgroundColor or ""),
        gap = 0,
        paddingV = (not isCollapsed and #children > 0) and 2 or 0,
        radius = 12,
        fill = tintColor,
        border = "outline_variant/0.25",
        borderWidth = 1,
        align = "stretch",
    }, cardChildren)
end

local function rootInsertZone(index: number)
    return ui.dropZone({
        key = "rdrop-" .. tostring(index),
        accepts = { DRAG_TASK, DRAG_GROUP },
        value = "root:" .. tostring(index),
        onDrop = "onItemDropped",
        height = 3,
        radius = 6,
        expandOnDrag = true,
        hitSlop = 14,
    })
end

-- ── Main Panel Render ────────────────────────────────────────────────────────

render = function()
    local timer = timerData or {
        timerState = 0,
        stateVal = 1,
        counterSeconds = 1500,
        initialSeconds = 1500,
        progress = 1,
        numberOfSessions = 5,
        timerStyle = "circle",
        display = "25:00",
    }
    local tasks = tasksData or { tree = {}, done = 0, total = 0 }
    local tree = tasks.tree or {}

    local phaseColor, onPhaseColor = common.phaseColors(timer.stateVal or 1, timer.numberOfSessions or 5)

    -- To-Do header
    local todoHeader = ui.row({
        key = "todo-header",
        gap = 6,
        align = "center",
    }, {
        ui.label({
            text = noctalia.tr("todo.title"),
            fontSize = 14,
            fontWeight = "bold",
            color = "on_surface",
        }),
        ui.label({
            text = string.format("(%d/%d)", tasks.done or 0, tasks.total or 0),
            fontSize = 12,
            color = "on_surface/0.55",
            flexGrow = 1,
        }),
        ui.button({
            key = "btn-settings",
            glyph = "settings",
            variant = "ghost",
            controlSize = "sm",
            tooltip = noctalia.tr("panel.settings"),
            onClick = function()
                noctalia.openSettings()
            end,
        }),
    })

    -- Task list items + drag-and-drop insertion zones
    local listItems = {}
    if editMode == "new_group" then
        table.insert(listItems, editorCard("new-group", true, false, nil))
    end

    for idx, item in ipairs(tree) do
        table.insert(listItems, rootInsertZone(idx))
        if item.type == "group" then
            table.insert(listItems, groupCard(item, phaseColor, onPhaseColor))
        else
            table.insert(listItems, taskRow(item, nil, phaseColor, onPhaseColor))
        end
    end
    table.insert(listItems, rootInsertZone(#tree + 1))

    if editMode == "new_task" then
        table.insert(listItems, editorCard("new-task", false, false, nil))
    end

    if #tree == 0 and editMode == nil then
        table.insert(listItems, ui.column({
            key = "todo-empty",
            paddingV = 20,
            align = "center",
            justify = "center",
        }, {
            ui.label({
                text = noctalia.tr("todo.empty"),
                fontSize = 12,
                color = "on_surface/0.45",
                textAlign = "center",
            }),
        }))
    end

    -- Footer: + New Task | + New Group | spacer | Trash (clear completed)
    local footer = ui.row({
        key = "todo-footer",
        gap = 8,
        align = "center",
    }, {
        ui.button({
            key = "btn-new-task",
            glyph = "plus",
            text = noctalia.tr("todo.new_task"),
            variant = "ghost",
            controlSize = "sm",
            onClick = function()
                beginNewTask()
            end,
        }),
        ui.button({
            key = "btn-new-group",
            glyph = "folder-plus",
            text = noctalia.tr("todo.new_group"),
            variant = "ghost",
            controlSize = "sm",
            onClick = function()
                beginNewGroup()
            end,
        }),
        ui.spacer({ flexGrow = 1 }),
        ui.button({
            key = "btn-clear-done",
            glyph = "trash",
            variant = "ghost",
            controlSize = "sm",
            enabled = (tasks.done or 0) > 0,
            tooltip = noctalia.tr("todo.clear_done"),
            onClick = function()
                common.sendCmd("tasks_clear_done")
            end,
        }),
    })

    panel.render(ui.column({
        key = "koncentrate-panel-root",
        flexGrow = 1,
        gap = 10,
        align = "stretch",
    }, {
        timerUi.render(timer, "panel"),
        ui.box({ height = 4 }),
        todoHeader,
        ui.separator({}),
        ui.scroll({
            key = "todo-scroll",
            flexGrow = 1,
            gap = 2,
            align = "stretch",
            justify = "start",
        }, listItems),
        ui.separator({}),
        footer,
    }))
end

-- ── Lifecycle & Intent Handling ──────────────────────────────────────────────

local function consumePanelIntent(intent: any)
    if type(intent) ~= "table" or type(intent.action) ~= "string" then
        return
    end
    if type(intent.nonce) == "string" and intent.nonce == lastIntentNonce then
        return
    end
    lastIntentNonce = intent.nonce or ""

    if intent.action == "new_task" then
        beginNewTask()
    elseif intent.action == "new_group" then
        beginNewGroup()
    elseif intent.action == "edit" and type(intent.id) == "string" then
        local item = findItemInTree(intent.id)
        if item then
            beginEditExisting(item)
        end
    end
end

function onOpen(_context)
    timerData = noctalia.state.get(common.STATE_TIMER)
    tasksData = noctalia.state.get(common.STATE_TASKS)
    consumePanelIntent(noctalia.state.get(common.STATE_PANEL_INTENT))
    render()
end

function onClose()
    clearEdit()
end

noctalia.state.watch(common.STATE_TIMER, function(v)
    timerData = v
    render()
end)

noctalia.state.watch(common.STATE_TASKS, function(v)
    tasksData = v
    render()
end)

noctalia.state.watch(common.STATE_PANEL_INTENT, function(v)
    consumePanelIntent(v)
end)

timerData = noctalia.state.get(common.STATE_TIMER)
tasksData = noctalia.state.get(common.STATE_TASKS)
render()
