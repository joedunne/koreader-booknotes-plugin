-- koreader/plugins/booknotes.koplugin/main.lua
--
-- BookNotes Plugin
-- Allows users to view and edit notes from a 'book_notes.txt' file located in the book's .sdr directory.
-- Supports section parsing using '=== Section Name ===' headers.

-- Import required KOReader modules
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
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
-- Registers gesture actions and adds the plugin to the main menu.
function BookNotes:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    logger.info("BookNotes: Plugin initialized and registered to main menu.")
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
        callback = function()
            self:showBookNotes()
        end,
    }
end

-- getBookTitle: Resolves the current book's title from metadata, falling back to filename.
function BookNotes:getBookTitle()
    local props = nil
    if self.ui and self.ui.doc_props then
        props = self.ui.doc_props
    elseif self.ui and self.ui.document and self.ui.document.getProps then
        props = self.ui.document:getProps()
    end

    if props then
        local title = props.display_title or props.title
        if title and title ~= "" then
            return title
        end
    end

    local book_path = self.ui and self.ui.document and self.ui.document.file
    if book_path then
        local filename = book_path:match("/([^/]+)$") or book_path
        local base = filename:gsub("%.[^.]+$", "")
        if base ~= "" then
            return base
        end
    end

    return _("Book Notes")
end

-- showBookNotes: The main entry point when the user clicks the menu item or triggers the gesture.
-- It finds the current book, locates its .sdr directory, ensures the note file exists,
-- and opens a single unified view of the notes.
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

    local book_path = self.ui.document.file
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
            logger.error("BookNotes: Failed to create notes file: " .. tostring(err))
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

    if G_reader_settings:readSetting("booknotes_ai_auto") == true
        and self:getAIKey() ~= "" and not self:hasCharacters(notes_file_path) then
        self:generateCharacters(notes_file_path)
    else
        self:showUnifiedNotes(notes_file_path)
    end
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

    if self.ui and self.ui.doc_settings and self.ui.doc_settings.data_dir then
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

