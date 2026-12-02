import regex
import std/[strutils, tables, strtabs, os]
import packages/docutils/[rst, rstgen]
import docopt
type
  BlockType = enum
    Prose
    Code

  Block = object
    content: string
    case kind: BlockType
    of Code:
      name: string
      language: string
    else:
      discard
const
  codeBlockPtn = re2"^```$|^```(\w+)$|^```(\w+)\s+(.+)$|^```\s+(.+)$"
  codeBlockRefPtn = re2"(\\*)(@\{(.+?)\})"

const
  tocEntryPtn = re2"""<h([1-6]) id="([^"]*)">(.*?)</h[1-6]>"""
  codeBlockEntryPtn = re2"""<header class="block-title"><a href="#(.*?)">(.*?)</a></header>"""
  linkTagPtn = re2"</?a\b[^>]*>"
proc toHtmlId(s: string): string =
  return s
    .replace("_","")
    .replace(" ","")
    .tolowerascii()

proc isEmptyMatch(s: Slice[int]): bool {.inline.} =
  return (s.a > s.b)

proc getBlocks(filename: string): seq[Block] =
  proc addBlock(
      blocks: var seq[Block],
      parseAs: BlockType,
      contentBuf: string,
      nameBuf: string = "",
      langBuf: string = ""
  ): void =
    case parseAs
    of Prose:
      blocks.add Block(
        kind: Prose,
        content: contentBuf
      )
    of Code:
      blocks.add Block(
        kind: Code,
        name: nameBuf,
        content: (
          var contentStripped = contentBuf

          if contentStripped.len <= 1:
            contentStripped = ""
          else:
            if contentStripped[0] == '\n':
              contentStripped = contentStripped[1 ..^ 1]
            if contentStripped[^1] == '\n':
              contentStripped = contentStripped[0 ..^ 2]

          contentStripped
        ),
        language: langBuf
      )

  var
    totalBlocks: seq[Block] = @[]
    isCodeBlock = false

  var
    contentBuffer = ""
    nextNameBuffer = ""
    nextLangBuffer = ""

  for line in lines(filename):
    if (var m: RegexMatch2; line.match(codeBlockPtn, m)):
      totalBlocks.addBlock(
        (if isCodeBlock: Code else: Prose),
        contentBuffer,
        nextNameBuffer,
        nextLangBuffer
      )
      nextNameBuffer = (
        if not (m.group(2).isEmptyMatch()): line[m.group(2)].strip()
        elif not (m.group(3).isEmptyMatch()): line[m.group(3)].strip()
        else: ""
      )
      nextLangBuffer = (
        if not (m.group(0).isEmptyMatch()): line[m.group(0)]
        elif not (m.group(1).isEmptyMatch()): line[m.group(1)]
        else: ""
      )
      contentBuffer = ""
      isCodeBlock = not isCodeBlock
    else:
      contentBuffer &= line & "\n"

  if not isCodeBlock:
    # make sure prose blocks aren't swallowed up
    totalBlocks.addBlock(Prose, contentBuffer)

  return totalBlocks

