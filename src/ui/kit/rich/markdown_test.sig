//! Tests for markdown.sig. Example numbers are those of the CommonMark 0.31.2
//! and GitHub Flavored Markdown 0.29 specifications.
const std = @import("std");
const md = @import("markdown.sig");
const html = @import("html.sig");
const t = std.testing;

const Small = md.Buffers(.{ .blocks = 4096, .lines = 8192, .spans = 16384, .links = 2048, .mask = 65536 });
var small: Small = .{};
var second: Small = .{};
var out_a: [1 << 20]u8 = undefined;

fn render(src: []const u8) ![]const u8 {
    var p = md.Parser.init(small.storage());
    try p.update(src, true);
    return html.write(p.doc(), &out_a);
}

fn stream(src: []const u8) ![]const u8 {
    var p = md.Parser.init(small.storage());
    try p.update(src, false);
    return html.write(p.doc(), &out_a);
}

const Case = struct { u32, []const u8, []const u8 };

const cases = [_]Case{
    // Tabs
    .{ 1, "\tfoo\tbaz\t\tbim\n", "<pre><code>foo\tbaz\t\tbim\n</code></pre>\n" },
    .{ 2, "  \tfoo\tbaz\t\tbim\n", "<pre><code>foo\tbaz\t\tbim\n</code></pre>\n" },
    .{ 4, "  - foo\n\n\tbar\n", "<ul>\n<li>\n<p>foo</p>\n<p>bar</p>\n</li>\n</ul>\n" },
    .{ 5, "- foo\n\n\t\tbar\n", "<ul>\n<li>\n<p>foo</p>\n<pre><code>  bar\n</code></pre>\n</li>\n</ul>\n" },
    .{ 6, ">\t\tfoo\n", "<blockquote>\n<pre><code>  foo\n</code></pre>\n</blockquote>\n" },
    .{ 7, "-\t\tfoo\n", "<ul>\n<li>\n<pre><code>  foo\n</code></pre>\n</li>\n</ul>\n" },
    .{ 8, "    foo\n\tbar\n", "<pre><code>foo\nbar\n</code></pre>\n" },
    .{ 9, " - foo\n   - bar\n\t - baz\n", "<ul>\n<li>foo\n<ul>\n<li>bar\n<ul>\n<li>baz</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n" },
    .{ 10, "#\tFoo\n", "<h1>Foo</h1>\n" },
    .{ 11, "*\t*\t*\t\n", "<hr />\n" },
    // Backslash escapes
    .{ 12, "\\!\\\"\\#\\$\\%\\&\\'\\*\\+\\,\\-\\.\\/\\:\\;\\<\\=\\>\\?\\@\\[\\\\\\]\\^\\_\\`\\{\\|\\}\\~\n", "<p>!&quot;#$%&amp;'*+,-./:;&lt;=&gt;?@[\\]^_`{|}~</p>\n" },
    .{ 13, "\\\t\\A\\a\\ \\3\\φ\\«\n", "<p>\\\t\\A\\a\\ \\3\\φ\\«</p>\n" },
    .{ 15, "\\\\*emphasis*\n", "<p>\\<em>emphasis</em></p>\n" },
    .{ 16, "foo\\\nbar\n", "<p>foo<br />\nbar</p>\n" },
    .{ 17, "`` \\[\\` ``\n", "<p><code>\\[\\`</code></p>\n" },
    .{ 18, "    \\[\\]\n", "<pre><code>\\[\\]\n</code></pre>\n" },
    .{ 22, "[foo](/bar\\* \"ti\\*tle\")\n", "<p><a href=\"/bar*\" title=\"ti*tle\">foo</a></p>\n" },
    .{ 23, "[foo]\n\n[foo]: /bar\\* \"ti\\*tle\"\n", "<p><a href=\"/bar*\" title=\"ti*tle\">foo</a></p>\n" },
    // Entities
    .{ 26, "&#35; &#1234; &#992; &#0;\n", "<p># Ӓ Ϡ \u{FFFD}</p>\n" },
    .{ 27, "&#X22; &#XD06; &#xcab;\n", "<p>&quot; ആ ಫ</p>\n" },
    .{ 28, "&nbsp &x; &#; &#x;\n&#87654321;\n&#abcdef0;\n&ThisIsNotDefined; &hi?;\n", "<p>&amp;nbsp &amp;x; &amp;#; &amp;#x;\n&amp;#87654321;\n&amp;#abcdef0;\n&amp;ThisIsNotDefined; &amp;hi?;</p>\n" },
    .{ 29, "&copy\n", "<p>&amp;copy</p>\n" },
    .{ 32, "[foo](/f&ouml;&ouml; \"f&ouml;&ouml;\")\n", "<p><a href=\"/f%C3%B6%C3%B6\" title=\"föö\">foo</a></p>\n" },
    .{ 35, "`f&ouml;&ouml;`\n", "<p><code>f&amp;ouml;&amp;ouml;</code></p>\n" },
    .{ 37, "&#42;foo&#42;\n*foo*\n", "<p>*foo*\n<em>foo</em></p>\n" },
    .{ 38, "&#42; foo\n\n* foo\n", "<p>* foo</p>\n<ul>\n<li>foo</li>\n</ul>\n" },
    // Precedence, rules
    .{ 42, "- `one\n- two`\n", "<ul>\n<li>`one</li>\n<li>two`</li>\n</ul>\n" },
    .{ 43, "***\n---\n___\n", "<hr />\n<hr />\n<hr />\n" },
    .{ 44, "+++\n", "<p>+++</p>\n" },
    .{ 46, "--\n**\n__\n", "<p>--\n**\n__</p>\n" },
    .{ 48, "    ***\n", "<pre><code>***\n</code></pre>\n" },
    .{ 49, "Foo\n    ***\n", "<p>Foo\n***</p>\n" },
    .{ 51, " - - -\n", "<hr />\n" },
    .{ 55, "_ _ _ _ a\n\na------\n\n---a---\n", "<p>_ _ _ _ a</p>\n<p>a------</p>\n<p>---a---</p>\n" },
    .{ 56, " *-*\n", "<p><em>-</em></p>\n" },
    .{ 57, "- foo\n***\n- bar\n", "<ul>\n<li>foo</li>\n</ul>\n<hr />\n<ul>\n<li>bar</li>\n</ul>\n" },
    .{ 58, "Foo\n***\nbar\n", "<p>Foo</p>\n<hr />\n<p>bar</p>\n" },
    .{ 59, "Foo\n---\nbar\n", "<h2>Foo</h2>\n<p>bar</p>\n" },
    .{ 60, "* Foo\n* * *\n* Bar\n", "<ul>\n<li>Foo</li>\n</ul>\n<hr />\n<ul>\n<li>Bar</li>\n</ul>\n" },
    .{ 61, "- Foo\n- * * *\n", "<ul>\n<li>Foo</li>\n<li>\n<hr />\n</li>\n</ul>\n" },
    // ATX headings
    .{ 62, "# foo\n## foo\n### foo\n#### foo\n##### foo\n###### foo\n", "<h1>foo</h1>\n<h2>foo</h2>\n<h3>foo</h3>\n<h4>foo</h4>\n<h5>foo</h5>\n<h6>foo</h6>\n" },
    .{ 63, "####### foo\n", "<p>####### foo</p>\n" },
    .{ 64, "#5 bolt\n\n#hashtag\n", "<p>#5 bolt</p>\n<p>#hashtag</p>\n" },
    .{ 65, "\\## foo\n", "<p>## foo</p>\n" },
    .{ 66, "# foo *bar* \\*baz\\*\n", "<h1>foo <em>bar</em> *baz*</h1>\n" },
    .{ 67, "#                  foo                     \n", "<h1>foo</h1>\n" },
    .{ 70, "foo\n    # bar\n", "<p>foo\n# bar</p>\n" },
    .{ 71, "## foo ##\n  ###   bar    ###\n", "<h2>foo</h2>\n<h3>bar</h3>\n" },
    .{ 74, "### foo ### b\n", "<h3>foo ### b</h3>\n" },
    .{ 75, "# foo#\n", "<h1>foo#</h1>\n" },
    .{ 76, "### foo \\###\n## foo #\\##\n# foo \\#\n", "<h3>foo ###</h3>\n<h2>foo ###</h2>\n<h1>foo #</h1>\n" },
    .{ 77, "****\n## foo\n****\n", "<hr />\n<h2>foo</h2>\n<hr />\n" },
    .{ 79, "## \n#\n### ###\n", "<h2></h2>\n<h1></h1>\n<h3></h3>\n" },
    // Setext headings
    .{ 80, "Foo *bar*\n=========\n\nFoo *bar*\n---------\n", "<h1>Foo <em>bar</em></h1>\n<h2>Foo <em>bar</em></h2>\n" },
    .{ 81, "Foo *bar\nbaz*\n====\n", "<h1>Foo <em>bar\nbaz</em></h1>\n" },
    .{ 87, "Foo\n    ---\n", "<p>Foo\n---</p>\n" },
    .{ 88, "Foo\n= =\n\nFoo\n--- -\n", "<p>Foo\n= =</p>\n<p>Foo</p>\n<hr />\n" },
    .{ 91, "`Foo\n----\n`\n\n<a title=\"a lot\n---\nof dashes\"/>\n", "<h2>`Foo</h2>\n<p>`</p>\n<h2>&lt;a title=&quot;a lot</h2>\n<p>of dashes&quot;/&gt;</p>\n" },
    .{ 92, "> Foo\n---\n", "<blockquote>\n<p>Foo</p>\n</blockquote>\n<hr />\n" },
    .{ 93, "> foo\nbar\n===\n", "<blockquote>\n<p>foo\nbar\n===</p>\n</blockquote>\n" },
    .{ 94, "- Foo\n---\n", "<ul>\n<li>Foo</li>\n</ul>\n<hr />\n" },
    .{ 95, "Foo\nBar\n---\n", "<h2>Foo\nBar</h2>\n" },
    .{ 97, "\n====\n", "<p>====</p>\n" },
    .{ 102, "\\> foo\n------\n", "<h2>&gt; foo</h2>\n" },
    // Indented code
    .{ 107, "    a simple\n      indented code block\n", "<pre><code>a simple\n  indented code block\n</code></pre>\n" },
    .{ 108, "  - foo\n\n    bar\n", "<ul>\n<li>\n<p>foo</p>\n<p>bar</p>\n</li>\n</ul>\n" },
    .{ 109, "1.  foo\n\n    - bar\n", "<ol>\n<li>\n<p>foo</p>\n<ul>\n<li>bar</li>\n</ul>\n</li>\n</ol>\n" },
    .{ 111, "    chunk1\n\n    chunk2\n  \n \n \n    chunk3\n", "<pre><code>chunk1\n\nchunk2\n\n\n\nchunk3\n</code></pre>\n" },
    .{ 112, "    chunk1\n      \n      chunk2\n", "<pre><code>chunk1\n  \n  chunk2\n</code></pre>\n" },
    .{ 113, "Foo\n    bar\n\n", "<p>Foo\nbar</p>\n" },
    .{ 115, "# Heading\n    foo\nHeading\n------\n    foo\n----\n", "<h1>Heading</h1>\n<pre><code>foo\n</code></pre>\n<h2>Heading</h2>\n<pre><code>foo\n</code></pre>\n<hr />\n" },
    .{ 117, "\n    \n    foo\n    \n\n", "<pre><code>foo\n</code></pre>\n" },
    // Fenced code
    .{ 119, "```\n<\n >\n```\n", "<pre><code>&lt;\n &gt;\n</code></pre>\n" },
    .{ 121, "``\nfoo\n``\n", "<p><code>foo</code></p>\n" },
    .{ 122, "```\naaa\n~~~\n```\n", "<pre><code>aaa\n~~~\n</code></pre>\n" },
    .{ 124, "````\naaa\n```\n``````\n", "<pre><code>aaa\n```\n</code></pre>\n" },
    .{ 126, "```\n", "<pre><code></code></pre>\n" },
    .{ 127, "`````\n\n```\naaa\n", "<pre><code>\n```\naaa\n</code></pre>\n" },
    .{ 128, "> ```\n> aaa\n\nbbb\n", "<blockquote>\n<pre><code>aaa\n</code></pre>\n</blockquote>\n<p>bbb</p>\n" },
    .{ 129, "```\n\n  \n```\n", "<pre><code>\n  \n</code></pre>\n" },
    .{ 131, " ```\n aaa\naaa\n```\n", "<pre><code>aaa\naaa\n</code></pre>\n" },
    .{ 133, "   ```\n   aaa\n    aaa\n  aaa\n   ```\n", "<pre><code>aaa\n aaa\naaa\n</code></pre>\n" },
    .{ 134, "    ```\n    aaa\n    ```\n", "<pre><code>```\naaa\n```\n</code></pre>\n" },
    .{ 137, "```\naaa\n    ```\n", "<pre><code>aaa\n    ```\n</code></pre>\n" },
    .{ 138, "``` ```\naaa\n", "<p><code> </code>\naaa</p>\n" },
    .{ 140, "foo\n```\nbar\n```\nbaz\n", "<p>foo</p>\n<pre><code>bar\n</code></pre>\n<p>baz</p>\n" },
    .{ 142, "```ruby\ndef foo(x)\n  return 3\nend\n```\n", "<pre><code class=\"language-ruby\">def foo(x)\n  return 3\nend\n</code></pre>\n" },
    .{ 143, "~~~~    ruby startline=3 $%@#$\ndef foo(x)\n~~~~~~~\n", "<pre><code class=\"language-ruby\">def foo(x)\n</code></pre>\n" },
    .{ 145, "``` aa ```\nfoo\n", "<p><code>aa</code>\nfoo</p>\n" },
    .{ 146, "~~~ aa ``` ~~~\nfoo\n~~~\n", "<pre><code class=\"language-aa\">foo\n</code></pre>\n" },
    .{ 147, "```\n``` aaa\n```\n", "<pre><code>``` aaa\n</code></pre>\n" },
    // HTML blocks: kept as text
    .{ 149, " <div>\n  *hello*\n\n*x*\n", "<pre> &lt;div&gt;\n  *hello*\n</pre>\n<p><em>x</em></p>\n" },
    .{ 169, "<script>\nalert(1)\n\n</script>\nokay\n", "<pre>&lt;script&gt;\nalert(1)\n\n&lt;/script&gt;\n</pre>\n<p>okay</p>\n" },
    .{ 185, "Foo\n<a href=\"bar\">\nbaz\n", "<p>Foo\n&lt;a href=&quot;bar&quot;&gt;\nbaz</p>\n" },
    // Link reference definitions
    .{ 192, "[foo]: /url \"title\"\n\n[foo]\n", "<p><a href=\"/url\" title=\"title\">foo</a></p>\n" },
    .{ 193, "   [foo]: \n      /url  \n           'the title'  \n\n[foo]\n", "<p><a href=\"/url\" title=\"the title\">foo</a></p>\n" },
    .{ 195, "[Foo bar]:\n<my url>\n'title'\n\n[Foo bar]\n", "<p><a href=\"my%20url\" title=\"title\">Foo bar</a></p>\n" },
    .{ 197, "[foo]: /url 'title\n\nwith blank line'\n\n[foo]\n", "<p>[foo]: /url 'title</p>\n<p>with blank line'</p>\n<p>[foo]</p>\n" },
    .{ 199, "[foo]:\n\n[foo]\n", "<p>[foo]:</p>\n<p>[foo]</p>\n" },
    .{ 200, "[foo]: <>\n\n[foo]\n", "<p><a href=\"\">foo</a></p>\n" },
    .{ 201, "[foo]: <bar>(baz)\n\n[foo]\n", "<p>[foo]: &lt;bar&gt;(baz)</p>\n<p>[foo]</p>\n" },
    .{ 203, "[foo]\n\n[foo]: url\n", "<p><a href=\"url\">foo</a></p>\n" },
    .{ 204, "[foo]\n\n[foo]: first\n[foo]: second\n", "<p><a href=\"first\">foo</a></p>\n" },
    .{ 205, "[FOO]: /url\n\n[Foo]\n", "<p><a href=\"/url\">Foo</a></p>\n" },
    .{ 206, "[ΑΓΩ]: /φου\n\n[αγω]\n", "<p><a href=\"/%CF%86%CE%BF%CF%85\">αγω</a></p>\n" },
    .{ 207, "[foo]: /url\n", "" },
    .{ 208, "[\nfoo\n]: /url\nbar\n", "<p>bar</p>\n" },
    .{ 209, "[foo]: /url \"title\" ok\n", "<p>[foo]: /url &quot;title&quot; ok</p>\n" },
    .{ 210, "[foo]: /url\n\"title\" ok\n", "<p>&quot;title&quot; ok</p>\n" },
    .{ 211, "    [foo]: /url \"title\"\n\n[foo]\n", "<pre><code>[foo]: /url &quot;title&quot;\n</code></pre>\n<p>[foo]</p>\n" },
    .{ 213, "Foo\n[bar]: /baz\n\n[bar]\n", "<p>Foo\n[bar]: /baz</p>\n<p>[bar]</p>\n" },
    .{ 214, "# [Foo]\n[foo]: /url\n> bar\n", "<h1><a href=\"/url\">Foo</a></h1>\n<blockquote>\n<p>bar</p>\n</blockquote>\n" },
    .{ 215, "[foo]: /url\nbar\n===\n[foo]\n", "<h1>bar</h1>\n<p><a href=\"/url\">foo</a></p>\n" },
    .{ 216, "[foo]: /url\n===\n[foo]\n", "<p>===\n<a href=\"/url\">foo</a></p>\n" },
    .{ 217, "[foo]: /foo-url \"foo\"\n[bar]: /bar-url\n  \"bar\"\n[baz]: /baz-url\n\n[foo],\n[bar],\n[baz]\n", "<p><a href=\"/foo-url\" title=\"foo\">foo</a>,\n<a href=\"/bar-url\" title=\"bar\">bar</a>,\n<a href=\"/baz-url\">baz</a></p>\n" },
    .{ 218, "[foo]\n\n> [foo]: /url\n", "<p><a href=\"/url\">foo</a></p>\n<blockquote>\n</blockquote>\n" },
    // Paragraphs
    .{ 219, "aaa\n\nbbb\n", "<p>aaa</p>\n<p>bbb</p>\n" },
    .{ 222, "  aaa\n bbb\n", "<p>aaa\nbbb</p>\n" },
    .{ 226, "aaa     \nbbb     \n", "<p>aaa<br />\nbbb</p>\n" },
    // Quotes
    .{ 228, "> # Foo\n> bar\n> baz\n", "<blockquote>\n<h1>Foo</h1>\n<p>bar\nbaz</p>\n</blockquote>\n" },
    .{ 229, "># Foo\n>bar\n> baz\n", "<blockquote>\n<h1>Foo</h1>\n<p>bar\nbaz</p>\n</blockquote>\n" },
    .{ 232, "> # Foo\n> bar\nbaz\n", "<blockquote>\n<h1>Foo</h1>\n<p>bar\nbaz</p>\n</blockquote>\n" },
    .{ 234, "> foo\n---\n", "<blockquote>\n<p>foo</p>\n</blockquote>\n<hr />\n" },
    .{ 235, "> - foo\n- bar\n", "<blockquote>\n<ul>\n<li>foo</li>\n</ul>\n</blockquote>\n<ul>\n<li>bar</li>\n</ul>\n" },
    .{ 236, ">     foo\n    bar\n", "<blockquote>\n<pre><code>foo\n</code></pre>\n</blockquote>\n<pre><code>bar\n</code></pre>\n" },
    .{ 237, "> ```\nfoo\n```\n", "<blockquote>\n<pre><code></code></pre>\n</blockquote>\n<p>foo</p>\n<pre><code></code></pre>\n" },
    .{ 238, "> foo\n    - bar\n", "<blockquote>\n<p>foo\n- bar</p>\n</blockquote>\n" },
    .{ 239, ">\n", "<blockquote>\n</blockquote>\n" },
    .{ 242, "> foo\n\n> bar\n", "<blockquote>\n<p>foo</p>\n</blockquote>\n<blockquote>\n<p>bar</p>\n</blockquote>\n" },
    .{ 244, "> foo\n>\n> bar\n", "<blockquote>\n<p>foo</p>\n<p>bar</p>\n</blockquote>\n" },
    .{ 250, "> > > foo\nbar\n", "<blockquote>\n<blockquote>\n<blockquote>\n<p>foo\nbar</p>\n</blockquote>\n</blockquote>\n</blockquote>\n" },
    .{ 252, ">     code\n\n>    not code\n", "<blockquote>\n<pre><code>code\n</code></pre>\n</blockquote>\n<blockquote>\n<p>not code</p>\n</blockquote>\n" },
    // List items
    .{ 254, "1.  A paragraph\n    with two lines.\n\n        indented code\n\n    > A block quote.\n", "<ol>\n<li>\n<p>A paragraph\nwith two lines.</p>\n<pre><code>indented code\n</code></pre>\n<blockquote>\n<p>A block quote.</p>\n</blockquote>\n</li>\n</ol>\n" },
    .{ 255, "- one\n\n two\n", "<ul>\n<li>one</li>\n</ul>\n<p>two</p>\n" },
    .{ 257, " -    one\n\n     two\n", "<ul>\n<li>one</li>\n</ul>\n<pre><code> two\n</code></pre>\n" },
    .{ 259, "   > > 1.  one\n>>\n>>     two\n", "<blockquote>\n<blockquote>\n<ol>\n<li>\n<p>one</p>\n<p>two</p>\n</li>\n</ol>\n</blockquote>\n</blockquote>\n" },
    .{ 261, "-one\n\n2.two\n", "<p>-one</p>\n<p>2.two</p>\n" },
    .{ 262, "- foo\n\n\n  bar\n", "<ul>\n<li>\n<p>foo</p>\n<p>bar</p>\n</li>\n</ul>\n" },
    .{ 263, "1.  foo\n\n    ```\n    bar\n    ```\n\n    baz\n\n    > bam\n", "<ol>\n<li>\n<p>foo</p>\n<pre><code>bar\n</code></pre>\n<p>baz</p>\n<blockquote>\n<p>bam</p>\n</blockquote>\n</li>\n</ol>\n" },
    .{ 265, "123456789. ok\n", "<ol start=\"123456789\">\n<li>ok</li>\n</ol>\n" },
    .{ 266, "1234567890. not ok\n", "<p>1234567890. not ok</p>\n" },
    .{ 267, "0. ok\n", "<ol start=\"0\">\n<li>ok</li>\n</ol>\n" },
    .{ 269, "-1. not ok\n", "<p>-1. not ok</p>\n" },
    .{ 270, "- foo\n\n      bar\n", "<ul>\n<li>\n<p>foo</p>\n<pre><code>bar\n</code></pre>\n</li>\n</ul>\n" },
    .{ 273, "1.     indented code\n\n   paragraph\n\n       more code\n", "<ol>\n<li>\n<pre><code>indented code\n</code></pre>\n<p>paragraph</p>\n<pre><code>more code\n</code></pre>\n</li>\n</ol>\n" },
    .{ 276, "-    foo\n\n  bar\n", "<ul>\n<li>foo</li>\n</ul>\n<p>bar</p>\n" },
    .{ 278, "-\n  foo\n-\n  ```\n  bar\n  ```\n-\n      baz\n", "<ul>\n<li>foo</li>\n<li>\n<pre><code>bar\n</code></pre>\n</li>\n<li>\n<pre><code>baz\n</code></pre>\n</li>\n</ul>\n" },
    .{ 280, "-\n\n  foo\n", "<ul>\n<li></li>\n</ul>\n<p>foo</p>\n" },
    .{ 281, "- foo\n-\n- bar\n", "<ul>\n<li>foo</li>\n<li></li>\n<li>bar</li>\n</ul>\n" },
    .{ 283, "1. foo\n2.\n3. bar\n", "<ol>\n<li>foo</li>\n<li></li>\n<li>bar</li>\n</ol>\n" },
    .{ 285, "foo\n*\n\nfoo\n1.\n", "<p>foo\n*</p>\n<p>foo\n1.</p>\n" },
    .{ 290, "  1.  A paragraph\nwith two lines.\n\n          indented code\n", "<ol>\n<li>\n<p>A paragraph\nwith two lines.</p>\n<pre><code>indented code\n</code></pre>\n</li>\n</ol>\n" },
    .{ 292, "> 1. > Blockquote\ncontinued here.\n", "<blockquote>\n<ol>\n<li>\n<blockquote>\n<p>Blockquote\ncontinued here.</p>\n</blockquote>\n</li>\n</ol>\n</blockquote>\n" },
    .{ 294, "- foo\n  - bar\n    - baz\n      - boo\n", "<ul>\n<li>foo\n<ul>\n<li>bar\n<ul>\n<li>baz\n<ul>\n<li>boo</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n" },
    .{ 295, "- foo\n - bar\n  - baz\n   - boo\n", "<ul>\n<li>foo</li>\n<li>bar</li>\n<li>baz</li>\n<li>boo</li>\n</ul>\n" },
    .{ 296, "10) foo\n    - bar\n", "<ol start=\"10\">\n<li>foo\n<ul>\n<li>bar</li>\n</ul>\n</li>\n</ol>\n" },
    .{ 297, "10) foo\n   - bar\n", "<ol start=\"10\">\n<li>foo</li>\n</ol>\n<ul>\n<li>bar</li>\n</ul>\n" },
    .{ 298, "- - foo\n", "<ul>\n<li>\n<ul>\n<li>foo</li>\n</ul>\n</li>\n</ul>\n" },
    .{ 299, "1. - 2. foo\n", "<ol>\n<li>\n<ul>\n<li>\n<ol start=\"2\">\n<li>foo</li>\n</ol>\n</li>\n</ul>\n</li>\n</ol>\n" },
    .{ 300, "- # Foo\n- Bar\n  ---\n  baz\n", "<ul>\n<li>\n<h1>Foo</h1>\n</li>\n<li>\n<h2>Bar</h2>\nbaz</li>\n</ul>\n" },
    // Lists
    .{ 301, "- foo\n- bar\n+ baz\n", "<ul>\n<li>foo</li>\n<li>bar</li>\n</ul>\n<ul>\n<li>baz</li>\n</ul>\n" },
    .{ 302, "1. foo\n2. bar\n3) baz\n", "<ol>\n<li>foo</li>\n<li>bar</li>\n</ol>\n<ol start=\"3\">\n<li>baz</li>\n</ol>\n" },
    .{ 303, "Foo\n- bar\n- baz\n", "<p>Foo</p>\n<ul>\n<li>bar</li>\n<li>baz</li>\n</ul>\n" },
    .{ 304, "The number of windows in my house is\n14.  The number of doors is 6.\n", "<p>The number of windows in my house is\n14.  The number of doors is 6.</p>\n" },
    .{ 306, "- foo\n\n- bar\n\n\n- baz\n", "<ul>\n<li>\n<p>foo</p>\n</li>\n<li>\n<p>bar</p>\n</li>\n<li>\n<p>baz</p>\n</li>\n</ul>\n" },
    .{ 307, "- foo\n  - bar\n    - baz\n\n\n      bim\n", "<ul>\n<li>foo\n<ul>\n<li>bar\n<ul>\n<li>\n<p>baz</p>\n<p>bim</p>\n</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n" },
    .{ 310, "- a\n - b\n  - c\n   - d\n  - e\n - f\n- g\n", "<ul>\n<li>a</li>\n<li>b</li>\n<li>c</li>\n<li>d</li>\n<li>e</li>\n<li>f</li>\n<li>g</li>\n</ul>\n" },
    .{ 312, "- a\n - b\n  - c\n   - d\n    - e\n", "<ul>\n<li>a</li>\n<li>b</li>\n<li>c</li>\n<li>d\n- e</li>\n</ul>\n" },
    .{ 314, "- a\n- b\n\n- c\n", "<ul>\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n<li>\n<p>c</p>\n</li>\n</ul>\n" },
    .{ 315, "* a\n*\n\n* c\n", "<ul>\n<li>\n<p>a</p>\n</li>\n<li></li>\n<li>\n<p>c</p>\n</li>\n</ul>\n" },
    .{ 317, "- a\n- b\n\n  [ref]: /url\n- d\n", "<ul>\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n<li>\n<p>d</p>\n</li>\n</ul>\n" },
    .{ 318, "- a\n- ```\n  b\n\n\n  ```\n- c\n", "<ul>\n<li>a</li>\n<li>\n<pre><code>b\n\n\n</code></pre>\n</li>\n<li>c</li>\n</ul>\n" },
    .{ 319, "- a\n  - b\n\n    c\n- d\n", "<ul>\n<li>a\n<ul>\n<li>\n<p>b</p>\n<p>c</p>\n</li>\n</ul>\n</li>\n<li>d</li>\n</ul>\n" },
    .{ 320, "* a\n  > b\n  >\n* c\n", "<ul>\n<li>a\n<blockquote>\n<p>b</p>\n</blockquote>\n</li>\n<li>c</li>\n</ul>\n" },
    .{ 321, "- a\n  > b\n  ```\n  c\n  ```\n- d\n", "<ul>\n<li>a\n<blockquote>\n<p>b</p>\n</blockquote>\n<pre><code>c\n</code></pre>\n</li>\n<li>d</li>\n</ul>\n" },
    .{ 324, "1. ```\n   foo\n   ```\n\n   bar\n", "<ol>\n<li>\n<pre><code>foo\n</code></pre>\n<p>bar</p>\n</li>\n</ol>\n" },
    .{ 325, "* foo\n  * bar\n\n  baz\n", "<ul>\n<li>\n<p>foo</p>\n<ul>\n<li>bar</li>\n</ul>\n<p>baz</p>\n</li>\n</ul>\n" },
    // Code spans
    .{ 328, "`foo`\n", "<p><code>foo</code></p>\n" },
    .{ 329, "`` foo ` bar ``\n", "<p><code>foo ` bar</code></p>\n" },
    .{ 331, "`  ``  `\n", "<p><code> `` </code></p>\n" },
    .{ 334, "` `\n`  `\n", "<p><code> </code>\n<code>  </code></p>\n" },
    .{ 335, "``\nfoo\nbar  \nbaz\n``\n", "<p><code>foo bar   baz</code></p>\n" },
    .{ 338, "`foo\\`bar`\n", "<p><code>foo\\</code>bar`</p>\n" },
    .{ 341, "*foo`*`\n", "<p>*foo<code>*</code></p>\n" },
    .{ 342, "[not a `link](/foo`)\n", "<p>[not a <code>link](/foo</code>)</p>\n" },
    .{ 347, "```foo``\n", "<p>```foo``</p>\n" },
    .{ 349, "`foo``bar``\n", "<p>`foo<code>bar</code></p>\n" },
    // Emphasis
    .{ 350, "*foo bar*\n", "<p><em>foo bar</em></p>\n" },
    .{ 351, "a * foo bar*\n", "<p>a * foo bar*</p>\n" },
    .{ 352, "a*\"foo\"*\n", "<p>a*&quot;foo&quot;*</p>\n" },
    .{ 353, "* a *\n", "<ul>\n<li>a *</li>\n</ul>\n" },
    .{ 355, "foo*bar*\n", "<p>foo<em>bar</em></p>\n" },
    .{ 360, "foo_bar_\n", "<p>foo_bar_</p>\n" },
    .{ 362, "пристаням_стремятся_\n", "<p>пристаням_стремятся_</p>\n" },
    .{ 363, "aa_\"bb\"_cc\n", "<p>aa_&quot;bb&quot;_cc</p>\n" },
    .{ 364, "foo-_(bar)_\n", "<p>foo-<em>(bar)</em></p>\n" },
    .{ 368, "*(*foo)\n", "<p>*(*foo)</p>\n" },
    .{ 370, "*foo*bar\n", "<p><em>foo</em>bar</p>\n" },
    .{ 374, "_foo_bar\n", "<p>_foo_bar</p>\n" },
    .{ 376, "_foo_bar_baz_\n", "<p><em>foo_bar_baz</em></p>\n" },
    .{ 378, "**foo bar**\n", "<p><strong>foo bar</strong></p>\n" },
    .{ 379, "** foo bar**\n", "<p>** foo bar**</p>\n" },
    .{ 380, "a**\"foo\"**\n", "<p>a**&quot;foo&quot;**</p>\n" },
    .{ 381, "foo**bar**\n", "<p>foo<strong>bar</strong></p>\n" },
    .{ 394, "**foo \"*bar*\" foo**\n", "<p><strong>foo &quot;<em>bar</em>&quot; foo</strong></p>\n" },
    .{ 402, "__foo__bar__baz__\n", "<p><strong>foo__bar__baz</strong></p>\n" },
    .{ 404, "*foo [bar](/url)*\n", "<p><em>foo <a href=\"/url\">bar</a></em></p>\n" },
    .{ 405, "*foo\nbar*\n", "<p><em>foo\nbar</em></p>\n" },
    .{ 410, "*foo **bar** baz*\n", "<p><em>foo <strong>bar</strong> baz</em></p>\n" },
    .{ 411, "*foo**bar**baz*\n", "<p><em>foo<strong>bar</strong>baz</em></p>\n" },
    .{ 412, "*foo**bar*\n", "<p><em>foo**bar</em></p>\n" },
    .{ 413, "***foo** bar*\n", "<p><em><strong>foo</strong> bar</em></p>\n" },
    .{ 414, "*foo **bar***\n", "<p><em>foo <strong>bar</strong></em></p>\n" },
    .{ 416, "foo***bar***baz\n", "<p>foo<em><strong>bar</strong></em>baz</p>\n" },
    .{ 417, "foo******bar*********baz\n", "<p>foo<strong>bar</strong>***baz</p>\n" },
    .{ 420, "** is not an empty emphasis\n", "<p>** is not an empty emphasis</p>\n" },
    .{ 427, "**foo*bar*baz**\n", "<p><strong>foo<em>bar</em>baz</strong></p>\n" },
    .{ 428, "***foo* bar**\n", "<p><strong><em>foo</em> bar</strong></p>\n" },
    .{ 434, "foo ***\n", "<p>foo ***</p>\n" },
    .{ 435, "foo *\\**\n", "<p>foo <em>*</em></p>\n" },
    .{ 436, "foo *_*\n", "<p>foo <em>_</em></p>\n" },
    .{ 440, "**foo*\n", "<p>*<em>foo</em></p>\n" },
    .{ 441, "*foo**\n", "<p><em>foo</em>*</p>\n" },
    .{ 444, "****foo*\n", "<p>***<em>foo</em></p>\n" },
    .{ 461, "***foo***\n", "<p><em><strong>foo</strong></em></p>\n" },
    .{ 463, "*foo _bar* baz_\n", "<p><em>foo _bar</em> baz_</p>\n" },
    .{ 465, "**foo **bar baz**\n", "<p>**foo <strong>bar baz</strong></p>\n" },
    .{ 466, "*foo *bar baz*\n", "<p>*foo <em>bar baz</em></p>\n" },
    .{ 467, "*[bar*](/url)\n", "<p>*<a href=\"/url\">bar*</a></p>\n" },
    .{ 472, "*a `*`*\n", "<p><em>a <code>*</code></em></p>\n" },
    .{ 474, "**a<https://foo.bar/?q=**>\n", "<p>**a<a href=\"https://foo.bar/?q=**\">https://foo.bar/?q=**</a></p>\n" },
    // Links
    .{ 482, "[link](/uri \"title\")\n", "<p><a href=\"/uri\" title=\"title\">link</a></p>\n" },
    .{ 484, "[](./target.md)\n", "" },
    .{ 485, "[link]()\n", "<p><a href=\"\">link</a></p>\n" },
    .{ 488, "[link](/my uri)\n", "<p>[link](/my uri)</p>\n" },
    .{ 489, "[link](</my uri>)\n", "<p><a href=\"/my%20uri\">link</a></p>\n" },
    .{ 490, "[link](foo\nbar)\n", "<p>[link](foo\nbar)</p>\n" },
    .{ 492, "[a](<b)c>)\n", "<p><a href=\"b)c\">a</a></p>\n" },
    .{ 493, "[link](<foo\\>)\n", "<p>[link](&lt;foo&gt;)</p>\n" },
    .{ 495, "[link](\\(foo\\))\n", "<p><a href=\"(foo)\">link</a></p>\n" },
    .{ 496, "[link](foo(and(bar)))\n", "<p><a href=\"foo(and(bar))\">link</a></p>\n" },
    .{ 497, "[link](foo(and(bar))\n", "<p>[link](foo(and(bar))</p>\n" },
    .{ 502, "[link](foo\\bar)\n", "<p><a href=\"foo%5Cbar\">link</a></p>\n" },
    .{ 503, "[link](foo%20b&auml;)\n", "<p><a href=\"foo%20b%C3%A4\">link</a></p>\n" },
    .{ 505, "[link](/url \"title\")\n[link](/url 'title')\n[link](/url (title))\n", "<p><a href=\"/url\" title=\"title\">link</a>\n<a href=\"/url\" title=\"title\">link</a>\n<a href=\"/url\" title=\"title\">link</a></p>\n" },
    .{ 508, "[link](/url \"title \"and\" title\")\n", "<p>[link](/url &quot;title &quot;and&quot; title&quot;)</p>\n" },
    .{ 510, "[link](   /uri\n  \"title\"  )\n", "<p><a href=\"/uri\" title=\"title\">link</a></p>\n" },
    .{ 511, "[link] (/uri)\n", "<p>[link] (/uri)</p>\n" },
    .{ 512, "[link [foo [bar]]](/uri)\n", "<p><a href=\"/uri\">link [foo [bar]]</a></p>\n" },
    .{ 513, "[link] bar](/uri)\n", "<p>[link] bar](/uri)</p>\n" },
    .{ 514, "[link [bar](/uri)\n", "<p>[link <a href=\"/uri\">bar</a></p>\n" },
    .{ 518, "[foo [bar](/uri)](/uri)\n", "<p>[foo <a href=\"/uri\">bar</a>](/uri)</p>\n" },
    .{ 519, "[foo *[bar [baz](/uri)](/uri)*](/uri)\n", "<p>[foo <em>[bar <a href=\"/uri\">baz</a>](/uri)</em>](/uri)</p>\n" },
    .{ 521, "*[foo*](/uri)\n", "<p>*<a href=\"/uri\">foo*</a></p>\n" },
    .{ 522, "[foo *bar](baz*)\n", "<p><a href=\"baz*\">foo *bar</a></p>\n" },
    .{ 523, "*foo [bar* baz]\n", "<p><em>foo [bar</em> baz]</p>\n" },
    .{ 527, "[foo][bar]\n\n[bar]: /url \"title\"\n", "<p><a href=\"/url\" title=\"title\">foo</a></p>\n" },
    .{ 536, "[foo<https://example.com/?search=][ref]>\n\n[ref]: /uri\n", "<p>[foo<a href=\"https://example.com/?search=%5D%5Bref%5D\">https://example.com/?search=][ref]</a></p>\n" },
    .{ 537, "[foo][BaR]\n\n[bar]: /url \"title\"\n", "<p><a href=\"/url\" title=\"title\">foo</a></p>\n" },
    .{ 540, "[foo] [bar]\n\n[bar]: /url \"title\"\n", "<p>[foo] <a href=\"/url\" title=\"title\">bar</a></p>\n" },
    .{ 543, "[bar][foo\\!]\n\n[foo!]: /url\n", "<p>[bar][foo!]</p>\n" },
    .{ 545, "[foo][ref[]\n\n[ref[]: /uri\n", "<p>[foo][ref[]</p>\n<p>[ref[]: /uri</p>\n" },
    .{ 549, "[bar\\\\]: /uri\n\n[bar\\\\]\n", "<p><a href=\"/uri\">bar\\</a></p>\n" },
    .{ 550, "[]\n\n[]: /uri\n", "<p>[]</p>\n<p>[]: /uri</p>\n" },
    .{ 552, "[foo][]\n\n[foo]: /url \"title\"\n", "<p><a href=\"/url\" title=\"title\">foo</a></p>\n" },
    .{ 558, "[[*foo* bar]]\n\n[*foo* bar]: /url \"title\"\n", "<p>[<a href=\"/url\" title=\"title\"><em>foo</em> bar</a>]</p>\n" },
    .{ 564, "[foo](not a link)\n\n[foo]: /url1\n", "<p><a href=\"/url1\">foo</a>(not a link)</p>\n" },
    .{ 565, "[foo][bar][baz]\n\n[baz]: /url\n", "<p>[foo]<a href=\"/url\">bar</a></p>\n" },
    .{ 566, "[foo][bar][baz]\n\n[baz]: /url1\n[bar]: /url2\n", "<p><a href=\"/url2\">foo</a><a href=\"/url1\">baz</a></p>\n" },
    // Images
    .{ 572, "![foo](/url \"title\")\n", "<p><img src=\"/url\" alt=\"foo\" title=\"title\" /></p>\n" },
    .{ 578, "My ![foo bar](/path/to/train.jpg  \"title\"   )\n", "<p>My <img src=\"/path/to/train.jpg\" alt=\"foo bar\" title=\"title\" /></p>\n" },
    .{ 581, "![foo][bar]\n\n[bar]: /url\n", "<p><img src=\"/url\" alt=\"foo\" /></p>\n" },
    .{ 592, "!\\[foo]\n\n[foo]: /url \"title\"\n", "<p>![foo]</p>\n" },
    .{ 517, "[![moon](moon.jpg)](/uri)\n", "<p><a href=\"/uri\"><img src=\"moon.jpg\" alt=\"moon\" /></a></p>\n" },
    // Autolinks
    .{ 594, "<http://foo.bar.baz>\n", "<p><a href=\"http://foo.bar.baz\">http://foo.bar.baz</a></p>\n" },
    .{ 597, "<MAILTO:FOO@BAR.BAZ>\n", "<p><a href=\"MAILTO:FOO@BAR.BAZ\">MAILTO:FOO@BAR.BAZ</a></p>\n" },
    .{ 602, "<https://foo.bar/baz bim>\n", "<p>&lt;https://foo.bar/baz bim&gt;</p>\n" },
    .{ 604, "<foo@bar.example.com>\n", "<p><a href=\"mailto:foo@bar.example.com\">foo@bar.example.com</a></p>\n" },
    .{ 607, "<>\n", "<p>&lt;&gt;</p>\n" },
    .{ 609, "<m:abc>\n", "<p>&lt;m:abc&gt;</p>\n" },
    // Breaks
    .{ 633, "foo  \nbaz\n", "<p>foo<br />\nbaz</p>\n" },
    .{ 636, "foo  \n     bar\n", "<p>foo<br />\nbar</p>\n" },
    .{ 638, "*foo  \nbar*\n", "<p><em>foo<br />\nbar</em></p>\n" },
    .{ 641, "`code \\\nspan`\n", "<p><code>code \\ span</code></p>\n" },
    .{ 644, "foo\\\n", "<p>foo\\</p>\n" },
    .{ 645, "foo  \n", "<p>foo</p>\n" },
    .{ 647, "### foo  \n", "<h3>foo</h3>\n" },
    .{ 648, "foo\nbaz\n", "<p>foo\nbaz</p>\n" },
    .{ 652, "Multiple     spaces\n", "<p>Multiple     spaces</p>\n" },
};