-- formatCharactersSection: Formats character entries into scannable blocks with indented wrapped lines.
function BookNotes:formatCharactersSection(body)
    local blocks = {}

    for line in (body .. "\n"):gmatch("(.-)\n") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed ~= "-" then
            local entry = trimmed:gsub("^[-*]%s*", ""):gsub("^•%s*", "")
            local name, desc = entry:match("^([^:]+):%s*(.+)$")
            if name and desc then
                name = name:match("^%s*(.-)%s*$")
                table.insert(blocks, "• " .. name .. "\n" .. wrapIndented(desc, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT))
            elseif entry:match("^[^:]+:%s*$") then
                name = entry:gsub(":%s*$", ""):match("^%s*(.-)%s*$")
                table.insert(blocks, "• " .. name)
            else
                local wrapped = wrapIndented(trimmed, CHARACTER_WRAP_WIDTH, CHARACTER_INDENT)
                if #blocks > 0 then
                    blocks[#blocks] = blocks[#blocks] .. "\n" .. wrapped
                else
                    table.insert(blocks, wrapped)
                end
            end
        end
    end

    return table.concat(blocks, "\n\n")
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

-- showUnifiedNotes: Opens all non-empty notes in TextViewer with Sections and Edit buttons.
function BookNotes:showUnifiedNotes(filepath)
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
        display_text = _("No notes yet. Generate characters or edit notes.")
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
                self:showSectionMenu(sections, section_order, filepath)
            end,
        })
    end

    table.insert(buttons_row, {
        text = _("Edit"),
        callback = function()
            UIManager:close(viewer)
            self:editNotesFile(filepath)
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
        title = self:getBookTitle(),
        text = display_text,
        width = Screen:getWidth() * 0.92,
        height = Screen:getHeight() * 0.9,
        buttons_table = {
            {
                { text = self:hasCharacters(filepath) and _("Regenerate Characters") or _("Generate Characters"),
                  callback = function()
                      self:requestCharacters(filepath, viewer)
                  end },
                { text = _("AI Settings"), callback = function()
                      self:showAISettings()
                  end },
            },
            buttons_row,
        },
    }

    self.ai_notes_viewer = viewer
    UIManager:show(viewer)
end

-- parseNotesFile: Reads the note file line-by-line and parses it into sections.
-- Sections are delimited by '=== Header Name ==='.
function BookNotes:parseNotesFile(filepath)
    logger.info("BookNotes: Parsing file: " .. filepath)

    local file = io.open(filepath, "r")
    if not file then
        logger.error("BookNotes: Could not open file: " .. filepath)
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
function BookNotes:showSectionMenu(sections, section_order, original_filepath)
    local menu
    local item_table = {}

    table.insert(item_table, {
        text = _("📄 All Notes"),
        callback = function()
            UIManager:close(menu)
            self:showUnifiedNotes(original_filepath)
        end,
    })

    table.insert(item_table, {
        text = _("✏️ Edit Notes"),
        callback = function()
            self:editNotesFile(original_filepath, menu)
        end,
        separator = true,
    })

    for _, section_name in ipairs(section_order) do
        if section_name ~= "__GENEL__" and sections[section_name] and sections[section_name] ~= "" then
            local section_text = self:formatSectionBody(section_name, sections[section_name])
            table.insert(item_table, {
                text = "📑 " .. section_name,
                callback = function()
                    self:showSectionText(section_name, section_text, original_filepath, menu)
                end,
            })
        end
    end

    if sections["__GENEL__"] then
        table.insert(item_table, {
            text = _("📝 General Notes"),
            callback = function()
                self:showSectionText(_("General Notes"), sections["__GENEL__"], original_filepath, menu)
            end,
            separator = true,
        })
    end

    menu = Menu:new{
        title = self:getBookTitle(),
        item_table = item_table,
        width = Screen:getWidth() * 0.9,
        height = Screen:getHeight() * 0.9,
    }

    UIManager:show(menu)
end

-- showSectionText: Displays a single section in TextViewer with All Notes/Edit/Close controls.
function BookNotes:showSectionText(title, text, filepath, parent_menu)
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
                self:showUnifiedNotes(filepath)
            end,
        })

        table.insert(buttons_row, {
            text = _("Edit"),
            callback = function()
                UIManager:close(viewer)
                self:editNotesFile(filepath, parent_menu)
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
        title = self:getBookTitle() .. " — " .. title,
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
function BookNotes:editNotesFile(filepath, parent_menu)
    logger.info("BookNotes: Editing notes file: " .. filepath)

    local content = ""
    local file = io.open(filepath, "r")
    if file then
        content = file:read("*a") or ""
        file:close()
    end

    local edit_dialog
    edit_dialog = InputDialog:new{
        title = self:getBookTitle(),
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
                            logger.error("BookNotes: Could not save notes file: " .. tostring(err))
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
                        self:showUnifiedNotes(filepath)
                    end,
                },
            },
        },
    }

    UIManager:show(edit_dialog)
    edit_dialog:onShowKeyboard()
end


function BookNotes:getAIKey()
    return os.getenv("OPENAI_API_KEY") or G_reader_settings:readSetting("booknotes_ai_key") or ""
end

function BookNotes:getBookAuthor()
    local props = self.ui.doc_props or (self.ui.document.getProps and self.ui.document:getProps()) or {}
    local author = props.authors or props.author or "Unknown"
    if type(author) == "table" then author = table.concat(author, ", ") end
    return tostring(author)
end

function BookNotes:hasCharacters(filepath)
    local sections = self:parseNotesFile(filepath)
    if not sections then return false end
    for name, body in pairs(sections) do
        if name:lower() == "characters" then
            return body:gsub("[%s%-*]", "") ~= ""
        end
    end
    return false
end

