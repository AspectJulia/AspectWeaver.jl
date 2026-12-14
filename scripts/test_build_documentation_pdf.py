"""Regression checks for PDF source preparation and Julia code generation."""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from types import SimpleNamespace
import contextlib
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = spec_from_file_location('pdf_builder', ROOT / 'scripts/build_documentation_pdf.py')
builder = module_from_spec(spec)
spec.loader.exec_module(builder)

MANIFEST = ROOT / 'docs/Manifest.toml'
real_digest = builder.digest


def digest_with_fixture_manifest(path):
    # The resolved docs environment is a local, untracked prerequisite of a real build.
    if path == MANIFEST and not path.exists():
        return hashlib.sha256(b'fixture manifest').hexdigest()
    return real_digest(path)


JULIA = os.environ.get('JULIA_TEST_EXE') or shutil.which('julia')

R = '[ref](nonexistent.md)'
# (source, whether Markdown.parse reads R as a link). MarkdownParserTests checks the flags
# against Julia itself, so they record the Documenter reading rather than CommonMark's.
PARSER_CASES = [
    # code: fences, indented blocks and inline code
    (f'~~~julia\nprintln("{R}")\n~~~\n', False),
    (f'    println("{R}")\n', False),
    (f'\t{R}\n', False),
    (f'````\n```\n{R}\n````\n', False),
    (f'```\n{R}\n```trailing\n', False),
    (f'Inline `{R}` and ``a ` {R}`` end.\n', False),
    (f'- item\n\n  ```\n  {R}\n  ```\n', False),
    (f'- item\n\n```julia\ncode\n```\n\n    {R}\n', False),
    (f'- item\n```\ncode\n```\n\n    {R}\n', False),
    (f'- item\n# Heading\n\n    {R}\n', False),
    (f'- item\n\n      {R}\n', False),
    (f'- item\n\n  - nested\n\n          {R}\n', False),
    (f'1. item\n\n       {R}\n', False),
    (f'> ```\n> {R}\n> ```\n', False),
    (f'> quote\n>\n>     {R}\n', False),
    (f'- item\n\n  > ```\n  > {R}\n  > ```\n', False),
    (f'!!! note\n    text\n\n        {R}\n', False),
    (f'[^1]: first\n\n        {R}\n', False),
    (f'> quote\n    {R}\n', False),
    (f'??? note\n\n    {R}\n', False),
    # links: paragraphs, list items and the other containers
    (f'{R}\n', True),
    # a fence whose info string repeats the fence character is not a fence
    (f'```a`b\n\n{R}\n```\n', True),
    (f'~~~a~b\n{R}\n~~~\n', True),
    # footnote labels: PCRE word characters include nonspacing marks and connectors
    ('[^é](nonexistent.md)\n', False),
    ('[^a‿b](nonexistent.md)\n', False),
    ('[^aःb](nonexistent.md)\n', True),
    (f'~~~\ncode\n~~~\n\n{R}\n', True),
    (f'```\ncode\n```\n{R}\n', True),
    (f'Paragraph\n    {R} continues the paragraph\n', True),
    (f'- item\n\n    {R} is list content\n', True),
    (f'`code` then {R}\n', True),
    (f'- item\n\n~~~\n~~~\n\n{R}\n', True),
    (f'[^1]: first\n\n    second {R}\n', True),
    (f'[^1]: first {R}\n', True),
    (f'!!! note "Title"\n    text {R}\n', True),
    (f'!!! note\n    text\n\n    more {R}\n', True),
    (f'1. item\n\n   more {R}\n', True),
    (f'10. item\n\n    more {R}\n', True),
    (f'- item\n\n  - nested\n\n      more {R}\n', True),
    (f'- item\n\n      code\n\n  {R}\n', True),
    (f'- item\nlazy {R}\n', True),
    (f'- item\n\n  > quote\n  > {R}\n', True),
    (f'> quote\n> {R}\n', True),
    (f'> ```\n> code\n> ```\n>\n> {R}\n', True),
    (f'> ```\n> code\n\n{R}\n', True),
    (f'> quote\n\n{R}\n', True),
    # several containers opened on one line
    (f'- - a\n\n      b {R}\n', True),
    (f'1. - a\n\n        b {R}\n', True),
    (f'- 1. a\n\n       b {R}\n', True),
    (f'> - - a\n>\n>       b {R}\n', True),
    (f'- !!! note\n\n      t {R}\n', True),
    (f'!!! note\n    - - a\n\n          b {R}\n', True),
    (f'[^1]: - a\n\n        b {R}\n', True),
    (f'- - a\n\n        b {R}\n', False),
    # a line indented four columns inside a paragraph does not open a fence
    (f'para\n    ~~~\n\nafter {R}\n', True),
    (f'- a\n      ```\n  next {R}\n', True),
    # the end of a container closes a fence opened inside it
    (f'- a\n\n  ```\n  code\n\nafter {R}\n', True),
    (f'!!! note\n    ```\n    code\n\nafter {R}\n\n```\nx\n```\n', True),
    # a closing fence starts in the first column and has exactly the length of the opening one
    (f'~~~\n{R}\n  ~~~\n', True),
    (f'~~~\n{R}\n~~~~\n', True),
    # an unclosed fence is a paragraph
    (f'```\n{R}\n', True),
    (f'~~~\n{R}\n', True),
    (f'> ```\n> {R}\n', True),
    (f'> > ```\n> > {R}\n', True),
    (f'- a\n\n  ```\n  {R}\n', True),
    (f'!!! note\n    ```\n    {R}\n', True),
    # inline code never crosses a block boundary and never hides a link that precedes it
    (f'- `a {R}\n- b`\n', True),
    (f'# `a {R}\nb`\n', True),
    ('[a `x](nonexistent.md) y`\n', True),
    # what the end of a blockquote leaves of the next line
    (f'- > a\n    !!! note\n\n        {R}\n', True),
    # Julia ends inline code at a line break: the one a trailing backslash keeps is not
    # inside a span, while the break of an ordinary paragraph line is a space
    (f'`{R}\\\nstill code`\n', True),
    (f'`{R}\nstill code`\n', False),
    (f'`a {R}\\\nb`\n', True),
    (f'``a\\\n{R}``\n', True),
    (f'``a\n{R}``\n', False),
    (f'`{R}\\\\\nstill code`\n', True),
    (f'`a\\\n`` b` {R}\n', True),
    (f'`a\\\nb` {R}\n', True),
    (f'`a\\\n\\\nb {R}`\n', True),
    (f'- `{R}\\\n  still code`\n', True),
    (f'> `{R}\\\n> still code`\n', True),
    (f'# `{R}\\\nstill code`\n', True),
    (f'|a|\n|---|\n|`{R}\\\nb`|\n', True),
    (f'a\\\n`{R}`\n', False),
    # a code span that closes before the break still holds the link
    (f'`{R}` x\\\n`{R}`\n', False),
    # an escape takes the character after it, a line break kept by a backslash included
    (f'\\`{R}`\n', True),
    (f'\\\\`{R}`\n', False),
    (f'\\\\\\`{R}`\n', True),
    (f'\\[ref](nonexistent.md)\n', False),
    (f'\\\\{R}\n', True),
    (f'[a\\\nb](nonexistent.md)\n', False),
    ('[a\nb](nonexistent.md)\n', True),
    # a body row keeps only as many cells as the header has
    ('| A | B |\n|---|---|\n| first | second | [ghost](missing.md) |\n', False),
    ('| A | B |\n|---|---|\n| first | [ghost](missing.md) |\n', True),
    # a footnote label reads Unicode word characters
    ('[^é](missing.md)\n', False),
    ('[^e](missing.md)\n', False),
]

# (source, what Markdown.parse builds from it): "link", "image" or "none". An image is
# read by the same inline parser, so the flags record how it treats `!` and backslashes.
KIND_CASES = [
    (f'!{R}\n', 'image'),
    (f'\\!{R}\n', 'link'),
    (f'\\\\!{R}\n', 'image'),
    (f'\\\\\\!{R}\n', 'link'),
    (f'\\\\\\\\!{R}\n', 'image'),
    (f'text!{R}\n', 'image'),
    (f'text \\!{R}\n', 'link'),
    (f'text \\\\!{R}\n', 'image'),
    (f'- \\!{R}\n', 'link'),
    (f'- \\\\!{R}\n', 'image'),
    (f'> \\!{R}\n', 'link'),
    (f'> !{R}\n', 'image'),
    (f'1. \\!{R}\n', 'link'),
    (f'# \\!{R}\n', 'link'),
    (f'|a|\n|---|\n|\\!{R}|\n', 'link'),
    (f'a\\\n!{R}\n', 'image'),
    (f'a\\\n\\!{R}\n', 'link'),
    (f'a\n\\!{R}\n', 'link'),
    (f'`x` \\!{R}\n', 'link'),
    (f'`x` !{R}\n', 'image'),
    (f'\\`!{R}`\n', 'image'),
    (f'`\\!{R}`\n', 'none'),
    (f'`!{R}`\n', 'none'),
    (f'\\!\\!{R}\n', 'link'),
    (f'!\\!{R}\n', 'link'),
    (f'![\\![a](nonexistent.md)](other.md)\n', 'image'),
    (f'[\\![a](nonexistent.md)](other.md)\n', 'link'),
    (f'[a \\!{R}](other.md)\n', 'link'),
    (f'\\\\[ref](nonexistent.md)\n', 'link'),
]


# (source, the targets Markdown.parse builds from it as (url, is image), in source order).
# Julia reads a target up to the parenthesis that balances the opening one and keeps
# whitespace, a title and a line break (as a space) in it.
URL_CASES = [
    ('[x](data(v2).md)\n', [('data(v2).md', False)]),
    ('[x](a(b)(c).md)\n', [('a(b)(c).md', False)]),
    ('[x](a.md#f(1)?q=(2))\n', [('a.md#f(1)?q=(2)', False)]),
    ('[x](a)b).md)\n', [('a', False)]),
    ('[x](a(b.md)\n', []),
    ('[x](a(b.md))\n', [('a(b.md)', False)]),
    ('[x]()\n', [('', False)]),
    ('[x](a b.md)\n', [('a b.md', False)]),
    ('[x](a.md "t")\n', [('a.md "t"', False)]),
    ('[x]( a.md)\n', [(' a.md', False)]),
    ('[x](a.md )\n', [('a.md ', False)]),
    ('[x](<a b.md>)\n', [('<a b.md>', False)]),
    ('[x](a(\nb).md)\n', [('a( b).md', False)]),
    ('> [x](a(\n> b).md)\n', [('a( b).md', False)]),
    ('- [x](a(\n  b).md)\n', [('a( b).md', False)]),
    ('[x](a(b)\\\nc).md)\n', []),
    ('[x](a\\)b.md)\n', [('a\\', False)]),
    ('![i](p(1).png)\n', [('p(1).png', True)]),
    ('![i] (p(1).png)\n', [('p(1).png', True)]),
    ('![i]\n(p(1).png)\n', [('p(1).png', True)]),
    ('![i](p.png "t")\n', [('p.png "t"', True)]),
    ('[a [b](c(1).md)](d(2).md)\n', [('c(1).md', False), ('d(2).md', False)]),
    ('![a [b](c(1).md)](d(2).png)\n', [('d(2).png', True)]),
    ('[a ![b](c(1).png)](d(2).md)\n', [('c(1).png', True), ('d(2).md', False)]),
    ('[a](b(1).md) and [c](d(2).md)\n', [('b(1).md', False), ('d(2).md', False)]),
    ('`[a](b(1).md)` [c](d(2).md)\n', [('d(2).md', False)]),
    ('[a](b.md)(c) [d](e.md)\n', [('b.md', False), ('e.md', False)]),
]


