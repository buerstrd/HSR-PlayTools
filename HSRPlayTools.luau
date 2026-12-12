-- Runs only through the game's own Lua VM after a successful main-thread call.
-- Uses the game UI/input APIs; gameplay values and account data are unchanged.
-- Unity/CS bindings are populated after startup; resolve them dynamically.
getfenv(0)
local okCS, UE = pcall(function() return CS.UnityEngine end)
if not okCS or not UE then return nil end
-- The first successful game Lua call can precede the Unity binding bootstrap.
local bindingsReady = pcall(function()
    assert(UE.PlayerPrefs and UE.PlayerPrefs.GetFloat and UE.PlayerPrefs.GetInt)
    assert(UE.Screen and UE.GameObject and typeof)
    local current = UE.EventSystems.EventSystem.current
    assert(current and not current:Equals(nil) and current.currentInputModule)
    assert(CS.RPG.Client.GlobalVars.s_UIManager)
    assert(CS.RPG.Client.MouseInputController.Instance)
end)
if not bindingsReady then return nil end
local desiredScale = 1.0
-- Currency Wars can display its background without a gyro request.
local activityView = setmetatable({}, {__mode = "v"})

local function observeActivityPage()
    local pageClass = require("Ui.Activity.ActivityPage")
    local onLoad = pageClass._on_load
    if type(onLoad) ~= "function" then return end
    pageClass._on_load = function(self, ...)
        activityView.controller = self
        return onLoad(self, ...)
    end
end

local activityRetryAt
local function isCurrencyWars(page)
    if page ~= "ActivityPage" then
        activityView.panel,activityRetryAt=nil,nil
        return false
    end

    local controller = activityView.controller
    if controller then
        local ok, tab = pcall(controller._get_cur_activity_tab_item, controller)
        if ok and type(tab) == "table" then
            return tab.__name == "GridFightActivityPanel"
        end
    end

    -- Handles a page already open before the observer was installed.
    local panel=activityView.panel
    if panel and not panel:Equals(nil) and panel.activeInHierarchy then return true end
    local now=UE.Time.unscaledTime
    if activityRetryAt and now<activityRetryAt then return false end
    activityRetryAt=now+0.15
    activityView.panel=UE.GameObject.Find("QuestGridFightPanel(Clone)")
    return activityView.panel~=nil
end

-- In the PC layout, light-cone previews can be visible without a gyro request.
local lightConePreviewPages = {
    AvatarMainPage = true,
    LightConeDetailPage = true,
    LightConeReplacePage = true,
    LightConeArchiveDetailPage = true,
    LightConeZoomInPage = true,
    GachaLightConeDetailPage = true,
    NewLightConeDropDialog = true,
}
local lightConePanels = setmetatable({}, {__mode = "k"})
local gyroLightConePanel

local function observeLightConePreviews()
    local panelClass = require("Ui.UI3DSystem.UI3DLightConePanel")
    local setup = panelClass.setup_lightcone
    local swipe = panelClass.swipe_lightcone
    if type(setup) ~= "function" then return end
    panelClass.setup_lightcone = function(panel, ...)
        local results = table.pack(setup(panel, ...))
        lightConePanels[panel] = true
        return table.unpack(results, 1, results.n)
    end
    if type(swipe) == "function" then
        -- Both pointer drag paths and the controller stick dispatch here.
        panelClass.swipe_lightcone = function(panel, ...)
            if panel == gyroLightConePanel then
                local utils = G and G.Utils
                if not (utils and utils.is_gamepad_input and utils.is_gamepad_input()) then return end
            end
            return swipe(panel, ...)
        end
    end
    -- Model collider clicks and page-level taps can both trigger the preview.
    for _, name in ipairs({"_on_click_light_cone", "simple_tap_lightcone"}) do
        local click = panelClass[name]
        if type(click) == "function" then
            panelClass[name] = function(panel, ...)
                if panel == gyroLightConePanel then return end
                return click(panel, ...)
            end
        end
    end
end

local function visibleLightConePreview(page)
    if not page or not lightConePreviewPages[page] then return nil end
    for panel in pairs(lightConePanels) do
        local model = panel._lightcone_material_cmpt
        if model and not model:Equals(nil) and model.isActiveAndEnabled
            and not panel.is_force_hide and not panel._lightcone_need_to_hide then
            return panel
        end
    end
end

local gyroRequestField
local function hasGyroRequest()
    if gyroRequestField == nil then
        local ok, field = pcall(function()
            local flags = CS.System.Enum.Parse(typeof(CS.System.Reflection.BindingFlags), "Instance, NonPublic")
            return typeof(CS.RPG.Client.GyroManager):GetField("_RefCount", flags)
        end)
        gyroRequestField = ok and field or false
    end
    if not gyroRequestField then return false end
    local ok, count = pcall(function()
        local value = gyroRequestField:GetValue(CS.RPG.Client.GyroManager.Instance)
        if type(value) == "number" then return value end
        return value and tonumber(value:ToString())
    end)
    return ok and count ~= nil and count > 0
end

local state = rawget(_G, "__HSR_UI_PLAYTOOLS_V1")
if not state then
    state = {}
    rawset(_G, "__HSR_UI_PLAYTOOLS_V1", state)
end
if state.target == nil then
    state.target = math.max(0.5, math.min(1.5, UE.PlayerPrefs.GetFloat("HSRPlayTools.UIScale", desiredScale)))
end
if state.altToggleMode == nil then
    state.altToggleMode=UE.PlayerPrefs.GetInt("HSRPlayTools.AltToggle",1)==1
end
local gyroPreference = "HSRPlayTools.GyroSimulation"
if state.gyroSimulation == nil then
    state.gyroSimulation = UE.PlayerPrefs.GetInt(gyroPreference, 1) == 1
end
if __HSRMouseCapture then __HSRMouseCapture(state.altToggleMode and -2 or -3) end
if not state.sensitivity then
    state.sensitivity = math.max(0.25, math.min(5, UE.PlayerPrefs.GetFloat("HSRPlayTools.Sensitivity", 3)))
end
if not state.wheelSensitivity then
    state.wheelSensitivity = math.max(0.5, math.min(10, UE.PlayerPrefs.GetFloat("HSRPlayTools.WheelSensitivity", 3)))
end
if __HSRSensitivity then __HSRSensitivity(state.sensitivity, state.wheelSensitivity) end
local function playUISound(buttonType)
    pcall(function()
        local audio = CS.RPG.Client.GlobalVars.s_AudioManager
        local kind = CS.RPG.Client.UIButtonSoundType[buttonType or "CommonClick"]
        local event = audio:GetUIButtonSoundEventByType(kind)
        if event and event ~= "" then audio:PostEvent(event) end
    end)
end

local function syncWindowFocus(focused)
    local application = CS.RPG.Client.RPGApplication.Instance
    if not application then return end

    -- Under PlayCover, Unity can report focus while the macOS window is inactive.
    if application.IsFocus ~= focused then application:OnApplicationFocus(focused) end
end

-- Observe Unity's existing output without changing its logger or filter.
state.consoleLines = state.consoleLines or {}
if not state.consoleCallback then
    local callback = function(message)
        local index=state.consoleNext or 1
        state.consoleLines[index]=message or ""
        state.consoleNext=index%40+1
        state.consoleDirty = true
    end
    local subscribed = pcall(function() UE.Application.logMessageReceived("+", callback) end)
    if subscribed then state.consoleCallback = callback end
end

local function updateAvatarScrolls(page)
    state.avatarCanvases=nil
    if page~="AvatarMainPage" then
        state.avatarRoot,state.avatarScrollRects,state.avatarRetryAt=nil,nil,nil
        return
    end
    local root=state.avatarRoot
    if not root or root:Equals(nil) or not root.activeInHierarchy then
        root=UE.GameObject.Find("AvatarMainPage(Clone)")
        state.avatarRoot=root
    end
    local rects=root and root:GetComponentsInChildren(typeof(UE.UI.ScrollRect),true)
    state.avatarScrollRects=rects
    state.avatarCanvases={}
    state.avatarRetryAt=UE.Time.unscaledTime+((rects and rects.Length>0) and 1 or 0.15)
end