const gfm = [_]Case{
    .{ 198, "| foo | bar |\n| --- | --- |\n| baz | bim |\n", "<table>\n<thead>\n<tr>\n<th>foo</th>\n<th>bar</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>baz</td>\n<td>bim</td>\n</tr>\n</tbody>\n</table>\n" },
    .{ 199, "| abc | defghi |\n:-: | -----------:\nbar | baz\n", "<table>\n<thead>\n<tr>\n<th align=\"center\">abc</th>\n<th align=\"right\">defghi</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td align=\"center\">bar</td>\n<td align=\"right\">baz</td>\n</tr>\n</tbody>\n</table>\n" },
    .{ 200, "| f\\|oo  |\n| ------ |\n| b `\\|` az |\n| b **\\|** im |\n", "<table>\n<thead>\n<tr>\n<th>f|oo</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>b <code>|</code> az</td>\n</tr>\n<tr>\n<td>b <strong>|</strong> im</td>\n</tr>\n</tbody>\n</table>\n" },
    .{ 201, "| abc | def |\n| --- | --- |\n| bar | baz |\n> bar\n", "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n<blockquote>\n<p>bar</p>\n</blockquote>\n" },
    .{ 203, "| abc | def |\n| --- |\n| bar |\n", "<p>| abc | def |\n| --- |\n| bar |</p>\n" },
    .{ 204, "| abc | def |\n| --- | --- |\n| bar |\n| bar | baz | boo |\n", "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n</tr>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n" },
    .{ 205, "| abc | def |\n| --- | --- |\n", "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n</table>\n" },
    .{ 279, "- [ ] foo\n- [x] bar\n", "<ul>\n<li><input disabled=\"\" type=\"checkbox\"> foo</li>\n<li><input checked=\"\" disabled=\"\" type=\"checkbox\"> bar</li>\n</ul>\n" },
    .{ 491, "~~Hi~~ Hello, ~there~ world!\n", "<p><del>Hi</del> Hello, <del>there</del> world!</p>\n" },
    .{ 492, "This ~~has a\n\nnew paragraph~~.\n", "<p>This ~~has a</p>\n<p>new paragraph~~.</p>\n" },
    .{ 493, "This will ~~~not~~~ strike.\n", "<p>This will ~~~not~~~ strike.</p>\n" },
    .{ 622, "www.commonmark.org\n", "<p><a href=\"http://www.commonmark.org\">www.commonmark.org</a></p>\n" },
    .{ 624, "Visit www.commonmark.org.\n\nVisit www.commonmark.org/a.b.\n", "<p>Visit <a href=\"http://www.commonmark.org\">www.commonmark.org</a>.</p>\n<p>Visit <a href=\"http://www.commonmark.org/a.b\">www.commonmark.org/a.b</a>.</p>\n" },
    .{ 625, "www.google.com/search?q=Markup+(business)\n\nwww.google.com/search?q=Markup+(business)))\n\n(www.google.com/search?q=Markup+(business))\n", "<p><a href=\"http://www.google.com/search?q=Markup+(business)\">www.google.com/search?q=Markup+(business)</a></p>\n<p><a href=\"http://www.google.com/search?q=Markup+(business)\">www.google.com/search?q=Markup+(business)</a>))</p>\n<p>(<a href=\"http://www.google.com/search?q=Markup+(business)\">www.google.com/search?q=Markup+(business)</a>)</p>\n" },
    .{ 627, "www.google.com/search?q=commonmark&hl=en\n\nwww.google.com/search?q=commonmark&hl;\n", "<p><a href=\"http://www.google.com/search?q=commonmark&amp;hl=en\">www.google.com/search?q=commonmark&amp;hl=en</a></p>\n<p><a href=\"http://www.google.com/search?q=commonmark\">www.google.com/search?q=commonmark</a>&amp;hl;</p>\n" },
    .{ 628, "www.commonmark.org/he<lp\n", "<p><a href=\"http://www.commonmark.org/he\">www.commonmark.org/he</a>&lt;lp</p>\n" },
    .{ 629, "http://commonmark.org\n\n(Visit https://encrypted.google.com/search?q=Markup+(business))\n", "<p><a href=\"http://commonmark.org\">http://commonmark.org</a></p>\n<p>(Visit <a href=\"https://encrypted.google.com/search?q=Markup+(business)\">https://encrypted.google.com/search?q=Markup+(business)</a>)</p>\n" },
    .{ 630, "foo@bar.baz\n", "<p><a href=\"mailto:foo@bar.baz\">foo@bar.baz</a></p>\n" },
    .{ 631, "hello@mail+xyz.example isn't valid, but hello+xyz@mail.example is.\n", "<p>hello@mail+xyz.example isn't valid, but <a href=\"mailto:hello+xyz@mail.example\">hello+xyz@mail.example</a> is.</p>\n" },
    .{ 632, "a.b-c_d@a.b\n\na.b-c_d@a.b.\n\na.b-c_d@a.b-\n\na.b-c_d@a.b_\n", "<p><a href=\"mailto:a.b-c_d@a.b\">a.b-c_d@a.b</a></p>\n<p><a href=\"mailto:a.b-c_d@a.b\">a.b-c_d@a.b</a>.</p>\n<p>a.b-c_d@a.b-</p>\n<p>a.b-c_d@a.b_</p>\n" },
};

