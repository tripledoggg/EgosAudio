local HttpService = game:GetService("HttpService")
local SoundService = game:GetService("SoundService")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local MarketplaceService = game:GetService("MarketplaceService")
local ContentProvider = game:GetService("ContentProvider")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

local CONFIG = {
    Title = "ego's audios",
    Discord = "discord.gg/3rxn8MKdHw",
    OwnerTag = "made by @ego",
    AudioJsonUrl = "https://raw.githubusercontent.com/tripledoggg/EgosAudio/refs/heads/main/Audios.json",
    DefaultVolume = 0.6,
    DefaultBass = 0.0,       -- 0.0 to 1.0 mapped to Equalizer LowGain (0 to 18 dB)
    DefaultDistortion = 0.0, -- 0.0 to 1.0 mapped to Distortion Level (0 to 0.9)
    ProbeTimeout = 6.0,      -- give cold CDN audios time to buffer
    ProbeConcurrency = 3,    -- avoid throttling client asset fetcher
    Looped = false,
    ToggleKey = Enum.KeyCode.RightShift
}

local COLORS = {
    WindowBg = Color3.fromRGB(255, 255, 255),
    SidebarBg = Color3.fromRGB(242, 242, 247),
    TextPrimary = Color3.fromRGB(28, 28, 30),
    TextSecondary = Color3.fromRGB(110, 110, 115),
    TextPlaceholder = Color3.fromRGB(150, 150, 155),
    AccentBlue = Color3.fromRGB(0, 122, 255),
    BorderSubtle = Color3.fromRGB(218, 218, 224),
    InputBg = Color3.fromRGB(238, 238, 242),
    SwitchOff = Color3.fromRGB(210, 210, 215),
    Red = Color3.fromRGB(255, 95, 86),
    Yellow = Color3.fromRGB(255, 189, 46),
    Green = Color3.fromRGB(39, 201, 63),
}

local function notify(title, text)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = title,
            Text = text,
            Duration = 3
        })
    end)
end

local function copyToClipboard(text, label)
    local setter = setclipboard or toclipboard or set_clipboard or (Clipboard and Clipboard.set)
    if setter then
        pcall(setter, text)
        notify("Copied", (label or "Text") .. " copied to clipboard.")
    else
        notify("Clipboard Unavailable", text)
    end
end

local parentGui = (gethui and gethui()) or game:GetService("CoreGui")
if not pcall(function() return parentGui.Name end) then
    parentGui = Players.LocalPlayer:WaitForChild("PlayerGui")
end
if parentGui:FindFirstChild("EgosAudiosUI") then
    parentGui.EgosAudiosUI:Destroy()
end

local bassAlpha = math.clamp(CONFIG.DefaultBass, 0, 1)
local distortionAlpha = math.clamp(CONFIG.DefaultDistortion, 0, 1)

local function ensureEffects(sound)
    local eq = sound:FindFirstChild("EgosBassEQ")
    if not eq or not eq:IsA("EqualizerSoundEffect") then
        eq = Instance.new("EqualizerSoundEffect")
        eq.Name = "EgosBassEQ"
        eq.HighGain = 0
        eq.MidGain = 0
        eq.Parent = sound
    end
    if bassAlpha <= 0.005 then
        eq.LowGain = 0
        eq.MidGain = 0
        eq.HighGain = 0
        eq.Enabled = false
    else
        eq.Enabled = true
        eq.LowGain = bassAlpha * 18
        eq.MidGain = -2 * bassAlpha
        eq.HighGain = 0
    end

    local dist = sound:FindFirstChild("EgosDistortion")
    if not dist or not dist:IsA("DistortionSoundEffect") then
        dist = Instance.new("DistortionSoundEffect")
        dist.Name = "EgosDistortion"
        dist.Parent = sound
    end
    if distortionAlpha <= 0.005 then
        dist.Level = 0
        dist.Enabled = false
    else
        dist.Enabled = true
        dist.Level = distortionAlpha * 0.9
    end

    return eq, dist
end

local function ensurePlayer()
    local existing = SoundService:FindFirstChild("EgosAudioPlayer")
    if existing and existing:IsA("Sound") then
        ensureEffects(existing)
        return existing
    end
    local s = Instance.new("Sound")
    s.Name = "EgosAudioPlayer"
    s.Volume = CONFIG.DefaultVolume
    s.Looped = CONFIG.Looped
    s.RollOffMode = Enum.RollOffMode.Linear
    s.Parent = SoundService
    ensureEffects(s)
    return s
end

local player = ensurePlayer()
local connections = {}
local function trackConnection(conn)
    table.insert(connections, conn)
    return conn
end

local audioCatalog = {}
local currentIndex = nil
local playToken = 0
local nameCache = {}
local isUnloading = false
local isTestingAudios = false
local testCancelToken = 0
local brokenAudios = {}

local function extractDigits(raw)
    if type(raw) == "number" then
        return tostring(math.floor(raw))
    end
    return tostring(raw or ""):match("%d+")
end

local function normalizeAssetId(raw)
    local digits = extractDigits(raw)
    return digits and ("rbxassetid://" .. digits) or ""
end

local function formatTime(sec)
    if not sec or sec ~= sec or sec < 0 then return "0:00" end
    local total = math.floor(sec)
    return string.format("%d:%02d", math.floor(total / 60), total % 60)
end

local function isPlaceholderName(name)
    if type(name) ~= "string" then return true end
    local trimmed = name:match("^%s*(.-)%s*$"):lower()
    return trimmed == "" or trimmed == "unnamed" or trimmed:match("^audio%s+%d+$") ~= nil
end

