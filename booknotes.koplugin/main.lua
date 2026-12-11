-- koreader/plugins/booknotes.koplugin/main.lua
--
-- BookNotes Plugin
-- Allows users to view and edit notes from a 'book_notes.txt' file located in the book's .sdr directory.
-- Supports section parsing using '=== Section Name ===' headers and AI-generated character lists.

-- Import required KOReader modules
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local InputDialog = require("ui/widget/inputdialog")
local TextViewer = require("ui/widget/textviewer")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local DataStorage = require("datastorage")
local _ = require("gettext")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")
local Device = require("device")
local Screen = Device.screen
local ffiUtil = require("ffi/util")
local util = require("util")
local T = ffiUtil.template

local DEFAULT_NOTES_TEMPLATE = [[=== Characters ===
-

=== Summary ===

=== Quotes ===
]]

local CHARACTER_WRAP_WIDTH = 46
local CHARACTER_INDENT = "    "
local MINOR_WRAP_WIDTH = 48
local MINOR_INDENT = "  "
local FILE_DIALOG_ROW_ID = "booknotes_file_dialog"
local SETTINGS_KEY = "booknotes_config"

local function wrapIndented(text, width, indent)
    width = width or CHARACTER_WRAP_WIDTH
    indent = indent or CHARACTER_INDENT
    local lines = {}
    local line = ""

    for word in text:gmatch("%S+") do
        if line == "" then
            line = word
        elseif #line + 1 + #word <= width then
            line = line .. " " .. word
        else
            table.insert(lines, indent .. line)
            line = word
        end
    end

    if line ~= "" then
        table.insert(lines, indent .. line)
    end

    return table.concat(lines, "\n")
end

-- Main plugin class definition
local BookNotes = WidgetContainer:extend{
    name = "booknotes",
    title = _("Book Notes"),
    NOTE_FILENAME = "book_notes.txt",
}

-- onDispatcherRegisterActions: Registers gesture/QuickMenu/profile actions.
function BookNotes:onDispatcherRegisterActions()
    Dispatcher:registerAction("booknotes_show", {
        category = "none",
        event = "ShowBookNotes",
        title = _("Book Notes"),
        reader = true,
    })
end

-- init: Plugin initialization
function BookNotes:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:registerFileDialogButton()
    logger.info("BookNotes v22: Plugin initialized.")
end

-- registerFileDialogButton: Adds "Book Notes", "Generate Characters", and "Fill Gaps" buttons
-- to the book long-press menu in File Browser / History / Collections.
function BookNotes:registerFileDialogButton()
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok or not FileManager or not FileManager.addFileDialogButtons then
        logger.warn("BookNotes: FileManager.addFileDialogButtons unavailable.")
        return
    end
    FileManager:addFileDialogButtons(FILE_DIALOG_ROW_ID, function(filepath, is_file, book_props)
        if not is_file then
            return nil
        end
        return {
            {
                text = _("Book Notes"),
                callback = function()
                    local fm = FileManager.instance or self.ui
                    if fm and fm.file_dialog then
                        UIManager:close(fm.file_dialog)
                    end
                    self:showBookNotesForPath(filepath, book_props)
                end,
            },
            {
                text = _("Generate Characters"),
                callback = function()
                    local fm = FileManager.instance or self.ui
                    if fm and fm.file_dialog then
                        UIManager:close(fm.file_dialog)
                    end
                    self:generateCharactersForPath(filepath, book_props, false)
                end,
            },
            {
                text = _("Fill Gaps"),
                callback = function()
                    local fm = FileManager.instance or self.ui
                    if fm and fm.file_dialog then
                        UIManager:close(fm.file_dialog)
                    end
                    self:generateCharactersForPath(filepath, book_props, true)
                end,
            },
        }
    end)
end

-- onShowBookNotes: Handles the ShowBookNotes dispatcher event.
function BookNotes:onShowBookNotes()
    self:showBookNotes()
    return true
end

-- addToMainMenu: Adds the plugin entry to the main menu table.
function BookNotes:addToMainMenu(menu_items)
    menu_items.booknotes = {
        text = self.title,
        sub_item_table = {
            {
                text = _("View Book Notes"),
                callback = function()
                    self:showBookNotes()
                end,
            },
            {
                text = _("Generate Character List"),
                callback = function()
                    if not self.ui or not self.ui.document or not self.ui.document.file then
                        UIManager:show(InfoMessage:new{
                            text = _("Please open a book first."),
                            timeout = 3,
                        })
                        return
                    end
                    self:generateCharactersForPath(self.ui.document.file, nil, false)
                end,
            },
            {
                text = _("Fill Missing Characters (Merge)"),
                callback = function()
                    if not self.ui or not self.ui.document or not self.ui.document.file then
                        UIManager:show(InfoMessage:new{
                            text = _("Please open a book first."),
                            timeout = 3,
                        })
                        return
                    end
                    self:generateCharactersForPath(self.ui.document.file, nil, true)
                end,
            },
            {
                text = _("Character Detail"),
                sub_item_table = {
                    {
                        text = _("Brief"),
                        checked_func = function() return self:getConfig().character_detail == "brief" end,
                        callback = function()
                            local cfg = self:getConfig()
                            cfg.character_detail = "brief"
                            self:saveConfig(cfg)
                        end,
                    },
                    {
                        text = _("Standard"),
                        checked_func = function() return self:getConfig().character_detail == "standard" end,
                        callback = function()
                            local cfg = self:getConfig()
                            cfg.character_detail = "standard"
                            self:saveConfig(cfg)
                        end,
                    },
                    {
                        text = _("Detailed"),
                        checked_func = function() return self:getConfig().character_detail == "detailed" end,
                        callback = function()
                            local cfg = self:getConfig()
                            cfg.character_detail = "detailed"
                            self:saveConfig(cfg)
                        end,
                    },
                },
            },
            {
                text = _("API Settings"),
                callback = function()
                    self:showApiSettingsDialog()
                end,
            },
        },
    }
end

-- getConfigCandidatePaths: Checks both koreader/settings/ and the plugin directory itself.
function BookNotes:getConfigCandidatePaths()
    local paths = {}
    local plugin_dir = debug.getinfo(1, "S").source:match("^@(.+)/[^/]+$")
    if plugin_dir and plugin_dir ~= "" then
        table.insert(paths, ffiUtil.joinPath(plugin_dir, "booknotes_config.lua"))
    end
    table.insert(paths, ffiUtil.joinPath(DataStorage:getSettingsDir(), "booknotes_config.lua"))
    return paths
end

-- getConfigFilePath: Primary path to standalone plugin config file in koreader/settings/.
function BookNotes:getConfigFilePath()
    return ffiUtil.joinPath(DataStorage:getSettingsDir(), "booknotes_config.lua")
end