const own = [_]Case{
    // Footnotes
    .{ 1, "A[^1] b.\n\n[^1]: Note *x*\n    more\n\n    second\n\nafter\n", "<p>A<sup><a href=\"#fn-1\">1</a></sup> b.</p>\n<section class=\"footnote\" id=\"fn-1\">\n<p>Note <em>x</em>\nmore</p>\n<p>second</p>\n</section>\n<p>after</p>\n" },
    .{ 2, "[^a]: one\n[^b]: two\n", "<section class=\"footnote\" id=\"fn-a\">\n<p>one</p>\n</section>\n<section class=\"footnote\" id=\"fn-b\">\n<p>two</p>\n</section>\n" },
    // Math
    .{ 3, "It is $\\frac{a}{b}$ for $5 and $6.\n", "<p>It is <span class=\"math\">\\frac{a}{b}</span> for $5 and $6.</p>\n" },
    .{ 4, "Costs $5, up from 4$ or US$3 and $x$y\n", "<p>Costs $5, up from 4$ or US$3 and <span class=\"math\">x</span>y</p>\n" },
    .{ 5, "$$\nx = 1\n+ 2\n$$\nafter\n", "<div class=\"math\">x = 1\n+ 2\n</div>\n<p>after</p>\n" },
    .{ 6, "text\n\\[ a_b*c*d \\]\n\\(a_b\\) and \\[ y \\] end\n", "<p>text</p>\n<div class=\"math\">a_b*c*d \n</div>\n<p><span class=\"math\">a_b</span> and <span class=\"math display\">y</span> end</p>\n" },
    .{ 7, "$$x$$\n\n$$ never closed\n\nnext\n", "<div class=\"math\">x\n</div>\n<div class=\"math\">never closed\n</div>\n<p>next</p>\n" },
    .{ 8, "a `$x$` \\$5 $a*b$*c*\n", "<p>a <code>$x$</code> $5 <span class=\"math\">a*b</span><em>c</em></p>\n" },
    // Raw tags
    .{ 9, "H<sub>2</sub>O <b>x *y*</b><br>z <script>alert(1)</script>\n", "<p>H<sub>2</sub>O <strong>x <em>y</em></strong><br />\nz &lt;script&gt;alert(1)&lt;/script&gt;</p>\n" },
    .{ 10, "[x](javascript:alert(1)) [y](data:text/html,x)\n", "<p><a href=\"\">x</a> <a href=\"\">y</a></p>\n" },
    // CJK next to closing punctuation
    .{ 11, "**重要：**説明です https://例え.jp/道。次\n", "<p><strong>重要：</strong>説明です <a href=\"https://%E4%BE%8B%E3%81%88.jp/%E9%81%93\">https://例え.jp/道</a>。次</p>\n" },
    // Quoted paragraph: marks between lines are not text
    .{ 12, "> a `b\n> c` *d\n> e* [f\n> g](/u)\n", "<blockquote>\n<p>a <code>b c</code> <em>d\ne</em> <a href=\"/u\">f\ng</a></p>\n</blockquote>\n" },
    .{ 13, "**see https://a.com/b** and *http://c.d*\n", "<p><strong>see <a href=\"https://a.com/b\">https://a.com/b</a></strong> and <em><a href=\"http://c.d\">http://c.d</a></em></p>\n" },
    .{ 14, "a\r\nb\r\n\r\n```c\r\nx\r\n```\r\n", "<p>a\nb</p>\n<pre><code class=\"language-c\">x\n</code></pre>\n" },
    .{ 15, "para\n| a | b |\n|---|---|\n| 1 | 2 |\n\nz\n", "<p>para</p>\n<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>1</td>\n<td>2</td>\n</tr>\n</tbody>\n</table>\n<p>z</p>\n" },
};