local function fetchAudioIdList(url)
    local ok, raw = pcall(function()
        return game:HttpGet(url)
    end)
    if not ok or type(raw) ~= "string" or raw == "" then
        return nil, "HttpGet failed (check HTTP/executor support)"
    end

    raw = raw:gsub("^\239\187\191", "")

    local decodedOk, decoded = pcall(function()
        return HttpService:JSONDecode(raw)
    end)
    if not decodedOk or type(decoded) ~= "table" then
        return nil, "Invalid JSON in Audios.json"
    end

    local source = decoded.audios or decoded.Audios or decoded.ids or decoded
    if type(source) ~= "table" then
        return nil, "Expected an array of IDs"
    end

    local parsed = {}
    for _, item in ipairs(source) do
        local rawVal = item
        local jsonName = nil
        if type(item) == "table" then
            rawVal = item.id or item.audioId or item.AudioId or item.assetId or item.AssetId
            jsonName = item.name or item.Name or item.title or item.Title
        end

        local digits = extractDigits(rawVal)
        if digits and tonumber(digits) then
            local hasJsonName = not isPlaceholderName(jsonName)
            local displayName = hasJsonName and jsonName or ("Audio " .. digits)

            if hasJsonName then
                nameCache[digits] = { name = jsonName, fromJson = true }
            elseif nameCache[digits] and not isPlaceholderName(nameCache[digits].name) then
                displayName = nameCache[digits].name
                hasJsonName = nameCache[digits].fromJson
            end

            table.insert(parsed, {
                rawId = digits,
                id = "rbxassetid://" .. digits,
                name = displayName,
                fromJson = hasJsonName
            })
        end
    end
    return parsed, nil
end

-- ==========================================
-- UI CONSTRUCTION
-- ==========================================
local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "EgosAudiosUI"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.Parent = parentGui

-- Now Playing Floating Menu
local NowPlayingMenu = Instance.new("Frame")
NowPlayingMenu.Name = "NowPlayingMenu"
NowPlayingMenu.Size = UDim2.new(0, 320, 0, 234)
NowPlayingMenu.Position = UDim2.new(0.5, 16, 0.5, 116)
NowPlayingMenu.BackgroundColor3 = COLORS.WindowBg
NowPlayingMenu.BorderSizePixel = 0
NowPlayingMenu.Visible = false
NowPlayingMenu.Parent = ScreenGui
Instance.new("UICorner", NowPlayingMenu).CornerRadius = UDim.new(0, 12)
local npStroke = Instance.new("UIStroke")
npStroke.Color = COLORS.BorderSubtle
npStroke.Thickness = 1
npStroke.Parent = NowPlayingMenu

local npHeader = Instance.new("Frame")
npHeader.Size = UDim2.new(1, 0, 0, 34)
npHeader.BackgroundColor3 = COLORS.SidebarBg
npHeader.BorderSizePixel = 0
npHeader.Parent = NowPlayingMenu
Instance.new("UICorner", npHeader).CornerRadius = UDim.new(0, 12)

local npTitle = Instance.new("TextLabel")
npTitle.Size = UDim2.new(1, -68, 1, 0)
npTitle.Position = UDim2.new(0, 12, 0, 0)
npTitle.BackgroundTransparency = 1
npTitle.Text = "Now Playing"
npTitle.TextColor3 = COLORS.TextPrimary
npTitle.Font = Enum.Font.GothamBold
npTitle.TextSize = 13
npTitle.TextXAlignment = Enum.TextXAlignment.Left
npTitle.TextTruncate = Enum.TextTruncate.AtEnd
npTitle.Parent = npHeader

local npClose = Instance.new("TextButton")
npClose.Size = UDim2.new(0, 46, 0, 22)
npClose.Position = UDim2.new(1, -54, 0.5, -11)
npClose.BackgroundColor3 = COLORS.InputBg
npClose.Text = "Hide"
npClose.TextColor3 = COLORS.TextSecondary
npClose.Font = Enum.Font.GothamMedium
npClose.TextSize = 11
npClose.Parent = npHeader
Instance.new("UICorner", npClose).CornerRadius = UDim.new(0, 6)

local npTrackName = Instance.new("TextLabel")
npTrackName.Size = UDim2.new(1, -24, 0, 20)
npTrackName.Position = UDim2.new(0, 12, 0, 38)
npTrackName.BackgroundTransparency = 1
npTrackName.Text = "Nothing playing"
npTrackName.TextColor3 = COLORS.TextPrimary
npTrackName.Font = Enum.Font.GothamMedium
npTrackName.TextSize = 12
npTrackName.TextXAlignment = Enum.TextXAlignment.Left
npTrackName.TextTruncate = Enum.TextTruncate.AtEnd
npTrackName.Parent = NowPlayingMenu

-- Seek Bar
local seekTrack = Instance.new("TextButton")
seekTrack.Size = UDim2.new(1, -24, 0, 14)
seekTrack.Position = UDim2.new(0, 12, 0, 60)
seekTrack.BackgroundTransparency = 1
seekTrack.Text = ""
seekTrack.AutoButtonColor = false
seekTrack.Parent = NowPlayingMenu

local seekBarBg = Instance.new("Frame")
seekBarBg.Size = UDim2.new(1, 0, 0, 5)
seekBarBg.Position = UDim2.new(0, 0, 0.5, -2)
seekBarBg.BackgroundColor3 = COLORS.InputBg
seekBarBg.BorderSizePixel = 0
seekBarBg.Parent = seekTrack
Instance.new("UICorner", seekBarBg).CornerRadius = UDim.new(1, 0)

local seekFill = Instance.new("Frame")
seekFill.Size = UDim2.new(0, 0, 1, 0)
seekFill.BackgroundColor3 = COLORS.AccentBlue
seekFill.BorderSizePixel = 0
seekFill.Parent = seekBarBg
Instance.new("UICorner", seekFill).CornerRadius = UDim.new(1, 0)

local timeLabel = Instance.new("TextLabel")
timeLabel.Size = UDim2.new(1, -24, 0, 14)
timeLabel.Position = UDim2.new(0, 12, 0, 74)
timeLabel.BackgroundTransparency = 1
timeLabel.Text = "0:00 / 0:00"
timeLabel.TextColor3 = COLORS.TextSecondary
timeLabel.Font = Enum.Font.Gotham
timeLabel.TextSize = 11
timeLabel.TextXAlignment = Enum.TextXAlignment.Right
timeLabel.Parent = NowPlayingMenu

