-- Package-local parser helper loaded via require("./parser").
local P = {}

local function trim(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" then return nil end
  return s
end

function P.parse_search(html)
  local rows = {}
  local cards = koona.html.select(html, "article.book-card")
  for _, card in ipairs(cards) do
    local inner = card.html_text or ""
    local title_el = koona.html.select(inner, "h2.title")[1]
    local title = title_el and trim(title_el.text)
    if title then
      local author_el = koona.html.select(inner, ".author")[1]
      local link_el = koona.html.select(inner, "a.details")[1]
      local pub_el = koona.html.select(inner, ".publisher")[1]
      local year_el = koona.html.select(inner, ".year")[1]
      local href = link_el and link_el.attrs and link_el.attrs.href
      local authors = {}
      if author_el and trim(author_el.text) then
        authors[1] = { name = trim(author_el.text), role = "author" }
      end
      local detail_url = nil
      if href then
        local ok, joined = pcall(koona.url.join, "https://catalog.example.org", href)
        if ok and type(joined) == "string" and joined:sub(1, 28) == "https://catalog.example.org/" then
          detail_url = joined
        end
      end
      rows[#rows + 1] = {
        kind = "edition",
        title = title,
        authors = authors,
        publisher = pub_el and trim(pub_el.text) or nil,
        published = year_el and trim(year_el.text) or nil,
        note = detail_url,
      }
      if #rows == 10 then break end
    end
  end
  return rows
end

function P.parse_detail(html, base)
  local out = {}
  for k, v in pairs(base) do out[k] = v end
  local desc_el = koona.html.select(html, ".synopsis, #description")[1]
  if desc_el and trim(desc_el.text) then
    out.description = trim(desc_el.text)
  end
  return out
end

return P