fn check(name: []const u8, list: []const Case) !void {
    var bad: u32 = 0;
    for (list) |c| {
        const got = try render(c[1]);
        if (!std.mem.eql(u8, got, c[2])) {
            bad += 1;
            std.debug.print("{s} {d}\n  in:   {f}\n  want: {f}\n  got:  {f}\n", .{ name, c[0], std.sig.fmtString(c[1]), std.sig.fmtString(c[2]), std.sig.fmtString(got) });
        }
    }
    if (bad > 0) {
        std.debug.print("{s}: {d} of {d} wrong\n", .{ name, bad, list.len });
        return error.SpecMismatch;
    }
}

test "CommonMark examples" {
    try check("CommonMark", &cases);
}
test "GFM examples" {
    try check("GFM", &gfm);
}
test "footnotes, math, raw tags, CJK" {
    try check("own", &own);
}

test "the unfinished end looks finished" {
    const pairs = [_][2][]const u8{
        .{ "a **bo", "<p>a <strong>bo</strong></p>\n" },
        .{ "a **bold*", "<p>a <strong>bold</strong></p>\n" },
        .{ "a **", "<p>a </p>\n" },
        .{ "a `co", "<p>a <code>co</code></p>\n" },
        .{ "a `", "<p>a </p>\n" },
        .{ "a ~~x", "<p>a <del>x</del></p>\n" },
        .{ "see [te", "<p>see te</p>\n" },
        .{ "see [text](https://exa", "<p>see <a href=\"https://exa\">text</a></p>\n" },
        .{ "see ![al", "<p>see </p>\n" },
        .{ "a[0", "<p>a[0</p>\n" },
        .{ "f $\\frac{a", "<p>f <span class=\"math\">\\frac{a</span></p>\n" },
        .{ "it is $5", "<p>it is $5</p>\n" },
        .{ "$$\nx^2", "<div class=\"math\">x^2\n</div>\n" },
        .{ "title\n--", "<p>title</p>\n" },
        .{ "```py\nx = 1\n``", "<pre><code class=\"language-py\">x = 1\n</code></pre>\n" },
        .{ "``", "" },
        .{ "##", "" },
        .{ "# a **b", "<h1>a <strong>b</strong></h1>\n" },
        .{ "| a | b", "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n</table>\n" },
        .{ "| a | b |\n|--", "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n</table>\n" },
        .{ "| a |\n|---|\n| **x", "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td><strong>x</strong></td>\n</tr>\n</tbody>\n</table>\n" },
        .{ "- a\n- [", "<ul>\n<li>a</li>\n<li></li>\n</ul>\n" },
        .{ "x\n\n[foo]: http", "<p>x</p>\n" },
        .{ "a <su", "<p>a </p>\n" },
        .{ "note [^1", "<p>note </p>\n" },
        .{ "2 * 3", "<p>2 * 3</p>\n" },
    };
    var bad = false;
    for (pairs) |c| {
        const got = try stream(c[0]);
        if (!std.mem.eql(u8, got, c[1])) {
            bad = true;
            std.debug.print("in:   {f}\n  want: {f}\n  got:  {f}\n", .{ std.sig.fmtString(c[0]), std.sig.fmtString(c[1]), std.sig.fmtString(got) });
        }
    }
    try t.expect(!bad);
}

