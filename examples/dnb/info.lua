-- German National Library (Deutsche Nationalbibliothek) SRU metadata and cover add-on.
local marc21 = require("./marc21")

local SRU = "https://services.dnb.de/sru/dnb"
local COVER_BASE = "https://portal.dnb.de/opac/mvb/cover?isbn="
local PAGE_BASE = "https://d-nb.info/"

local function sru_url(cql)
  return SRU
    .. "?version=1.1&operation=searchRetrieve&recordSchema=MARC21-xml&maximumRecords=10&query="
    .. koona.url.encode(cql)
end

local function parse_sru_reply(r)
  if r.status == 200 then
    return marc21.parse_response(r.body)
  end
  if r.status == 0 then return nil, r.error or "unreachable" end
  if r.status == 404 then return nil, "not_found" end
  if r.status == 429 or r.status == 503 then return nil, "limited" end
  return nil, "refused"
end

local function ask_cql(cql)
  local r = koona.http.request{ url = sru_url(cql), timeout = 20 }
  return parse_sru_reply(r)
end

local function quote_cql(s)
  return '"' .. s:gsub('[\\"*?^]', " ") .. '"'
end

local function cover_for(isbns)
  for _, isbn in ipairs(isbns or {}) do
    if #isbn == 13 then
      return { url = COVER_BASE .. isbn }
    end
  end
  return nil
end

local function to_candidate(rec)
  local identifiers = {}
  if #rec.isbns > 0 then identifiers.isbn = rec.isbns end
  if rec.id then identifiers.dnb = { rec.id } end
  return {
    kind = "edition",
    title = rec.title,
    subtitle = rec.subtitle,
    language = rec.language or "de",
    authors = rec.authors,
    publisher = rec.publisher,
    published = rec.published,
    series = rec.series,
    description = rec.description,
    tags = #rec.tags > 0 and rec.tags or nil,
    identifiers = identifiers,
    cover = cover_for(rec.isbns),
    page = rec.id and (PAGE_BASE .. rec.id) or nil,
  }
end

local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function lookup_records(query)
  local isbns = type(query.isbns) == "table" and #query.isbns > 0 and query.isbns
    or (query.identifiers and query.identifiers.isbn) or {}
  if #isbns > 0 then
    local reqs = {}
    for i = 1, math.min(#isbns, 4) do
      reqs[i] = { url = sru_url("NUM=" .. isbns[i]), timeout = 20 }
    end
    local replies = #reqs == 1 and { koona.http.request(reqs[1]) } or koona.http.all(reqs)
    local rows, seen, err = {}, {}, nil
    for _, r in ipairs(replies) do
      local parsed, e = parse_sru_reply(r)
      if parsed then
        for _, rec in ipairs(parsed) do
          local key = rec.id or rec.title
          if not seen[key] then
            seen[key] = true
            rows[#rows + 1] = rec
          end
        end
      else
        err = err or e
      end
    end
    if #rows > 0 then return rows end
    if err and query.title == "" then return nil, err end
  end

  local title = trim(query.title or "")
  if title == "" then return {} end
  local author = query.authors and query.authors[1] and trim(query.authors[1]) or ""
  local cql = author ~= ""
    and ("tit=" .. quote_cql(title) .. " and per=" .. quote_cql(author))
    or ("tit=" .. quote_cql(title))
  local recs, err = ask_cql(cql)
  if recs and #recs > 0 then return recs end
  if author ~= "" then
    recs, err = ask_cql("tit=" .. quote_cql(title))
    if recs and #recs > 0 then return recs end
  end
  if not recs then return nil, err end
  return recs
end

local dnb = {}

function dnb.search(ctx, query)
  local recs, err = lookup_records(query)
  if not recs then return { error = err } end
  local rows = {}
  for _, rec in ipairs(recs) do
    rows[#rows + 1] = to_candidate(rec)
    if #rows == 10 then break end
  end
  return { rows = rows }
end

function dnb.covers(ctx, query)
  local recs, err = lookup_records(query)
  if not recs then return { error = err } end
  local rows, seen = {}, {}
  for _, rec in ipairs(recs) do
    local c = cover_for(rec.isbns)
    if c and not seen[c.url] then
      seen[c.url] = true
      rows[#rows + 1] = c
      if #rows == 20 then break end
    end
  end
  return { rows = rows }
end

return dnb
