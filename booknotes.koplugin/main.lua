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
    logger.info("BookNotes: Plugin initialized.")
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
    local u = (url or ""):match("^%s*(.-)%s*$")
    if u == "" then
        return "https://api.openai.com/v1/chat/completions"
    end
    u = u:gsub("/+$", "")
    u = u:gsub("^https?://openai%.com", "https://api.openai.com")
    if u == "https://api.openai.com" or u == "https://api.openai.com/v1" then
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
    local model = (saved.model or "gpt-6-luna"):match("^%s*(.-)%s*$")

    return {
        api_url = api_url,
        api_key = api_key,
        model = model ~= "" and model or "gpt-6-luna",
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
        "return {\n    api_url = %q,\n    api_key = %q,\n    model = %q,\n}\n",
        cfg.api_url or "",
        cfg.api_key or "",
        cfg.model or ""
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
            {
                text = cfg.model,
                input = cfg.model,
                hint = _("Model (e.g. gpt-6-luna, gpt-4.1, gemini-2.5-flash)"),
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
                            model = (fields[3] or ""):match("^%s*(.-)%s*$"),
                        }
                        if new_cfg.model == "" then
                            new_cfg.model = "gpt-6-luna"
                        end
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
                text = T(_("Could not create %1."), self.NOTE_FILENAME),
                timeout = 3,
            })
            return
        end
        UIManager:show(InfoMessage:new{
            text = T(_("Created %1 in:\n%2"), self.NOTE_FILENAME, sdr_path),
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
            text = T(_('Replace existing Characters section for "%1"?'), book_title),
            ok_text = _("Generate"),
            ok_callback = runGeneration,
        })
        return
    end

    runGeneration()
end