test "an address that may still grow is marked" {
    const pairs = [_]struct { []const u8, bool }{
        .{ "see [text](https://one.exampl", true },
        .{ "see [text](https://one.example/)", false },
        .{ "see [text](https://one.example/) for", false },
        .{ "see https://one.exampl", true },
        .{ "see https://one.", true },
        .{ "see https://one.example.", true },
        .{ "see https://one.example for", false },
        .{ "see www.one.exampl", true },
    };
    for (pairs) |c| {
        var p = md.Parser.init(small.storage());
        try p.update(c[0], false);
        const links = p.doc().links;
        if (links.len == 0) {
            try t.expect(!c[1]);
            continue;
        }
        errdefer std.debug.print("in: {s}\n", .{c[0]});
        try t.expectEqual(c[1], links[links.len - 1].open);
        // Nothing grows any more once the answer is complete.
        try p.update(c[0], true);
        for (p.doc().links) |l| try t.expect(!l.open);
    }
}

// ── Streaming equals parsing at once ─────────────────────────────────────

fn sameDoc(a: md.Doc, b: md.Doc) !void {
    try t.expectEqual(a.blocks.len, b.blocks.len);
    for (a.blocks, b.blocks) |x, y| {
        var u = x;
        // Line indices may leave gaps; the lines themselves must match.
        u.first_line = y.first_line;
        t.expectEqual(y, u) catch |e| {
            std.debug.print("want {any}\ngot  {any}\n", .{ y, u });
            return e;
        };
        try t.expectEqualSlices(md.Line, b.blockLines(y), a.blockLines(x));
    }
    try t.expectEqualSlices(md.Span, b.spans, a.spans);
    try t.expectEqualSlices(md.Link, b.links, a.links);
}

