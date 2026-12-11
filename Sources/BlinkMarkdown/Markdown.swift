import Foundation
import cmark_gfm
import cmark_gfm_extensions

/// GitHub-flavoured markdown → HTML (tables, task lists, strikethrough, autolinks, footnotes).
package func renderMarkdown(_ markdown: String) -> String {
    cmark_gfm_core_extensions_ensure_registered()
    let options = CMARK_OPT_UNSAFE | CMARK_OPT_GITHUB_PRE_LANG | CMARK_OPT_FOOTNOTES
    guard let parser = cmark_parser_new(options) else { return "" }
    defer { cmark_parser_free(parser) }
    for name in ["table", "strikethrough", "autolink", "tasklist", "tagfilter"] {
        if let ext = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, ext) }
    }
    cmark_parser_feed(parser, markdown, markdown.utf8.count)
    guard let doc = cmark_parser_finish(parser) else { return "" }
    defer { cmark_node_free(doc) }
    guard let html = cmark_render_html(doc, options, cmark_parser_get_syntax_extensions(parser)) else { return "" }
    defer { free(html) }
    return String(cString: html)
}

package let markdownCSS = """
:root { color-scheme: light dark; }
body { font: 15px/1.55 -apple-system, sans-serif; max-width: 860px; margin: 0 auto; padding: 20px 28px 60px;
       color: #1f2328; word-wrap: break-word; }
h1, h2 { border-bottom: 1px solid #d1d9e0; padding-bottom: .3em; }
h1, h2, h3, h4 { margin: 1.4em 0 .6em; line-height: 1.25; }
a { color: #0969da; text-decoration: none; } a:hover { text-decoration: underline; }
code { font: 85% ui-monospace, Menlo, monospace; background: rgba(129,139,152,.15); padding: .2em .4em; border-radius: 6px; }
pre { background: #f6f8fa; padding: 14px 16px; border-radius: 6px; overflow: auto; line-height: 1.45; }
pre code { background: none; padding: 0; font-size: 85%; }
blockquote { margin: 0; padding: 0 1em; color: #59636e; border-left: .25em solid #d1d9e0; }
table { border-collapse: collapse; margin: 1em 0; display: block; overflow: auto; }
th, td { border: 1px solid #d1d9e0; padding: 6px 13px; } tr:nth-child(2n) { background: #f6f8fa; }
th { font-weight: 600; }
img { max-width: 100%; }
hr { border: 0; height: 1px; background: #d1d9e0; margin: 24px 0; }
li:has(> input[type=checkbox]) { list-style: none; } li > input[type=checkbox] { margin: 0 .4em 0 -1.4em; }
@media (prefers-color-scheme: dark) {
  body { color: #e6edf3; } a { color: #4493f8; }
  h1, h2, th, td, hr { border-color: #3d444d; } hr { background: #3d444d; }
  pre, tr:nth-child(2n) { background: #151b23; } blockquote { color: #9198a1; border-color: #3d444d; }
}
"""