local function transition(object,visible,finished)
    if not object or object:Equals(nil) then return end
    local group=object:GetComponent(typeof(UE.CanvasGroup))
    if not group then
        group=object:AddComponent(typeof(UE.CanvasGroup))
        group.alpha=object.activeSelf and 1 or 0
    end
    group.interactable=visible
    group.blocksRaycasts=visible
    local wasActive=object.activeSelf
    local transform=object.transform
    local collapsedScale=0.97
    local scale=wasActive and transform.localScale.x or collapsedScale
    if visible then
        transform.localScale=UE.Vector3(scale,scale,1)
        object:SetActive(true)
    elseif wasActive then
        group.alpha=1
    end
    state.uiTransitions=state.uiTransitions or {}
    state.uiTransitions[object]={group=group,transform=transform,from=group.alpha,to=visible and 1 or 0,
        scale=scale,collapsedScale=collapsedScale,duration=0.1,
        started=UE.Time.unscaledTime,finished=finished}
end
local function canvasCamera(object)
    local canvas=object:GetComponentInParent(typeof(UE.Canvas))
    if canvas and canvas.renderMode~=UE.RenderMode.ScreenSpaceOverlay then return canvas.worldCamera end
end
local function updateTransitions()
    if not state.uiTransitions then return end
    local now=UE.Time.unscaledTime
    local completed
    for object,animation in pairs(state.uiTransitions) do
        if object:Equals(nil) or animation.group:Equals(nil) then
            state.uiTransitions[object]=nil
        else
            local t=math.max(0,math.min(1,(now-animation.started)/animation.duration))
            local eased=t*t*(3-2*t)
            local targetScale=animation.to==1 and 1 or animation.collapsedScale
            local scale=animation.scale+(targetScale-animation.scale)*eased
            animation.transform.localScale=UE.Vector3(scale,scale,1)
            -- Keep the closing surface opaque so overlapping slider graphics
            -- cannot linger through independently blended transparent layers.
            if animation.to==1 then
                animation.group.alpha=animation.from+(animation.to-animation.from)*eased
            end
            if t>=1 then
                if animation.to==0 then
                    object:SetActive(false)
                    animation.group.alpha=0
                    animation.transform.localScale=UE.Vector3(1,1,1)
                end
                state.uiTransitions[object]=nil
                if animation.finished then
                    completed=completed or {}
                    table.insert(completed,animation.finished)
                end
            end
        end
    end
    if not next(state.uiTransitions) then state.uiTransitions=nil end
    if completed then for _,finished in ipairs(completed) do finished() end end
end
local function rect(name, owner, x, y, w, h)
    local go = UE.GameObject(name, typeof(UE.RectTransform))
    go.transform:SetParent(owner, false)
    local r = go:GetComponent(typeof(UE.RectTransform))
    r.anchorMin = UE.Vector2(0.5, 0.5)
    r.anchorMax = UE.Vector2(0.5, 0.5)
    r.sizeDelta = UE.Vector2(w, h)
    r.anchoredPosition = UE.Vector2(x, y)
    return go
end

local function createOverlay(name, sortingOrder)
    local root = UE.GameObject(name, typeof(UE.RectTransform))
    local canvas = root:AddComponent(typeof(UE.Canvas))
    canvas.renderMode = UE.RenderMode.ScreenSpaceOverlay
    canvas.sortingOrder = sortingOrder
    local scaler = root:AddComponent(typeof(UE.UI.CanvasScaler))
    scaler.uiScaleMode = UE.UI.CanvasScaler.ScaleMode.ScaleWithScreenSize
    scaler.referenceResolution = UE.Vector2(1920, 1080)
    root:AddComponent(typeof(UE.UI.GraphicRaycaster))
    return root
end

local function panelFont()
    local font = state.panelFont
    if font and not font:Equals(nil) then return font end
    font = nil
    local texts = UE.Resources.FindObjectsOfTypeAll(typeof(UE.UI.Text))
    for i = 0, texts.Length - 1 do
        if texts[i].font then
            font = font or texts[i].font
            if string.find(texts[i].text or "", "[\228-\233]") then
                font = texts[i].font
                break
            end
        end
    end
    state.panelFont = font or UE.Resources.GetBuiltinResource(typeof(UE.Font), "Arial.ttf")
    return state.panelFont
end

local function updateGyroEffect(page, lightCone)
    local enabled = page and (lightCone ~= nil or isCurrencyWars(page) or hasGyroRequest())
    __HSRGyroPointer(enabled and 1 or 0)
    return enabled
end

local function savePreferences()
    local now=UE.Time.unscaledTime
    if state.saveRetryAt and now<state.saveRetryAt then return end
    local ok=pcall(function() UE.PlayerPrefs.Save() end)
    state.sliderScalers=nil
    if ok then
        state.saveAt,state.saveRetryAt,state.saveRetryDelay=nil,nil,nil
    else
        state.saveRetryDelay=math.min(30,(state.saveRetryDelay or 0.5)*2)
        state.saveRetryAt=now+state.saveRetryDelay
        state.saveAt=state.saveRetryAt
    end
end

local function scheduleSliderSave()
    state.saveAt=math.max(UE.Time.unscaledTime+0.3,state.saveRetryAt or 0)
end

local function flushSliderChanges()
    if not state.saveAt then return end
    state.sliderScalers=nil
    savePreferences()
end

local function disposeSettings()
    state.consoleVisible=false
    flushSliderChanges()
    if state.settingsLeave then pcall(state.settingsLeave) end
    if __HSRMouseCapture then __HSRMouseCapture(-15) end
    if state.uiTransitions and state.settingsPanels then
        for _,object in ipairs(state.settingsPanels) do state.uiTransitions[object]=nil end
    end
    state.settingsPanels=nil
    state.consoleRefresh=nil
    state.altModeTap=nil
    state.altModeTapTarget=nil
    state.altModeTapAction=nil
    state.menuViewport=nil
    state.settingsMenu=nil
    for _,key in ipairs({"settingsRoot","settingsTab"}) do
        local object=state[key]
        if object then pcall(function()
            if not object:Equals(nil) then
                object:SetActive(false)
                UE.Object.Destroy(object)
            end
        end) end
        state[key]=nil
    end
    state.settingsLeave,state.settingsOpen=nil,nil
    state.playtoolsPageOpen=false
    state.menuTap=nil
end
if not state.settingsUIInitialized then
    disposeSettings()
    -- Recover UI objects left behind when the Lua environment was recreated.
    local objects=UE.Resources.FindObjectsOfTypeAll(typeof(UE.GameObject))
    for i=0,objects.Length-1 do
        local object=objects[i]
        if (object.name=="HSRPlayToolsSettings" or object.name=="HSRPlayToolsMenuEntry")
            and object.scene:IsValid() and object.scene.isLoaded then
            object:SetActive(false)
            UE.Object.Destroy(object)
        end
    end
    state.settingsFramePage=nil
    state.settingsUIInitialized=true
end
local function label(go, text, font)
    local child = rect("Label", go.transform, 0, 0, 420, 44)
    local t = child:AddComponent(typeof(UE.UI.Text))
    t.font, t.fontSize, t.text = font or panelFont(), 22, text
    t.alignment = UE.TextAnchor.MiddleCenter
    t.color = UE.Color(0.196, 0.196, 0.196, 1)
    t.raycastTarget = false
    return t
end

local function preparePanel(object)
    local group=object:AddComponent(typeof(UE.CanvasGroup))
    group.alpha=0
    group.interactable=false
    group.blocksRaycasts=false
    object:SetActive(false)
    table.insert(state.settingsPanels,object)
end