const pieces = [_][]const u8{
    "word ",       "**",   "*",         "_",     "`",     "```",          "\n",     "\n\n", "    ",   "- ",   "1. ",            "> ",  "# ",    "|",      " | ",                  "|---|---|\n",
    "| a | b |\n", "[x]",  "[x]: /u\n", "[",     "]",     "(/u)",         "![",     "$",    "$$",     "\\[",  "\\]",            "\\(", "\\)",   "<b>",    "</b>",                 "<div>\n",
    "~~",          "~",    "---\n",     "===\n", "&amp;", "http://a.b/c", "a@b.co", "[^1]", "[^1]: ", "[ ] ", "\t",
    "é",
    "漢字、",
    "\\",          "<!--", "-->",       "x",     "5",     " ",            "- [x] ", "\r\n", "***",    "__",   "<a href=\"x\">", "``",  "~~~\n", "[X][x]", "[y]\n\n[y]: /z 't'\n", "'",
    "\"",          ")",    "a_b",
};

fn compose(r: std.Random, buf: []u8, n: usize) []const u8 {
    var len: usize = 0;
    for (0..n) |_| {
        const s = pieces[r.uintLessThan(usize, pieces.len)];
        if (len + s.len > buf.len) break;
        @memcpy(buf[len..][0..s.len], s);
        len += s.len;
    }
    return buf[0..len];
}

