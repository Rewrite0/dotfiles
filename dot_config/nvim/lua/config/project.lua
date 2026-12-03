local M = {}

local tailwind_config_files = {
  "tailwind.config.js",
  "tailwind.config.cjs",
  "tailwind.config.mjs",
  "tailwind.config.ts",
  "tailwind.config.cts",
  "tailwind.config.mts",
}

local eslint_config_files = {
  "eslint.config.js",
  "eslint.config.mjs",
  "eslint.config.cjs",
  "eslint.config.ts",
  "eslint.config.mts",
  "eslint.config.cts",
}

local package_dependency_fields = {
  "dependencies",
  "devDependencies",
  "optionalDependencies",
  "peerDependencies",
}

local node_workspace_markers = {
  "pnpm-workspace.yaml",
  "pnpm-lock.yaml",
  "yarn.lock",
  "package-lock.json",
  "bun.lock",
  "bun.lockb",
}

local javascript_filetypes = {
  javascript = true,
  javascriptreact = true,
  typescript = true,
  typescriptreact = true,
}

---规范化项目根路径；仅 Windows 解析真实路径，避免大小写差异产生重复 workspace。
---@param path string
---@return string
local function normalize_project_root(path)
  if vim.fn.has("win32") == 1 then
    path = vim.uv.fs_realpath(path) or path
    return vim.fs.normalize(path)
  end
  return path
end

---将缓冲区编号或文件路径统一转换为用于项目检测的起始路径。
---@param bufnr_or_path integer|string
---@return string
local function path_for(bufnr_or_path)
  if type(bufnr_or_path) == "number" then
    local name = vim.api.nvim_buf_get_name(bufnr_or_path)
    return name ~= "" and name or vim.uv.cwd()
  end
  return bufnr_or_path ~= "" and bufnr_or_path or vim.uv.cwd()
end

---返回起始路径本身或其所在目录。
---@param bufnr_or_path integer|string
---@return string
local function directory_for(bufnr_or_path)
  local path = path_for(bufnr_or_path)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.type == "directory" and path or vim.fs.dirname(path)
end

---从起始路径向上查找任一标记文件，并返回标记文件所在目录。
---@param markers string[]
---@param start integer|string
---@return string?
local function find_upward(markers, start)
  local matches = vim.fs.find(markers, {
    path = path_for(start),
    upward = true,
    stop = vim.uv.os_homedir(),
  })
  return matches[1] and normalize_project_root(vim.fs.dirname(matches[1])) or nil
end

