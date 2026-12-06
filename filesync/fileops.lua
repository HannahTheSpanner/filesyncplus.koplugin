--- File operations module for the FileSync plugin.
--- Handles directory listing, file upload/download, rename, delete, metadata extraction
--- (EPUB OPF parsing), and cover image extraction.
--- MOBI/AZW3 binary header parsing is delegated to filesync/mobi.
---
--- Key dependencies: lfs (LuaFileSystem), filesync/utils, filesync/mobi
--- Note: EPUB metadata extraction shells out to `unzip` via io.popen.

-- Try standard require first, then KOReader's internal path
local ok, lfs = pcall(require, "lfs")
if not ok then
    ok, lfs = pcall(require, "libs/libkoreader-lfs")
end
if not ok then
    error("FileSync: cannot load LFS filesystem module")
end
local Utils = require("filesync/utils")
local Mobi = require("filesync/mobi")
local logger = require("logger")

local SAFE_MODE_EXTENSIONS = {
    epub = true, pdf = true, mobi = true, azw = true, azw3 = true,
    fb2 = true, ["fb2.zip"] = true, djvu = true, cbz = true, cbr = true, kfx = true,
    txt = true, doc = true, docx = true, rtf = true,
    html = true, htm = true, md = true, chm = true, pdb = true, prc = true, lit = true,
    jpg = true, jpeg = true, png = true, gif = true, webp = true,
}

--- MOBI/AZW3 extensions lookup (re-exported from Mobi module for local use)
local MOBI_EXTENSIONS = Mobi.EXTENSIONS

-- Maximum number of paths accepted by a single batch operation (deleteMany /
-- moveMany). Bounds the per-request work so one call cannot pin the device.
local MAX_BATCH_ITEMS = 500

--- Attributes of a path without following a final symlink.
--- A symlink is reported with mode "link", so callers unlink it instead of
--- recursing into (or moving) whatever it points at. Falls back to
--- lfs.attributes when symlinkattributes is unavailable.
--- Looked up on every call so test stubs that swap lfs fields keep working.
local function lstat(path)
    local fn = lfs.symlinkattributes or lfs.attributes
    return fn(path)
end

local FileOps = {
    _root_dir = "/mnt/us",
    -- Absolute paths that must never be deleted, moved or renamed (nor any of
    -- their ancestors, since removing an ancestor removes them too). Filled in
    -- by the HTTP server with KOReader's data directory and this plugin's own
    -- directory; the root directory itself is always protected.
    _protected_paths = {},
}

function FileOps:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function FileOps:setRootDir(dir)
    self._root_dir = dir
end

--- Set the absolute paths that delete/move/rename must never touch.
--- Paths outside root_dir are ignored at check time, so callers can pass
--- whatever KOReader reports without filtering.
--- @param paths table: list of absolute paths
function FileOps:setProtectedPaths(paths)
    local cleaned = {}
    for _, p in ipairs(paths or {}) do
        if type(p) == "string" and p:sub(1, 1) == "/" then
            p = p:gsub("//+", "/")
            if #p > 1 and p:sub(-1) == "/" then p = p:sub(1, -2) end
            table.insert(cleaned, p)
        end
    end
    self._protected_paths = cleaned
end