test "random streaming ends in the same result as one parse" {
    var prng = std.Random.DefaultPrng.init(0x51D);
    const r = prng.random();
    var src_buf: [2048]u8 = undefined;
    for (0..3000) |round| {
        const src = compose(r, &src_buf, 1 + r.uintLessThan(usize, 90));
        var a = md.Parser.init(small.storage());
        var at: usize = 0;
        while (at < src.len) {
            at = @min(src.len, at + 1 + r.uintLessThan(usize, 24));
            try a.update(src[0..at], false);
            // Every step equals a fresh parse of the same prefix.
            if (round % 4 == 0) {
                var b = md.Parser.init(second.storage());
                try b.update(src[0..at], false);
                sameDoc(a.doc(), b.doc()) catch |e| {
                    std.debug.print("prefix {d} of {f}\n", .{ at, std.sig.fmtString(src) });
                    return e;
                };
            }
        }
        try a.update(src, true);
        var b = md.Parser.init(second.storage());
        try b.update(src, true);
        sameDoc(a.doc(), b.doc()) catch |e| {
            std.debug.print("whole: {f}\n", .{std.sig.fmtString(src)});
            return e;
        };
    }
}

test "blocks below dirty_from did not change" {
    var prng = std.Random.DefaultPrng.init(77);
    const r = prng.random();
    var src_buf: [2048]u8 = undefined;
    var old: [512]md.Block = undefined;
    for (0..1000) |_| {
        const src = compose(r, &src_buf, 60);
        var a = md.Parser.init(small.storage());
        var at: usize = 0;
        var n: usize = 0;
        while (at < src.len) {
            at = @min(src.len, at + 1 + r.uintLessThan(usize, 9));
            try a.update(src[0..at], false);
            const d = a.doc();
            if (n > 0) for (old[0..n], 0..) |o, i| {
                if (i >= d.dirty_from) break;
                var cur = d.blocks[i];
                // Containers grow without a change to what they draw.
                cur.end = o.end;
                cur.src_end = o.src_end;
                cur.open = o.open;
                t.expectEqual(o, cur) catch |e| {
                    std.debug.print("block {d}, prefix {d} of {f}\n", .{ i, at, std.sig.fmtString(src) });
                    return e;
                };
            };
            n = @min(d.blocks.len, old.len);
            @memcpy(old[0..n], d.blocks[0..n]);
            if (r.boolean()) a.settle() else n = 0;
        }
    }
}