-- isReasoningModel: Detects OpenAI reasoning models (gpt-5*, gpt-6*, o1*, o3*, o4*)
-- which consume max_completion_tokens on internal reasoning and reject temperature.
function BookNotes:isReasoningModel(model)
    local m = (model or ""):lower()
    if m:match("^o[134]") or m:match("^gpt%-5") or m:match("^gpt%-6") then
        return true
    end
    return false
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
function BookNotes:callChatCompletion(cfg, messages, reasoning_effort)
    local json = require("json")
    local http = require("socket.http")
    local https = require("ssl.https")
    local ltn12 = require("ltn12")

    local body_table = {
        model = cfg.model,
        messages = messages,
    }

    if self:isReasoningModel(cfg.model) then
        body_table.max_completion_tokens = 12000
        body_table.reasoning_effort = reasoning_effort or "medium"
    else
        body_table.temperature = 0.2
        body_table.max_tokens = 3000
    end

    local payload = json.encode(body_table)

    local response_chunks = {}
    local requester = cfg.api_url:match("^https://") and https or http
    local res, code = requester.request{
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
        return nil, tostring(code or "connection error")
    end

    if raw_body:match("^%s*<") then
        logger.warn("BookNotes: Received HTML instead of JSON from " .. tostring(cfg.api_url))
        return nil, "invalid api_url (received HTML, check api.openai.com)"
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

    return (content:match("^%s*(.-)%s*$")), nil
end

-- fetchAndMergeMissingCharacters: Audits the existing === Characters === block, finds omitted
-- characters (including spouses, former suitors, business owners, and non-village relatives),
-- and non-destructively inserts them into [Major] and [Minor] with 2-3 sentence descriptions.
function BookNotes:fetchAndMergeMissingCharacters(book_title, book_author, sdr_path, notes_file_path, book_path, book_props, existing_chars)
    local cfg = self:getConfig()
    local wait_msg = InfoMessage:new{
        text = T(_('Scanning for missing characters in "%1"...'), book_title),
    }
    UIManager:show(wait_msg)
    UIManager:forceRePaint()

    local ok_req, err_msg = pcall(function()
        local book_desc = book_title
        if book_author and book_author ~= "" then
            book_desc = book_title .. " by " .. book_author
        end

        local system_msg = {
            role = "system",
            content = "You are a meticulous literary reference assistant auditing a reader's existing character list for a specific novel. You catch every omitted character—including spouses/partners of suspects, former suitors/lovers, local business owners, hosts/relatives in other cities, servants, clergy, doctors, solicitors, and investigators—while never repeating or rewriting anyone already listed, and never confusing characters from other books by the same author.",
        }

        local merge_prompt = "Book: " .. book_desc .. "\n\n"
            .. "Existing character list (DO NOT repeat, rewrite, or re-list any character already present below, including maiden/married name variants):\n"
            .. existing_chars .. "\n\n"
            .. "Carefully check for any notable named characters who appear in " .. book_desc .. " but are MISSING from the list above:\n"
            .. "- Check every suspect and former suitor/romantic interest\n"
            .. "- Check the spouse or partner of every married character\n"
            .. "- Check local business owners, coach/shop/inn operators, and former servants (including married names)\n"
            .. "- Check family members, friends, or hosts in London or other towns who appear in scenes\n"
            .. "- Check doctors, solicitors, clergy, police, and minor witnesses\n"
            .. "- Do NOT include characters from other novels by this author.\n\n"
            .. "If truly zero notable characters are missing, output exactly: NONE\n\n"
            .. "Otherwise, output ONLY the missing characters grouped under exact markers:\n"
            .. "[Major]\n"
            .. "- Character Name: 2-3 vivid, informative setup sentences.\n"
            .. "[Minor]\n"
            .. "- Character Name: 2-3 concise, informative setup sentences.\n\n"
            .. "Rules:\n"
            .. "- Write 2-3 complete, well-crafted setup sentences for EVERY newly added character (covering their background/occupation, personality or social standing, and exact relationships/connections to other characters as introduced).\n"
            .. "- Keep natural name casing (never ALL CAPS).\n"
            .. "- Spoiler level: setup-only (only initial status, occupation, and relationships as introduced; zero culprits, killers, twists, hidden identities, or endings).\n"
            .. "- Output only the missing [Major] and/or [Minor] entries (or NONE) with no commentary."

        local additions, err = self:callChatCompletion(cfg, {
            system_msg,
            { role = "user", content = merge_prompt },
        }, "medium")

        UIManager:close(wait_msg)

        if not additions then
            UIManager:show(InfoMessage:new{
                text = T(_("Fill Gaps failed (%1)."), tostring(err)),
                timeout = 4,
            })
            return
        end

        if additions:match("^%s*NONE%s*$") then
            UIManager:show(InfoMessage:new{
                text = _("No missing characters found."),
                timeout = 2,
            })
            self:showUnifiedNotes(notes_file_path, book_title, book_path, book_props)
            return
        end

        local merged_chars = self:mergeCharactersBlockNonDestructive(existing_chars, additions)
        util.makePath(sdr_path)

        local existing_content = ""
        local existing_file = io.open(notes_file_path, "r")
        if existing_file then
            existing_content = existing_file:read("*a") or ""
            existing_file:close()
        end

        local updated_content = self:upsertCharactersSection(existing_content, merged_chars)
        local ok_write, write_err = self:writeNotesFile(notes_file_path, updated_content)
        if not ok_write then
            logger.warn("BookNotes: Could not write merged characters: " .. tostring(write_err))
            UIManager:show(InfoMessage:new{
                text = _("Could not save merged characters."),
                timeout = 3,
            })
            return
        end

        UIManager:show(InfoMessage:new{
            text = _("Added missing characters!"),
            timeout = 2,
        })
        self:showUnifiedNotes(notes_file_path, book_title, book_path, book_props)
    end)

    if not ok_req then
        UIManager:close(wait_msg)
        logger.warn("BookNotes: Merge error: " .. tostring(err_msg))
        UIManager:show(InfoMessage:new{
            text = T(_("Fill Gaps error: %1"), tostring(err_msg)),
            timeout = 4,
        })
    end
end

-- mergeCharactersBlockNonDestructive: Keeps existing === Characters === lines byte-for-byte
-- untouched and inserts newly discovered [Major] and [Minor] lines into their matching tiers.
function BookNotes:mergeCharactersBlockNonDestructive(existing_chars, additions_text)
    local major_add = {}
    local minor_add = {}
    local bucket = major_add

    for line in (additions_text .. "\n"):gmatch("(.-)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
            local marker = trimmed:match("^%[([^%]]+)%]%s*:?$")
            if marker and marker:lower():find("minor") then
                bucket = minor_add
            elseif marker and marker:lower():find("major") then
                bucket = major_add
            elseif not trimmed:match("^===") then
                local clean = trimmed:gsub("^[-•*·]%s*", "")
                if clean:find(":") or clean:find("—") or clean:find("–") then
                    table.insert(bucket, "- " .. clean)
                end
            end
        end
    end

    local lines = {}
    for line in (existing_chars .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
    end
    while #lines > 0 and lines[#lines]:match("^%s*$") do
        table.remove(lines)
    end

    local minor_idx = nil
    for i, line in ipairs(lines) do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed:match("^%[Minor%]") or trimmed:lower() == "minor characters" then
            minor_idx = i
            break
        end
    end

    if minor_idx then
        if #major_add > 0 then
            local insert_pos = minor_idx
            while insert_pos > 1 and lines[insert_pos - 1]:match("^%s*$") do
                insert_pos = insert_pos - 1
            end
            for _, item in ipairs(major_add) do
                table.insert(lines, insert_pos, item)
                insert_pos = insert_pos + 1
            end
            if lines[insert_pos] and not lines[insert_pos]:match("^%s*$") then
                table.insert(lines, insert_pos, "")
            end
        end
        if #minor_add > 0 then
            for _, item in ipairs(minor_add) do
                table.insert(lines, item)
            end
        end
    else
        if #major_add > 0 then
            for _, item in ipairs(major_add) do
                table.insert(lines, item)
            end
        end
        if #minor_add > 0 then
            table.insert(lines, "")
            table.insert(lines, "[Minor]")
            for _, item in ipairs(minor_add) do
                table.insert(lines, item)
            end
        end
    end

    return table.concat(lines, "\n")
end

-- fetchAndSaveCharacterList: Uses a 3-step recall + gap-audit + format pipeline so
-- primary suspects, spouses, business owners, and London/village acquaintances are not dropped.
function BookNotes:fetchAndSaveCharacterList(book_title, book_author, sdr_path, notes_file_path, book_path, book_props)
    local cfg = self:getConfig()
    local wait_msg = InfoMessage:new{
        text = T(_('Generating character list for "%1"...'), book_title),
    }
    UIManager:show(wait_msg)
    UIManager:forceRePaint()

    local ok_req, err_msg = pcall(function()
        local book_desc = book_title
        if book_author and book_author ~= "" then
            book_desc = book_title .. " by " .. book_author
        end

        local system_msg = {
            role = "system",
            content = "You are a meticulous literary reference assistant with encyclopedic knowledge of novels. You recall every named character—including spouses of suspects, former suitors/lovers, local business owners, relatives/hosts in other cities, servants, clergy, doctors, solicitors, and investigators—and never confuse characters from other books by the same author.",
        }

        -- Step 1: Initial recall across every group in the book.
        local recall_prompt = "Book: " .. book_desc .. "\n\n"
            .. "List EVERY named character who appears in THIS specific book, organized by group:\n"
            .. "1. Central household / victim's family & circle\n"
            .. "2. All suspects, former suitors/lovers, and their spouses or partners\n"
            .. "3. Local business owners, hotel/estate staff, and village/town residents\n"
            .. "4. Friends, relatives, or hosts in London or other towns\n"
            .. "5. Clergy, doctors, solicitors, servants, and maids\n"
            .. "6. Police, constables, and amateur sleuths\n"
            .. "7. Any other named minor characters\n\n"
            .. "Do not include characters who only appear in other books by the author."

        local cast_brainstorm, err1 = self:callChatCompletion(cfg, {
            system_msg,
            { role = "user", content = recall_prompt },
        }, "medium")

        if not cast_brainstorm then
            UIManager:close(wait_msg)
            UIManager:show(InfoMessage:new{
                text = T(_("Character generation failed (%1)."), tostring(err1)),
                timeout = 4,
            })
            return
        end

        -- Step 2: Explicit gap-audit to catch missed suspects, spouses, business owners, and non-village relatives.
        local audit_prompt = "Review your list for " .. book_desc .. " carefully and check for omissions:\n"
            .. "- Did you include EVERY suspect and former suitor/romantic interest?\n"
            .. "- Did you include the SPOUSE or partner of every married character?\n"
            .. "- Did you include local business owners, coach/shop/inn operators, and former servants (including married names)?\n"
            .. "- Did you include family members or hosts in London or other towns who appear in scenes?\n"
            .. "- Did you accidentally include anyone from a different book by this author?\n\n"
            .. "Output the COMPLETE, corrected master list of every named character in " .. book_desc .. " (both your original list and any missing characters you just caught)."

        local full_cast, err_audit = self:callChatCompletion(cfg, {
            system_msg,
            { role = "user", content = recall_prompt },
            { role = "assistant", content = cast_brainstorm },
            { role = "user", content = audit_prompt },
        }, "medium")

        if not full_cast then
            full_cast = cast_brainstorm
        end

        -- Step 3: Convert the audited cast into spoiler-free [Major] and [Minor] sections with 2-3 sentence descriptions.
        local format_prompt = "Using the complete audited cast list for " .. book_desc .. ", produce the final reader reference sheet.\n\n"
            .. "Output ONLY these two sections using exact markers:\n"
            .. "[Major]\n"
            .. "- Character Name: 2-3 vivid, informative setup sentences.\n"
            .. "[Minor]\n"
            .. "- Character Name: 2-3 concise, informative setup sentences.\n\n"
            .. "Rules:\n"
            .. "- Include EVERY named character from your audited list in either [Major] or [Minor]—do NOT drop anyone.\n"
            .. "- Put ALL protagonists, victims, suspects, former suitors/lovers, spouses of suspects, key family/household members, recurring hosts/relatives, and main investigators (typically 12 to 20 characters) under [Major], each described in 2-3 vivid, informative setup sentences covering background, demeanor, relationships, and initial role.\n"
            .. "- Put remaining secondary/minor named characters under [Minor], each also described in 2-3 concise, informative setup sentences identifying their role, social/household context, and connection to the cast.\n"
            .. "- Spoiler level: setup-only (only initial status, occupation, and relationships as introduced; zero culprits, killers, twists, hidden identities, or endings).\n"
            .. "- Output only the [Major] and [Minor] lists with no extra commentary."

        local generated, err2 = self:callChatCompletion(cfg, {
            system_msg,
            { role = "user", content = recall_prompt },
            { role = "assistant", content = cast_brainstorm },
            { role = "user", content = audit_prompt },
            { role = "assistant", content = full_cast },
            { role = "user", content = format_prompt },
        }, "low")

        UIManager:close(wait_msg)

        if not generated then
            UIManager:show(InfoMessage:new{
                text = T(_("Character generation failed (%1)."), tostring(err2)),
                timeout = 4,
            })
            return
        end

        util.makePath(sdr_path)

        local existing_content = ""
        local existing_file = io.open(notes_file_path, "r")
        if existing_file then
            existing_content = existing_file:read("*a") or ""
            existing_file:close()
        end

        local updated_content = self:upsertCharactersSection(existing_content, generated)
        local ok_write, write_err = self:writeNotesFile(notes_file_path, updated_content)
        if not ok_write then
            logger.warn("BookNotes: Could not write generated characters: " .. tostring(write_err))
            UIManager:show(InfoMessage:new{
                text = _("Could not save generated characters."),
                timeout = 3,
            })
            return
        end

        self:showUnifiedNotes(notes_file_path, book_title, book_path, book_props)
    end)

    if not ok_req then
        UIManager:close(wait_msg)
        logger.warn("BookNotes: Generation error: " .. tostring(err_msg))
        UIManager:show(InfoMessage:new{
            text = T(_("Generation error: %1"), tostring(err_msg)),
            timeout = 4,
        })
    end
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

    file:write(content or "")
    file:close()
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
    local major_blocks = {}
    local minor_lines = {}
    local mode = "major"

    for line in (body .. "\n"):gmatch("(.-)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
            local marker = trimmed:match("^%[([^%]]+)%]%s*:?$")
            if not marker then
                marker = trimmed:match("^%*%*([^*]+)%*%*%s*:?$")
            end
            if not marker then
                marker = trimmed:match("^#+%s*(.+)$")
            end

            if marker and marker:lower():find("minor") then
                mode = "minor"
            elseif marker and marker:lower():find("major") then
                mode = "major"
            else
                local entry = trimmed:gsub("^[-*]%s*", ""):gsub("^•%s*", ""):gsub("^·%s*", "")
                local name, desc = entry:match("^([^:]+):%s*(.+)$")
                if not (name and desc) then
                    name, desc = entry:match("^([^—–]+)%s+[—–]%s+(.+)$")
                end

                if mode == "minor" then
                    if name and desc then
                        name = name:match("^%s*(.-)%s*$")
                        table.insert(minor_lines, self:formatMinorLine(name, desc))
                    elseif entry:match("^[^:]+:%s*$") then
                        name = entry:gsub(":%s*$", ""):match("^%s*(.-)%s*$")
                        table.insert(minor_lines, "· " .. name)
                    else
                        local wrapped = wrapIndented(entry, MINOR_WRAP_WIDTH, MINOR_INDENT)
                        if #minor_lines > 0 then
                            minor_lines[#minor_lines] = minor_lines[#minor_lines] .. "\n" .. wrapped
                        else
                            table.insert(minor_lines, "· " .. entry)
                        end
                    end
                else
                    if name and desc then
                        name = name:match("^%s*(.-)%s*$")
                        table.insert(major_blocks, "• " .. name .. "\n" .. wrapIndented(desc, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT))
                    elseif entry:match("^[^:]+:%s*$") then
                        name = entry:gsub(":%s*$", ""):match("^%s*(.-)%s*$")
                        table.insert(major_blocks, "• " .. name)
                    else
                        local wrapped = wrapIndented(trimmed, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT)
                        if #major_blocks > 0 then
                            major_blocks[#major_blocks] = major_blocks[#major_blocks] .. "\n" .. wrapped
                        else
                            table.insert(major_blocks, wrapped)
                        end
                    end
                end
            end
        end
    end

    local parts = {}
    if #major_blocks > 0 then
        table.insert(parts, table.concat(major_blocks, "\n\n"))
    end
    if #minor_lines > 0 then
        local minor_block = "Minor Characters\n" .. table.concat(minor_lines, "\n")
        table.insert(parts, minor_block)
    end

    return table.concat(parts, "\n\n")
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

    if sections["__GENEL__"] then
        table.insert(blocks, sections["__GENEL__"])
    end

    for _, section_name in ipairs(section_order) do
        if section_name ~= "__GENEL__" then
            local body = self:formatSectionBody(section_name, sections[section_name])
            if body ~= "" then
                table.insert(blocks, section_name .. "\n" .. string.rep("─", 24) .. "\n" .. body)
            end
        end
    end

    return table.concat(blocks, "\n\n")
end

-- showUnifiedNotes: Opens all non-empty notes in TextViewer with Sections, Generate, Fill Gaps, Edit, and Close buttons.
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
        if name ~= "__GENEL__" and sections[name] and sections[name] ~= "" then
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
            text = _("Generate"),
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
            table.insert(section_order, current_section_name)
            logger.dbg("BookNotes: New header found: " .. current_section_name)
        else
            if not current_section_name then
                current_section_name = "__GENEL__"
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
        if section_name ~= "__GENEL__" and sections[section_name] and sections[section_name] ~= "" then
            local section_text = self:formatSectionBody(section_name, sections[section_name])
            table.insert(item_table, {
                text = "📑 " .. section_name,
                callback = function()
                    self:showSectionText(section_name, section_text, original_filepath, menu, book_title, book_path, book_props)
                end,
            })
        end
    end

    if sections["__GENEL__"] then
        table.insert(item_table, {
            text = _("📝 General Notes"),
            callback = function()
                self:showSectionText(_("General Notes"), sections["__GENEL__"], original_filepath, menu, book_title, book_path, book_props)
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