local function createSettings()
    local created=createOverlay("HSRPlayToolsSettings",32700)
    state.settingsRoot=created
    state.settingsPanels={}
    local function button(owner, name, x, y, action, sound)
        local go = rect(name, owner, x, y, 440, 50)
        local image = go:AddComponent(typeof(UE.UI.Image))
        image.color = UE.Color(1, 1, 1, 1)
        -- Unity uGUI default Selectable palette.
        local b = go:AddComponent(typeof(UE.UI.Button))
        b.targetGraphic = image
        b.transition = UE.UI.Selectable.Transition.ColorTint
        local colors = b.colors
        colors.normalColor = UE.Color(1, 1, 1, 1)
        colors.highlightedColor = UE.Color(0.96, 0.96, 0.96, 1)
        colors.pressedColor = UE.Color(0.78, 0.78, 0.78, 1)
        colors.selectedColor = UE.Color(0.96, 0.96, 0.96, 1)
        colors.disabledColor = UE.Color(0.78, 0.78, 0.78, 0.5)
        colors.colorMultiplier, colors.fadeDuration = 1, 0.1
        b.colors = colors
        local t = label(go, name)
        b.onClick:AddListener(function()
            if sound ~= false then playUISound(sound) end
            action()
        end)
        return t
    end
    local function closeButton(owner,x,y,action)
        local text=button(owner,"×",x,y,action,"CommonCancel")
        text.transform.parent:GetComponent(typeof(UE.RectTransform)).sizeDelta=UE.Vector2(44,44)
        text.rectTransform.sizeDelta=UE.Vector2(44,44)
        text.fontSize=30
        return text
    end
    local function slider(owner, name, y, minimum, maximum, step, value, changed)
        local row = rect(name, owner, 0, y, 440, 104)
        local text = label(rect("Caption", row.transform, 0, 30, 440, 44), "")
        local track = rect("Slider", row.transform, 0, -22, 420, 26)
        local background = track:AddComponent(typeof(UE.UI.Image))
        background.color = UE.Color(0.65, 0.65, 0.65, 1)
        local fillArea = rect("FillArea", track.transform, 0, 0, 400, 8)
        local fill = rect("Fill", fillArea.transform, 0, 0, 0, 0)
        fill.transform.anchorMin = UE.Vector2(0, 0)
        fill.transform.anchorMax = UE.Vector2(1, 1)
        fill:AddComponent(typeof(UE.UI.Image)).color = UE.Color(0.35, 0.35, 0.35, 1)
        local handleArea = rect("HandleArea", track.transform, 0, 0, 400, 26)
        local handle = rect("Handle", handleArea.transform, 0, 0, 20, 30)
        local handleImage = handle:AddComponent(typeof(UE.UI.Image))
        handleImage.color = UE.Color(1, 1, 1, 1)
        local control = track:AddComponent(typeof(UE.UI.Slider))
        control.fillRect = fill.transform
        control.handleRect = handle.transform
        control.targetGraphic = handleImage
        -- Only the panel controls fading; slider state changes are immediate.
        control.transition = UE.UI.Selectable.Transition.None
        control.direction = UE.UI.Slider.Direction.LeftToRight
        control.minValue = 0
        control.maxValue = math.floor((maximum-minimum)/step+0.5)
        control.wholeNumbers = true
        control.value = math.floor((value-minimum)/step+0.5)
        local lastSound = -math.huge
        control.onValueChanged:AddListener(function(v)
            local now = UE.Time.unscaledTime
            if now - lastSound >= 0.08 then
                playUISound("SlideClick")
                lastSound = now
            end
            changed(minimum+v*step)
        end)
        return text
    end
    local function panelShadow(object)
        local shadow=object:AddComponent(typeof(UE.UI.Shadow))
        shadow.effectColor=UE.Color(0,0,0,0.3)
        shadow.effectDistance=UE.Vector2(8,-10)
        shadow.useGraphicAlpha=true
    end
    local function switchPanel(previous,nextPanel)
        nextPanel:SetActive(false)
        transition(previous,false,function() transition(nextPanel,true) end)
    end
    local panel = rect("Page", created.transform, 0, 0, 660, 780)
    panel:AddComponent(typeof(UE.UI.Image)).color = UE.Color(0.82, 0.82, 0.82, 1)
    panelShadow(panel)
    label(rect("Title", panel.transform, 0, 350, 440, 50), "HSR PlayTools 设置")
    local scale, sensitivity, wheelSensitivity, altMode, gyroMode
    local function refresh(changed)
        if not changed or changed==wheelSensitivity then
            wheelSensitivity.text = "滚轮灵敏度：" .. string.format("%.1f×", state.wheelSensitivity)
        end
        if not changed or changed==sensitivity then
            sensitivity.text = "鼠标灵敏度：" .. string.format("%.2f×", state.sensitivity)
        end
        if not changed or changed==scale then
            scale.text = "界面缩放：" .. tostring(math.floor(state.target * 100 + 0.5)) .. "%"
        end
        if changed then return end
        state.altToggleMode=__HSRMouseCapture(-12)==1
        altMode.text = "Alt 释放模式：" .. (state.altToggleMode and "按下切换" or "按住释放")
        gyroMode.text = "陀螺仪模拟：" .. (state.gyroSimulation and "开启" or "关闭")
    end
    wheelSensitivity = slider(panel.transform, "WheelSensitivity", 230, 0.5, 10, 0.5, state.wheelSensitivity, function(value)
        state.wheelSensitivity = value
        if __HSRSensitivity then __HSRSensitivity(state.sensitivity, state.wheelSensitivity) end
        UE.PlayerPrefs.SetFloat("HSRPlayTools.WheelSensitivity", value)
        scheduleSliderSave()
        refresh(wheelSensitivity)
    end)
    sensitivity = slider(panel.transform, "Sensitivity", 120, 0.25, 5, 0.25, state.sensitivity, function(value)
        state.sensitivity = value
        if __HSRSensitivity then __HSRSensitivity(state.sensitivity, state.wheelSensitivity) end
        UE.PlayerPrefs.SetFloat("HSRPlayTools.Sensitivity", value)
        scheduleSliderSave()
        refresh(sensitivity)
    end)
    scale = slider(panel.transform, "Scale", 10, 0.5, 1.5, 0.1, state.target, function(value)
        state.target = value
        if state.applyUIScale then state.applyUIScale(true) end
        UE.PlayerPrefs.SetFloat("HSRPlayTools.UIScale", state.target)
        scheduleSliderSave()
        refresh(scale)
    end)
    local lastAltRelease,lastAltTime=-1,-1
    local function toggleAltMode()
        local _,release=__HSRMouseCapture(-13)
        local now=UE.Time.unscaledTime
        if release==lastAltRelease and now-lastAltTime<0.15 then return end
        lastAltRelease,lastAltTime=release,now
        playUISound()
        local toggle=__HSRMouseCapture(-12)~=1
        __HSRMouseCapture(toggle and -2 or -3)
        refresh()
        UE.PlayerPrefs.SetInt("HSRPlayTools.AltToggle",state.altToggleMode and 1 or 0)
        savePreferences()
    end
    local firstOptionY, optionSpacing = -100, 70
    altMode = button(panel.transform,"AltReleaseMode",0,firstOptionY,toggleAltMode,false)
    state.altModeTapTarget=altMode.transform.parent:GetComponent(typeof(UE.RectTransform))
    state.altModeTapAction=toggleAltMode
    gyroMode = button(panel.transform, "GyroSimulation", 0, firstOptionY - optionSpacing, function()
        state.gyroSimulation = not state.gyroSimulation
        if not state.gyroSimulation then
            __HSRGyroPointer(0)
        end
        UE.PlayerPrefs.SetInt(gyroPreference, state.gyroSimulation and 1 or 0)
        savePreferences()
        refresh()
    end)
    local console
    local function createConsole()
        console = rect("UnityConsole", created.transform, 0, 0, 1500, 850)
        console:AddComponent(typeof(UE.UI.Image)).color = UE.Color(0.9, 0.9, 0.9, 1)
        panelShadow(console)
        local consoleTitle=label(rect("Title",console.transform,-490,380,420,44),"Unity控制台")
        consoleTitle.alignment=UE.TextAnchor.MiddleLeft
        local outputArea = rect("Output", console.transform, 0, 10, 1400, 640)
        outputArea:AddComponent(typeof(UE.UI.Image)).color = UE.Color(0.98, 0.98, 0.98, 1)
        outputArea:AddComponent(typeof(UE.UI.RectMask2D))
        local content=rect("Content",outputArea.transform,0,0,1400,640).transform
        content.anchorMin=UE.Vector2(0,1)
        content.anchorMax=UE.Vector2(1,1)
        content.pivot=UE.Vector2(0.5,1)
        content.anchoredPosition=UE.Vector2(0,0)
        content.sizeDelta=UE.Vector2(0,640)
        local output = label(content.gameObject, "")
        output.rectTransform.anchorMin=UE.Vector2(0,1)
        output.rectTransform.anchorMax=UE.Vector2(1,1)
        output.rectTransform.pivot=UE.Vector2(0.5,1)
        output.rectTransform.anchoredPosition=UE.Vector2(0,-12)
        output.rectTransform.sizeDelta=UE.Vector2(-24,616)
        output.alignment = UE.TextAnchor.UpperLeft
        output.fontSize = 17
        output.supportRichText=false
        output.horizontalOverflow = UE.HorizontalWrapMode.Wrap
        output.verticalOverflow = UE.VerticalWrapMode.Overflow
        local scroll=outputArea:AddComponent(typeof(UE.UI.ScrollRect))
        scroll.viewport=outputArea.transform
        scroll.content=content
        scroll.horizontal=false
        scroll.vertical=true
        scroll.movementType=UE.UI.ScrollRect.MovementType.Clamped
        scroll.scrollSensitivity=32
        local function refreshConsole(forceBottom)
            if not console.activeSelf then return end
            local follow=forceBottom or scroll.verticalNormalizedPosition<=0.02
                or content.rect.height<=outputArea.transform.rect.height
            local offset=content.anchoredPosition.y
            local lines=state.consoleLines
            local first=state.consoleNext or 1
            if #lines==40 and first>1 then
                output.text=table.concat(lines,"\n",first,40).."\n"..table.concat(lines,"\n",1,first-1)
            else
                output.text=table.concat(lines,"\n")
            end
            local height=math.max(outputArea.transform.rect.height,output.preferredHeight+24)
            output.rectTransform.sizeDelta=UE.Vector2(-24,height-24)
            content.sizeDelta=UE.Vector2(0,height)
            if follow then scroll.verticalNormalizedPosition=0
            else content.anchoredPosition=UE.Vector2(0,math.max(0,math.min(offset,height-outputArea.transform.rect.height))) end
            state.consoleDirty=false
        end
        closeButton(console.transform,700,380, function()
            state.consoleVisible=false
            switchPanel(console,panel)
        end)
        button(console.transform, "清空", 0, -365, function()
            state.consoleLines={}
            state.consoleNext=1
            scroll:StopMovement()
            refreshConsole(true)
        end)
        preparePanel(console)
        state.consoleRefresh=refreshConsole
    end
    local function showConsole()
        local firstOpen=not console
        if firstOpen then
            local ok,reason=pcall(createConsole)
            if not ok then
                if console then UE.Object.Destroy(console) end
                console=nil
                error(reason)
            end
        end
        state.consoleVisible=true
        console:SetActive(true)
        state.consoleRefresh(firstOpen)
        console.transform:SetAsLastSibling()
        switchPanel(panel,console)
    end
    button(panel.transform, "打开 Unity 控制台", 0, firstOptionY - 2 * optionSpacing, showConsole)
    closeButton(panel.transform,290,350,function()
        if state.settingsLeave then state.settingsLeave() end
    end)
    local version=label(rect("Version",panel.transform,210,-360,180,32),__HSRVersion() .. "@Rd")
    version.rectTransform.sizeDelta=UE.Vector2(180,32)
    version.alignment=UE.TextAnchor.MiddleRight
    version.fontSize=16
    version.color=UE.Color(0.35,0.35,0.35,1)
    local blocker = rect("InputBlocker", created.transform, 0, 0, 3840, 2160)
    blocker:AddComponent(typeof(UE.UI.Image)).color = UE.Color(0,0,0,0)
    blocker.transform:SetAsFirstSibling()
    local function leave()
        state.consoleVisible=false
        flushSliderChanges()
        if not state.playtoolsPageOpen then return end
        transition(panel,false)
        transition(console,false)
        transition(blocker,false,function() __HSRMouseCapture(-15) end)
        state.playtoolsPageOpen = false
    end
    local function openPlayTools()
        if state.playtoolsPageOpen then return end
        playUISound()
        __HSRMouseCapture(-14)
        state.altPressSeen,state.altReleaseSeen=__HSRMouseCapture(-13)
        refresh()
        transition(blocker,true)
        transition(panel,true)
        transition(console,false)
        state.playtoolsPageOpen = true
    end
    preparePanel(panel)
    preparePanel(blocker)
    state.settingsLeave=leave
    created.transform:SetAsLastSibling()
    return openPlayTools