-- normalizeApiUrl: Fixes bare domains (like https://openai.com) into full chat/completions URLs.
function BookNotes:normalizeApiUrl(url)
    local u = (url or ""):match("^%s*(.-)%s*$"):gsub("/+$", "")
    local host_path = u:lower():gsub("^https?://", "")
    if u == "" or host_path == "openai.com" or host_path == "www.openai.com"
        or host_path == "api.openai.com" or host_path == "api.openai.com/v1"
        or host_path == "openai.com/v1" or host_path == "openai.com/v1/chat/completions"
        or host_path == "api.openai.com/v1/chat/completions" then
        return "https://api.openai.com/v1/chat/completions"
    end
    return u
end

-- getConfig: Loads saved API settings from standalone config file or G_reader_settings.
function BookNotes:getConfig()
    local saved = {}

    for _, cfg_path in ipairs(self:getConfigCandidatePaths()) do
        local attr = lfs.attributes(cfg_path)
        if attr and attr.mode == "file" then
            local ok, loaded = pcall(dofile, cfg_path)
            if ok and type(loaded) == "table" then
                saved.api_url = saved.api_url or loaded.api_url
                saved.api_key = saved.api_key or loaded.api_key
                saved.model = saved.model or loaded.model
                saved.character_detail = saved.character_detail or loaded.character_detail
            else
                logger.warn("BookNotes: Failed to parse config at " .. cfg_path .. ": " .. tostring(loaded))
            end
        end
    end

    if (not saved.api_key or saved.api_key == "") and G_reader_settings then
        local reader_saved = G_reader_settings:readSetting(SETTINGS_KEY)
        if type(reader_saved) == "table" then
            saved.api_url = saved.api_url or reader_saved.api_url
            saved.api_key = saved.api_key or reader_saved.api_key
            saved.model = saved.model or reader_saved.model
            saved.character_detail = saved.character_detail or reader_saved.character_detail
        end
        saved.api_key = saved.api_key
        or G_reader_settings:readSetting("booknotes_api_key")
        or G_reader_settings:readSetting("gemini_api_key")
        or G_reader_settings:readSetting("openai_api_key")
        saved.api_url = saved.api_url
        or G_reader_settings:readSetting("booknotes_api_url")
        saved.model = saved.model
        or G_reader_settings:readSetting("booknotes_model")
    end

    local api_url = self:normalizeApiUrl(saved.api_url)
    local api_key = (saved.api_key or ""):match("^%s*(.-)%s*$")
    local model = "gpt-5-search-api"

    return {
        api_url = api_url,
        api_key = api_key,
        model = model,
        character_detail = ({brief=true, standard=true, detailed=true})[saved.character_detail or ""] and saved.character_detail or "standard",
    }
end

-- saveConfig: Persists API settings directly to koreader/settings/booknotes_config.lua
-- and mirrors to G_reader_settings so it survives restarts reliably.
function BookNotes:saveConfig(cfg)
    cfg.api_url = self:normalizeApiUrl(cfg.api_url)
    local cfg_path = self:getConfigFilePath()
    local parent_dir = cfg_path:match("^(.*)/")
    if parent_dir and parent_dir ~= "" then
        util.makePath(parent_dir)
    end
    local serialized = string.format(
        "return {\n    api_url = %q,\n    api_key = %q,\n    model = %q,\n    character_detail = %q,\n}\n",
        cfg.api_url or "",
        cfg.api_key or "",
        cfg.model or "",
        cfg.character_detail or "standard"
    )
    local file, err = io.open(cfg_path, "w")
    if file then
        file:write(serialized)
        file:close()
    else
        logger.warn("BookNotes: Could not write config file: " .. tostring(err))
    end
    if G_reader_settings then
        G_reader_settings:saveSetting(SETTINGS_KEY, cfg)
        if G_reader_settings.flush then
            G_reader_settings:flush()
        end
    end
end
-- showApiSettingsDialog: Lets the user configure endpoint, API key, and model inside KOReader.
function BookNotes:showApiSettingsDialog(on_saved)
    local cfg = self:getConfig()
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local dlg
    dlg = MultiInputDialog:new{
        title = _("Character Generator API Settings"),
        fields = {
            {
                text = cfg.api_url,
                input = cfg.api_url,
                hint = _("Chat Completions URL (e.g. https://api.openai.com/v1/chat/completions)"),
            },
            {
                text = cfg.api_key,
                input = cfg.api_key,
                hint = _("API Key"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dlg:getFields()
                        local new_cfg = {
                            api_url = self:normalizeApiUrl(fields[1]),
                            api_key = (fields[2] or ""):match("^%s*(.-)%s*$"),
                            model = "gpt-5-search-api",
                            character_detail = cfg.character_detail,
                        }
                        if new_cfg.api_key == "" then
                            UIManager:show(InfoMessage:new{
                                text = _("Please enter an API key before saving."),
                                timeout = 3,
                            })
                            return
                        end
                        self:saveConfig(new_cfg)
                        UIManager:close(dlg)
                        if on_saved then
                            UIManager:scheduleIn(0.1, function()
                                on_saved()
                            end)
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("API settings saved."),
                                timeout = 2,
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end
-- getBookMeta: Resolves title and author from book_props, open document, or sidecar metadata.
function BookNotes:getBookMeta(book_path, book_props)
    local props = book_props
    if not props then
        local active_doc = self.ui and self.ui.document and self.ui.document.file
        if (not book_path or active_doc == book_path) then
            if self.ui and self.ui.doc_props then
                props = self.ui.doc_props
            elseif self.ui and self.ui.document and self.ui.document.getProps then
                props = self.ui.document:getProps()
            end
        end
    end
    if (not props or (not props.title and not props.display_title)) and book_path then
        local ok, ds = pcall(DocSettings.open, DocSettings, book_path)
        if ok and ds then
            local sidecar_props = ds:readSetting("doc_props")
            if sidecar_props then
                props = sidecar_props
            end
        end
    end
    local title = props and (props.display_title or props.title)
    if not title or title == "" then
        local target_path = book_path or (self.ui and self.ui.document and self.ui.document.file)
        if target_path then
            local filename = target_path:match("/([^/]+)$") or target_path
            title = filename:gsub("%.[^.]+$", "")
        end
    end
    if not title or title == "" then
        title = _("Book Notes")
    end
    local author = props and (props.authors or props.author) or ""
    if type(author) == "table" then
        author = table.concat(author, ", ")
    end
    return title, author
end
-- getBookTitle: Resolves a book's title from metadata, falling back to filename.
function BookNotes:getBookTitle(book_path, book_props)
    local title = self:getBookMeta(book_path, book_props)
    return title
end
-- showBookNotes: Opens notes for the currently open book in Reader.
function BookNotes:showBookNotes()
    logger.info("BookNotes: Showing notes...")
    if not self.ui or not self.ui.document or not self.ui.document.file then
        logger.warn("BookNotes: No book file found.")
        UIManager:show(InfoMessage:new{
            text = _("Please open a book first."),
            timeout = 3,
        })
        return
    end
    self:showBookNotesForPath(self.ui.document.file, nil)
end
-- showBookNotesForPath: Finds or creates book_notes.txt for book_path and opens the viewer.
function BookNotes:showBookNotesForPath(book_path, book_props)
    if not book_path or book_path == "" then
        return
    end
    local book_title = self:getBookTitle(book_path, book_props)
    logger.info("BookNotes: Book path: " .. book_path)
    local sdr_path = self:findSDRPath(book_path)
    if not sdr_path then
        UIManager:show(InfoMessage:new{
            text = _("Could not find the notes directory for this book."),
            timeout = 3,
        })
        return
    end
    local notes_file_path = ffiUtil.joinPath(sdr_path, self.NOTE_FILENAME)
    logger.info("BookNotes: Notes file path: " .. notes_file_path)
    local attr = lfs.attributes(notes_file_path)
    if not (attr and attr.mode == "file") then
        local created, err = self:createDefaultNotesFile(sdr_path, notes_file_path)
        if not created then
            logger.warn("BookNotes: Failed to create notes file: " .. tostring(err))
            UIManager:show(InfoMessage:new{
                text = T(("Could not create %1."), self.NOTE_FILENAME),
                timeout = 3,
            })
            return
        end
        UIManager:show(InfoMessage:new{
            text = T(("Created %1 in:\n%2"), self.NOTE_FILENAME, sdr_path),
            timeout = 4,
        })
    end
    self:showUnifiedNotes(notes_file_path, book_title, book_path, book_props)
end
-- generateCharactersForPath: Generates or merges setup-only character summaries via LLM API
-- and saves to === Characters ===. When is_merge is true, keeps existing entries untouched
-- and appends only newly discovered [Major] and [Minor] characters.
function BookNotes:generateCharactersForPath(book_path, book_props, is_merge)
    if not book_path or book_path == "" then
        return
    end
    local cfg = self:getConfig()
    if not cfg.api_key or cfg.api_key == "" then
        self:showApiSettingsDialog(function()
            self:generateCharactersForPath(book_path, book_props, is_merge)
        end)
        return
    end
    local book_title, book_author = self:getBookMeta(book_path, book_props)
    local sdr_path = self:findSDRPath(book_path)
    if not sdr_path then
        UIManager:show(InfoMessage:new{
            text = _("Could not find the notes directory for this book."),
            timeout = 3,
        })
        return
    end
    local notes_file_path = ffiUtil.joinPath(sdr_path, self.NOTE_FILENAME)
    local existing_chars = ""
    local attr = lfs.attributes(notes_file_path)
    if attr and attr.mode == "file" then
        local existing_sections = self:parseNotesFile(notes_file_path)
        existing_chars = (existing_sections and existing_sections["Characters"]) or ""
    end
    -- If Fill Gaps is triggered on an empty Characters section, run full generation instead
    if is_merge and (existing_chars == "" or existing_chars == "-") then
        is_merge = false
    end
    local function startRequest()
        if is_merge then
            self:fetchAndMergeMissingCharacters(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, existing_chars)
        else
            self:fetchAndSaveCharacterList(book_title, book_author, sdr_path, notes_file_path, book_path, book_props)
        end
    end
    local function runGeneration()
        local ok_net, NetworkMgr = pcall(require, "ui/network/manager")
        if ok_net and NetworkMgr then
            if NetworkMgr.isOnline and not NetworkMgr:isOnline() then
                if NetworkMgr.turnOnWifiAndWaitForConnection then
                    NetworkMgr:turnOnWifiAndWaitForConnection(startRequest)
                    return
                elseif NetworkMgr.runWhenOnline then
                    NetworkMgr:runWhenOnline(startRequest)
                    return
                end
            end
        end
        startRequest()
    end
    if not is_merge and existing_chars ~= "" and existing_chars ~= "-" then
        UIManager:show(ConfirmBox:new{
            text = T(_('Replace all existing character notes for "%1" with fresh spoiler-restricted notes? A local backup will be created before saving. Summary and Quotes will be preserved.'), book_title),
            ok_text = _("Replace Characters"),
            ok_callback = runGeneration,
        })
        return
    end
    runGeneration()
end
-- extractCompletionText: Pulls assistant text from Chat Completions or Responses-style payloads.
function BookNotes:extractCompletionText(parsed)
    if type(parsed) ~= "table" then
        return nil
    end
    local choice = parsed.choices and parsed.choices[1]
    if choice and type(choice.message) == "table" then
        local msg_content = choice.message.content
        if type(msg_content) == "string" and not msg_content:match("^%s*$") then
            return msg_content
        elseif type(msg_content) == "table" then
            local parts = {}
            for _, item in ipairs(msg_content) do
                if type(item) == "table" and type(item.text) == "string" then
                    table.insert(parts, item.text)
                elseif type(item) == "string" then
                    table.insert(parts, item)
                end
            end
            local joined = table.concat(parts, "\n")
            if not joined:match("^%s*$") then
                return joined
            end
        end
    end
    if type(parsed.output_text) == "string" and not parsed.output_text:match("^%s*$") then
        return parsed.output_text
    end
    return nil
end
-- callChatCompletion: Helper for OpenAI-compatible /chat/completions POST requests.
function BookNotes:callChatCompletion(cfg, messages)
    if cfg.api_url ~= "https://api.openai.com/v1/chat/completions" then
        return nil, "Web search requires the official OpenAI API endpoint"
    end
    local json = require("json")
    local http = require("socket.http")
    local https = require("ssl.https")
    local ltn12 = require("ltn12")
    local body_table = {
        model = "gpt-5-search-api",
        messages = messages,
        web_search_options = { search_context_size = "high" },
    }
    local payload = json.encode(body_table)
    local response_chunks = {}
    local requester = cfg.api_url:match("^https://") and https or http
    local res, code, headers = requester.request{
        url = cfg.api_url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Authorization"] = "Bearer " .. cfg.api_key,
            ["Content-Length"] = tostring(#payload),
        },
        source = ltn12.source.string(payload),
        sink = ltn12.sink.table(response_chunks),
    }
    local raw_body = table.concat(response_chunks)
    if not res or tonumber(code) ~= 200 then
        logger.warn("BookNotes: API request failed: url=" .. tostring(cfg.api_url) .. " code=" .. tostring(code) .. " body=" .. raw_body:sub(1, 300))
        local status = tonumber(code)
        local ok_error, decoded = pcall(json.decode, raw_body)
        local api_error = ok_error and type(decoded) == "table" and decoded.error or nil
        local error_code = type(api_error) == "table" and tostring(api_error.code or api_error.type or "") or ""
        if status == 429 and (error_code == "insufficient_quota" or error_code == "billing_hard_limit_reached" or raw_body:lower():find("exceeded your current quota", 1, true)) then
            return nil, "API quota exhausted; check billing"
        end
        if status == 429 or status == 500 or status == 502 or status == 503 or status == 504 then
            local retry_after = type(headers) == "table" and tonumber(headers["retry-after"] or headers["Retry-After"]) or nil
            return nil, tostring(status), retry_after or 0
        end
        return nil, tostring(code or "connection error")
    end
    if raw_body:match("^%s*<") then
        logger.warn("BookNotes: Received HTML instead of JSON from " .. tostring(cfg.api_url))
        return nil, "invalid api_url (received HTML, check API endpoint)"
    end
    local ok_json, parsed = pcall(json.decode, raw_body)
    local content = ok_json and self:extractCompletionText(parsed) or nil
    if not content or content:match("^%s*$") then
        local finish_reason = ok_json
        and parsed
        and parsed.choices
        and parsed.choices[1]
        and parsed.choices[1].finish_reason
        logger.warn("BookNotes: Empty response from API (finish_reason=" .. tostring(finish_reason) .. "): " .. raw_body:sub(1, 500))
        if finish_reason == "length" then
            return nil, "empty response (token limit)"
        end
        return nil, "empty response"
    end
    local choice = type(parsed) == "table" and parsed.choices and parsed.choices[1]
    if choice and choice.finish_reason == "length" then
        logger.warn("BookNotes v22: API response truncated (token limit)")
        return nil, "Incomplete response (token limit)"
    end
    return (content:match("^%s*(.-)%s*$")), nil
end
-- Strict structured API output; legacy text is read only from local notes.
local function trim(v) return (v:match("^%s*(.-)%s*$")) end
local honorifics = {mr=true, mrs=true, ms=true, miss=true, dr=true, doctor=true,
    justice=true, judge=true, sir=true, lady=true, lord=true, professor=true,
    inspector=true, detective=true, captain=true, colonel=true, major=true,
    general=true, lieutenant=true, sergeant=true, reverend=true, rev=true}
local function nameKey(v)
    local plain = trim(v:lower():gsub("[.]", ""))
    local words = {}
    for word in plain:gmatch("%S+") do words[#words+1] = word end
    -- Only strip titles when a multi-word personal name remains.
    -- Never infer that a surname alone identifies the same person.
    local first = 1
    while first < #words and honorifics[words[first]] do first = first + 1 end
    if #words - first + 1 >= 2 then plain = table.concat(words, " ", first) end
    return plain:gsub("[%p%s]", ""):gsub("“", ""):gsub("”", ""):gsub("’", "")
end
local function validName(v)
    if type(v) ~= "string" then return false end
    local l = v:lower()
    return #v > 0 and #v <= 100 and not v:find("[:/\n\r%[%]!?]")
        and not l:match("^here is") and not l:match("^here are")
        and not l:match("^this is") and not l:match("^alternate title")
        and not l:match("^publication") and not l:match("^sources")
        and l ~= "uk title" and l ~= "us title" and l ~= "british title"
        and l ~= "american title" and l ~= "none" and l ~= "unknown"
end
local function cleanDescription(v)
    if type(v) ~= "string" then return "" end
    v = v:gsub("%(%[[^%]]+%]%(%s*https?%s*:%s*[^%)]*%)%)", "")
    v = v:gsub("%[[^%]]+%]%(%s*https?%s*:%s*[^%)]*%)", "")
    v = v:gsub("https?%s*:%s*//[^%s%)%]]+", "")
    return trim(v:gsub("%s+", " "))
end
-- Never use alternative identities as matching keys or display labels.
local function safeName(name)
    if type(name) ~= "string" then return "" end
    return trim((name:gsub("%b()", ""):gsub("%b[]", "")))
end
local function legacyRows(text)
    local rows = {}
    for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
        local name, desc = line:match("^%s*%- ([^:]+):%s*(.+)$")
        if name then rows[#rows+1] = {name=safeName(name), description=desc} end
    end
    return rows
end
local function mergeRows(rows, book_title, book_author)
    local result, index = {}, {}
    for _, row in ipairs(rows) do
        if type(row) == "table" then
            local name = safeName(row.name)
            local desc = cleanDescription(row.description)
            local key = nameKey(name)
            if validName(name) and key ~= "" and desc ~= "" and not index[key] then
                index[key] = true
                result[#result+1] = {name=name, description=desc}
            end
        end
    end
    table.sort(result, function(a,b) return a.name:lower() < b.name:lower() end)
    local lines = {}
    for _, row in ipairs(result) do
        lines[#lines+1] = "- " .. row.name .. ": " .. row.description
    end
    return table.concat(lines, "\n"), #lines
end
function BookNotes:normalizeGeneratedCharacters(text, book_title, book_author)
    return mergeRows(legacyRows(text), book_title, book_author)
end
function BookNotes:countCharacterEntries(text)
    local _, count = self:normalizeGeneratedCharacters(text)
    return count
end
function BookNotes:parseStructuredCharacters(raw)
    local json = require("json")
    raw = trim(raw or ""):gsub("^\239\187\191", "")
    local function decode(candidate)
        local ok, data = pcall(json.decode, candidate)
        if not ok or type(data) ~= "table" then return nil end
        local list = data.characters
        if list == nil and candidate:match("^%s*%[") then list = data end
        if type(list) ~= "table" then return nil end
        local rows = {}
        for _, row in ipairs(list) do
            if type(row) == "table" and validName(safeName(row.name)) and cleanDescription(row.description) ~= "" then
                rows[#rows+1] = {name=safeName(row.name), description=row.description}
            else
                return nil
            end
        end
        if next(list) ~= nil and #rows == 0 then return nil end
        return rows
    end
    local rows = decode(raw)
    if rows then return rows end
    -- Extract complete JSON containers without treating braces in strings as syntax.
    -- Do not recover partial/truncated character lists or interpret arbitrary prose.
    local stack, start, quoted, escaped = {}, nil, false, false
    for i = 1, #raw do
        local c = raw:sub(i,i)
        if start then
            if quoted then
                if escaped then escaped = false
                elseif c == "\\" then escaped = true
                elseif c == '"' then quoted = false end
            elseif c == '"' then quoted = true
            elseif c == "{" or c == "[" then stack[#stack+1] = c
            elseif c == "}" or c == "]" then
                local expected = c == "}" and "{" or "["
                if stack[#stack] ~= expected then
                    stack, start = {}, nil
                else
                    stack[#stack] = nil
                    if #stack == 0 then
                        rows = decode(raw:sub(start,i))
                        if rows then return rows end
                        start = nil
                    end
                end
            end
        elseif c == "{" or c == "[" then
            start, stack, quoted, escaped = i, {c}, false, false
        end
    end
    return nil, start and "Incomplete JSON container" or "No valid character JSON container"
end
function BookNotes:mergeCharactersBlockNonDestructive(existing, additions, book_title, book_author)
    local rows = legacyRows(additions)
    for _, row in ipairs(legacyRows(existing)) do rows[#rows+1] = row end
    return mergeRows(rows, book_title, book_author)
end

function BookNotes:runWebCharacterSearch(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, fill_gaps, attempt)
    attempt = attempt or 0
    local cfg = self:getConfig()
    local wait_msg = InfoMessage:new{ text = T(_('Searching the web for characters in "%1"...'), book_title) }
    UIManager:show(wait_msg)
    UIManager:forceRePaint()
    local ok, result, detail, retry_after = pcall(function()
        local sections = self:parseNotesFile(notes_file_path)
        local existing = (sections and sections.Characters) or ""
        local old, before = self:normalizeGeneratedCharacters(existing, book_title, book_author)
        local prompt = "Research the novel " .. book_title .. " by " .. (book_author or "") .. [[ using online sources. Identify alternate publication titles only for searching. Distinguish the novel from adaptations.
CHARACTER DISCOVERY: Research a comprehensive roster of identifiable characters across the novel, including central, recurring, supporting and incidental characters. Consult multiple sources, including character indexes, cast lists, book previews, online editions and spoiler-free reviews. Search alternate publication titles where applicable. Include first-name-only characters, relatives, children, household staff, witnesses, colleagues and characters introduced by titles or descriptive labels. Do not restrict discovery to characters appearing in the opening pages. Include characters introduced later in ordinary, non-revelatory circumstances, but omit a character if their very existence or initial label would reveal a twist. Do not omit an otherwise safe character merely because their subsequent role involves spoilers or little safe information is available. No fixed character count.
STRICT SPOILER PROTECTION: Assume the reader has just started the book. For each character use only the name and neutral facts available at their initial non-revelatory introduction. Prefer introductory passages and spoiler-free material for descriptions; do not reproduce facts from solution discussions or later plot developments. Never provide aliases, alternate identities, parenthetical names, expanded mysterious initials, disguises, impersonations, hidden connections, secret relationships, pregnancies, motives, suspicions, alibis, criminal involvement, deaths, fates or later events. Never confirm or deny suspicions. Do not link apparently separate characters. Describe openly established occupation, personality, appearance or relationships when safe; otherwise give a brief neutral description, even just a few words. If uncertain about a detail, omit the detail rather than the character, unless the name or existence itself is unsafe. Never invent details or imply narrative importance. Spoiler prevention takes absolute priority over descriptive detail and identity matching, not over inclusion of safely identifiable characters. Return each safe character exactly once. Return ONLY JSON in this shape: {"characters":[{"name":"Initial character name","description":"Brief introduction-only description."}]}. No aliases field, citations, URLs, classifications or commentary.]]
        local detail_instructions = {
            brief = "Prefer one concise identifying sentence.",
            standard = "Prefer two to three informative sentences about occupation, personality, appearance and openly established relationships when safe.",
            detailed = "Prefer three to five informative sentences about occupation, personality, appearance and openly established relationships when safe.",
        }
        prompt = prompt .. "\nDESCRIPTION DETAIL: " .. detail_instructions[cfg.character_detail or "standard"] .. " Length is a preference, never a quota. All spoiler restrictions override length. Never invent or pad details."
        if fill_gaps then
            local names = {}
            for name in ("\n" .. old):gmatch("\n%- ([^:\n]+):") do names[#names+1] = name end
            prompt = prompt .. "\nSearch specifically for characters missing from this existing roster: " .. table.concat(names, "; ") .. ". Return only missing characters in the same JSON format, or {\"characters\":[]} if none are found."
        end
        logger.info("BookNotes v22: Search prompt: " .. prompt)
        local raw, err, retry_delay = self:callChatCompletion(cfg, {{role="user", content=prompt}})
        logger.info("BookNotes v22: Search response received=" .. tostring(raw ~= nil))
        if not raw then return nil, err, retry_delay end
        local rows, parse_error = self:parseStructuredCharacters(raw)
        if not rows then
            logger.warn("BookNotes v22: Structured response rejected; bytes=" .. #raw .. "; reason=" .. tostring(parse_error))
            -- Retry once with the same spoiler constraints and a stricter format reminder.
            local retry_prompt = prompt .. "\nFORMAT CORRECTION: Return a single complete JSON object with a characters array. Use double-quoted JSON strings, escape embedded quotes, and do not add Markdown or commentary. Keep all spoiler restrictions."
            raw, err, retry_delay = self:callChatCompletion(cfg, {{role="user", content=retry_prompt}})
            if not raw then return nil, err, retry_delay end
            rows, parse_error = self:parseStructuredCharacters(raw)
            if not rows then
                logger.warn("BookNotes v22: Format retry rejected; bytes=" .. #raw .. "; reason=" .. tostring(parse_error))
                return nil, "Invalid structured character response after format retry"
            end
        end
        local clean, found = mergeRows(rows, book_title, book_author)
        if found == 0 then
            if fill_gaps then return before, 0 end
            return nil, "No usable named characters returned"
        end
        -- Full generation replaces old descriptions; Fill Gaps preserves them.
        local merged, total = clean, found
        if fill_gaps then
            merged, total = self:mergeCharactersBlockNonDestructive(old, clean, book_title, book_author)
        end
        logger.info("BookNotes v22: Existing=" .. before .. "; parsed=" .. found .. "; merged=" .. total)
        local content = ""
        local f = io.open(notes_file_path, "r")
        if f then
            local read, read_err = f:read("*a"); f:close()
            if not read then return nil, "Could not read notes: " .. tostring(read_err) end
            content = read
        elseif lfs.attributes(notes_file_path) then return nil, "Could not open existing notes" end
        util.makePath(sdr_path)
        if not fill_gaps and lfs.attributes(notes_file_path) then
            if not f then return nil, "Could not read existing notes for backup" end
            local base = notes_file_path .. ".replace." .. os.date("%Y%m%d-%H%M%S") .. ".bak"
            local backup, n = base, 1
            while lfs.attributes(backup) do
                backup = base .. "." .. tostring(n); n = n + 1
            end
            local backed, backup_err = self:writeNotesFile(backup, content)
            if not backed then return nil, "Backup failed; notes unchanged: " .. tostring(backup_err) end
        end
        local temp = notes_file_path .. ".generation.tmp"
        local written, write_err = self:writeNotesFile(temp, self:upsertCharactersSection(content, merged))
        if written then written, write_err = os.rename(temp, notes_file_path) end
        if not written then os.remove(temp) end
        if not written then return nil, write_err or "Could not save notes" end
        return total, fill_gaps and (total - before) or total
    end)
    UIManager:close(wait_msg)
    if ok and result == nil and retry_after ~= nil and attempt < 4 then
        local delay = math.max(5 * 2^attempt, retry_after)
        if delay <= 300 then
            local notice = InfoMessage:new{ text=T(_("Temporary API error %1. Retrying in %2 seconds (%3/4)."), tostring(detail), tostring(delay), tostring(attempt+1)) }
            UIManager:show(notice)
            UIManager:scheduleIn(delay, function()
                UIManager:close(notice)
                self:runWebCharacterSearch(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, fill_gaps, attempt+1)
            end)
            return
        end
    end
    if not ok or result == nil then
        local err = tostring(ok and detail or result)
        logger.warn("BookNotes v22: Search failed: " .. err)
        UIManager:show(InfoMessage:new{ text=T(_("Web search failed; existing notes unchanged (%1)."), err), timeout=5 })
        return
    end
    UIManager:show(InfoMessage:new{ text=T(_("Characters: %1 (%2 returned or added)."), tostring(result), tostring(detail)), timeout=2 })
    self:showUnifiedNotes(notes_file_path, book_title, book_path, book_props)
end

function BookNotes:fetchAndSaveCharacterList(book_title, book_author, sdr_path, notes_file_path, book_path, book_props)
    return self:runWebCharacterSearch(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, false)
end

function BookNotes:fetchAndMergeMissingCharacters(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, existing_chars)
    return self:runWebCharacterSearch(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, true)
end
-- upsertCharactersSection: Inserts or replaces the === Characters === section while keeping other sections.
function BookNotes:upsertCharactersSection(existing_content, characters_text)
    if not existing_content or existing_content:match("^%s*$") then
        return "=== Characters ===\n" .. characters_text .. "\n\n=== Summary ===\n\n=== Quotes ===\n"
    end
    local lines = {}
    for line in (existing_content .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
    end
    if #lines > 0 and lines[#lines] == "" then
        table.remove(lines)
    end
    local out = {}
    local in_characters = false
    local replaced = false
    local header_pattern = "^%s*===%s*([^=]+)%s*===%s*$"
    for _, line in ipairs(lines) do
        local header = line:match(header_pattern)
        if header then
            local clean_header = header:match("^%s*(.-)%s*$")
            if clean_header:lower() == "characters" then
                in_characters = true
                replaced = true
                table.insert(out, "=== Characters ===")
                table.insert(out, characters_text)
                table.insert(out, "")
            else
                in_characters = false
                table.insert(out, line)
            end
        elseif not in_characters then
            table.insert(out, line)
        end
    end
    if not replaced then
        return "=== Characters ===\n" .. characters_text .. "\n\n" .. existing_content
    end
    return table.concat(out, "\n")
end
-- isInDocSettings: Returns true if path sits under KOReader's docsettings directory.
function BookNotes:isInDocSettings(path)
    if not path then
        return false
    end
    local docsettings_root = ffiUtil.joinPath(DataStorage:getDataDir(), "docsettings")
    return path == docsettings_root or path:sub(1, #docsettings_root + 1) == (docsettings_root .. "/")
end
-- getDocSettingsMirrorPath: Builds the central docsettings path for book_path
-- even if KOReader's metadata location setting is currently different.
function BookNotes:getDocSettingsMirrorPath(book_path)
    local docsettings_root = ffiUtil.joinPath(DataStorage:getDataDir(), "docsettings")
    local rel_path = book_path:gsub("^/+", "")
    local sdr_rel = rel_path:gsub("%.[^./]+$", "") .. ".sdr"
    return ffiUtil.joinPath(docsettings_root, sdr_rel)
end
-- findSDRPath: Prefers docsettings .sdr paths, then falls back to DocSettings and book_dir.
function BookNotes:findSDRPath(book_path)
    local raw_candidates = {}
    local function add_candidate(path)
        if path and path ~= "" then
            table.insert(raw_candidates, path)
        end
    end
    local active_doc = self.ui and self.ui.document and self.ui.document.file
    if active_doc == book_path and self.ui and self.ui.doc_settings and self.ui.doc_settings.data_dir then
        add_candidate(self.ui.doc_settings.data_dir)
    end
    if DocSettings.findSidecarDir then
        add_candidate(DocSettings:findSidecarDir(book_path))
    end
    if DocSettings.getSidecarDir then
        add_candidate(DocSettings:getSidecarDir(book_path))
    end
    add_candidate(self:getDocSettingsMirrorPath(book_path))
    local book_dir = book_path:match("^(.*)/") or "."
    local book_filename_ext = book_path:match("/([^/]+)$") or book_path
    local book_base_name = book_filename_ext:gsub("%.[^.]+$", "")
    add_candidate(ffiUtil.joinPath(book_dir, book_base_name .. ".sdr"))
    add_candidate(ffiUtil.joinPath(book_dir, book_filename_ext .. ".sdr"))
    local docsettings_candidates = {}
    local other_candidates = {}
    local seen = {}
    for _, path in ipairs(raw_candidates) do
        if not seen[path] then
            seen[path] = true
            if self:isInDocSettings(path) then
                table.insert(docsettings_candidates, path)
            else
                table.insert(other_candidates, path)
            end
        end
    end
    local ordered = {}
    for _, path in ipairs(docsettings_candidates) do
        table.insert(ordered, path)
    end
    for _, path in ipairs(other_candidates) do
        table.insert(ordered, path)
    end
    for _, potential_path in ipairs(ordered) do
        local attr = lfs.attributes(potential_path)
        if attr and attr.mode == "directory" then
            logger.info("BookNotes: .sdr directory found: " .. potential_path)
            return potential_path
        end
    end
    if ordered[1] then
        logger.info("BookNotes: Using new .sdr directory: " .. ordered[1])
        return ordered[1]
    end
    logger.warn("BookNotes: .sdr directory not found.")
    return nil
end
-- writeNotesFile: Ensures parent directory exists and writes content to filepath.
function BookNotes:writeNotesFile(filepath, content)
    local parent_dir = filepath:match("^(.*)/")
    if parent_dir and parent_dir ~= "" then
        util.makePath(parent_dir)
    end
    local file, err = io.open(filepath, "w")
    if not file then
        return false, err
    end
    local written, write_err = file:write(content or "")
    local closed, close_err = file:close()
    if not written or not closed then return false, write_err or close_err end
    return true
end
-- createDefaultNotesFile: Ensures sdr_path exists and writes DEFAULT_NOTES_TEMPLATE.
function BookNotes:createDefaultNotesFile(sdr_path, notes_file_path)
    util.makePath(sdr_path)
    local ok, err = self:writeNotesFile(notes_file_path, DEFAULT_NOTES_TEMPLATE)
    if ok then
        logger.info("BookNotes: Created default notes file: " .. notes_file_path)
    end
    return ok, err
end
-- formatMinorLine: Formats a compact single-row minor character entry ("· Name — role") with hanging indent.
function BookNotes:formatMinorLine(name, desc)
    local inline = "· " .. name .. " — " .. desc
    if #inline <= MINOR_WRAP_WIDTH then
        return inline
    end
    local wrapped = wrapIndented(inline, MINOR_WRAP_WIDTH, MINOR_INDENT)
    return (wrapped:gsub("^" .. MINOR_INDENT, "", 1))
end
-- formatCharactersSection: Renders [Major] as two-line spaced blocks and [Minor] as a compact single-line list.
function BookNotes:formatCharactersSection(body)
    local clean, count = self:normalizeGeneratedCharacters(body)
    if count == 0 then return body end
    local blocks = {}
    for name, desc in clean:gmatch("%- ([^:\n]+): ([^\n]+)") do
        blocks[#blocks+1] = "• " .. name .. "\n" .. wrapIndented(desc, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT)
    end
    return "Characters\n" .. table.concat(blocks, "\n\n")
end
-- formatSectionBody: Applies display-only formatting for supported sections.
function BookNotes:formatSectionBody(section_name, body)
    if not body or body == "" then
        return ""
    end
    if section_name and section_name:lower():find("character") then
        return self:formatCharactersSection(body)
    end
    return body
end
-- buildUnifiedDisplay: Formats parsed sections into one readable view, skipping empty sections.
function BookNotes:buildUnifiedDisplay(sections, section_order)
    local blocks = {}
    if sections["GENEL"] then
        table.insert(blocks, sections["GENEL"])
    end
    for _, section_name in ipairs(section_order) do
        if section_name ~= "GENEL" then
            local body = self:formatSectionBody(section_name, sections[section_name])
            if body ~= "" then
                table.insert(blocks, section_name .. "\n" .. string.rep("─", 24) .. "\n" .. body)
            end
        end
    end
    return table.concat(blocks, "\n\n")
end
-- showUnifiedNotes: Opens all non-empty notes in TextViewer with Sections, Generate, Fill Gaps, Edit, and Close buttons.
function BookNotes:cleanUpCharacters(filepath, book_title, book_path, book_props)
    local sections = self:parseNotesFile(filepath)
    local body = sections and sections.Characters or ""
    local title, author = self:getBookMeta(book_path, book_props)
    local rows = legacyRows(body)
    for line in (body .. "\n"):gmatch("(.-)\n") do
        local v = trim(line)
        if v ~= "" and v ~= "[Major]" and v ~= "[Minor]" and v ~= "[Supporting]" then
            local name, desc = v:match("^%- ([^:]+):%s*(.+)$")
            if not name or not validName(trim(name)) or cleanDescription(desc) == "" then
                UIManager:show(InfoMessage:new{ text=_("Cleanup skipped: unrecognized character entry. Notes unchanged."), timeout=4 })
                return
            end
        end
    end
    local clean, count = mergeRows(rows, title or book_title, author)
    if count == 0 then return end
    local f = io.open(filepath, "r")
    if not f then return end
    local content = f:read("*a"); f:close()
    local updated = self:upsertCharactersSection(content, clean)
    if updated ~= content then
        local backup = filepath .. ".cleanup.bak"
        if lfs.attributes(backup) then backup = backup .. "." .. tostring(os.time()) end
        local ok = self:writeNotesFile(backup, content)
        if not ok then UIManager:show(InfoMessage:new{ text=_("Backup failed; notes unchanged."), timeout=4 }); return end
        local temp = filepath .. ".cleanup.tmp"
        local saved = self:writeNotesFile(temp, updated)
        if not saved or not os.rename(temp, filepath) then
            os.remove(temp)
            UIManager:show(InfoMessage:new{ text=_("Cleanup failed; notes unchanged."), timeout=4 }); return
        end
    end
    UIManager:show(InfoMessage:new{ text=T(_("Characters: %1 (%2 duplicates removed)."), tostring(count), tostring(#rows-count)), timeout=3 })
end

function BookNotes:searchCharacters(filepath, book_title)
    local sections = self:parseNotesFile(filepath)
    local body = sections and sections.Characters or ""
    local clean = self:normalizeGeneratedCharacters(body)
    local dialog
    dialog = InputDialog:new{
        title = _("Search Characters"),
        input = "", input_type = "text",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local query = trim(dialog:getInputText() or ""):lower()
                if query == "" then return end
                local matches = {}
                for name, desc in clean:gmatch("%- ([^:\n]+): ([^\n]+)") do
                    if name:lower():find(query, 1, true) then
                        matches[#matches+1] = "• " .. name .. "\n" .. wrapIndented(desc, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT)
                    end
                end
                UIManager:close(dialog)
                local results
                results = TextViewer:new{
                    title = T(_("Character matches: %1"), tostring(#matches)),
                    text = #matches > 0 and table.concat(matches, "\n\n") or _("No matching characters."),
                    width = Screen:getWidth() * 0.92, height = Screen:getHeight() * 0.9,
                    buttons_table = {{{text = _("Search Again"), callback = function()
                        UIManager:close(results); self:searchCharacters(filepath, book_title)
                    end}, {text = _("Close"), callback = function() UIManager:close(results) end}}},
                }
                UIManager:show(results)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookNotes:showUnifiedNotes(filepath, book_title, book_path, book_props)
    book_title = book_title or self:getBookTitle(book_path, book_props)
    local target_book = book_path or (self.ui and self.ui.document and self.ui.document.file)
    local sections, section_order = self:parseNotesFile(filepath)
    if not sections then
        UIManager:show(InfoMessage:new{
            text = _("Error reading notes file."),
            timeout = 3,
        })
        return
    end
    local display_text = self:buildUnifiedDisplay(sections, section_order)
    if display_text == "" then
        self:editNotesFile(filepath, nil, book_title, target_book, book_props)
        return
    end
    local viewer
    local buttons_row = {}
    local named_count = 0
    for _, name in ipairs(section_order) do
        if name ~= "GENEL" and sections[name] and sections[name] ~= "" then
            named_count = named_count + 1
        end
    end
    if named_count > 1 then
        table.insert(buttons_row, {
            text = _("Sections"),
            callback = function()
                UIManager:close(viewer)
                self:showSectionMenu(sections, section_order, filepath, book_title, target_book, book_props)
            end,
        })
    end
    if target_book then
        table.insert(buttons_row, {
            text = _("Replace Characters"),
            callback = function()
                UIManager:close(viewer)
                self:generateCharactersForPath(target_book, book_props, false)
            end,
        })
        table.insert(buttons_row, {
            text = _("Fill Gaps"),
            callback = function()
                UIManager:close(viewer)
                self:generateCharactersForPath(target_book, book_props, true)
            end,
        })
    end
    table.insert(buttons_row, {
        text = _("Edit"),
        callback = function()
            UIManager:close(viewer)
            self:editNotesFile(filepath, nil, book_title, target_book, book_props)
        end,
    })
    table.insert(buttons_row, {
        text = _("Close"),
        is_enter_default = true,
        callback = function()
            UIManager:close(viewer)
        end,
    })
    viewer = TextViewer:new{
        title = book_title,
        text = display_text,
        width = Screen:getWidth() * 0.92,
        height = Screen:getHeight() * 0.9,
        buttons_table = {
            buttons_row,
            {{ text = _("Search Characters"), callback = function()
                self:searchCharacters(filepath, book_title)
            end }, { text = _("Clean Up Characters"), callback = function()
                UIManager:close(viewer)
                self:cleanUpCharacters(filepath, book_title, target_book, book_props)
                self:showUnifiedNotes(filepath, book_title, target_book, book_props)
            end }},
        },
    }
    UIManager:show(viewer)
end
-- parseNotesFile: Reads the note file line-by-line and parses it into sections.
-- Sections are delimited by '=== Header Name ==='.
function BookNotes:parseNotesFile(filepath)
    logger.info("BookNotes: Parsing file: " .. filepath)
    local file = io.open(filepath, "r")
    if not file then
        logger.warn("BookNotes: Could not open file: " .. filepath)
        return nil
    end
    local sections = {}
    local section_order = {}
    local current_section_name = nil
    local current_section_lines = {}
    local header_pattern = "^%s*===%s*([^=]+)%s*===%s*$"
    local function save_previous_section()
        if current_section_name then
            local section_text = table.concat(current_section_lines, "\n")
            section_text = section_text:match("^%s*(.-)%s*$") or ""
            if section_text ~= "" then
                sections[current_section_name] = section_text
                logger.dbg("BookNotes: Saved section: " .. current_section_name ..
                " (" .. string.len(section_text) .. " chars)")
            end
            current_section_lines = {}
        end
    end
    for line in file:lines() do
        local header_match = line:match(header_pattern)
        if header_match then
            save_previous_section()
            current_section_name = header_match:match("^%s*(.-)%s*$")
            table.insert(section_order
                , current_section_name)
            logger.dbg("BookNotes: New header found: " .. current_section_name)
        else
            if not current_section_name then
                current_section_name = "GENEL"
                table.insert(section_order, current_section_name)
            end
            table.insert(current_section_lines, line)
        end
    end
    save_previous_section()
    file:close()
    logger.info("BookNotes: Found " .. #section_order .. " sections.")
    return sections, section_order
end
-- showSectionMenu: Optional jump menu when you have multiple populated sections.
function BookNotes:showSectionMenu(sections, section_order, original_filepath, book_title, book_path, book_props)
    book_title = book_title or self:getBookTitle(book_path, book_props)
    local menu
    local item_table = {}
    table.insert(item_table, {
        text = _("📄 All Notes"),
        callback = function()
            UIManager:close(menu)
            self:showUnifiedNotes(original_filepath, book_title, book_path, book_props)
        end,
    })
    table.insert(item_table, {
        text = _("✏️ Edit Notes"),
        callback = function()
            self:editNotesFile(original_filepath, menu, book_title, book_path, book_props)
        end,
        separator = true,
    })
    for _, section_name in ipairs(section_order) do
        if section_name ~= "GENEL" and sections[section_name] and sections[section_name] ~= "" then
            local section_text = self:formatSectionBody(section_name, sections[section_name])
            table.insert(item_table, {
                text = "📑 " .. section_name,
                callback = function()
                    self:showSectionText(section_name, section_text, original_filepath, menu, book_title, book_path, book_props)
                end,
            })
        end
    end
    if sections["GENEL"] then
        table.insert(item_table, {
            text = ("📝 General Notes"),
            callback = function()
                self:showSectionText(("General Notes"), sections["GENEL"], original_filepath, menu, book_title, book_path, book_props)
            end,
            separator = true,
        })
    end
    menu = Menu:new{
        title = book_title,
        item_table = item_table,
        width = Screen:getWidth() * 0.9,
        height = Screen:getHeight() * 0.9,
    }
    UIManager:show(menu)
end
-- showSectionText: Displays a single section in TextViewer with All Notes/Edit/Close controls.
function BookNotes:showSectionText(title, text, filepath, parent_menu, book_title, book_path, book_props)
    book_title = book_title or self:getBookTitle(book_path, book_props)
    logger.info("BookNotes: Showing text for: " .. title)
    if not text or text == "" then
        UIManager:show(InfoMessage:new{
            text = _("This section is empty."),
            timeout = 2,
        })
        return
    end
    local viewer
    local buttons_row = {}
    if filepath then
        table.insert(buttons_row, {
            text = _("All Notes"),
            callback = function()
                UIManager:close(viewer)
                if parent_menu then
                    UIManager:close(parent_menu)
                end
                self:showUnifiedNotes(filepath, book_title, book_path, book_props)
            end,
        })
        table.insert(buttons_row, {
            text = _("Edit"),
            callback = function()
                UIManager:close(viewer)
                self:editNotesFile(filepath, parent_menu, book_title, book_path, book_props)
            end,
        })
    end
    table.insert(buttons_row, {
        text = _("Close"),
        is_enter_default = true,
        callback = function()
            UIManager:close(viewer)
        end,
    })
    viewer = TextViewer:new{
        title = book_title .. " — " .. title,
        text = text,
        width = Screen:getWidth() * 0.92,
        height = Screen:getHeight() * 0.9,
        buttons_table = {
            buttons_row,
        },
    }
    UIManager:show(viewer)
end
-- editNotesFile: Opens the full book_notes.txt file in an editable dialog and saves changes.
function BookNotes:editNotesFile(filepath, parent_menu, book_title, book_path, book_props)
    book_title = book_title or self:getBookTitle(book_path, book_props)
    logger.info("BookNotes: Editing notes file: " .. filepath)
    local content = ""
    local file = io.open(filepath, "r")
    if file then
        content = file:read("*a") or ""
        file:close()
    end
    local edit_dialog
    edit_dialog = InputDialog:new{
        title = book_title,
        input = content,
        input_type = "text",
        allow_newline = true,
        text_height = Screen:getHeight() * 0.35,
        cursor_at_end = false,
        scroll_to_bottom = false,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(edit_dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local updated_text = edit_dialog:getInputText()
                        local ok, err = self:writeNotesFile(filepath, updated_text)
                        if not ok then
                            logger.warn("BookNotes: Could not save notes file: " .. tostring(err))
                            UIManager:show(InfoMessage:new{
                                text = _("Could not save notes file."),
                                timeout = 3,
                            })
                            return
                        end
                        UIManager:close(edit_dialog)
                        if parent_menu then
                            UIManager:close(parent_menu)
                        end
                        UIManager:show(InfoMessage:new{
                            text = _("Notes saved."),
                            timeout = 2,
                        })
                        self:showUnifiedNotes(filepath, book_title, book_path, book_props)
                    end,
                },
            },
        },
    }
    UIManager:show(edit_dialog)
    edit_dialog:onShowKeyboard()
end
-- Return the plugin class
return BookNotes