-- Reusable Draggable Slider Builder
local activeSliderDrag = nil
local function createSlider(parent, labelText, yPos, initialAlpha, onChanged)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -24, 0, 26)
    row.Position = UDim2.new(0, 12, 0, yPos)
    row.BackgroundTransparency = 1
    row.Parent = parent

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0, 66, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.TextColor3 = COLORS.TextSecondary
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 11
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local valLbl = Instance.new("TextLabel")
    valLbl.Size = UDim2.new(0, 38, 1, 0)
    valLbl.Position = UDim2.new(1, -38, 0, 0)
    valLbl.BackgroundTransparency = 1
    valLbl.Text = string.format("%d%%", math.floor(initialAlpha * 100 + 0.5))
    valLbl.TextColor3 = COLORS.TextPrimary
    valLbl.Font = Enum.Font.GothamMedium
    valLbl.TextSize = 11
    valLbl.TextXAlignment = Enum.TextXAlignment.Right
    valLbl.Parent = row

    local hitBtn = Instance.new("TextButton")
    hitBtn.Size = UDim2.new(1, -112, 1, 0)
    hitBtn.Position = UDim2.new(0, 68, 0, 0)
    hitBtn.BackgroundTransparency = 1
    hitBtn.Text = ""
    hitBtn.AutoButtonColor = false
    hitBtn.Parent = row

    local trackBg = Instance.new("Frame")
    trackBg.Size = UDim2.new(1, 0, 0, 5)
    trackBg.Position = UDim2.new(0, 0, 0.5, -2)
    trackBg.BackgroundColor3 = COLORS.InputBg
    trackBg.BorderSizePixel = 0
    trackBg.Parent = hitBtn
    Instance.new("UICorner", trackBg).CornerRadius = UDim.new(1, 0)

    local fill = Instance.new("Frame")
    fill.Size = UDim2.new(math.clamp(initialAlpha, 0, 1), 0, 1, 0)
    fill.BackgroundColor3 = COLORS.AccentBlue
    fill.BorderSizePixel = 0
    fill.Parent = trackBg
    Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 12, 0, 12)
    knob.AnchorPoint = Vector2.new(0.5, 0.5)
    knob.Position = UDim2.new(math.clamp(initialAlpha, 0, 1), 0, 0.5, 0)
    knob.BackgroundColor3 = COLORS.WindowBg
    knob.BorderSizePixel = 0
    knob.Parent = trackBg
    Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)
    local kStroke = Instance.new("UIStroke")
    kStroke.Color = COLORS.AccentBlue
    kStroke.Thickness = 1.5
    kStroke.Parent = knob

    local function setAlpha(alpha, fireCallback)
        alpha = math.clamp(alpha, 0, 1)
        fill.Size = UDim2.new(alpha, 0, 1, 0)
        knob.Position = UDim2.new(alpha, 0, 0.5, 0)
        valLbl.Text = string.format("%d%%", math.floor(alpha * 100 + 0.5))
        if fireCallback and onChanged then
            onChanged(alpha)
        end
    end

    local function updateFromX(inputX)
        local alpha = (inputX - trackBg.AbsolutePosition.X) / math.max(trackBg.AbsoluteSize.X, 1)
        setAlpha(alpha, true)
    end

    trackConnection(hitBtn.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            activeSliderDrag = updateFromX
            updateFromX(input.Position.X)
        end
    end))

    return { setAlpha = setAlpha }
end

local volumeBoxRef
local volumeSlider = createSlider(NowPlayingMenu, "Volume", 92, CONFIG.DefaultVolume, function(alpha)
    CONFIG.DefaultVolume = alpha
    if player then player.Volume = alpha end
    if volumeBoxRef then
        volumeBoxRef.Text = tostring(math.floor(alpha * 100 + 0.5))
    end
end)

local bassSlider = createSlider(NowPlayingMenu, "Bass", 122, bassAlpha, function(alpha)
    bassAlpha = alpha
    if player then ensureEffects(player) end
end)

local distortionSlider = createSlider(NowPlayingMenu, "Distortion", 152, distortionAlpha, function(alpha)
    distortionAlpha = alpha
    if player then ensureEffects(player) end
end)

-- Playback Engine
local function playAssetReliable(assetId, digits, label, preferJsonName, onMetaReady)
    player = ensurePlayer()
    playToken += 1
    local myToken = playToken

    player:Stop()
    player.TimePosition = 0
    player.SoundId = assetId
    player.Volume = CONFIG.DefaultVolume
    player.Looped = CONFIG.Looped
    ensureEffects(player)

    local initialLabel = label or ("Audio " .. (digits or ""))
    npTrackName.Text = initialLabel
    NowPlayingMenu.Visible = true

    task.spawn(function()
        task.spawn(function()
            pcall(function()
                ContentProvider:PreloadAsync({ player })
            end)
        end)
        if myToken ~= playToken or isUnloading then return end

        local deadline = os.clock() + CONFIG.ProbeTimeout
        while not player.IsLoaded and os.clock() < deadline do
            task.wait(0.05)
            if myToken ~= playToken or isUnloading then return end
        end

        player:Play()

        local resolved = initialLabel
        if digits then
            local cached = nameCache[digits]
            if preferJsonName and cached and cached.fromJson and not isPlaceholderName(cached.name) then
                resolved = cached.name
            elseif isPlaceholderName(initialLabel) then
                local ok, info = pcall(function()
                    return MarketplaceService:GetProductInfo(tonumber(digits), Enum.InfoType.Asset)
                end)
                if ok and type(info) == "table" and type(info.Name) == "string" and info.Name ~= "" then
                    resolved = info.Name
                end
                nameCache[digits] = { name = resolved, fromJson = false }
            end
        end

        if myToken == playToken and not isUnloading and onMetaReady then
            onMetaReady(resolved)
        end
    end)
end

local function playCatalogIndex(index)
    local entry = audioCatalog[index]
    if not entry then return end
    currentIndex = index
    playAssetReliable(entry.id, entry.rawId, entry.name, entry.fromJson, function(resolved)
        entry.name = resolved
        if currentIndex == index then
            npTrackName.Text = resolved
        end
    end)
end