end

local function updateSettings(page)
    if state.settingsTab or state.settingsRoot then disposeSettings() end
    if page~="MobilePhonePage" then return end
    local menu=UE.GameObject.Find("MobilePhoneMainPage(Clone)")
    if not menu or not menu.activeInHierarchy then return end
    local appList = menu.transform:Find("Content/Content/LeftPlane/AppListMask/AppList/Viewport/Content")
    if not appList then return end
    local template
    for i=0,appList.childCount-1 do
        local candidate=appList:GetChild(i)
        if candidate.name=="PhoneAppIconItem(Clone)" then template=candidate; break end
    end
    if not template then return end
    local tab = UE.Object.Instantiate(template.gameObject, appList, false)
    state.settingsTab=tab
    tab.name = "HSRPlayToolsMenuEntry"
    local tr=tab.transform
    tr.anchoredPosition = UE.Vector2(324,-648)
    local nativeButton=tab:GetComponent(typeof(UE.UI.Button))
    nativeButton.onClick=UE.UI.Button.ButtonClickedEvent()

    -- Keep AppName and HintBg on the cloned AnimatorButton hierarchy.
    local caption=tr:Find("Root/AppName"):GetComponent(typeof(UE.UI.Text))
    caption.text="增强工具"
    local iconNode=tr:Find("Root/Icon")
    local iconImage=iconNode:GetComponent(typeof(UE.UI.Image))
    local iconColor=iconImage.color
    iconImage.enabled=false
    iconNode:GetComponent(typeof(UE.UI.Mask)).enabled=false
    iconNode:Find("Mask").gameObject:SetActive(false)
    local icon=label(rect("PlayToolsIcon",iconNode,0,0,88,56),"HSR+",caption.font)
    icon.fontSize=28
    icon.fontStyle=UE.FontStyle.Bold
    icon.color=iconColor
    icon.raycastTarget=false
    local redDot=tr:Find("Root/RedDot")
    if redDot and not redDot:Equals(nil) then redDot.gameObject:SetActive(false) end

    local scroll=appList:GetComponentInParent(typeof(UE.UI.ScrollRect))
    state.menuViewport=scroll and scroll.viewport or appList.parent
    state.settingsMenu=menu
    local openPanel
    local function open()
        if state.settingsTab~=tab or state.playtoolsPageOpen then return end
        local success,reason=pcall(function()
            if not openPanel then openPanel=createSettings() end
            openPanel()
        end)
        if not success then
            disposeSettings()
            error(reason)
        end
    end
    nativeButton.onClick:AddListener(open)
    state.settingsOpen=open
end

local function invokeHoverButton(button,name,value)
    local cache=state.hoverCache
    local methodsForType=cache and cache.methods[button]
    if not methodsForType then
        local kind=button:GetType()
        local typeName=kind.FullName
        state.hoverButtonMethods=state.hoverButtonMethods or {}
        methodsForType=state.hoverButtonMethods[typeName]
        if not methodsForType then
            methodsForType={kind=kind}
            state.hoverButtonMethods[typeName]=methodsForType
        end
        if cache then cache.methods[button]=methodsForType end
    end
    local method=methodsForType[name]
    if method==false then return nil end
    if not method then
        local flags=CS.System.Enum.Parse(typeof(CS.System.Reflection.BindingFlags),"Instance, Public, NonPublic")
        local methods=methodsForType.kind:GetMethods(flags)
        local count=value==nil and 0 or 1
        for j=0,methods.Length-1 do
            if methods[j].Name==name and methods[j]:GetParameters().Length==count then method=methods[j];break end
        end
        methodsForType[name]=method or false
        if not method then return nil end
    end
    local count=value==nil and 0 or 1
    state.hoverInvokeArgs=state.hoverInvokeArgs or {}
    local args=state.hoverInvokeArgs[count]
    if not args then
        args=CS.System.Array.CreateInstance(typeof(CS.System.Object),count)
        state.hoverInvokeArgs[count]=args
    end
    if value~=nil then args[0]=value end
    local result=method:Invoke(button,CS.System.Reflection.BindingFlags.Default,nil,args,nil)
    if count==1 then args[0]=nil end
    return result
end

