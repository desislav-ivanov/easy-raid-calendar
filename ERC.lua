---@class ERC
ERC = LibStub("AceAddon-3.0"):NewAddon("ERC", "AceConsole-3.0", "AceEvent-3.0")

ERC.BUTTON_HEIGHT = 25

local MAX_INVITES = 100

local backdrop = {
    -- path to the background texture
    bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
    -- path to the border texture
    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
    -- true to repeat the background texture to fill the frame, false to scale it
    tile = true,
    -- size (width or height) of the square repeating background tiles (in pixels)
    tileSize = 32,
    -- thickness of edge segments and square size of edge corners (in pixels)
    edgeSize = 32,
    -- distance from the edges of the frame to those of the background texture (in pixels)
    insets = {
        left = 11,
        right = 12,
        top = 12,
        bottom = 11
    }
}

ERC.inviteList = {}
ERC.removeList = {}
ERC.workingList = {} -- array of button content
ERC.workingHeadersOpen = {} -- open headers, keyed by rank index

-- Invite data is secret in instances, encounters and PvP matches; comparing it raises an error.
local function IsRestricted()
    return C_ChatInfo.InChatMessagingLockdown()
end

-- The calendar strips the realm from same-realm names only, so match the short and the full name.
local function FindInvite(name)
    local shortname = Ambiguate(name, "guild")
    for invidx = 1, C_Calendar.GetNumInvites() do
        local info = C_Calendar.EventGetInvite(invidx)
        if info and info.name and not info.inviteIsMine and (info.name == shortname or info.name == name) then
            return invidx
        end
    end
end

function ERC:OnInitialize()
    self:RegisterChatCommand("erc", "ChatCommand")
end

function ERC:OnEnable()
    if not self.db then
        self:SetupOptions()
    end

    self:RegisterMessage("ERC_INVITE", self.InviteHandler)
    self:RegisterMessage("ERC_UNINVITE", self.UninviteHandler)

    if C_AddOns.IsAddOnLoaded("Blizzard_Calendar") then
        self:SetupCalendar()
    else
        self:RegisterEvent("ADDON_LOADED")
    end
end

-- AceEvent unregisters the events and messages
function ERC:OnDisable()
    if self.frame then
        self.frame:Hide()
    end
end

function ERC:DPrint(...)
    if self.debug then
        ERC:Print(...)
    end
end

function ERC:ChatCommand(input)
    local command = input:trim()
    if command == "debug on" then
        self.debug = true
        self:Print("debug on")
    elseif command == "debug off" then
        self.debug = false
        self:Print("debug off")
    else
        self:Print("/erc debug on | off")
    end
end

function ERC:SetupOptions()
    -- the level cap differs for each client (retail, Forever)
    local maxLevel = GetMaxPlayerLevel()
    self.db = LibStub("AceDB-3.0"):New("ERCDB", { profile = { fLVL = maxLevel } }, true)
    LibStub("AceConfig-3.0"):RegisterOptionsTable("ERCOptions", {
        name = "General",
        type = "group",
        args = {
            filterLVL = {
                name = "Filter Level",
                desc = "Minimum level to consider for events",
                type = "range",
                min = 1,
                max = maxLevel,
                step = 1,
                set = function(_, val)
                    self.db.profile.fLVL = val
                    self:UpdateWorkingList()
                end,
                get = function()
                    return self.db.profile.fLVL
                end,
            }
        }
    })
    LibStub("AceConfigDialog-3.0"):AddToBlizOptions("ERCOptions", "Easy Raid Calendar")
end

function ERC:InviteHandler(target)
    ERC:DPrint("ERC:InviteHandler() " .. tostring(target))
    tinsert(ERC.inviteList, target)
end

function ERC:UninviteHandler(target)
    ERC:DPrint("ERC:UninviteHandler() " .. tostring(target))
    tinsert(ERC.removeList, target)
end

function ERC:ClearQueues()
    local pending = #self.inviteList + #self.removeList
    if pending > 0 then
        self:Print(string.format("The event closed: %d pending tasks cancelled.", pending))
    end
    wipe(self.inviteList)
    wipe(self.removeList)
    self.needsRebuild = false
end