@unittest.skipUnless(JULIA, 'Julia is required to evaluate generated source strings')
class DocumenterSourceTests(unittest.TestCase):
    def test_paths_survive_both_julia_parses(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            for checkout in ('checkout', 'repo$checkout-日本語'):
                nav = base / checkout / 'make.jl'
                nav.parent.mkdir()
                nav.write_text('''guides = String[]
marker = "intentional"
captured = nothing
function capture_docs(; source, build, marker)
    global captured = (source, build, marker, @__FILE__)
end
makedocs = capture_docs
makedocs(;
    source = joinpath(@__DIR__, "src"),
    build = joinpath(@__DIR__, "build"),
    marker = "$(marker)-$marker"
)
''', encoding='utf-8', newline='\n')
                for work in ('plain', 'pdf$stage', '日本語😀', 'quotes"and\\slash$(error("interpolated"))'):
                    with self.subTest(checkout=checkout, work=work):
                        sources = base / work / 'pdf-sources'
                        build = base / work / 'documenter-html'
                        driver = base / 'generated.jl'
                        driver.write_text(builder.documenter_source(nav, sources, build) + '''
@assert captured == (ARGS[1], ARGS[2], "intentional-intentional", ARGS[3])
@assert guides == ["development"]
@assert ENV["CI"] == "false"
@assert ENV["ASPECTWEAVER_DEPLOY"] == "false"
''', encoding='utf-8', newline='\n')
                        result = subprocess.run(
                            [JULIA, '--startup-file=no', str(driver), sources.as_posix(),
                             build.as_posix(), nav.as_posix()],
                            capture_output=True, text=True, encoding='utf-8',
                        )
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class LanguageSwitchTests(unittest.TestCase):
    def test_both_editions_keep_body_references(self):
        for name, label, target in [('ja/calls.md', 'English', '../en/calls.md'),
                                    ('en/calls.md', '日本語', '../ja/calls.md')]:
            with self.subTest(name=name):
                switch = f'[{label}]({target})'
                before = f'# Calls\n\n{switch}\n\nBody reference: {switch}.\n'
                self.assertEqual(builder.without_language_switch(before, Path(name)),
                                 f'# Calls\n\nBody reference: {switch}.\n')

    def test_documenter_metadata_is_preserved(self):
        meta = '```@meta\nCurrentModule = AspectWeaver\n```\n\n'
        before = meta + '# Calls\n\n[English](../en/calls.md)\n\nText\n'
        self.assertEqual(builder.without_language_switch(before, Path('ja/calls.md')),
                         meta + '# Calls\n\nText\n')

    def test_a_hash_line_in_a_code_block_is_not_the_heading(self):
        switch = '[English](../en/calls.md)'
        code = '```text\n# not a heading\n```\n\n'
        self.assertEqual(builder.without_language_switch(f'{code}# Calls\n\n{switch}\n\nText\n', Path('ja/calls.md')),
                         f'{code}# Calls\n\nText\n')
        fake = f'```text\n# fake\n\n{switch}\n```\n\n# Calls\n\nText\n'
        self.assertEqual(builder.without_language_switch(fake, Path('ja/calls.md')), fake)

    def test_a_fence_with_a_fence_character_in_its_info_string_is_not_code(self):
        switch = '[English](../en/calls.md)'
        for fence in ('```a`b', '~~~a~b'):
            with self.subTest(fence=fence):
                before = f'{fence}\n# Fake\n\n{switch}\n{fence[:3]}\n\n# Calls\n\n{switch}\n\nText\n'
                after = f'{fence}\n# Fake\n\n{fence[:3]}\n\n# Calls\n\n{switch}\n\nText\n'
                self.assertEqual(builder.without_language_switch(before, Path('ja/calls.md')), after)
                self.assertEqual(builder.first_heading(before)[0], 'Fake\n')

    def test_only_the_first_heading_switch_is_removed(self):
        cases = ['# Calls\n\nText\n\n[English](../en/calls.md)\n',
                 '# Calls\n\nText\n\n# Other\n\n[English](../en/calls.md)\n',
                 '# Calls\n\n[English](../en/other.md)\n',
                 '# Calls\n\n[English](https://example.org/calls.md)\n',
                 '# Calls\n\nSee [English](../en/calls.md) for details.\n',
                 '# Calls\n\n[日本語](../ja/calls.md)\n']
        for before in cases:
            with self.subTest(before=before):
                self.assertEqual(builder.without_language_switch(before, Path('ja/calls.md')), before)


class LinkRewriteTests(unittest.TestCase):
    """prepare_sources against a throwaway repository root."""
    REVISION = 'a' * 40
    ORIGIN = 'https://github.com/example/documentation'

    def prepare(self, pages, files=None, committed=(), selected=1):
        """Stage `pages` (docs/src-relative name -> text); the first `selected` are PDF pages."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve() / 'repo'
            docs = root / 'docs/src'
            for name, text in {**(files or {}), **{f'docs/src/{n}': t for n, t in pages.items()}}.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text, encoding='utf-8', newline='\n')
            work = Path(temporary).resolve() / 'work'
            work.mkdir()

            def run(command, **kwargs):
                if 'rev-parse' in command:
                    return subprocess.CompletedProcess(command, 0, stdout=self.REVISION + '\n')
                if command[-1] == 'remote':
                    return subprocess.CompletedProcess(command, 0, stdout='origin\n')
                if 'get-url' in command:
                    return subprocess.CompletedProcess(command, 0, stdout=self.ORIGIN + '.git\n')
                relative = command[-1].split(':', 1)[1]
                if relative in committed:
                    return subprocess.CompletedProcess(command, 0, stdout=(root / relative).read_bytes())
                return subprocess.CompletedProcess(command, 1, stdout=b'')

            names = [docs / n for n in pages]
            with patch.object(builder, 'ROOT', root), patch.object(builder, 'DOCS', docs), \
                    patch.object(builder.subprocess, 'run', side_effect=run):
                output, mapping = builder.prepare_sources(names[:selected], names[selected:], work)
            staged = {n: (output / n).read_text(encoding='utf-8') for n in pages}
            return staged, mapping, root

    def staged_page(self, text, **kwargs):
        staged, mapping, root = self.prepare({'ja/guide.md': text}, **kwargs)
        return staged['ja/guide.md'], mapping, root

    def test_code_regions_keep_their_link_text(self):
        text = ('Before\n\n~~~julia\nprintln("[ref](nonexistent.md)")\n~~~\n\n'
                '    println("[ref](nonexistent.md)")\n\n'
                '```julia\n[ref](nonexistent.md)\n```\n\n'
                '````\n```\n[ref](nonexistent.md)\n````\n\n'
                '\t[ref](nonexistent.md)\n\n'
                '- item\n\n  ```\n  [ref](nonexistent.md)\n  ```\n\n'
                'Inline `[ref](nonexistent.md)` and ``a ` [ref](nonexistent.md)`` end.\n')
        staged, mapping, _ = self.staged_page(text)
        self.assertEqual(staged, text)
        self.assertEqual(mapping['links'], [])

    def test_links_outside_code_are_still_checked(self):
        for text in ('[ref](nonexistent.md)\n',
                     '~~~\ncode\n~~~\n\n[ref](nonexistent.md)\n',
                     '```\ncode\n```\n[ref](nonexistent.md)\n',
                     'Paragraph\n    [ref](nonexistent.md) continues the paragraph\n',
                     '- item\n\n    [ref](nonexistent.md) is list content\n',
                     '`code` then [ref](nonexistent.md)\n',
                     '- item\n\n~~~\n~~~\n\n[ref](nonexistent.md)\n'):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, 'Missing or out-of-repository'):
                self.staged_page(text)

    def test_code_and_link_regions_follow_the_julia_parser(self):
        for text, is_link in PARSER_CASES:
            with self.subTest(text=text):
                if is_link:
                    with self.assertRaisesRegex(ValueError, 'Missing or out-of-repository'):
                        self.staged_page(text)
                else:
                    staged, mapping, _ = self.staged_page(text)
                    self.assertEqual(staged, text)
                    self.assertEqual(mapping['links'], [])

    def test_links_and_images_follow_the_julia_parser(self):
        for text, kind in KIND_CASES:
            with self.subTest(text=text):
                if kind == 'none':
                    staged, mapping, _ = self.staged_page(text)
                    self.assertEqual(staged, text)
                    self.assertEqual(mapping['links'], [])
                else:
                    message = 'Local images are not supported' if kind == 'image' else 'Missing or out-of-repository'
                    with self.assertRaisesRegex(ValueError, message):
                        self.staged_page(text)

    def test_escaped_bang_leaves_a_normal_link_to_a_selected_page(self):
        pages = {'ja/guide.md': '', 'ja/other.md': '# Other\n'}
        for text in ('\\![view](other.md)\n', 'a\\\n\\![view](other.md#top)\n', '- \\![view](other.md)\n'):
            with self.subTest(text=text):
                staged, _ = self.prepare({**pages, 'ja/guide.md': text}, selected=2)[:2]
                self.assertEqual(staged['ja/guide.md'], text)
        for text in ('![view](other.md)\n', '\\\\![view](other.md)\n', 'a\\\n![view](other.md)\n'):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, 'Local images are not supported'):
                self.prepare({**pages, 'ja/guide.md': text}, selected=2)

    def test_resolver_sees_the_links_julia_builds(self):
        # Each case holds the targets that Markdown.parse reads as links or images, in order.
        cases = [('`[ref](nonexistent.md)\\\nstill code`\n', [('nonexistent.md', False)]),
                 ('`[ref](nonexistent.md)\nstill code`\n', []),
                 ('\\![view](other.md)\n', [('other.md', False)]),
                 ('![view](other.md)\n', [('other.md', True)]),
                 ('\\\\![view](other.md)\n', [('other.md', True)]),
                 ('text![view](other.md) \\![v](b.md)\n', [('other.md', True), ('b.md', False)]),
                 ('\\[view](other.md)\n', []),
                 ('](x.md)[a](b.md)\n', [('b.md', False)]),
                 ('[a]([b](c.md)\n', [('c.md', False)]),
                 (']([a](b.md)\n', [('b.md', False)])]
        for text, expected in cases:
            with self.subTest(text=text):
                seen = []
                result = builder.rewrite_links(text, lambda href, image: seen.append((href, image)) or href + '#')
                self.assertEqual(seen, expected)
                self.assertEqual(result.count('#'), len(expected))
                self.assertEqual(result.replace('#', ''), text)

    def test_resolver_receives_the_target_julia_builds(self):
        for text, expected in URL_CASES:
            with self.subTest(text=text):
                seen = []
                builder.rewrite_links(text, lambda href, image: seen.append((href, image)) or href)
                self.assertEqual(seen, expected)

    def test_rewriting_replaces_only_the_target(self):
        # A resolver that keeps the target leaves the source byte for byte, line prefixes included.
        for text, _ in URL_CASES:
            with self.subTest(text=text):
                self.assertEqual(builder.rewrite_links(text, lambda href, image: href), text)
        cases = [('[x](data(v2).md)\n', '[x](R)\n'),
                 ('a [x](b(1).md "t") c [y](d)(e)\n', 'a [x](R) c [y](R)(e)\n'),
                 ('![i] (p(1).png) text\n', '![i] (R) text\n'),
                 ('![i]\n(p(1).png)\n', '![i]\n(R)\n'),
                 ('[a [b](c(1).md)](d(2).md)\n', '[a [b](R)](R)\n'),
                 ('> [x](a(\n> b).md) end\n', '> [x](R) end\n'),
                 ('[x]( a.md)\n', '[x](R)\n')]
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(builder.rewrite_links(text, lambda href, image: 'R'), expected)

    def test_parentheses_in_a_page_name_resolve_the_real_file(self):
        pages = {'ja/guide.md': '[data](data(v2).md#top) [again](data(v2).md)\n', 'ja/data(v2).md': '# Data\n'}
        staged, mapping, _ = self.prepare(pages, selected=2)
        self.assertEqual(staged['ja/guide.md'], pages['ja/guide.md'])
        pinned = f'{self.ORIGIN}/blob/{self.REVISION}/docs/src/ja/data(v2).md'
        staged, mapping, _ = self.prepare(pages, committed=('docs/src/ja/data(v2).md',))
        self.assertEqual(staged['ja/guide.md'], f'[data]({pinned}#top) [again]({pinned})\n')
        self.assertEqual([link['original'] for link in mapping['links']], ['data(v2).md#top', 'data(v2).md'])
        self.assertEqual([link['target'] for link in mapping['links']], ['docs/src/ja/data(v2).md'] * 2)

    def test_a_title_is_part_of_the_target_julia_builds(self):
        # Markdown.parse has no link titles, so `a.md "title"` is the whole (missing) target.
        files = {'docs/src/ja/a.md': 'a\n'}
        with self.assertRaisesRegex(ValueError, 'Missing or out-of-repository'):
            self.staged_page('[x](a.md "title")\n', files=files)

    def test_footnote_and_admonition_content_is_pinned(self):
        files = {'docs/src/ja/real.md': 'real\n'}
        pinned = f'{self.ORIGIN}/blob/{self.REVISION}/docs/src/ja/real.md'
        for text in ('[^1]: first\n\n    second [ref](real.md)\n', '!!! note\n    text [ref](real.md)\n'):
            with self.subTest(text=text):
                staged, mapping, _ = self.staged_page(text, files=files, committed=('docs/src/ja/real.md',))
                self.assertEqual(staged, text.replace('(real.md)', f'({pinned})'))
                self.assertEqual([link['route'] for link in mapping['links']], ['commit-pinned source'])

    def test_relative_links_keep_commit_pinning_and_selected_pages(self):
        files = {'README.md': 'readme\n', 'docs/other.md': 'other\n'}
        text = ('[a](../../../README.md#usage) [c](../../other.md)\n'
                '[d](https://example.org/x?y=1) [e](#top) [f](mailto:a@example.org)\n')
        staged, mapping, _ = self.staged_page(text, files=files, committed=('README.md',))
        pinned = f'{self.ORIGIN}/blob/{self.REVISION}/README.md#usage'
        self.assertIn(f'[a]({pinned})', staged)
        self.assertIn('[d](https://example.org/x?y=1) [e](#top) [f](mailto:a@example.org)', staged)
        self.assertEqual([link['original'] for link in mapping['links']],
                         ['../../../README.md#usage', '../../other.md'])
        self.assertEqual(mapping['links'][0]['route'], 'commit-pinned source')
        self.assertEqual(mapping['links'][0]['url'], pinned)
        self.assertEqual(mapping['links'][1]['route'], 'unpublished local source')

    def test_selected_pages_stay_relative(self):
        staged, _, _ = self.prepare({'ja/guide.md': '[x](other.md#a)\n', 'ja/other.md': '# O\n'},
                                    selected=2)
        self.assertEqual(staged['ja/guide.md'], '[x](other.md#a)\n')

    def test_missing_and_outside_links_fail(self):
        for href in ('missing.md', '../../../../outside.md'):
            with self.subTest(href=href), self.assertRaisesRegex(ValueError, 'Missing or out-of-repository'):
                self.staged_page(f'[x]({href})\n', files={'../outside.md': 'x\n'})

    def test_query_survives_both_routes(self):
        files = {'README.md': 'readme\n', 'NOTES.md': 'notes\n'}
        text = ('[a](../../../README.md?plain=1#usage) [b](../../../README.md?plain=1) '
                '[c](../../../README.md#usage) [d](../../../README.md) '
                '[e](../../../NOTES.md?q=a%20b&r=2#frag)\n')
        staged, mapping, root = self.staged_page(text, files=files, committed=('README.md',))
        base = f'{self.ORIGIN}/blob/{self.REVISION}/README.md'
        notes = (root / 'NOTES.md').as_uri()
        self.assertEqual(staged, f'[a]({base}?plain=1#usage) [b]({base}?plain=1) '
                                 f'[c]({base}#usage) [d]({base}) [e]({notes}?q=a%20b&r=2#frag)\n')
        self.assertEqual(mapping['links'][4]['route'], 'unpublished local source')

    def test_special_characters_in_a_file_name_stay_in_the_path(self):
        files = {'docs/a#b%c.md': 'x\n'}
        staged, mapping, _ = self.staged_page('[x](../../a%23b%25c.md?q=1#frag)\n', files=files,
                                              committed=('docs/a#b%c.md',))
        url = f'{self.ORIGIN}/blob/{self.REVISION}/docs/a%23b%25c.md?q=1#frag'
        self.assertEqual(staged, f'[x]({url})\n')
        self.assertEqual(mapping['links'][0]['url'], url)

    def test_external_and_protocol_relative_links_are_kept(self):
        text = ('[a](//external.example/guide.html) [b](//external.example/x.md#h) '
                '[c](tel:+81312345678) [d](https://example.org/a.md)\n')
        self.assertEqual(self.staged_page(text)[0], text)

    def test_local_images_are_rejected(self):
        files = {'docs/src/ja/diagram.svg': '<svg xmlns="http://www.w3.org/2000/svg"/>\n'}
        for text in ('![fig](diagram.svg)\n', '![fig `x`](diagram.svg#a)\n', '![a [b] c](diagram.svg)\n',
                     '![fig](missing.png)\n'):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, 'Local images are not supported'):
                self.staged_page(text, files=files)

    def test_images_outside_the_rule_and_plain_links_are_unchanged(self):
        files = {'docs/src/ja/diagram.svg': '<svg/>\n'}
        text = ('![remote](https://example.org/a.svg) ![data](data:image/png;base64,AAAA)\n'
                '```\n![fig](diagram.svg)\n```\n\n`![fig](diagram.svg)`\n')
        self.assertEqual(self.staged_page(text, files=files)[0], text)
        staged, mapping, root = self.staged_page('[source](diagram.svg)\n', files=files)
        self.assertEqual(staged, f'[source]({(root / "docs/src/ja/diagram.svg").as_uri()})\n')


@unittest.skipUnless(JULIA, 'Julia is required to run Markdown.parse')
class MarkdownParserTests(unittest.TestCase):
    SCRIPT = '''using Markdown
kinds!(s, x::Markdown.Link) = (push!(s, "link"); kinds!(s, x.text))
kinds!(s, x::Markdown.Image) = push!(s, "image")
kinds!(s, x::Markdown.MD) = foreach(c -> kinds!(s, c), x.content)
kinds!(s, x::AbstractArray) = foreach(c -> kinds!(s, c), x)
kinds!(s, x) = isstructtype(typeof(x)) && foreach(f -> kinds!(s, getfield(x, f)), fieldnames(typeof(x)))
for i in 1:length(ARGS)
    s = Set{String}()
    kinds!(s, Markdown.parse(read(ARGS[i], String)))
    println(i, "\t", isempty(s) ? "none" : join(sort!(collect(s)), "+"))
end
'''

    def parse_kinds(self, texts):
        with tempfile.TemporaryDirectory() as temporary:
            paths = []
            for index, text in enumerate(texts):
                path = Path(temporary) / f'{index}.md'
                path.write_text(text, encoding='utf-8', newline='\n')
                paths.append(str(path))
            result = subprocess.run([JULIA, '--startup-file=no', '-e', self.SCRIPT, *paths],
                                    capture_output=True, text=True, encoding='utf-8')
        self.assertEqual(result.returncode, 0, result.stderr)
        kinds = [line.split('\t')[1] for line in result.stdout.splitlines()]
        self.assertEqual(len(kinds), len(texts))
        return kinds

    def test_expected_readings_are_what_markdown_parse_builds(self):
        parsed = self.parse_kinds([text for text, _ in PARSER_CASES])
        for (text, is_link), kinds in zip(PARSER_CASES, parsed):
            with self.subTest(text=text):
                self.assertEqual('link' in kinds.split('+'), is_link)

    def test_expected_links_and_images_are_what_markdown_parse_builds(self):
        parsed = self.parse_kinds([text for text, _ in KIND_CASES])
        for (text, kind), kinds in zip(KIND_CASES, parsed):
            with self.subTest(text=text):
                self.assertEqual(kinds, kind)

    def test_expected_targets_are_what_markdown_parse_builds(self):
        script = """using Markdown
urls!(s, x::Markdown.Link) = (push!(s, "link\\t" * bytes2hex(codeunits(x.url))); urls!(s, x.text))
urls!(s, x::Markdown.Image) = push!(s, "image\\t" * bytes2hex(codeunits(x.url)))
urls!(s, x::Markdown.MD) = foreach(c -> urls!(s, c), x.content)
urls!(s, x::AbstractArray) = foreach(c -> urls!(s, c), x)
urls!(s, x) = isstructtype(typeof(x)) && foreach(f -> urls!(s, getfield(x, f)), fieldnames(typeof(x)))
for i in 1:length(ARGS)
    s = String[]
    urls!(s, Markdown.parse(read(ARGS[i], String)))
    println(i, "\\t", join(sort!(s), "|"))
end
"""
        with tempfile.TemporaryDirectory() as temporary:
            paths = []
            for index, (text, _) in enumerate(URL_CASES):
                path = Path(temporary) / f'{index}.md'
                path.write_text(text, encoding='utf-8', newline='\n')
                paths.append(str(path))
            result = subprocess.run([JULIA, '--startup-file=no', '-e', script, *paths],
                                    capture_output=True, text=True, encoding='utf-8')
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [line.split('\t', 1)[1] for line in result.stdout.splitlines()]
        self.assertEqual(len(rows), len(URL_CASES))
        for (text, expected), row in zip(URL_CASES, rows):
            with self.subTest(text=text):
                built = sorted(f"{'image' if image else 'link'}\t{href.encode().hex()}" for href, image in expected)
                self.assertEqual(row, '|'.join(built))


@unittest.skipUnless(shutil.which('node'), 'Node.js is required to run the renderer link tests')
class RendererLinkTests(unittest.TestCase):
    def test_anchor_and_link_logic_of_the_renderer(self):
        result = subprocess.run([shutil.which('node'), '--test', str(ROOT / 'docs/pdf/links.test.mjs')],
                                capture_output=True, text=True, encoding='utf-8')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class FreshBuildTests(unittest.TestCase):
    def test_fresh_preparation_executes_documenter_and_refuses_reuse(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            work = base / 'work'
            browser = base / 'chromium.exe'
            browser.write_bytes(b'test browser')
            commands = []

            def run(command, **kwargs):
                commands.append(command)
                if command[0] == 'git':
                    if not kwargs.get('text'):
                        return subprocess.CompletedProcess(command, 1, stdout=b'', stderr=b'')
                    if 'get-url' in command:
                        output = 'git@github.com:example/documentation.git\n'
                    elif command[-1] == 'remote':
                        output = 'origin\n'
                    elif 'rev-parse' in command:
                        output = 'a' * 40 + '\n'
                    else:
                        output = '1234567890\n'
                elif command[:2] == [str(Path(builder.sys.executable).resolve()), '--version']:
                    output = 'julia version 1.13.1\n'
                elif command[0] == str(Path(builder.sys.executable).resolve()):
                    for source in builder.DOCS.rglob('*.md'):
                        html = work / 'documenter-html' / source.relative_to(builder.DOCS).with_suffix('.html')
                        html.parent.mkdir(parents=True, exist_ok=True)
                        html.write_text('<html><body>Prepared</body></html>', encoding='utf-8', newline='\n')
                    output = 'Documenter finished\n'
                else:
                    self.assertEqual(Path(command[1]), ROOT / 'docs/pdf/render.mjs')
                    Path(command[-1]).write_text('# Prepared\n', encoding='utf-8', newline='\n')
                    output = 'Preparation finished\n'
                return subprocess.CompletedProcess(command, 0, stdout=output, stderr='')

            arguments = ['builder', '--work-dir', str(work), '--output', str(base / 'candidate.pdf'),
                         '--node-modules', str(base), '--chromium', str(browser), '--julia', builder.sys.executable, '--prepare-only']
            with patch.object(builder.sys, 'argv', arguments), \
                    patch.object(builder, 'run_command', side_effect=run), \
                    patch.object(builder, 'digest', digest_with_fixture_manifest):
                builder.main()
                manifest = json.loads((work / 'build-manifest.json').read_text(encoding='utf-8'))
                documenter = json.loads((work / 'documenter-manifest.json').read_text(encoding='utf-8'))
                builds = [c for c in commands if c[0] == str(Path(builder.sys.executable).resolve()) and c[1] != '--version']
                self.assertEqual(len(builds), 1)
                self.assertEqual(documenter['command'], builds[0])
                self.assertEqual(manifest['documenter_execution'], 'EXECUTED')
                self.assertEqual(manifest['build_status'], 'NOT_RUN')
                self.assertFalse((base / 'candidate.pdf').exists())
                count = len(commands)
                with self.assertRaisesRegex(SystemExit, 'Work directory already exists'):
                    builder.main()
                self.assertEqual(len(commands), count)


class DigestTests(unittest.TestCase):
    def test_digest_matches_sha256_of_the_bytes(self):
        varied = bytes((i * 7 + i // 251) % 256 for i in range((1 << 20) + 12345))
        with tempfile.TemporaryDirectory() as temporary:
            for name, data in (('empty', b''), ('large', varied), ('arbitrary', b'\x00\xff%PDF-\r\n\x80abc')):
                path = Path(temporary) / name
                path.write_bytes(data)
                self.assertEqual(real_digest(path), hashlib.sha256(data).hexdigest(), name)


def fixture_pdf_template(base):
    template = base / 'carmine-technical'
    template.mkdir()
    for name in ('template.html', 'style.css', 'vivliostyle.css'):
        (template / name).write_text(name, encoding='utf-8')
    return str(template)


class DefaultTemplateTests(unittest.TestCase):
    def test_default_template_is_bundled_in_the_product(self):
        self.assertEqual(builder.PFPDF_TEMPLATE, Path('docs/pdf/carmine-technical'))
        template = ROOT / builder.PFPDF_TEMPLATE
        for name in ('template.html', 'style.css', 'vivliostyle.css', 'LICENSE'):
            self.assertTrue((template / name).is_file(), name)


class PdfSignatureTests(unittest.TestCase):
    def build(self, content):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            browser = base / 'chromium.exe'
            browser.write_bytes(b'test browser')
            output = base / 'candidate.pdf'

            def run(command, **kwargs):
                if command[0] == 'git':
                    if not kwargs.get('text'):
                        return subprocess.CompletedProcess(command, 1, stdout=b'', stderr=b'')
                    text = 'git@github.com:example/documentation.git\n' if 'get-url' in command else \
                        'origin\n' if command[-1] == 'remote' else \
                        'a' * 40 + '\n' if 'rev-parse' in command else '1234567890\n'
                elif command[:2] == [str(Path(builder.sys.executable).resolve()), '--version']:
                    text = 'julia version 1.13.1\n'
                elif command[0] == str(Path(builder.sys.executable).resolve()):
                    for source in builder.DOCS.rglob('*.md'):
                        html = base / 'work' / 'documenter-html' / source.relative_to(builder.DOCS).with_suffix('.html')
                        html.parent.mkdir(parents=True, exist_ok=True)
                        html.write_text('<html><body>Prepared</body></html>', encoding='utf-8', newline='\n')
                    text = ''
                elif builder.PFPDF in command:
                    text = 'pfpdf 0.7.0\n'
                    if '--output' in command and content is not None:
                        Path(command[command.index('--output')+1]).write_bytes(content)
                else:
                    Path(command[-1]).write_text('# Prepared\n', encoding='utf-8', newline='\n')
                    text = ''
                return subprocess.CompletedProcess(command, 0, stdout=text, stderr='')

            arguments = ['builder', '--work-dir', str(base / 'work'), '--output', str(output),
                         '--node-modules', str(base), '--chromium', str(browser), '--julia', builder.sys.executable,
                         '--pfpdf-template', fixture_pdf_template(base)]
            with patch.object(builder.sys, 'argv', arguments), \
                    patch.object(builder, 'run_command', side_effect=run), \
                    patch.object(builder, 'digest', digest_with_fixture_manifest):
                builder.main()

    def test_accepts_only_a_file_starting_with_the_pdf_signature(self):
        self.build(b'%PDF-1.7\n' + b'x' * 100)
        for content in (b'%PDF-', b'%PDF', b'', b'<html>%PDF-', None):
            with self.assertRaisesRegex(SystemExit, 'did not produce a PDF candidate'):
                self.build(content)



class ExecutableSelectionTests(unittest.TestCase):
    def test_invalid_inputs_fail_before_any_launch_or_output(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            browser = base / 'chromium'
            browser.write_bytes(b'browser')
            invalid = base / 'invalid.js'
            invalid.write_bytes(b'unpinned')
            common = ['builder', '--work-dir', str(base / 'work'), '--output', str(base / 'out.pdf'),
                      '--node-modules', str(base), '--chromium', str(browser), '--prepare-only']
            for extra in (['--julia', str(base / 'missing')], ['--julia', str(base)],
                          ['--julia', builder.sys.executable, '--mermaid-js', str(invalid)],
                          ['--julia', builder.sys.executable, '--mermaid-js', str(base)],
                          ['--julia', builder.sys.executable, '--mermaid-js', str(base / 'missing.js')]):
                with self.subTest(extra=extra), patch.object(builder.sys, 'argv', common + extra), \
                        patch.object(builder, 'run_command') as run:
                    with self.assertRaises(SystemExit):
                        builder.main()
                    run.assert_not_called()
                    self.assertFalse((base / 'work').exists())
                    self.assertFalse((base / 'out.pdf').exists())

    def test_launch_failure_does_not_fall_back(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            arguments = ['builder', '--work-dir', str(base / 'work'), '--output', str(base / 'out.pdf'),
                         '--node-modules', str(base), '--chromium', builder.sys.executable,
                         '--julia', builder.sys.executable, '--pfpdf-template', fixture_pdf_template(base)]
            with patch.object(builder.sys, 'argv', arguments), \
                    patch.object(builder, 'run_command', side_effect=OSError('unusable')) as run:
                with self.assertRaisesRegex(SystemExit, 'PDF build failed'):
                    builder.main()
                self.assertEqual(run.call_count, 1)
                self.assertEqual(json.loads((base / 'work/build-manifest.json').read_text())['build_status'], 'FAIL')

    def test_explicit_and_default_selection_are_resolved_once(self):
        for explicit in (False, True):
            for language in ('ja', 'en'):
                for prepare_only in (False, True):
                    with self.subTest(explicit=explicit, language=language, prepare_only=prepare_only), \
                            tempfile.TemporaryDirectory() as temporary:
                        base = Path(temporary)
                        selected = base / 'selected-julia.exe'
                        selected.write_bytes(b'selected Julia')
                        browser = base / 'browser'
                        browser.write_bytes(b'browser')
                        mermaid = base / 'mermaid.js'
                        mermaid.write_bytes(b'pinned fixture bytes')
                        work = base / 'work'
                        output = base / 'out.pdf'
                        calls = []
                        def run(command, **kwargs):
                            calls.append((command, kwargs))
                            text = ''
                            if command[0] == str(selected.resolve()):
                                if command[1] == '--version':
                                    text = 'julia version selected'
                                else:
                                    for source in builder.DOCS.rglob('*.md'):
                                        html = work / 'documenter-html' / source.relative_to(builder.DOCS).with_suffix('.html')
                                        html.parent.mkdir(parents=True, exist_ok=True)
                                        html.write_text('<article>Prepared</article>', encoding='utf-8')
                            elif command[0] == 'git':
                                if not kwargs.get('text'):
                                    return subprocess.CompletedProcess(command, 1, stdout=b'', stderr=b'')
                                text = 'git@github.com:example/docs.git' if 'get-url' in command else \
                                    'origin' if command[-1] == 'remote' else \
                                    'a' * 40 if 'rev-parse' in command else '1234567890'
                            elif builder.PFPDF in command:
                                text = 'pfpdf 0.7.0'
                                if '--output' in command:
                                    Path(command[command.index('--output')+1]).write_bytes(b'%PDF-test')
                                    self.assertEqual(kwargs['env']['SOURCE_DATE_EPOCH'], '1234567890')
                            else:
                                Path(command[5]).write_text('# Prepared', encoding='utf-8')
                            return subprocess.CompletedProcess(command, 0, stdout=text, stderr='')
                        which_calls = []
                        def which(name):
                            which_calls.append(name)
                            return str(base / 'conflicting-julia.exe') if explicit and name == 'julia' else \
                                str(selected) if name == 'julia' else name
                        args = ['builder', '--work-dir', str(work), '--output', str(output),
                                '--node-modules', str(base), '--chromium', str(browser), '--language', language,
                                '--mermaid-js', str(mermaid), '--pfpdf-template', fixture_pdf_template(base)]
                        if explicit:
                            args.extend(['--julia', str(selected)])
                        if prepare_only:
                            args.append('--prepare-only')
                        original_epoch = os.environ.get('SOURCE_DATE_EPOCH')
                        with patch.object(builder.sys, 'argv', args), \
                                patch.object(builder.shutil, 'which', side_effect=which), \
                                patch.object(builder, 'run_command', side_effect=run), \
                                patch.object(builder, 'digest', digest_with_fixture_manifest), \
                                patch.object(builder, 'MERMAID_SHA256', real_digest(mermaid)):
                            builder.main()
                        manifest = json.loads((work / 'build-manifest.json').read_text(encoding='utf-8'))
                        doc = json.loads((work / 'documenter-manifest.json').read_text(encoding='utf-8'))
                        identity = {'path': str(selected.resolve()), 'sha256': real_digest(selected),
                                    'version': 'julia version selected'}
                        self.assertEqual(manifest['mermaid_js'],
                                         {'path': str(mermaid.resolve()), 'sha256': real_digest(mermaid)})
                        prepare = [c for c, _ in calls if len(c) > 1 and c[1] == str(ROOT / 'docs/pdf/render.mjs')]
                        self.assertEqual(len(prepare), 1)
                        self.assertEqual(prepare[0][-2:], ['--mermaid-js', str(mermaid.resolve())])
                        self.assertEqual(manifest['julia_executable'], identity)
                        self.assertEqual(doc['julia_executable'], identity)
                        self.assertEqual(which_calls.count('julia'), 0 if explicit else 1)
                        launches = [c for c, _ in calls if c[0] == str(selected.resolve())]
                        self.assertEqual(len(launches), 2)
                        self.assertEqual(doc['command'], launches[1])
                        self.assertEqual(manifest['language'], language)
                        self.assertEqual(manifest['build_status'], 'NOT_RUN' if prepare_only else 'PASS')
                        self.assertEqual(manifest['output_sha256'], None if prepare_only else real_digest(output))
                        self.assertEqual(sum(builder.PFPDF in c for c, _ in calls), 0 if prepare_only else 2)
                        self.assertEqual(os.environ.get('SOURCE_DATE_EPOCH'), original_epoch)

class BoundedPipelineTests(unittest.TestCase):
    def fixture(self, base, *, fail=None, prepare_only=False, content=b'%PDF-fixture', drift=False, mutation=None):
        work, output = base/'work', base/'out.pdf'
        browser = base/'browser'
        browser.write_bytes(b'browser')
        calls = []
        changed = [False]
        def fixture_digest(path):
            if changed[0] and path == builder.ROOT/'docs/make.jl': return 'changed-input-hash'
            return digest_with_fixture_manifest(path)
        def run(command, **kwargs):
            stage = Path(kwargs['log'].name).name.split('-command-')[0]
            calls.append((stage,command,kwargs['deadline'],kwargs['cleanup_seconds']))
            kwargs['log'].write(b'partial-out\xff\x80partial-err')
            kwargs['log'].flush()
            kwargs['evidence'].update(pid=123,containment='fixture',cleanup_seconds=.1,cleanup_errors=[])
            if fail and stage==fail[0]:
                if fail[1]=='EXIT_NONZERO':
                    return subprocess.CompletedProcess(command,7,stdout='',stderr='')
                if fail[1]=='EXIT_NONZERO_THEN_CLEANUP_FAILED':
                    # The runner reports a cleanup failure after observing exit 7.
                    kwargs['evidence'].update(returncode=7,cleanup_errors=['secondary cleanup error'])
                    raise builder.CommandFailure('CLEANUP_FAILED',command,kwargs['evidence'],'injected')
                kwargs['evidence']['cleanup_errors'] = ['secondary cleanup error']
                if fail[1]=='INTERRUPTED':
                    raise KeyboardInterrupt()
                raise builder.CommandFailure(fail[1],command,kwargs['evidence'],'injected')
            text = ''
            if command[-1]=='--version':
                text = 'pfpdf 0.7.0' if builder.PFPDF in command else 'julia version fixture'
            elif command[0]=='git':
                text = '1234567890'
            elif stage=='documenter':
                for source in builder.DOCS.rglob('*.md'):
                    html = work/'documenter-html'/source.relative_to(builder.DOCS).with_suffix('.html')
                    html.parent.mkdir(parents=True,exist_ok=True)
                    html.write_text('<article>fixture</article>',encoding='utf-8')
            elif stage=='prepare':
                Path(command[5]).write_text('# Prepared',encoding='utf-8')
                if drift == 'input':
                    changed[0] = True
                elif drift:
                    browser.write_bytes(b'changed')
            elif '--output' in command:
                Path(command[command.index('--output')+1]).write_bytes(content)
            return subprocess.CompletedProcess(command,0,stdout=text if kwargs['text'] else text.encode(),stderr='' if kwargs['text'] else b'')
        args = ['builder','--work-dir',str(work),'--output',str(output),'--node-modules',str(base),
                '--chromium',str(browser),'--julia',builder.sys.executable,
                '--pfpdf-template',fixture_pdf_template(base)]
        if prepare_only:
            args.append('--prepare-only')
        error = None
        with patch.object(builder.sys,'argv',args),patch.object(builder,'run_command',side_effect=run), \
                patch.object(builder,'prepare_sources',return_value=(work,{})), \
                patch.object(builder,'digest',side_effect=fixture_digest):
            with mutation if mutation else patch.object(builder,'PFPDF',builder.PFPDF):
                try:
                    builder.main()
                except (SystemExit,KeyboardInterrupt) as caught:
                    error = caught
        manifest = json.loads((work/'build-manifest.json').read_text(encoding='utf-8'))
        return manifest, calls, error, output

    def test_invalid_deadlines_have_no_side_effects(self):
        for name in ('documenter','prepare','render'):
            for value in ('0','-1','nan','inf','-inf'):
                with self.subTest(name=name,value=value),tempfile.TemporaryDirectory() as tmp:
                    base = Path(tmp)
                    args = ['builder','--work-dir',str(base/'work'),'--node-modules',str(base),
                            '--chromium',str(base/'missing'),'--'+name+'-timeout-seconds',value]
                    with patch.object(builder.sys,'argv',args),patch.object(builder,'run_command') as run:
                        with self.assertRaises(SystemExit): builder.main()
                    run.assert_not_called()
                    self.assertFalse((base/'work').exists())

    def test_defaults_normal_three_and_prepare_two_stages(self):
        for only in (False,True):
            with self.subTest(prepare_only=only),tempfile.TemporaryDirectory() as tmp:
                m,calls,error,out = self.fixture(Path(tmp),prepare_only=only)
                self.assertIsNone(error)
                self.assertEqual([m['stages'][n]['limit_seconds'] for n in ('documenter','prepare','render')],[900,300,900])
                self.assertEqual([m['stages'][n]['status'] for n in ('documenter','prepare','render')],['PASS','PASS','NOT_RUN' if only else 'PASS'])
                self.assertEqual(m['preparation_status'],'PASS')
                render_commands = [command for stage,command,_,_ in calls
                                   if stage == 'render' and '--template' in command]
                if only:
                    self.assertIsNone(m['template'])
                    self.assertEqual(render_commands, [])
                else:
                    template = Path(tmp).resolve() / 'carmine-technical'
                    self.assertEqual(len(render_commands), 1)
                    self.assertEqual(render_commands[0][-2:], ['--template', str(template)])
                    self.assertEqual(m['template'], {'path': str(template), 'sha256': {
                        path.name: real_digest(path) for path in template.iterdir()
                    }})
                self.assertEqual(out.exists(),not only)
                self.assertEqual(sum(builder.PFPDF in c[1] for c in calls),0 if only else 2)
                self.assertEqual(m['output_sha256'],None if only else real_digest(out))
                for stage in ('documenter','prepare','render'):
                    selected = [c for c in calls if c[0]==stage]
                    self.assertLessEqual(len({c[2] for c in selected}),1)
                    self.assertEqual([c[3] for c in selected],sorted([c[3] for c in selected],reverse=True))

    def test_first_failure_partial_binary_logs_and_downstream_not_run(self):
        names = ['documenter','prepare','render']
        for stage in names:
            for kind in ('TIMEOUT','START_ERROR','EXIT_NONZERO','INTERRUPTED'):
                with self.subTest(stage=stage,kind=kind),tempfile.TemporaryDirectory() as tmp:
                    base = Path(tmp)
                    m,calls,error,out = self.fixture(base,fail=(stage,kind))
                    self.assertIsNotNone(error)
                    self.assertEqual(m['build_status'],'FAIL')
                    self.assertIsNone(m['output_sha256'])
                    if kind!='INTERRUPTED': self.assertEqual(m['failure']['kind'],kind)
                    self.assertFalse(out.exists())
                    self.assertIn(b'partial-out\xff\x80partial-err',Path(m['stages'][stage]['log']).read_bytes())
                    for later in names[names.index(stage)+1:]: self.assertEqual(m['stages'][later]['status'],'NOT_RUN')
                    if kind in ('TIMEOUT','START_ERROR','INTERRUPTED'):
                        self.assertEqual(m['stages'][stage]['cleanup_errors'],['secondary cleanup error'])

    def test_deadline_zero_and_late_zero_exit_are_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = builder.Stage('prepare',1,Path(tmp),'prepare.log')
            clock = [0.0]
            def run(*args,**kwargs):
                clock[0] = 2
                return subprocess.CompletedProcess(args[0],0,stdout=b'',stderr=b'')
            with patch.object(builder.time,'monotonic',side_effect=lambda:clock[0]),patch.object(builder,'run_command',side_effect=run) as launched:
                with self.assertRaises(builder.CommandFailure) as failure:
                    with stage: stage.run(['fixture'])
                self.assertEqual(failure.exception.kind,'TIMEOUT')
                self.assertEqual(launched.call_count,1)
                with self.assertRaises(builder.CommandFailure): stage.run(['must-not-launch'])
                self.assertEqual(launched.call_count,1)

    def test_failed_manifest_retains_acquired_probes_and_nulls_missing_values(self):
        for stage in ('documenter','prepare','render'):
            with self.subTest(stage=stage),tempfile.TemporaryDirectory() as tmp:
                m,_,error,_ = self.fixture(Path(tmp),fail=(stage,'START_ERROR'))
                self.assertIsNotNone(error)
                self.assertEqual(m['julia_executable']['path'],str(Path(builder.sys.executable).resolve()))
                self.assertIsNone(m['pfpdf_version'])
                if stage=='documenter':
                    self.assertIsNone(m['julia'])
                    self.assertIsNone(m['source_date_epoch'])
                    self.assertIsNone(m['prepared_sha256'])
                else:
                    self.assertEqual(m['julia'],'julia version fixture')
                    self.assertEqual(m['source_date_epoch'],'1234567890')
                    self.assertGreater(len(m['inputs']),30)
                    self.assertIsNotNone(m['chromium_sha256'])
                    self.assertEqual(m['prepared_sha256'] is None,stage=='prepare')

    def test_posix_owned_group_term_then_kill_and_root_wait_contract(self):
        with tempfile.TemporaryDirectory() as tmp:
            clock = [0.0]
            dead = [False]
            process = Mock(pid=123)
            process.wait.return_value = 0
            signals = []
            def killpg(pid, sig):
                self.assertEqual(pid,123)
                if dead[0]: raise ProcessLookupError()
                if sig:
                    signals.append(sig)
                    if sig==9: dead[0]=True
            def now():
                clock[0]+=.1
                return clock[0]
            with patch.object(builder.subprocess,'Popen',return_value=process) as spawn, \
                    patch.object(builder.os,'killpg',side_effect=killpg,create=True), \
                    patch.object(builder.signal,'SIGKILL',9,create=True), \
                    patch.object(builder.time,'monotonic',side_effect=now),patch.object(builder.time,'sleep'), \
                    (Path(tmp)/'log').open('w+b') as log:
                record = {}
                result = builder.posix_run(['fixture'],log,100,evidence=record)
                self.assertEqual(result.returncode,0)
                self.assertTrue(spawn.call_args.kwargs['start_new_session'])
                self.assertEqual(signals,[builder.signal.SIGTERM,9])
                self.assertTrue(record['group_empty'])
                self.assertLessEqual(record['cleanup_seconds'],5)
                self.assertEqual(process.wait.call_count,2)

    def test_invalid_pending_and_browser_drift_never_publish(self):
        for options,kind in [({'content':b'%PDF-'},'INVALID_OUTPUT'),({'content':b'html'},'INVALID_OUTPUT'),({'drift':True},'INPUT_CHANGED'),({'drift':'input'},'INPUT_CHANGED')]:
            with self.subTest(options=options),tempfile.TemporaryDirectory() as tmp:
                m,_,error,out = self.fixture(Path(tmp),**options)
                self.assertIsNotNone(error)
                self.assertEqual(m['failure']['kind'],kind)
                self.assertFalse(out.exists())
                self.assertEqual(list(out.parent.glob('*.pending.pdf')),[])

    def test_git_probes_share_deadline_and_only_show_allows_nonzero(self):
        for broken_remote in (False,True):
            with self.subTest(broken_remote=broken_remote),tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                docs = root/'docs/src'
                docs.mkdir(parents=True)
                source = docs/'book.md'
                source.write_text('[other](../../other.md)',encoding='utf-8')
                (root/'other.md').write_text('other',encoding='utf-8')
                work = root/'work'
                work.mkdir()
                deadlines = []
                def run(command,**kwargs):
                    deadlines.append(kwargs['deadline'])
                    if 'rev-parse' in command: text = 'a'*40
                    elif 'get-url' in command: text = 'git@github.com:example/docs.git'
                    else: text = 'origin'
                    code = 1 if command[-1]=='remote' and broken_remote or command[-2]=='show' else 0
                    return subprocess.CompletedProcess(command,code,stdout=text if kwargs['text'] else text.encode(),stderr='')
                stage = builder.Stage('documenter',900,work,'documenter.log')
                with patch.object(builder,'ROOT',root),patch.object(builder,'DOCS',docs),patch.object(builder,'run_command',side_effect=run):
                    try:
                        with stage:
                            _,mapping = builder.prepare_sources([source],[],work,stage)
                    except builder.CommandFailure as error:
                        self.assertTrue(broken_remote)
                        self.assertEqual(error.kind,'EXIT_NONZERO')
                    else:
                        self.assertFalse(broken_remote)
                        self.assertFalse(mapping['links'][0]['exact_committed_target'])
                        self.assertTrue(stage.record['commands'][-1]['expected_nonzero'])
                self.assertEqual(len(set(deadlines)),1)

    def test_output_race_and_hardlink_refusal_preserve_other_output(self):
        for race in (False,True):
            with self.subTest(race=race),tempfile.TemporaryDirectory() as tmp:
                def link(src,dst):
                    if race: Path(dst).write_bytes(b'third-party')
                    raise OSError('link unavailable')
                m,_,error,out = self.fixture(Path(tmp),mutation=patch.object(builder.os,'link',side_effect=link))
                self.assertIsNotNone(error)
                self.assertEqual(m['build_status'],'FAIL')
                self.assertIsNone(m['output_sha256'])
                self.assertEqual(out.read_bytes() if out.exists() else None,b'third-party' if race else None)

    def test_success_manifest_failure_rolls_back_only_owned_output(self):
        write = Path.write_text
        for replacement in (False,True):
            with self.subTest(replacement=replacement),tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp)/'out.pdf'
                def write_text(path,text,*args,**kwargs):
                    if path.name=='build-manifest.json' and json.loads(text)['build_status']=='PASS':
                        if replacement:
                            out.unlink()
                            out.write_bytes(b'third-party')
                        raise OSError('success manifest refused')
                    return write(path,text,*args,**kwargs)
                m,_,error,out = self.fixture(Path(tmp),mutation=patch.object(Path,'write_text',write_text))
                self.assertIsNotNone(error)
                self.assertEqual(m['build_status'],'FAIL')
                self.assertIsNone(m['output_sha256'])
                self.assertEqual(out.read_bytes() if out.exists() else None,b'third-party' if replacement else None)
                self.assertEqual(bool(m['cleanup_errors']),replacement)

    def test_pending_unlink_failure_rolls_back_publication_and_reports_residual(self):
        unlink = Path.unlink
        with tempfile.TemporaryDirectory() as tmp:
            def remove(path,*args,**kwargs):
                if path.name.endswith('.pending.pdf'): raise OSError('injected pending unlink failure')
                return unlink(path,*args,**kwargs)
            m,_,error,out = self.fixture(Path(tmp),mutation=patch.object(Path,'unlink',remove))
            self.assertIsNotNone(error)
            self.assertFalse(out.exists())
            self.assertTrue(m['cleanup_errors'])

    def test_manifest_keeps_exit7_primary_with_cleanup_failure(self):
        """[injected] Manifest failure stays EXIT_NONZERO/7 when the runner later reports cleanup failure."""
        for stage in ('documenter','prepare','render'):
            with self.subTest(stage=stage),tempfile.TemporaryDirectory() as tmp:
                m,_,error,out = self.fixture(Path(tmp),fail=(stage,'EXIT_NONZERO_THEN_CLEANUP_FAILED'))
                self.assertIsNotNone(error)
                self.assertEqual(m['failure']['kind'],'EXIT_NONZERO')
                self.assertEqual(m['failure']['exit_code'],7)
                self.assertEqual(m['failure']['cleanup_errors'],['secondary cleanup error'])
                self.assertEqual(m['stages'][stage]['failure']['kind'],'EXIT_NONZERO')
                self.assertEqual(m['stages'][stage]['cleanup_errors'],['secondary cleanup error'])
                self.assertIsNone(m['output_sha256'])
                self.assertFalse(out.exists())


def containment_control(base, mode):
    base = Path(base)
    api = builder.WindowsAPI()
    record = {}
    held = []
    oracle = []
    monitor_errors = []
    tree = base / 'tree.py'
    tree.write_text('''import os,sys,time,subprocess
from pathlib import Path
base=Path(sys.argv[1]); role=int(sys.argv[2]); mode=sys.argv[3]
if role<2:
    subprocess.Popen([sys.executable,'-B',__file__,str(base),str(role+1),mode])
(base/('ready'+str(role))).write_text(str(os.getpid()))
while not (base/'go').exists(): time.sleep(.005)
os.write(1,b'partial-out\\xff'); os.write(2,b'partial-err\\x80')
if role==0 and mode!='timeout': sys.exit(7 if mode=='nonzero' else 0)
time.sleep(30)
''', encoding='utf-8', newline='\n')
    def monitor():
        try:
            stop = time.monotonic()+5
            while not all((base/f'ready{i}').exists() for i in range(3)):
                if time.monotonic()>stop:
                    raise RuntimeError('tree readiness timeout')
                time.sleep(.005)
            for i in range(3):
                pid = int((base/f'ready{i}').read_text())
                handle = api.checked('OpenProcess', 0x100001, False, pid)
                held.append((pid, handle))
            (base/'go').write_text('ready')
        except BaseException as error:
            monitor_errors.append(str(error))
    thread = None
    expected = None
    original_checked, original_close = api.checked, api.close
    if mode in ('timeout', 'success', 'nonzero'):
        thread = threading.Thread(target=monitor)
        thread.start()
        command = [builder.sys.executable, '-B', str(tree), str(base), '0', mode]
        expected = 'TIMEOUT' if mode=='timeout' else None
    elif mode == 'normal':
        command = [builder.sys.executable, '-B', '-c', 'print("normal")']
    elif mode == 'cmd':
        target = base / 'quoted path 日本語 & tools.cmd'
        args = ['space value', '日本語', 'a&b|c<d>e^f!g(h)']
        receiver = base / 'receiver.py'
        receiver.write_text('import json,sys; print(json.dumps(sys.argv[1:],ensure_ascii=True))', encoding='utf-8')
        target.write_text('@echo off\n"'+builder.sys.executable+'" "'+str(receiver)+'" %*\n', encoding='utf-8')
        command = [str(target), *args]
    else:
        command = [builder.sys.executable, '-B', '-c', 'import time; time.sleep(30)']
        expected = 'CLEANUP_FAILED' if mode=='close' else 'START_ERROR'
        def checked(name, *args):
            fail = {'assign':'AssignProcessToJobObject','start':'CreateProcessW'}.get(mode)
            if name == fail:
                raise OSError('injected '+name)
            return original_checked(name, *args)
        api.checked = checked
        if mode == 'resume':
            api.k.ResumeThread = lambda _: 0xffffffff
        if mode == 'close':
            def close(handle):
                original_close(handle)
                if not record.get('injected_close'):
                    record['injected_close'] = True
                    raise OSError('injected close report after actual handle release')
            api.close = close
            command = [builder.sys.executable, '-B', '-c', 'pass']
    failure = None
    try:
        with (base/'binary.log').open('wb') as log:
            try:
                result = builder.windows_run(command, log, time.monotonic()+(1.5 if mode=='timeout' else 8), evidence=record, api=api)
                record['observed_exit'] = result.returncode
            except builder.CommandFailure as error:
                failure = error.kind
        if thread:
            thread.join(5)
        if monitor_errors:
            raise RuntimeError(monitor_errors)
        for pid, handle in held:
            exited = api.k.WaitForSingleObject(handle, max(0, int((record['cleanup_deadline']-time.monotonic())*1000))) == 0
            oracle.append({'pid':pid,'handle':int(handle),'exited':exited})
            if not exited:
                original_checked('TerminateProcess', handle, 1)
                api.k.WaitForSingleObject(handle, 1000)
                raise RuntimeError('descendant survived cleanup')
        if failure != expected:
            raise RuntimeError(f'expected {expected}, got {failure}')
        if record.get('active_processes') != 0:
            raise RuntimeError('active process count not zero')
        if record['cleanup_errors'] and mode!='close':
            raise RuntimeError(record['cleanup_errors'])
        if mode in ('success','nonzero') and record['observed_exit'] != (7 if mode=='nonzero' else 0):
            raise RuntimeError('wrong exit status')
        if mode=='assign' and record['resume_count'] != 0:
            raise RuntimeError('failed assignment resumed root')
        data = (base/'binary.log').read_bytes()
        if held and (b'partial-out\xff' not in data or b'partial-err\x80' not in data):
            raise RuntimeError('binary partial output missing')
        if mode=='cmd' and json.loads(data.decode('utf-8').strip()) != args:
            raise RuntimeError('cmd arguments changed')
        record.update(status='PASS',failure_kind=failure,oracle=oracle,readiness_count=len(held),injected=mode in ('assign','resume','start','close'))
    finally:
        for _, handle in held:
            original_close(handle)
        (base/'result.json').write_text(json.dumps(record,indent=2)+'\n',encoding='utf-8',newline='\n')


@unittest.skipUnless(os.name == 'nt', 'Windows Job controls require Windows')
class WindowsContainmentTests(unittest.TestCase):
    def control(self, mode):
        base = ROOT / '.tmp/2026-11-13-issues-2026-11-12e/E08/gate' / ('optimized' if not __debug__ else 'normal') / (mode+'-'+uuid.uuid4().hex)
        base.mkdir(parents=True)
        command = [builder.sys.executable,'-B',*(['-O'] if not __debug__ else []),'-c',
                   'from scripts.test_build_documentation_pdf import containment_control; containment_control('+repr(str(base))+','+repr(mode)+')']
        outer = {}
        with (base/'outer.log').open('wb') as log:
            result = builder.windows_run(command,log,time.monotonic()+20,cwd=ROOT,evidence=outer)
        (base/'outer.json').write_text(json.dumps(outer,indent=2)+'\n',encoding='utf-8',newline='\n')
        self.assertEqual(result.returncode,0,(base/'outer.log').read_bytes())
        inner = json.loads((base/'result.json').read_text(encoding='utf-8'))
        self.assertEqual(inner['status'],'PASS')
        self.assertEqual(outer['active_processes'],0)
        self.assertLessEqual(inner['cleanup_seconds'],5.1)

    def test_timeout_tree(self): self.control('timeout')
    def test_normal_root_success(self): self.control('normal')
    def test_root_exits_zero_tree(self): self.control('success')
    def test_root_exits_nonzero_tree(self): self.control('nonzero')
    def test_assignment_failure_never_resumes(self): self.control('assign')
    def test_resume_failure_cleans_suspended_root(self): self.control('resume')
    def test_start_failure(self): self.control('start')
    def test_close_failure_is_reported(self): self.control('close')
    def test_hidden_cmd_argument_round_trip(self): self.control('cmd')


# E26: first-failure precedence and the shared per-stage cleanup budget.
# Every docstring starts with [real] (an actual Windows process) or [injected]
# (fake clock, fake kernel32 or mocked POSIX calls; no OS behavior is claimed).

class FakeClock:
    def __init__(self, now=1000.0):
        self.now, self.sleeps = now, []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds


class CleanupBudgetStageTests(unittest.TestCase):
    """Injected command outcomes through the real Stage, cleanup_overrun and command_result."""

    @contextlib.contextmanager
    def harness(self):
        clock, allowances, specs = FakeClock(), [], []
        def fake_run(command, *, log, deadline, cwd=None, env=None, text=False, evidence=None, cleanup_seconds=5):
            spec = specs.pop(0)
            allowances.append(cleanup_seconds)
            log.write(b'partial\xff')
            evidence.update(command=list(map(str,command)),containment='injected',cleanup_errors=list(spec.get('errors',())))
            clock.now += spec.get('work',0)
            failure = spec.get('failure')
            if failure is None and clock.now >= deadline:
                failure = TimeoutError('command exited after deadline')
            started = clock.now
            clock.now += spec.get('cleanup',0)
            evidence.update(returncode=spec.get('code',0),cleanup_seconds=clock.now-started)
            builder.cleanup_overrun(evidence,cleanup_seconds)
            result = builder.command_result(command,evidence,failure,evidence['returncode'])
            out = spec.get('stdout','')
            return subprocess.CompletedProcess(command,result.returncode,stdout=out if text else out.encode(),stderr='' if text else b'')
        with tempfile.TemporaryDirectory() as tmp, patch.object(builder.time,'monotonic',clock.monotonic), \
                patch.object(builder.time,'sleep',clock.sleep), patch.object(builder,'run_command',side_effect=fake_run) as launched:
            yield SimpleNamespace(clock=clock,allowances=allowances,specs=specs,launched=launched,work=Path(tmp))

    def stage_outcome(self, h, commands, *, limit=30, name='documenter'):
        stage = builder.Stage(name,limit,h.work,name+'.log')
        error = None
        try:
            with stage:
                for spec, allowed in commands:
                    h.specs.append(spec)
                    stage.run(['injected',str(len(stage.record['commands']))],allowed_nonzero=allowed)
        except builder.CommandFailure as caught:
            error = caught
        return error, stage

    def test_timeout_with_cleanup_error_or_overrun_keeps_timeout(self):
        """[injected] TIMEOUT stays primary when cleanup also fails or overruns five seconds."""
        for spec in (dict(failure=TimeoutError('injected timeout'),errors=['injected close failure'],cleanup=.1),
                     dict(failure=TimeoutError('injected timeout'),cleanup=5.2),
                     dict(work=31,cleanup=5.2)):
            with self.subTest(spec=spec),self.harness() as h:
                error, stage = self.stage_outcome(h,[(spec,False)])
                self.assertEqual(error.kind,'TIMEOUT')
                self.assertIn('cleanup failed',str(error))
                self.assertEqual(stage.record['status'],'FAIL')
                self.assertEqual(stage.record['failure']['kind'],'TIMEOUT')
                self.assertTrue(stage.record['failure']['cleanup_errors'])
                if spec['cleanup']>5:
                    self.assertGreater(stage.record['cleanup_seconds'],5)
                    self.assertTrue(stage.record['commands'][0]['cleanup_budget_exhausted'])

    def test_start_error_with_cleanup_error_keeps_start_error(self):
        """[injected] START_ERROR stays primary when cleanup also fails or overruns."""
        for spec in (dict(failure=OSError('injected CreateProcessW'),code=None,errors=['injected job close failure']),
                     dict(failure=OSError('injected CreateProcessW'),code=None,cleanup=5.2)):
            with self.subTest(spec=spec),self.harness() as h:
                error, stage = self.stage_outcome(h,[(spec,False)])
                self.assertEqual(error.kind,'START_ERROR')
                self.assertIn('injected CreateProcessW',str(error))
                self.assertEqual(stage.record['failure']['kind'],'START_ERROR')
                self.assertIsNone(stage.record['failure']['exit_code'])
                self.assertTrue(stage.record['cleanup_errors'])

    def test_unexpected_nonzero_with_cleanup_failure_stays_exit_nonzero(self):
        """[injected] Exit 7 stays EXIT_NONZERO/7 with cleanup error or overrun appended."""
        for spec in (dict(code=7,errors=['injected close report']),dict(code=7,cleanup=5.2)):
            with self.subTest(spec=spec),self.harness() as h:
                error, stage = self.stage_outcome(h,[(spec,False)])
                self.assertEqual(error.kind,'EXIT_NONZERO')
                self.assertEqual(error.evidence['returncode'],7)
                self.assertIn('cleanup failed',str(error))
                self.assertEqual(stage.record['failure']['kind'],'EXIT_NONZERO')
                self.assertEqual(stage.record['failure']['exit_code'],7)
                self.assertTrue(stage.record['failure']['cleanup_errors'])

    def test_allowed_nonzero_git_probe_and_cleanup_outcomes(self):
        """[injected] Allowed git show nonzero stays expected; with cleanup failure it is CLEANUP_FAILED keeping the code."""
        for errors in ((),('injected close failure',)):
            with self.subTest(errors=errors),self.harness() as h:
                root = h.work/'repo'
                docs = root/'docs/src'
                docs.mkdir(parents=True)
                source = docs/'book.md'
                source.write_text('[other](../../other.md)',encoding='utf-8')
                (root/'other.md').write_text('other',encoding='utf-8')
                work = h.work/'work'
                work.mkdir()
                h.specs.extend([dict(stdout='a'*40),dict(stdout='origin'),dict(stdout='git@github.com:example/docs.git'),
                                dict(code=128,errors=errors)])
                stage = builder.Stage('documenter',900,work,'documenter.log')
                error = None
                with patch.object(builder,'ROOT',root),patch.object(builder,'DOCS',docs):
                    try:
                        with stage:
                            _,mapping = builder.prepare_sources([source],[],work,stage)
                    except builder.CommandFailure as caught:
                        error = caught
                show = stage.record['commands'][-1]
                self.assertEqual(show['command'][-2],'show')
                self.assertEqual(show['returncode'],128)
                self.assertTrue(show['expected_nonzero'])
                if errors:
                    self.assertEqual(error.kind,'CLEANUP_FAILED')
                    self.assertEqual(stage.record['failure']['exit_code'],128)
                else:
                    self.assertIsNone(error)
                    self.assertEqual(stage.record['status'],'PASS')
                    self.assertFalse(mapping['links'][0]['exact_committed_target'])
        with self.harness() as h:
            error, stage = self.stage_outcome(h,[(dict(code=1,cleanup=5.2),True)])
            self.assertEqual(error.kind,'CLEANUP_FAILED')
            self.assertEqual(stage.record['failure']['exit_code'],1)

    def test_cumulative_cleanup_across_commands_fails_without_renewal(self):
        """[injected] Cleanup is charged across commands; each under five seconds still fails in total."""
        for cleanups, allowances, failing in (([2.0,2.0,2.0],[5.0,3.0,1.0],3),([3.0,2.5],[5.0,2.0],2),
                                               ([1.0,1.0,1.0,1.0],[5.0,4.0,3.0,2.0],None)):
            with self.subTest(cleanups=cleanups),self.harness() as h:
                error, stage = self.stage_outcome(h,[(dict(cleanup=c),False) for c in cleanups])
                self.assertEqual(h.allowances,allowances)
                self.assertEqual(stage.record['cleanup_seconds'],sum(cleanups))
                if failing is None:
                    self.assertIsNone(error)
                    self.assertEqual(stage.record['status'],'PASS')
                else:
                    self.assertEqual(error.kind,'CLEANUP_FAILED')
                    self.assertEqual(h.launched.call_count,failing)
                    self.assertEqual(stage.record['status'],'FAIL')
                    self.assertIn('cleanup budget exhausted',stage.record['cleanup_errors'][-1])

    def test_exact_zero_and_negative_remaining_cleanup_budget(self):
        """[injected] Exactly 5 s exhausts the budget; none remaining launches nothing; overrun is not clamped."""
        with self.harness() as h:
            error, stage = self.stage_outcome(h,[(dict(cleanup=2.5),False),(dict(cleanup=2.499),False)])
            self.assertIsNone(error)
            self.assertGreater(stage.record['cleanup_remaining_seconds'],0)
        with self.harness() as h:
            stage = builder.Stage('prepare',30,h.work,'prepare.log')
            failures = []
            with self.assertRaises(builder.CommandFailure) as final:
                with stage:
                    for cleanup in (2.5,2.5):
                        h.specs.append(dict(cleanup=cleanup))
                        try:
                            stage.run(['injected'])
                        except builder.CommandFailure as caught:
                            failures.append(caught.kind)
                    with self.assertRaises(builder.CommandFailure) as skipped:
                        stage.run(['must-not-launch'])
            self.assertEqual(failures,['CLEANUP_FAILED'])
            self.assertEqual(stage.cleanup_remaining,0.0)
            self.assertEqual(skipped.exception.kind,'CLEANUP_FAILED')
            self.assertEqual(h.launched.call_count,2)
            self.assertEqual(stage.record['commands'][-1]['launch_skipped'],'stage cleanup budget exhausted')
            self.assertGreater(min(h.allowances),0)
            self.assertEqual(final.exception.kind,'CLEANUP_FAILED')
            self.assertEqual(stage.record['status'],'FAIL')
        with self.harness() as h:
            error, stage = self.stage_outcome(h,[(dict(cleanup=5.2),False)])
            self.assertEqual(error.kind,'CLEANUP_FAILED')
            self.assertGreater(stage.record['cleanup_seconds'],5.2-1e-9)
            self.assertLess(stage.record['cleanup_remaining_seconds'],0)
            self.assertEqual(h.allowances,[5.0])

    def test_only_a_new_stage_resets_the_cleanup_budget(self):
        """[injected] Command boundaries never renew the budget; the next stage starts with five seconds."""
        with self.harness() as h:
            first_error, first = self.stage_outcome(h,[(dict(cleanup=2.0),False),(dict(cleanup=2.0),False)],name='documenter')
            second_error, second = self.stage_outcome(h,[(dict(cleanup=2.0),False)],name='prepare')
            self.assertIsNone(first_error)
            self.assertIsNone(second_error)
            self.assertEqual(h.allowances,[5.0,3.0,5.0])
            self.assertEqual(first.record['cleanup_remaining_seconds'],1.0)
            self.assertEqual(second.record['cleanup_remaining_seconds'],3.0)

    def test_work_deadline_and_cleanup_allowance_are_recorded_separately(self):
        """[injected] A late exit 0 is TIMEOUT with the cleanup allowance intact; closure cannot erase it."""
        for errors in ((),('injected close failure',)):
            with self.subTest(errors=errors),self.harness() as h:
                error, stage = self.stage_outcome(h,[(dict(work=2,cleanup=.5,errors=errors),False)],limit=1)
                entry = stage.record['commands'][0]
                self.assertEqual(error.kind,'TIMEOUT')
                self.assertEqual(stage.record['failure']['kind'],'TIMEOUT')
                self.assertEqual(entry['returncode'],0)
                self.assertEqual(entry['work_deadline'],stage.deadline)
                self.assertEqual(entry['stage_cleanup_allowance_seconds'],5.0)
                self.assertEqual(entry['cleanup_seconds'],.5)
                self.assertEqual(stage.record['cleanup_remaining_seconds'],4.5)
                self.assertEqual(stage.record['cleanup_errors'],list(errors))
        with self.harness() as h:
            error, stage = self.stage_outcome(h,[(dict(cleanup=5.2),False)],limit=30)
            self.assertEqual(error.kind,'CLEANUP_FAILED')
            self.assertEqual(stage.deadline,stage.started+30)
            self.assertLess(stage.record['elapsed_seconds'],stage.limit)


class PosixAccountingTests(unittest.TestCase):
    """POSIX code paths with mocked Popen/killpg and a fake clock; actual POSIX stays NOT_RUN."""

    def run_posix(self, commands, *, limit=30):
        clock, allowances, state = FakeClock(), [], dict(queue=[])
        def popen(command, **kwargs):
            spec = state['queue'].pop(0)
            state.update(spec=spec,dead=not (spec.get('stuck') or spec.get('timeout')),kill_cost=spec.get('kill_cost',0),waits=0)
            process = Mock(pid=4321)
            def wait(timeout=None):
                state['waits'] += 1
                state['wait_timeouts'].append(timeout)
                if state['waits']==1 and spec.get('timeout'):
                    clock.now += timeout
                    raise subprocess.TimeoutExpired(command,timeout)
                return spec.get('code',0)
            process.wait.side_effect = wait
            return process
        def killpg(pid, sig):
            clock.now += state['kill_cost']
            state['kill_cost'] = 0
            if state['dead'] and not state['spec'].get('stuck'):
                raise ProcessLookupError()
            if sig:
                state['dead'] = True
        original = builder.posix_run
        def runner(*args, **kwargs):
            allowances.append(kwargs['cleanup_seconds'])
            return original(*args, **kwargs)
        stage = None
        error = None
        state['wait_timeouts'] = []
        with tempfile.TemporaryDirectory() as tmp, patch.object(builder.subprocess,'Popen',side_effect=popen), \
                patch.object(builder.os,'killpg',side_effect=killpg,create=True), patch.object(builder.signal,'SIGKILL',9,create=True), \
                patch.object(builder.time,'monotonic',clock.monotonic), patch.object(builder.time,'sleep',clock.sleep), \
                patch.object(builder,'windows_run',runner), patch.object(builder,'posix_run',runner):
            stage = builder.Stage('render',limit,Path(tmp),'renderer.log')
            try:
                with stage:
                    for spec, allowed in commands:
                        state['queue'].append(spec)
                        stage.run(['posix-fixture'],allowed_nonzero=allowed)
            except builder.CommandFailure as caught:
                error = caught
        return error, stage, allowances, clock, state

    def test_posix_mocks_share_primary_and_cleanup_accounting(self):
        """[injected] POSIX runner keeps EXIT_NONZERO/TIMEOUT primary and charges the shared stage budget."""
        error, stage, _, clock, _ = self.run_posix([(dict(code=7,stuck=True),False)])
        self.assertEqual(error.kind,'EXIT_NONZERO')
        self.assertEqual(stage.record['failure']['exit_code'],7)
        self.assertIn('owned process group still exists',stage.record['cleanup_errors'])
        self.assertLessEqual(sum(clock.sleeps),5.0+1e-9)
        error, stage, _, clock, state = self.run_posix([(dict(code=0,kill_cost=5.2),False)])
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertGreater(stage.record['cleanup_seconds'],5)
        self.assertEqual(clock.sleeps,[])
        self.assertEqual(state['wait_timeouts'][-1],0)
        error, stage, _, _, _ = self.run_posix([(dict(timeout=True,stuck=True),False)],limit=2)
        self.assertEqual(error.kind,'TIMEOUT')
        self.assertTrue(stage.record['failure']['cleanup_errors'])
        error, stage, _, _, _ = self.run_posix([(dict(code=1),True)])
        self.assertIsNone(error)
        self.assertTrue(stage.record['commands'][0]['expected_nonzero'])
        error, stage, _, _, _ = self.run_posix([(dict(code=1,stuck=True),True)])
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertEqual(stage.record['failure']['exit_code'],1)
        error, stage, allowances, _, _ = self.run_posix([(dict(code=0,kill_cost=3.0),False),(dict(code=0,kill_cost=3.0),False)])
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertEqual(allowances,[5.0,2.0])
        self.assertEqual(stage.record['cleanup_seconds'],6.0)


class FakeKernel:
    """Injected kernel32 stand-in for windows_run: no process starts; call costs advance a fake clock."""

    def __init__(self, clock, *, exit_code=0, exit_after=0.0, costs=None, fail=(), close_errors=(), active=(0,), terminate_kills=True):
        real = builder.WindowsAPI()
        self.c, self.w = real.c, real.w
        self.Limits, self.Accounting, self.StartupEx, self.Process = real.Limits, real.Accounting, real.StartupEx, real.Process
        self.clock, self.costs, self.fail = clock, dict(costs or {}), set(fail)
        self.exit_code, self.exit_at, self.terminate_kills = exit_code, clock.now+exit_after, terminate_kills
        self.close_errors, self.active_counts = set(close_errors), list(active)
        self.calls, self.waits, self.closed = [], [], []
        self.k = SimpleNamespace(InitializeProcThreadAttributeList=lambda *a: 0, DeleteProcThreadAttributeList=lambda *a: None,
                                 ResumeThread=lambda thread: self.call('ResumeThread') or 1, WaitForSingleObject=self.wait)

    def call(self, name):
        self.calls.append(name)
        self.clock.now += self.costs.get(name,0)
        if name in self.fail:
            raise OSError('injected '+name)

    def checked(self, name, *args):
        self.call(name)
        if name == 'CreateJobObjectW':
            return 701
        if name == 'CreateProcessW':
            pi = args[-1]._obj
            pi.process, pi.thread, pi.pid = 702, 703, 4242
        elif name == 'GetExitCodeProcess':
            args[1]._obj.value = self.exit_code
        elif name in ('TerminateJobObject','TerminateProcess') and self.terminate_kills:
            self.exit_at = min(self.exit_at,self.clock.now)
        return 1

    def wait(self, handle, ms):
        self.waits.append(ms)
        if self.clock.now < self.exit_at:
            self.clock.now = min(self.exit_at,self.clock.now+ms/1000)
        return 0 if self.clock.now >= self.exit_at else 258

    def active(self, job):
        self.call('active')
        return self.active_counts.pop(0) if len(self.active_counts)>1 else self.active_counts[0]

    def close(self, handle):
        self.call('CloseHandle')
        self.closed.append(int(handle))
        if int(handle) in self.close_errors:
            raise OSError(f'injected close failure {int(handle)}')


@unittest.skipUnless(os.name == 'nt', 'windows_run and kernel32 structures require Windows')
class WindowsRunnerBudgetTests(unittest.TestCase):
    """Injected kernel32 results through the real windows_run cleanup sequence."""

    def run_fake(self, api, clock, *, deadline_after=10, allowance=5.0):
        record = {}
        error = None
        with tempfile.TemporaryDirectory() as tmp, patch.object(builder.time,'monotonic',clock.monotonic), \
                patch.object(builder.time,'sleep',clock.sleep), (Path(tmp)/'log').open('w+b') as log:
            try:
                builder.windows_run(['fake.exe'],log,clock.now+deadline_after,evidence=record,api=api,cleanup_seconds=allowance)
            except builder.CommandFailure as caught:
                error = caught
        return error, record

    def test_exhausted_budget_never_starts_another_blocking_wait(self):
        """[injected] A 6 s synchronous TerminateJobObject: zero-ms root poll, no sleeps, all handles closed, failure."""
        for active in (0,1):
            with self.subTest(active=active):
                clock = FakeClock()
                api = FakeKernel(clock,costs={'TerminateJobObject':6.0},active=(active,))
                error, record = self.run_fake(api,clock)
                self.assertEqual(error.kind,'CLEANUP_FAILED')
                self.assertEqual(record['returncode'],0)
                self.assertEqual(api.waits[-1],0)
                self.assertEqual(clock.sleeps,[])
                self.assertEqual(api.calls.count('active'),1)
                self.assertEqual(api.closed,[703,702,701])
                self.assertEqual(record['residual_handles'],[])
                self.assertEqual(record['active_processes'],active)
                self.assertGreaterEqual(record['cleanup_seconds'],6.0)
                self.assertTrue(record['cleanup_budget_exhausted'])
                self.assertEqual('Job still has active processes' in record['cleanup_errors'],bool(active))

    def test_root_wait_and_active_count_use_only_remaining_budget(self):
        """[injected] Root ignoring termination gets only the remaining 2000 ms; active-count polling stays within the allowance."""
        clock = FakeClock()
        api = FakeKernel(clock,exit_after=100,terminate_kills=False,active=(1,),fail={'AssignProcessToJobObject'})
        error, record = self.run_fake(api,clock,allowance=2.0)
        self.assertEqual(error.kind,'START_ERROR')
        self.assertNotIn('ResumeThread',api.calls)
        self.assertIn('TerminateProcess',api.calls)
        self.assertEqual(api.waits,[2000])
        self.assertEqual(record['cleanup_seconds'],2.0)
        self.assertIn('root wait failed',record['cleanup_errors'])
        self.assertIn('Job still has active processes',record['cleanup_errors'])
        self.assertEqual(clock.sleeps,[])
        self.assertEqual(api.closed,[703,702,701])
        self.assertTrue(record['cleanup_budget_exhausted'])
        for active, expected in (((1,),'CLEANUP_FAILED'),((1,1,1,0),None)):
            with self.subTest(active=active):
                clock = FakeClock()
                api = FakeKernel(clock,active=active)
                error, record = self.run_fake(api,clock,allowance=.5)
                self.assertEqual(error.kind if error else None,expected)
                self.assertLessEqual(sum(clock.sleeps),.5+1e-9)
                self.assertEqual(record['active_processes'],active[-1])
                self.assertEqual(api.closed,[703,702,701])

    def test_runner_timeout_and_late_exit_survive_closure_errors(self):
        """[injected] TIMEOUT (never exits, or exit 0 at the deadline) survives a reported close failure."""
        for exit_after, closes in ((100,()),(100,(703,)),(1.0,()),(1.0,(701,))):
            with self.subTest(exit_after=exit_after,closes=closes):
                clock = FakeClock()
                api = FakeKernel(clock,exit_after=exit_after,close_errors=closes)
                error, record = self.run_fake(api,clock,deadline_after=1)
                self.assertEqual(error.kind,'TIMEOUT')
                self.assertEqual(record['returncode'],0 if exit_after==1.0 else None)
                self.assertEqual(record['residual_handles'],list(closes))
                self.assertEqual(api.closed,[703,702,701])
                self.assertEqual('cleanup failed' in str(error),bool(closes))

    def test_start_failure_with_cleanup_error_keeps_start_error(self):
        """[injected] CreateProcessW failure stays START_ERROR when the Job close also fails."""
        clock = FakeClock()
        api = FakeKernel(clock,fail={'CreateProcessW'},close_errors={701})
        error, record = self.run_fake(api,clock)
        self.assertEqual(error.kind,'START_ERROR')
        self.assertIn('injected CreateProcessW',str(error))
        self.assertIn('injected close failure 701',record['cleanup_errors'])
        self.assertNotIn('ResumeThread',api.calls)
        self.assertEqual(api.closed,[701])
        runner = builder.windows_run
        clock = FakeClock()
        api = FakeKernel(clock,fail={'CreateProcessW'},close_errors={701})
        with tempfile.TemporaryDirectory() as tmp, patch.object(builder.time,'monotonic',clock.monotonic), \
                patch.object(builder.time,'sleep',clock.sleep), patch.object(builder,'windows_run',lambda *a,**k: runner(*a,**k,api=api)):
            stage = builder.Stage('prepare',30,Path(tmp),'prepare.log')
            with self.assertRaises(builder.CommandFailure) as caught:
                with stage:
                    stage.run(['fake.exe'])
        self.assertEqual(caught.exception.kind,'START_ERROR')
        self.assertEqual(stage.record['failure']['kind'],'START_ERROR')
        self.assertTrue(stage.record['failure']['cleanup_errors'])

    def test_stage_exit7_and_cumulative_closure_cost_with_fake_kernel(self):
        """[injected] Through Stage: exit 7 + close error is EXIT_NONZERO/7; closure costs accumulate across commands."""
        runner = builder.windows_run
        def stage_with(api, clock, count):
            with tempfile.TemporaryDirectory() as tmp, patch.object(builder.time,'monotonic',clock.monotonic), \
                    patch.object(builder.time,'sleep',clock.sleep), patch.object(builder,'windows_run',lambda *a,**k: runner(*a,**k,api=api)):
                stage = builder.Stage('render',30,Path(tmp),'renderer.log')
                error = None
                try:
                    with stage:
                        for _ in range(count):
                            stage.run(['fake.exe'])
                except builder.CommandFailure as caught:
                    error = caught
            return error, stage
        clock = FakeClock()
        error, stage = stage_with(FakeKernel(clock,exit_code=7,close_errors={703}),clock,1)
        self.assertEqual(error.kind,'EXIT_NONZERO')
        self.assertEqual(stage.record['failure']['exit_code'],7)
        self.assertEqual(stage.record['commands'][0]['residual_handles'],[703])
        clock = FakeClock()
        api = FakeKernel(clock,costs={'CloseHandle':1.8})
        error, stage = stage_with(api,clock,1)
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertEqual(api.closed,[703,702,701])
        self.assertGreater(stage.record['cleanup_seconds'],5)
        clock = FakeClock()
        api = FakeKernel(clock,costs={'CloseHandle':.9})
        error, stage = stage_with(api,clock,2)
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertEqual(len(stage.record['commands']),2)
        self.assertLess(stage.record['commands'][0]['cleanup_seconds'],5)
        self.assertLess(stage.record['commands'][1]['cleanup_seconds'],5)
        self.assertAlmostEqual(stage.record['commands'][1]['cleanup_allowance_seconds'],5-stage.record['commands'][0]['cleanup_seconds'])


@unittest.skipUnless(os.name == 'nt', 'actual Windows process regressions require Windows')
class WindowsFailureOrderTests(unittest.TestCase):
    """Ports of the immutable Vfy boundary probes (vfy-ninth/clean/boundary_probes.py)."""

    def probe(self, mode):
        base = ROOT/'.tmp/2026-11-13-issues-2026-11-12e/E26/gate'/('optimized' if not __debug__ else 'normal')/(mode+'-'+uuid.uuid4().hex)
        base.mkdir(parents=True)
        api = builder.WindowsAPI()
        actual_close, actual_checked = api.close, api.checked
        stage = builder.Stage(mode,30,base,mode+'.log')
        injected, closes, held, oracle = [False], [], [], []
        def close(handle):
            actual_close(handle)
            closes.append(int(handle))
            if not injected[0]:
                injected[0] = True
                if mode == 'nonzero-close':
                    raise OSError('injected close report after actual handle release')
                time.sleep(5.2)
        def checked(name, *args):
            if name == 'AssignProcessToJobObject':
                pid = stage.record['commands'][-1]['pid']
                held.append((pid,actual_checked('OpenProcess',0x100001,False,pid)))
            return actual_checked(name,*args)
        api.close, api.checked = close, checked
        command = [builder.sys.executable,'-B','-c','import sys; sys.exit(7)' if mode=='nonzero-close' else 'pass']
        runner = builder.windows_run
        error = None
        try:
            with patch.object(builder,'windows_run',lambda *a,**k: runner(*a,**k,api=api)):
                with stage:
                    stage.run(command)
        except builder.CommandFailure as caught:
            error = caught
        finally:
            for pid, handle in held:
                exited = api.k.WaitForSingleObject(handle,1000) == 0
                if not exited:
                    actual_checked('TerminateProcess',handle,1)
                actual_close(handle)
                oracle.append(dict(pid=pid,handle=int(handle),exited=exited,closed=True))
            (base/'result.json').write_text(json.dumps(dict(case=mode,command=command,observed_kind=error and error.kind,
                record=stage.record,closes=closes,held=oracle,injected=injected[0],
                label='real Windows process; real CloseHandle succeeds, then injected report/delay'),indent=2)+'\n',
                encoding='utf-8',newline='\n')
        return error, stage, closes, oracle, injected[0]

    def test_vfy_probe_exit7_then_close_report_failure_stays_exit_nonzero(self):
        """[real] sys.exit(7) then an injected report after actual CloseHandle: EXIT_NONZERO/7, cleanup secondary."""
        error, stage, closes, oracle, injected = self.probe('nonzero-close')
        entry = stage.record['commands'][0]
        self.assertTrue(injected)
        self.assertEqual(error.kind,'EXIT_NONZERO')
        self.assertEqual(stage.record['status'],'FAIL')
        self.assertEqual(stage.record['failure']['kind'],'EXIT_NONZERO')
        self.assertEqual(stage.record['failure']['exit_code'],7)
        self.assertEqual(entry['returncode'],7)
        self.assertIn('injected close report after actual handle release',stage.record['failure']['cleanup_errors'])
        self.assertEqual(entry['active_processes'],0)
        self.assertEqual(closes,[entry['thread_handle'],entry['process_handle'],entry['job_handle']])
        self.assertEqual(len(oracle),1)
        self.assertTrue(all(h['exited'] and h['closed'] and h['pid']==entry['pid'] for h in oracle))

    def test_vfy_probe_exit0_then_5_2_second_close_delay_fails(self):
        """[real] Exit 0 then an injected 5.2 s delay after actual CloseHandle with stage limit 30: CLEANUP_FAILED, never PASS."""
        error, stage, closes, oracle, injected = self.probe('cleanup-overrun')
        entry = stage.record['commands'][0]
        self.assertTrue(injected)
        self.assertEqual(error.kind,'CLEANUP_FAILED')
        self.assertNotEqual(stage.record['status'],'PASS')
        self.assertEqual(stage.record['failure']['kind'],'CLEANUP_FAILED')
        self.assertEqual(entry['returncode'],0)
        self.assertGreater(entry['cleanup_seconds'],5)
        self.assertGreater(stage.record['cleanup_seconds'],5)
        self.assertLess(stage.record['cleanup_remaining_seconds'],0)
        self.assertTrue(entry['cleanup_budget_exhausted'])
        self.assertEqual(entry['active_processes'],0)
        self.assertEqual(closes,[entry['thread_handle'],entry['process_handle'],entry['job_handle']])
        self.assertEqual(entry['residual_handles'],[])
        self.assertTrue(all(h['exited'] and h['closed'] and h['pid']==entry['pid'] for h in oracle))
        self.assertEqual(len(oracle),1)


if __name__ == '__main__':
    unittest.main()