--- Whether a resolved path must not be deleted, moved or renamed.
--- The root directory is always protected, and so is every configured
--- protected path together with all of its ancestors (deleting or moving an
--- ancestor would take the protected path with it).
--- @param full_path string: absolute path from _resolvePath
--- @return boolean
function FileOps:_isProtected(full_path)
    if full_path == self._root_dir then
        return true
    end
    for _, p in ipairs(self._protected_paths or {}) do
        if p == full_path or p:sub(1, #full_path + 1) == full_path .. "/" then
            return true
        end
    end
    return false
end

--- Whether a path may be touched while safe mode is on.
--- Mirrors what listDirectory shows in safe mode: no hidden (dot) component,
--- no .sdr metadata directory component, and files must have a whitelisted
--- extension. Anything the safe-mode listing hides is off limits.
--- @param full_path string: absolute path from _resolvePath
--- @param is_dir boolean: whether the path is (or will be) a directory
--- @return boolean
function FileOps:_isSafeModeAccessible(full_path, is_dir)
    local rel = self:_getRelativePath(full_path)
    local last
    for segment in rel:gmatch("[^/]+") do
        if segment:sub(1, 1) == "." or segment:match("%.sdr$") then
            return false
        end
        last = segment
    end
    if not is_dir and not self:isExtensionSafe(last) then
        return false
    end
    return true
end

--- Resolve and validate a path, preventing path traversal.
--- Returns the full absolute path, or nil and an error message.
function FileOps:_resolvePath(rel_path)
    if not rel_path or rel_path == "" then
        rel_path = "/"
    end

    -- Normalize: collapse double slashes. Whitespace is deliberately kept:
    -- on case-sensitive filesystems (ext4 on 2024+ Kindles) a folder named
    -- "Books " is distinct from "Books", and trimming here would make a
    -- folder that appears in a listing impossible to open (#46).
    rel_path = rel_path:gsub("//+", "/")

    -- Block NUL bytes: the C calls behind lfs/os.remove/os.rename stop at the
    -- first NUL, so "/a.lua\0.epub" would pass the safe-mode extension check
    -- yet act on "/a.lua".
    if rel_path:find("\0", 1, true) then
        return nil, "Invalid characters in path"
    end

    -- Block path traversal
    if rel_path:match("%.%.") then
        return nil, "Path traversal not allowed"
    end

    -- Ensure it starts with /
    if rel_path:sub(1, 1) ~= "/" then
        rel_path = "/" .. rel_path
    end

    local full_path = self._root_dir .. rel_path

    -- Normalize again after combining
    full_path = full_path:gsub("//+", "/")

    -- Remove trailing slash (except for root)
    if #full_path > 1 and full_path:sub(-1) == "/" then
        full_path = full_path:sub(1, -2)
    end

    -- Verify the resolved path is under root_dir
    if full_path:sub(1, #self._root_dir) ~= self._root_dir then
        return nil, "Access denied: path outside root directory"
    end

    return full_path
end

--- Check that a resolved path exists and is a directory.
--- Reports the underlying reason on failure (missing path, stat error, or a
--- file where a directory was expected) instead of a generic message.
--- @param full_path string: absolute path from _resolvePath
--- @param rel_path string: path as the caller supplied it, used in messages
--- @return boolean: true when full_path is a directory
--- @return string|nil: error message on failure
function FileOps:_checkDirectory(full_path, rel_path)
    local attr, attr_err = lfs.attributes(full_path)
    if not attr then
        -- lfs phrases errors as "cannot obtain information from file `<abs>': <reason>";
        -- keep only the reason so the absolute root path is not echoed to clients.
        local reason = attr_err and tostring(attr_err):match(":%s*([^:]+)$") or attr_err
        if reason and reason ~= "" then
            return false, "Cannot open " .. rel_path .. ": " .. reason
        end
        return false, "Cannot open " .. rel_path .. ": path does not exist"
    end
    if attr.mode ~= "directory" then
        return false, "Not a directory: " .. rel_path
    end
    return true
end

--- Validate a filename (no slashes, no dots-only, no null bytes)
function FileOps:_validateFilename(name)
    if not name or name == "" then
        return false, "Empty filename"
    end
    if name:find("/", 1, true) or name:find("\0", 1, true) then
        return false, "Invalid characters in filename"
    end
    -- Control characters (including newlines and DEL) are never legitimate
    -- in a book or folder name and break headers, logs and the web UI.
    if name:find("[%z\1-\31\127]") then
        return false, "Invalid characters in filename"
    end
    if name == "." or name == ".." then
        return false, "Invalid filename"
    end
    if #name > 255 then
        return false, "Filename too long"
    end
    return true
end

--- Get the relative path from root_dir
function FileOps:_getRelativePath(full_path)
    if full_path:sub(1, #self._root_dir) == self._root_dir then
        local rel = full_path:sub(#self._root_dir + 1)
        if rel == "" then rel = "/" end
        return rel
    end
    return full_path
end

--- Format file size for display
function FileOps:_formatSize(size)
    if size < 1024 then
        return size .. " B"
    elseif size < 1024 * 1024 then
        return string.format("%.1f KB", size / 1024)
    elseif size < 1024 * 1024 * 1024 then
        return string.format("%.1f MB", size / (1024 * 1024))
    else
        return string.format("%.1f GB", size / (1024 * 1024 * 1024))
    end
end

--- Detect MIME type from extension
function FileOps:_getMimeType(filename)
    local ext = filename:match("%.([^%.]+)$")
    if not ext then return "application/octet-stream" end
    ext = ext:lower()

    local mime_types = {
        -- Ebook formats
        epub = "application/epub+zip",
        pdf = "application/pdf",
        mobi = "application/x-mobipocket-ebook",
        azw = "application/vnd.amazon.ebook",
        azw3 = "application/vnd.amazon.ebook",
        fb2 = "application/x-fictionbook+xml",
        djvu = "image/vnd.djvu",
        cbz = "application/x-cbz",
        cbr = "application/x-cbr",
        -- Text
        txt = "text/plain",
        html = "text/html",
        htm = "text/html",
        css = "text/css",
        js = "application/javascript",
        json = "application/json",
        xml = "application/xml",
        -- Documents
        doc = "application/msword",
        docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        rtf = "application/rtf",
        -- Images
        png = "image/png",
        jpg = "image/jpeg",
        jpeg = "image/jpeg",
        gif = "image/gif",
        webp = "image/webp",
        svg = "image/svg+xml",
        -- Archives
        zip = "application/zip",
        gz = "application/gzip",
        tar = "application/x-tar",
    }

    return mime_types[ext] or "application/octet-stream"
end

--- Get file type category
function FileOps:_getFileType(filename)
    local ext = filename:match("%.([^%.]+)$")
    if not ext then return "file" end
    ext = ext:lower()

    local ebook_exts = {epub=true, pdf=true, mobi=true, azw=true, azw3=true, fb2=true, djvu=true, cbz=true, cbr=true, kfx=true}
    local doc_exts = {txt=true, doc=true, docx=true, rtf=true, html=true, htm=true, md=true}
    local image_exts = {png=true, jpg=true, jpeg=true, gif=true, svg=true, bmp=true, webp=true}

    if ebook_exts[ext] then return "ebook"
    elseif doc_exts[ext] then return "document"
    elseif image_exts[ext] then return "image"
    else return "file"
    end
end

--- Check if a filename has a safe mode whitelisted extension
function FileOps:isExtensionSafe(filename)
    if not filename then return false end
    -- Check compound extension first (e.g. "fb2.zip")
    local compound_ext = filename:match("%.([^/]+%.[^%.]+)$")
    if compound_ext and SAFE_MODE_EXTENSIONS[compound_ext:lower()] then
        return true
    end
    local ext = filename:match("%.([^%.]+)$")
    if not ext then return false end
    return SAFE_MODE_EXTENSIONS[ext:lower()] == true
end

-- ============================================================================
-- In-browser text editor support (read/write text-like files)
-- ============================================================================

-- Maximum size (bytes) of a file the editor will open/save.
-- Kept under the 1 MB JSON body limit in httpserver.lua so saves always fit.
local MAX_EDIT_SIZE = 256 * 1024 -- 256 KB

--- Guess whether file content is text (UTF-8/ASCII) rather than binary.
--- A file is considered binary if a NUL byte appears within the first
--- 'sample_bytes' bytes. This is a cheap heuristic that is safe for the
--- encodings KOReader devices typically hold (UTF-8/ASCII/Latin-1).
--- @param content string: file content (at least a sample)
--- @param sample_bytes number|nil: how many leading bytes to inspect
--- @return boolean: true when the content looks like text
function FileOps:_looksLikeText(content, sample_bytes)
    if not content then return true end
    local limit = sample_bytes or 8000
    if #content < limit then limit = #content end
    for i = 1, limit do
        if string.byte(content, i) == 0 then
            return false
        end
    end
    return true
end

--- Read a text file's content for the in-browser editor.
--- Enforces a size cap (files above MAX_EDIT_SIZE stay download-only) and
--- rejects binary content so the editor never loads garbage.
--- @param rel_path string: relative path from root_dir
--- @return table|nil: {content = string, name = string, editable = boolean} on success
--- @return string|nil: error message on failure
function FileOps:readTextFile(rel_path)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        return nil, "Not a file"
    end

    if attr.size > MAX_EDIT_SIZE then
        return nil, "File is too large to edit"
    end

    local f = io.open(full_path, "rb")
    if not f then
        return nil, "Cannot open file"
    end

    local content = f:read("*a")
    f:close()

    if not content then
        return nil, "Cannot read file"
    end

    -- Reject binary content (NUL byte in the head sample). Binary files keep
    -- today's download-only behaviour and never reach the text editor.
    if not self:_looksLikeText(content) then
        return nil, "Binary file cannot be opened in the editor"
    end

    local filename = full_path:match("([^/]+)$") or "file"

    return {
        content = content,
        name = filename,
        -- Any file that passed the binary/size checks above is text, so it is
        -- editable — regardless of whether the extension is a "known" code
        -- type. This lets unknown-extension text files (e.g. ".key" that is
        -- actually plain text, ".lua.old", "metadata.calibre", or files with
        -- no extension) be opened and saved. Whether the user may actually
        -- *save* is decided at the route layer (safe mode).
        editable = true,
    }
end

--- Write text content back to a file (in-place save from the editor).
--- Writes directly into the existing file (no temp file + rename) so the
--- original permissions are kept and symlinks write through to their target.
--- @param rel_path string: relative path from root_dir
--- @param content string: full new file content
--- @return boolean: true on success
--- @return string|nil: error message on failure
function FileOps:writeTextFile(rel_path, content)
    if type(content) ~= "string" then
        return false, "Invalid content"
    end

    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return false, err
    end

    -- Only overwrite existing regular files.
    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        return false, "Not a file"
    end

    -- Never overwrite the plugin's served web UI (defense in depth).
    local plugin_dir = Utils.getPluginDir()
    local protected_index = plugin_dir ~= "." and (plugin_dir .. "/filesync/static/index.html") or nil
    if protected_index and full_path == protected_index then
        return false, "Protected file"
    end

    -- Write in place (not atomic, but preserves mode and follows symlinks).
    local f, open_err = io.open(full_path, "wb")
    if not f then
        return false, "Cannot write file: " .. tostring(open_err)
    end

    local ok, write_err = f:write(content)
    f:close()

    if not ok then
        return false, "Cannot write file: " .. tostring(write_err)
    end

    logger.info("FileSync: Saved text file", full_path)
    return true
end

--- List directory contents with sorting, filtering, and safe mode enforcement.
--- @param rel_path string: relative path from root_dir
--- @param sort_by string: sort field ("name", "size", "date", "type")
--- @param sort_order string: "asc" or "desc"
--- @param filter string: case-insensitive substring filter for filenames
--- @param safe_mode boolean: when true, only show whitelisted file types and
---   hide dotfiles; when false, list every entry including hidden ones
--- @param options table|nil: optional extra filters
---   - show_hidden (bool): false drops dotfiles even when safe mode is off
---     (the web UI's "show hidden files" toggle); nil/true keeps them
---   - dirs_only (bool): list only directories, skipping .sdr metadata
---     folders (used by the lazily loaded folder picker of the Move dialog)
--- @return table|nil: {path, entries, breadcrumbs, count} on success
--- @return string|nil: error message on failure
function FileOps:listDirectory(rel_path, sort_by, sort_order, filter, safe_mode, options)
    options = options or {}
    local hide_hidden = safe_mode or options.show_hidden == false
    local dirs_only = options.dirs_only == true
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local is_dir, dir_err = self:_checkDirectory(full_path, rel_path)
    if not is_dir then
        return nil, dir_err
    end

    local entries = {}
    local ok, iter_err = pcall(function()
        for name in lfs.dir(full_path) do
            if name ~= "." and name ~= ".." then
                -- Hidden entries are listed only when safe mode is off (and
                -- the client did not ask to hide them)
                if not (hide_hidden and name:sub(1, 1) == ".") then
                    -- Apply filter if present
                    local include = true
                    if filter and filter ~= "" then
                        include = name:lower():find(filter:lower(), 1, true) ~= nil
                    end

                    if include then
                        local entry_path = full_path .. "/" .. name
                        local entry_attr = lfs.attributes(entry_path)
                        if entry_attr then
                            local is_dir = entry_attr.mode == "directory"
                            -- Apply safe mode filter: only dirs and whitelisted extensions
                            if dirs_only and (not is_dir or name:match("%.sdr$")) then
                                -- folder picker: directories only, no metadata folders
                            elseif safe_mode and not is_dir and not self:isExtensionSafe(name) then
                                -- skip non-whitelisted file
                            elseif safe_mode and is_dir and name:match("%.sdr$") then
                                -- skip .sdr metadata directories in safe mode
                            else
                                local entry = {
                                    name = name,
                                    path = self:_getRelativePath(entry_path),
                                    is_dir = is_dir,
                                    size = entry_attr.size or 0,
                                    size_formatted = self:_formatSize(entry_attr.size or 0),
                                    modified = entry_attr.modification or 0,
                                    type = is_dir and "directory" or self:_getFileType(name),
                                }
                                -- For directories, check if they are empty
                                if is_dir then
                                    local child_count = 0
                                    for child_name in lfs.dir(entry_path) do
                                        if child_name ~= "." and child_name ~= ".." then
                                            child_count = child_count + 1
                                            break -- only need to know if > 0
                                        end
                                    end
                                    entry.is_empty = (child_count == 0)
                                end
                                -- For non-directory files, check if a corresponding .sdr directory exists
                                if not is_dir then
                                    local sdr_attr = lfs.attributes(entry_path .. ".sdr")
                                    if sdr_attr and sdr_attr.mode == "directory" then
                                        entry.has_sdr = true
                                    end
                                end
                                table.insert(entries, entry)
                            end
                        end
                    end
                end
            end
        end
    end)

    if not ok then
        return nil, "Cannot read directory: " .. tostring(iter_err)
    end

    -- Sort entries (directories first, then by specified criteria)
    sort_by = sort_by or "name"
    sort_order = sort_order or "asc"

    table.sort(entries, function(a, b)
        -- Directories always come first
        if a.is_dir and not b.is_dir then return true end
        if not a.is_dir and b.is_dir then return false end

        -- For descending, swap a and b so the same < operator works correctly
        -- (using "not result" breaks strict weak ordering for equal values)
        if sort_order == "desc" then
            a, b = b, a
        end

        if sort_by == "name" then
            return a.name:lower() < b.name:lower()
        elseif sort_by == "size" then
            return a.size < b.size
        elseif sort_by == "date" then
            return a.modified < b.modified
        elseif sort_by == "type" then
            if a.type == b.type then
                return a.name:lower() < b.name:lower()
            else
                return a.type < b.type
            end
        else
            return a.name:lower() < b.name:lower()
        end
    end)

    -- Build breadcrumbs
    local breadcrumbs = {{name = "Home", path = "/"}}
    if rel_path and rel_path ~= "/" then
        local parts = {}
        for part in rel_path:gmatch("[^/]+") do
            table.insert(parts, part)
        end
        local cumulative = ""
        for _, part in ipairs(parts) do
            cumulative = cumulative .. "/" .. part
            table.insert(breadcrumbs, {name = part, path = cumulative})
        end
    end

    return {
        path = rel_path or "/",
        entries = entries,
        breadcrumbs = breadcrumbs,
        count = #entries,
    }
end

--- Get recursive file count for a directory
function FileOps:getDirInfo(rel_path)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local is_dir, dir_err = self:_checkDirectory(full_path, rel_path)
    if not is_dir then
        return nil, dir_err
    end

    local file_count = self:_countFilesRecursive(full_path)
    return file_count
end

--- Prepare a file for download: validate path, open a file handle, and return metadata.
--- The caller is responsible for streaming from the file handle and closing it.
--- @param rel_path string: relative path from root_dir
--- @param inline boolean|nil: when true, Content-Disposition should be "inline"
--- @return table|nil: {file_handle, size, mime_type, filename, inline} on success
--- @return string|nil: error message on failure
function FileOps:downloadFile(rel_path, inline)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        return nil, "Not a file"
    end

    local f = io.open(full_path, "rb")
    if not f then
        return nil, "Cannot open file"
    end

    local filename = full_path:match("([^/]+)$") or "download"
    local mime_type = self:_getMimeType(filename)

    return {
        file_handle = f,
        size = attr.size,
        mime_type = mime_type,
        filename = filename,
        inline = inline and true or false,
    }
end

--- Handle multipart file upload: parse multipart form data and write files to disk.
--- @param rel_dir string: relative directory path for uploaded files
--- @param body string: raw HTTP request body containing multipart data
--- @param boundary string: multipart boundary string from Content-Type header
--- @return boolean: true on success (at least one file uploaded)
--- @return string|nil: error message on failure
function FileOps:handleUpload(rel_dir, body, boundary)
    local dir_path, err = self:_resolvePath(rel_dir)
    if not dir_path then
        return false, err
    end

    local attr = lfs.attributes(dir_path)
    if not attr or attr.mode ~= "directory" then
        return false, "Upload directory does not exist"
    end

    -- Parse multipart form data
    local delimiter = "--" .. boundary
    local end_delimiter = delimiter .. "--"

    -- Split by boundary
    local parts = {}
    local search_start = 1
    while true do
        local boundary_start = body:find(delimiter, search_start, true)
        if not boundary_start then break end

        local part_start = body:find("\r\n", boundary_start, true)
        if not part_start then break end
        part_start = part_start + 2

        local next_boundary = body:find(delimiter, part_start, true)
        if not next_boundary then break end

        local part_data = body:sub(part_start, next_boundary - 3) -- -3 for preceding \r\n
        table.insert(parts, part_data)
        search_start = next_boundary
    end

    local uploaded_count = 0
    for _, part in ipairs(parts) do
        -- Split headers from body
        local header_end = part:find("\r\n\r\n", 1, true)
        if header_end then
            local headers_str = part:sub(1, header_end - 1)
            local file_data = part:sub(header_end + 4)

            -- Extract filename from Content-Disposition
            local filename = headers_str:match('filename="([^"]+)"')
            if filename and filename ~= "" then
                -- Clean up filename (remove path components from some browsers)
                filename = filename:match("([^/\\]+)$") or filename

                -- Fix iOS Safari appending .zip to EPUB/CBZ files (they are ZIP-based)
                if filename:match("%.epub%.zip$") then
                    filename = filename:gsub("%.zip$", "")
                elseif filename:match("%.cbz%.zip$") then
                    filename = filename:gsub("%.zip$", "")
                end

                -- Validate filename
                local valid, valid_err = self:_validateFilename(filename)
                if valid then
                    local file_path = dir_path .. "/" .. filename
                    local f = io.open(file_path, "wb")
                    if f then
                        local write_ok, write_err = f:write(file_data)
                        f:close()
                        if write_ok then
                            uploaded_count = uploaded_count + 1
                            logger.info("FileSync: Uploaded", filename, "to", dir_path)
                        else
                            logger.warn("FileSync: Write failed for", file_path, write_err)
                            pcall(os.remove, file_path)
                        end
                    else
                        logger.warn("FileSync: Cannot write file", file_path)
                    end
                else
                    logger.warn("FileSync: Invalid filename:", filename, valid_err)
                end
            end
        end
    end

    if uploaded_count > 0 then
        return true
    else
        return false, "No files were uploaded"
    end
end

--- Decide where an uploaded file is written, enforcing overwrite semantics.
--- A new name is written straight to its destination. An existing file is
--- only replaced when options.overwrite is set, and then the data goes to
--- "<name>.part" first: commitUpload renames it over the original once the
--- upload is complete, so a failed or aborted upload leaves the old file intact.
--- @param dir_path string: absolute, already validated upload directory
--- @param filename string: sanitized file name from the multipart headers
--- @param options table|nil: {overwrite = bool, safe_mode = bool}
--- @return table|nil: {dest, write, staged, name} on success
--- @return string|nil: error message on failure
--- @return string|nil: machine-readable error code: "invalid", "exists",
---   "is_dir" or "protected"
function FileOps:prepareUploadTarget(dir_path, filename, options)
    options = options or {}
    local valid, valid_err = self:_validateFilename(filename)
    if not valid then
        return nil, valid_err, "invalid"
    end

    local dest = (dir_path .. "/" .. filename):gsub("//+", "/")
    if dest:sub(1, #self._root_dir) ~= self._root_dir then
        return nil, "Access denied: path outside root directory", "invalid"
    end

    local attr = lstat(dest)
    if not attr then
        return {dest = dest, write = dest, staged = false, name = filename}
    end
    if attr.mode == "directory" then
        return nil, "A folder with this name already exists: " .. filename, "is_dir"
    end
    if not options.overwrite then
        return nil, "File already exists: " .. filename, "exists"
    end
    -- Safe mode never lets a client replace a file it cannot even see.
    if options.safe_mode and not self:_isSafeModeAccessible(dest, false) then
        return nil, "Access denied: cannot replace this file in safe mode", "protected"
    end
    if self:_isProtected(dest) then
        return nil, "Cannot replace a protected item", "protected"
    end

    local part = dest .. ".part"
    local part_attr = lstat(part)
    if part_attr and part_attr.mode == "directory" then
        return nil, "Cannot stage upload: a folder named " .. filename .. ".part exists", "is_dir"
    end
    return {dest = dest, write = part, staged = true, name = filename}
end

--- Finish an upload prepared by prepareUploadTarget (after the file handle
--- is closed). For a staged overwrite this atomically renames "<name>.part"
--- over the original; on failure the staged copy is removed and the original
--- is left untouched.
--- @param target table: result of prepareUploadTarget
--- @return boolean: true on success
--- @return string|nil: error message on failure
function FileOps:commitUpload(target)
    if not target.staged then
        return true
    end
    local ok, err = os.rename(target.write, target.dest)
    if not ok then
        pcall(os.remove, target.write)
        return false, "Failed to replace the existing file: " .. tostring(err)
    end
    return true
end

--- Throw away a partially written upload. Only the file being written is
--- removed: for a staged overwrite that is the .part copy, never the original.
--- @param target table: result of prepareUploadTarget
function FileOps:abortUpload(target)
    if target and target.write then
        pcall(os.remove, target.write)
    end
end

--- Create a directory.
--- @param rel_path string: relative path from root_dir
--- @param options table|nil: {recursive = boolean} — when recursive, missing
---   parent directories are created too and an existing directory is not an
---   error (mkdir -p semantics), which is what folder uploads need.
--- @return boolean: true on success
--- @return string|nil: error message on failure
function FileOps:createDirectory(rel_path, options)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return false, err
    end

    local recursive = options and options.recursive

    -- Refuse to create the root itself: there is nothing to make and the
    -- segment walk below would have no name to validate.
    if full_path == self._root_dir then
        return false, "Path already exists"
    end

    -- Check if already exists
    local attr = lfs.attributes(full_path)
    if attr then
        if recursive and attr.mode == "directory" then
            return true
        end
        return false, "Path already exists"
    end

    if recursive then
        return self:_createDirectoryRecursive(full_path)
    end

    -- Check parent directory exists
    local parent = full_path:match("(.+)/[^/]+$")
    if parent then
        local parent_attr = lfs.attributes(parent)
        if not parent_attr or parent_attr.mode ~= "directory" then
            return false, "Parent directory does not exist"
        end
    end

    -- Validate directory name
    local dir_name = full_path:match("([^/]+)$")
    local valid, valid_err = self:_validateFilename(dir_name)
    if not valid then
        return false, valid_err
    end

    local ok, mkdir_err = lfs.mkdir(full_path)
    if not ok then
        return false, "Cannot create directory: " .. tostring(mkdir_err)
    end

    logger.info("FileSync: Created directory", full_path)
    return true
end

--- Create every missing directory between root_dir and full_path (mkdir -p).
--- full_path must already be resolved and known not to exist.
--- @param full_path string: absolute path under root_dir
--- @return boolean: true on success
--- @return string|nil: error message on failure
function FileOps:_createDirectoryRecursive(full_path)
    local rel = full_path:sub(#self._root_dir + 1)
    local current = self._root_dir

    for segment in rel:gmatch("[^/]+") do
        local valid, valid_err = self:_validateFilename(segment)
        if not valid then
            return false, valid_err
        end
        current = current .. "/" .. segment
        local attr = lfs.attributes(current)
        if attr then
            if attr.mode ~= "directory" then
                return false, "Path already exists"
            end
        else
            local ok, mkdir_err = lfs.mkdir(current)
            if not ok then
                return false, "Cannot create directory: " .. tostring(mkdir_err)
            end
            logger.info("FileSync: Created directory", current)
        end
    end

    return true
end

--- Move src to target (both absolute, already resolved), carrying a book's
--- KOReader sidecar folder ("<file>.sdr") along with it.
--- Shared by rename() and move(). Refuses: the root and protected paths,
--- a missing source, an existing target (never overwrites), moving a folder
--- into itself or one of its descendants, a target whose parent is not a
--- folder, an invalid target name, and (in safe mode) anything the safe-mode
--- listing hides. When the book moves but its .sdr cannot, the book is moved
--- back so the two never get separated.
--- @param src string: absolute source path
--- @param target string: absolute target path
--- @param options table|nil: {safe_mode = bool}
--- @param verb string: "rename" or "move", used in error messages
--- @return boolean: true on success
--- @return string|table: error message on failure, {sdr_moved = bool} on success
function FileOps:_relocate(src, target, options, verb)
    options = options or {}
    verb = verb or "move"

    if self:_isProtected(src) then
        return false, "Cannot " .. verb .. " a protected item"
    end

    local attr = lstat(src)
    if not attr then
        return false, "Source does not exist"
    end
    local is_dir = attr.mode == "directory"

    if src == target then
        return false, "Source and destination are the same"
    end
    if is_dir and target:sub(1, #src + 1) == src .. "/" then
        return false, "Cannot move a folder into itself"
    end

    local new_name = target:match("([^/]+)$")
    local valid, valid_err = self:_validateFilename(new_name)
    if not valid then
        return false, valid_err
    end

    if lstat(target) then
        return false, "Destination already exists"
    end

    local parent = target:match("^(.*)/[^/]+$")
    if parent == "" then parent = "/" end
    local parent_attr = parent and lfs.attributes(parent)
    if not parent_attr or parent_attr.mode ~= "directory" then
        return false, "Destination folder does not exist"
    end

    if options.safe_mode then
        if not self:_isSafeModeAccessible(src, is_dir)
            or not self:_isSafeModeAccessible(target, is_dir) then
            return false, "Access denied: not allowed in safe mode"
        end
    end

    -- A book's reading progress/highlights live in "<book>.sdr" next to it.
    local sdr_src, sdr_dst
    if not is_dir then
        local sdr_attr = lstat(src .. ".sdr")
        if sdr_attr and sdr_attr.mode == "directory" then
            sdr_src = src .. ".sdr"
            sdr_dst = target .. ".sdr"
            if lstat(sdr_dst) then
                return false, "Destination already has reading metadata (" .. new_name .. ".sdr)"
            end
        end
    end

    local ok, rename_err = os.rename(src, target)
    if not ok then
        return false, "Cannot " .. verb .. ": " .. tostring(rename_err)
    end

    if sdr_src then
        local sdr_ok, sdr_err = os.rename(sdr_src, sdr_dst)
        if not sdr_ok then
            -- Put the book back so it stays next to its metadata.
            local back_ok = os.rename(target, src)
            if not back_ok then
                logger.warn("FileSync: could not roll back", target, "to", src)
            end
            return false, "Cannot " .. verb .. " reading metadata (.sdr): " .. tostring(sdr_err)
        end
    end

    logger.info("FileSync: " .. verb, src, "->", target)
    return true, {sdr_moved = sdr_src ~= nil, is_dir = is_dir}
end

--- Rename a file or directory. A book's .sdr metadata folder is renamed with it.
--- @param old_rel_path string: current path relative to root_dir
--- @param new_rel_path string: new path relative to root_dir
--- @param options table|nil: {safe_mode = bool}
--- @return boolean: true on success
--- @return string|table: error message on failure, details on success
function FileOps:rename(old_rel_path, new_rel_path, options)
    local old_path, err1 = self:_resolvePath(old_rel_path)
    if not old_path then
        return false, err1
    end

    local new_path, err2 = self:_resolvePath(new_rel_path)
    if not new_path then
        return false, err2
    end

    return self:_relocate(old_path, new_path, options, "rename")
end

--- Move a file or folder into another existing folder, keeping its name.
--- A book's .sdr metadata folder moves with it. Never overwrites.
--- @param rel_path string: item to move, relative to root_dir
--- @param dest_rel_dir string: destination folder, relative to root_dir
--- @param options table|nil: {safe_mode = bool}
--- @return boolean: true on success
--- @return string|table: error message on failure, details on success
---   ({sdr_moved, is_dir, new_path} where new_path is relative to root_dir)
function FileOps:move(rel_path, dest_rel_dir, options)
    if type(rel_path) ~= "string" or type(dest_rel_dir) ~= "string" then
        return false, "Invalid path"
    end
    local src, err = self:_resolvePath(rel_path)
    if not src then
        return false, err
    end
    local dest_dir, dest_err = self:_resolvePath(dest_rel_dir)
    if not dest_dir then
        return false, dest_err
    end

    if self:_isProtected(src) then
        return false, "Cannot move a protected item"
    end

    local dest_attr = lfs.attributes(dest_dir)
    if not dest_attr then
        return false, "Destination folder does not exist"
    end
    if dest_attr.mode ~= "directory" then
        return false, "Destination is not a folder"
    end

    if options and options.safe_mode and dest_dir ~= self._root_dir
        and not self:_isSafeModeAccessible(dest_dir, true) then
        return false, "Access denied: not allowed in safe mode"
    end

    local name = src:match("([^/]+)$")
    local target = (dest_dir .. "/" .. name):gsub("//+", "/")
    if target == src then
        return false, "Item is already in this folder"
    end

    local ok, info = self:_relocate(src, target, options, "move")
    if ok then
        info.new_path = self:_getRelativePath(target)
    end
    return ok, info
end

--- Delete a file or directory (directories are deleted recursively).
--- Symlinks are removed themselves, never followed.
--- @param rel_path string: relative path to delete
--- @param options table|nil: optional settings
---   - safe_mode (bool): when true, auto-delete associated .sdr directory for
---     book files, and refuse paths the safe-mode listing hides
---   - delete_sdr (bool): when true (and not safe_mode), delete associated .sdr directory
--- @return boolean: true on success
--- @return string|nil: error message on failure
function FileOps:delete(rel_path, options)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return false, err
    end

    -- Prevent deleting the root directory
    if full_path == self._root_dir then
        return false, "Cannot delete root directory"
    end
    if self:_isProtected(full_path) then
        return false, "Cannot delete a protected item"
    end

    local attr = lstat(full_path)
    if not attr then
        return false, "Path does not exist"
    end

    local is_file = attr.mode ~= "directory"

    if options and options.safe_mode and not self:_isSafeModeAccessible(full_path, not is_file) then
        return false, "Access denied: not allowed in safe mode"
    end

    if attr.mode == "directory" then
        local ok, del_err = self:_deleteRecursive(full_path)
        if not ok then
            return false, "Cannot delete directory: " .. tostring(del_err)
        end
    else
        local ok, del_err = os.remove(full_path)
        if not ok then
            return false, "Cannot delete file: " .. tostring(del_err)
        end
    end

    logger.info("FileSync: Deleted", full_path)

    -- Handle .sdr metadata directory cleanup for files
    if is_file and options then
        local should_delete_sdr = false
        if options.safe_mode then
            -- In safe mode, always auto-delete the associated .sdr directory
            should_delete_sdr = true
        elseif options.delete_sdr then
            -- Outside safe mode, delete .sdr only if explicitly requested
            should_delete_sdr = true
        end

        if should_delete_sdr then
            local sdr_path = full_path .. ".sdr"
            local sdr_attr = lstat(sdr_path)
            if sdr_attr and sdr_attr.mode == "directory" then
                local sdr_ok, sdr_err = self:_deleteRecursive(sdr_path)
                if sdr_ok then
                    logger.info("FileSync: Deleted .sdr metadata directory", sdr_path)
                else
                    logger.warn("FileSync: Failed to delete .sdr directory", sdr_path, sdr_err)
                end
            end
        end
    end

    return true
end

--- Run a per-path operation over a client-supplied list of paths.
--- Every path is validated on its own by the operation (root jail, safe mode,
--- protection), so one bad entry never aborts the rest. Items are processed
--- shallowest first; an item inside another selected item that already
--- succeeded is reported as done (it went along with its parent) instead of
--- failing with "does not exist".
--- @param paths table: list of relative paths
--- @param op function(rel_path) -> ok, err
--- @return table|nil: {results = {{path, success, error}}, succeeded, failed}
--- @return string|nil: error message when the list itself is unusable
function FileOps:_runBatch(paths, op)
    if type(paths) ~= "table" or #paths == 0 then
        return nil, "No paths provided"
    end
    if #paths > MAX_BATCH_ITEMS then
        return nil, "Too many items (limit: " .. MAX_BATCH_ITEMS .. ")"
    end

    local items = {}
    for i, p in ipairs(paths) do
        local item = {index = i, path = type(p) == "string" and p or tostring(p)}
        if type(p) == "string" then
            item.full = self:_resolvePath(p)
        end
        items[i] = item
    end

    local order = {}
    for i = 1, #items do order[i] = items[i] end
    table.sort(order, function(a, b)
        local la, lb = a.full and #a.full or 0, b.full and #b.full or 0
        if la ~= lb then return la < lb end
        return a.index < b.index
    end)

    local done = {} -- full paths that were handled successfully
    local results = {}
    local succeeded, failed = 0, 0
    for _, item in ipairs(order) do
        local covered = false
        if item.full then
            for _, d in ipairs(done) do
                if d == item.full or item.full:sub(1, #d + 1) == d .. "/" then
                    covered = true
                    break
                end
            end
        end

        local ok, err
        if covered then
            ok = true
        elseif type(paths[item.index]) ~= "string" then
            ok, err = false, "Invalid path"
        else
            ok, err = op(item.path)
        end

        if ok then
            succeeded = succeeded + 1
            if item.full then table.insert(done, item.full) end
            results[item.index] = {path = item.path, success = true}
        else
            failed = failed + 1
            results[item.index] = {path = item.path, success = false, error = tostring(err or "Failed")}
        end
    end

    return {results = results, succeeded = succeeded, failed = failed}
end

--- Delete several files/folders at once, reporting the outcome per item.
--- @param paths table: list of relative paths
--- @param options table|nil: same options as delete()
--- @return table|nil: {results = {{path, success, error}}, succeeded, failed}
--- @return string|nil: error message when the list itself is unusable
function FileOps:deleteMany(paths, options)
    return self:_runBatch(paths, function(rel_path)
        return self:delete(rel_path, options)
    end)
end

--- Move several files/folders into one destination folder, reporting the
--- outcome per item.
--- @param paths table: list of relative paths
--- @param dest_rel_dir string: destination folder, relative to root_dir
--- @param options table|nil: same options as move()
--- @return table|nil: {results = {{path, success, error}}, succeeded, failed}
--- @return string|nil: error message when the list itself is unusable
function FileOps:moveMany(paths, dest_rel_dir, options)
    return self:_runBatch(paths, function(rel_path)
        local ok, info = self:move(rel_path, dest_rel_dir, options)
        if ok then return true end
        return false, info
    end)
end

--- Recursively count all files (not directories) inside a directory tree
function FileOps:_countFilesRecursive(path)
    local count = 0
    local ok, iter_err = pcall(function()
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                local entry_path = path .. "/" .. name
                local entry_attr = lfs.attributes(entry_path)
                if entry_attr then
                    if entry_attr.mode == "directory" then
                        count = count + self:_countFilesRecursive(entry_path)
                    else
                        count = count + 1
                    end
                end
            end
        end
    end)
    if not ok then
        logger.warn("FileSync: Error counting files in", path, iter_err)
    end
    return count
end

--- Recursively delete a directory and its contents
function FileOps:_deleteRecursive(path)
    local iter_ok, iter_err = pcall(function()
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                local entry_path = path .. "/" .. name
                -- lstat: a symlink is unlinked, never followed out of the tree
                local entry_attr = lstat(entry_path)
                if entry_attr then
                    if entry_attr.mode == "directory" then
                        local del_ok, del_err = self:_deleteRecursive(entry_path)
                        if not del_ok then error(del_err) end
                    else
                        local rm_ok, rm_err = os.remove(entry_path)
                        if not rm_ok then
                            error("Cannot delete: " .. tostring(rm_err))
                        end
                    end
                end
            end
        end
    end)

    if not iter_ok then
        return false, tostring(iter_err)
    end

    local ok, err = lfs.rmdir(path)
    if not ok then
        return false, "Cannot remove directory: " .. tostring(err)
    end
    return true
end

--- Escape a string for safe use in a shell command (wrap in single quotes)
function FileOps:_shellEscape(str)
    return Utils.shellEscape(str)
end

--- Try to read metadata from KOReader's .sdr cache directory.
--- Returns a table with title, author, description (or nil if not available).
function FileOps:_readSdrMetadata(full_path)
    local filename = full_path:match("([^/]+)$")
    if not filename then return nil end

    local sdr_dir = full_path .. ".sdr"
    local meta_file = sdr_dir .. "/metadata." .. filename .. ".lua"

    local sdr_attr = lfs.attributes(meta_file)
    if not sdr_attr then return nil end

    local ok, meta = pcall(dofile, meta_file)
    if not ok or type(meta) ~= "table" then return nil end

    local doc_props = meta.doc_props
    if not doc_props or type(doc_props) ~= "table" then return nil end

    local result = {}
    if doc_props.title and doc_props.title ~= "" then
        result.title = doc_props.title
    end
    if doc_props.authors and doc_props.authors ~= "" then
        result.author = doc_props.authors
    end
    if doc_props.description and doc_props.description ~= "" then
        result.description = doc_props.description
    end

    -- Only return if we actually found something
    if result.title or result.author then
        return result
    end
    return nil
end


--- Read an EPUB's OPF content and extract cover metadata.
--- This is the shared helper for _epubHasCover, getMetadata (EPUB branch), and getBookCover.
--- @param full_path string: absolute filesystem path to the EPUB file
--- @return table|nil: on success, a table with fields:
---   opf_content (string), opf_dir (string), cover_id (string|nil),
---   cover_href (string|nil), cover_media_type (string|nil),
---   title (string|nil), author (string|nil), has_cover (bool)
---   Returns nil if the EPUB cannot be read or has no valid OPF.
function FileOps:_readEpubOpf(full_path)
    local escaped_path = self:_shellEscape(full_path)

    -- Step 1: Read container.xml to locate the OPF file
    local container_cmd = "unzip -p " .. escaped_path .. " META-INF/container.xml 2>/dev/null"
    local container_handle = io.popen(container_cmd)
    if not container_handle then return nil end
    local container_xml = container_handle:read("*all")
    container_handle:close()
    if not container_xml or #container_xml == 0 then return nil end

    local opf_path = container_xml:match('full%-path="([^"]+)"')
    if not opf_path then return nil end

    -- Step 2: Read the OPF content
    local opf_cmd = "unzip -p " .. escaped_path .. " " .. self:_shellEscape(opf_path) .. " 2>/dev/null"
    local opf_handle = io.popen(opf_cmd)
    if not opf_handle then return nil end
    local opf_content = opf_handle:read("*all")
    opf_handle:close()
    if not opf_content or #opf_content == 0 then return nil end

    -- Step 3: Extract metadata from the OPF
    local opf_dir = opf_path:match("(.+)/[^/]+$") or ""

    local title_raw = opf_content:match("<dc:title[^>]*>([^<]+)</dc:title>")
    local title = title_raw and title_raw:gsub("^%s+", ""):gsub("%s+$", "") or nil

    local author_raw = opf_content:match("<dc:creator[^>]*>([^<]+)</dc:creator>")
    local author = author_raw and author_raw:gsub("^%s+", ""):gsub("%s+$", "") or nil

    -- Step 4: Find cover metadata
    local cover_id = opf_content:match('<meta[^>]*name="cover"[^>]*content="([^"]+)"')
    if not cover_id then
        cover_id = opf_content:match('<meta[^>]*content="([^"]+)"[^>]*name="cover"')
    end

    local cover_href = nil
    local cover_media_type = nil
    local has_cover = false

    -- Method 1: Look up item by cover_id
    if cover_id then
        for item in opf_content:gmatch('<item[^>]+/?>') do
            local item_id = item:match('id="([^"]+)"')
            if item_id == cover_id then
                cover_href = item:match('href="([^"]+)"')
                cover_media_type = item:match('media%-type="([^"]+)"')
                has_cover = true
                break
            end
        end
        -- If cover_id was found but no matching item, still flag has_cover
        -- (the cover meta element alone indicates a cover exists)
        if not has_cover then
            -- Check if any item with this id exists (self-closing or not)
            local esc_id = cover_id:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
            local item_pattern = '<item[^>]*id="' .. esc_id .. '"[^>]*/>'
            local cover_item = opf_content:match(item_pattern)
            if not cover_item then
                item_pattern = '<item[^>]*id="' .. esc_id .. '"[^>]*>'
                cover_item = opf_content:match(item_pattern)
            end
            if cover_item then
                has_cover = true
                cover_href = cover_item:match('href="([^"]+)"')
                cover_media_type = cover_item:match('media%-type="([^"]+)"')
            end
        end
    end

    -- Method 2: Look for items with id containing "cover" and image media-type
    if not has_cover then
        for item in opf_content:gmatch('<item[^>]+/?>') do
            local item_id = item:match('id="([^"]+)"')
            local media = item:match('media%-type="([^"]+)"')
            local href = item:match('href="([^"]+)"')
            if item_id and media and item_id:lower():find("cover") and media:match("^image/") then
                cover_href = href
                cover_media_type = media
                has_cover = true
                break
            end
        end
    end

    return {
        opf_content = opf_content,
        opf_dir = opf_dir,
        opf_path = opf_path,
        title = title,
        author = author,
        cover_id = cover_id,
        cover_href = cover_href,
        cover_media_type = cover_media_type,
        has_cover = has_cover,
    }
end

--- Quick check whether an EPUB file has a cover image (for .sdr cache path).
--- Returns true/false.
function FileOps:_epubHasCover(full_path)
    local ok, has = pcall(function()
        local opf_data = self:_readEpubOpf(full_path)
        return opf_data and opf_data.has_cover or false
    end)
    return ok and has
end

--- Get metadata for a file: title, author, cover status, size, type, etc.
--- Tries .sdr cache first, then EPUB OPF / MOBI binary headers, then filename parsing.
--- @param rel_path string: relative path from root_dir
--- @return table|nil: metadata table with name, size, modified, type, title, author, has_cover, etc.
--- @return string|nil: error message on failure
function FileOps:getMetadata(rel_path)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local attr = lfs.attributes(full_path)
    if not attr then
        return nil, "File does not exist"
    end

    local filename = full_path:match("([^/]+)$") or ""
    local extension = filename:match("%.([^%.]+)$") or ""

    local result = {
        name = filename,
        size = attr.size or 0,
        size_formatted = self:_formatSize(attr.size or 0),
        modified = attr.modification or 0,
        type = attr.mode == "directory" and "directory" or self:_getFileType(filename),
        extension = extension:lower(),
    }

    -- Step 1: Try KOReader's .sdr metadata cache first (works for any format)
    if attr.mode == "file" then
        local sdr_meta = self:_readSdrMetadata(full_path)
        if sdr_meta then
            if sdr_meta.title then result.title = sdr_meta.title end
            if sdr_meta.author then result.author = sdr_meta.author end
            if sdr_meta.description then result.description = sdr_meta.description end
            -- For MOBI/AZW3, still check if cover exists in the binary
            if MOBI_EXTENSIONS[extension:lower()] then
                local mobi_meta = Mobi.parseMobiMetadata(full_path)
                if mobi_meta and mobi_meta.has_cover then
                    result.has_cover = true
                end
            elseif extension:lower() == "epub" then
                -- For EPUB with .sdr cache, still check for cover in the OPF
                result.has_cover = self:_epubHasCover(full_path)
            end
        end
    end

    -- Step 2: For EPUB files without .sdr cache data, extract from OPF
    if not result.title and extension:lower() == "epub" and attr.mode == "file" then
        local opf_data = self:_readEpubOpf(full_path)
        if opf_data then
            if opf_data.title then result.title = opf_data.title end
            if opf_data.author then result.author = opf_data.author end
            if opf_data.has_cover then result.has_cover = true end
        end
    end

    -- Step 3: For MOBI/AZW3 files without .sdr cache data, parse binary headers
    if not result.title and MOBI_EXTENSIONS[extension:lower()] and attr.mode == "file" then
        local mobi_meta = Mobi.parseMobiMetadata(full_path)
        if mobi_meta then
            if mobi_meta.title then result.title = mobi_meta.title end
            if mobi_meta.author then result.author = mobi_meta.author end
            if mobi_meta.has_cover then result.has_cover = true end
        end
    end

    -- Fallback: parse title/author from filename "Title - Author.ext" pattern
    if not result.title then
        local name_without_ext = filename:match("^(.+)%.[^%.]+$") or filename
        local title_part, author_part = name_without_ext:match("^(.+)%s+%-%s+(.+)$")
        if title_part then
            result.title = title_part
            if not result.author then
                result.author = author_part
            end
        else
            result.title = name_without_ext
        end
    end

    return result
end

--- Extract cover image data from an ebook file (EPUB, MOBI, AZW3).
--- Returns the raw image data and its content type for the caller to serve.
--- @param rel_path string: relative path to the ebook file
--- @return table|nil: {data, content_type} on success
--- @return string|nil: error message on failure
function FileOps:getBookCover(rel_path)
    local full_path, err = self:_resolvePath(rel_path)
    if not full_path then
        return nil, err
    end

    local attr = lfs.attributes(full_path)
    if not attr or attr.mode ~= "file" then
        return nil, "Not a file"
    end

    local extension = full_path:match("%.([^%.]+)$")
    if not extension then
        return nil, "No file extension"
    end
    extension = extension:lower()

    -- MOBI/AZW3 cover extraction
    if MOBI_EXTENSIONS[extension] then
        local img_data, content_type = Mobi.extractMobiCover(full_path)
        if not img_data then
            return nil, content_type or "Cover not found in MOBI/AZW3"
        end
        return { data = img_data, content_type = content_type }
    end

    -- EPUB cover extraction
    if extension ~= "epub" then
        return nil, "Cover extraction not supported for this format"
    end

    -- Use shared OPF parser to locate cover metadata
    local opf_data = self:_readEpubOpf(full_path)
    if not opf_data then
        return nil, "Cannot read EPUB OPF"
    end

    local cover_href = opf_data.cover_href
    local cover_media_type = opf_data.cover_media_type
    local opf_dir = opf_data.opf_dir

    if not cover_href then
        return nil, "Cover not found"
    end

    -- Resolve href relative to OPF directory
    local cover_path_in_epub
    if opf_dir ~= "" then
        cover_path_in_epub = opf_dir .. "/" .. cover_href
    else
        cover_path_in_epub = cover_href
    end

    -- URL-decode the path (EPUB paths may contain %20 etc.)
    cover_path_in_epub = cover_path_in_epub:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)

    -- Determine MIME type from cover_media_type or extension
    if not cover_media_type or cover_media_type == "" then
        local cover_ext = cover_href:match("%.([^%.]+)$")
        if cover_ext then
            cover_ext = cover_ext:lower()
            local mime_map = {
                jpg = "image/jpeg", jpeg = "image/jpeg",
                png = "image/png", gif = "image/gif",
                svg = "image/svg+xml", webp = "image/webp",
            }
            cover_media_type = mime_map[cover_ext] or "image/jpeg"
        else
            cover_media_type = "image/jpeg"
        end
    end

    -- Extract the cover image from the EPUB archive
    local escaped_path = self:_shellEscape(full_path)
    local extract_cmd = "unzip -p " .. escaped_path .. " " .. self:_shellEscape(cover_path_in_epub) .. " 2>/dev/null"
    local img_handle = io.popen(extract_cmd)
    if not img_handle then
        return nil, "Cannot extract cover image"
    end
    local img_data = img_handle:read("*all")
    img_handle:close()

    if not img_data or #img_data == 0 then
        return nil, "Cover image is empty"
    end

    return { data = img_data, content_type = cover_media_type }
end

return FileOps