trackConnection(player.Ended:Connect(function()
    if isUnloading or player.Looped then return end
    if #audioCatalog > 0 and currentIndex ~= nil then
        local nextIdx = (currentIndex % #audioCatalog) + 1
        playCatalogIndex(nextIdx)
    end
end))

-- Controls Row
local controlsRow = Instance.new("Frame")
controlsRow.Size = UDim2.new(1, -24, 0, 28)
controlsRow.Position = UDim2.new(0, 12, 0, 192)
controlsRow.BackgroundTransparency = 1
controlsRow.Parent = NowPlayingMenu

local function makeCtrlBtn(text, xScale, widthOffset, xOffset, callback)
    local b = Instance.new("TextButton")
    b.Size = UDim2.new(xScale, widthOffset, 1, 0)
    b.Position = UDim2.new(0, xOffset, 0, 0)
    b.BackgroundColor3 = COLORS.InputBg
    b.Text = text
    b.TextColor3 = COLORS.TextPrimary
    b.Font = Enum.Font.GothamMedium
    b.TextSize = 12
    b.Parent = controlsRow
    Instance.new("UICorner", b).CornerRadius = UDim.new(0, 7)
    trackConnection(b.MouseButton1Click:Connect(callback))
    return b
end

local pauseBtn = makeCtrlBtn("Pause", 0.44, 0, 0, function()
    if not player then return end
    if player.IsPaused then
        player:Resume()
    elseif player.IsPlaying then
        player:Pause()
    end
end)

local nextBtn = makeCtrlBtn("Next Song", 0.34, -4, 0, function()
    if #audioCatalog == 0 then return end
    local nextIdx = ((currentIndex or 0) % #audioCatalog) + 1
    playCatalogIndex(nextIdx)
end)
nextBtn.Position = UDim2.new(0.46, 0, 0, 0)

local stopMiniBtn = makeCtrlBtn("Stop", 0.18, 0, 0, function()
    playToken += 1
    if player then player:Stop() end
    npTrackName.Text = "Nothing playing"
    seekFill.Size = UDim2.new(0, 0, 1, 0)
    timeLabel.Text = "0:00 / 0:00"
end)
stopMiniBtn.Position = UDim2.new(0.82, 0, 0, 0)

trackConnection(npClose.MouseButton1Click:Connect(function()
    NowPlayingMenu.Visible = false
end))

-- Scrubbing & Slider Input Handling
local scrubbing = false
local function applyScrub(inputX)
    if not player or player.TimeLength <= 0 then return end
    local alpha = math.clamp((inputX - seekBarBg.AbsolutePosition.X) / math.max(seekBarBg.AbsoluteSize.X, 1), 0, 1)
    player.TimePosition = alpha * player.TimeLength
    seekFill.Size = UDim2.new(alpha, 0, 1, 0)
end

trackConnection(seekTrack.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        scrubbing = true
        applyScrub(input.Position.X)
    end
end))
trackConnection(UserInputService.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        scrubbing = false
        activeSliderDrag = nil
    end
end))
trackConnection(UserInputService.InputChanged:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch then
        if scrubbing then
            applyScrub(input.Position.X)
        end
        if activeSliderDrag then
            activeSliderDrag(input.Position.X)
        end
    end
end))

-- Drag NowPlayingMenu
local npDrag, npDragStart, npStartPos
trackConnection(npHeader.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        npDrag = true
        npDragStart = input.Position
        npStartPos = NowPlayingMenu.Position
    end
end))
trackConnection(UserInputService.InputChanged:Connect(function(input)
    if npDrag and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - npDragStart
        NowPlayingMenu.Position = UDim2.new(npStartPos.X.Scale, npStartPos.X.Offset + delta.X, npStartPos.Y.Scale, npStartPos.Y.Offset + delta.Y)
    end
end))
trackConnection(UserInputService.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        npDrag = false
    end
end))

-- Live Progress Loop
trackConnection(RunService.RenderStepped:Connect(function()
    if isUnloading or not player then return end
    pauseBtn.Text = player.IsPaused and "Resume" or "Pause"
    local len = player.TimeLength
    local pos = player.TimePosition
    if len > 0 then
        if not scrubbing then
            seekFill.Size = UDim2.new(math.clamp(pos / len, 0, 1), 0, 1, 0)
        end
        timeLabel.Text = formatTime(pos) .. " / " .. formatTime(len)
    else
        timeLabel.Text = "0:00 / 0:00"
    end
end))

-- Unload handler
local Main
local function unloadUI()
    isUnloading = true
    testCancelToken += 1
    isTestingAudios = false
    playToken += 1
    activeSliderDrag = nil
    for _, conn in ipairs(connections) do
        pcall(function() conn:Disconnect() end)
    end
    table.clear(connections)
    if player then
        pcall(function()
            player:Stop()
            player:Destroy()
        end)
        player = nil
    end
    if ScreenGui then
        ScreenGui:Destroy()
    end
    notify(CONFIG.Title, "UI unloaded.")
end

-- Main Window
Main = Instance.new("Frame")
Main.Name = "Main"
Main.Size = UDim2.new(0, 620, 0, 410)
Main.Position = UDim2.new(0.5, -310, 0.5, -205)
Main.BackgroundTransparency = 1
Main.Parent = ScreenGui

local WindowClip = Instance.new("Frame")
WindowClip.Size = UDim2.new(1, 0, 1, 0)
WindowClip.BackgroundColor3 = COLORS.WindowBg
WindowClip.BorderSizePixel = 0
WindowClip.ClipsDescendants = true
WindowClip.Parent = Main
Instance.new("UICorner", WindowClip).CornerRadius = UDim.new(0, 14)

local WindowStroke = Instance.new("UIStroke")
WindowStroke.Color = COLORS.BorderSubtle
WindowStroke.Thickness = 1
WindowStroke.Parent = WindowClip

local Sidebar = Instance.new("Frame")
Sidebar.Name = "Sidebar"
Sidebar.Size = UDim2.new(0, 195, 1, 0)
Sidebar.BackgroundColor3 = COLORS.SidebarBg
Sidebar.BackgroundTransparency = 0.25
Sidebar.BorderSizePixel = 0
Sidebar.Parent = WindowClip

local SideDivider = Instance.new("Frame")
SideDivider.Size = UDim2.new(0, 1, 1, 0)
SideDivider.Position = UDim2.new(1, -1, 0, 0)
SideDivider.BackgroundColor3 = COLORS.BorderSubtle
SideDivider.BorderSizePixel = 0
SideDivider.Parent = Sidebar

local LightsFrame = Instance.new("Frame")
LightsFrame.Size = UDim2.new(0, 60, 0, 16)
LightsFrame.Position = UDim2.new(0, 16, 0, 16)
LightsFrame.BackgroundTransparency = 1
LightsFrame.Parent = Sidebar

