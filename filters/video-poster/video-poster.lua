-- Poster images for the site's own videos.
--
-- Quarto's video shortcode has no poster option, so before a video plays the
-- player shows a blank (or black) box. For a video at .../videos/NAME.mp4 this
-- adds poster=".../videos/NAME.jpg" to the <video> tag, when that image exists
-- in videos/. The posters are stills of each video's title card (burned-in
-- caption bar painted out). Runs after Quarto has turned the shortcode into
-- HTML (at: post-quarto in _quarto.yml).

local function has_poster(name)
  local f = io.open("videos/" .. name .. ".jpg", "r")
  if f then f:close() return true end
  -- Quarto may run filters from the document's folder.
  local dir = quarto and quarto.project and quarto.project.directory
  if not dir then return false end
  f = io.open(dir .. "/videos/" .. name .. ".jpg", "r")
  if f then f:close() return true end
  return false
end

local function add_poster(text)
  if not text:find("<video", 1, true) or text:find("poster=", 1, true) then
    return nil
  end
  local changed = false
  local out = text:gsub("(<video[^>]-)(>%s*<source src=\"([^\"]-/videos/)([%w_-]+)%.mp4\")",
    function(tag, rest, base, name)
      if not has_poster(name) then return nil end
      changed = true
      return tag .. ' poster="' .. base .. name .. '.jpg"' .. rest
    end)
  if changed then return out end
  return nil
end

function RawBlock(el)
  if el.format ~= "html" then return nil end
  local t = add_poster(el.text)
  if t then el.text = t return el end
end

function RawInline(el)
  if el.format ~= "html" then return nil end
  local t = add_poster(el.text)
  if t then el.text = t return el end
end
