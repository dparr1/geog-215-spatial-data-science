-- Keep images inside the page in the PDF textbook.
--
-- Pandoc already shrinks an image with no size to fit the text width and
-- height (its \pandocbounded macro), but an image with a fixed size, such
-- as width="8in", is placed at exactly that size. Quarto gives every
-- mermaid diagram a fixed size in inches from the drawn diagram, and the
-- wide left-to-right flowcharts are wider than PrettyPDF's 14 cm text
-- column, so they ran off the right side of the page.
--
-- For LaTeX output only, this wraps every image that has a fixed width or
-- height (any unit except %) in \pandocbounded, so it keeps its size when it
-- fits and is scaled down, keeping its shape, when it doesn't. Percent widths
-- are already relative to the text width and are left alone. The HTML site
-- is not changed.
--
-- Runs after Quarto's own processing (at: post-render in _quarto.yml), when
-- mermaid diagrams have become ordinary images.

if not quarto.doc.is_format("latex") then
  return {}
end

local function fixed_size(value)
  return value ~= nil and value ~= "" and not value:match("%%%s*$")
end

return {
  Image = function(img)
    if fixed_size(img.attributes.width) or fixed_size(img.attributes.height) then
      return {
        pandoc.RawInline("latex", "\\pandocbounded{"),
        img,
        pandoc.RawInline("latex", "}"),
      }
    end
  end,
}
