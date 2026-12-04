-- ~/.config/swayimg/init.lua —— 平时看图（非 pin）的默认配置
--
-- 新增的三个便利操作：
--   滚轮            缩放图片（默认是平移图片）
--   Shift + 滚轮    平移图片（保留原来的滚轮手感）
--   Space           复位缩放和位置（重新贴合窗口）
--   Ctrl+C          把当前图片复制到剪贴板
--
-- 其余按键完全沿用 swayimg 默认（←/→ 切图、Esc 退出、f 全屏、t 信息层……）。
-- 这里没有 bind_reset，所以默认绑定都还在。
-- 想彻底恢复原样：删掉这个文件即可。

local MIN_SCALE = 0.05
local MAX_SCALE = 16.0
local ZOOM_STEP = 1.1

local function notify(title, body)
    os.execute(string.format(
        "notify-send -a swayimg -i image-x-generic %q %q >/dev/null 2>&1", title, body or ""))
end

-- 当前缩放比例（1.0 = 100%）
local function currentScale()
    local s = swayimg.viewer.scale
    if type(s) ~= "number" or s <= 0 then
        return 1.0
    end
    return s
end

local function setScale(s)
    if s < MIN_SCALE then
        s = MIN_SCALE
    end
    if s > MAX_SCALE then
        s = MAX_SCALE
    end
    swayimg.viewer.set_abs_scale(s)
end

-- 复制当前显示的图片到剪贴板
local function copy()
    local dir = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
    local path = string.format("%s/swayimg-copy-%d.png", dir, os.time())
    local ok = pcall(swayimg.viewer.export, path)
    if not ok then
        notify("复制失败", "导出图片失败")
        return
    end
    local rc = os.execute(string.format("wl-copy --type image/png < %q", path))
    os.remove(path)
    if rc then
        notify("已复制", "图片已放入剪贴板")
    else
        notify("复制失败", "需要 wl-clipboard（wl-copy）")
    end
end

-- 滚轮：默认缩放，Shift+滚轮 平移
swayimg.viewer.on_scroll(function(kmods, horizontal, vertical)
    local step = vertical
    if not step or step == 0 then
        step = horizontal
    end
    if not step or step == 0 then
        return
    end

    if kmods and (kmods:find("Shift") or kmods:find("Alt")) then
        -- 平移图片
        local pos = swayimg.viewer.get_position()
        local dx = math.floor((horizontal or 0) * 50)
        local dy = math.floor(vertical * 50)
        swayimg.viewer.set_abs_position(pos.x + dx, pos.y + dy)
    else
        -- 缩放图片
        setScale(currentScale() * (step > 0 and (1 / ZOOM_STEP) or ZOOM_STEP))
    end
end)

-- Space 复位：缩放和位置都回到贴合窗口的状态
swayimg.viewer.on_key("Space", function()
    swayimg.viewer.reset()
end)

-- Ctrl+C 复制
swayimg.viewer.on_key("Ctrl-c", copy)
