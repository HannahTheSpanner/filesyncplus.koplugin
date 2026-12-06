-- Route-level tests for the file-management API: /api/move, batch
-- /api/delete, /api/files options and upload overwrite semantics. Requests go
-- through the real router (and the real streaming upload parser) against a
-- temporary directory, with the socket replaced by an in-memory fake.

package.loaded["socket"] = {
    bind = function() return nil, "stub" end,
}
package.loaded["ui/uimanager"] = {
    scheduleIn = function() end,
    show = function() end,
    handleInput = function() end,
}
package.loaded["lfs"] = nil
package.loaded["filesync/fileops"] = nil

local lfs = require("lfs")
local JSON = require("filesync/json")
local FileOps = require("filesync/fileops")
local HttpServer = require("filesync/httpserver")

local root
local safe_mode
local previous_manager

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

local function exists(rel)
    return lfs.attributes(root .. rel) ~= nil
end

--- Build a server wired to the temp root, capturing everything it sends.
local function new_server()
    local server = HttpServer:new{root_dir = root}
    server._fileops = FileOps
    server._sent = {}
    server._sendAll = function(self, _client, data)
        table.insert(self._sent, data)
        return #data
    end
    return server
end

--- Decode the last JSON response sent by the server.
local function last_response(server)
    local raw = table.concat(server._sent)
    local status = tonumber(raw:match("^HTTP/1.1 (%d+)"))
    local body = raw:match("\r\n\r\n(.*)$")
    return status, JSON.decode(body)
end

local function post(server, path, data)
    server._sent = {}
    server:_route({}, "POST", path, {}, {}, JSON.encode(data))
    return last_response(server)
end

local function get(server, path, query)
    server._sent = {}
    server:_route({}, "GET", path, query, {}, nil)
    return last_response(server)
end

--- A fake client socket that serves `body` in pieces.
local function fake_client(body)
    local pos = 1
    return {
        settimeout = function() end,
        receive = function(_self, n)
            if pos > #body then return nil, "closed", "" end
            local chunk = body:sub(pos, pos + n - 1)
            pos = pos + #chunk
            return chunk
        end,
    }
end

local BOUNDARY = "----filesyncTestBoundary"

local function multipart(filename, content)
    return "--" .. BOUNDARY .. "\r\n"
        .. 'Content-Disposition: form-data; name="file"; filename="' .. filename .. '"\r\n'
        .. "Content-Type: application/octet-stream\r\n\r\n"
        .. content .. "\r\n"
        .. "--" .. BOUNDARY .. "--\r\n"
end

local function upload(server, dir, filename, content, options)
    server._sent = {}
    local body = multipart(filename, content)
    server:_handleStreamingUpload(fake_client(body), #body,
        "multipart/form-data; boundary=" .. BOUNDARY, dir, options)
    return last_response(server)
end

