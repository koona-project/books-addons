-- Starter for an HTML/scraping API v3 `book_info` add-on using `koona.html.select` and `require("./parser")`.
local parser = require("./parser")

local SITE = "https://catalog.example.org"
local M = {}

local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.search(ctx, query)
  local isbns = (query.identifiers and query.identifiers.isbn) or {}
  local term = isbns[1] or trim(query.title or "")
  if term == "" then return { rows = {} } end
  local r = koona.http.request{
    url = SITE .. "/search?q=" .. koona.url.encode(term),
    timeout = 15,
  }
  if r.status == 0 then return { error = r.error or "unreachable" } end
  if r.status == 429 or r.status == 503 then return { error = "limited" } end
  if r.status ~= 200 then return { error = "refused" } end
  local ok, rows = pcall(parser.parse_search, r.body)
  if not ok or type(rows) ~= "table" then return { error = "not_understood" } end
  return { rows = rows }
end

function M.details(ctx, cand)
  if type(cand.note) ~= "string" or cand.note:sub(1, #SITE + 1) ~= SITE .. "/" then
    return cand
  end
  local r = koona.http.request{ url = cand.note, timeout = 15 }
  if r.status ~= 200 then return cand end
  local ok, updated = pcall(parser.parse_detail, r.body, cand)
  if not ok or type(updated) ~= "table" then return cand end
  return updated
end

return M
