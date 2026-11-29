return {
  {
    "yelog/i18n.nvim",
    event = "VeryLazy",
    dependencies = {
      "nvim-treesitter/nvim-treesitter",
      "folke/snacks.nvim",
    },
    cmd = {
      "I18nEnable",
      "I18nDisable",
      "I18nStatus",
      "I18nDetectFramework",
      "I18nReload",
      "I18nToggleOrigin",
      "I18nToggleTranslation",
      "I18nToggleLocaleFileEol",
      "I18nShowTranslations",
      "I18nDefinitionNextLocale",
      "I18nKeyUsages",
      "I18nAddKey",
    },
    keys = {
      {
        "<leader>ik",
        function()
          require("i18n").i18n_keys()
        end,
        desc = "搜索翻译键",
      },
      {
        "<leader>id",
        function()
          require("i18n").i18n_definition()
        end,
        desc = "跳转到翻译定义",
      },
      { "<leader>ih", "<cmd>I18nShowTranslations<CR>", desc = "查看各语言翻译" },
      {
        "<leader>in",
        function()
          require("i18n").next_locale()
        end,
        desc = "切换显示语言",
      },
      { "<leader>it", "<cmd>I18nToggleTranslation<CR>", desc = "切换翻译显示" },
      { "<leader>iu", "<cmd>I18nKeyUsages<CR>", desc = "查找翻译键引用" },
      { "<leader>ia", "<cmd>I18nAddKey<CR>", desc = "添加缺失翻译键" },
    },
    opts = function()
      local auto_detect = require("i18n.auto_detect")
      local known_locales = vim.list_extend(vim.deepcopy(auto_detect.default_known_locales), { "bo" })
      local locales = {}
      if require("i18n.framework").is_i18n_project() then
        local _, detected = auto_detect.detect({ known_locales = known_locales })
        -- 将中文移到最前，保留其他语言的自动发现顺序；项目配置仍可覆盖。
        for _, locale in ipairs(detected) do
          if locale:lower():match("^zh") then
            locales[#locales + 1] = locale
          end
        end
        for _, locale in ipairs(detected) do
          if not locale:lower():match("^zh") then
            locales[#locales + 1] = locale
          end
        end
      end
      return {
        locales = locales,
        auto_detect = { enabled = true, known_locales = known_locales },
        i18n_keys = { popup_type = "snacks" },
        usage = { popup_type = "snacks" },
      }
    end,
  },
}