---读取 JSON 文件并返回对象。
---@param path string
---@return table?
local function read_json_object(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return nil
  end

  local decoded, value = pcall(vim.json.decode, table.concat(lines, "\n"))
  return decoded and type(value) == "table" and value or nil
end

---判断 package.json 是否声明了 Tailwind CSS 依赖。
---@param path string
---@return boolean
local function package_uses_tailwind(path)
  local package = read_json_object(path)
  if not package then
    return false
  end

  for _, field in ipairs(package_dependency_fields) do
    local dependencies = package[field]
    if type(dependencies) == "table" then
      for name in pairs(dependencies) do
        if name == "tailwindcss" or name:match("^@tailwindcss/") then
          return true
        end
      end
    end
  end
  return false
end

---判断 package.json 是否声明了 workspace。
---@param path string
---@return boolean
local function package_declares_workspace(path)
  local package = read_json_object(path)
  return package ~= nil and type(package.workspaces) == "table"
end

---判断项目是否声明 ESLint flat config。
---@param root string
---@return boolean
local function has_eslint_config(root)
  for _, name in ipairs(eslint_config_files) do
    if vim.uv.fs_stat(vim.fs.joinpath(root, name)) then
      return true
    end
  end
  return false
end

---读取 .vscode/settings.json 中的布尔设置，兼容 JSONC 注释和尾随逗号。
---@param root string
---@param key string
---@return boolean?
local function read_vscode_boolean(root, key)
  if not root then
    return nil
  end

  local ok, lines = pcall(vim.fn.readfile, vim.fs.joinpath(root, ".vscode", "settings.json"))
  if not ok then
    return nil
  end

  local in_block_comment = false
  for _, line in ipairs(lines) do
    local code = {}
    local in_string = false
    local escaped = false
    local index = 1
    while index <= #line do
      local current = line:sub(index, index)
      local next_char = line:sub(index + 1, index + 1)
      if in_block_comment then
        if current == "*" and next_char == "/" then
          in_block_comment = false
          index = index + 1
        end
      elseif in_string then
        code[#code + 1] = current
        if escaped then
          escaped = false
        elseif current == "\\" then
          escaped = true
        elseif current == '"' then
          in_string = false
        end
      elseif current == '"' then
        in_string = true
        code[#code + 1] = current
      elseif current == "/" and next_char == "/" then
        break
      elseif current == "/" and next_char == "*" then
        in_block_comment = true
        index = index + 1
      else
        code[#code + 1] = current
      end
      index = index + 1
    end

    local value = table.concat(code):match('"' .. vim.pesc(key) .. '"%s*:%s*(%a+)')
    if value == "true" then
      return true
    elseif value == "false" then
      return false
    end
  end
  return nil
end

---查找包含当前 Node 子包的 workspace 根目录。
---@param bufnr_or_path integer|string
---@param package_root string
---@return string
local function node_workspace_root(bufnr_or_path, package_root)
  local current = directory_for(bufnr_or_path)
  local git_root = find_upward({ ".git" }, bufnr_or_path)
  local home = vim.fs.normalize(vim.uv.os_homedir())

  while current do
    if not git_root and vim.fs.normalize(current) == home then
      break
    end

    for _, marker in ipairs(node_workspace_markers) do
      if vim.uv.fs_stat(vim.fs.joinpath(current, marker)) then
        return normalize_project_root(current)
      end
    end

    local package_path = vim.fs.joinpath(current, "package.json")
    if vim.uv.fs_stat(package_path) and package_declares_workspace(package_path) then
      return current
    end

    if current == git_root then
      break
    end
    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end
    current = parent
  end

  return normalize_project_root(package_root)
end

---查找当前子包的 Tailwind CSS 项目根目录，不跨越最近的 package.json。
---@param bufnr_or_path integer|string
---@return string?
function M.tailwind_root(bufnr_or_path)
  local start = path_for(bufnr_or_path)
  local stat = vim.uv.fs_stat(start)
  local current = stat and stat.type == "directory" and start or vim.fs.dirname(start)

  while current do
    for _, name in ipairs(tailwind_config_files) do
      if vim.uv.fs_stat(vim.fs.joinpath(current, name)) then
        return normalize_project_root(current)
      end
    end

    local package_path = vim.fs.joinpath(current, "package.json")
    if vim.uv.fs_stat(package_path) then
      return package_uses_tailwind(package_path) and current or nil
    end

    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      return nil
    end
    current = parent
  end
end

---查找包含当前文件的 Deno 项目根目录。
---@param bufnr_or_path integer|string
---@return string?
function M.deno_root(bufnr_or_path)
  return find_upward({ "deno.json", "deno.jsonc" }, bufnr_or_path)
end

---查找 Node 项目根目录；任意上级存在 Deno 配置时不识别为 Node 项目。
---@param bufnr_or_path integer|string
---@return string?
function M.node_root(bufnr_or_path)
  if M.deno_root(bufnr_or_path) then
    return nil
  end
  return find_upward({ "tsconfig.json", "jsconfig.json", "package.json" }, bufnr_or_path)
end

---查找包含 ESLint flat config 的 Node 项目根目录。
---@param bufnr_or_path integer|string
---@return string?
function M.eslint_root(bufnr_or_path)
  local package_root = M.node_root(bufnr_or_path)
  if not package_root then
    return nil
  end

  local workspace_root = node_workspace_root(bufnr_or_path, package_root)
  if has_eslint_config(workspace_root) then
    return workspace_root
  end
  return has_eslint_config(package_root) and package_root or nil
end

---判断当前项目是否使用 antfu ESLint 配置。
---@param bufnr_or_path integer|string
---@return boolean
function M.is_antfu_eslint(bufnr_or_path)
  local eslint_root = M.eslint_root(bufnr_or_path)
  local package_root = M.node_root(bufnr_or_path)
  if not eslint_root or not package_root then
    return false
  end

  local roots = { package_root, eslint_root, node_workspace_root(bufnr_or_path, package_root) }
  local seen = {}
  for _, root in ipairs(roots) do
    if not seen[root] then
      seen[root] = true
      local enabled = read_vscode_boolean(root, "antfu_eslint")
      if enabled ~= nil then
        return enabled
      end
    end
  end
  return false
end

---查找 Deno 项目根目录；独立 JS/TS 脚本回退到所在目录，Node 项目不匹配。
---@param bufnr_or_path integer|string
---@return string?
function M.deno_root_or_script_dir(bufnr_or_path)
  local root = M.deno_root(bufnr_or_path)
  if root then
    return root
  end
  if M.node_root(bufnr_or_path) then
    return nil
  end
  if type(bufnr_or_path) == "number" and javascript_filetypes[vim.bo[bufnr_or_path].filetype] then
    return normalize_project_root(directory_for(bufnr_or_path))
  end
end

---查找 Node 或 Deno 项目根目录，Deno 配置优先。
---@param bufnr_or_path integer|string
---@return string?
function M.framework_root(bufnr_or_path)
  return M.deno_root(bufnr_or_path) or M.node_root(bufnr_or_path)
end

---查找 TypeScript workspace 根目录；Deno 项目仅为 Vue 文件启用。
---@param bufnr_or_path integer|string
---@return string?
function M.typescript_root(bufnr_or_path)
  local deno_root = M.deno_root(bufnr_or_path)
  if deno_root then
    if type(bufnr_or_path) == "number" and vim.bo[bufnr_or_path].filetype == "vue" then
      return deno_root
    end
    return nil
  end

  local package_root = M.node_root(bufnr_or_path)
  if package_root then
    return normalize_project_root(node_workspace_root(bufnr_or_path, package_root))
  end
end

---判断当前文件是否属于 Deno 项目。
---@param bufnr_or_path integer|string
---@return boolean
function M.is_deno(bufnr_or_path)
  return M.deno_root(bufnr_or_path) ~= nil
end

---查找包含 vite.config.* 或声明了 vite-plus 依赖的 Vite+ 项目根目录。
---@param bufnr_or_path integer|string
---@return string?
function M.vite_plus_root(bufnr_or_path)
  local package_root = M.node_root(bufnr_or_path)
  if not package_root then
    return nil
  end

  local workspace_root = node_workspace_root(bufnr_or_path, package_root)
  local roots = { workspace_root, package_root }
  local seen = {}
  for _, root in ipairs(roots) do
    if not seen[root] then
      seen[root] = true
      local package = read_json_object(vim.fs.joinpath(root, "package.json"))
      if package then
        for _, field in ipairs(package_dependency_fields) do
          local dependencies = package[field]
          if type(dependencies) == "table" and dependencies["vite-plus"] ~= nil then
            return normalize_project_root(root)
          end
        end
      end
      local vite_configs = { "vite.config.ts", "vite.config.js", "vite.config.mjs", "vite.config.mts" }
      for _, name in ipairs(vite_configs) do
        local config_path = vim.fs.joinpath(root, name)
        if vim.uv.fs_stat(config_path) then
          local ok, lines = pcall(vim.fn.readfile, config_path, "", 10)
          if ok and lines then
            local header = table.concat(lines, "\n")
            if header:find("vite%-plus") then
              return normalize_project_root(root)
            end
          end
        end
      end
    end
  end
  return nil
end

---判断当前文件是否属于 Vite+ 项目。
---@param bufnr_or_path integer|string
---@return boolean
function M.is_vite_plus(bufnr_or_path)
  return M.vite_plus_root(bufnr_or_path) ~= nil
end

---返回 node_modules/.bin 中可执行文件的候选文件名；Windows 需要补全扩展名。
---@param name string
---@return string[]
local function binary_names(name)
  if vim.fn.has("win32") == 1 then
    return { name .. ".cmd", name .. ".exe", name }
  end
  return { name }
end

---在指定根目录的 node_modules/.bin 中查找可执行文件。
---@param root string
---@param name string
---@return string?
local function workspace_binary(root, name)
  for _, candidate in ipairs(binary_names(name)) do
    local path = vim.fs.joinpath(root, "node_modules", ".bin", candidate)
    if vim.fn.executable(path) == 1 then
      return path
    end
  end
end

---按 Vite+ 根、Node 项目根、workspace 根的优先级查找项目依赖中的可执行文件。
---@param name string
---@param bufnr_or_path integer|string
---@return string?
local function project_binary(name, bufnr_or_path)
  local package_root = M.node_root(bufnr_or_path)
  if not package_root then
    return nil
  end

  local roots = {
    M.vite_plus_root(bufnr_or_path),
    package_root,
    node_workspace_root(bufnr_or_path, package_root),
  }
  local seen = {}
  for _, root in ipairs(roots) do
    if root and not seen[root] then
      seen[root] = true
      local path = workspace_binary(root, name)
      if path then
        return path
      end
    end
  end
  return nil
end

---查找当前项目可用的 vp 可执行文件，优先工作区依赖，其次全局安装。
---@param bufnr_or_path integer|string
---@return string?
function M.vite_plus_binary(bufnr_or_path)
  return project_binary("vp", bufnr_or_path) or (vim.fn.executable("vp") == 1 and "vp" or nil)
end

---判断当前文件是否属于 Node 项目，并遵循 Deno 优先规则。
---@param bufnr_or_path integer|string
---@return boolean
function M.is_node(bufnr_or_path)
  return M.node_root(bufnr_or_path) ~= nil
end

return M