local function makeDot(color, xOffset, onClick)
    local dot = Instance.new("TextButton")
    dot.Size = UDim2.new(0, 12, 0, 12)
    dot.Position = UDim2.new(0, xOffset, 0, 0)
    dot.BackgroundColor3 = color
    dot.Text = ""
    dot.AutoButtonColor = false
    dot.Parent = LightsFrame
    Instance.new("UICorner", dot).CornerRadius = UDim.new(1, 0)
    if onClick then trackConnection(dot.MouseButton1Click:Connect(onClick)) end
    return dot
end

makeDot(COLORS.Red, 0, unloadUI)
makeDot(COLORS.Yellow, 20, function()
    Main.Visible = false
    notify(CONFIG.Title, "Minimized. Press RightShift to reopen.")
end)
makeDot(COLORS.Green, 40, function()
    local isWide = Main.Size.X.Offset > 620
    local target = isWide and UDim2.new(0, 620, 0, 410) or UDim2.new(0, 720, 0, 480)
    TweenService:Create(Main, TweenInfo.new(0.2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Size = target }):Play()
end)

local SearchBg = Instance.new("Frame")
SearchBg.Size = UDim2.new(1, -28, 0, 32)
SearchBg.Position = UDim2.new(0, 14, 0, 44)
SearchBg.BackgroundColor3 = COLORS.WindowBg
SearchBg.BorderSizePixel = 0
SearchBg.Parent = Sidebar
Instance.new("UICorner", SearchBg).CornerRadius = UDim.new(0, 8)
local SearchStroke = Instance.new("UIStroke")
SearchStroke.Color = COLORS.BorderSubtle
SearchStroke.Thickness = 1
SearchStroke.Parent = SearchBg

local SearchBox = Instance.new("TextBox")
SearchBox.Size = UDim2.new(1, -20, 1, 0)
SearchBox.Position = UDim2.new(0, 10, 0, 0)
SearchBox.BackgroundTransparency = 1
SearchBox.PlaceholderText = "Search audios..."
SearchBox.PlaceholderColor3 = COLORS.TextPlaceholder
SearchBox.Text = ""
SearchBox.TextColor3 = COLORS.TextPrimary
SearchBox.Font = Enum.Font.Gotham
SearchBox.TextSize = 13
SearchBox.TextXAlignment = Enum.TextXAlignment.Left
SearchBox.ClearTextOnFocus = false
SearchBox.Parent = SearchBg

local NavList = Instance.new("Frame")
NavList.Size = UDim2.new(1, -24, 1, -96)
NavList.Position = UDim2.new(0, 12, 0, 88)
NavList.BackgroundTransparency = 1
NavList.Parent = Sidebar

local NavLayout = Instance.new("UIListLayout")
NavLayout.Padding = UDim.new(0, 6)
NavLayout.SortOrder = Enum.SortOrder.LayoutOrder
NavLayout.Parent = NavList

local function addSidebarDivider(text, order)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -8, 0, 20)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.TextColor3 = COLORS.TextSecondary
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.LayoutOrder = order
    lbl.Parent = NavList
end

local Content = Instance.new("Frame")
Content.Name = "Content"
Content.Size = UDim2.new(1, -195, 1, 0)
Content.Position = UDim2.new(0, 195, 0, 0)
Content.BackgroundColor3 = COLORS.WindowBg
Content.BorderSizePixel = 0
Content.Parent = WindowClip

local Titlebar = Instance.new("Frame")
Titlebar.Size = UDim2.new(1, 0, 0, 50)
Titlebar.BackgroundTransparency = 1
Titlebar.Parent = Content

local TitleLabel = Instance.new("TextLabel")
TitleLabel.Size = UDim2.new(1, -36, 1, 0)
TitleLabel.Position = UDim2.new(0, 22, 0, 0)
TitleLabel.BackgroundTransparency = 1
TitleLabel.Text = CONFIG.Title
TitleLabel.TextColor3 = COLORS.TextPrimary
TitleLabel.Font = Enum.Font.GothamBold
TitleLabel.TextSize = 19
TitleLabel.TextXAlignment = Enum.TextXAlignment.Left
TitleLabel.Parent = Titlebar

local dragging, dragStart, startPos
local function beginDrag(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStart = input.Position
        startPos = Main.Position
    end
end
trackConnection(Titlebar.InputBegan:Connect(beginDrag))
trackConnection(Sidebar.InputBegan:Connect(beginDrag))
trackConnection(UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStart
        Main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
    end
end))
trackConnection(UserInputService.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
    end
end))

trackConnection(UserInputService.InputBegan:Connect(function(input, gpe)
    if not gpe and input.KeyCode == CONFIG.ToggleKey and Main and Main.Parent then
        Main.Visible = not Main.Visible
    end
end))

local Pages, NavButtons = {}, {}
local function createPage(name, order)
    local page = Instance.new("ScrollingFrame")
    page.Name = name
    page.Size = UDim2.new(1, -24, 1, -60)
    page.Position = UDim2.new(0, 12, 0, 52)
    page.BackgroundTransparency = 1
    page.BorderSizePixel = 0
    page.ScrollBarThickness = 4
    page.ScrollBarImageColor3 = COLORS.BorderSubtle
    page.AutomaticCanvasSize = Enum.AutomaticSize.Y
    page.CanvasSize = UDim2.new(0, 0, 0, 0)
    page.Visible = false
    page.Parent = Content

    local layout = Instance.new("UIListLayout")
    layout.Padding = UDim.new(0, 10)
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    layout.Parent = page

    local pad = Instance.new("UIPadding")
    pad.PaddingLeft = UDim.new(0, 10)
    pad.PaddingRight = UDim.new(0, 10)
    pad.PaddingTop = UDim.new(0, 4)
    pad.PaddingBottom = UDim.new(0, 14)
    pad.Parent = page

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(1, 0, 0, 32)
    btn.BackgroundColor3 = COLORS.AccentBlue
    btn.BackgroundTransparency = 1
    btn.Text = name
    btn.TextColor3 = COLORS.TextPrimary
    btn.Font = Enum.Font.GothamMedium
    btn.TextSize = 13
    btn.AutoButtonColor = false
    btn.LayoutOrder = order
    btn.Parent = NavList
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 8)

    Pages[name] = page
    NavButtons[name] = btn

    trackConnection(btn.MouseButton1Click:Connect(function()
        for pName, pFrame in pairs(Pages) do pFrame.Visible = (pName == name) end
        for bName, bObj in pairs(NavButtons) do
            local active = (bName == name)
            bObj.BackgroundTransparency = active and 0 or 1
            bObj.TextColor3 = active and COLORS.WindowBg or COLORS.TextPrimary
        end
    end))
    return page