proc weave(blocks: seq[Block]): string =
  var reflist: Table[string, CountTable[string]]
  var generatedHtml = ""

  for txblock in blocks:
    case txblock.kind
    of Code:
      if not reflist.hasKey txblock.name:
        reflist[txblock.name] = initCountTable[string](0)
    of Prose:
      discard
  for txblock in blocks:
    case txblock.kind
    of Code:
      for m in txblock.content.findAll(codeBlockRefPtn):
        let keyName = txblock.content[m.captures[2]]

        # skip empty names and escaped refs
        if txblock.content[m.captures[0]].len > 0 or keyName.len < 1:
          continue

        if reflist.hasKey keyName:
          reflist[keyName].inc txblock.name
        else:
          stderr.writeLine "WARNING: key " & keyName & " not found!"
    of Prose:
      discard
  proc nameAsLink(m: RegexMatch2, s: string): string =
    # remove the "escape" part of the "escaped ref"
    if s[m.group(0)].len > 0:
      return s[m.group(0)][1 .. ^1] & s[m.group(1)]
    # then output the ref
    return
      "</code><code class=\"cb-reference\"><a href=\"#" &
        s[m.group(2)].toHtmlId() &
      "\">" &
        s[m.group(1)] &
      "</a></code><code class=\"cb-content\">"

  # turn each block to stuff
  for txblock in blocks:
    case txblock.kind
    of Code:
      let escapedCode =
        txblock.content
          .replace("&", "&amp;")
          .replace("<", "&lt;")
          .replace(">", "&gt;")
          .replace(codeBlockRefPtn, nameAsLink)

      let normName = txblock.name.toHtmlId()

      # start writing converted code block
      generatedHtml &= (
        if txblock.name.len > 0:
          "<div class=\"code-block" & (
              if txblock.language.strip() == "": ""
              else: " language-" & txblock.language
            ) & "\" id=\"" & normName & "\">" &
            "<header class=\"block-title\">" &
              "<a href=\"#" & normName & "\">" & txblock.name & "</a>" &
            "</header>" &
            "<pre><code class=\"cb-content\">" &
              escapedCode &
            "</code></pre>"
        else:
          "<div class=\"code-block" & (
            if txblock.language.strip() == "": ""
            else: " language-" & txblock.language
          ) & "\">" &
            "<pre><code class=\"cb-content\">" &
              escapedCode &
            "</code></pre>"
      )

      # if the block is used somewhere else, say so
      if txblock.name.len > 0 and reflist[txblock.name].len > 0:
        generatedHtml &= "<footer class=\"used-by\">Used by "

        for i in reflist[txblock.name].keys:
          let normI = i.toHtmlId()
          generatedHtml &=
            "<a href=\"#" & normI & "\">" & i &
            # " &times; " & $(reflist[txblock.name][i]) &
            "</a> "
        generatedHtml &= "</footer>"

      # end write block
      generatedHtml &= (
        "</div>"
      )
    of Prose:
      let toParaHack = ".. raw:: html\n\n" & txblock.content
      generatedHtml &=
        toParaHack.rstToHtml(
          {
            roSupportMarkdown, roPreferMarkdown, roSandboxDisabled,
            roSupportRawDirective,
          },
          modeStyleInsensitive.newStringTable(),
        )
  return generatedHtml

proc tangle(blocks: seq[Block], dest: string) =
  var codeBlkMap: Table[string, string]

  proc replaceReferencesWithContent(m: RegexMatch2, s: string): string =
    let keyName = s[m.group(2)]

    # escaped: drop one backslash, keep the rest as plain text
    if s[m.group(0)].len > 0:
      return s[m.group(0)][1 .. ^1] & s[m.group(1)]

    if codeBlkMap.hasKey keyName:
      let expanded = codeBlkMap[keyName].replace(codeBlockRefPtn, replaceReferencesWithContent)
      # indent each line with the same amount of spaces as
      # the indentation of the references
      let linePrefix = s[0 ..< m.boundaries.a].rsplit('\n', 1)[^1]
      let afterIndent = linePrefix.strip(trailing = false, chars = {' ', '\t'})
      let initialSpaces = linePrefix[0 ..< linePrefix.len - afterIndent.len]
      if initialSpaces.len > 0:
        var
          paddedCodeLines = ""
          isInitialLine = true
        for line in expanded.strip(leading = false).splitLines():
          if isInitialLine:
            paddedCodeLines &= line & "\n"
            isInitialLine = false
          else:
            paddedCodeLines &= (if line.len > 0: initialSpaces & line else: line) & '\n'
        paddedCodeLines.setLen(paddedCodeLines.len - 1) 
        return paddedCodeLines
      return expanded.strip(leading = false)

    stderr.writeLine "WARNING: key " & keyName & " not found!"
    return ""

  for txblock in blocks:
    case txblock.kind
    of Code:
      if txblock.name.len < 1: continue
      if codeBlkMap.hasKey txblock.name:
        stderr.writeLine "WARNING: replacing code block " & txblock.name
      codeBlkMap[txblock.name] = txblock.content
    of Prose:
      discard
  for key in codeBlkMap.keys:
    if key.len > 0 and key[0] == '/':
      let outFileName = [dest, key[1 ..^ 1]].join($os.DirSep)
      outFileName.parentDir.createDir()
      writeFile(outFileName, codeBlkMap[key]
        .replace(codeBlockRefPtn, replaceReferencesWithContent))
      stderr.writeLine "INFO: wrote to file " & outFileName.string

