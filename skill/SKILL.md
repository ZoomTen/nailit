---
name: nailit-convert
description: Turn an existing codebase into a NailIt literate program.
disable-model-invocation: true
---

# Converting a project into a NailIt book

The **book** is one Markdown file that `nailit weave` turns into a page and `nailit tangle` turns back into the project's files. The bar for every book: the tangle is **byte-identical** to the sources minus their omitted comments (step 4).

`$SKILL` is this file's directory. `gen.py` and `check.py` sit in it; neither is part of the output. Read NailIt's README for the syntax.

## Steps

### 1. Fix the scope

List the files that go into the book. Requests often exclude parts by kind ("vendored", "wrappers", "generated"): map each kind to concrete paths and state that mapping in the final report. Files outside the book may still be cited by `file:line`. Ask when a kind maps to no clear path.

Done when: every in-scope file is named, with its line count.

### 2. Read everything, from the entry point

Read every in-scope file whole, starting at the entry point and following calls the way a person tracing the program would. Note each **constraint**: code that looks roundabout because of a library, a thread, a protocol or a format. Look up the external facts behind each constraint (specs, library docs) with web search and keep the URLs for a Sources section.

Done when:
1. every in-scope line has been read
2. each constraint has a source (a code comment, a `file:line`, or a URL).

### 3. Outline the chapters

- Chapters follow the execution path from the entry point, grouped by topic.
- First: a title, a short "what this is", and "The big picture": a two-column file table (file, job) whose names link to the file blocks (`` [`x.nim`](#/src/x.nim) ``).
- Last chapter: the file assembly. One `/path` block per file, listing its parts as references, in order.
- The Sources section sits *before* the last code block.

Done when: every in-scope file is in the big-picture table and has a `/path` block in the last chapter.

### 4. Write the template; `gen.py` fills in the code

Write prose and block headers by hand in a scratch template (`/tmp/<project>-nailit/book.md.in`). Fill code in with **range lines**: `%%path first last dedent%%` (1-based, inclusive; `dedent` strips that many leading spaces). Drop source lines with **omit lines**: `%%-path first last%%`. `gen.py` writes the sources minus their omitted lines to `expected/`, and step 7 checks the tangle against that tree. Take each file's line numbers from its own listing: `cat -n a b c` numbers lines cumulatively across files.

Block rules:

- **Names are steps.** Name a block for what it does, in the imperative: `draw the main menu bar`, `send the block to the sound card`. Each name is unique.
- **Steps live in the code.** Split each block into its parts, as if explaining one part at a time: the parent lists the parts as references, and each part gets its own block and the paragraph that explains it. A part is split far enough when one paragraph explains all of it:
  ```nim
  proc ui() =
    @{read the file shortcuts}
    @{draw the main menu bar}
  ```
  Lists of *cases* (an `if`/`elif` chain, the fields of a type) stay as prose when splitting them would leave tiny blocks.
- **Indent lives on the reference.** Dedent each block by its smallest indentation; the reference carries that indentation. No block's first line starts with spaces or tabs.
- **Hoist scope openers.** A line that opens a scope (`withLock(lock):`, `if beginTable(...):`) sits in the same block as the references to what runs inside it. A line indented deeper than the reference just above it (a **false indent**) means an opener is hidden in the child: move it up.
- **Blank lines match the source.** Blank lines between sibling references, and at block ends, are the source's own blank lines; put each one where it falls.
- **Comments become prose.** Omit each whole-line comment that explains code (a file header, a section banner, a note above a block). Carry what it says into the prose where it sat, as the *why* with its source; a banner's heading already carries it. Comments at the end of a code line stay. License headers and lines that tools read (shebangs, pragmas, linter directives) stay too.
- **File blocks end with an empty line** when the file ends with a newline: NailIt drops a file block's final newline.

### 5. Add samples and figures

- **Samples** are unnamed blocks (` ```txt `, ` ```sh `) that tangle skips. Use them for file formats, wire bytes, headers and `make` commands. Every sample is real program output: run the code (a small scratch program against the sources) and paste what it prints.
- **Figures** are SVG files in `img/` for data flow, threads, layouts and timelines. Prefer drawing them from the data in the project's own tests. Embed each one with this raw HTML so it keeps its alt text and caption (`![alt](img.svg)` loses the alt text; GitHub shows the raw lines as text, an accepted trade-off):
  ```
  .. raw:: html

     <figure><img src="img/x.svg" alt="Full description."><figcaption>Figure N. Caption.</figcaption></figure>
  ```
  Render each SVG to PNG (`inkscape x.svg --export-type=png --export-filename=x.png`) and look at it before you keep it. Append `figure img { max-width: 100%; height: auto; }` and a `figcaption` rule to `css/screen.css`.

### 6. Link, don't cite

- Prose points at in-book code with a link to its block: `(see [making a song current](#makingasongcurrent))`. The anchor is NailIt's `toHtmlId`: drop `_` and spaces, then lowercase.
- `file:line` is only for files that are not tangled from the book.
- Drop **self-links**: a link to the block that its own paragraph introduces.

### 7. Build and check

Output tree:
- the book `<name>.md`
- `index.html`
- `template.html`
- `css/screen.css`
- `img/`

Write only to the output tree and to scratch files under `/tmp`. You may create `template.html` and `css/screen.css` yourself, or use the user-specified files if any.

First, build and diff:

```sh
python3 "$SKILL/gen.py" "$ROOT" book.md.in "$OUT/<name>.md" expected/
rm -rf out && nailit tangle "$OUT/<name>.md" out/
for f in <every in-scope file>; do cmp -s "expected/$f" "out/$f" || echo "DIFF $f"; done
cd "$OUT" && nailit weave --template=template.html <name>.md index.html
```

Then run the structure check: `python3 "$SKILL/check.py" <name>.md index.html`.

Done when:
1. no `DIFF`
2. every list `check.py` prints is empty
3. the figure count matches `img/`
4. the Sources section is in `index.html`.

### 8. Report

Say how you read the scope, the chapter order, which constraints the book explains, and every check you ran with its result.

## Writing style

Simple English in the spirit of ASD-STE100: short sentences, one idea each, active voice, present tense, the same word for the same thing throughout.

Explain *why* the code is shaped the way it is; the code already says *what*.

## Gotchas

- **Headless screenshots of `index.html` come out blank** offline, because the template loads fonts and Prism from CDNs. Strip `<script>` and remote `<link>`/`@import` lines into a scratch copy before screenshotting.

## When the sources change

Re-map every range line and omit line to the new file: align the tokens of each old range (`git show <old>:<path>`) with the new file. Then recompute each block's dedent and its reference's indent. Blank lines have no tokens, so check each range end and each pair of sibling references by hand. Re-run the samples against the new code, re-check `file:line` citations of out-of-book files, then run step 7.
