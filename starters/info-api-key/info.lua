-- Starter for an API v3 `book_info` add-on backed by a user-supplied API key and settings.
local M = {}

local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function endpoint(ctx)
  local region = ctx.settings and ctx.settings.region or "us"
  return "https://api.example.org/" .. region .. "/books"
end

function M.search(ctx, query)
  local key = koona.secret.get("api_key")
  if not key or key == "" then
    return { error = "missing_api_key" }
  end

  local reqs = {}
  local isbns = (query.identifiers and query.identifiers.isbn) or {}
  for i = 1, math.min(#isbns, 4) do
    reqs[#reqs + 1] = {
      url = endpoint(ctx) .. "?isbn=" .. koona.url.encode(isbns[i]),
      headers = { ["X-Api-Key"] = key },
      timeout = 15,
    }
  end
  if #reqs == 0 and query.title ~= "" then
    local q = trim(query.title)
    if query.authors[1] then
      q = q .. " " .. trim(query.authors[1])
    end
    reqs[1] = {
      url = endpoint(ctx) .. "?q=" .. koona.url.encode(q),
      headers = { ["X-Api-Key"] = key },
      timeout = 15,
    }
  end
  if #reqs == 0 then return { rows = {} } end

  local replies = #reqs == 1 and { koona.http.request(reqs[1]) } or koona.http.all(reqs)
  local rows = {}
  for _, r in ipairs(replies) do
    if r.status == 200 then
      local ok, data = pcall(koona.json.decode, r.body)
      if ok and type(data) == "table" and type(data.items) == "table" then
        for _, item in ipairs(data.items) do
          if type(item) == "table" and type(item.title) == "string" then
            rows[#rows + 1] = {
              kind = "edition",
              title = item.title,
              authors = item.authors or {},
              publisher = item.publisher,
              published = item.published,
              description = item.description,
              identifiers = item.identifiers or {},
            }
          end
        end
      end
    elseif r.status == 401 or r.status == 403 then
      return { error = "signed_out" }
    elseif r.status == 429 or r.status == 503 then
      return { error = "limited" }
    elseif r.status == 0 then
      return { error = r.error or "unreachable" }
    end
  end
  return { rows = rows }
end

return M
