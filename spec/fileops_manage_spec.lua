-- Behaviour tests for the file-management operations (move, rename with
-- .sdr, batch delete/move, upload overwrite semantics, protection, safe mode).
-- Unlike fileops_spec.lua these run against a real temporary directory with
-- the real LuaFileSystem, because they are about what actually happens on disk.

package.loaded["lfs"] = nil
package.loaded["filesync/fileops"] = nil
local lfs = require("lfs")
local FileOps = require("filesync/fileops")

local root

local function sh_quote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function write(rel, content)
    local f = assert(io.open(root .. rel, "wb"))
    f:write(content or "x")
    f:close()
end

local function read(rel)
    local f = io.open(root .. rel, "rb")
    if not f then return nil end
    local c = f:read("*a")
    f:close()
    return c
end

local function mkdir(rel)
    assert(lfs.mkdir(root .. rel))
end

local function exists(rel)
    return lfs.symlinkattributes(root .. rel) ~= nil
end

local function isDir(rel)
    return lfs.attributes(root .. rel, "mode") == "directory"
end

describe("filesync.fileops file management", function()

    before_each(function()
        local base = os.tmpname()
        os.remove(base)
        root = base .. "-fsroot"
        assert(lfs.mkdir(root))
        FileOps:setRootDir(root)
        FileOps:setProtectedPaths({})
    end)

    after_each(function()
        os.execute("rm -rf " .. sh_quote(root))
        FileOps:setProtectedPaths({})
    end)

    describe("_resolvePath / _validateFilename hardening", function()
        it("rejects NUL bytes anywhere in a path", function()
            local p, err = FileOps:_resolvePath("/settings.lua\0.epub")
            assert.is_nil(p)
            assert.matches("Invalid", err)
        end)

        it("rejects control characters in names", function()
            assert.is_false((FileOps:_validateFilename("a\nb")))
            assert.is_false((FileOps:_validateFilename("tab\there")))
            assert.is_false((FileOps:_validateFilename("del\127")))
            assert.is_true((FileOps:_validateFilename("Libro – español.epub")))
        end)
    end)

    describe("move", function()
        before_each(function()
            mkdir("/Books")
            mkdir("/Archive")
            write("/Books/a.epub", "AAA")
        end)

        it("moves a file into another folder", function()
            local ok, info = FileOps:move("/Books/a.epub", "/Archive")
            assert.is_true(ok)
            assert.are.equal("/Archive/a.epub", info.new_path)
            assert.is_false(exists("/Books/a.epub"))
            assert.are.equal("AAA", read("/Archive/a.epub"))
        end)

        it("moves the book's .sdr metadata folder with it", function()
            mkdir("/Books/a.epub.sdr")
            write("/Books/a.epub.sdr/metadata.epub.lua", "return {}")
            local ok, info = FileOps:move("/Books/a.epub", "/Archive")
            assert.is_true(ok)
            assert.is_true(info.sdr_moved)
            assert.is_false(exists("/Books/a.epub.sdr"))
            assert.are.equal("return {}", read("/Archive/a.epub.sdr/metadata.epub.lua"))
        end)

        it("refuses when the destination already has a .sdr for that name", function()
            mkdir("/Books/a.epub.sdr")
            mkdir("/Archive/a.epub.sdr")
            local ok, err = FileOps:move("/Books/a.epub", "/Archive")
            assert.is_false(ok)
            assert.matches("metadata", err)
            assert.is_true(exists("/Books/a.epub"))
            assert.is_true(exists("/Books/a.epub.sdr"))
        end)

        it("moves folders with their contents", function()
            mkdir("/Books/Series")
            write("/Books/Series/1.epub")
            assert.is_true((FileOps:move("/Books/Series", "/Archive")))
            assert.is_true(exists("/Archive/Series/1.epub"))
        end)

        it("moves to the root folder", function()
            assert.is_true((FileOps:move("/Books/a.epub", "/")))
            assert.is_true(exists("/a.epub"))
        end)

        it("never overwrites an existing target", function()
            write("/Archive/a.epub", "OLD")
            local ok, err = FileOps:move("/Books/a.epub", "/Archive")
            assert.is_false(ok)
            assert.matches("already exists", err)
            assert.are.equal("OLD", read("/Archive/a.epub"))
            assert.are.equal("AAA", read("/Books/a.epub"))
        end)

        it("refuses to move a folder into itself or a descendant", function()
            mkdir("/Books/Sub")
            local ok, err = FileOps:move("/Books", "/Books")
            assert.is_false(ok)
            ok, err = FileOps:move("/Books", "/Books/Sub")
            assert.is_false(ok)
            assert.matches("into itself", err)
            assert.is_true(isDir("/Books/Sub"))
        end)

        it("does not confuse a sibling with a common prefix for a descendant", function()
            mkdir("/Books2")
            assert.is_true((FileOps:move("/Books", "/Books2")))
            assert.is_true(isDir("/Books2/Books"))
        end)

        it("reports moving an item into the folder it is already in", function()
            local ok, err = FileOps:move("/Books/a.epub", "/Books")
            assert.is_false(ok)
            assert.matches("already in this folder", err)
        end)

        it("refuses a missing destination or one that is a file", function()
            assert.is_false((FileOps:move("/Books/a.epub", "/Nope")))
            write("/file.txt")
            local ok, err = FileOps:move("/Books/a.epub", "/file.txt")
            assert.is_false(ok)
            assert.matches("not a folder", err)
        end)

        it("refuses to move the root directory", function()
            local ok, err = FileOps:move("/", "/Archive")
            assert.is_false(ok)
            assert.matches("protected", err)
        end)

        it("refuses traversal in the source and the destination", function()
            for _, bad in ipairs({"../a.epub", "/Books/../../etc/passwd", "/Books/..", "..",
                                  "/Books/%2e%2e/../x", "/Books/a.epub\0"}) do
                local ok = FileOps:move(bad, "/Archive")
                assert.is_false(ok, "source accepted: " .. bad)
            end
            for _, bad in ipairs({"..", "../", "/../..", "/Archive/../..", "/Archive\0"}) do
                local ok = FileOps:move("/Books/a.epub", bad)
                assert.is_false(ok, "destination accepted: " .. bad)
            end
            assert.is_true(exists("/Books/a.epub"))
        end)

        it("treats percent-encoded dots as a literal (missing) name, never as traversal", function()
            -- JSON bodies are not URL-decoded, so "%2e%2e" is just a name.
            local ok, err = FileOps:move("/Books/a.epub", "/%2e%2e")
            assert.is_false(ok)
            assert.matches("does not exist", err)
        end)

        it("refuses non-string arguments", function()
            assert.is_false((FileOps:move({}, "/Archive")))
            assert.is_false((FileOps:move("/Books/a.epub", nil)))
        end)

        it("refuses protected folders and their ancestors", function()
            mkdir("/koreader")
            mkdir("/koreader/plugins")
            FileOps:setProtectedPaths({root .. "/koreader/plugins"})
            assert.is_false((FileOps:move("/koreader/plugins", "/Archive")))
            assert.is_false((FileOps:move("/koreader", "/Archive")))
            assert.is_true(isDir("/koreader/plugins"))
        end)

        it("respects safe mode for the source, the target and the destination", function()
            write("/Books/notes.lua")
            mkdir("/.hidden")
            local opts = {safe_mode = true}
            assert.is_false((FileOps:move("/Books/notes.lua", "/Archive", opts)))
            assert.is_false((FileOps:move("/Books/a.epub", "/.hidden", opts)))
            mkdir("/Books/a2.epub.sdr")
            assert.is_false((FileOps:move("/Books/a2.epub.sdr", "/Archive", opts)))
            assert.is_true((FileOps:move("/Books/a.epub", "/Archive", opts)))
            -- Outside safe mode the same moves are allowed.
            assert.is_true((FileOps:move("/Books/notes.lua", "/.hidden")))
        end)

        it("moves a symlink itself rather than its target", function()
            mkdir("/Target")
            write("/Target/keep.epub")
            os.execute("ln -s " .. sh_quote(root .. "/Target") .. " " .. sh_quote(root .. "/Books/link"))
            if lfs.symlinkattributes(root .. "/Books/link") then
                assert.is_true((FileOps:move("/Books/link", "/Archive")))
                assert.is_true(isDir("/Target"))
                assert.are.equal("link", lfs.symlinkattributes(root .. "/Archive/link").mode)
            end
        end)
    end)

    describe("rename", function()
        it("renames a book together with its .sdr folder", function()
            write("/old.epub", "B")
            mkdir("/old.epub.sdr")
            local ok, info = FileOps:rename("/old.epub", "/new.epub")
            assert.is_true(ok)
            assert.is_true(info.sdr_moved)
            assert.is_true(exists("/new.epub"))
            assert.is_true(isDir("/new.epub.sdr"))
            assert.is_false(exists("/old.epub.sdr"))
        end)

        it("renames folders", function()
            mkdir("/Old")
            assert.is_true((FileOps:rename("/Old", "/New")))
            assert.is_true(isDir("/New"))
        end)

        it("keeps refusing existing destinations and traversal", function()
            write("/a.epub")
            write("/b.epub")
            assert.is_false((FileOps:rename("/a.epub", "/b.epub")))
            assert.is_false((FileOps:rename("/a.epub", "/../a.epub")))
            assert.is_false((FileOps:rename("/../x", "/a2.epub")))
            assert.is_false((FileOps:rename("/a.epub", "/bad\nname.epub")))
        end)

        it("refuses renaming the root or a protected folder", function()
            mkdir("/koreader")
            FileOps:setProtectedPaths({root .. "/koreader"})
            assert.is_false((FileOps:rename("/", "/x")))
            assert.is_false((FileOps:rename("/koreader", "/kor")))
            assert.is_true(isDir("/koreader"))
        end)

        it("refuses in safe mode to rename onto a hidden or non-book name", function()
            write("/a.epub")
            assert.is_false((FileOps:rename("/a.epub", "/.a.epub", {safe_mode = true})))
            assert.is_false((FileOps:rename("/a.epub", "/a.sh", {safe_mode = true})))
            assert.is_true((FileOps:rename("/a.epub", "/b.epub", {safe_mode = true})))
        end)
    end)

    describe("delete", function()
        it("refuses protected folders and their ancestors", function()
            mkdir("/.adds")
            mkdir("/.adds/koreader")
            FileOps:setProtectedPaths({root .. "/.adds/koreader"})
            assert.is_false((FileOps:delete("/.adds")))
            assert.is_false((FileOps:delete("/.adds/koreader")))
            assert.is_true(isDir("/.adds/koreader"))
        end)

        it("refuses hidden and non-whitelisted items in safe mode", function()
            write("/.hidden.epub")
            write("/script.sh")
            assert.is_false((FileOps:delete("/.hidden.epub", {safe_mode = true})))
            assert.is_false((FileOps:delete("/script.sh", {safe_mode = true})))
            assert.is_true(exists("/.hidden.epub"))
            -- ...and allows them when safe mode is off.
            assert.is_true((FileOps:delete("/.hidden.epub", {safe_mode = false})))
            assert.is_true((FileOps:delete("/script.sh")))
        end)

        it("deletes empty folders", function()
            mkdir("/Empty")
            assert.is_true((FileOps:delete("/Empty")))
            assert.is_false(exists("/Empty"))
        end)

        it("unlinks a symlinked folder instead of deleting what it points to", function()
            mkdir("/Real")
            write("/Real/book.epub")
            os.execute("ln -s " .. sh_quote(root .. "/Real") .. " " .. sh_quote(root .. "/Link"))
            mkdir("/Dir")
            os.execute("ln -s " .. sh_quote(root .. "/Real") .. " " .. sh_quote(root .. "/Dir/inner"))
            if lfs.symlinkattributes(root .. "/Link") then
                assert.is_true((FileOps:delete("/Link")))
                assert.is_true((FileOps:delete("/Dir")))
                assert.is_true(exists("/Real/book.epub"))
            end
        end)
    end)

    describe("deleteMany", function()
        it("deletes every item and reports per-item success", function()
            write("/a.epub")
            write("/b.epub")
            mkdir("/b.epub.sdr")
            mkdir("/Folder")
            write("/Folder/c.pdf")
            local res = FileOps:deleteMany({"/a.epub", "/b.epub", "/Folder"}, {delete_sdr = true})
            assert.are.equal(3, res.succeeded)
            assert.are.equal(0, res.failed)
            assert.is_false(exists("/a.epub"))
            assert.is_false(exists("/b.epub.sdr"))
            assert.is_false(exists("/Folder"))
        end)

        it("reports partial failures per item without aborting the rest", function()
            write("/a.epub")
            write("/c.epub")
            local res = FileOps:deleteMany({"/a.epub", "/missing.epub", "/../etc/passwd", "/", "/c.epub"})
            assert.are.equal(2, res.succeeded)
            assert.are.equal(3, res.failed)
            assert.are.same({path = "/a.epub", success = true}, res.results[1])
            assert.is_false(res.results[2].success)
            assert.matches("does not exist", res.results[2].error)
            assert.is_false(res.results[3].success)
            assert.matches("traversal", res.results[3].error)
            assert.is_false(res.results[4].success)
            assert.is_true(res.results[5].success)
            assert.is_false(exists("/c.epub"))
        end)

        it("validates every path independently (traversal, NUL, non-strings)", function()
            write("/keep.epub")
            local res = FileOps:deleteMany({"..", "/x/../../..", "/keep.epub\0", 42, {}, "/keep.epub/.."})
            assert.are.equal(0, res.succeeded)
            assert.are.equal(6, res.failed)
            assert.is_true(exists("/keep.epub"))
        end)

        it("treats an item inside another selected folder as done", function()
            mkdir("/F")
            write("/F/inner.epub")
            local res = FileOps:deleteMany({"/F/inner.epub", "/F"})
            assert.are.equal(2, res.succeeded)
            assert.is_false(exists("/F"))
        end)

        it("still deletes a nested item when its selected parent fails", function()
            mkdir("/koreader")
            write("/koreader/x.epub")
            FileOps:setProtectedPaths({root .. "/koreader"})
            local res = FileOps:deleteMany({"/koreader", "/koreader/x.epub"})
            assert.is_false(res.results[1].success)
            assert.is_true(res.results[2].success)
            assert.is_true(isDir("/koreader"))
        end)

        it("rejects empty, missing and oversized lists", function()
            assert.is_nil((FileOps:deleteMany({})))
            assert.is_nil((FileOps:deleteMany(nil)))
            assert.is_nil((FileOps:deleteMany("/a.epub")))
            local many = {}
            for i = 1, 501 do many[i] = "/f" .. i end
            local res, err = FileOps:deleteMany(many)
            assert.is_nil(res)
            assert.matches("Too many", err)
        end)

        it("applies safe mode to each item", function()
            write("/a.epub")
            write("/b.lua")
            local res = FileOps:deleteMany({"/a.epub", "/b.lua"}, {safe_mode = true})
            assert.is_true(res.results[1].success)
            assert.is_false(res.results[2].success)
            assert.is_true(exists("/b.lua"))
        end)
    end)

    describe("moveMany", function()
        it("moves several items and reports conflicts per item", function()
            mkdir("/Dest")
            write("/a.epub", "A")
            write("/b.epub", "B")
            write("/Dest/b.epub", "OLD")
            local res = FileOps:moveMany({"/a.epub", "/b.epub", "/../x"}, "/Dest")
            assert.are.equal(1, res.succeeded)
            assert.are.equal(2, res.failed)
            assert.is_true(res.results[1].success)
            assert.matches("already exists", res.results[2].error)
            assert.matches("traversal", res.results[3].error)
            assert.are.equal("OLD", read("/Dest/b.epub"))
            assert.are.equal("B", read("/b.epub"))
        end)

        it("fails every item when the destination escapes the root", function()
            write("/a.epub")
            local res = FileOps:moveMany({"/a.epub"}, "/../")
            assert.are.equal(1, res.failed)
            assert.is_true(exists("/a.epub"))
        end)
    end)

    describe("upload targets", function()
        local dir

        before_each(function()
            mkdir("/Up")
            dir = root .. "/Up"
        end)

        local function writeTarget(target, content)
            local f = assert(io.open(target.write, "wb"))
            f:write(content)
            f:close()
        end

        it("writes a new name straight to its destination", function()
            local target = FileOps:prepareUploadTarget(dir, "new.epub", {})
            assert.is_false(target.staged)
            assert.are.equal(dir .. "/new.epub", target.write)
            writeTarget(target, "N")
            assert.is_true((FileOps:commitUpload(target)))
            assert.are.equal("N", read("/Up/new.epub"))
        end)

        it("refuses an existing file unless overwrite is set", function()
            write("/Up/book.epub", "OLD")
            local target, err, code = FileOps:prepareUploadTarget(dir, "book.epub", {})
            assert.is_nil(target)
            assert.are.equal("File already exists: book.epub", err)
            assert.are.equal("exists", code)
            assert.are.equal("OLD", read("/Up/book.epub"))
        end)

        it("refuses when a folder has that name, even with overwrite", function()
            mkdir("/Up/Series")
            local target, err, code = FileOps:prepareUploadTarget(dir, "Series", {overwrite = true})
            assert.is_nil(target)
            assert.matches("folder", err)
            assert.are.equal("is_dir", code)
        end)

        it("stages an overwrite in .part and replaces the original on commit", function()
            write("/Up/book.epub", "OLD")
            local target = FileOps:prepareUploadTarget(dir, "book.epub", {overwrite = true})
            assert.is_true(target.staged)
            assert.are.equal(dir .. "/book.epub.part", target.write)
            writeTarget(target, "NEW")
            -- Until commit, the original is untouched.
            assert.are.equal("OLD", read("/Up/book.epub"))
            assert.is_true((FileOps:commitUpload(target)))
            assert.are.equal("NEW", read("/Up/book.epub"))
            assert.is_false(exists("/Up/book.epub.part"))
        end)

        it("keeps the original when an overwrite is aborted", function()
            write("/Up/book.epub", "OLD")
            local target = FileOps:prepareUploadTarget(dir, "book.epub", {overwrite = true})
            writeTarget(target, "PARTIAL")
            FileOps:abortUpload(target)
            assert.are.equal("OLD", read("/Up/book.epub"))
            assert.is_false(exists("/Up/book.epub.part"))
        end)

        it("refuses invalid names", function()
            for _, bad in ipairs({"", ".", "..", "a/b", "a\0b", "a\rb", string.rep("x", 256)}) do
                local target, _, code = FileOps:prepareUploadTarget(dir, bad, {overwrite = true})
                assert.is_nil(target, "accepted: " .. bad)
                assert.are.equal("invalid", code)
            end
        end)

        it("refuses replacing a file hidden by safe mode", function()
            write("/Up/.config", "C")
            write("/Up/run.sh", "S")
            assert.is_nil((FileOps:prepareUploadTarget(dir, ".config", {overwrite = true, safe_mode = true})))
            assert.is_nil((FileOps:prepareUploadTarget(dir, "run.sh", {overwrite = true, safe_mode = true})))
            assert.is_not_nil((FileOps:prepareUploadTarget(dir, "run.sh", {overwrite = true})))
        end)
    end)

    describe("listDirectory options", function()
        before_each(function()
            write("/.hidden")
            mkdir("/.hiddendir")
            mkdir("/Books")
            mkdir("/a.epub.sdr")
            write("/a.epub")
        end)

        local function names(result)
            local set = {}
            for _, e in ipairs(result.entries) do set[e.name] = true end
            return set
        end

        it("hides dotfiles when show_hidden is false", function()
            local all = names(FileOps:listDirectory("/", "name", "asc", "", false))
            assert.is_true(all[".hidden"])
            local visible = names(FileOps:listDirectory("/", "name", "asc", "", false, {show_hidden = false}))
            assert.is_nil(visible[".hidden"])
            assert.is_nil(visible[".hiddendir"])
            assert.is_true(visible["a.epub"])
        end)

        it("lists only folders (no .sdr) with dirs_only", function()
            local dirs = names(FileOps:listDirectory("/", "name", "asc", "", false, {dirs_only = true}))
            assert.are.same({Books = true, [".hiddendir"] = true}, dirs)
        end)
    end)
end)