test "spans stay in order, inside the source and on their own block" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    var bytes: [600]u8 = undefined;
    for (0..2000) |round| {
        var src: []const u8 = undefined;
        if (round % 2 == 0) {
            r.bytes(&bytes);
            for (&bytes) |*c| if (c.* < 0x40 and r.boolean()) {
                c.* = "\n*_`[]()<>|-#$\\&~ "[c.* % 18];
            };
            src = bytes[0..r.uintLessThan(usize, bytes.len)];
        } else src = compose(r, &bytes, 80);
        var p = md.Parser.init(small.storage());
        try p.update(src, r.boolean());
        const d = p.doc();
        var last: u32 = 0;
        for (d.blocks, 0..) |b, i| {
            try t.expect(b.end > i and b.end <= d.blocks.len);
            try t.expect(b.src_start <= b.src_end and b.src_end <= src.len);
            for (d.blockSpans(b)) |s| {
                try t.expect(@backingInt(s.kind) < @backingInt(md.SpanKind.delim));
                try t.expect(s.start >= last and s.end <= src.len and s.start < s.end);
                last = s.end;
            }
        }
        _ = try html.write(d, &out_a);
    }
}

// ── Size and time ────────────────────────────────────────────────────────

const big_len = 4 << 20;
const Big = md.Buffers(.{ .blocks = 1 << 19, .lines = 1 << 20, .spans = 3 << 20, .links = 1 << 18, .defs = 1 << 17, .mask = big_len });
var big: Big = .{};
var big_src: [big_len]u8 = undefined;

fn now() i96 {
    return std.Io.Timestamp.now(t.io, .awake).nanoseconds;
}

fn fill(unit: []const u8, len: usize) []const u8 {
    for (big_src[0..len], 0..) |*c, i| c.* = unit[i % unit.len];
    return big_src[0..len];
}

test "hostile input takes linear time" {
    const units = [_][]const u8{
        "[",        "]",        "![",      "[a](",  "[a](<b", "[a](b \"", "(",     "*",      "*a ",  "**a *",  "_a",        "a**b",     "`a``b```",
        "$a ",      "$5 ab ",   "$$a ",    "\\(",   "\\[ ",   "<",        "<a ",   "<a b='", "<!--", "<?",     "<![CDATA[", "&",        "&amp;",
        "> ",       ">",        "- ",      "1. ",   "|",      "|-",       "# ",    "~",      "~~a",  "www.",   "http://a",  "a@",       "www.a)",
        "[^",       "[^a",      "[a]",     "[[a]",  "a\n",    "\n",       "\\",    "\t",     "\xff", "\xe3",   "\xf0\x9f",  "- a\n",    "* a\n  > b\n",
        "[a]: b\n", "a\n---\n", "| a |\n", "```\n", "$$\n",   "<div>\n",  "[a][b", "*a_ ",   "a_*",  "[a](b)", "*[",        "![a](b)[", "<b>",
        "\x00",     "[x](y 'z", "*a **b ", "`\n",   "> `a\n", "> - a\n",
    };
    var worst: f64 = 0;
    var bad = false;
    for (units) |u| {
        var time: [2]f64 = undefined;
        var err: ?md.Error = null;
        for ([_]usize{ 1 << 18, 1 << 20 }, &time) |len, *ms| {
            const src = fill(u, len);
            var best: i96 = std.math.maxInt(i96);
            for (0..2) |_| {
                var p = md.Parser.init(big.storage());
                const a = now();
                p.update(src, false) catch |e| {
                    err = e;
                };
                p.update(src, true) catch |e| {
                    err = e;
                };
                best = @min(best, now() - a);
                if (err) |e| try t.expectEqual(e, p.failed.?);
            }
            ms.* = @as(f64, @floatFromInt(best)) / 1e6;
        }
        worst = @max(worst, time[1]);
        // Four times the text may take about four times as long.
        if (time[1] > 40 and time[1] > time[0] * 9) {
            bad = true;
            std.debug.print("{f}: {d:.1} ms then {d:.1} ms\n", .{ std.sig.fmtString(u), time[0], time[1] });
        }
        if (err) |e| std.debug.print("  1 MiB of {f}: {s}\n", .{ std.sig.fmtString(u), @errorName(e) });
    }
    std.debug.print("hostile: slowest of {d} patterns {d:.1} ms for 1 MiB, two passes\n", .{ units.len, worst });
    try t.expect(!bad);
}

test "full tables are errors and keep what was read" {
    const Tiny = md.Buffers(.{ .blocks = 4, .lines = 4, .spans = 4, .links = 1, .defs = 1, .delims = 4, .brackets = 2, .mask = 8 });
    var tiny: Tiny = .{};
    const list = [_]struct { []const u8, md.Error }{
        .{ "a\n\nb\n\nc\n\nd\n\ne\n\n", error.BlocksFull },
        .{ "a\nb\nc\nd\ne\n", error.LinesFull },
        .{ "a **b** c *d* e\n", error.SpansFull },
        .{ "[a](b)[c](d)\n", error.LinksFull },
        .{ "[a]: b\n[c]: d\n", error.DefsFull },
        .{ "> aaaa\n> bbbbbb\n", error.MaskFull },
    };
    for (list) |c| {
        var p = md.Parser.init(tiny.storage());
        try t.expectError(c[1], p.update(c[0], true));
        try t.expectError(c[1], p.update(c[0], true));
        const d = p.doc();
        for (d.blocks) |b| _ = d.blockSpans(b);
        p.reset();
        try p.update("ok", true);
    }
}

pub const sample =
    \\## Results for run 12
    \\
    \\The **quick** brown fox [jumps](https://example.com/a?b=c) over `the_lazy(dog)` and
    \\costs $5, while $E = mc^2$ holds. See also https://example.org/path_(x) and *more*.
    \\
    \\1. First item with `code`
    \\   - nested **bold** text
    \\   - [x] not a task here
    \\2. Second item
    \\
    \\> Quoted text with *emphasis*
    \\> over two lines.
    \\
    \\| Name | Value | Note |
    \\|:-----|------:|:----:|
    \\| alpha | 1.25 | **ok** |
    \\| beta | 2.50 | `no` |
    \\
    \\```zig
    \\const std = @import("std");
    \\pub fn main() void {
    \\    std.debug.print("hello {d}\n", .{42}); // comment
    \\}
    \\```
    \\
    \\$$
    \\\int_0^1 x^2 \, dx = \frac{1}{3}
    \\$$
    \\
    \\
;

test "timing: 200 KB message" {
    const src = fill(sample, 200 * 1024);
    var p = md.Parser.init(big.storage());
    const a = now();
    try p.update(src, true);
    const whole = now() - a;
    p.reset();
    const b = now();
    var at: usize = 0;
    var steps: u32 = 0;
    while (at < src.len) : (steps += 1) {
        at = @min(src.len, at + 5);
        try p.update(src[0..at], false);
    }
    const streamed = now() - b;
    std.debug.print("200 KB: whole {d:.2} ms ({d} blocks, {d} spans); {d} updates of 5 bytes {d:.1} ms, {d:.2} us each, {d:.1} bytes re-read per byte\n", .{
        @as(f64, @floatFromInt(whole)) / 1e6,                                       p.n_blocks,
        p.n_spans,                                                                  steps,
        @as(f64, @floatFromInt(streamed)) / 1e6,                                    @as(f64, @floatFromInt(streamed)) / 1e3 / @as(f64, @floatFromInt(steps)),
        @as(f64, @floatFromInt(p.inline_bytes)) / @as(f64, @floatFromInt(src.len)),
    });
    // Streaming must not re-read the message.
    try t.expect(p.inline_bytes < src.len * 60);
    try t.expect(p.lines_parsed < steps * 2 + 10000);
}