end

local function selectTab(name)
    for pName, pFrame in pairs(Pages) do pFrame.Visible = (pName == name) end
    for bName, bObj in pairs(NavButtons) do
        local active = (bName == name)
        bObj.BackgroundTransparency = active and 0 or 1
        bObj.TextColor3 = active and COLORS.WindowBg or COLORS.TextPrimary
    end
end

local function addSectionHeader(parent, text, order)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, 0, 0, 22)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.TextColor3 = COLORS.TextPrimary
    lbl.Font = Enum.Font.GothamBold
    lbl.TextSize = 15
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.LayoutOrder = order or 1
    lbl.Parent = parent
    return lbl
end

local function addInfoText(parent, text, order)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, 0, 0, 20)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.TextColor3 = COLORS.TextSecondary
    lbl.Font = Enum.Font.Gotham
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.LayoutOrder = order or 1
    lbl.Parent = parent
    return lbl
end

local function addOutlinedButton(parent, text, order, callback, accentColor)
    local color = accentColor or COLORS.AccentBlue
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(1, 0, 0, 34)
    btn.BackgroundColor3 = COLORS.WindowBg
    btn.Text = text
    btn.TextColor3 = color
    btn.Font = Enum.Font.GothamMedium
    btn.TextSize = 13
    btn.LayoutOrder = order or 1
    btn.Parent = parent
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 8)
    local st = Instance.new("UIStroke")
    st.Color = color
    st.Thickness = 1
    st.Parent = btn
    trackConnection(btn.MouseButton1Click:Connect(callback))
    return btn
end

local function addSwitch(parent, labelText, defaultState, order, callback)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 30)
    row.BackgroundTransparency = 1
    row.LayoutOrder = order or 1
    row.Parent = parent

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -60, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.TextColor3 = COLORS.TextPrimary
    lbl.Font = Enum.Font.Gotham
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local state = defaultState
    local track = Instance.new("TextButton")
    track.Size = UDim2.new(0, 44, 0, 24)
    track.Position = UDim2.new(1, -44, 0.5, -12)
    track.BackgroundColor3 = state and COLORS.AccentBlue or COLORS.SwitchOff
    track.Text = ""
    track.AutoButtonColor = false
    track.Parent = row
    Instance.new("UICorner", track).CornerRadius = UDim.new(1, 0)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 20, 0, 20)
    knob.Position = state and UDim2.new(1, -22, 0.5, -10) or UDim2.new(0, 2, 0.5, -10)
    knob.BackgroundColor3 = COLORS.WindowBg
    knob.Parent = track
    Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)

    trackConnection(track.MouseButton1Click:Connect(function()
        state = not state
        TweenService:Create(track, TweenInfo.new(0.15), { BackgroundColor3 = state and COLORS.AccentBlue or COLORS.SwitchOff }):Play()
        TweenService:Create(knob, TweenInfo.new(0.15), { Position = state and UDim2.new(1, -22, 0.5, -10) or UDim2.new(0, 2, 0.5, -10) }):Play()
        callback(state)
    end))
    return row
end

