return {
  {
    "mfussenegger/nvim-lint",
    event = { "BufReadPost", "BufNewFile" },
    -- 配置按项目类型动态选择的 lint 流程。
    config = function()
      local lint = require("lint")
      local languages = require("config.languages")
      local project = require("config.project")
      local group = vim.api.nvim_create_augroup("project_lint", { clear = true })

      ---查找当前项目可用的 ESLint CLI。
      ---@param bufnr integer
      ---@return string?
      local function eslint_binary(bufnr)
        local root = project.eslint_root(bufnr)
        if not root then
          return nil
        end

        local local_binary = vim.fs.joinpath(root, "node_modules", ".bin", "eslint")
        return vim.fn.executable(local_binary) == 1 and local_binary or nil
      end

      ---过滤当前项目不可运行的 linter。
      ---@param linters string[]
      ---@param bufnr integer
      ---@return string[]
      local function runnable_linters(linters, bufnr)
        return vim.tbl_filter(function(name)
          if name == "eslint" then
            return eslint_binary(bufnr) ~= nil
          end
          if name == "oxlint" then
            return project.vite_plus_binary(bufnr) ~= nil or vim.fn.executable("oxlint") == 1
          end
          return true
        end, linters)
      end

      -- 某些 ESLint 配置会把提示日志写入 stdout，剥离日志后复用内置 JSON parser。
      local eslint = lint.linters.eslint
      eslint.cmd = function()
        return eslint_binary(vim.api.nvim_get_current_buf())
      end
      local eslint_parser = eslint.parser
      eslint.parser = function(output, bufnr)
        local json_start = output:find("\n%[%s*{") or output:find("\n%[%s*%]")
        if json_start then
          output = output:sub(json_start + 1)
        end
        return eslint_parser(output, bufnr)
      end

      -- 适配 Vite+ 项目使用 vp lint，并优先解析工作区依赖中的 vp。
      local oxlint_base = lint.linters.oxlint
      local default_oxlint_cmd = oxlint_base.cmd
      lint.linters.oxlint = function()
        local bufnr = vim.api.nvim_get_current_buf()
        local vp = project.is_vite_plus(bufnr) and project.vite_plus_binary(bufnr) or nil
        return {
          name = "oxlint",
          cmd = vp or (type(default_oxlint_cmd) == "function" and default_oxlint_cmd() or "oxlint"),
          args = vp and { "lint", "--format", "github" } or { "--format", "github" },
          stdin = false,
          stream = "stdout",
          ignore_exitcode = true,
          cwd = project.vite_plus_root(bufnr) or vim.uv.cwd(),
          parser = oxlint_base.parser,
        }
      end

      vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "InsertLeave" }, {
        group = group,
        -- 运行注册表为当前语言和项目选择的 linter。
        callback = function(event)
          local linters = runnable_linters(languages.linters_for(event.buf), event.buf)
          if #linters > 0 then
            lint.try_lint(linters)
          end
        end,
      })

      -- 手动运行与当前项目匹配的 linter。
      vim.keymap.set("n", "<leader>cl", function()
        local linters = runnable_linters(languages.linters_for(0), 0)
        if #linters > 0 then
          lint.try_lint(linters)
        end
      end, { desc = "运行 lint" })
    end,
  },
}