local function applyUIScale(dragging)
    -- Share a snapshot only during a slider gesture. Layout changes invalidate it.
    if not dragging then state.sliderScalers=nil end
    local scalers=state.sliderScalers
    if not scalers then
        local ok, found = pcall(function()
            return UE.Resources.FindObjectsOfTypeAll(typeof(UE.UI.CanvasScaler))
        end)
        if not ok or not found then return false end
        scalers=found
        -- Only a fresh, complete snapshot can retire process-wide originals.
        if not dragging and __HSRScaleSweep and __HSRScaleSweep("begin")==1 then
            pcall(function()
                for i=0,scalers.Length-1 do
                    __HSRScaleSweep(scalers[i]:GetInstanceID())
                end
                __HSRScaleSweep("commit")
            end)
        end
        if dragging then state.sliderScalers=scalers end
    end
    local complete=true
    for i = 0, scalers.Length - 1 do
        local scaler = scalers[i]
        local ok=pcall(function()
            if not scaler.isActiveAndEnabled then return end
            local scene = scaler.gameObject.scene
            if not scene:IsValid() or not scene.isLoaded then return end
            local canvas = scaler:GetComponent(typeof(UE.Canvas))
            -- Exclude world-space labels and nested canvas scalers.
            if not canvas or not canvas.isRootCanvas or canvas.renderMode == UE.RenderMode.WorldSpace then return end
            -- Plugin overlays keep the same layout whether created before or after this pass.
            local name = scaler.gameObject.name
            if name == "HSRPlayToolsSettings" then return end
            local id = scaler:GetInstanceID()
            local mode
            if scaler.uiScaleMode == UE.UI.CanvasScaler.ScaleMode.ConstantPixelSize then mode = 0
            elseif scaler.uiScaleMode == UE.UI.CanvasScaler.ScaleMode.ScaleWithScreenSize then mode = 1 end
            if mode ~= 0 and mode ~= 1 then return end
            if not __HSRScaleBaseline then return end
            local reference = scaler.referenceResolution
            local bx, by, bf = __HSRScaleBaseline(id, mode, reference.x, reference.y, scaler.scaleFactor)
            if not bx then return end
            if mode == 1 then
                local x,y=bx/state.target,by/state.target
                if math.abs(reference.x-x)>0.0001 or math.abs(reference.y-y)>0.0001 then
                    scaler.referenceResolution=UE.Vector2(x,y)
                end
            elseif math.abs(scaler.scaleFactor-bf*state.target)>0.000001 then
                scaler.scaleFactor=bf*state.target
            end
        end)
        if not ok then complete=false end
    end
    return complete
end

local function refreshScale(dragging)
    if applyUIScale(dragging) then
        state.scaleRetryAt,state.scaleRetryDelay=nil,nil
    else
        state.sliderScalers=nil
        state.scaleRetryDelay=math.min(5,(state.scaleRetryDelay or 0.125)*2)
        state.scaleRetryAt=UE.Time.unscaledTime+state.scaleRetryDelay
    end
end
state.applyUIScale=refreshScale

-- Raycast every visible frame. Rebuild parent lists periodically for pooled
-- controls and immediately on target, page or direct parent changes.
local function hoverComponents(target,page)
    local cache=state.hoverCache
    local now=UE.Time.unscaledTime
    local parent=target.transform.parent
    if not cache or cache.target~=target or cache.page~=page or cache.parent~=parent or now>=cache.expires then
        cache={target=target,page=page,parent=parent,expires=now+0.1,methods={},
            buttons=target:GetComponentsInParent(typeof(CS.RPG.Client.AnimatorButton))}
        state.hoverCache=cache
    end
    return cache
end

