-- Shanling Q2 over Wi-Fi: sends books to a Q2 running Q2 Pod through the page it serves while
-- Wi-Fi File Transfer is open on it (port 8888, no password).
--
-- Written from the behavior of that page's server (Q2 Pod, assets/web/q2cgi):
--   GET  /list?path=   -> [ { path, name, ctime, size }, ... ], a folder without `size`, and
--                         `size` as text; 404 for a folder that is not there
--   GET  /download?path= -> the file itself; 404 when there is no file of that name
--   POST /upload       -> a form: the field `path`, then the file. 200 when the book is on the
--                         card, 400 for a path or a name it does not take, 507 when the card
--                         is full, missing or lent to a computer over USB
--   Every path starts with /mnt/mmc, the card. 403 answers an address that is a name and not
--   numbers, and an upload whose Referer is not the page itself.
--
-- The Q2 makes the missing folders of an upload, and writes over a file of the same name
-- without asking, so `send` asks for a file of that name first.

local CARD = "/mnt/mmc"

local t = {}

-- A folder of the reader's setting ("/Books", or "/" for the top) as the Q2 spells it.
local function on_card(folder)
  if type(folder) ~= "string" or folder == "/" then return CARD end
  return CARD .. folder
end

-- The Q2 refuses any path component that starts with a dot (hidden folders such as .q2).
local function has_dot_part(folder)
  return type(folder) == "string" and ("/" .. folder .. "/"):find("/%.", 1, false) ~= nil
end

-- Why nothing came back: the host's own code ("unreachable", "timeout", ...).
local function trouble(r)
  return { error = type(r.error) == "string" and r.error or "unreachable" }
end

-- The Q2 answers only to its address in numbers.
local function forbidden(ctx)
  if ctx.base:match("^http://[%d%.]+:%d+$") then return { error = "refused" } end
  return { error = "use_numbers" }
end

-- What a folder holds, or nil and the answer to give. The Q2 looks at the files one by one, so a
-- folder of many hundreds may take longer than a call has (10 seconds): the request ends sooner,
-- and the script can still say so.
local function entries(ctx, folder, allow_missing)
  local r = koona.http.request{
    url = ctx.base .. "/list?path=" .. koona.url.encode(on_card(folder)),
    timeout = 8,
  }
  if r.status == 0 then return nil, trouble(r) end
  if r.status == 404 and allow_missing then return {} end
  if r.status == 403 then return nil, forbidden(ctx) end
  if r.status == 400 then return nil, { error = "folder" } end
  if r.status == 200 and type(r.body) == "string" then
    local ok, value = pcall(koona.json.decode, r.body)
    if ok and type(value) == "table" then return value end
  end
  return nil, { error = "refused" }
end

-- Whether the card holds a file of this name already, or nil and the answer to give. The Q2 is
-- asked for that one file, so the names are compared by its card, letter case included, just as an
-- upload would replace a file, and the size of the folder does not matter.
local function holds(ctx, folder, name)
  local path = on_card(folder) .. "/" .. name
  local r = koona.http.request{
    url = ctx.base .. "/download?path=" .. koona.url.encode(path),
    timeout = 8,
  }
  if r.status == 404 then return false end
  -- A book is mostly more than a reply may hold: it is there all the same.
  if r.status == 200 or r.error == "too_large" then return true end
  if r.status == 0 then return nil, trouble(r) end
  if r.status == 403 then return nil, forbidden(ctx) end
  if r.status == 400 then return nil, { error = has_dot_part(folder) and "folder" or "name" } end
  return nil, { error = "refused" }
end

function t.check(ctx)
  local found, answer = entries(ctx, "/", false)
  if not found then
    -- Something answers on the port, but not as the Q2 does.
    if answer.error == "refused" or answer.error == "folder" then
      return { error = "not_a_reader" }
    end
    return answer
  end
  local first = found[1]
  if first == nil then
    return { error = next(found) == nil and "no_card" or "not_a_reader" }
  end
  if type(first) ~= "table" or type(first.path) ~= "string"
      or first.path:sub(1, #CARD + 1) ~= CARD .. "/" then
    return { error = "not_a_reader" }
  end
  if has_dot_part(ctx.settings.folder) then
    return { error = "folder" }
  end
  return { name = "Shanling Q2" }
end

function t.list(ctx, folder)
  local found, answer = entries(ctx, folder, true)
  if not found then return answer end
  local rows = {}
  for _, f in ipairs(found) do
    local size = type(f) == "table" and tonumber(f.size)
    if size and math.isfinite(size) and size >= 0 and type(f.name) == "string" then
      rows[#rows + 1] = { name = f.name, size = size }
    end
  end
  return { rows = rows }
end

function t.send(ctx, item)
  local folder = ctx.settings.folder
  if has_dot_part(folder) then return { error = "folder" } end
  if not item.replace then
    local there, answer = holds(ctx, folder, item.name)
    if there == nil then return answer end
    if there then return { error = "exists" } end
  end

  local r = koona.http.upload{
    url = ctx.base .. "/upload",
    file = item.file, field = "files[]", filename = item.name,
    fields = { path = on_card(folder) },
    headers = { Referer = ctx.base .. "/" },
  }
  if r.status == 200 then
    return { path = (folder == "/" and "" or folder or "") .. "/" .. item.name }
  end
  if r.status == 0 then return trouble(r) end
  if r.status == 403 then return forbidden(ctx) end
  if r.status == 507 then return { error = "full" } end
  if r.status == 400 then return { error = "name" } end
  return { error = "refused" }
end

return t
