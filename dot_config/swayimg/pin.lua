-- ~/.config/swayimg/pin.lua —— pin-shot 专用配置
--
-- 只由 ~/.local/bin/pin-shot 用 `swayimg -c <本文件>` 加载，
-- 不影响你日常看图用的 ~/.config/swayimg/init.lua。
--
-- 操作：
--   滚轮            pin 窗口 + 图片一起缩放（等比）
--   Ctrl + 滚轮     只缩放图片，窗口大小不变
--   +  /  -         窗口 + 图片一起缩放
--   Space / 0       图片重新贴合窗口（窗口大小不变）
--   Ctrl+C          复制这张截图到剪贴板
--   Esc / q / 右键  关闭
--   左键拖动        在窗口内平移图片（放大后看细节用）
--
-- 移动整个 pin 窗口用 niri 自己的 Mod+左键拖动（合成器负责，客户端做不到）。
--
-- 环境变量（pin-shot 传入）：
--   PIN_MAX_W / PIN_MAX_H   屏幕逻辑尺寸，用来限制放大时窗口不超出屏幕
--
-- 注意：所有绑定都套了 safe()。swayimg 的 Lua API 一旦抛错，
-- 整个配置文件会被放弃加载（表现就是"什么都不生效"），所以宁可跳过也不能报错。

swayimg.appid = "swayimg-pin"
swayimg.decoration = false
swayimg.overlay = false
swayimg.title = "pin"
swayimg.text.visible = false

-- fit：图片始终贴合窗口；窗口变大变小图片跟着缩放。
-- （用 real/set_abs_scale 的话，窗口一 resize 就会被重新适配回 100%）
swayimg.viewer.default_scale = "fit"
swayimg.viewer.default_position = "center"
swayimg.viewer.drag_button = "MouseLeft"

local MIN_SIDE = 32 -- 窗口最小边长
local MIN_SCALE = 0.05
local MAX_SCALE = 8.0
local ZOOM_STEP = 1.1 -- 每格滚轮的倍率

local max_w = tonumber(os.getenv("PIN_MAX_W") or "") or 0
local max_h = tonumber(os.getenv("PIN_MAX_H") or "") or 0

local winScale = 1.0 -- 窗口缩放（相对原图尺寸）
local imgScale = 1.0 -- 图片独立缩放（Ctrl+滚轮 之后才有意义）
local imgIndependent = false -- true = 图片缩放和窗口脱钩