-- Keep the nearest enabled handler group, including all handlers on that node.
-- The hover cache expires on target changes and after 100 ms.
local function dispatchScroll(target,wheel)
    if state.scrollMethod==nil then
        state.scrollContract=typeof(UE.EventSystems.IScrollHandler)
        state.scrollMethod=state.scrollContract:GetMethod("OnScroll") or false
        state.scrollArgs=CS.System.Array.CreateInstance(typeof(CS.System.Object),1)
    end
    if not state.scrollMethod then return end
    local cache=state.hoverCache
    cache.scrollGroups=cache.scrollGroups or {}
    state.cursorEvent.scrollDelta=wheel
    local node=target.transform
    while node do
        local group=cache.scrollGroups[node]
        if not group then
            group={}
            local components=node:GetComponents(typeof(UE.Component))
            for j=0,components.Length-1 do
                local handler=components[j]
                if handler and state.scrollContract:IsAssignableFrom(handler:GetType()) then
                    group[#group+1]={handler=handler,behaviour=typeof(UE.Behaviour):IsAssignableFrom(handler:GetType())}
                end
            end
            cache.scrollGroups[node]=group
        end
        local handled=false
        for _,entry in ipairs(group) do
            local handler=entry.handler
            if not handler:Equals(nil) and (not entry.behaviour or handler.isActiveAndEnabled) then
                state.scrollArgs[0]=state.cursorEvent
                state.scrollMethod:Invoke(handler,CS.System.Reflection.BindingFlags.Default,nil,state.scrollArgs,nil)
                handled=true
            end
        end
        if handled then break end
        node=node.parent
    end
    state.scrollArgs[0]=nil
end

local function setRotationBlocked(blocked)
    if (state.avatarRotationBlocked or false)==blocked then return end
    require("Logic.NotifyManager").notify(CS.RPG.Client.NotifyType.UIUnLockCameraRotation,not blocked)
    state.avatarRotationBlocked=blocked
end

local function clearHover()
    if state.pointerHadTarget and state.pointerHoverMethod and state.runtimeModule then
        state.pointerHoverArgs[1]=nil
        pcall(function()
            state.pointerHoverMethod:Invoke(state.runtimeModule,CS.System.Reflection.BindingFlags.Default,nil,state.pointerHoverArgs,nil)
        end)
    end
    state.pointerHadTarget=false
    local button=state.activeHoverAnimator
    if button and not button:Equals(nil) and state.cursorEvent then
        pcall(invokeHoverButton,button,"OnPointerExit",state.cursorEvent)
    end
    state.activeHoverAnimator,state.pendingHoverAnimator,state.hoverCache=nil,nil,nil
    local current=state.runtimeEvents
    if state.hoverSelectedObject and current and not current:Equals(nil)
        and current.currentSelectedGameObject==state.hoverSelectedObject then
        local previous=state.hoverPreviousSelection
        if previous and previous:Equals(nil) then previous=nil end
        current:SetSelectedGameObject(previous)
    end
    state.hoverSelectedObject,state.hoverPreviousSelection=nil,nil
end

-- Route free-cursor HUD clicks through the UI only, using the actual event
-- coordinates even if both edges arrive before the next Unity frame.
local function clickHUD(current,x,y,u,v)
    local event=UE.EventSystems.PointerEventData(current)
    local hits=state.pressHits or CS.System.Collections.Generic.List(typeof(UE.EventSystems.RaycastResult))()
    local down=typeof(UE.EventSystems.IPointerDownHandler)
    local click=typeof(UE.EventSystems.IPointerClickHandler)
    local w,h=UE.Screen.width,UE.Screen.height
    local function target(px,py)
        event.position=UE.Vector2(px*w,py*h)
        hits:Clear()
        current:RaycastAll(event,hits)
        if hits.Count==0 then return end
        event.pointerCurrentRaycast=hits[0]
        local object=hits[0].gameObject
        local handler=object:GetComponentInParent(down) or object:GetComponentInParent(click)
        return handler and handler.gameObject
    end
    local button=target(x,y)
    if not button or button:Equals(nil) then return end
    event.pressPosition=event.position
    event.pointerPressRaycast=event.pointerCurrentRaycast
    if target(u,v)~=button then return end
    local releasePosition,releaseHit=event.position,event.pointerCurrentRaycast
    event.clickCount=1
    event.eligibleForClick=true
    event.pointerPress=button
    event.pointerId=-1
    -- The minimap binds short-down on a sibling component of the Button.
    -- Deliver each stage to every active handler on the same GameObject.
    local args=CS.System.Array.CreateInstance(typeof(CS.System.Object),1)
    args[0]=event
    local function dispatch(contract,name)
        if button:Equals(nil) or not button.activeInHierarchy then return end
        local handlers=button:GetComponents(contract)
        local method=contract:GetMethod(name)
        for i=0,handlers.Length-1 do
            local handler=handlers[i]
            if handler and not handler:Equals(nil) and handler.isActiveAndEnabled then
                method:Invoke(handler,CS.System.Reflection.BindingFlags.Default,nil,args,nil)
            end
        end
    end
    event.position=event.pressPosition
    event.pointerCurrentRaycast=event.pointerPressRaycast
    dispatch(down,"OnPointerDown")
    event.position,event.pointerCurrentRaycast=releasePosition,releaseHit
    dispatch(typeof(UE.EventSystems.IPointerUpHandler),"OnPointerUp")
    if event.eligibleForClick then dispatch(click,"OnPointerClick") end
end

local function worldWantsHiddenCursor(ui, page)
    if CS.RPG.Client.UIUtils.IsAdventurePhase~=true then return false end
    local top = ui:TopPage()
    -- TopPage can still be the exploration HUD while a dialog is above it.
    return top~=nil and tostring(top.Name)==page and top.IsHideCursor==true and ui:IsMazeMainPage(top)
end

-- Use the native cursor controller for Alt/UI state; macOS capture supplies
-- relative movement where iOS Cursor.lockState is ineffective.
if type(rawget(_G,"__HSRNativeInputFrame"))~="function" then
    pcall(observeActivityPage)
    pcall(observeLightConePreviews)
    local frameTouches={}
    rawset(_G, "__HSRNativeInputFrame", function()
        if not __HSRMouseCapture then
            gyroLightConePanel = nil
            return
        end
        if state.saveAt and UE.Time.unscaledTime>=state.saveAt then flushSliderChanges() end
        local focused=__HSRWindowFocused()==1
        pcall(syncWindowFocus,focused)
        if not focused then
            pcall(setRotationBlocked,false)
            if not state.background then
                state.background=true
                state.menuTap,state.altModeTap,state.uiPointerGesture=nil,nil,false
                gyroLightConePanel=nil
                __HSRGyroPointer(0)
                __HSRMouseCapture(-5)
                __HSRMouseCapture(-8)
                pcall(clearHover)
            end
            if state.uiTransitions then pcall(updateTransitions) end
            return
        end
        local ok = pcall(function()
            if state.background then
                state.background=false
                state.layoutWidth=nil
                if state.playtoolsPageOpen then
                    state.altPressSeen,state.altReleaseSeen=__HSRMouseCapture(-13)
                end
            end
            local tabWheel = UE.Input.GetKey(UE.KeyCode.Tab)
            local escapeHeld = UE.Input.GetKey(UE.KeyCode.Escape)
            local ui = CS.RPG.Client.GlobalVars.s_UIManager
            local cursor = CS.RPG.Client.MouseInputController.Instance
            local current = UE.EventSystems.EventSystem.current
            if current and current:Equals(nil) then current=nil end
            if ui and ui:Equals(nil) then ui=nil end
            if cursor and cursor:Equals(nil) then cursor=nil end
            local module = current and current.currentInputModule
            if module and module:Equals(nil) then module=nil end
            local page = ui and tostring(ui:TopPageDialogName())
            local loginPage = page and string.find(page,"GameStartup",1,true)==1 or false
            local sessionChanged = page and state.runtimeLoginPage~=nil and state.runtimeLoginPage~=loginPage
            if sessionChanged or state.runtimeUI~=ui or state.runtimeEvents~=current or state.runtimeModule~=module or state.runtimeCursor~=cursor then
                -- Login can reuse the manager and EventSystem. Balance our force-show
                -- request before discarding its owner and rebuilding session caches.
                if state.playtoolsAltPage then
                    pcall(function()
                        local previous=state.runtimeCursor or cursor
                        if previous and not previous:Equals(nil) then previous:CloseForceShowCursor() end
                        if ui then ui:UpdateCursorState() end
                    end)
                end
                pcall(setRotationBlocked,false)
                __HSRMouseCapture(-10)
                pcall(clearHover)
                disposeSettings()
                state.cursorEvent=nil
                state.cursorHits=nil
                state.pressEvent=nil
                state.pressHits=nil
                state.hoverCache=nil
                state.pointerHadTarget=false
                state.pointerHoverMethod=nil
                state.pointerHoverArgs=nil
                state.scrollMethod,state.scrollContract,state.scrollArgs=nil,nil,nil
                state.pendingHoverAnimator=nil
                state.activeHoverAnimator=nil
                state.hoverSelectedObject=nil
                state.hoverPreviousSelection=nil
                state.uiPointerGesture=false
                state.uiGesturePage=nil
                state.avatarRoot,state.avatarScrollRects,state.avatarRetryAt,state.avatarCanvases=nil,nil,nil,nil
                state.layoutPage,state.layoutWidth=nil,nil
                state.settingsFramePage=nil
                state.menuRetryAt=nil
                state.cursorRetryAt=nil
                state.cursorRetryDelay=nil
                state.playtoolsAltPage=nil
                state.nativeCursorReady=nil
                state.cursorStyleRequested=nil
                state.hoverButtonMethods=nil
                state.hoverInvokeArgs=nil
                state.runtimeUI,state.runtimeEvents,state.runtimeModule,state.runtimeCursor=ui,current,module,cursor
                if state.consoleCallback then
                    pcall(function() UE.Application.logMessageReceived("-",state.consoleCallback) end)
                    pcall(function() UE.Application.logMessageReceived("+",state.consoleCallback) end)
                end
            end
            if page then state.runtimeLoginPage=loginPage end
            if not ui or not cursor or not current or not module then
                __HSRMouseCapture(-18)
                __HSRMouseCapture(-5)
                gyroLightConePanel = nil
                updateGyroEffect(nil)
                updateTransitions()
                __HSRMouseCapture(-8)
                return
            end
            local gameInputAvailable = not loginPage and not module.IsShowSDKUI and not state.playtoolsPageOpen
            local worldHUD = gameInputAvailable and worldWantsHiddenCursor(ui, page)
            local worldInput = worldHUD and not tabWheel and not escapeHeld
            local x,y,u,v=__HSRMouseCapture(worldInput and -17 or -18)
            local sameHUD=state.hudPage==page
            state.hudPage=worldInput and page or nil
            if x and sameHUD then
                __HSRMouseCapture(-19)
                clickHUD(current,x,y,u,v)
                return
            end
            local sceneMouseMode = worldInput and (state.playtoolsAltPage==page or cursor.UseCursorMode==false)
            local alt = __HSRMouseCapture(sceneMouseMode and -6 or -5)==1
            if state.playtoolsAltPage and (not alt or not worldInput or state.playtoolsAltPage~=page) then
                cursor:CloseForceShowCursor()
                state.playtoolsAltPage=nil
                ui:UpdateCursorState()
                if worldInput then
                    sceneMouseMode = cursor.UseCursorMode==false
                    alt = __HSRMouseCapture(sceneMouseMode and -6 or -5)==1
                end
            end
            if sceneMouseMode and not state.firstWorldEntered then
                state.firstWorldEntered=__HSRMouseCapture(-11)==1
                alt=__HSRMouseCapture(-1)==1
            end
            local gyroEligible = state.gyroSimulation and page~="" and gameInputAvailable
                and not worldHUD and not tabWheel
            local gyroPage = gyroEligible and page or nil
            local lightConePreview = visibleLightConePreview(gyroPage)
            gyroLightConePanel = updateGyroEffect(gyroPage, lightConePreview) and lightConePreview or nil
            if gyroLightConePanel then
                pcall(function()
                    -- The stock gyro callback takes the horizontal tilt in card coordinates.
                    local gravity = CS.RPG.Client.GyroManager.Instance.Gravity
                    gyroLightConePanel:set_lightcone_rot(-gravity.x)
                end)
            end
            local width,height=UE.Screen.width,UE.Screen.height
            local resized=state.layoutWidth~=width or state.layoutHeight~=height
            if resized and __HSRMouseDimensions then __HSRMouseDimensions(width,height) end
            if state.playtoolsPageOpen and state.settingsLeave and __HSRMouseCapture(-16)==1 then
                playUISound("CommonCancel")
                state.settingsLeave()
            end
            updateTransitions()
            if state.consoleVisible and state.consoleDirty and state.consoleRefresh and not state.uiTransitions then pcall(state.consoleRefresh) end
            if state.layoutPage~=page or resized then
                state.scaleRetryDelay=nil
                refreshScale(false)
                updateAvatarScrolls(page)
                state.layoutPage,state.layoutWidth,state.layoutHeight=page,width,height
            elseif page=="AvatarMainPage"
                and UE.Time.unscaledTime>=(state.avatarRetryAt or 0) then
                updateAvatarScrolls(page)
            end

            if state.scaleRetryAt and UE.Time.unscaledTime>=state.scaleRetryAt then
                refreshScale(false)
            end

            -- Create the entry immediately on page changes, but wait for late UI templates.
            local menu=state.settingsMenu
            local staleMenu=menu and (menu:Equals(nil) or not menu.activeInHierarchy)
            local missingEntry=page=="MobilePhonePage" and
                (not state.settingsTab or state.settingsTab:Equals(nil))
            if state.settingsFramePage~=page or staleMenu or
                (missingEntry and UE.Time.unscaledTime>=(state.menuRetryAt or 0)) then
                state.settingsFramePage=page
                state.menuRetryAt=nil
                local ready,reason=pcall(updateSettings,page)
                if not ready then disposeSettings() end
                if page=="MobilePhonePage" and not state.settingsTab then
                    state.menuRetryAt=UE.Time.unscaledTime+0.15
                end
                if not ready then error("settings UI: " .. tostring(reason)) end
            end
            local mousePoint
            if state.playtoolsPageOpen then
                local press,release=__HSRMouseCapture(-13)
                local target=state.altModeTapTarget
                if (press~=state.altPressSeen or state.altModeTap) and target and not target:Equals(nil)
                    and target.gameObject.activeInHierarchy and not module.IsShowSDKUI then
                    mousePoint=UE.Input.mousePosition
                    local point=UE.Vector2(mousePoint.x,mousePoint.y)
                    if press~=state.altPressSeen then
                        state.altModeTap=nil
                        if UE.RectTransformUtility.RectangleContainsScreenPoint(target,point,nil) then
                            state.altModeTap={x=point.x,y=point.y}
                        end
                    end
                    local tap=state.altModeTap
                    if tap and (point.x-tap.x)^2+(point.y-tap.y)^2>400 then state.altModeTap=nil end
                    if release~=state.altReleaseSeen then
                        if state.altModeTap and UE.RectTransformUtility.RectangleContainsScreenPoint(target,point,nil)
                            and state.altModeTapAction then state.altModeTapAction() end
                        state.altModeTap=nil
                    end
                else state.altModeTap=nil end
                state.altPressSeen,state.altReleaseSeen=press,release
            else state.altModeTap=nil end

            local touches=UE.Input.touchCount
            for i=1,touches do frameTouches[i]=UE.Input.GetTouch(i-1) end
            for i=#frameTouches,touches+1,-1 do frameTouches[i]=nil end
            -- Real taps on PlayTools-owned tiles; drag gestures remain scrolling.
            if page=="MobilePhonePage" and not state.playtoolsPageOpen and state.settingsTab
                and not state.settingsTab:Equals(nil) and not module.IsShowSDKUI then
                local entry=state.settingsTab.transform
                local camera=touches>0 and canvasCamera(entry)
                local function contains(rect,point)
                    return rect and not rect:Equals(nil)
                        and UE.RectTransformUtility.RectangleContainsScreenPoint(rect,point,camera)
                end
                for i=1,touches do
                    local touch=frameTouches[i]
                    local point=touch.position
                    if touch.phase==UE.TouchPhase.Began then
                        state.menuTap=nil
                        if contains(state.menuViewport,point) then
                            if contains(entry,point) then
                                state.menuTap={id=touch.fingerId,x=point.x,y=point.y,target=entry,action=state.settingsOpen}
                            end
                        end
                    elseif state.menuTap and state.menuTap.id==touch.fingerId then
                        local tap=state.menuTap
                        if (point.x-tap.x)^2+(point.y-tap.y)^2>400 or touch.phase==UE.TouchPhase.Canceled then
                            state.menuTap=nil
                        elseif touch.phase==UE.TouchPhase.Ended then
                            state.menuTap=nil
                            if contains(tap.target,point) and contains(state.menuViewport,point) and tap.action then tap.action() end
                        end
                    end
                end
            else state.menuTap=nil end

            -- Suppress model rotation while the pointer owns a scroll gesture.
            local overScroll=false
            if page=="AvatarMainPage" and state.avatarScrollRects then
                local point=touches>0 and frameTouches[1].position or UE.Input.mousePosition
                local screenPoint=UE.Vector2(point.x,point.y)
                if touches==0 then mousePoint=point end
                for i=0,state.avatarScrollRects.Length-1 do
                    local scroll=state.avatarScrollRects[i]
                    if not scroll or scroll:Equals(nil) then
                        state.avatarRetryAt=0
                    elseif scroll.isActiveAndEnabled then
                        local rect=scroll.viewport or scroll.transform
                        local canvas=state.avatarCanvases[i]
                        if canvas==nil or (canvas and canvas:Equals(nil)) then
                            canvas=scroll:GetComponentInParent(typeof(UE.Canvas))
                            state.avatarCanvases[i]=canvas or false
                        end
                        local camera
                        if canvas and canvas.renderMode~=UE.RenderMode.ScreenSpaceOverlay then camera=canvas.worldCamera end
                        if UE.RectTransformUtility.RectangleContainsScreenPoint(rect,screenPoint,camera) then overScroll=true;break end
                    end
                end
            end
            -- A gesture starting on an interactive UI element owns the pointer
            -- until release, even when dragged beyond the original element.
            local pointerHeld = UE.Input.GetMouseButton(0)
            local pointerBegan = UE.Input.GetMouseButtonDown(0)
            for i=1,touches do
                local touch=frameTouches[i]
                if touch.phase==UE.TouchPhase.Began then pointerBegan=true end
                if touch.phase~=UE.TouchPhase.Ended and touch.phase~=UE.TouchPhase.Canceled then pointerHeld=true end
            end
            if state.uiGesturePage~=page then
                state.uiPointerGesture=false
                state.uiGesturePage=page
            end
            if pointerBegan then
                local hitUI=false
                local function hitControl(position)
                    if not state.pressEvent then
                        state.pressHits=CS.System.Collections.Generic.List(typeof(UE.EventSystems.RaycastResult))()
                        state.pressEvent=UE.EventSystems.PointerEventData(current)
                    end
                    local event,hits=state.pressEvent,state.pressHits
                    event.position=UE.Vector2(position.x,position.y)
                    hits:Clear()
                    current:RaycastAll(event,hits)
                    if hits.Count>0 then
                        local object=hits[0].gameObject
                        local selectable=object:GetComponentInParent(typeof(UE.UI.Selectable))
                        local scroll=object:GetComponentInParent(typeof(UE.UI.ScrollRect))
                        return (selectable and selectable.isActiveAndEnabled) or
                            (scroll and scroll.isActiveAndEnabled) or false
                    end
                    return false
                end
                if touches>0 then
                    for i=1,touches do
                        local touch=frameTouches[i]
                        if touch.phase==UE.TouchPhase.Began and hitControl(touch.position) then hitUI=true end
                    end
                else hitUI=hitControl(mousePoint or UE.Input.mousePosition) end
                state.uiPointerGesture=state.uiPointerGesture or hitUI
            end
            if not pointerHeld and not pointerBegan then state.uiPointerGesture=false end
            if alt and sceneMouseMode and not state.playtoolsAltPage then
                cursor:ForceShowCursor()
                state.playtoolsAltPage=page
            end
            local immersive = sceneMouseMode and not alt
                and not (state.uiPointerGesture or overScroll)
            -- Combine gesture, warp and pre-capture locks before notifying Unity.
            local warping,canCapture=__HSRMouseCapture(-9)
            local blocked=state.uiPointerGesture or overScroll or warping==1
                or (immersive and canCapture==1) or false
            setRotationBlocked(blocked)
            local _, captured = __HSRMouseCapture(immersive and 1 or 0)
            -- Pointer events belong to the EventSystem, independently of artwork.
            if not state.cursorEvent then
                state.cursorEvent=UE.EventSystems.PointerEventData(current)
                state.cursorHits=CS.System.Collections.Generic.List(typeof(UE.EventSystems.RaycastResult))()
            end
            -- Artwork failure must never stop hover dispatch or other input work.
            if not state.nativeCursorReady and __HSRCursorImage
                and UE.Time.unscaledTime>=(state.cursorRetryAt or 0) then
                state.cursorRetryDelay=math.min(5,(state.cursorRetryDelay or 0.25)*2)
                state.cursorRetryAt=UE.Time.unscaledTime+state.cursorRetryDelay
                pcall(function()
                    -- The native cursor survives UI and Lua environment changes.
                    if __HSRCursorImage()==1 then state.nativeCursorReady=true; return end
                    local flags=CS.System.Enum.Parse(typeof(CS.System.Reflection.BindingFlags),"Instance, Static, Public, NonPublic")
                    if not state.cursorStyleRequested then cursor:SetCursorSprite();state.cursorStyleRequested=true end
                    local field=cursor:GetType():GetField("_Mouse64IconSharedAsset",flags)
                    local asset=field and field:GetValue(cursor)
                    local texture=asset and asset:Get()
                    if asset and (not texture or texture:Equals(nil)) then
                        texture=asset:Load()
                    end
                    if texture and not texture:Equals(nil) then
                        local active=UE.RenderTexture.active
                        local rt=UE.RenderTexture.GetTemporary(texture.width,texture.height,0)
                        local copy=nil
                        local converted,png=pcall(function()
                            UE.Graphics.Blit(texture,rt)
                            UE.RenderTexture.active=rt
                            copy=UE.Texture2D(texture.width,texture.height,UE.TextureFormat.RGBA32,false)
                            copy:ReadPixels(UE.Rect(0,0,texture.width,texture.height),0,0)
                            copy:Apply()
                            return CS.System.Convert.ToBase64String(UE.ImageConversion.EncodeToPNG(copy))
                        end)
                        UE.RenderTexture.active=active
                        UE.RenderTexture.ReleaseTemporary(rt)
                        if copy then UE.Object.Destroy(copy) end
                        if not converted then error(png) end
                        state.nativeCursorReady=__HSRCursorImage(png)==1
                    end
                end)
            end
            state.pendingHoverAnimator=nil
            do
                -- Capture may have recentered the cursor since gesture handling.
                local pos=captured~=1 and UE.Input.mousePosition
                local visible=captured~=1 and UE.Application.isFocused and pos.x>=0 and pos.y>=0
                    and pos.x<width and pos.y<height
                __HSRMouseCapture(visible and state.nativeCursorReady and -7 or -8)
                local target=nil
                local nativeHoverButton=false
                if visible then
                    state.cursorEvent.position=UE.Vector2(pos.x,pos.y)
                    state.cursorHits:Clear()
                    current:RaycastAll(state.cursorEvent,state.cursorHits)
                    if state.cursorHits.Count>0 then
                        local hit=state.cursorHits[0]
                        state.cursorEvent.pointerCurrentRaycast=hit
                        target=hit.gameObject
                        local buttons=hoverComponents(target,page).buttons
                        for j=0,buttons.Length-1 do
                            local button=buttons[j]
                            if button and not button:Equals(nil) and button.isActiveAndEnabled and button:IsInteractable() then
                                local cache=state.hoverCache
                                if not cache.enabled then cache.enabled={} end
                                if not cache.enabled[button] then
                                    invokeHoverButton(button,"SetMobileHoverEnable",true)
                                    cache.enabled[button]=true
                                end
                                nativeHoverButton=true
                                if not state.pendingHoverAnimator then state.pendingHoverAnimator=button end
                            end
                        end
                    end
                end
                if target and state.hudPage==page then
                    local cache=state.hoverCache
                    if cache.hudControl==nil then
                        -- Let native drag surfaces keep the full mouse gesture.
                        local button=target:GetComponentInParent(typeof(UE.UI.Button))
                        local click=button or target:GetComponentInParent(typeof(UE.EventSystems.IPointerClickHandler))
                        cache.hudControl=click and click.isActiveAndEnabled and
                            (button~=nil or not target:GetComponentInParent(typeof(UE.EventSystems.IDragHandler))) or false
                    end
                    if cache.hudControl then __HSRMouseCapture(-19) end
                end
                if not target then state.hoverCache=nil end
                -- Dispatch the first exit even when capture just hid the cursor.
                if target or state.pointerHadTarget then
                    if state.pointerHoverMethod==nil then
                        local flags=CS.System.Enum.Parse(typeof(CS.System.Reflection.BindingFlags),"Instance, Public, NonPublic")
                        local methods=typeof(UE.EventSystems.BaseInputModule):GetMethods(flags)
                        for j=0,methods.Length-1 do
                            if methods[j].Name=="HandlePointerExitAndEnter" and methods[j]:GetParameters().Length==2 then
                                state.pointerHoverMethod=methods[j];break
                            end
                        end
                        if state.pointerHoverMethod then
                            state.pointerHoverArgs=CS.System.Array.CreateInstance(typeof(CS.System.Object),2)
                        else
                            state.pointerHoverMethod=false
                        end
                    end
                    -- Unity maintains the hovered hierarchy and sends balanced
                    -- pointer-exit/enter events, including custom game handlers.
                    if state.pointerHoverMethod then
                        state.pointerHoverArgs[0]=state.cursorEvent
                        state.pointerHoverArgs[1]=target
                        state.pointerHoverMethod:Invoke(module,CS.System.Reflection.BindingFlags.Default,nil,state.pointerHoverArgs,nil)
                        state.pointerHadTarget=target~=nil
                    end

                end
                -- Bridge only scrolling. Re-running ProcessMouseEvent also
                -- dispatches button edges already handled by the game's input.
                if target and module.isActiveAndEnabled then
                    local wheel=UE.Input.mouseScrollDelta
                    if wheel.x~=0 or wheel.y~=0 then dispatchScroll(target,wheel) end
                end
                do
                    local candidate=nil
                    if target and visible and not nativeHoverButton then
                        local cache=state.hoverCache
                        if not cache.selectHandlers then
                            local handlers=target:GetComponentsInParent(typeof(UE.Component))
                            local contract=typeof(UE.EventSystems.ISelectHandler)
                            local matches={}
                            for j=0,handlers.Length-1 do
                                local handler=handlers[j]
                                if handler and contract:IsAssignableFrom(handler:GetType()) then
                                    matches[#matches+1]=handler
                                end
                            end
                            cache.selectHandlers=matches
                        end
                        for _,handler in ipairs(cache.selectHandlers) do
                            if not handler:Equals(nil) and handler.gameObject.activeInHierarchy then
                                local object=handler.gameObject
                                local selectable=object:GetComponent(typeof(UE.UI.Selectable))
                                if not selectable or (selectable.isActiveAndEnabled and selectable:IsInteractable()) then
                                    candidate=object;break
                                end
                            end
                        end
                    end
                    if candidate~=state.hoverSelectedObject then
                        if state.hoverSelectedObject and not state.hoverSelectedObject:Equals(nil)
                            and current.currentSelectedGameObject==state.hoverSelectedObject then
                            local previous=state.hoverPreviousSelection
                            if previous and previous:Equals(nil) then previous=nil end
                            current:SetSelectedGameObject(previous)
                        end
                        state.hoverSelectedObject=nil
                        state.hoverPreviousSelection=nil
                        if candidate then
                            state.hoverPreviousSelection=current.currentSelectedGameObject
                            current:SetSelectedGameObject(candidate)
                            state.hoverSelectedObject=candidate
                        end
                    end
                end
            end
            pcall(function()
                local button=state.pendingHoverAnimator
                local previous=state.activeHoverAnimator
                if previous~=button and previous and not previous:Equals(nil) then
                    invokeHoverButton(previous,"OnPointerExit",state.cursorEvent)
                end
                state.activeHoverAnimator=button
                if button and not button:Equals(nil) then
                    local before=invokeHoverButton(button,"IsPointerInside")
                    if before==false or (before==nil and previous~=button) then invokeHoverButton(button,"OnPointerEnter",state.cursorEvent) end
                    -- Refresh on entry and periodically for game-owned animation changes.
                    if previous~=button or before==false or not state.hoverCache.refreshed then
                        invokeHoverButton(button,"UpdateSelectState")
                        state.hoverCache.refreshed=true
                    end

                end
            end)
        end)
        if not ok then
            __HSRMouseCapture(-18)
            pcall(setRotationBlocked,false)
            __HSRMouseCapture(-5)
            gyroLightConePanel = nil
            __HSRGyroPointer(0)
            __HSRMouseCapture(-8)
        end
    end)
end
return nil