local function addInputRow(parent, labelText, placeholder, initialValue, order, onFocusLost)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, 32)
    row.BackgroundTransparency = 1
    row.LayoutOrder = order or 1
    row.Parent = parent

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(0, 120, 1, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = labelText
    lbl.TextColor3 = COLORS.TextPrimary
    lbl.Font = Enum.Font.Gotham
    lbl.TextSize = 13
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local box = Instance.new("TextBox")
    box.Size = UDim2.new(1, -130, 1, 0)
    box.Position = UDim2.new(0, 130, 0, 0)
    box.BackgroundColor3 = COLORS.InputBg
    box.PlaceholderText = placeholder
    box.PlaceholderColor3 = COLORS.TextPlaceholder
    box.Text = initialValue or ""
    box.TextColor3 = COLORS.TextPrimary
    box.Font = Enum.Font.Gotham
    box.TextSize = 12
    box.TextXAlignment = Enum.TextXAlignment.Left
    box.ClearTextOnFocus = false
    box.Parent = row
    Instance.new("UICorner", box).CornerRadius = UDim.new(0, 8)
    local p = Instance.new("UIPadding")
    p.PaddingLeft = UDim.new(0, 10)
    p.PaddingRight = UDim.new(0, 10)
    p.Parent = box

    trackConnection(box.FocusLost:Connect(function() onFocusLost(box.Text) end))
    return box
end

-- Tabs
addSidebarDivider("Navigation", 1)
local HomePage = createPage("Home", 2)
addSidebarDivider("Library", 3)
local AudiosPage = createPage("audios", 4)
local TestAudiosPage = createPage("test audios", 5)
local MiscPage = createPage("misc", 6)

-- Home Tab
addSectionHeader(HomePage, "Welcome", 1)
addInfoText(HomePage, "Discord: " .. CONFIG.Discord .. "  (" .. CONFIG.OwnerTag .. ")", 2)
addOutlinedButton(HomePage, "Copy Discord Invite", 3, function()
    copyToClipboard(CONFIG.Discord, "Discord invite")
end)

addSectionHeader(HomePage, "Direct Audio ID Player", 4)
local directIdInput = ""
addInputRow(HomePage, "Audio ID", "rbxassetid:// or ID", "", 5, function(val) directIdInput = val end)

addOutlinedButton(HomePage, "Play Audio ID", 6, function()
    local assetId = normalizeAssetId(directIdInput)
    local digits = extractDigits(directIdInput)
    if assetId == "" or not digits then
        notify("Invalid Audio ID", "Enter a valid Roblox audio ID.")
        return
    end
    currentIndex = nil
    local cached = nameCache[digits]
    local startLabel = (cached and not isPlaceholderName(cached.name) and cached.name) or ("Audio " .. digits)
    local preferJson = cached and cached.fromJson or false

    playAssetReliable(assetId, digits, startLabel, preferJson, function(resolved)
        if currentIndex == nil and player and player.SoundId == assetId then
            npTrackName.Text = resolved
        end
    end)
end)

addSwitch(HomePage, "Loop Current Audio", CONFIG.Looped, 7, function(state)
    CONFIG.Looped = state
    if player then player.Looped = state end
end)

volumeBoxRef = addInputRow(HomePage, "Volume (0-100)", "60", tostring(math.floor(CONFIG.DefaultVolume * 100 + 0.5)), 8, function(val)
    local num = tonumber(val)
    if num then
        local alpha = math.clamp(num / 100, 0, 1)
        CONFIG.DefaultVolume = alpha
        if player then player.Volume = alpha end
        volumeSlider.setAlpha(alpha, false)
    end
end)

addOutlinedButton(HomePage, "Show Now Playing Menu", 9, function()
    NowPlayingMenu.Visible = true
end)

-- Audios Tab
addSectionHeader(AudiosPage, "Audio ID Catalog", 1)
local catalogStatus = addInfoText(AudiosPage, "Loading catalog...", 2)

local renderTracks
local function refreshCatalog(showToast)
    local list, err = fetchAudioIdList(CONFIG.AudioJsonUrl)
    if not list then
        catalogStatus.Text = "Error: " .. (err or "Could not fetch IDs")
        if showToast then
            notify("Audio List Error", err or "Could not fetch IDs")
        end
        return
    end
    audioCatalog = list
    catalogStatus.Text = string.format("Loaded %d audios", #audioCatalog)
    if renderTracks then renderTracks(SearchBox.Text) end
end

addOutlinedButton(AudiosPage, "Refresh IDs", 3, function()
    refreshCatalog(true)
end)

local trackRows = {}
local function clearTrackRows()
    for _, r in ipairs(trackRows) do r:Destroy() end
    table.clear(trackRows)
end

renderTracks = function(filterText)
    clearTrackRows()
    local q = (filterText or ""):lower()
    local shown = 0

    for i, entry in ipairs(audioCatalog) do
        if q == "" or entry.name:lower():find(q, 1, true) or entry.rawId:find(q, 1, true) then
            shown += 1
            local row = Instance.new("Frame")
            row.Size = UDim2.new(1, 0, 0, 36)
            row.BackgroundColor3 = COLORS.InputBg
            row.BorderSizePixel = 0
            row.LayoutOrder = 10 + i
            row.Parent = AudiosPage
            Instance.new("UICorner", row).CornerRadius = UDim.new(0, 8)
            table.insert(trackRows, row)

            local nameLbl = Instance.new("TextLabel")
            nameLbl.Size = UDim2.new(1, -158, 1, 0)
            nameLbl.Position = UDim2.new(0, 10, 0, 0)
            nameLbl.BackgroundTransparency = 1
            nameLbl.Text = entry.name
            nameLbl.TextColor3 = COLORS.TextPrimary
            nameLbl.Font = Enum.Font.GothamMedium
            nameLbl.TextSize = 12
            nameLbl.TextXAlignment = Enum.TextXAlignment.Left
            nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
            nameLbl.Parent = row

            local copyBtn = Instance.new("TextButton")
            copyBtn.Size = UDim2.new(0, 56, 0, 26)
            copyBtn.Position = UDim2.new(1, -144, 0.5, -13)
            copyBtn.BackgroundColor3 = COLORS.WindowBg
            copyBtn.Text = "Copy"
            copyBtn.TextColor3 = COLORS.TextPrimary
            copyBtn.Font = Enum.Font.GothamMedium
            copyBtn.TextSize = 11
            copyBtn.Parent = row
            Instance.new("UICorner", copyBtn).CornerRadius = UDim.new(0, 6)
            trackConnection(copyBtn.MouseButton1Click:Connect(function()
                copyToClipboard(entry.rawId, "Audio ID")
            end))

            local playBtn = Instance.new("TextButton")
            playBtn.Size = UDim2.new(0, 76, 0, 26)
            playBtn.Position = UDim2.new(1, -82, 0.5, -13)
            playBtn.BackgroundColor3 = COLORS.AccentBlue
            playBtn.Text = "Play"
            playBtn.TextColor3 = COLORS.WindowBg
            playBtn.Font = Enum.Font.GothamBold
            playBtn.TextSize = 11
            playBtn.Parent = row
            Instance.new("UICorner", playBtn).CornerRadius = UDim.new(0, 6)
            trackConnection(playBtn.MouseButton1Click:Connect(function()
                playCatalogIndex(i)
            end))
        end
    end

    catalogStatus.Text = string.format("Showing %d of %d audios", shown, #audioCatalog)
end

trackConnection(SearchBox:GetPropertyChangedSignal("Text"):Connect(function()
    if renderTracks then renderTracks(SearchBox.Text) end
end))

-- Test Audios Tab (conservative probe to avoid false positives)
addSectionHeader(TestAudiosPage, "Test Audios (Conservative Deleted Checker)", 1)
local testStatusLbl = addInfoText(TestAudiosPage, "Idle — only flags explicit Fetch Failure or zero-length after timeout.", 2)

local brokenRows = {}
local function clearBrokenRows()
    for _, r in ipairs(brokenRows) do r:Destroy() end
    table.clear(brokenRows)
end

local function buildBrokenCopyString()
    local ids = {}
    for _, item in ipairs(brokenAudios) do
        table.insert(ids, item.rawId)
    end
    return table.concat(ids, ",")
end

local function renderBrokenList()
    clearBrokenRows()
    for i, item in ipairs(brokenAudios) do
        local row = Instance.new("Frame")
        row.Size = UDim2.new(1, 0, 0, 36)
        row.BackgroundColor3 = COLORS.InputBg
        row.BorderSizePixel = 0
        row.LayoutOrder = 20 + i
        row.Parent = TestAudiosPage
        Instance.new("UICorner", row).CornerRadius = UDim.new(0, 8)
        table.insert(brokenRows, row)

        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, -78, 1, 0)
        lbl.Position = UDim2.new(0, 10, 0, 0)
        lbl.BackgroundTransparency = 1
        lbl.Text = string.format("%s — %s (%s)", item.rawId, item.name, item.reason)
        lbl.TextColor3 = COLORS.Red
        lbl.Font = Enum.Font.GothamMedium
        lbl.TextSize = 11
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.TextTruncate = Enum.TextTruncate.AtEnd
        lbl.Parent = row

        local copyBtn = Instance.new("TextButton")
        copyBtn.Size = UDim2.new(0, 58, 0, 26)
        copyBtn.Position = UDim2.new(1, -66, 0.5, -13)
        copyBtn.BackgroundColor3 = COLORS.WindowBg
        copyBtn.Text = "Copy"
        copyBtn.TextColor3 = COLORS.TextPrimary
        copyBtn.Font = Enum.Font.GothamMedium
        copyBtn.TextSize = 11
        copyBtn.Parent = row
        Instance.new("UICorner", copyBtn).CornerRadius = UDim.new(0, 6)
        trackConnection(copyBtn.MouseButton1Click:Connect(function()
            copyToClipboard(item.rawId, "Audio ID")
        end))
    end
end

local function probeAudioPlayable(entry, myToken)
    local assetId = entry.id
    local assetIdNum = tonumber(entry.rawId)

    -- 1. Check catalog metadata first; if MarketplaceService says the asset itself is missing/not audio, flag it
    local metaOk, meta = pcall(function()
        return MarketplaceService:GetProductInfo(assetIdNum, Enum.InfoType.Asset)
    end)
    if metaOk and type(meta) == "table" then
        if meta.AssetTypeId and meta.AssetTypeId ~= 3 then
            return false, "Not an audio asset"
        end
    end

    -- 2. Probe streaming in SoundService without short-circuiting on PreloadAsync
    local probe = Instance.new("Sound")
    probe.Volume = 0
    probe.SoundId = assetId
    probe.Parent = SoundService

    local loadedEventFired = false
    local loadedConn = probe.Loaded:Connect(function()
        loadedEventFired = true
    end)

    task.spawn(function()
        pcall(function()
            ContentProvider:PreloadAsync({ probe })
        end)
    end)

    local deadline = os.clock() + CONFIG.ProbeTimeout
    local fetchStatus = Enum.AssetFetchStatus.Loading
    while os.clock() < deadline do
        if myToken ~= testCancelToken or isUnloading then
            break
        end
        local sOk, sVal = pcall(function()
            return ContentProvider:GetAssetFetchStatus(assetId)
        end)
        if sOk and sVal then
            fetchStatus = sVal
        end
        if probe.IsLoaded or loadedEventFired or fetchStatus == Enum.AssetFetchStatus.Success or fetchStatus == Enum.AssetFetchStatus.Failure then
            break
        end
        task.wait(0.1)
    end

    local len = probe.TimeLength
    local loaded = probe.IsLoaded or loadedEventFired

    loadedConn:Disconnect()
    pcall(function()
        probe:Stop()
        probe:Destroy()
    end)

    if myToken ~= testCancelToken or isUnloading then
        return true, nil
    end
    -- Only flag explicit failure or a valid-looking asset that never loaded & has 0 length
    if fetchStatus == Enum.AssetFetchStatus.Failure and not loaded then
        return false, "Fetch failed / Deleted"
    end
    if not loaded and len <= 0 and not metaOk then
        return false, "Unavailable / Timeout"
    end
    return true, nil
end

local runTestBtn
runTestBtn = addOutlinedButton(TestAudiosPage, "Run Test Audios", 3, function()
    if isTestingAudios then
        testCancelToken += 1
        isTestingAudios = false
        runTestBtn.Text = "Run Test Audios"
        testStatusLbl.Text = string.format("Cancelled. Found %d dead/banned.", #brokenAudios)
        return
    end

    if #audioCatalog == 0 then
        notify("Empty Catalog", "Refresh IDs first before testing.")
        return
    end

    isTestingAudios = true
    testCancelToken += 1
    local myToken = testCancelToken
    runTestBtn.Text = "Stop Test"
    table.clear(brokenAudios)
    renderBrokenList()

    task.spawn(function()
        local total = #audioCatalog
        local checked = 0
        local nextIdx = 1
        local lock = false

        local function claimNext()
            while lock do task.wait() end
            lock = true
            local idx = nextIdx
            nextIdx += 1
            lock = false
            return idx
        end

        local workers = math.min(CONFIG.ProbeConcurrency, total)
        local doneWorkers = 0

        for _ = 1, workers do
            task.spawn(function()
                while myToken == testCancelToken and not isUnloading do
                    local idx = claimNext()
                    if idx > total then break end

                    local entry = audioCatalog[idx]
                    local ok, reason = probeAudioPlayable(entry, myToken)
                    if myToken ~= testCancelToken or isUnloading then break end

                    while lock do task.wait() end
                    lock = true
                    checked += 1
                    if not ok then
                        table.insert(brokenAudios, {
                            rawId = entry.rawId,
                            name = entry.name,
                            reason = reason or "Unplayable"
                        })
                    end
                    testStatusLbl.Text = string.format("Testing %d / %d — %d flagged", checked, total, #brokenAudios)
                    lock = false
                end

                while lock do task.wait() end
                lock = true
                doneWorkers += 1
                local finished = (doneWorkers >= workers)
                lock = false

                if finished and myToken == testCancelToken and not isUnloading then
                    isTestingAudios = false
                    runTestBtn.Text = "Run Test Audios"
                    renderBrokenList()
                    testStatusLbl.Text = string.format("Done: %d tested, %d flagged.", total, #brokenAudios)
                    if #brokenAudios > 0 then
                        notify("Test Audios", #brokenAudios .. " IDs flagged (review before removing).")
                    else
                        notify("Test Audios", "No dead/banned audios flagged.")
                    end
                end
            end)
        end
    end)
end, COLORS.Red)

addOutlinedButton(TestAudiosPage, "Copy All Flagged IDs (Comma-Separated)", 4, function()
    if #brokenAudios == 0 then
        notify("No Flagged IDs", "Run Test Audios first.")
        return
    end
    copyToClipboard(buildBrokenCopyString(), #brokenAudios .. " flagged IDs")
end)

-- Misc Tab
addSectionHeader(MiscPage, "Utilities", 1)
addInfoText(MiscPage, "Toggle UI key: RightShift", 2)
addOutlinedButton(MiscPage, "Unload UI", 3, unloadUI, COLORS.Red)

selectTab("Home")
task.spawn(function()
    refreshCatalog(false)
end)
