-- Starter for an API v3 `book_info` add-on connecting to a user-configured server (`named_server`).
local M = {}

local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function base_url(ctx)
  local server = ctx.base and trim(ctx.base) or ""
  if server == "" then return nil end
  return server:gsub("/+$", "")
end

function M.search(ctx, query)
  local base = base_url(ctx)
  if not base then return { error = "not_set_up" } end

  local isbns = (query.identifiers and query.identifiers.isbn) or {}
  local term = isbns[1] or trim(query.title or "")
  if term == "" then return { rows = {} } end

  local headers = {}
  local token = koona.secret.get("api_key")
  if token and token ~= "" then
    headers["Authorization"] = "Bearer " .. token
  end

  local r = koona.http.request{
    url = base .. "/api/books?q=" .. koona.url.encode(term),
    headers = headers,
    timeout = 15,
  }
  if r.status == 0 then return { error = r.error or "unreachable" } end
  if r.status == 401 or r.status == 403 then return { error = "signed_out" } end
  if r.status == 429 or r.status == 503 then return { error = "limited" } end
  if r.status ~= 200 then return { error = "refused" } end

  local ok, data = pcall(koona.json.decode, r.body)
  if not ok or type(data) ~= "table" or type(data.books) ~= "table" then
    return { error = "not_understood" }
  end

  local rows = {}
  for _, item in ipairs(data.books) do
    if type(item) == "table" and type(item.title) == "string" then
      rows[#rows + 1] = {
        kind = "edition",
        title = item.title,
        subtitle = type(item.subtitle) == "string" and item.subtitle or nil,
        authors = type(item.authors) == "table" and item.authors or {},
        publisher = type(item.publisher) == "string" and item.publisher or nil,
        published = type(item.published) == "string" and item.published or nil,
        description = type(item.description) == "string" and item.description or nil,
        identifiers = type(item.identifiers) == "table" and item.identifiers or {},
      }
      if #rows == 10 then break end
    end
  end
  return { rows = rows }
end

return M