-- Preserve every byte outside the first Characters section.
function BookNotes:updateCharactersSection(filepath, characters)
    local f = io.open(filepath, "rb")
    if not f then return false, "Cannot read notes" end
    local original = f:read("*a"); f:close()
    local eol = original:find("\r\n", 1, true) and "\r\n" or "\n"
    characters = characters:gsub("\n", eol)
    local start_body, next_header
    local pos = 1
    while pos <= #original do
        local nl = original:find("\n", pos, true)
        local line = original:sub(pos, nl and nl-1 or #original)
        local name = line:match("^%s*===%s*([^=]+)%s*===%s*$")
        if name then
            if start_body then next_header = pos; break end
            if name:match("^%s*(.-)%s*$"):lower() == "characters" then
                start_body = nl and nl+1 or #original+1
            end
        end
        if not nl then break end
        pos = nl+1
    end
    local updated
    if start_body then
        local prefix = original:sub(1, start_body-1)
        if prefix:sub(-1) ~= "\n" then prefix = prefix..eol end
        updated = prefix..characters..eol..eol..(next_header and original:sub(next_header) or "")
    else
        updated = "=== Characters ==="..eol..characters..eol..eol..original
    end
    local tmp = filepath..".ai.tmp"
    local out, err = io.open(tmp, "wb")
    if not out then return false, err end
    local written = out:write(updated)
    local closed = out:close()
    if not written or not closed then os.remove(tmp); return false, "Write failed" end
    local ok, rename_err = os.rename(tmp, filepath)
    if not ok then os.remove(tmp) end
    return ok, rename_err
end

function BookNotes:requestCharacters(filepath, viewer)
    local function run()
        UIManager:close(viewer)
        self:generateCharacters(filepath)
    end
    if self:hasCharacters(filepath) then
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{ text = _("Replace existing character notes? Other sections will be preserved."), ok_callback = run })
    else run() end
end

function BookNotes:generateCharacters(filepath)
    local key = self:getAIKey()
    if key == "" then
        self:showUnifiedNotes(filepath)
        UIManager:show(InfoMessage:new{ text = _("Configure an OpenAI API key in AI Settings first.") })
        return
    end
    local title, author = self:getBookTitle(), self:getBookAuthor()
    local model = G_reader_settings:readSetting("booknotes_ai_model") or "gpt-4.1-mini"
    local network = require("ui/network/manager")
    -- Keep the existing viewer accessible if the network prompt is cancelled.
    self:showUnifiedNotes(filepath)
    if not network:isOnline() then
        UIManager:show(InfoMessage:new{ text = _("Connect to Wi-Fi, then select Generate Characters again.") })
        return
    end
    local progress = InfoMessage:new{ text = _("Generating setup-only character notes…") }
    UIManager:show(progress)
    UIManager:scheduleIn(0.2, function()
        local ok, result, err = pcall(function()
            local ai = require("booknotes_ai")
            return ai.generate(title, author, key, model)
        end)
        UIManager:close(progress)
        if ok and result then
            local saved, save_err = self:updateCharactersSection(filepath, result)
            if saved then
                -- Existing viewer must be closed before displaying refreshed notes.
                if self.ai_notes_viewer then UIManager:close(self.ai_notes_viewer) end
                self:showUnifiedNotes(filepath)
                return
            end
            err = save_err
        elseif not ok then err = "AI module or network error." end
        UIManager:show(InfoMessage:new{ text = tostring(err or "Generation failed.") })
    end)
end

function BookNotes:showAISettings()
    local menu
    local function editSetting(title, setting, default)
        local dialog
        dialog = InputDialog:new{
            title = title, input = G_reader_settings:readSetting(setting) or default,
            input_type = "text", buttons = {{
                {text = _("Cancel"), callback = function() UIManager:close(dialog) end},
                {text = _("Save"), callback = function()
                    local value = dialog:getInputText():match("^%s*(.-)%s*$")
                    if setting == "booknotes_ai_model" and value == "" then value = default end
                    G_reader_settings:saveSetting(setting, value)
                    G_reader_settings:flush()
                    UIManager:close(dialog)
                end},
            }},
        }
        UIManager:show(dialog); dialog:onShowKeyboard()
    end
    menu = Menu:new{ title = _("Book Notes AI Settings"), width = Screen:getWidth()*0.9,
        height = Screen:getHeight()*0.8, item_table = {
            {text = _("Set OpenAI API key (stored locally)"), callback = function() editSetting(_("OpenAI API key"), "booknotes_ai_key", "") end},
            {text = _("Set AI model"), callback = function() editSetting(_("AI model"), "booknotes_ai_model", "gpt-4.1-mini") end},
            {text = G_reader_settings:readSetting("booknotes_ai_auto") == true and _("Automatic generation: ON") or _("Automatic generation: OFF"), callback = function()
                G_reader_settings:saveSetting("booknotes_ai_auto", not G_reader_settings:readSetting("booknotes_ai_auto"))
                G_reader_settings:flush(); UIManager:close(menu); self:showAISettings()
            end},
        },
    }
    UIManager:show(menu)
end

-- Return the plugin class

return BookNotes