-- One operation per call: invite OR remove, never both.
function ERC:ProcessQueues()
    local full = C_Calendar.GetNumInvites() >= MAX_INVITES
    self.frame.statusFrame.NEWEVENT:SetShown(full and #self.inviteList > 0)
    if C_Calendar.IsActionPending() then
        return
    end

    -- removals go first when the event is full, or the queue cannot move
    if #self.removeList > 0 and (full or #self.inviteList == 0) then
        local name = tremove(self.removeList, 1)
        local invidx = FindInvite(name)
        if invidx then
            self:DPrint("EventRemoveInvite(" .. invidx .. ") for " .. name)
            C_Calendar.EventRemoveInvite(invidx)
        end
    elseif #self.inviteList > 0 and not full and C_Calendar.CanSendInvite() then
        local name = self.inviteList[1]
        if FindInvite(name) then
            self:DPrint(name .. " is already invited.")
        elseif self.needsRebuild then
            self:RebuildEvent()
            return
        else
            self:DPrint("EventInvite(" .. name .. ")")
            C_Calendar.EventInvite(name)
        end
        tremove(self.inviteList, 1)
    end
end

function ERC:FrameOnUpdate(elapsed)
    self.lastTimer = self.lastTimer + elapsed
    if self.lastTimer > 2.0 then
        self.lastTimer = 0
        local restricted = IsRestricted()
        if self.restricted and not restricted then
            self:UpdateWorkingList()
        end
        self.restricted = restricted
        if not restricted and not self.copying then
            self:ProcessQueues()
        end
    end

    local pending = #self.inviteList + #self.removeList
    self.frame.statusFrame:SetShown(pending > 0 or self.copying ~= nil)
    if self.copying then
        self.frame.statusFrame.text:SetText("Creating Event PLEASE wait!")
    elseif self.restricted then
        self.frame.statusFrame.text:SetText(string.format("Paused in instance: %d", pending))
    else
        self.frame.statusFrame.text:SetText(string.format("Tasks pending %d", pending))
    end
end

local function FindDayButton(time)
    for i = 1, 42 do
        local button = _G["CalendarDayButton" .. i]
        if button.day == time.monthDay then
            local monthInfo = C_Calendar.GetMonthInfo(button.monthOffset)
            if monthInfo.month == time.month and monthInfo.year == time.year then
                return button
            end
        end
    end
end

function ERC:ShowNewEvent(time)
    C_Calendar.CloseEvent()
    CalendarFrame_HideEventFrame()
    local dayButton = FindDayButton(time)
    if not dayButton then
        C_Calendar.SetAbsMonth(time.month, time.year)
        CalendarFrame_Update()
        dayButton = FindDayButton(time)
    end
    C_Calendar.CreatePlayerEvent()
    CalendarCreateEventFrame.mode = "create"
    CalendarCreateEventFrame.dayButton = dayButton
    CalendarFrame_ShowEventFrame(CalendarCreateEventFrame)
    self.needsRebuild = false
end

-- Blizzard's create form starts from defaults, so write the values to the event and the form.
local function FillNewEvent(einfo, title)
    local time = einfo.time
    C_Calendar.EventSetDate(time.month, time.monthDay, time.year)
    C_Calendar.EventSetTime(time.hour, time.minute)
    C_Calendar.EventSetTitle(title)
    C_Calendar.EventSetDescription(einfo.description)
    C_Calendar.EventSetType(einfo.eventType)
    if einfo.textureIndex then
        C_Calendar.EventSetTextureID(einfo.textureIndex)
    end

    local form = CalendarCreateEventFrame
    CalendarCreateEventTitleEdit:SetText(title ~= "" and title or CALENDAR_EVENT_NAME)
    CalendarCreateEventTitleEdit:ClearFocus()
    CalendarCreateEventDescriptionContainer.ScrollingEditBox:SetText(einfo.description)
    form.selectedMinute = time.minute
    form.selectedAM = time.hour < 12
    form.selectedHour = CalendarFrame.militaryTime and time.hour or GameTime_ComputeStandardTime(time.hour)
    CalendarCreateEvent_UpdateEventTime()
    form.selectedEventType = einfo.eventType
    form.selectedTextureIndex = einfo.textureIndex
    CalendarCreateEventTexture_Update()
    CalendarCreateEventAutoApproveCheck:SetChecked(einfo.isAutoApprove)
    CalendarCreateEvent_SetAutoApprove()
    CalendarCreateEventLockEventCheck:SetChecked(einfo.isLocked)
    CalendarCreateEvent_SetLockEvent()
end

-- Client bug: after a removal from an unsaved event, EventInvite can add a removed player instead.
-- A new event has correct invites, so open one and invite the remaining players again.
function ERC:RebuildEvent()
    local einfo = C_Calendar.GetEventInfo()
    if not einfo then
        return
    end
    local names = {}
    for invidx = 1, C_Calendar.GetNumInvites() do
        local info = C_Calendar.EventGetInvite(invidx)
        if info and not info.inviteIsMine then
            if not info.name then
                return -- names still load; the next tick tries again
            end
            tinsert(names, info.name)
        end
    end
    for i, name in ipairs(names) do
        tinsert(self.inviteList, i, name)
    end

    self.copying = einfo -- keeps the queue while the frame hides
    self:ShowNewEvent(einfo.time)
    FillNewEvent(einfo, einfo.title)
    self.copying = nil
    self:Print("Event rebuilt after a removal. Wait for the pending tasks before you press Create.")
end

-- self.copying holds the source event; another value in a timer means that the copy was cancelled
function ERC:OpenCopy(einfo)
    if self.copying ~= einfo then
        return
    end
    if not CalendarFrame:IsShown() then
        self.copying = nil
        self:ClearQueues()
        return
    end

    self:ShowNewEvent(einfo.time)
    C_Timer.After(3, function()
        if self.copying ~= einfo then
            return
        end
        self.copying = nil
        if CalendarCreateEventFrame:IsShown() then
            FillNewEvent(einfo, einfo.title .. "+")
        else
            self:ClearQueues()
        end
    end)
end

function ERC:CopyEvent()
    local einfo = C_Calendar.GetEventInfo()
    if self.copying or not einfo then
        return
    end
    self.copying = einfo

    local info = C_Calendar.GetEventIndex()
    if info and info.eventIndex ~= 0 then
        C_Calendar.UpdateEvent()
        self:OpenCopy(einfo)
    else
        C_Calendar.AddEvent()
        C_Timer.After(4, function()
            self:OpenCopy(einfo)
        end)
    end
end

function ERC:SetupCalendar()
    if self.frame then
        self.frame:Show()
    else
        self.lastTimer = 0
        self:BuildUI()
        -- a hook also sees removals from Blizzard's own menu
        hooksecurefunc(C_Calendar, "EventRemoveInvite", function()
            if CalendarCreateEventFrame.mode == "create" and C_Calendar.EventGetCalendarType() == "PLAYER" then
                self.needsRebuild = true
            end
        end)
    end

    self:RegisterEvent("CALENDAR_ACTION_PENDING", "UpdateWorkingList")
    self:RegisterEvent("CALENDAR_UPDATE_INVITE_LIST", "UpdateWorkingList")
    self:RegisterEvent("CALENDAR_UPDATE_ERROR", "UpdateWorkingList")
    self:RegisterEvent("CALENDAR_OPEN_EVENT")
    self:RegisterEvent("GUILD_ROSTER_UPDATE")
    self:UpdateWorkingList()
end

function ERC:BuildUI()
    local frame = CreateFrame("Frame", "ERCMainFrame", CalendarCreateEventFrame, BackdropTemplateMixin and "BackdropTemplate")
    self.frame = frame
    frame:SetBackdrop(backdrop)
    frame:SetBackdropColor(0, 0, 0, 0.95)
    frame:SetPoint("TOPLEFT", CalendarCreateEventFrame, "TOPRIGHT", 20, 0)
    frame:SetPoint("BOTTOMRIGHT", CalendarCreateEventFrame, "BOTTOMRIGHT", 400, 0)

    -- scrollframe is the mousewheel'able area where buttons will be drawn
    frame.scrollFrame = CreateFrame("ScrollFrame", "ERCMainFrameScrollFrame", frame, "HybridScrollFrameTemplate")
    frame.scrollFrame:SetPoint("TOPLEFT", 12, -8)
    frame.scrollFrame:SetPoint("BOTTOMRIGHT", -30, 8)
    frame.scrollFrame.stepSize = ERC.BUTTON_HEIGHT
    frame.scrollFrame.update = function() self:UpdateButtons() end
    frame.scrollBar = CreateFrame("Slider", "ERCMainFrameScrollFrameScrollBar", frame.scrollFrame, "HybridScrollBarTemplate")
    HybridScrollFrame_CreateButtons(frame.scrollFrame, "ERCMainFrameTemplate", 0, 0, "TOPLEFT", "TOPLEFT", 0, 0, "TOP", "BOTTOM")

    local status = CreateFrame("Frame", "ERCMainFrameStatus", frame, "TooltipBorderedFrameTemplate")
    frame.statusFrame = status
    status:SetPoint("TOPLEFT", frame, "BOTTOMLEFT", 0, 0)
    status:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", 0, -35)
    status.text = status:CreateFontString(nil, "BACKGROUND", "GameFontNormal")
    status.text:SetAllPoints()
    status.text:SetPoint("CENTER", 0, 0)
    status.STOPBUTTON = CreateFrame("Button", "ERCMainFrameStatusSTOP", status, "UIPanelButtonTemplate")
    status.STOPBUTTON:SetPoint("LEFT", status, "RIGHT", -105, 0)
    status.STOPBUTTON:SetPoint("RIGHT", status, "RIGHT", -15, 0)
    status.STOPBUTTON:SetText("Cancel Tasks")
    status.STOPBUTTON:SetScript("OnClick", function()
        wipe(self.inviteList)
        wipe(self.removeList)
    end)
    status.NEWEVENT = CreateFrame("Button", "ERCMainFrameStatusNEWEVENT", status, "UIPanelButtonTemplate")
    status.NEWEVENT:SetPoint("LEFT", status, "LEFT", 15, 0)
    status.NEWEVENT:SetPoint("RIGHT", status, "LEFT", 105, 0)
    status.NEWEVENT:SetText("New Event")
    status.NEWEVENT:Hide()
    status.NEWEVENT:SetScript("OnClick", function() self:CopyEvent() end)
    status:Hide()

    frame:SetScript("OnUpdate", function(_, elapsed) self:FrameOnUpdate(elapsed) end)
    frame:SetScript("OnShow", function()
        C_GuildInfo.GuildRoster()
        self:UpdateWorkingList()
    end)
    frame:SetScript("OnHide", function()
        -- Alt-Z hides the frame too, but then the event stays open
        local eventOpen = CalendarFrame:IsShown() and CalendarCreateEventFrame:IsShown()
        if not eventOpen and not self.copying then
            self:ClearQueues()
        end
    end)
end

function ERC:ADDON_LOADED(_, name)
    if name == "Blizzard_Calendar" then
        self:UnregisterEvent("ADDON_LOADED")
        self:SetupCalendar()
    end
end

-- One open event can replace another without a hide of the frame.
function ERC:CALENDAR_OPEN_EVENT()
    self.copying = nil
    self:ClearQueues()
end

function ERC:GUILD_ROSTER_UPDATE(_, canRequestRosterUpdate)
    if canRequestRosterUpdate then
        C_GuildInfo.GuildRoster()
    end
    self:UpdateWorkingList()
end

-- called from template's header button <OnClick> handler
function ERC:HeaderOnClick()
    local item = ERC.workingList[self:GetID()]
    if not item then return end

    -- keyed by rank index, since rank names can duplicate
    ERC.workingHeadersOpen[item.rank] = not ERC.workingHeadersOpen[item.rank]
    ERC:UpdateWorkingList()
end

-- rankID is 1-based (matches workingList[i].rank == rankIndex + 1).
-- Match by index, not name, since WoW guild ranks can have duplicate names.
local function MembersOfRank(rankID)
    local members = {}
    for z = 1, (GetNumGuildMembers()) do
        local name, _, rankIndex, level = GetGuildRosterInfo(z)
        if rankID == rankIndex + 1 and level >= ERC.db.profile.fLVL then
            tinsert(members, name)
        end
    end
    return members
end

function ERC:HeaderOnInviteAll()
    local item = ERC.workingList[self:GetParent():GetParent():GetID()]
    if not item or not item.header or IsRestricted() then return end
    local invited = {}
    for invidx = 1, C_Calendar.GetNumInvites() do
        local info = C_Calendar.EventGetInvite(invidx)
        if info and info.name then
            invited[info.name] = true
        end
    end
    for _, name in ipairs(MembersOfRank(item.rank)) do
        if not invited[name] and not invited[Ambiguate(name, "guild")] then
            ERC:SendMessage("ERC_INVITE", name)
        end
    end
end

function ERC:HeaderOnRemoveAll()
    local item = ERC.workingList[self:GetParent():GetParent():GetID()]
    if not item or not item.header or IsRestricted() then return end
    for _, name in ipairs(MembersOfRank(item.rank)) do
        if FindInvite(name) then
            ERC:SendMessage("ERC_UNINVITE", name)
        end
    end
end

function ERC:DetailOnInvite()
    local item = ERC.workingList[self:GetParent():GetParent():GetID()]
    if not item or item.header then return end
    ERC:SendMessage("ERC_INVITE", item.name)
end

function ERC:DetailOnRemove()
    local item = ERC.workingList[self:GetParent():GetParent():GetID()]
    if not item or item.header then return end
    ERC:SendMessage("ERC_UNINVITE", item.name)
end

function ERC:UpdateWorkingList()
    if not self.frame or IsRestricted() then
        return
    end
    self:DPrint("UpdateWorkingList()")
    wipe(self.workingList)

    local ranks, lastRank = {}, 0
    for z = 1, (GetNumGuildMembers()) do
        local name, _, rankIndex, level, _, _, _, _, _, _, classFileName = GetGuildRosterInfo(z)
        local rank = rankIndex + 1
        ranks[rank] = ranks[rank] or {}
        lastRank = max(lastRank, rank)
        if level >= self.db.profile.fLVL then
            tinsert(ranks[rank], { name = name, shortname = Ambiguate(name, "guild"), color = GetClassColorObj(classFileName) })
        end
    end

    local invited = {}
    for invidx = 1, C_Calendar.GetNumInvites() do
        local info = C_Calendar.EventGetInvite(invidx)
        if info and info.name then
            invited[info.name] = true
        end
    end

    for rank = 1, lastRank do
        local members = ranks[rank]
        if members then
            tinsert(self.workingList, { rank = rank, name = string.format("%s (%d)", GuildControlGetRankName(rank), #members), header = true })
            if self.workingHeadersOpen[rank] then
                for _, member in ipairs(members) do
                    member.invited = invited[member.name] or invited[member.shortname]
                    tinsert(self.workingList, member)
                end
            end
        end
    end
    self:UpdateButtons()
end

function ERC:UpdateButtons()
    local offset = HybridScrollFrame_GetOffset(self.frame.scrollFrame)
    for i, button in ipairs(self.frame.scrollFrame.buttons) do
        local index = i + offset
        local item = self.workingList[index]
        button:SetShown(item ~= nil)
        if item then
            button:SetID(index)
            button.ERCHeader:SetShown(item.header == true)
            button.ERCDetail:SetShown(not item.header)
            if item.header then
                button.ERCHeader.text:SetText(item.name)
                button.ERCHeader.btn1:SetText("Invite All")
                button.ERCHeader.btn2:SetText("Remove All")
                if self.workingHeadersOpen[item.rank] then
                    button.ERCHeader.expandIcon:SetTexCoord(0.5625, 1, 0, 0.4375) -- minus sign
                else
                    button.ERCHeader.expandIcon:SetTexCoord(0, 0.4375, 0, 0.4375) -- plus sign
                end
            else
                button.ERCDetail.text:SetText(item.name)
                button.ERCDetail.text:SetTextColor(item.color.r, item.color.g, item.color.b, item.color.a)
                button.ERCDetail.btn1:SetText("Invite")
                button.ERCDetail.btn2:SetText("Remove")
                button.ERCDetail.btn1:SetEnabled(not item.invited)
                button.ERCDetail.btn2:SetEnabled(item.invited == true)
            end
        end
    end
    HybridScrollFrame_Update(self.frame.scrollFrame, ERC.BUTTON_HEIGHT * #self.workingList, ERC.BUTTON_HEIGHT)
end
