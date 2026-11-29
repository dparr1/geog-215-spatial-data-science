--[[
Reading time filter.

Puts one line at the top of each numbered chapter page, under the title:
"About 35 minutes to read". The minutes come from reading-times.yml (at the
project root), which scripts/make-reading-times.py builds from the chapter
sources; that script explains the reading rates used.

Only pages listed in reading-times.yml get the line, so quiz pages, exercise
pages, unit pages and the course pages have none. HTML only: the PDF is left
unchanged.
]]

local TIMES_FILE = "reading-times.yml"

local function project_path(file)
  local dir = quarto.project and quarto.project.directory
  if dir == nil or dir == "" then
    -- Fallback: two levels up from this script (filters/reading-time/).
    dir = pandoc.path.directory(pandoc.path.directory(
      pandoc.path.directory(PANDOC_SCRIPT_FILE)))
  end
  return pandoc.path.join({ dir, file })
end

local function minutes_for(stem)
  local path = project_path(TIMES_FILE)
  local f = io.open(path, "r")
  if not f then
    quarto.log.warning("reading-time: could not open " .. path)
    return nil
  end
  local text = f:read("a")
  f:close()
  local meta = pandoc.read("---\n" .. text .. "\n---\n", "markdown").meta
  local value = meta[stem]
  if value == nil then return nil end
  return tonumber(pandoc.utils.stringify(value))
end

return {
  {
    Pandoc = function(doc)
      if not quarto.doc.is_format("html") then return nil end
      local stem = pandoc.path.split_extension(
        pandoc.path.filename(quarto.doc.input_file or ""))
      local minutes = minutes_for(stem)
      if minutes == nil then return nil end

      local html = string.format(
        '<p class="reading-time no-glossary" title="Estimated time to read '
          .. 'this page and run each live code box once. Not counted: the '
          .. 'quiz, the exercise, and Further reading.">'
          .. '<i class="bi bi-clock" aria-hidden="true"></i> '
          .. 'About %d minutes to read</p>', minutes)
      doc.blocks:insert(1, pandoc.RawBlock("html", html))
      return doc
    end,
  },
}