describe("filesync.httpserver file management routes", function()
    before_each(function()
        local base = os.tmpname()
        os.remove(base)
        root = base .. "-httproot"
        assert(lfs.mkdir(root))
        FileOps:setRootDir(root)
        FileOps:setProtectedPaths({})
        safe_mode = false
        previous_manager = package.loaded["filesync/filesyncmanager"]
        package.loaded["filesync/filesyncmanager"] = {
            getSafeMode = function() return safe_mode end,
        }
    end)

    after_each(function()
        os.execute("rm -rf " .. sh_quote(root))
        package.loaded["filesync/filesyncmanager"] = previous_manager
    end)

    describe("POST /api/move", function()
        it("moves one item and returns its new path", function()
            lfs.mkdir(root .. "/Dest")
            write("/a.epub", "A")
            local server = new_server()
            local status, body = post(server, "/api/move", {path = "/a.epub", dest = "/Dest"})
            assert.are.equal(200, status)
            assert.are.same({success = true, path = "/Dest/a.epub"}, body)
            assert.are.equal("A", read("/Dest/a.epub"))
        end)

        it("calls the path-moved hook with absolute paths", function()
            lfs.mkdir(root .. "/Dest")
            write("/a.epub")
            local server = new_server()
            local seen
            server.path_moved_hook = function(old, new, is_dir) seen = {old, new, is_dir} end
            post(server, "/api/move", {path = "/a.epub", dest = "/Dest"})
            assert.are.same({root .. "/a.epub", root .. "/Dest/a.epub", false}, seen)
        end)

        it("rejects traversal in path and dest", function()
            lfs.mkdir(root .. "/Dest")
            write("/a.epub")
            local server = new_server()
            for _, req in ipairs({
                {path = "/../a.epub", dest = "/Dest"},
                {path = "/a.epub", dest = "/.."},
                {path = "/a.epub", dest = "/Dest/../../"},
                {path = "..", dest = "/Dest"},
            }) do
                local status, body = post(server, "/api/move", req)
                assert.are.equal(400, status)
                assert.is_string(body.error)
            end
            assert.is_true(exists("/a.epub"))
        end)

        it("rejects malformed requests", function()
            local server = new_server()
            assert.are.equal(400, (post(server, "/api/move", {path = "/a"})))
            assert.are.equal(400, (post(server, "/api/move", {path = "/a", paths = {"/a"}, dest = "/"})))
            assert.are.equal(400, (post(server, "/api/move", {dest = "/"})))
            assert.are.equal(400, (post(server, "/api/move", {path = 5, dest = "/"})))
        end)

        it("moves a batch and reports each item", function()
            lfs.mkdir(root .. "/Dest")
            write("/a.epub")
            write("/b.epub")
            local server = new_server()
            local status, body = post(server, "/api/move", {paths = {"/a.epub", "/b.epub"}, dest = "/Dest"})
            assert.are.equal(200, status)
            assert.is_true(body.success)
            assert.are.equal(2, body.succeeded)

            write("/c.epub")
            status, body = post(server, "/api/move", {paths = {"/c.epub", "/../../etc/passwd"}, dest = "/Dest"})
            assert.are.equal(400, status)
            assert.is_false(body.success)
            assert.are.equal(1, body.succeeded)
            assert.are.equal(1, body.failed)
            assert.is_true(body.results[1].success)
            assert.is_false(body.results[2].success)
            assert.matches("1 of 2", body.error)
        end)

        it("refuses moving hidden items in safe mode", function()
            lfs.mkdir(root .. "/Dest")
            write("/.secret.epub")
            safe_mode = true
            local server = new_server()
            local status = post(server, "/api/move", {path = "/.secret.epub", dest = "/Dest"})
            assert.are.equal(400, status)
            assert.is_true(exists("/.secret.epub"))
        end)
    end)

    describe("POST /api/delete", function()
        it("keeps the single {path} form working", function()
            write("/a.epub")
            local server = new_server()
            local status, body = post(server, "/api/delete", {path = "/a.epub"})
            assert.are.equal(200, status)
            assert.are.same({success = true}, body)
            assert.is_false(exists("/a.epub"))
        end)

        it("deletes a batch with per-item results", function()
            write("/a.epub")
            write("/b.epub")
            local server = new_server()
            local status, body = post(server, "/api/delete", {paths = {"/a.epub", "/b.epub"}})
            assert.are.equal(200, status)
            assert.are.equal(2, body.succeeded)
            assert.is_false(exists("/b.epub"))
        end)

        it("reports partial failures and never touches the root or outside it", function()
            write("/a.epub")
            local server = new_server()
            local status, body = post(server, "/api/delete", {paths = {"/", "/a.epub", "/../", "%2e%2e/x"}})
            assert.are.equal(400, status)
            assert.are.equal(1, body.succeeded)
            assert.are.equal(3, body.failed)
            assert.is_false(body.results[1].success)
            assert.is_true(body.results[2].success)
            assert.is_false(body.results[3].success)
            assert.is_false(body.results[4].success)
            assert.is_not_nil(lfs.attributes(root))
        end)

        it("rejects path and paths together, and empty lists", function()
            local server = new_server()
            assert.are.equal(400, (post(server, "/api/delete", {path = "/a", paths = {"/a"}})))
            assert.are.equal(400, (post(server, "/api/delete", {paths = {}})))
        end)
    end)

    describe("POST /api/rename", function()
        it("carries the .sdr folder", function()
            write("/a.epub")
            lfs.mkdir(root .. "/a.epub.sdr")
            local server = new_server()
            local status = post(server, "/api/rename", {old_path = "/a.epub", new_path = "/b.epub"})
            assert.are.equal(200, status)
            assert.is_true(exists("/b.epub.sdr"))
        end)
    end)

    describe("GET /api/files", function()
        it("honours hidden=0 and dirs_only=1 and reports safe_mode", function()
            write("/.hidden")
            write("/a.epub")
            lfs.mkdir(root .. "/Dir")
            local server = new_server()
            local status, body = get(server, "/api/files", {path = "/", hidden = "0"})
            assert.are.equal(200, status)
            assert.is_false(body.safe_mode)
            assert.are.equal(2, body.count)
            status, body = get(server, "/api/files", {path = "/", dirs_only = "1"})
            assert.are.equal(1, body.count)
            assert.are.equal("Dir", body.entries[1].name)
        end)
    end)

    describe("upload overwrite semantics", function()
        before_each(function()
            lfs.mkdir(root .. "/Up")
        end)

        it("uploads a new file", function()
            local server = new_server()
            local status, body = upload(server, "/Up", "new.epub", "DATA", {})
            assert.are.equal(200, status)
            assert.are.same({"new.epub"}, body.files)
            assert.are.equal("DATA", read("/Up/new.epub"))
        end)

        it("answers 409 for an existing file and keeps it", function()
            write("/Up/book.epub", "OLD")
            local server = new_server()
            local status, body = upload(server, "/Up", "book.epub", "NEW", {})
            assert.are.equal(409, status)
            assert.are.equal("exists", body.code)
            assert.are.equal("File already exists: book.epub", body.error)
            assert.are.equal("OLD", read("/Up/book.epub"))
        end)

        it("replaces an existing file with overwrite, leaving no .part behind", function()
            write("/Up/book.epub", "OLD")
            local server = new_server()
            local status = upload(server, "/Up", "book.epub", "NEW", {overwrite = true})
            assert.are.equal(200, status)
            assert.are.equal("NEW", read("/Up/book.epub"))
            assert.is_false(exists("/Up/book.epub.part"))
        end)

        it("keeps the original when an overwrite upload is cut short", function()
            write("/Up/book.epub", "OLD")
            local server = new_server()
            server._sent = {}
            -- Truncated body: no closing boundary, connection ends early.
            local body = multipart("book.epub", string.rep("N", 200000)):sub(1, 150000)
            server:_handleStreamingUpload(fake_client(body), #body + 1000,
                "multipart/form-data; boundary=" .. BOUNDARY, "/Up", {overwrite = true})
            local status = last_response(server)
            assert.are.equal(400, status)
            assert.are.equal("OLD", read("/Up/book.epub"))
            assert.is_false(exists("/Up/book.epub.part"))
        end)

        it("refuses a name taken by a folder", function()
            lfs.mkdir(root .. "/Up/Series")
            local server = new_server()
            local status, body = upload(server, "/Up", "Series", "X", {overwrite = true})
            assert.are.equal(409, status)
            assert.are.equal("is_dir", body.code)
        end)

        it("rejects traversal in the upload directory and strips it from file names", function()
            local server = new_server()
            local status = upload(server, "/../", "evil.epub", "X", {})
            assert.are.equal(400, status)
            status = upload(server, "/Up", "../../evil.epub", "X", {})
            assert.are.equal(200, status)
            assert.are.equal("X", read("/Up/evil.epub"))
        end)
    end)
end)