proc toToc(weaved: string): string =
  var
    levels: seq[int] = @[]
    curLevel = 0
  for m in weaved.findAll(tocEntryPtn):
    let level = parseInt(weaved[m.group(0)])
    if levels.len == 0 or level > levels[^1]:
      result &= "<ol" & (if levels.len == 0: " class=\"toc\" " else: "") & ">"
      levels.add level
    else:
      while levels.len > 1 and levels[^2] >= level:
        result &= "</li></ol>"
        levels.setLen(levels.len - 1)
      result &= "</li>"
      levels[^1] = level
    result &=
      "<li><a href=\"#" &
      weaved[m.group(1)] & "\">" &
      weaved[m.group(2)].replace(linkTagPtn, "") &
      "</a>"
  result &= "</li></ol>".repeat(levels.len)

proc toIndex(weaved: string): string =
  result = "<ul class=\"block-index\">"
  for m in weaved.findAll(codeBlockEntryPtn):
    result &=
      "<li><a href=\"#" & weaved[m.group(0)] & "\">" &
      weaved[m.group(1)] & "</a></li>"
  result &= "</ul>"

proc intoHtmlTemplate(weaved: string, inputTemplate: string = "", title: string = ""): string =
  const defaultTemp = staticRead("default.html")

  let temp = (
    if inputTemplate.strip() == "": defaultTemp
    else: inputTemplate
  )

  # <!-- TITLE --> is replaced with the source file name.
  # <!-- BODY --> is replaced with the body of the document.
  # <!-- TOC --> is replaced with the table of contents.
  # <!-- INDEX --> is replaced with the code block index.
  # The spellings need to be exact.

  return temp
    .replace("<!-- TITLE -->", title)
    .replace("<!-- TOC -->", weaved.toToc())
    .replace("<!-- INDEX -->", weaved.toIndex())
    .replace("<!-- BODY -->", weaved)

proc displayBlocks(blocks: seq[Block]) =
  var num = 1
  for b in blocks:
    let blockTitle =
      "Block " & (
        case b.kind
        of Prose: "P."
        of Code: "C."
      ) & $num & (
        case b.kind
        of Prose: ""
        of Code: " \"" & b.name & "\" (" & b.language & ")"
      )
    echo '-'.repeat(blockTitle.len)
    echo blockTitle
    echo '-'.repeat(blockTitle.len)
    num += 1
    echo b.content
    echo '-'.repeat(blockTitle.len) & '\n'

when is_main_module:
  let args = """
  NailIt - a simple literate programming tool.

  Usage:
    nailit weave [--template=<template.html>] <source.md> [<out.html>]
    nailit tangle <source.md> <destdir/>
    nailit blocks <source.md>
    nailit (-h | --help)
    nailit --version

  weave = generate a human-readable HTML document
          from literate programs.

  tangle = generate compileable source code from
            literate programs.

  blocks = see what blocks NailIt sees.
  """.docopt(
    version = "NailIt 0.2.0"
    )

  let blocks =
    ($args["<source.md>"]).getBlocks()

  if args["weave"].to_bool():
    let weaved = blocks.weave().intoHtmlTemplate(
      inputTemplate = (
        if args["--template"].kind == vkNone:
          ""
        else:
          readFile($args["--template"])
      ),
      title = $args["<source.md>"], # TODO
    )

    if args["<out.html>"].kind == vkNone:
      echo weaved
    else:
      writeFile($args["<out.html>"], weaved)
    quit(0)

  if args["tangle"].to_bool():
    blocks.tangle(($args["<destdir/>"]))
    quit(0)

  if args["blocks"].to_bool():
    blocks.displayBlocks()