-- 安全执行：任何一步失败都只跳过，不让整个配置挂掉
local function safe(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
        io.stderr:write("pin.lua: " .. tostring(err) .. "\n")
    end
    return ok
end

local function notify(title, body)
    local cmd = string.format("notify-send -a Pin -i image-x-generic %q %q", title, body or "")
    os.execute(cmd .. " >/dev/null 2>&1")
end

local function imageSize()
    local img = swayimg.viewer.get_image()
    if not img or type(img.width) ~= "number" or type(img.height) ~= "number" then
        return nil
    end
    if img.width <= 0 or img.height <= 0 then
        return nil
    end
    return img.width, img.height
end

-- 窗口缩放的允许上限：同时受 MAX_SCALE 和屏幕尺寸约束，且必须等比。
-- 分别钳制宽高会破坏宽高比，导致 fit 模式下出现黑边。
local function winScaleLimit()
    local w, h = imageSize()
    if not w then
        return MAX_SCALE
    end
    local hi = MAX_SCALE
    if max_w > 0 then
        hi = math.min(hi, max_w / w)
    end
    if max_h > 0 then
        hi = math.min(hi, max_h / h)
    end
    if hi < MIN_SCALE then
        hi = MIN_SCALE
    end
    return hi
end

-- 窗口尺寸设为 图片尺寸 x winScale，并锁住 fit 让图片贴合窗口
local function applyWindow()
    local w, h = imageSize()
    if not w then
        return
    end

    local win_w = math.floor(w * winScale + 0.5)
    local win_h = math.floor(h * winScale + 0.5)
    if win_w < MIN_SIDE then
        win_w = MIN_SIDE
    end
    if win_h < MIN_SIDE then
        win_h = MIN_SIDE
    end

    imgIndependent = false
    imgScale = winScale
    safe(swayimg.viewer.set_fix_scale, "fit")
    safe(swayimg.set_window_size, win_w, win_h)
end

-- 只改图片缩放，窗口不动
local function applyImage()
    imgIndependent = true
    safe(swayimg.viewer.set_abs_scale, imgScale)
end

local function clamp(v, lo, hi)
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function zoomWindow(mult)
    local next_scale = clamp(winScale * mult, MIN_SCALE, winScaleLimit())
    if next_scale == winScale then
        return
    end
    winScale = next_scale
    applyWindow()
end

local function zoomImage(mult)
    local next_scale = clamp(imgScale * mult, MIN_SCALE, MAX_SCALE)
    if next_scale == imgScale then
        return
    end
    imgScale = next_scale
    applyImage()
end

-- 复位：图片重新贴合当前窗口（不改变窗口大小）
local function resetImage()
    imgScale = winScale
    imgIndependent = false
    safe(swayimg.viewer.set_fix_scale, "fit")
end

local function close()
    swayimg.exit(0)
end

-- 复制当前图片到剪贴板
local function copy()
    local dir = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
    local path = string.format("%s/pin-copy-%d-%d.png", dir, os.time(), math.random(1000, 9999))
    if not safe(swayimg.viewer.export, path) then
        notify("复制失败", "导出图片失败")
        return
    end
    local ok = os.execute(string.format("wl-copy --type image/png < %q", path))
    os.remove(path)
    if ok then
        notify("已复制", "截图已放入剪贴板")
    else
        notify("复制失败", "wl-copy 执行失败")
    end
end

-- ---- 启动回调 ----

safe(function()
    swayimg.on_initialized(function()
        applyWindow()
    end)
end)

-- 窗口被外部改变尺寸时（比如脚本移动/调整），fit 模式下重新贴合；
-- 独立缩放模式下不要动，否则 Ctrl+滚轮的效果会被抹掉。
safe(function()
    swayimg.on_window_resize(function()
        if not imgIndependent then
            safe(swayimg.viewer.set_fix_scale, "fit")
        end
    end)
end)

-- on_image_change 挂在 viewer 上（顶层 swayimg 没有这个方法）
safe(function()
    swayimg.viewer.on_image_change(function()
        winScale = 1.0
        imgScale = 1.0
        applyWindow()
    end)
end)

-- ---- 清掉 swayimg 的默认绑定 ----
-- 不重置的话，默认的 +/- 和 Ctrl+滚轮 只改图片缩放不改窗口大小，
-- 窗口和图片比例就会对不上。
safe(swayimg.viewer.bind_reset)

-- 重新指定拖动按钮（bind_reset 之后显式设置一次）
swayimg.viewer.drag_button = "MouseLeft"

-- ---- 滚轮：普通 = 窗口+图片一起；Ctrl = 只缩放图片 ----
safe(function()
    swayimg.viewer.on_scroll(function(kmods, horizontal, vertical)
        local step = vertical
        if not step or step == 0 then
            step = horizontal
        end
        if not step or step == 0 then
            return
        end
        -- step > 0 是向下滚：缩小
        local mult = step > 0 and (1 / ZOOM_STEP) or ZOOM_STEP
        if kmods and kmods:find("Ctrl") then
            zoomImage(mult)
        else
            zoomWindow(mult)
        end
    end)
end)

-- ---- 键盘缩放 ----
for _, key in ipairs({ "plus", "equal", "KP_Add" }) do
    safe(function()
        swayimg.viewer.on_key(key, function()
            zoomWindow(ZOOM_STEP)
        end)
    end)
end
for _, key in ipairs({ "minus", "KP_Subtract" }) do
    safe(function()
        swayimg.viewer.on_key(key, function()
            zoomWindow(1 / ZOOM_STEP)
        end)
    end)
end

-- ---- 缩放复位（图片重新贴合窗口，窗口大小不变）----
for _, key in ipairs({ "Space", "0" }) do
    safe(function()
        swayimg.viewer.on_key(key, resetImage)
    end)
end

-- ---- 复制 ----
safe(function()
    swayimg.viewer.on_key("Ctrl-c", copy)
end)

-- ---- 关闭 ----
for _, key in ipairs({ "Escape", "q" }) do
    safe(function()
        swayimg.viewer.on_key(key, close)
    end)
end

-- 右键默认是"把图片拖给别的程序"（拖放），pin 场景用不上，改成关闭。
-- 中键不绑任何东西（niri 不支持用鼠标键移动浮动窗口）。
safe(function()
    swayimg.viewer.on_mouse("MouseRight", close)
end)
