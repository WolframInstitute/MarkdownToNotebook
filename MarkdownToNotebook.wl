(* MarkdownToNotebook - convert a literate-markdown document into a Wolfram
   notebook, choosing the layout from a template.

   The source can be a local file path, an http(s) URL, or a raw markdown
   string. The Template frontmatter key selects a registry entry:
     FunctionResource - fill the slots of the official Function Repository
        definition template (its stylesheet and docked Deploy/Submit toolbar
        are preserved), so the .nb is publishable as-is.
     Symbol, Guide - fill the DocumentationTools authoring templates.
     Default - map headings and code directly to standard notebook styles.
   Frontmatter drives metadata; the Definition section is the code; example
   sections become evaluated + cached Input/Output cells.

   Deliberately plain top-level definitions (no BeginPackage): the converter
   Gets this file into a freshly generated private context so converting a
   document cannot clobber the live definition doing the converting. *)


(* The LaTeX math pipeline wants the published Wolfram/Parser paclet - its
   LaTeXMathParse handles \frac / \mathbb / scripts / sized delimiters that
   the ImportString[..., "TeX"] fallback (wolframParserTeX) loses.

   The dependency is enforced on USE (ensureParser[], called by every
   MarkdownToNotebook invocation), not at load. A deployed ResourceFunction's
   body is loaded once in whatever session first dereferences it (the build /
   deploy kernel), so the check + Needs must run when the function is actually
   called, in the caller's kernel - the same reason $convertDepth is read at
   call time below. Only the vendored-submodule path is resolved here, while
   $InputFileName still points at this file. *)
(* the vendored submodule, resolved against THIS file's location so it is found
   from any working directory - the old cwd-relative check silently degraded to
   ImportString when MTN ran from elsewhere (issue #25) *)
$parserDir = FileNameJoin[{
    Replace[DirectoryName[$InputFileName], "" :> Directory[]], "examples", "Paclet", "WolframParser"}]

(* The submodule is the converter's only when it is read from this file. A published function's
   definitions hold the path its deploying kernel read this file from, which means nothing where
   it runs, and on the deploying machine names a checkout that has moved on; its symbols are in a
   FunctionRepository` context, so it is told at call time and uses an installed parser alone. *)
vendoredParserDir[] := If[
    StringStartsQ[Context[vendoredParserDir], "FunctionRepository`"] || ! DirectoryQ[$parserDir],
    None,
    $parserDir
]
$parserReady = False
$parserTried = False
(* Make Wolfram`Parser` available, once per session. Prefer the vendored submodule
   (PacletDirectoryLoad makes the paclet manager serve the highest version, so a
   stale installed copy can't shadow it); else install the published paclet from
   the Paclet Repository (PacletInstall is a no-op when it is already installed).
   Best-effort: if no parser is reachable the math path falls back to ImportString
   (see wolframParserTeX, which gates on the symbol existing at call time rather
   than on this succeeding). *)
(* Named at runtime, never written as a bare Wolfram`Parser`x token. Such a token
   is an anchor the resource scraper follows: deploying from a kernel that has run
   a conversion then embeds the paclet's whole private state - the warm compiled
   parser cache alone is ~430 MB - in the published function, whose DefinitionData
   the fetching kernel can no longer load. *)
parserLoadedQ[] := Names["Wolfram`Parser`LaTeXMathParse"] =!= {} &&
    DownValues[Evaluate @ Symbol["Wolfram`Parser`LaTeXMathParse"]] =!= {}

(* Bootstrap runs at most once per session, whether or not it succeeds: $parserTried
   latches the attempt and $parserReady the success. Without the attempt latch a machine
   that cannot reach the paclet server repeats the whole staggered retry on EVERY call,
   so each conversion - even one with no math in it - stalls for the full backoff. *)
ensureParser[] := If[! TrueQ[$parserReady] && ! TrueQ[$parserTried],
    $parserTried = True;
    (* An already-installed or vendored copy is used as-is; only a machine with neither
       reaches PacletInstall, and it is told what happened by ::noparser below. *)
    With[{vendored = vendoredParserDir[]}, If[ StringQ[vendored], PacletDirectoryLoad[vendored]]];
    Quiet @ Check[Needs["Wolfram`Parser`"], Null];
    If[ ! parserLoadedQ[],
        (* Retry the install. A caller that converts on a parallel pool has every kernel reach
           this line at once, and the paclet manager does not survive 30 concurrent installs of
           the same paclet: most fail, fall through to the ImportString path, and mangle every
           non-ASCII math character they touch. The kernels that lose the race are the majority,
           so a whole run comes out corrupt while a single-kernel run of the same input is clean.
           A short staggered backoff lets the loser kernels pick up what the winner installed. *)
        Module[{delay = 0.4},
            Do[
                Quiet @ PacletInstall["Wolfram/Parser"];
                Quiet @ Check[Needs["Wolfram`Parser`"], Null];
                If[parserLoadedQ[], Break[]];
                Pause[delay]; delay *= 2,
                {3}]]
    ];
    If[ parserLoadedQ[],
        $parserReady = True,
        Message[MarkdownToNotebook::noparser]
    ]
]

(* No backticks in the template: Message reads a backtick pair as a StringForm slot, so a
   literal Wolfram`Parser` here emits StringForm::sfr "Item 0 requested" instead of the text. *)
MarkdownToNotebook::noparser =
    "The Wolfram/Parser paclet is unavailable, so LaTeX math falls back to ImportString, which mis-decodes non-ASCII characters. Run PacletInstall[\"Wolfram/Parser\"] for correct math.";
MarkdownToNotebook::revcomment =
    "The reviewer comment \"`1`\" has no \"#| comment:\" directive holding its cell; a reviewer comment is never rebuilt from text, so it is kept as a quote.";
MarkdownToNotebook::comdate =
    "The comment header \"`1`\" gives no time as \"Name, YYYY-MM-DD HH:MM UTC\"; the comment is dated at build time.";
MarkdownToNotebook::mermaid = "The document has mermaid blocks, which Wolfram/Parser 1.8.0 or later draws; the parser loaded here has no MermaidDiagram, so they are left as unevaluated calls. Install the current Wolfram/Parser."
MarkdownToNotebook::blogrole =
    "The cell role \"`1`\" is neither helper nor prelude, so the cell is on the page as any other.";
MarkdownToNotebook::slides =
    "\"`1`\" is no `2` of a presentation (known: `3`).";
MarkdownToNotebook::evaluator =
    "\"Evaluator\" -> `1` is no evaluator, an Association with an \"Evaluate\" function; the cells are evaluated here.";
MarkdownToNotebook::section =
    "`1`, under \"`2`\": `3` have no value here, since only an earlier section defines them and the evaluation starts afresh at each heading. Define them in this section or under an \"Initialization\" heading; a page written as one narrative, such as a tutorial, takes \"EvaluateSeparator\" -> None.";

MarkdownToNotebook::dropped =
    "`1`: the `2` template has no place for `3`, so nothing under it is in the notebook. The sections it takes are `4`.";

mdSep = "\n(*--cell--*)\n"

(* === frontmatter === *)

stripQuotes[s_String] := StringReplace[StringTrim[s], {
    StartOfString ~~ "\"" ~~ v___ ~~ "\"" ~~ EndOfString :> v,
    StartOfString ~~ "'" ~~ v___ ~~ "'" ~~ EndOfString :> v
}]

(* split a bracketed list body on commas that are not inside double quotes, so a
   quoted item (e.g. a citation) keeps its internal commas *)
splitListItems[s_String] := Block[{acc = {}, cur = "", inQ = False},
    Do[
        Which[
            c === "\"", inQ = ! inQ; cur = cur <> c,
            c === "," && ! inQ, AppendTo[acc, cur]; cur = "",
            True, cur = cur <> c
        ],
        {c, Characters[s]}
    ];
    Append[acc, cur]
]

parseFmValue[s_String] := Block[{t = StringTrim[s]},
    Which[
        StringMatchQ[t, "[" ~~ ___ ~~ "]"],
            stripQuotes /@ Select[StringTrim /@ splitListItems[StringTake[t, {2, -2}]], # =!= "" &]
        ,
        MemberQ[{"true", "false"}, ToLowerCase[t]],
            ToLowerCase[t] === "true"
        ,
        True,
            stripQuotes[t]
    ]
]

yamlLine[line_String] := Block[{parts = StringSplit[line, ":", 2]},
    StringTrim[First[parts]] -> parseFmValue[Last[parts]]
]

(* A frontmatter list written in flow style, key: ["a", "b", ...], may WRAP across
   several physical lines (long Links: / Authors: lists routinely do). The line-oriented
   parse below would then read only the opening line - an unterminated "[...", which fails
   the [___] list test and collapses to a truncated scalar - and treat each continuation
   line as its own key:value (URLs contain ":", so they parse as garbage keys). Fold those
   continuations back first: accumulate lines while an unquoted "[" is still open and break
   a logical line only once the flow list closes. Brackets INSIDE "..." are literal (markdown
   link labels are full of them), so quoted spans are skipped when tracking depth. *)
foldFrontmatterLines[lines_List] := Block[{out = {}, buf = "", depth = 0, inQ = False},
    Scan[
        Function[line,
            Do[
                Which[
                    c === "\"", inQ = ! inQ,
                    ! inQ && c === "[", depth++,
                    ! inQ && c === "]", depth--
                ],
                {c, Characters[line]}
            ];
            buf = If[buf === "", line, buf <> " " <> line];
            If[depth <= 0, AppendTo[out, buf]; buf = ""; depth = 0]
        ],
        lines
    ];
    If[buf =!= "", AppendTo[out, buf]];
    out
]

(* A key with no value followed by indented "sub: value" lines is a nested mapping
   (YAML block style) and parses to an Association. Its values are kept verbatim -
   trimmed, never quote-stripped or list-parsed - because the mappings that use the
   form carry Wolfram Language source (a NotebookTemplate's `Slots:` defaults), where
   the quotes and braces are content. A sub-line splits at its first ": " so a value
   may itself contain a colon. *)
nestedLineQ[line_String] := StringStartsQ[line, " " | "\t"] && StringContainsQ[line, ":"]
nestedLine[line_String] := With[{parts = StringSplit[StringTrim[line], ":" ~~ (" " | EndOfString), 2]},
    StringTrim[First[parts]] -> StringTrim[Last[parts]]]

parseYamlish[lines_List] := Block[{folded = foldFrontmatterLines[lines], out = <||>, i = 1, n, line, parts, key, sub},
    n = Length[folded];
    While[i <= n,
        line = folded[[i]];
        If[ nestedLineQ[line] || ! StringContainsQ[line, ":"], i++; Continue[]];
        parts = StringSplit[line, ":", 2];
        key = StringTrim[First[parts]];
        If[ StringTrim[Last[parts]] === "" && i < n && nestedLineQ[folded[[i + 1]]],
            sub = <||>;
            i++;
            While[i <= n && nestedLineQ[folded[[i]]],
                AssociateTo[sub, nestedLine[folded[[i]]]];
                i++];
            out[key] = sub,
            out[key] = parseFmValue[Last[parts]];
            i++
        ]
    ];
    out
]

extractFrontmatter[text_String] := Block[{lines, close},
    lines = StringSplit[text, "\n"];
    If[ lines === {} || StringTrim[First[lines]] =!= "---",
        Return[{<||>, text}]
    ];
    close = SelectFirst[Range[2, Length[lines]], StringTrim[lines[[#]]] === "---" &, 0];
    If[ close === 0,
        Return[{<||>, text}]
    ];
    {parseYamlish[lines[[2 ;; close - 1]]], StringRiffle[lines[[close + 1 ;;]], "\n"]}
]

(* === block parsing === *)

fenceQ[line_String] := StringMatchQ[StringTrim[line], "```" ~~ ___]
fenceLen[line_String] := StringLength @ FirstCase[
    StringCases[StringTrim[line], StartOfString ~~ f : ("`" ..) :> f], _String, ""]

headingQ[line_String] := StringMatchQ[line, ("#" ..) ~~ " " ~~ ___]

headingBlock[line_String] := Block[{hashes},
    hashes = First @ StringCases[StringTrim[line], StartOfString ~~ h : ("#" ..) :> h];
    <|
        "Type" -> "Heading",
        "Level" -> StringLength[hashes],
        "Text" -> StringTrim @ StringReplace[StringTrim[line], StartOfString ~~ ("#" ..) ~~ " " -> ""]
    |>
]

parseOptionValue[s_String] := Which[
    MemberQ[{"true", "yes"}, ToLowerCase[StringTrim[s]]], True,
    MemberQ[{"false", "no"}, ToLowerCase[StringTrim[s]]], False,
    True, stripQuotes[s]
]

cellOptionLine[line_String] := Block[{parts = StringSplit[StringReplace[StringTrim[line], StartOfString ~~ "#|" -> ""], ":", 2]},
    StringTrim[First[parts]] -> parseOptionValue[Last[parts]]
]

parseCellOptions[lines_List] := Association @ Map[cellOptionLine, Select[lines, StringContainsQ[#, ":"] &]]

(* a top-level "#| key: value" line - written inline, or recovered by
   stripComments from a "<!-- #| ... -->" metadata comment - is a cell directive
   that binds to the NEXT block (see attachDirectives). Inside a fenced code
   block #| lines are the code cell's own options and are handled by codeBlock. *)
directiveLineQ[line_String] := StringStartsQ[StringTrim[line], "#|"]

codeBlock[info_String, bodyLines_List] := Block[{optLines, codeLines},
    optLines = TakeWhile[bodyLines, StringMatchQ[StringTrim[#], "#|" ~~ ___] &];
    codeLines = Drop[bodyLines, Length[optLines]];
    <|
        "Type" -> "Code",
        "Lang" -> First[StringSplit[ToLowerCase @ StringDelete[info, {"{", "}"}]], ""],
        "Options" -> parseCellOptions[optLines],
        "Code" -> StringRiffle[codeLines, "\n"]
    |>
]

(* fenceSplit[lines, openLen]: gather lines until a CLOSE fence whose own
   backtick run is at least openLen long. A shorter fence inside a longer one
   is content, not a closer (CommonMark semantics). Iterative so we don't
   trip $IterationLimit on a very long inlined-file cell (a `#| file:`
   include of, say, 5000 lines). *)
fenceSplit[lines_List, openLen_Integer] := Module[{n = Length[lines], i = 1},
    While[i <= n && ! (fenceQ[lines[[i]]] && fenceLen[lines[[i]]] >= openLen), i++];
    {Take[lines, i - 1], If[i > n, {}, Drop[lines, i]]}
]

(* Pandoc-style fenced divs ":::". An opening line "::: kind" (kind is any
   non-empty token, e.g. "solved-example", "theorem", "proof", "exercise",
   "solution") starts a div; the matching "::: " closes it. Divs nest.
   Used by the Chapter template to scaffold the multi-cell book constructs
   (SolvedExample, Theorem/Proof, Exercise/Solution) that have no direct
   markdown analogue. *)
divOpenQ[line_String] := Block[{t = StringTrim[line]},
    StringStartsQ[t, ":::"] && StringTrim[StringDrop[t, 3]] =!= ""
]
divCloseQ[line_String] := StringTrim[line] === ":::"
divKind[line_String] := StringTrim[StringDrop[StringTrim[line], 3]]

(* gather lines until the matching ::: closer; respects nested divs *)
divSplit[lines_List] := Block[{depth = 1, acc = {}, rest = lines},
    While[depth > 0 && rest =!= {},
        Which[
            divOpenQ[First[rest]],
                depth++; AppendTo[acc, First[rest]]; rest = Rest[rest],
            divCloseQ[First[rest]],
                depth--;
                If[depth > 0, AppendTo[acc, First[rest]]];
                rest = Rest[rest],
            True,
                AppendTo[acc, First[rest]]; rest = Rest[rest]
        ]
    ];
    {acc, rest}
]

paraSplit[{}, collected_] := {Reverse[collected], {}}
paraSplit[lines_List, collected_] := Block[{line = First[lines]},
    If[ StringTrim[line] === "" || fenceQ[line] || headingQ[line] || listItemQ[line] ||
            orderedItemQ[line] || blockquoteQ[line] || mathBlockOpenQ[line] ||
            divOpenQ[line] || divCloseQ[line],
        {Reverse[collected], lines},
        paraSplit[Rest[lines], Prepend[collected, line]]
    ]
]

(* markdown list items: "- ", "* " or "+ " (the marker is stripped). Tested by
   explicit character checks, not a string pattern: a bare "*" in a
   StringExpression is the wildcard metacharacter, not a literal asterisk. *)
listItemQ[line_String] := Block[{t = StringTrim[line]},
    StringLength[t] >= 2 && MemberQ[{"-", "*", "+"}, StringTake[t, 1]] && StringTake[t, {2}] === " "
]

listText[line_String] := taskCheckbox @ StringTrim @ StringDrop[StringTrim[line], 2]

(* leading-whitespace width of a list line, tabs counted as 4 columns. Used to
   recover the nesting depth of an indented sub-bullet, which listItemQ/listText
   otherwise discard by trimming. *)
listLineIndent[line_String] := Module[
    {m = StringCases[line, StartOfString ~~ w : (" " | "\t") .. :> w, 1]},
    If[m === {}, 0, StringLength[StringReplace[First[m], "\t" -> "    "]]]
]

(* map each item's raw indent width to a 0-based nesting depth. A stack of the
   indent columns seen along the current branch turns *any* indent increase into
   exactly one deeper level (CommonMark nests by alignment, not by a fixed step),
   so both 2- and 4-space sub-bullets nest, and an outdent pops back to the
   matching ancestor level. *)
listDepths[indents_List] := Module[{stack = {}, out = {}},
    Do[
        While[stack =!= {} && Last[stack] > ind, stack = Most[stack]];
        If[stack === {} || Last[stack] < ind, AppendTo[stack, ind]];
        AppendTo[out, Length[stack] - 1],
        {ind, indents}
    ];
    out
]

(* a GitHub task-list item "[ ] ..." / "[x] ..." -> a ballot-box glyph before the
   text (unchecked U+2610, checked U+2611), so the checkbox renders instead of a
   literal "[ ]". *)
taskCheckbox[t_String] := Which[
    StringStartsQ[t, "[ ] "], "\:2610 " <> StringDrop[t, 4],
    StringStartsQ[t, "[x] " | "[X] "], "\:2611 " <> StringDrop[t, 4],
    True, t
]

(* A loose list, which NotebookToMarkdown writes and CommonMark reads as one list, has blank lines
   between its items: a blank line goes on with the list when the next line that is not blank is
   another of its items, so an indented sub-item after a blank line keeps its nesting. *)
looseListBlankQ[lines_List, itemQ_] := StringTrim[First[lines]] === "" &&
    With[{next = SelectFirst[lines, StringTrim[#] =!= "" &, None]}, StringQ[next] && itemQ[next]]

(* ordered list items: "1. ", "2) ", ... (a run of digits, then "." or ")", then a
   space). The marker is dropped; the List block is tagged "Ordered" so it renders
   numbered. *)
orderedItemQ[line_String] := StringMatchQ[StringTrim[line], DigitCharacter .. ~~ ("." | ")") ~~ " " ~~ ___]
orderedText[line_String] := StringTrim @ StringReplace[StringTrim[line], StartOfString ~~ DigitCharacter .. ~~ ("." | ")") ~~ " " -> ""]
orderedSplit[{}, collected_] := {Reverse[collected], {}}
orderedSplit[lines_List, collected_] := With[{line = First[lines]},
    Which[
        orderedItemQ[line],
            orderedSplit[Rest[lines], Prepend[collected, orderedText[line]]],
        collected =!= {} && listContinuationQ[line],
            orderedSplit[Rest[lines],
                Prepend[Rest[collected], First[collected] <> " " <> StringTrim[line]]],
        collected =!= {} && looseListBlankQ[lines, orderedItemQ],
            orderedSplit[Rest[lines], collected],
        True,
            {Reverse[collected], lines}
    ]
]

(* a "$$ ... $$" line (or a "$$"-fenced block across multiple lines) is display math.
   Detected separately from inline "$math$" so it can become a centered DisplayFormula
   block rather than be mis-parsed as broken inline math on either side. *)
mathBlockOpenQ[line_String] := StringStartsQ[StringTrim[line], "$$"]
mathBlockClosedQ[line_String] := Block[{t = StringTrim[line]}, StringLength[t] >= 4 && StringStartsQ[t, "$$"] && StringEndsQ[t, "$$"]]

mathBlockGather[lines_List] := Block[{first = StringTrim @ First[lines], rest = Rest[lines], idx},
    If[ mathBlockClosedQ[First[lines]],
        {StringTrim @ StringTake[first, {3, -3}], rest},
        idx = FirstPosition[rest, l_String /; StringEndsQ[StringTrim[l], "$$"], {0}, {1}, Heads -> False];
        If[ idx === {0},
            (* unterminated: take everything after the opening "$$" as content *)
            {StringTrim @ StringDrop[first, 2], rest},
            With[{n = First[idx]},
                {StringTrim @ StringRiffle[Join[
                    {StringDrop[first, 2]},
                    rest[[1 ;; n - 1]],
                    {StringDrop[StringTrim[rest[[n]]], -2]}
                ], "\n"], rest[[n + 1 ;;]]}
            ]
        ]
    ]
]

(* blockquote lines start with ">". Consecutive lines are gathered and the marker
   ("> " or ">") stripped; the joined text becomes a "Quote" block. *)
blockquoteQ[line_String] := StringStartsQ[StringTrim[line], ">"]
quoteText[line_String] := StringReplace[StringTrim[line], StartOfString ~~ ">" ~~ (" " | "") -> ""]
quoteSplit[{}, collected_] := {Reverse[collected], {}}
quoteSplit[lines_List, collected_] := If[ blockquoteQ[First[lines]],
    quoteSplit[Rest[lines], Prepend[collected, quoteText[First[lines]]]],
    {Reverse[collected], lines}
]

(* a thematic break - a line of only "-", "_" or "*" (3+) between blank lines -
   is an explicit example separator (an ExampleDelimiter). Frontmatter "---" is
   already stripped, and "|---|" table rules contain "|", so neither matches.
   Tested by explicit character checks: in a string pattern a bare "*" is the
   wildcard metacharacter, so StringMatchQ[t, "*"..] would match anything. *)
separatorQ[line_String] := Block[{chars = Characters[StringTrim[line]]},
    Length[chars] >= 3 && MemberQ[{"-", "_", "*"}, First[chars, ""]] && Length[DeleteDuplicates[chars]] === 1
]

(* a continuation line under a list item: any non-empty, non-marker-starting
   line that does not itself open a new block. Standard markdown indents the
   continuation under the bullet's text column (2-4 spaces); we accept any
   leading whitespace and fall back to a plain non-list line, so wrapped
   prose under a bullet folds into the same item instead of breaking the list
   into "one item + a paragraph + another item + a paragraph + ..." (which is
   what the user sees as "6 bullets instead of 3"). *)
listContinuationQ[line_String] := StringLength[line] > 0 &&
    StringStartsQ[line, " " | "\t"] && StringTrim[line] =!= "" &&
    ! listItemQ[line] && ! orderedItemQ[line] && ! headingQ[line] &&
    ! fenceQ[line] && ! blockquoteQ[line] && ! mathBlockOpenQ[line]

(* collect a markdown list, folding indented continuation lines into the
   current item (joined with a single space, the way a CommonMark renderer
   would). `collected` is built in reverse - the first element is the current
   item being extended, so prepending a new item makes that the new "current". *)
listSplit[{}, collected_] := {Reverse[collected], {}}
listSplit[lines_List, collected_] := With[{line = First[lines]},
    Which[
        listItemQ[line],
            listSplit[Rest[lines], Prepend[collected, {listLineIndent[line], listText[line]}]],
        collected =!= {} && listContinuationQ[line],
            listSplit[Rest[lines],
                Prepend[Rest[collected],
                    MapAt[# <> " " <> StringTrim[line] &, First[collected], 2]]],
        collected =!= {} && looseListBlankQ[lines, listItemQ],
            listSplit[Rest[lines], collected],
        True,
            {Reverse[collected], lines}
    ]
]

(* Turn the {indent, text} pairs listSplit collected into a List block, keeping
   Items as bare strings (every downstream reader still expects that) and adding
   a parallel Depths list so nesting-aware renderers can pick Item/Subitem/... . *)
listBlock[pairs_List] := <|
    "Type" -> "List",
    "Items" -> pairs[[All, 2]],
    "Depths" -> listDepths[pairs[[All, 1]]]
|>


(* GitHub-flavored tables: a "| a | b |" row whose next line is a "|---|---|"
   separator. Cells are split on "|" with the outer pipes trimmed. *)
tableRowLineQ[line_String] := StringContainsQ[line, "|"] && StringTrim[line] =!= "" && ! fenceQ[line] && ! headingQ[line]

tableSepQ[line_String] := StringContainsQ[line, "-"] && StringContainsQ[line, "|"] &&
    StringMatchQ[StringTrim[line], ("|" | ":" | "-" | " ") ..]

(* A row is split on its delimiting "|"s. A "|" is not one when it is escaped,
   "\|" as GitHub writes a pipe in a cell, or when it is inside a code span
   (`a | b`, ``a | b``, <code>a | b</code>) or inline math ($|\psi\rangle$,
   $$...$$), the spans the cell's text is later read with. The scan masks those
   pipes as U+0001, splits, and turns them back into "|". A "\|" reads as "|"
   inside the spans too, as on GitHub, so a table writes an absolute value
   $\|x\|$ and a norm $\lVert x\rVert$. A span counts only when its text starts
   and ends with a non-space (a "``" span may pad it with one space), its
   backtick runs are exactly as long as its delimiters, and a closing "$" is not
   followed by a digit. A span reaching across a cell boundary starts or ends
   at the spaces around a "|", so neither "$" symbols in two cells ("$5 | $10")
   nor the context marks of `System`x` | `y` are read as one span. A "$" written
   against a word on both sides can still pair with one cells away ("per $M |
   ... | CO2e/$M"), so a row that its spans leave short of the separator row's
   columns is split on its escaped pipes alone when that comes closer to them. *)
$tableRowSpan = RegularExpression[StringJoin[
    "\\\\.",
    "|<code>.*?</code>",
    "|(?<!`)``(?!`) ?(?!\\s)(?:(?!``).)+?(?<!\\s) ?(?<!`)``(?!`)",
    "|(?<!`)`(?![\\s`])[^`]*?(?<![\\s`])`(?!`)",
    "|\\$\\$(?!\\s)[^$]+?(?<!\\s)\\$\\$",
    "|\\$(?![\\s$])[^$]*?(?<!\\s)\\$(?!\\d)"]]

$tableRowEscape = RegularExpression["\\\\."]

tableRowCells[line_String, spans_] := Block[{sentinel = FromCharacterCode[1]},
    Map[
        StringReplace[#, sentinel -> "|"] &,
        StringTrim /@ StringSplit[
            StringTrim[StringReplace[StringTrim[line], spans :> StringReplace["$0", {"\\|" -> sentinel, "|" -> sentinel}]], "|"],
            "|"
        ]
    ]
]

splitTableRow[line_String] := tableRowCells[line, $tableRowSpan]

splitTableRow[line_String, ncol_Integer] := First[MinimalBy[
    {tableRowCells[line, $tableRowSpan], tableRowCells[line, $tableRowEscape]},
    Abs[Length[#] - ncol] &
]]

tableSplit[{}, collected_] := {Reverse[collected], {}}
tableSplit[lines_List, collected_] := If[ tableRowLineQ[First[lines]],
    tableSplit[Rest[lines], Prepend[collected, First[lines]]],
    {Reverse[collected], lines}
]

(* markdown image on its own line: ![alt](path) or ![alt](path "effect"). The
   optional title is read as an effect keyword - "papertear" applies the front
   end's Paper Tear background to the inlined image's cell. *)
imageLineQ[line_String] := StringMatchQ[StringTrim[line], "![" ~~ ___ ~~ "](" ~~ ___ ~~ ")"]

parseImageTarget[rest_String] := Block[{
    m = StringCases[StringTrim[rest],
        StartOfString ~~ p : Shortest[Except["\""] ..] ~~ "\"" ~~ t : Shortest[___] ~~ "\"" ~~ EndOfString :> {StringTrim[p], t}, 1]
},
    If[m === {}, {StringTrim[rest], ""}, First[m]]
]

imageBlock[line_String] := First @ StringCases[StringTrim[line],
    "![" ~~ alt : Shortest[Except["]"] ...] ~~ "](" ~~ rest : Shortest[Except[")"] ..] ~~ ")" :>
        With[{pt = parseImageTarget[rest]}, <|"Type" -> "Image", "Alt" -> alt, "Path" -> First[pt], "Effect" -> Last[pt]|>]]

blockLoop[{}, acc_] := Reverse[acc]
blockLoop[lines_List, acc_] := Block[{line = First[lines], rest = Rest[lines], split},
    Which[
        StringTrim[line] === "",
            blockLoop[rest, acc]
        ,
        directiveLineQ[line],
            blockLoop[rest, Prepend[acc, <|"Type" -> "Directive", "Options" -> parseCellOptions[{line}]|>]]
        ,
        fenceQ[line],
            split = fenceSplit[rest, fenceLen[line]];
            blockLoop[Last[split], Prepend[acc, codeBlock[StringReplace[StringTrim[line], StartOfString ~~ ("`" ..) -> ""], First[split]]]]
        ,
        divOpenQ[line],
            split = divSplit[rest];
            blockLoop[Last[split], Prepend[acc,
                <|"Type" -> "Div",
                  "Kind" -> divKind[line],
                  "Blocks" -> parseBlocks[StringRiffle[First[split], "\n"]]|>
            ]]
        ,
        headingQ[line],
            blockLoop[rest, Prepend[acc, headingBlock[line]]]
        ,
        imageLineQ[line],
            blockLoop[rest, Prepend[acc, imageBlock[line]]]
        ,
        separatorQ[line],
            blockLoop[rest, Prepend[acc, <|"Type" -> "Separator"|>]]
        ,
        blockquoteQ[line],
            split = quoteSplit[lines, {}];
            blockLoop[Last[split], Prepend[acc,
                <|"Type" -> "Quote", "Text" -> StringRiffle[First[split], " "], "Lines" -> First[split]|>]]
        ,
        mathBlockOpenQ[line],
            split = mathBlockGather[lines];
            blockLoop[Last[split], Prepend[acc, <|"Type" -> "MathBlock", "Text" -> First[split]|>]]
        ,
        tableRowLineQ[line] && rest =!= {} && tableSepQ[First[rest]],
            split = tableSplit[lines, {}];
            With[{rows = With[{ncol = Length[splitTableRow[First[split][[2]]]]}, splitTableRow[#, ncol] & /@ First[split]]},
                blockLoop[Last[split], Prepend[acc, <|"Type" -> "Table", "Header" -> First[rows], "Rows" -> Drop[rows, 2]|>]]
            ]
        ,
        listItemQ[line],
            split = listSplit[lines, {}];
            blockLoop[Last[split], Prepend[acc, listBlock[First[split]]]]
        ,
        orderedItemQ[line],
            split = orderedSplit[lines, {}];
            blockLoop[Last[split], Prepend[acc, <|"Type" -> "List", "Ordered" -> True, "Items" -> First[split]|>]]
        ,
        True,
            split = paraSplit[lines, {}];
            blockLoop[Last[split], Prepend[acc, <|"Type" -> "Prose", "Text" -> StringRiffle[First[split], " "]|>]]
    ]
]

(* Resolve "Directive" blocks (stand-alone "#| key: value" lines) into the block
   stream. A directive run that carries cell CONTENT ("file" or "boxes" - e.g. a
   saved Output cell) becomes its OWN code block; a content-free run (just style /
   tags) is a MODIFIER folded into the "Options" of the block that follows it,
   overriding same-named options. A trailing modifier-only run is dropped. *)
contentDirectiveQ[opts_] := KeyExistsQ[opts, "file"] || KeyExistsQ[opts, "boxes"]

attachDirectives[blocks_List] := Module[{out = {}, pend = <||>, flush},
    flush[] := (
        If[contentDirectiveQ[pend],
            AppendTo[out, <|"Type" -> "Code", "Lang" -> "wl", "Options" -> pend, "Code" -> ""|>]];
        pend = <||>
    );
    Do[
        If[ b["Type"] === "Directive",
            (* a key that repeats inside a content-bearing run starts a NEW
               standalone cell (consecutive Output runs are separated only by a
               blank line, which blockLoop drops) - flush the current one first *)
            If[ contentDirectiveQ[pend] && AnyTrue[Keys[b["Options"]], KeyExistsQ[pend, #] &],
                flush[]];
            pend = Join[pend, b["Options"]],
            If[ contentDirectiveQ[pend],
                flush[]; AppendTo[out, b],
                (* a modifier run (annotation / style / tags) attaches to the next
                   real content block; pass OVER a delimiter that carries no cell
                   metadata so a standalone "#| annotation:" placed just before a
                   "---" still lands on a cell instead of being dropped *)
                If[ pend =!= <||> && b["Type"] === "Separator",
                    AppendTo[out, b],
                    AppendTo[out, If[pend === <||>, b,
                        Append[b, "Options" -> Join[Lookup[b, "Options", <||>], pend]]]];
                    pend = <||>
                ]
            ]
        ],
        {b, blocks}
    ];
    flush[];
    out
]

(* blockLoop and its sibling splitters (fenceSplit, paraSplit, listSplit, ...)
   recurse once per source line, and Wolfram does not tail-call optimize -
   the default $RecursionLimit of 1024 trips on any document longer than
   roughly a thousand lines. Lift the limit to scale with the document
   (8x the line count, capped, with a 10000 floor so short docs are
   unaffected) so a real-world tutorial of tens of thousands of lines
   parses without aborting. Rewriting the parser as an iterative
   While-loop would be cleaner long-term; this is the minimal patch
   that keeps the parser useful on big inputs. *)
parseBlocks[body_String] := Block[
    {lines = StringSplit[body, "\n"], $RecursionLimit},
    $RecursionLimit = Max[10000, 8 * Length[lines], Replace[$RecursionLimit, Except[_Integer] -> 0]];
    attachDirectives[blockLoop[lines, {}]]
]

(* drop HTML/markdown comments (e.g. "<!-- => 21. -->" output annotations).
   Only strips from prose segments - content inside fenced code blocks (```)
   is left untouched, so a string literal in WL source that happens to
   contain "<!-- ... -->" survives a walker-twin -> rebuild round trip
   instead of being corrupted by the global regex. *)
stripComments[s_String] := Module[{lines = StringSplit[s, "\n", All], out = {}, inFence = False, openLen = 0, buf = {}},
    flushProse[] := If[buf =!= {},
        AppendTo[out, StringReplace[StringRiffle[buf, "\n"],
            "<!--" ~~ inner : Shortest[___] ~~ "-->" :>
                (* a multi-line "<!-- #| annotation: ... -->" is hard-wrapped prose;
                   join the wrapped lines into one so the line-based block parser
                   keeps the whole directive value, not just its first line *)
                If[StringStartsQ[StringTrim[inner], "#|"],
                    StringReplace[StringTrim[inner], "\n" ~~ WhitespaceCharacter ... -> " "],
                    ""]]];
        buf = {}
    ];
    Do[
        Which[
            ! inFence && fenceQ[line], (* open *)
                flushProse[]; inFence = True; openLen = fenceLen[line]; AppendTo[out, line],
            inFence && fenceQ[line] && fenceLen[line] >= openLen, (* close *)
                AppendTo[out, line]; inFence = False; openLen = 0,
            inFence, (* inside fence - preserve verbatim *)
                AppendTo[out, line],
            True, (* prose line *)
                AppendTo[buf, line]
        ],
        {line, lines}
    ];
    flushProse[];
    StringRiffle[out, "\n"]
]

litParse[text_String] := Block[{fm = extractFrontmatter[text]},
    <|"Metadata" -> First[fm], "Blocks" -> parseBlocks[stripComments[Last[fm]]]|>
]

(* === source resolution ===
   The entry accepts a local file path, an http(s) URL, or a raw markdown
   string. Resolution yields the text, a base for "#| file:" includes, a name
   for the default output, and whether the source is a local file. *)

urlQ[s_String] := StringMatchQ[s, ("http://" | "https://") ~~ ___]

(* an image given inline as "data:image/<format>;base64,<bytes>", as NotebookToMarkdown writes a
   pasted picture when it converts to a string and has no folder to put a file in *)
dataURIQ[s_String] := StringStartsQ[s, "data:image/"] && StringContainsQ[s, ";base64,"]
importDataURI[s_String] := With[{
    format = First[StringCases[s, StartOfString ~~ "data:image/" ~~ f : Except[";"] .. ~~ ";" :> f, 1], "png"],
    bytes = BaseDecode[StringTrim[Last[StringSplit[s, ";base64,", 2]]]]},
    If[ByteArrayQ[bytes], ImportByteArray[bytes, ToUpperCase[StringReplace[format, "svg+xml" -> "svg"]]], $Failed]
]

joinSource[base_String, path_String] := If[ urlQ[base],
    StringTrim[base, "/"] <> "/" <> path,
    FileNameJoin[{base, path}]
]

resolveSource[input_String] := Which[
    urlQ[input],
        (* Markdown is UTF-8 by definition (CommonMark fixes the encoding), so every
           read pins it rather than inheriting $CharacterEncoding. A kernel whose
           platform default is Latin-1 otherwise decodes each non-ASCII byte on its
           own and freezes the pieces into the notebook as named characters, which
           looks like corrupt source rather than a decoding fault. *)
        <|"Text" -> Import[input, "Text", CharacterEncoding -> "UTF-8"], "Base" -> StringReplace[input, RegularExpression["/[^/]*$"] -> ""], "Name" -> FileBaseName @ Last @ StringSplit[input, "/"], "Local" -> False, "Id" -> input|>
    ,
    FileExistsQ[input],
        <|"Text" -> Import[input, "Text", CharacterEncoding -> "UTF-8"], "Base" -> DirectoryName[input], "Name" -> FileBaseName[input], "Local" -> True, "Id" -> input|>
    ,
    True,
        <|"Text" -> input, "Base" -> Directory[], "Name" -> "Notebook", "Local" -> False, "Id" -> input|>
]

(* a code cell carrying a "file" option inlines that file's contents as its
   body, resolved (file or URL) relative to the document; a markdown image block
   imports its image (file or URL) relative to the document. Both resolutions
   happen here because the document base is known. *)
resolveBlock[b_Association, base_String] := Which[
    (* a ".wxf" include is raw box data (a saved Output cell's BoxData), not text:
       import the boxes and mark the cell boxes-literal so it renders unevaluated
       through the box path (the "#| style: Output" directive then makes it an
       Output cell). This is the large-output counterpart of inline "#| boxes". *)
    b["Type"] === "Code" && KeyExistsQ[b["Options"], "file"] &&
        StringEndsQ[ToLowerCase[b["Options"]["file"]], ".wxf"],
        Join[b, <|"Boxes" -> Quiet @ Import[joinSource[base, b["Options"]["file"]], "WXF"],
                  "Options" -> Append[b["Options"], "boxes" -> True]|>],
    b["Type"] === "Code" && KeyExistsQ[b["Options"], "file"],
        Append[b, "Code" -> Import[joinSource[base, b["Options"]["file"]], "Text",
            CharacterEncoding -> "UTF-8"]],
    b["Type"] === "Image",
        Append[b, "Image" -> If[dataURIQ[b["Path"]], importDataURI[b["Path"]], Quiet @ Import[joinSource[base, b["Path"]]]]],
    True, b
]

resolveIncludes[blocks_List, base_String] := mermaidCells[Map[resolveBlock[#, base] &, blocks]]

(* A ```mermaid block is a diagram: it becomes an input cell that gives its text to Wolfram/Parser's
   MermaidDiagram, which reads and draws it here, evaluated and cached as any example is, with the
   input hidden, so that the page shows the diagram alone and the group's bracket opens to the
   call. A block's own "#| collapse" or "#| eval" option stands. The input shows the function as
   a symbol of Wolfram/Parser (mermaidHead). The function is named in the cell's text alone, so the
   converter holds no symbol of the parser's. *)
$mermaidSymbol = "Wolfram`Parser`Languages`Mermaid`MermaidDiagram";
mermaidCells[blocks_] := blocks /. b_Association /; Lookup[b, "Type", None] === "Code" && Lookup[b, "Lang", None] === "mermaid" :>
    Join[b, <|
        "Lang" -> "wl", "Mermaid" -> True,
        "Code" -> $mermaidSymbol <> "[" <> ToString[StringTrim[Lookup[b, "Code", ""]], InputForm] <> "]",
        "Options" -> Join[<|"collapse" -> "input"|>, Replace[Lookup[b, "Options", <||>], Except[_Association] -> <||>]]
    |>]

(* The input of a mermaid block shows MermaidDiagram as the resource pages show a paclet's symbol:
   the box of PacletSymbol["Wolfram/Parser", ...], which reads back as that PacletSymbol, so that a
   reader's kernel finds the function in the paclet, while the cell's code, and so its cached
   result, is the call as written. The stock function that makes the box is named in text alone,
   so the converter holds no symbol of PacletResource's; without it, the input keeps the name. *)
mermaidHeadBoxes[] := mermaidHeadBoxes[] = Module[{boxes = None},
    Needs["PacletResource`"];
    If[ NameQ["PacletResource`Private`fancyPacletSymbolBoxes"],
        boxes = Symbol["PacletResource`Private`fancyPacletSymbolBoxes"][HoldComplete["Wolfram/Parser"], "Wolfram/Parser", $mermaidSymbol]];
    If[MatchQ[boxes, _InterpretationBox], boxes, $mermaidSymbol]
];
mermaidHead[block_, x_] := If[ TrueQ[Lookup[block, "Mermaid", False]],
    x /. Cell[BoxData[b_], st_String /; typesetInputStyleQ[st], o___] :> Cell[BoxData[b /. $mermaidSymbol -> mermaidHeadBoxes[]], st, o],
    x
];

(* === sections === *)

(* Canonicalise a heading title to its section-key form. The doc-template's
   ExampleSection cells ship with "&" in titles ("Properties & Relations",
   "Scope & Additional Elements"); some hand-authored .md files use the
   word "and" instead. Normalise both to the same canonical key so a doc
   that round-trips through NotebookToMarkdown (which recovers the
   template's literal "&" title) is re-recognised on the next forward
   build. *)
sectionKey[text_String] := StringReplace[ToLowerCase[text], " & " -> " and "]

sectionsFrom[blocks_List] := Block[{step, init},
    init = <|"key" -> "", "acc" -> <||>, "pend" -> <||>|>;
    step[state_, b_] := Which[
        b["Type"] === "Heading" && b["Level"] <= 2,
            (* A "#| " directive on a section heading ("#| annotation:" before
               "## Details", say) has no header cell of its own on a structured page -
               the heading maps to a template slot, not a visible cell. Carry the
               heading's style / tags / annotation to the section's FIRST content
               block, where the block builders' applyBlockMeta lands it on the first
               cell the section produces (e.g. the first Notes cell). Directives that
               only make sense on a code cell (eval / file / ...) are not carried. *)
            With[{k = sectionKey[b["Text"]]},
                (* a heading written twice continues its section *)
                <|"key" -> k, "acc" -> Append[state["acc"], k -> Lookup[state["acc"], k, {}]],
                  "pend" -> KeyTake[Lookup[b, "Options", <||>], {"style", "tags", "annotation"}]|>]
        ,
        state["key"] === "",
            state
        ,
        True,
            (* stash the heading's directives on the first block under a private
               "headingMeta" key; applyBlockMeta lands them on that block's FIRST
               cell only, so a "## Details" annotation is one note, not one per item *)
            <|"key" -> state["key"],
              "acc" -> MapAt[Append[#, If[state["pend"] === <||>, b,
                     Append[b, "Options" -> Append[Lookup[b, "Options", <||>], "headingMeta" -> state["pend"]]]]] &,
                 state["acc"], Key[state["key"]]],
              "pend" -> <||>|>
    ];
    Fold[step, init, blocks]["acc"]
]

(* the blocks of a section, by its key. Every builder that fills a page section by section reads
   them here, so $sectionsTaken holds the keys the page has a place for (see droppedHeadings). *)
$sectionsTaken = {}
sectionContent[sections_, key_String] := (
    $sectionsTaken = DeleteDuplicates[Append[$sectionsTaken, key]];
    Lookup[sections, key, {}]
)

(* the headings, as written, of the sections with content that the page's builder did not read. A
   builder that read none walks the blocks instead and shows them all; a setup section is there for
   its code to run. *)
droppedHeadings[blocks_List, sections_, taken_List] := If[ taken === {}, {},
    DeleteDuplicates @ Cases[blocks,
        b_ /; b["Type"] === "Heading" && b["Level"] <= 2 && ! $setupHeadingQ[b] && ! MemberQ[taken, sectionKey[b["Text"]]] &&
            AnyTrue[Lookup[sections, sectionKey[b["Text"]], {}], #["Type"] =!= "Separator" &] :>
        StringRepeat["#", b["Level"]] <> " " <> b["Text"]]
]

(* "#| boxes: true" reads the cell content as a literal box expression
   (parsed by ToExpression, not evaluated) and splices it directly into
   BoxData - the author writes raw RowBox / GridBox / TemplateBox /
   TagBox / TooltipBox and the converter renders those boxes unchanged.
   A boxes cell is non-executable by definition, so executableQ excludes
   it the same way "#| eval: false" is excluded - the non-executable
   rendering path then dispatches in nonExecutableCell to emit a boxed
   Input cell instead of a Program-styled plain-text cell. *)
(* "#| boxes: true" takes the fence body as the box expression; "#| boxes: <expr>"
   carries the expression in the option value itself (used by the comment carrier,
   which has no fence body - e.g. a small Output cell inlined in a metadata comment). *)
boxesLiteralQ[b_] := With[{v = Lookup[b["Options"], "boxes", False]}, TrueQ[v] || StringQ[v]]

executableQ[b_] := b["Type"] === "Code" && MemberQ[{"wl", "wolfram", "mathematica"}, b["Lang"]] && TrueQ[Lookup[b["Options"], "eval", True]] && ! boxesLiteralQ[b]

(* parse the cell text as a Wolfram expression with no evaluation and
   return it as-is for use as box data; on a parse failure fall back to
   the raw string so the author sees the source rather than nothing. *)
cellLiteralBoxes[code_String] := With[{e = Quiet @ ToExpression[code, InputForm, HoldComplete]},
    Replace[e, {HoldComplete[expr_] :> expr, _ :> code}]
]

(* non-executable code-block rendering: an Input cell whose BoxData is the
   literal parsed box expression for `#| boxes: true`; a non-evaluated
   Wolfram-language fence keeps the Input style (issue #17 - the spec in
   docs/formatting.md reads "keep the input cell" for #| eval: false);
   genuinely foreign-language fences (bash, python, ...) render as a
   plain-text Program cell. *)
(* box data for a boxes-literal cell: imported ".wxf" boxes when present (large
   output), else the "#| boxes: <expr>" option value, else the fence body. *)
cellBoxesOf[b_] := With[{v = Lookup[b["Options"], "boxes", False]},
    Which[
        KeyExistsQ[b, "Boxes"], b["Boxes"],
        StringQ[v], cellLiteralBoxes[v],
        True, cellLiteralBoxes[b["Code"]]
    ]]

nonExecutableCell[b_] := applyTypeset[b, applyCellMeta[
    Which[
        boxesLiteralQ[b],
            Cell[BoxData[cellBoxesOf[b]], "Input"],
        MemberQ[{"wl", "wolfram", "mathematica"}, b["Lang"]],
            Cell[BoxData[inputBoxes[b["Code"]]], "Input"],
        True,
            Cell[b["Code"], "Program"]
    ],
    Lookup[b, "Options", <||>]
]]

sectionCells[sections_, key_] := Cases[sectionContent[sections, key], b_ /; executableQ[b]]

sectionCode[sections_, key_] := StringRiffle[#["Code"] & /@ sectionCells[sections, key], "\n\n"]

(* Concatenate the prose paragraphs of a section, preserving any inline
   markdown (backticks / bold / italic / links / math) - downstream renderers
   route the result through inlineTextData so they handle the markup; the
   legacy backtick-stripping done here used to defend a plain-string cell
   path that no longer exists. *)
sectionText[sections_, key_] := StringRiffle[
    Cases[sectionContent[sections, key], b_ /; b["Type"] === "Prose" :> b["Text"]],
    " "
]

(* === notebook evaluation with a cumulative-hash cache ===
   All executable cells are evaluated in document order, threading state, so a
   cell's cache key depends on every cell before it. The "EvaluateSeparator"
   MarkdownToNotebook option picks the granularity of isolation between
   cells:
     Automatic - reset at "---" thematic breaks and at every heading,
                 at any level (the default - each (sub)section runs
                 in a clean context). Every such reset clears the
                 symbols the document has bound, except those from its
                 "## Definition" section: the definition's symbols (the
                 FunctionResource function, helper bindings) persist
                 across every later section, while an example's temp
                 helper is wiped at the next delimiter. A document with
                 no "## Definition" protects nothing, so each delimiter
                 clears everything it has defined.
     All       - reset before every executable cell, so each cell runs
                 in a fresh context with its hash depending only on
                 its own code (maximum isolation, minimum cache reuse).
                 The same definition-preservation rule applies.
     None      - no reset; the whole notebook shares one eval context
                 and the cumulative-hash chain spans every cell.
                 Supported but not recommended: per-example helpers
                 leak across every later section, so a stray binding in
                 ## Basic Examples may collide with names in ## Scope.
                 Put binding that legitimately needs to cross sections
                 in the document's ## Definition section, and let
                 Automatic preserve only it.
   The input list interleaves executable cells, "Separator" blocks, and
   "Heading" blocks; the returned hash list has one entry per executable
   cell (boundaries contribute a reset, not a hash). *)

resetBoundaryQ[mode_, item_] := Switch[mode,
    None,        False,
    All,         MatchQ[item["Type"], "Separator" | "Heading"] || executableQ[item],
    _,           MatchQ[item["Type"], "Separator" | "Heading"]
]

(* A hash every kernel computes alike, for the example cache's keys and the notebook's cell ids,
   uuids and evaluation context: the SHA-256 of an expression's WXF serialization, its packed
   arrays unpacked, as one kernel may pack a list another does not, cut to the 63 bits the ids and
   names made from it expect. Hash of an expression itself differs between kernels. A list is
   tested as it stands, unevaluated, so code held in it, such as a button's action, never runs. *)
stableHash[expr_] := Mod[Hash[BinarySerialize[expr /. array_List /; Developer`PackedArrayQ[Unevaluated[array]] :> Developer`FromPackedArray[array]], "SHA256"], 2^63]

(* The key chain restarts at each reset from the code of the document's setup section, whose
   bindings every later section keeps (see accumEval and resetState, which follow the same steps):
   an example re-evaluates when the definitions it runs against change. *)
cumulativeHashes[mode_, items_List, salt_String : ""] := Block[
    {acc = salt, base = salt, setup = AnyTrue[items, $setupHeadingQ], defLevel = None, hashes = {}},
    Scan[
        item |-> (
            If[ setup && IntegerQ[defLevel] && item["Type"] === "Heading" && ! $setupHeadingQ[item] && item["Level"] <= defLevel,
                setup = False
            ];
            If[ $setupHeadingQ[item], defLevel = item["Level"]];
            If[ resetBoundaryQ[mode, item], acc = base];
            If[ executableQ[item],
                acc = acc <> mdSep <> item["Code"] <> cellSalt[item];
                If[ setup, base = base <> mdSep <> item["Code"] <> cellSalt[item]];
                AppendTo[hashes, stableHash[acc]]
            ]
        ),
        items
    ];
    hashes
]

(* Each executable cell's section, as the keys above see them: 0 for a cell of the setup section,
   whose bindings every later section keeps, else the count of resets before it. The cells of one
   section share their state, and a section starts from the setup's alone. *)
exampleSections[mode_, items_List] := Block[
    {setup = AnyTrue[items, $setupHeadingQ], defLevel = None, section = 1, sections = {}},
    Scan[
        item |-> (
            If[ setup && IntegerQ[defLevel] && item["Type"] === "Heading" && ! $setupHeadingQ[item] && item["Level"] <= defLevel,
                setup = False
            ];
            If[ $setupHeadingQ[item], defLevel = item["Level"]];
            If[ resetBoundaryQ[mode, item], section++];
            If[ executableQ[item], AppendTo[sections, If[setup, 0, section]]]
        ),
        items
    ];
    sections
]

(* Whether a section's code may change what a later section evaluates to, beyond the bindings a
   reset clears: it loads or installs code, sets options, attributes or a system variable, defines
   something for a symbol with a context or an upvalue, draws random numbers, which moves the
   generator, or writes files, kernels or the cloud. Read from the text, and wide on purpose: a
   section called impure is only evaluated where it could have been reused. *)
$impureNames = RegularExpression["(?<![A-Za-z0-9$`])(Needs|Get|SetOptions|Unprotect|Protect|SetAttributes|ClearAttributes|SetSystemOptions|SeedRandom|BlockRandom|Random[A-Za-z]*|Put|PutAppend|Export|Save|DumpSave|CreateFile|CreateDirectory|DeleteFile|DeleteDirectory|CopyFile|CopyDirectory|RenameFile|SetDirectory|ResetDirectory|PacletDirectoryLoad|PacletInstall|PacletUninstall|LaunchKernels|CloseKernels|DistributeDefinitions|ParallelNeeds|ParallelEvaluate|CloudDeploy|CloudPut|CloudConnect|CloudExport|PersistentSymbol|PersistentValue|LocalSymbol|Once|Remove|ClearSystemCache|Install|LibraryFunctionLoad|ResourceFunction|ResourceObject|ExternalEvaluate|StartExternalSession|RunProcess|StartProcess|Run)(?![A-Za-z0-9$])"]
impureCodeQ[code_String] := StringContainsQ[code, $impureNames] ||
    StringContainsQ[code, "<<" | "^=" | "^:=" | "/:"] ||
    StringContainsQ[code, RegularExpression["\\$[A-Za-z][A-Za-z0-9]*\\s*(=(?!=)|\\+=|-=|\\*=|/=|:=)"]] ||
    StringContainsQ[code, RegularExpression["`[A-Za-z$][A-Za-z0-9$]*\\s*(\\[[^\\n]*\\])?\\s*(:=|=(?!=))"]]

(* The cells to take from the cache where some are missing, by "PartialEvaluation". The setup
   section and every section up to the last one with a missing result are evaluated, since a later
   section may depend on what an earlier one did; the sections after it are taken from the cache.
   With True, a section before it whose results are all cached is taken from the cache too, unless
   its code is impure. A missing result in the setup section evaluates everything. *)
cachedSections[partial_, sections_List, missing_List, codes_List] := Module[{last, bySection},
    If[ partial === False || MemberQ[Pick[sections, missing], 0], Return[{}, Module]];
    last = Max[Pick[sections, missing]];
    bySection = GroupBy[Transpose[{sections, missing, codes}], First];
    Select[DeleteCases[Keys[bySection], 0],
        Function[s, s > last || (partial === True && NoneTrue[bySection[s], #[[2]] &] && NoneTrue[bySection[s], impureCodeQ[#[[3]]] &])]]
]
(* the results the evaluation takes from the cache, by the place of each cell among the executable ones *)
$cachedCells = <||>

(* the light/dark mode example renderings are pinned to. Default light (the
   deployed notebook is light); the markdown-out twin sets it to "Dark". Guard the
   initialization with ValueQ so re-loading this file (the Definition cell inlines
   and evaluates the whole .wl during conversion) does not clobber an override. *)
If[! ValueQ[$lightDark], $lightDark = "Light"]

(* conversion nesting depth. A self-referential example (a doc whose example calls
   MarkdownToNotebook on a document, e.g. the function on its own GitHub source)
   would otherwise re-evaluate that document's examples, and so on without end. So
   only the top-level conversion evaluates examples; a nested one builds the
   notebook with its example cells left unevaluated (input only). *)
If[! ValueQ[$convertDepth], $convertDepth = 0]

(* the notebook a result stands for (a Notebook expression, or the open notebook of
   a NotebookObject), pinned to the current mode. The Resource templates
   (FunctionResource / Example / Data) come from DefinitionNotebookClient with
   LightDark -> "Light" already baked in; appending a second LightDark would
   leave both in the option sequence and the front end would honour the first
   (Light) one, so strip any existing LightDark before setting ours. *)
resultNotebook[res_] := Block[{nb = If[MatchQ[res, _NotebookObject], NotebookGet[res], res]},
    nb /. Notebook[c_, o___] :> Notebook[c, Sequence @@ DeleteCases[{o}, LightDark -> _], LightDark -> $lightDark]
]

(* output for an evaluated cell. A whole notebook has no faithful inline form -
   inlining its cells breaks the surrounding layout (a Title/Section renders
   document-wide; a CellFrame is just a per-cell option, it does not bound a group).
   So a produced notebook is shown as a *rendered thumbnail*: a NotebookObject (the
   notebook itself, opened with NotebookPut, as published WFR functions return) is
   rasterized and closed, the WFR-canonical display; a bare Notebook *expression*
   opts into the same rasterization with "#| screenshot: true" (otherwise it is
   shown as its literal expression boxes). *)
(* keep a rasterized cell image under the resource Check's "large cell area"
   threshold (~500k pixels). Cap both the long dimension and the area to keep
   the cell from tripping LargeCellBounds while still showing the content
   readably. *)
$rasterMaxLongDim = 1200
$rasterMaxArea = 480000
capRaster[img_] := If[ ! ImageQ[img], img,
    Block[{w, h, longDim, area, scale},
        {w, h} = ImageDimensions[img];
        longDim = Max[w, h];
        area = w h;
        scale = Min[1, $rasterMaxLongDim / longDim, Sqrt[$rasterMaxArea / area]];
        If[scale < 1, ImageResize[img, Round[scale {w, h}]], img]
    ]
]

outputBoxes[res_, opts_] := Which[
    res === Null, Null,
    MatchQ[res, _NotebookObject],
        (* a whole-notebook thumbnail can be enormous; rasterize at a lower
           resolution and cap the height so the cell does not trip the analysis
           "huge raster" / "large screen area" checks, while still showing the
           entire notebook. *)
        With[{img = Quiet @ Rasterize[resultNotebook[res], ImageResolution -> 96]},
            Quiet @ NotebookClose[res];
            ToBoxes @ capRaster[img]],
    TrueQ[Lookup[opts, "screenshot", False]] && MatchQ[res, _Notebook],
        ToBoxes @ capRaster @ Quiet @ Rasterize[resultNotebook[res], ImageResolution -> 144],
    True, With[{form = typesetOutputForm[res, opts]}, If[form === None, ToBoxes[res], typesetOutputBoxes[res, form]]]
]

(* An output shown in a form its value asks for by rule: the document's "TypesetOutput:" front
   matter, a pattern: form mapping or a rule, or a cell's "#| typeset-output:" rule, tried first,
   with None turning the document's off. The first rule whose pattern the value matches gives the
   form, and the output is the value's boxes in it, as the front end's Out[n]//TraditionalForm=
   cell holds them. The input stays the code as written. *)
$docTypesetOutputSpec = None
(* The rules are read when an output is made, on the context path its cell ran on, so that a
   pattern names a symbol as the page's code does, a package's symbol among them that the code
   loaded on the way. A name that is no symbol yet is read into a context of its own and removed
   again, so that it names the real symbol once there is one. *)
typesetOutputRules[opts_] := With[{o = Lookup[Replace[opts, Except[_Association] -> <||>], "typeset-output", Missing[]]},
    Which[
        o === False || (StringQ[o] && StringTrim[o] === "None"), {},
        True, Block[{$Context = "MarkdownToNotebookTypeset`"},
            With[{rules = Join[If[StringQ[o], typesetSpecRules[o], {}], docTypesetRules[<|"TypesetOutput" -> $docTypesetOutputSpec|>, "TypesetOutput"]]},
                Quiet[Remove["MarkdownToNotebookTypeset`*"], Remove::rmnsm];
                rules
            ]
        ]
    ]]
typesetOutputForm[res_, opts_] := FirstCase[typesetOutputRules[opts], {p_, form_} /; MatchQ[Unevaluated[res], p] :> form, None]
typesetOutputBoxes[res_, StandardForm] := ToBoxes[res, StandardForm]
typesetOutputBoxes[res_, form_] := Replace[ToBoxes[res, form], b : Except[FormBox[_, form]] :> FormBox[b, form]]

(* The cloud's notebook renderer, which draws the published pages, shows a Tabular output only as
   its row and column count, and draws nothing for a "Tabular" template whose slots were changed. A
   Tabular output is shown instead as the Dataset of its rows, which the cloud, the desktop and the
   resource system draw as a table with their own formatting, and it still evaluates to the Tabular.
   A "TabularRef" box, whose data lives in the session's cache, is left alone. *)
tabularDataset[boxes_] := ReplaceAll[boxes,
    TemplateBox[a_Association, "Tabular", ___] /; MatchQ[Lookup[a, "Main"], TableViewBox[_Tabular, ___]] :>
        With[{tab = First[a["Main"]]}, ToBoxes[Interpretation[Dataset[Normal[tab]], tab], StandardForm]]]

(* what these rules add to the keys of the examples' cached results, which hold the boxes: nothing
   where there is no rule *)
$exampleSalt = ""
outputSalt[meta_] := With[{t = Lookup[meta, "TypesetOutput", None]}, If[t === None, "", "\nTypesetOutput: " <> ToString[t, InputForm]]]
cellSalt[b_] := With[{o = Lookup[Replace[Lookup[b, "Options", <||>], Except[_Association] -> <||>], "typeset-output", Missing[]]},
    If[MissingQ[o], "", "\n#| typeset-output: " <> ToString[o, InputForm]]]

(* === message capture (box level) ===
   captureCellRun installs an Internal`HandlerBlock["Message"] handler rather than
   redirecting $Messages to a text file, so a message is captured as the same box
   structure a notebook would show. handleMsg reformats each shown message from its
   template + args: the name is a "MessageName"-styled token and each "`n`" slot is
   the nth arg boxified - a string inserts verbatim, a RawBoxes inlines its boxes
   (so ResourceFunctionMessage's styled name renders as real boxes instead of
   dumping literal "RawBoxes[StyleBox[...]]"), anything else goes through ToBoxes.
   The General::tag template is the fallback, matching the kernel. *)
msgArgBox[s_String] := s
msgArgBox[RawBoxes[b_]] := b
msgArgBox[e_] := ToBoxes[e]
SetAttributes[messageNameString, HoldFirst]
messageNameString[s_Symbol] := SymbolName[Unevaluated[s]]
messageNameString[o_] := ToString[Unevaluated[o], InputForm]
slotFill[tmpl_String, args_List] := Replace[
    StringSplit[tmpl, "`" ~~ ds : (DigitCharacter ..) ~~ "`" :> msgSlot[FromDigits[ds]]],
    msgSlot[i_] :> If[1 <= i <= Length[args], msgArgBox[args[[i]]], ""], {1}]
messageBoxData[name_String, tmpl_, args_List] := RowBox[Flatten[{
    StyleBox[name, "MessageName"], ": ",
    If[StringQ[tmpl], slotFill[tmpl, args], Riffle[msgArgBox /@ args, " "]]}, 1]]
(* Quiet the body: building the box (ToBoxes of an arg, the template lookup) must
   not itself fire a message, or the still-active handler would re-enter and loop.
   A message fired here is Quiet'd -> reported to the handler as shown=False ->
   falls to the no-op below, so there is no recursion. *)
handleMsg[Hold[Message[MessageName[sym_, tag_String], margs___], True]] := Quiet @
    AppendTo[msgs, messageBoxData[
        messageNameString[Unevaluated[sym]] <> "::" <> tag,
        With[{t = MessageName[sym, tag]}, If[StringQ[t], t, MessageName[General, tag]]],
        {margs}]]
handleMsg[_] := Null

(* legacy: an OLD cache entry stored messages as plain text, where a styled
   RawBoxes name dumped as literal "RawBoxes[StyleBox[RowBox[{name, ::, tag}],
   MessageName]]" - recover "name::tag" so a cached page still reads cleanly. *)
cleanMessageText[s_String] := StringReplace[s,
    "RawBoxes[StyleBox[RowBox[{" ~~ name : Shortest[__] ~~ ", ::, " ~~
        tag : Shortest[__] ~~ "}], MessageName]]" :> StringTrim[name] <> "::" <> StringTrim[tag]]

(* a captured message -> a notebook "Message" cell: box data (the new box-level
   capture) wraps directly; a legacy text string is cleaned and wrapped. *)
messageCell[s_String] := Cell[cleanMessageText[s], "Message", "MSG"]
messageCell[box_] := Cell[BoxData[box], "Message", "MSG"]

(* Captured Print / Echo output -> a notebook "Print" cell.
   Print is intercepted by Block-shadowing the symbol (rebinding $Output
   does NOT re-route Print under `wl -f`: it writes straight to stdout via
   a hardcoded channel; only a local Block-binding on the Protected symbol
   intercepts). Each arg is coerced individually: a string splices as a
   literal box leaf (matching notebook Print's "unquoted strings"
   semantics), any other expression goes through ToBoxes - so
   Print[graphic] / Print[image] / Print[dataset] / Print[typeset] all
   render correctly in the resulting cell instead of collapsing to
   "-Graphics-" the way a `ToString` round-trip would. *)
printArgBoxes[s_String] := s
printArgBoxes[expr_] := ToBoxes[expr]

printCellFromArgs[args_List] := With[{bs = printArgBoxes /@ args},
    Cell[BoxData[If[Length[bs] === 1, First[bs], RowBox[bs]]], "Print"]
]

(* Backwards-compat: old cache entries stored Print output as plain text
   chunks. Wrap any string entries in a Print cell on the way out. *)
asPrintCell[s_String] := Cell[s, "Print"]
asPrintCell[c_Cell] := c
asPrintCell[other_] := Cell[ToString[other, InputForm], "Print"]

(* A number's box string carries the precision marks the front end hides when it shows the
   number ("2.5`", "3.14`10."); the twin's text shows the number as the front end does. *)
displayedNumberText[s_String] := StringReplace[s,
    RegularExpression["^(-?\\d+\\.?\\d*)`[\\d.]*$"] -> "$1"]

(* box -> plain text, for the markdown twin's blockquote of a captured message, read as the
   front end shows it: a StyleBox keeps only its content; a RowBox, and the TemplateBox a Row
   boxes to, join their parts (a ResourceFunctionMessage message arrives as such a Row); a
   string literal shows without its quotes and escapes. *)
msgBoxText[s_String] /; StringLength[s] >= 2 && StringStartsQ[s, "\""] && StringEndsQ[s, "\""] :=
    StringReplace[StringTake[s, {2, -2}], {"\\\"" -> "\"", "\\\\" -> "\\", "\\n" -> "\n", "\\t" -> "\t"}]
msgBoxText[s_String] := displayedNumberText[s]
msgBoxText[RowBox[xs_List]] := StringJoin[msgBoxText /@ xs]
msgBoxText[TemplateBox[xs_List, "RowDefault", ___]] := StringJoin[msgBoxText /@ xs]
msgBoxText[TemplateBox[{sep_, _, xs___}, "RowWithSeparators", ___]] := StringRiffle[msgBoxText /@ {xs}, msgBoxText[sep]]
msgBoxText[(StyleBox | TagBox | InterpretationBox | FrameBox)[b_, ___]] := msgBoxText[b]
(* a fraction, a power, a subscript and a root read in linear syntax, as the message's argument is
   written: 1/0, x^(a+b); a part of more than one piece is parenthesized *)
msgBoxText[FractionBox[a_, b_]] := msgBoxPart[a] <> "/" <> msgBoxPart[b]
msgBoxText[SuperscriptBox[a_, b_]] := msgBoxPart[a] <> "^" <> msgBoxPart[b]
msgBoxText[SubscriptBox[a_, b_]] := "Subscript[" <> msgBoxText[a] <> ", " <> msgBoxText[b] <> "]"
msgBoxText[SqrtBox[a_]] := "Sqrt[" <> msgBoxText[a] <> "]"
msgBoxText[b_] := ToString[b, InputForm]
msgBoxPart[b : RowBox[{_, __}]] := "(" <> msgBoxText[b] <> ")"
msgBoxPart[b_] := msgBoxText[b]

(* Plain-text rendering of captured messages / prints for the markdown twin.
   A box-level message renders via msgBoxText; a legacy text string is cleaned.
   Print cells may be rich - a string-only Print becomes a blockquote, anything
   richer rasterises to a screenshot image. *)
messageMd[s_String] := "> " <> StringReplace[StringTrim[cleanMessageText[s]], "\n" -> "\n> "]
messageMd[box_] := With[{t = StringTrim[msgBoxText[box]]},
    If[t === "", "", "> " <> StringReplace[t, "\n" -> "\n> "]]]

(* Extract a textual form from a captured Print cell, or Missing if it
   carries rich content (a GraphicsBox, a Dataset, a TemplateBox, ...).
   Used by the twin renderer to decide between a blockquote and a
   rasterised image. *)
printTextForm[s_String] := s
printTextForm[Cell[s_String, "Print", ___]] := s
printTextForm[Cell[BoxData[s_String], "Print", ___]] := displayedNumberText[s]
printTextForm[Cell[BoxData[RowBox[lst_List]], "Print", ___]] /;
    AllTrue[lst, StringQ] := StringJoin[displayedNumberText /@ lst]
printTextForm[_] := Missing["Rich"]

(* Capture EVERYTHING a cell's evaluation would produce in a real notebook,
   without relying on the FE-driven NotebookEvaluate (which hangs in headless
   `wl` since there is no FE->kernel link to drive it). Three complementary
   mechanisms cover the four observable channels:

   - Messages: redirect $Messages to a private write stream. Captures every
     fired message including the OptionValue::optnf / General::newsym noise
     Wolfram's framework fires per Plot (mostly suppressed by $Off / Stop /
     Internal`InheritedBlock in Charting). Redirecting the print stream is
     the *one* mechanism that respects all of those - whatever the kernel
     decides to actually print, we capture verbatim.

   - Print / Echo: Block-shadow the symbols. In script mode ($Output is
     {OutputStream[stdout]}, no FE link), rebinding $Output does NOT
     re-route Print - it writes straight to stdout via a hardcoded channel.
     A local Block-binding on the Protected symbol works inside the
     dynamic scope without touching the global definition.

   - Intermediate Output values: parse the cell source into top-level
     statements (Hold[s1, s2, ..., sN]) and evaluate each in order. A
     statement whose held form is CompoundExpression[..., Null] (a
     `;`-terminated source line) suppresses its Output cell - matching
     notebook semantics. Plain expressions emit one Output per statement,
     so a cell with `1+1\n2+2\n3+3` round-trips with three Output cells,
     not just the last value Get returned previously.

   - CellPrint: Block-shadow to capture cells injected by EchoFunction,
     ResourceObject scrapers, or hand-written CellPrint calls. The captured
     cells render in-line right after the Print/Echo cells.

   Returns <|"outs" -> {boxes-or-Missing per non-suppressed statement},
              "msgs" -> {message text, ...},
              "prints" -> {print text, ...},
              "cells" -> {injected cell, ...}|>.
   Failed Get / parse returns "outs" -> {Missing[]} so callers downstream
   still see the failure as a no-output cell rather than a crash. *)
captureCellRun[code_String, opts_Association : <||>] := Block[{stmts, outs, cellsExtra, msgs, prints},
    stmts = Quiet @ ToExpression[code, InputForm, Hold];
    If[Head[stmts] =!= Hold, stmts = Hold[code]];  (* parse failure: re-run for the message *)
    outs = {};
    cellsExtra = {};
    prints = {};
    msgs = {};
    (* $Messages -> {} suppresses the kernel's default text output; messages are
       captured at the box level by the Internal`HandlerBlock below (handleMsg
       AppendTo's the Block-local msgs via dynamic scope). *)
    Block[{$Messages = {}, Print, Echo, CellPrint},
        (* Print accumulates a real Cell built from the args, not a text
           chunk - so Print[graphics], Print[image], Print[dataset], or
           Print["count: ", n] each render correctly downstream. *)
        Print[args___] := (AppendTo[prints, printCellFromArgs[{args}]]; Null);
        (* an echo reads as the front end's Echo cell does, after its \[RightGuillemet] marker *)
        Echo[e_] := (Print["\[RightGuillemet] ", e]; e);
        Echo[e_, label_] := (Print["\[RightGuillemet] ", label, " ", e]; e);
        Echo[e_, label_, f_] := (Print["\[RightGuillemet] ", label, " ", f[e]]; e);
        CellPrint[c_Cell] := (AppendTo[cellsExtra, c]; Null);
        CellPrint[cs_List] := (cellsExtra = Join[cellsExtra, Cases[cs, _Cell]]; Null);
        (* Walk statements: each held position is extracted with Extract,
           which preserves the Hold wrapper so we can inspect its surface
           form before releasing it. A CompoundExpression[..., Null] tail
           is the source's "no output" mark - skip emission for that. The
           HandlerBlock captures every message fired inside this walk. *)
        Internal`HandlerBlock[{"Message", handleMsg},
            Do[
                With[{heldStmt = Extract[stmts, i, Hold]},
                    If[ MatchQ[heldStmt, Hold[CompoundExpression[___, Null]]],
                        (* suppressed - evaluate for side effects, no Output *)
                        ReleaseHold[heldStmt],
                        (* Quiet Syntax:: while rendering the result: typesetting a
                           TraditionalForm[HoldForm[...]] display label (e.g. a Manipulate Item
                           showing a vector/fraction) reparses its ASCII form and fires a spurious
                           Syntax::sntx, spamming the build though the notebook is correct (issue
                           #59). The statement itself already parsed at the top-level ToExpression,
                           so a syntax message here is never a real parse error. *)
                        AppendTo[outs, Quiet[outputBoxes[ReleaseHold[heldStmt], opts],
                            {Syntax::sntx, Syntax::sntxi, Syntax::sntxb, Syntax::tsntxi}]]
                    ]
                ],
                {i, Length[stmts]}
            ]
        ]
    ];
    <|"outs" -> outs, "msgs" -> msgs, "prints" -> prints, "cells" -> cellsExtra|>
]

(* the evaluator's function of the key applied to the arguments, where there is an evaluator with
   one *)
evaluatorCall[state_Association, key_String, args___] := With[{evaluator = Lookup[state, "evaluator", Automatic]},
    If[AssociationQ[evaluator] && KeyExistsQ[evaluator, key], evaluator[key][args]]
]

(* Snapshot every symbol currently bound in the document context tree -
   "ctx`*" matches symbols in ctx; "ctx`**`*" matches symbols in every
   sub-context underneath ctx (a single "ctx`**" only matches the
   immediate context). *)
docContextSymbols[ctx_String] := Join[
    Quiet @ Names[ctx <> "*"],
    Quiet @ Names[ctx <> "**`*"]
]

(* A reset clears every symbol introduced AFTER the protected baseline was
   captured, drops the cumulative code chain so the next cell's cache key
   starts fresh, and ClearSystemCache[]s so any AutoMemoization / Once
   entries do not leak. The baseline (state["protected"]) is the set of
   symbols defined by the document's "## Definition" section - captured
   at the first reset boundary that follows that section (see accumEval).
   While protected is still None, the doc hasn't crossed the boundary
   yet, so nothing is cleared - this lets all "## Definition" code finish
   without losing its own bindings on the intervening heading boundary
   inside the definition area.  The host session's Global` and unrelated
   paclets are left alone - only the per-doc context tree is wiped. *)
resetState[state_] := If[
    state["protected"] === None,
    (* pre-definition area: every bound symbol is kept, and the code chain
       restarts from the setup code so far *)
    (ClearSystemCache[]; <|state, "code" -> state["base"]|>),
    Block[{toRemove = Complement[docContextSymbols[state["ctx"]], state["protected"]], defined},
        (* the names that had a value, before the reset clears them: a name a section only
           mentioned, a symbolic x, was never defined there *)
        defined = Select[ToExpression[#, InputForm, HoldComplete] & /@ toRemove, ! undefinedSymbolQ[#] &];
        If[toRemove =!= {}, Quiet @ ClearAll @@ toRemove];
        ClearSystemCache[];
        evaluatorCall[state, "Reset"];
        <|state, "code" -> state["base"], "cleared" -> Union[state["cleared"], defined]|>
    ]
]

evalCell[state_, b_] /; KeyExistsQ[$cachedCells, state["index"]] :=
    (* a cell of a section taken from the cache, known by its place among the executable cells: its
       result as kept, and the code chain moved on. A cell of a section that is evaluated runs, even
       where a cached cell has the same code and so the same key, as the opening x = ... of two
       sections has: the cells after it read what it binds. *)
    With[{code = state["code"] <> mdSep <> b["Code"] <> cellSalt[b]},
        <|state, "code" -> code,
          "base" -> If[state["protected"] === None, state["base"] <> mdSep <> b["Code"] <> cellSalt[b], state["base"]],
          "out" -> Append[state["out"], stableHash[code] -> $cachedCells[state["index"]]]|>
    ]
evalCell[state_, b_] := Block[{code = state["code"] <> mdSep <> b["Code"] <> cellSalt[b], captured},
    (* captureCellRun parses b["Code"] into top-level statements via
       ToExpression[..., Hold] so every statement runs in document order
       and each non-`;`-suppressed value contributes its own Output - matching
       how a notebook cell with multiple expressions renders multiple Out[n]s.
       outputBoxes is applied per-value inside the capture (the cell's options
       e.g. "screenshot" / "tear" / "image" route through to each output). *)
    captured = If[AssociationQ[state["evaluator"]], state["evaluator"]["Evaluate"][b["Code"], b["Options"]], captureCellRun[b["Code"], b["Options"]]];
    With[{stale = staleSymbols[b["Code"], state["cleared"]]},
        If[ stale =!= {}, captured = <|captured, "stale" -> <|"Heading" -> state["heading"], "Symbols" -> stale|>|>]
    ];
    <|state, "code" -> code,
      "base" -> If[state["protected"] === None, state["base"] <> mdSep <> b["Code"] <> cellSalt[b], state["base"]],
      "out" -> Append[state["out"], stableHash[code] -> captured]|>
]

(* The names a cell reads that an earlier section gave a value and a reset cleared, and that are
   still undefined after the cell ran. They evaluate to themselves without a message of their own,
   so the conversion reports them (MarkdownToNotebook::section). *)
staleSymbols[_String, {}] := {}
staleSymbols[code_String, cleared_List] := With[
    {held = If[SyntaxQ[code], ToExpression[code, InputForm, Hold], Hold[]]},
    With[{bound = boundSymbols[held]},
        DeleteDuplicates @ Cases[held,
            s_Symbol /; MemberQ[cleared, HoldComplete[s]] && ! MemberQ[bound, HoldComplete[s]] && undefinedSymbolQ[HoldComplete[s]] :>
                SymbolName[Unevaluated[s]],
            {0, Infinity}, Heads -> True]
    ]
]

(* the names a cell binds or only tests, rather than reads: pattern names, the variables of a
   scoping construct or a pure function, iterator variables, {x, ...} after a function's first
   argument, and the names it tests with ValueQ or clears *)
boundSymbols[held_] := DeleteDuplicates @ Join[
    Flatten @ Cases[held, (Verbatim[ValueQ] | Verbatim[Clear] | Verbatim[ClearAll] | Verbatim[Remove] | Verbatim[Unset])[arguments___] :>
        Cases[Unevaluated[{arguments}], s_Symbol :> HoldComplete[s], {0, Infinity}, Heads -> True],
        {0, Infinity}, Heads -> True],
    Cases[held, Verbatim[Pattern][s_Symbol, _] :> HoldComplete[s], {0, Infinity}, Heads -> True],
    Cases[held, Verbatim[Function][s_Symbol, __] :> HoldComplete[s], {0, Infinity}, Heads -> True],
    Flatten @ Cases[held, (Verbatim[Module] | Verbatim[Block] | Verbatim[With] | Verbatim[DynamicModule] | Verbatim[Function])[vars_List, __] :>
        Cases[Unevaluated[vars], s_Symbol | Verbatim[Set][s_Symbol, _] | Verbatim[SetDelayed][s_Symbol, _] :> HoldComplete[s]],
        {0, Infinity}, Heads -> True],
    Flatten @ Cases[held, _[_, iterators__] :> Cases[Unevaluated[{iterators}], {s_Symbol, __} :> HoldComplete[s]],
        {0, Infinity}, Heads -> True]
]

undefinedSymbolQ[HoldComplete[s_Symbol]] := OwnValues[s] === {} && DownValues[s] === {} && UpValues[s] === {} && SubValues[s] === {}

(* The protected baseline is the document's setup section - the one the rest of the
   document is written against: "## Definition" for a FunctionResource, "## Content"
   for an Example (its content elements), "## Initialization" for a Demonstration or
   Chapter. Those bindings survive every later delimiter; everything the document
   defines after them is cleared at each one. The baseline is snapshotted when that
   section ENDS - the first heading at its own level or higher - so setup code spread
   over several "###" subheadings keeps its bindings while the section is still
   running. A document with no setup section starts from an empty baseline (see
   evaluateAll), so every delimiter clears everything it has defined. *)
$setupSections = {"definition", "content", "initialization"}

(* the templates whose documents are one narrative, evaluated in one context by default *)
$narrativeTemplates = {"TechNote", "Overview", "ComputationalEssay", "BlogEssay", "Presentation"}
$setupHeadingQ[b_Association] :=
    b["Type"] === "Heading" && MemberQ[$setupSections, ToLowerCase[StringTrim[b["Text"]]]]
$setupHeadingQ[_] := False

captureProtectedQ[state_, b_] :=
    state["protected"] === None && IntegerQ[state["defLevel"]] &&
        b["Type"] === "Heading" && ! $setupHeadingQ[b] &&
        b["Level"] <= state["defLevel"]

(* fold step: per "EvaluateSeparator" mode, reset before this item if it is
   a boundary, then evaluate if it is an executable cell. Separator /
   Heading blocks just trigger a reset; in mode All every executable cell
   triggers a reset before its own evaluation. Capture the protected
   baseline before clearing if this boundary ends the setup section. *)
accumEval[state0_, b_] := Block[{state = state0, s},
    If[ b["Type"] === "Heading", state = <|state, "heading" -> b["Text"]|>];
    If[ captureProtectedQ[state, b],
        state = <|state, "protected" -> docContextSymbols[state["ctx"]]|>;
        evaluatorCall[state, "Baseline"]
    ];
    If[ $setupHeadingQ[b], state = <|state, "defLevel" -> b["Level"]|>];
    s = If[resetBoundaryQ[state["mode"], b], resetState[state], state];
    If[executableQ[b], evalCell[<|s, "index" -> s["index"] + 1|>, b], s]
]

(* Pre-load every package whose first use during evaluation would otherwise
   fire setup-time chatter (General::newsym for each interned symbol, ::shdw
   for cross-context shadowing, Pattern::patv from package-private code) -
   that chatter then fires HERE, outside the per-cell capture scope, where
   Quiet swallows it. Without preloading, the first cell that touches such a
   package "owns" hundreds of bookkeeping messages that have nothing to do
   with what the cell's author wrote, and the FE doesn't show them either
   (by the time the user clicks Run the package is already loaded).

   The list spans:
     - $framePackages: the resource framework Wolfram lazy-loads on first
       use of ResourceObject[EvaluationNotebook[]] /
       DefinitionNotebookClient`Check... / DocumentationBuild. The pair
       ResourceSystemClient`DefinitionNotebook` and DefinitionNotebookClient`
       defines dozens of overlapping symbol names and triggers a flood of
       ::shdw warnings unless both are loaded together up front.
     - the document's own context path (so a resource that depends on a
       paclet has the paclet ready when an example calls it).

   A genuine load failure for any of these is benign here - we just don't
   pre-load it, and the first cell that actually uses it surfaces the real
   error in context. *)
$framePackages = {
    "ResourceSystemClient`",
    "DefinitionNotebookClient`",
    "DocumentationTools`"
}
preloadContextPath[ctxPath_List] := (
    Quiet @ Scan[
        Quiet @ Check[Needs[#], Null] &,
        DeleteDuplicates @ Select[Join[$framePackages, ctxPath], # =!= "System`" &]
    ];
    (* A paclet may keep its public symbols in subcontexts of its primary
       context (see symbolInContextQ); the loader normally prepends those to
       $ContextPath as it Gets each subpackage, but when the paclet is already
       loaded the Needs above is a no-op and the example evaluator's
       Block-scoped $ContextPath never sees them - so bare documented names
       would parse into the private example context and stay unevaluated.
       Put every public subcontext of the requested contexts on the path
       explicitly. An internal one (see internalContextQ) stays off it, as it
       does after a reader's own Needs: a page that defines a helper of its own
       would otherwise redefine the paclet's internal function of that name, for
       itself and for every later page on this kernel, and scoped temporaries
       (a$, b$ from a Function[{a,b},...]) would fire spurious General::shdw.
       An internal context the page itself names stays on the path. *)
    $ContextPath = DeleteDuplicates @ Join[
        $ContextPath,
        Flatten @ Map[
            Function[ctx, Select[Contexts[ctx <> "*"], ! internalContextQ[#, ctx] &]],
            DeleteCases[ctxPath, "System`"]
        ]
    ]
)

(* whether a subcontext of base holds a paclet's internals: a segment below base ends
   in "Private", which covers `Foo`Private``, a named `Foo`LaTeXPrivate`` and a
   structured package's `Foo`File`PackagePrivate``, or in "PackageScope", where a
   structured package keeps the symbols its files share. *)
internalContextQ[ctx_String, base_String] :=
    AnyTrue[StringSplit[StringDelete[ctx, StartOfString ~~ base], "`"], StringEndsQ["Private" | "PackageScope"]]

(* Install a one-symbol forwarding alias in the per-doc context so example
   cells in a self-referential document can call MarkdownToNotebook
   unqualified WITHOUT having Context[MarkdownToNotebook] on $ContextPath
   (which would expose every internal helper and Block local as a public
   symbol the example can collide with - see issue #5).

   Sets the OwnValue of <ctx>`MarkdownToNotebook to the real
   MarkdownToNotebook symbol, so an example's `MarkdownToNotebook[...]`
   resolves to <ctx>`MarkdownToNotebook (via $Context lookup at parse
   time), then evaluates to MarkdownToNotebook[...] via the OwnValue.

   $Context is rebound to ctx and $ContextPath stripped to System` for
   the ToExpression call so the LHS interns into ctx (creating
   ctx`MarkdownToNotebook) while the RHS - a fully qualified name -
   resolves to the real symbol regardless. *)
installSelfAlias[ctx_String] := With[{realName = Context[MarkdownToNotebook] <> "MarkdownToNotebook"},
    Block[{$Context = ctx, $ContextPath = {"System`"}},
        Quiet @ ToExpression["MarkdownToNotebook = " <> realName, InputForm]
    ]
]

(* a front end is active for the whole pass so an example may open the notebook it
   produces (NotebookPut) and have its thumbnail captured (see outputBoxes). An evaluator, as
   "Evaluator" gives one, evaluates the cells in place of captureCellRun, on a kernel of its own:
   its "Start" is given the page's context path before the first cell, to load there what this
   kernel would load here, its "Baseline" is called where the setup's bindings are kept, and its
   "Reset" at each reset after them. *)
evaluateAll[items_List, ctx_String, ctxPath_List, mode_, evaluator_ : Automatic] := Block[{$Context = ctx, $ContextPath = ctxPath},
    If[ evaluator === Automatic, preloadContextPath[ctxPath], evaluatorCall[<|"evaluator" -> evaluator|>, "Start", ctxPath]];
    UsingFrontEnd[Fold[accumEval,
        <|"code" -> $exampleSalt, "base" -> $exampleSalt, "cleared" -> {}, "heading" -> "", "out" -> <||>, "ctx" -> ctx, "mode" -> mode, "evaluator" -> evaluator, "index" -> 0,
          (* no setup section to protect means an empty baseline from the start,
             so the first delimiter already clears whatever the document bound *)
          "protected" -> If[AnyTrue[items, $setupHeadingQ], None, {}],
          "defLevel" -> None|>,
        items]]["out"]
]

(* attach each executable block's output (by cumulative hash) so builders read
   block["OutputBoxes"] / block["Messages"] directly instead of recomputing hashes.
   The cache entry is normally an Association <|"out" -> boxes, "msgs" -> {...}|>;
   accept the legacy raw-boxes form too (older cache entries with no message data). *)
annotateOutputs[blocks_List, hashes_List, outputs_] := Block[{i = 0, walk},
    walk[b_] := Which[
        executableQ[b],
            Block[{entry, outsList, msgs, prints, cellsExtra},
                i += 1;
                entry = Lookup[outputs, hashes[[i]], Missing[]];
                (* Three cache shapes to accommodate:
                     - new: <|"outs" -> {boxes...}, "msgs" -> ..., "prints" -> ..., "cells" -> {...}|>
                     - intermediate: <|"out" -> boxes, "msgs" -> ..., "prints" -> ...|>
                     - legacy: bare boxes (no association)
                   The "outs" list may be empty (a cell whose only statements
                   are `;`-suppressed) - that's intentional, render as
                   input + prints + messages with no Output cell. *)
                {outsList, msgs, prints, cellsExtra} = Which[
                    AssociationQ[entry] && KeyExistsQ[entry, "outs"],
                        {entry["outs"], Lookup[entry, "msgs", {}],
                         Lookup[entry, "prints", {}],
                         (* a "PrintTemporary" cell, such as a progress monitor's, is
                            gone from a notebook once its evaluation ends, so the
                            page does not keep it either *)
                         DeleteCases[Lookup[entry, "cells", {}], Cell[_, "PrintTemporary", ___]]},
                    AssociationQ[entry] && KeyExistsQ[entry, "out"],
                        {{entry["out"]}, Lookup[entry, "msgs", {}],
                         Lookup[entry, "prints", {}], {}},
                    True,
                        {{entry}, {}, {}, {}}
                ];
                Append[Append[Append[Append[
                    Append[b, "OutputBoxes" -> First[outsList, Missing[]]],
                    "Outputs" -> outsList],
                    "Messages" -> msgs],
                    "Prints" -> prints],
                    "ExtraCells" -> cellsExtra]
            ],
        b["Type"] === "Div",
            (* recurse: walk the Div's inner blocks, the counter `i`
               continues from the outer walk so each cell's hash and
               output map line up. *)
            Append[b, "Blocks" -> walk /@ b["Blocks"]],
        True, b
    ];
    walk /@ blocks
]

(* === notebook cell builders === *)

(* known example-section keys, in canonical render order. The list is the union of
   conventions across templates (FunctionResource uses Basic / Scope / Options / ... ;
   Data uses Basic / Scope & Additional Elements / Visualizations / Analysis); each
   doc supplies whatever subset is meaningful, and exampleNotebookSlot renders only
   the present sections in this order. *)
$exampleOrder = {
    (* sectionKey normalises " & " -> " and ", so the lookup keys must
       match the normalised form (issue #12; dual of #8). *)
    "basic examples", "scope", "scope and additional elements",
    "generalizations and extensions", "options", "applications",
    "visualizations", "analysis",
    "properties and relations", "possible issues", "neat examples",
    "requirements"
}

$exampleTitle = <|
    "basic examples" -> "Basic Examples",
    "scope" -> "Scope",
    "scope and additional elements" -> "Scope & Additional Elements",
    "generalizations and extensions" -> "Generalizations & Extensions",
    "options" -> "Options",
    "applications" -> "Applications",
    "visualizations" -> "Visualizations",
    "analysis" -> "Analysis",
    "properties and relations" -> "Properties and Relations",
    "possible issues" -> "Possible Issues",
    "neat examples" -> "Neat Examples",
    "requirements" -> "Requirements"
|>

$osCanonical = <|
    "windows" -> "Windows", "mac" -> "MacOSX", "macosx" -> "MacOSX",
    "linux" -> "Unix", "unix" -> "Unix"
|>

asList[x_List] := x
asList[x_] := {x}

(* a TemplateSlot's default content, used as both the cell shape to clone and
   the fallback when the markdown supplies nothing for that slot. *)
(* An unfilled slot keeps the template's default cells; tag each with "MTNUnfilled"
   so NotebookToMarkdown can recognize untouched placeholder content (the Author
   Notes stub, the MyFunction[x,y] Tests seed) and omit it from the recovered
   markdown. The tag is stripped again the moment a slot is actually filled
   (cleanCell below), so authored content never carries it. *)
markUnfilled[v_] := v /. {
    Cell[c_, s_String, o1___, CellTags -> t_, o2___] :>
        Cell[c, s, o1, CellTags -> DeleteDuplicates @ Append[Flatten[{t}], "MTNUnfilled"], o2],
    cell : Cell[_, _String, o___] /; FreeQ[{o}, CellTags] :> Append[cell, CellTags -> {"MTNUnfilled"}]
}
slotDefault[opts_List] := markUnfilled @ FirstCase[opts, (DefaultValue -> v_) :> v, {}]

(* drop the markers that flag a cell as an unfilled template placeholder *)
cleanCell[cell_] := DeleteCases[
    cell /. (CellTags -> t_) :> (CellTags -> DeleteCases[Flatten[{t}], "DefaultContent" | "MTNUnfilled"]),
    CellID -> _,
    {1}
]

fillTextCells[opts_, text_String] := Block[{def = slotDefault[opts]},
    If[ def === {} || text === "",
        def,
        {cleanCell @ ReplacePart[First[def], 1 -> text]}
    ]
]

(* like fillTextCells, but the text keeps its inline formatting (`code` spans
   become templated InlineFormula, links become hyperlinks) by replacing the
   cell content with TextData rather than a bare string. *)
fillTextDataCells[opts_, text_String] := Block[{def = slotDefault[opts]},
    If[ def === {} || StringTrim[text] === "",
        def,
        {cleanCell @ ReplacePart[First[def], 1 -> TextData @ inlineTextData[text]]}
    ]
]

(* a cell for each paragraph, as the template's own cell *)
fillParagraphCells[opts_, paragraphs_List] := If[ paragraphs === {} || slotDefault[opts] === {},
    slotDefault[opts],
    Catenate[fillTextDataCells[opts, #] & /@ paragraphs]
]

fillListCells[opts_, items_List] := Block[{def = slotDefault[opts], vals = DeleteCases[items, ""]},
    If[ def === {} || vals === {},
        def,
        Map[cleanCell @ ReplacePart[First[def], 1 -> #] &, vals]
    ]
]

(* The label of a markdown link, "[...]", as CommonMark reads it: any text in which a
   bracket is \-escaped or one of a balanced pair, so "[f[x]](url)" and "[Out\[n\]](url)"
   are links. A regular expression, whose group 2 matches a pair to any depth by
   recursion; group 1 is the label's text. *)
$linkLabelRegex = "\\[((?:[^\\[\\]\\\\]|\\\\.|(\\[(?:[^\\[\\]\\\\]|\\\\.|(?2))*\\]))+)\\]";

(* like fillListCells, but an item may be a markdown link [label](url), rendered
   as a labeled hyperlink (the resource Check asks for labeled links, not raw
   URLs); a plain string stays as text. The ButtonBox sits directly in TextData
   (not inside BoxData) so the label stays a String literal - inside BoxData the
   front end would reparse a multi-word label into a RowBox, which the resource
   scraper's ButtonBox[_String, ...] link pattern would then miss. *)
(* the URL runs greedily to the LAST closing paren, so a URL containing parens or a
   paren-adjacent anchor - .../196_(number)#196_algorithm - stays whole (issue seen
   on save-back: the shortest match cut the link at the first ")"). *)
linkItemContent[item_String] := Block[{
    m = StringCases[StringTrim[item], RegularExpression["^" <> $linkLabelRegex <> "\\((.+)\\)$"] :> {"$1", "$3"}, 1]
},
    If[ m === {},
        item,
        TextData[{ButtonBox[unescapeMarkdownPunctuation[First @ First @ m], BaseStyle -> "Hyperlink", ButtonData -> {URL[Last @ First @ m], None}]}]
    ]
]

(* Every generated link cell is a copy of the SAME template default cell, so without an
   explicit CellID they share one (or, after cleanCell strips it, none). The ref-page
   scraper (ResourceSystemClient's validateHyperlinks -> itemCellContents) keys the link
   Item cells by CellID, so non-distinct IDs collapse the whole list to a single link.
   Stamp each with a stable per-item CellID (Hash of the source markdown, folded into
   the signed 32-bit range Export "NB" writes, so rebuilds are idempotent) to keep
   every link distinct. *)
fillLinkCells[opts_, items_List] := Block[{def = slotDefault[opts], vals = DeleteCases[items, ""]},
    If[ def === {} || vals === {},
        def,
        Map[Append[cleanCell @ ReplacePart[First[def], 1 -> linkItemContent[#]], CellID -> Mod[stableHash[#], 2^31 - 1] + 1] &, vals]
    ]
]

fillCheckbox[property_String, checked_List, type_String : "Function"] := {
    DefinitionNotebookClient`CheckboxesCell[<|
        "ResourceType" -> type, "Property" -> property, "Checked" -> checked
    |>]
}

(* a single whitespace-free token that reads as literal text rather than Wolfram
   code - a filesystem path / URL / dotted filename (`~/.prime/config.json`,
   `config.json`, `/usr/local/bin`, `https://x/y`) or a hyphen-joined identifier
   (`claude-opus-4-7`, `some-package`). Reparsing such a token through the front
   end tokenises its `/` `.` `~` `-` as WL operators (ReplaceAll, Dot, Subtract,
   ...), so it renders with stray operator spacing (`config . json`,
   `claude - opus - 4 - 7`). These are never meaningful bare WL, so keep them
   verbatim. A real code cell never matches: it carries whitespace or a
   call/bracket shape, not a lone operator-joined token; a genuine number
   (`3.14`, `1.5e3`) has no alphabetic extension and no interior hyphen, so it
   still reparses; and a single symbol (`Range`) has no operator at all. A postfix
   application written tight (`f//N`, `;//Memoize`) is code though it holds a "/":
   a path never carries a "//" outside its "://" (a lone `//` stays the literal token). *)
postfixCodeQ[s_String] := StringContainsQ[StringReplace[s, "://" -> ""], "//"] && ! StringMatchQ[s, "/" ..]
verbatimInlineQ[s_String] := StringFreeQ[s, Whitespace] && ! postfixCodeQ[s] && Or[
    StringStartsQ[s, "~" | "/" | "./" | "../"],
    StringMatchQ[s, "." ~~ LetterCharacter ~~ ___],   (* dotfile: .gitignore, .prime *)
    StringContainsQ[s, "://"],
    StringContainsQ[s, "/"],
    StringMatchQ[s, (WordCharacter | "-" | "_" | ".") .. ~~ "." ~~ LetterCharacter ..],
    (* hyphen-joined word segments: a kebab identifier or model id, where the
       interior `-` would otherwise parse as Subtract *)
    StringMatchQ[s, WordCharacter .. ~~ ("-" ~~ WordCharacter ..) ..]
]

(* literal input boxes for a code string: parse it through the front end the way
   typing it would (ReparseBoxStructurePacket), so the boxes are the *code*.
   ToBoxes[Defer[...]] instead *renders* display heads (Framed, Style, Grid, Row,
   RGBColor, ...) into frames/swatches, corrupting the Input cell. Fall back to
   the Defer parse, then the raw string, if the front end is unavailable. *)
(* the four inert box-structure tokens of linear syntax (the ASCII form
   NotebookToMarkdown emits) mapped to the active PUA codes the front end writes
   when content is typeset (issue #35); ReparseBoxStructurePacket does not
   reactivate them inside a string literal, so a typeset PlotLabel / ket label
   would otherwise rebuild as literal ASCII instead of a subscript. *)
$linearSyntaxReactivate = {
    "\\!" -> FromCharacterCode[63425], "\\(" -> FromCharacterCode[63433],
    "\\*" -> FromCharacterCode[63432], "\\)" -> FromCharacterCode[63424]};
(* the inert linear-syntax group opener (backslash-bang backslash-paren), assembled
   from pieces so the converter's own source carries no literal run of it to
   self-match. Every group opens with this regardless of what follows - "\*<box>",
   a form tag ("TraditionalForm`..."), or a bare group - so gating on it catches all
   three (issue #57), not just the star-box shape. *)
$linearSyntaxLeadIn = StringJoin["\\", "!", "\\", "("];
(* a cell whose ENTIRE source is one string literal carrying that inert lead-in is
   a typeset string label (a PlotLabel, a ket, a TableHeadings entry). Reactivation
   is restricted to such a whole-string-literal cell, so ordinary code that merely
   mentions the tokens - including this converter's own source and its tests - is
   never rewritten. *)
stringLabelQ[s_String] := StringStartsQ[s, "\""] && StringEndsQ[s, "\""] &&
    StringContainsQ[s, $linearSyntaxLeadIn]

inputBoxes[code_String] := Block[{boxes, parsed, trimmed = StringTrim[code]},
    If[ stringLabelQ[trimmed],
        (* a typeset string label is WL box syntax, not LaTeX: reactivate its inert
           tokens so it renders, and skip the guards below (its own escaped newline
           must not trip the LaTeX guard). *)
        trimmed = StringReplace[trimmed, $linearSyntaxReactivate],
        (* LaTeX-style "\command" sequences (\left, \right, \sqrt, \to, \notin, ...)
           collide with Wolfram's string-escape syntax: the front end's reparser
           interprets "\r" / "\n" / "\t" / "\b" / "\f" as their control-character
           escapes, so "\right" gets tokenised as "\r" + "ight". For inputs
           containing backslash + two-or-more-letter commands - never valid bare
           WL, but the normal shape of inline LaTeX - skip the reparse and emit the
           raw string so it renders verbatim. "\[Name]" Wolfram named characters
           are unaffected because they have "[" (not a letter) after the backslash. *)
        (* exempt a cell that carries linear syntax: its lead-in followed by a letter
           (e.g. the newline before "SubscriptBox" in a multiline box) is WL box code,
           not LaTeX, and must reach the reparse + reactivation below (issue #58). *)
        If[StringContainsQ[trimmed, "\\" ~~ LetterCharacter ~~ LetterCharacter] &&
            ! StringContainsQ[trimmed, $linearSyntaxLeadIn],
            Return[trimmed]
        ];
        (* a path / URL / dotted filename: keep verbatim (see verbatimInlineQ). *)
        If[verbatimInlineQ[trimmed], Return[trimmed]]
    ];
    boxes = Quiet @ UsingFrontEnd @ MathLink`CallFrontEnd[FrontEnd`ReparseBoxStructurePacket[trimmed]];
    If[ FreeQ[boxes, $Failed] && (StringQ[boxes] || ! AtomQ[boxes]),
        reactivateStringLinearSyntax @ fixBlankHead[boxes],
        parsed = Quiet @ ToExpression[code, StandardForm, Defer];
        If[parsed === $Failed, code, ToBoxes[parsed]]
    ]
]

(* ReparseBoxStructurePacket does not reactivate linear syntax inside a string
   literal it does not own (a nested "..." argument, e.g. an AssociationThread key),
   so a box-syntax string one argument deep rebuilds as literal ASCII. Walk the
   reparsed boxes and reactivate the inert tokens in every String box token that
   carries the full lead-in - keyed on the complete opener so a token holding a stray
   group-open is untouched (issue #44). A no-op on the whole-string-label path, where
   the token was already reactivated before the reparse. *)
reactivateStringLinearSyntax[boxes_] := boxes /.
    s_String /; StringContainsQ[s, $linearSyntaxLeadIn] :> StringReplace[s, $linearSyntaxReactivate]

(* The FE reparser splits a Blank from a NAMED-character head: an underscore
   followed by a Wolfram named character comes back as a 2-element RowBox meaning
   Times[Blank[], head] (matches nothing), even though an ASCII head stays joined
   (issue #39). A genuine Times[Blank[], h] keeps its space (a 3-element RowBox),
   so a 2-element split is the broken Blank-with-head: re-join it into one leaf,
   which parses as Blank[head]. *)
fixBlankHead[boxes_] := boxes /.
    RowBox[{"_", h_String /; StringLength[h] == 1 && StringMatchQ[h, LetterCharacter]}] :> "_" <> h

(* extra options for an example's Output cell, from the code cell's "#|" options.
   "#| background: papertear" sets BackgroundAppearance -> "PaperTear", the cell
   option the front end's Convert To > Paper Tear menu item toggles - a torn-paper
   edge, used to make a generated-notebook screenshot look like a screenshot. *)
(* "#| tear: ..." gives an output cell the front end's torn-paper appearance. The
   tear only shows once the cell is height-constrained, so it also sets a CellSize:
   "#| tear: h" keeps the top h points visible (smaller tears more off), while
   "#| tear: true" (or yes / auto) uses a default height. "#| tear: false" (or no
   tear option) leaves the output untorn. *)
$defaultTearHeight = 200

paperTearQ[block_] := Lookup[block["Options"], "tear", False] =!= False

tearHeight[block_] := With[{v = Lookup[block["Options"], "tear", True]},
    Which[
        NumberQ[v], v,
        (* Interpreter, never ToExpression: this value comes from the document being
           converted, and ToExpression would evaluate whatever it contains. *)
        StringQ[v] && NumberQ[Interpreter["Number"][v]], Interpreter["Number"][v],
        True, $defaultTearHeight
    ]
]

extraOutputOpts[block_] := If[
    paperTearQ[block],
    {BackgroundAppearance -> "PaperTear", CellSize -> {Automatic, tearHeight[block]}},
    {}
]

(* hideInput drops the Input cell entirely and emits only the captured Output
   (plus any messages). The use case is a Demonstration Snapshot: the cell's
   code recreates the Manipulate at a specific control state via a parameterised
   helper from the Initialization section ("demo[p1, p2]"), but only the
   resulting panel image is wanted in the published notebook - showing the
   call would clutter the snapshot section. Toggled per-cell with
   "#| input: false". *)
exampleIO[code_String, outBoxes_, n_Integer, outOpts_List : {}, msgs_List : {}, hideInput : (True | False) : False, prints_List : {}, extraCells_List : {}, outsList_List : Automatic] := Block[{
    inCell = Cell[BoxData[inputBoxes[code]], "Input", CellLabel -> "In[" <> ToString[n] <> "]:= "],
    printCells = tabularDataset[asPrintCell /@ prints],
    msgCells = messageCell /@ msgs,
    outputCells, allOuts
},
    (* prefer the explicit per-statement outs list when given; fall back to
       the single OutputBoxes for legacy callers. A "No useful output" cell
       (Missing[] / Null entry) is dropped so a Cell whose only statements
       are `;`-suppressed renders cleanly as input + prints. *)
    allOuts = If[ListQ[outsList] && outsList =!= {Automatic} && outsList =!= Automatic,
        outsList, {outBoxes}];
    allOuts = DeleteCases[allOuts, _?MissingQ | Null];
    outputCells = MapIndexed[
        With[{label = If[hideInput, Nothing, CellLabel -> "Out[" <> ToString[n] <> If[Length[allOuts] > 1, "@" <> ToString[First[#2]], ""] <> "]" <>
                Replace[#1, {FormBox[_, form_Symbol] /; form =!= StandardForm :> "//" <> SymbolName[form] <> "= ", _ -> "= "}]]},
            Cell[BoxData[tabularDataset[#1]], "Output", label, Sequence @@ outOpts]] &,
        allOuts];
    Which[
        outputCells === {},
            If[hideInput, Flatten[{extraCells, printCells, msgCells}],
               Flatten[{inCell, extraCells, printCells, msgCells}]],
        hideInput,
            Flatten[{extraCells, printCells, msgCells, outputCells}],
        True,
            {Cell[CellGroupData[Flatten[{inCell, extraCells, printCells, msgCells, outputCells}], Open]]}
    ]
]

(* a documentation *flag* - the front end's Futurize / Excise / ... toolbar
   buttons, which mark a page or cell for the doc build (DocumentationBuild reads
   these flag-styled banner cells to include, hide, or defer content). A
   document-level flag is the "Flag" frontmatter key; a per-cell flag is a code
   cell's "#| flag: ..." option. The value is a friendly name mapped to the build's
   flag cell style and its spaced-out banner text. *)
$flagStyles = <|
    "future" -> "FutureFlag", "futurize" -> "FutureFlag",
    "excised" -> "ExcisedFlag", "excise" -> "ExcisedFlag",
    "obsolete" -> "ObsoleteFlag",
    "temporary" -> "TemporaryFlag",
    "preview" -> "PreviewFlag",
    "internal" -> "InternalFlag"
|>
$flagBanners = <|
    "FutureFlag" -> "F  U  T  U  R  E",
    "ExcisedFlag" -> "E  X  C  I  S  E  D",
    "ObsoleteFlag" -> "O  B  S  O  L  E  T  E",
    "TemporaryFlag" -> "T  E  M  P  O  R  A  R  Y",
    "PreviewFlag" -> "P  R  E  V  I  E  W",
    "InternalFlag" -> "I  N  T  E  R  N  A  L"
|>
flagCell[v_String] := With[{s = Lookup[$flagStyles, ToLowerCase[StringTrim[v]], None]},
    If[s === None, Nothing, Cell[$flagBanners[s], s]]]
flagCell[_] := Nothing

(* prefix a list of cells with the block's per-cell flag banner ("#| flag: ...") *)
withCellFlag[block_, cells_List] := With[{f = flagCell[Lookup[block["Options"], "flag", ""]]},
    If[f === Nothing, cells, Prepend[cells, f]]]

(* "#| excluded: true" appends the "Excluded" cell style. The resource scraper
   strips any Cell[..., "Excluded", ...] from the published resource (vExclusions
   in ResourceSystemClient`DefinitionNotebook`Scraping`), but the cell stays in
   the source .nb so the author can keep work-in-progress or reviewer notes that
   travel with the document but never ship.

   Split a Cell's args into "leading style strings" and "trailing options"
   manually - the `Cell[content_, styles___String, opts___]` pattern doesn't
   bind styles greedily (___String prefers a zero match when followed by ___),
   so we'd end up emitting Cell[content, "Excluded", "Input", ...] with the
   modifier style ahead of the base. *)
splitCellArgs[args_List] := Block[{styles, rest},
    styles = TakeWhile[args, StringQ];
    rest = Drop[args, Length[styles]];
    {styles, rest}
]

withExtraCellStyle[Cell[CellGroupData[cells_List, st_], go___], style_String] :=
    Cell[CellGroupData[Map[withExtraCellStyle[#, style] &, cells], st], go]
withExtraCellStyle[Cell[content_, args___], style_String] := Block[
    {parts = splitCellArgs[{args}]},
    Cell[content, Sequence @@ parts[[1]], style, Sequence @@ parts[[2]]]
]
withExtraCellStyle[other_, _] := other

applyExcluded[block_, cells_List] := If[
    TrueQ[Lookup[block["Options"], "excluded", False]],
    Map[withExtraCellStyle[#, "Excluded"] &, cells],
    cells
]

(* "#| hidden: true" closes the cell on the *published* web page but keeps it
   open in the downloadable example notebook - that is, CellOpen -> False plus
   the "HiddenMaterial" modifier style (which the FunctionResource stylesheet
   wraps in a green-edged frame with a "hidden" label so the author sees it
   is marked). The cell still scrapes into the deployed resource, unlike
   "excluded" which strips it entirely. *)
withHiddenOptions[Cell[CellGroupData[cells_List, _], go___]] :=
    Cell[CellGroupData[Map[withHiddenOptions, cells], Closed], go]
withHiddenOptions[Cell[content_, args___]] := Block[
    {parts = splitCellArgs[{args}]},
    Cell[content, Sequence @@ parts[[1]], "HiddenMaterial",
         Sequence @@ parts[[2]], CellOpen -> False]
]
withHiddenOptions[other_] := other

applyHidden[block_, cells_List] := If[
    TrueQ[Lookup[block["Options"], "hidden", False]],
    Map[withHiddenOptions, cells],
    cells
]

(* "#| collapse: input"  ("true" alias) - hide the example's Input cell,
   keep Output visible. Implemented as CellGroupData[..., {n,...}] where
   the int-list second arg picks which cells stay visible by 1-based index;
   the group bracket reveals the hidden cells when clicked.
   "#| collapse: output" - keep Input visible, hide Output. CellGroupData
   defaults to showing its first cell when Closed, and the example's first
   cell IS the Input, so we just set the group state to Closed.
   "#| collapse: all"    - hide BOTH. CellOpen -> False on each cell of the
   example's group; the group bracket on the right stays clickable. *)
collapseMode[v_] := Switch[v,
    True | "true" | "input" | "Input", "Input",
    "output" | "Output", "Output",
    "all" | "All" | "both" | "Both", "All",
    _, None
]

(* recurse into nested CellGroupData; at the example group, apply the requested
   collapse and stop. *)
applyCollapseMode[mode_String][Cell[CellGroupData[cells_List, state_], go___]] :=
    Switch[mode,
        "Input",
            (* hide Input - show only the indices of the non-Input cells *)
            With[{visible = Flatten @ Position[cells, Cell[_, s_String, ___] /; s =!= "Input", {1}, Heads -> False]},
                If[visible === {}, Cell[CellGroupData[cells, state], go],
                    Cell[CellGroupData[cells, visible], go]
                ]
            ],
        "Output",
            (* default Closed shows only the first cell (Input); good as-is *)
            Cell[CellGroupData[cells, Closed], go],
        "All",
            (* hide everything - CellOpen -> False per cell, group bracket stays *)
            Cell[CellGroupData[closeCell /@ cells, state], go]
    ]
applyCollapseMode[_][other_] := other

closeCell[Cell[content_, style___, opts:OptionsPattern[]]] :=
    If[FreeQ[{opts}, CellOpen], Cell[content, style, opts, CellOpen -> False], Cell[content, style, opts]]
closeCell[other_] := other

applyCollapse[block_, cells_List] := With[{mode = collapseMode[Lookup[block["Options"], "collapse", False]]},
    If[mode === None, cells, applyCollapseMode[mode] /@ cells]
]

(* an example's cells (Input / Output), prefixed with its per-cell flag banner
   and decorated with any "excluded" / "hidden" per-cell tag. "#| input: false"
   drops the Input cell - the example renders as just its captured Output (the
   Demonstration-snapshot use case). *)
(* a "#| screenshot: true" cell keeps its directive in the notebook as an
   "MTNScreenshot" cell tag on the Input, so NotebookToMarkdown can re-emit the
   directive on the way back (the rasterized twin output itself carries no trace). *)
withScreenshotMark[block_, cells_List] := If[
    TrueQ[Lookup[block["Options"], "screenshot", False]],
    cells /. Cell[c_, "Input", o___] /; FreeQ[{o}, CellTags] :>
        Cell[c, "Input", o, CellTags -> {"MTNScreenshot"}],
    cells
]
(* === typeset input ===
   An input cell shows code as typed. On request a sub-expression shows in a typeset
   form instead - a Quantity as 1 m^3/s, an integral in TraditionalForm - while
   evaluating the cell still runs exactly the code as written: that sub-expression's
   boxes become InterpretationBox[FormBox[<typeset>, form], <the code, held>]. Nothing
   is typeset unless asked, and there are two ways to ask:
     - a rule, pattern -> form, from the frontmatter's `Typeset:` mapping (indented
       "pattern: form" lines, or one rule / rule list as a scalar) or a code cell's
       "#| typeset:" option (a rule, or a list of rules; a list on the left of a rule
       is alternatives; "None" turns the document's rules off for that cell). The
       cell's rules are tried before the document's, and the outermost sub-expression
       a rule matches is the one typeset.
     - a comment naming a box form right before a sub-expression:
       f[(*TraditionalForm*)Integrate[x^2, x], 2]. A comment is inert when the code
       runs as text, so the markdown stays runnable. The front end reparses it as its
       own box ahead of its operand - except in an argument or element list, where the
       box after it is the whole sequence and the operand is that sequence's first
       element.
   The typeset form is of the expression as written, not of its value, so an integral
   stays an integral. A sub-expression with no typeset form until it is evaluated (a
   DateObject built from a date list) is evaluated for the display when the value keeps
   its head. Typesetting is formatting and happens whether or not the document's
   examples are evaluated.
   A comment (*Iconize*) or (*Iconize["label"]*) before a sub-expression shows it as an
   icon, as the front end's Iconize does: an IconizedObject named by the label - for a
   string, the label and its count of lines, "label, 120 lines", or that count alone -
   that opens to the expression's text in a monospaced font. Its interpretation is the
   expression as written, so the cell evaluates to the same code in a front end or a
   kernel alone, a long string kept character for character. *)
$docTypesetRules = {}
typesetFormOf[s_String] := SelectFirst[$BoxForms, SymbolName[#] === StringTrim[s] &, None]
typesetFormOf[_] := None

(* {{pattern, form}, ...} from a held rule spec, every pattern kept unevaluated *)
(* a rule's left side: a list is alternatives, and each of them a pattern as written, so that a
   list inside it, {__f}, is a pattern for a list *)
typesetHeldPattern[HoldComplete[l_List]] := Alternatives @@ Map[Replace[HoldComplete[p_] :> HoldPattern[p]],
    Extract[HoldComplete[l], Table[{1, i}, {i, Length[Unevaluated[l]]}], HoldComplete]]
typesetHeldPattern[HoldComplete[p_]] := HoldPattern[p]
typesetRulesOf[held_HoldComplete] := Cases[held,
    (Rule | RuleDelayed)[l_, f_Symbol] /; MemberQ[$BoxForms, f] :> {typesetHeldPattern[HoldComplete[l]], f},
    {1, 2}]
typesetSpecRules[s_String] := With[{h = Quiet @ ToExpression[s, InputForm, HoldComplete]},
    If[MatchQ[h, _HoldComplete], typesetRulesOf[h], {}]]
typesetSpecRules[_] := {}

docTypesetRules[meta_] := docTypesetRules[meta, "Typeset"]
docTypesetRules[meta_, key_String] := With[{t = Lookup[meta, key, None]},
    Which[
        AssociationQ[t], Catenate @ KeyValueMap[
            Function[{p, f}, With[{form = typesetFormOf[f], pat = Quiet @ ToExpression[p, InputForm, HoldPattern]},
                If[form === None || ! MatchQ[pat, _HoldPattern], {}, {{pat, form}}]]],
            t],
        StringQ[t], typesetSpecRules[t],
        True, {}
    ]]
blockTypesetRules[block_] := With[{o = Lookup[Lookup[block, "Options", <||>], "typeset", Missing[]]},
    Which[
        MissingQ[o], $docTypesetRules,
        o === False || (StringQ[o] && StringTrim[o] === "None"), {},
        StringQ[o], Join[typesetSpecRules[o], $docTypesetRules],
        True, $docTypesetRules
    ]]
typesetMarkerQ[code_String] := StringContainsQ[code, "(*" ~~ WhitespaceCharacter ... ~~
    (((Alternatives @@ (SymbolName /@ $BoxForms)) ~~ WhitespaceCharacter ... ~~ "*)") | ("Iconize" ~~ WhitespaceCharacter ... ~~ ("*)" | "[")))]
typesetMarkerQ[_] := False

typesetWsQ[s_String] := StringMatchQ[s, WhitespaceCharacter ...]
typesetWsQ[_] := False
typesetMarkerForm[b : RowBox[{"(*", mid___, "*)"}]] := Replace[iconizeMarker[b], None :> typesetFormOf[StringJoin @ Cases[{mid}, _String]]]
(* an Iconize marker, (*Iconize*) or (*Iconize["label"]*): {Iconize, the label or None} *)
iconizeMarker[RowBox[{"(*", mid___, "*)"}]] := Replace[DeleteCases[{mid}, _?typesetWsQ], {
    {"Iconize"} :> {Iconize, None},
    {RowBox[{"Iconize", "[", label_String /; StringMatchQ[label, "\"" ~~ ___ ~~ "\""], "]"}]} :> {Iconize, StringTake[label, {2, -2}]},
    _ :> None}]
iconizeMarker[_] := None
typesetMarkerForm[_] := None
(* the boxes' expression, held, or $Failed. An expression written over several lines has newline,
   tab and space tokens between its brackets, which MakeExpression turns into an ErrorBox; between
   a bracket pair they are layout only, and the boxes are parsed without them. Outside brackets a
   line ends a statement when what it separates parses alone: such boxes are several statements,
   which MakeExpression would read as one product, and are $Failed, so that each statement is
   tried by itself. *)
heldBoxExpr[b_] := If[ typesetStatementsQ[b], $Failed,
    With[{h = Quiet @ MakeExpression[typesetLayoutless[b], StandardForm]}, If[MatchQ[h, HoldComplete[_]], h, $Failed]]]
typesetStatementsQ[RowBox[l_List]] := Module[{depth = 0, parts = {{}}},
    Scan[
        Function[x, Which[
            MemberQ[$typesetOpeners, x], depth++; AppendTo[parts[[-1]], x],
            MemberQ[$typesetClosers, x], depth = Max[depth - 1, 0]; AppendTo[parts[[-1]], x],
            depth === 0 && typesetBreakQ[x], AppendTo[parts, {}],
            True, AppendTo[parts[[-1]], x]
        ]],
        l
    ];
    parts = Select[DeleteCases[parts, _?typesetWsQ, {2}], # =!= {} &];
    Length[parts] > 1 && AllTrue[parts, MatchQ[Quiet @ MakeExpression[typesetLayoutless[Replace[#, {{x_} :> x, xs_ :> RowBox[xs]}]], StandardForm], HoldComplete[_]] &]
]
typesetStatementsQ[_] := False
$typesetOpeners = {"[", "{", "(", "[[", "\[LeftDoubleBracket]", "<|", "\[LeftAssociation]"};
$typesetClosers = {"]", "}", ")", "]]", "\[RightDoubleBracket]", "|>", "\[RightAssociation]"};
typesetBreakQ[s_String] := StringMatchQ[s, WhitespaceCharacter ..] && StringContainsQ[s, "\n" | "\t" | "\r"]
typesetBreakQ[_] := False
(* the boxes with no whitespace token between a bracket pair: an element between an opener and
   its closer at this level is inside one *)
typesetLayoutless[RowBox[l_List]] := Module[{depth = 0},
    RowBox @ Map[
        Function[x, Which[
            MemberQ[$typesetOpeners, x], depth++; x,
            MemberQ[$typesetClosers, x], depth = Max[depth - 1, 0]; x,
            depth > 0, If[typesetWsQ[x], Nothing, typesetInside[x]],
            True, typesetLayoutless[x]
        ]],
        l
    ]
]
typesetLayoutless[b_] := b
(* the boxes inside a bracket pair, where no whitespace token means anything: boxes side by side
   are a product with or without a space between them *)
typesetInside[RowBox[l_List]] := RowBox[typesetInside /@ DeleteCases[l, _?typesetWsQ]]
typesetInside[b_] := b

typesetUnForm[FormBox[x_, f_], f_] := x
typesetUnForm[x_, _] := x
(* An approximate number's box carries its precision mark ("1.4`", "1.4`20.", "1.4`*^10").
   An output cell formats the mark away, but an input cell shows its box strings as they
   stand, where a typeset 1.4 m/s would read "1.4` m/s". The display drops the mark, and
   the number reads as it was typed; the interpretation is the held code, untouched. *)
typesetNumberMarks[bx_] := bx /. s_String /; StringMatchQ[s, NumberString ~~ "`" ~~ ___] :>
    StringReplace[s, "`" ~~ (DigitCharacter | ".") ... -> ""]
typesetDisplay[HoldComplete[e_], f_] := Module[{bx = typesetUnForm[ToBoxes[Unevaluated[e], f], f], v},
    If[ MatchQ[Head[Unevaluated[e]], _Symbol] &&
            MatchQ[bx, RowBox[{SymbolName[Head[Unevaluated[e]]], "[", ___}]],
        v = Quiet[e];
        If[ Head[v] === Head[Unevaluated[e]], bx = typesetUnForm[ToBoxes[v, f], f]]
    ];
    FormBox[typesetNumberMarks[bx], f]]
typesetBox[h : HoldComplete[e_], {Iconize, label_}] := iconizeBox[h, label]
typesetBox[h : HoldComplete[e_], f_] := With[{d = typesetDisplay[h, f]}, InterpretationBox[d, e]]

(* The icon the front end's Iconize makes, for the held expression and the marker's label: an
   IconizedObject named by the label, and, for a string, its count of lines, that opens to the
   expression's text in a monospaced font; its interpretation the expression as written. *)
iconizeBox[h : HoldComplete[e_], label_] := With[{type = iconizeType[h], details = iconizeDetails[h],
        name = StyleBox[ToString[iconizeName[h, label], InputForm], "IconizedCustomName", StripOnInput -> False]},
    InterpretationBox[
        DynamicModuleBox[{Typeset`open = False}, TemplateBox[{type, name, details, Dynamic[Typeset`open]}, "IconizedObject"]],
        e, SelectWithContents -> True, Selectable -> False]]
iconizeLines[s_String] := StringCount[s, "\n"] + If[s === "" || StringEndsQ[s, "\n"], 0, 1]
iconizeName[HoldComplete[s_String], label_] := With[{n = iconizeLines[s]},
    If[label === None, "", label <> ", "] <> ToString[n] <> If[n === 1, " line", " lines"]]
iconizeName[HoldComplete[e_], label_] := If[label === None, iconizeType[HoldComplete[e]], label]
iconizeType[HoldComplete[_String]] := "String"
iconizeType[h_HoldComplete] := Replace[h, {HoldComplete[f_Symbol[___]] :> SymbolName[Unevaluated[f]], HoldComplete[_Symbol] -> "Symbol", _ -> "Expression"}]
(* the text: a string's characters, any other expression's code, in a monospaced font *)
iconizeDetails[HoldComplete[e_]] := GridBox[{{StyleBox[iconizeText[HoldComplete[e]], ShowStringCharacters -> False, FontFamily -> "Source Code Pro"]}},
    GridBoxAlignment -> {"Columns" -> {{Left}}}, DefaultBaseStyle -> "Column", GridBoxItemSize -> {"Columns" -> {{Automatic}}, "Rows" -> {{Automatic}}}]
iconizeText[HoldComplete[s_String]] := "\"" <> StringReplace[s, {"\\" -> "\\\\", "\"" -> "\\\""}] <> "\""
iconizeText[HoldComplete[e_]] := "\"" <> StringReplace[ToString[Unevaluated[e], InputForm], {"\\" -> "\\\\", "\"" -> "\\\""}] <> "\""
typesetSub[b_, f_] := With[{h = heldBoxExpr[b]}, If[h === $Failed, b, typesetBox[h, f]]]

typesetOperand[RowBox[l_List], f_] /; MemberQ[l, ","] :=
    With[{k = SelectFirst[Range[Length[l]], ! typesetWsQ[l[[#]]] &, 1]},
        RowBox[ReplacePart[l, k -> typesetSub[l[[k]], f]]]]
typesetOperand[b_, f_] := typesetSub[b, f]
typesetMarkerPass[l_List] := Module[{out = {}, i = 1, n = Length[l], f, j},
    While[i <= n,
        f = typesetMarkerForm[l[[i]]];
        j = i + 1;
        While[f =!= None && j <= n && typesetWsQ[l[[j]]], j++];
        If[ f =!= None && j <= n,
            AppendTo[out, typesetOperand[l[[j]], f]]; i = j + 1,
            AppendTo[out, l[[i]]]; i++
        ]
    ];
    out]
typesetMarkers[RowBox[l_List]] := RowBox[typesetMarkerPass[typesetMarkers /@ l]]
typesetMarkers[b_] := b

typesetByRules[b_, {}] := b
typesetByRules[ib_InterpretationBox, _] := ib
typesetByRules[RowBox[l_List], rules_] := With[{h = heldBoxExpr[RowBox[l]]},
    With[{f = If[h === $Failed, None,
            FirstCase[rules, {p_, form_} /; MatchQ[h, HoldComplete[p]] :> form, None]]},
        If[f =!= None, typesetBox[h, f], RowBox[typesetByRules[#, rules] & /@ l]]]]
typesetByRules[b_, _] := b
typesetBoxes[b_, rules_] := typesetByRules[typesetMarkers[b], rules]

(* the input cells a block produced - every "...Input" style, and "Code" *)
typesetInputStyleQ[st_String] := StringEndsQ[st, "Input"] || st === "Code"
applyTypeset[block_, x_] := With[{rules = blockTypesetRules[block]},
    If[ rules === {} && ! typesetMarkerQ[Lookup[block, "Code", ""]],
        x,
        x /. Cell[BoxData[b_], st_String /; typesetInputStyleQ[st], o___] :>
            Cell[BoxData[typesetBoxes[b, rules]], st, o]
    ]]

exampleIOFor[block_, n_Integer] :=
    applyExcluded[block, applyHidden[block, applyCollapse[block, withCellFlag[block, withScreenshotMark[block, applyTypeset[block, mermaidHead[block, exampleIO[
        block["Code"], block["OutputBoxes"], n,
        extraOutputOpts[block], Lookup[block, "Messages", {}],
        Lookup[block["Options"], "input", True] === False,
        Lookup[block, "Prints", {}],
        Lookup[block, "ExtraCells", {}],
        Lookup[block, "Outputs", Automatic]
    ]]]]]]]]

(* a document-level flag banner ("Flag" frontmatter) prepended to the notebook *)
applyDocFlag[nb_, ""] := nb
applyDocFlag[Notebook[cells_, o___], v_String] := With[{f = flagCell[v]},
    If[f === Nothing, Notebook[cells, o], Notebook[Prepend[cells, f], o]]]
applyDocFlag[nb_, _] := nb

(* the filled function-definition cells. The code cell must carry the
   "DefaultContent" cell tag the official template puts on every content cell, or
   the resource scraper (and the submission Check) does not recognize it as the
   function's definition. Any prose the author wrote in the "## Definition" section
   is kept as Text cells ahead of the code so it survives the notebook round-trip. *)
functionSlot[opts_, defCode_String, sections_ : <||>] := Block[
    {proseCells = proseBlockCells[Cases[sectionContent[sections, "definition"], b_ /; b["Type"] === "Prose"]],
     codeCells},
    codeCells = If[defCode === "", {},
        {Cell[BoxData[defCode], "Code", CellTags -> {"DefaultContent"}, InitializationCell -> True]}];
    If[proseCells === {} && codeCells === {}, slotDefault[opts], Join[proseCells, codeCells]]
]

(* the content-defining cells of an Example Repository resource (the "ContentElements"
   slot). An Example resource exposes named content via ResourceData, so each
   executable cell in a "## Content" section is the literal defining assignment
   (typically ResourceData[ResourceObject[EvaluationNotebook[]], "name"] = value) and
   becomes an Input cell carrying the "DefaultContent" tag the scraper needs. *)
codeBlockQ[b_] := b["Type"] === "Code" && MemberQ[{"wl", "wolfram", "mathematica"}, b["Lang"]]

contentSlot[opts_, sections_] := Block[{cells = Cases[sectionContent[sections, "content"], b_ /; codeBlockQ[b]]},
    If[ cells === {},
        slotDefault[opts],
        Map[contentCell, cells]
    ]
]

(* A "#| init: true" content cell becomes a collapsed initialization Code cell -
   mirroring the FunctionResource definition cell - so a long primary-data
   assignment (e.g. a big Uncompress[...] payload) initializes on open without
   showing a wall of source in the deployed notebook. Every other content cell
   stays a visible Input. Both carry the "DefaultContent" tag the scraper needs. *)
contentCell[b_] := If[
    TrueQ[Lookup[b["Options"], "init", False]],
    Cell[BoxData[inputBoxes[b["Code"]]], "Code",
        CellTags -> {"DefaultContent"}, InitializationCell -> True, CellOpen -> False],
    Cell[BoxData[inputBoxes[b["Code"]]], "Input", CellTags -> {"DefaultContent"}]
]

(* === single-cell-from-section helpers, used by Prompt and Demonstration ===
   Each fills a TemplateSlot with one cell built from the FIRST code block (or
   prose block) of a given markdown section. They mirror contentSlot's pattern
   but for slots that take a single value rather than a list, and tag the cell
   with "DefaultContent" so the resource scraper picks it up. *)

(* Pull the first executable WL block from a section, or Missing[] if none. *)
firstCodeOf[sections_, key_] := FirstCase[sectionContent[sections, key], b_ /; codeBlockQ[b], Missing[]]

(* All executable WL blocks in a section, in order. *)
allCodeOf[sections_, key_] := Cases[sectionContent[sections, key], b_ /; codeBlockQ[b]]

(* Cell metadata carried by a block's #| directives (attachDirectives put them in
   "Options"): "#| style: S" overrides the cell's inferred style, "#| tags: a, b"
   sets CellTags. Applied to each cell a block produces, so a non-standard styled
   or tagged cell round-trips (NotebookToMarkdown re-emits these directives). *)
cellTagList[v_] := DeleteCases[StringTrim /@ StringSplit[ToString[v], ","], ""]

(* The "LastAnnotator" name baked into the annotation chrome. DocumentationTools'
   AnnotationCell[] uses $AuthorUserName - the FrontEnd "AuthorUserName" interface
   setting, else $Username. For a headless / cloud build we prefer $CloudAccountName
   (the publishing account), falling back to $Username when not cloud-connected.
   Resolved at build time, as DocumentationTools does, so the note records who
   generated it. *)
annotatorName[] := With[{n = $CloudAccountName}, If[StringQ[n] && n =!= "", n, $Username]]

(* the Edit / annotator / Delete chrome DocumentationTools' AnnotationRemove /
   AnnotationSearch match against ($AnnotationCellPattern); rebuilt verbatim so a
   round-tripped "#| annotation:" stays a real, removable annotation. Self-
   contained box literals - no DocumentationTools dependency. The "LastAnnotator"
   slot carries annotatorName[], matching AnnotationCell[]'s RowBox[{label, name}]. *)
annotationButtonsCell[] := With[{author = annotatorName[]}, Cell[BoxData[GridBox[
    {{
        Cell[BoxData[ButtonBox[DynamicBox[FEPrivate`FrontEndResource["DocumentationToolsStrings", "Edit"]],
            BaseStyle -> "TextAnnotationButton"]]],
        StyleBox[RowBox[{DynamicBox[FEPrivate`FrontEndResource["DocumentationToolsStrings", "LastAnnotator"]], author}],
            "TextAnnotator"],
        Cell[BoxData[ButtonBox[DynamicBox[FEPrivate`FrontEndResource["DocumentationToolsStrings", "Delete"]],
            BaseStyle -> "TextAnnotationRemoveButton"]]],
        ""
    }},
    GridBoxAlignment -> {"Columns" -> {Left, Left, Right, Right}, "Rows" -> {{Automatic}}},
    GridBoxItemSize -> {"Columns" -> {Scaled[0.15], Scaled[0.68], Scaled[0.15], Scaled[0.02]}}]]]]

(* the CellFrameLabels an "Annotate" annotation lives in: the note (its date
   prefix kept verbatim from the directive) over the Edit/Delete chrome. *)
annotationFrameLabels[note_String] := CellFrameLabels -> {{Inherited, Inherited}, {Inherited,
    Cell[TextData[{note, "\n\n", annotationButtonsCell[], "\n"}], "TextAnnotation", CellSize -> {590, Inherited}]}}

(* An annotated cell needs a present, unique CellID: GenerateAnnotationDialog
   (the Edit button) reads it and NotebookFind locates the cell by that value.
   That CellID is supplied deterministically by withDeterministicIDs when the
   notebook is finalized - from the cell's structural position, so it is unique
   and stable across rebuilds (a content-derived hash would collide for two cells
   with the same body + note) - so nothing needs to be stamped here. *)

(* Idempotent: re-applying the same options is a no-op (existing CellTags are
   replaced, not duplicated), so a cell may pass through applyCellMeta more than
   once - e.g. nonExecutableCell metas an Output block, then a wrapping builder
   metas it again. *)
applyCellMeta[Cell[c_, st_String, rest___], opts_Association] := Module[{r = {rest}, tags},
    tags = If[KeyExistsQ[opts, "tags"], cellTagList[opts["tags"]], {}];
    (* an annotation also carries the "TextAnnotation" CellTag that marks the cell *)
    If[KeyExistsQ[opts, "annotation"], tags = Append[tags, "TextAnnotation"]];
    If[KeyExistsQ[opts, "tags"] || KeyExistsQ[opts, "annotation"],
        r = Append[DeleteCases[r, CellTags -> _], CellTags -> DeleteDuplicates[tags]]];
    If[KeyExistsQ[opts, "annotation"],
        r = Append[DeleteCases[r, CellFrameLabels -> _], annotationFrameLabels[opts["annotation"]]]];
    (* a template cell behavior is read by GenerateDocument from CellFrameLabels[[1, 1]] *)
    If[KeyExistsQ[opts, "behavior"],
        r = Append[DeleteCases[r, CellFrameLabels -> _], templateBehaviorLabels[opts["behavior"]]]];
    Cell[c, Lookup[opts, "style", st], Sequence @@ r]
]
templateBehaviorLabels[kind_String] := CellFrameLabels ->
    {{Cell[BoxData[TemplateBox[{kind}, "NotebookTemplateCellBehavior"]]], None}, {None, None}}
(* an evaluated code cell is wrapped as Cell[CellGroupData[{Input, Output}, ...]];
   apply the block's #| style / tags / annotation to the FIRST (Input) cell inside -
   the one the directive belongs on - so a code cell's tag / annotation round-trips
   (issue #42), not just an unevaluated (bare Input) one. *)
applyCellMeta[Cell[CellGroupData[{first_, rest___}, gopts___], copts___], opts_Association] :=
    Cell[CellGroupData[{applyCellMeta[first, opts], rest}, gopts], copts]
applyCellMeta[other_, _] := other

applyBlockMeta[cells_List, b_] := Module[{o = Lookup[b, "Options", <||>], hm, out},
    hm = Lookup[o, "headingMeta", <||>];
    (* the block's OWN style / tags / annotation / behavior apply to every cell it produces *)
    out = If[KeyExistsQ[o, "style"] || KeyExistsQ[o, "tags"] || KeyExistsQ[o, "annotation"] || KeyExistsQ[o, "behavior"],
        applyCellMeta[#, o] & /@ cells, cells];
    (* a directive inherited from the section heading annotates the first cell only *)
    If[hm =!= <||> && out =!= {}, out = MapAt[applyCellMeta[#, hm] &, out, 1]];
    out]

(* All prose / list / quote / table blocks of a section, in order, as ordinary
   Text cells - the format the Demonstration template's Caption / Details /
   References slots expect. *)
proseBlockCells[blocks_, style_String : "Text"] := Catenate @ Map[
    b |-> applyBlockMeta[Switch[b["Type"],
        "Prose", {Cell[TextData @ inlineTextData[b["Text"]], style]},
        "List",  listItemCells[b, style],
        "Table", {tableCell[b]},
        "Quote", quoteBlockCells[b],
        "MathBlock", {mathBlockCell[b["Text"]]},
        _, {}
    ], b],
    blocks
]

(* Fill a slot with a single Input cell built from the first code block of the
   named section; falls back to the template default if the section is empty.
   The cell carries "DefaultContent" so the official scraper finds it. *)
codeSlot[opts_, sections_, key_String] := Block[{b = firstCodeOf[sections, key]},
    If[ MissingQ[b],
        slotDefault[opts],
        {Cell[BoxData[inputBoxes[b["Code"]]], "Input", CellTags -> {"DefaultContent"}]}
    ]
]

(* Fill a slot with one Input cell per code block of the named section. Used for
   Snapshot groups (>= 3 panel-producing inputs) and similar list-of-cells
   slots. A cell flagged "#| input: false" emits only its captured Output (no
   Input cell, no In[]/Out[] label) - the Demonstration snapshot convention:
   the snapshot is the *rendered Manipulate panel* at a parameter state,
   produced by calling a helper from the Initialization section, with only
   the panel visible. *)
multiCodeSlot[opts_, sections_, key_String] := Block[{cells = allCodeOf[sections, key]},
    If[ cells === {}, Return[slotDefault[opts]] ];
    Catenate @ MapIndexed[
        Function[{b, ix},
            If[ Lookup[b["Options"], "input", True] === False,
                Block[{out = Lookup[b, "OutputBoxes", Missing[]]},
                    If[MissingQ[out] || out === Null, {}, {Cell[BoxData[out], "Output", CellTags -> {"DefaultContent"}]}]
                ],
                {Cell[BoxData[inputBoxes[b["Code"]]], "Input", CellTags -> {"DefaultContent"}]}
            ]
        ],
        cells
    ]
]

(* Fill a slot with one Text (or other styled) cell per prose / list / quote
   block of the named section. Used for CaptionCells / DetailCells /
   ReferenceCells in the Demonstration template, and PromptTemplate in the
   Prompt template (whose body is plain prose). *)
proseSectionSlot[opts_, sections_, key_String, style_String : "Text"] := Block[{cells},
    cells = proseBlockCells[sectionContent[sections, key], style];
    If[cells === {}, slotDefault[opts], cells]
]

(* A Manipulate slot needs the Input cell AND its evaluated Manipulate output
   (the live panel), grouped so the published demo shows the panel. The cached
   OutputBoxes from the example-evaluation pass provide the output; without it
   we leave the Input alone and let the front end produce the output on open. *)
manipulateSlot[opts_, sections_] := Block[{b = firstCodeOf[sections, "manipulate"]},
    If[ MissingQ[b], Return[slotDefault[opts]] ];
    Block[{out = Lookup[b, "OutputBoxes", Missing[]]},
        If[ MissingQ[out] || out === Null,
            {Cell[BoxData[inputBoxes[b["Code"]]], "Input", CellTags -> {"DefaultContent"}]},
            {Cell[CellGroupData[{
                Cell[BoxData[inputBoxes[b["Code"]]], "Input", CellTags -> {"DefaultContent"}],
                Cell[BoxData[out], "Output"]
            }, Open]]}
        ]
    ]
]

(* a Usage section is a sequence of usage statements, one per prose paragraph
   that begins with a `code` span: the code is the signature (e.g.
   `MarkdownToNotebook[source]`) and the rest is its description. The signature
   is templated like the "Template Input" button (arguments italic, head linked)
   and the description keeps its inline formatting. *)
(* a usage statement is either a backticked code-span signature (legacy form,
   `Name[c$1, c$2]`) or a prose signature with inline-math arguments (the
   pandoc-friendly form, "Name[$c_1$, $c_2$]"). The math form renders correctly
   in pandoc / GitHub since markdown forbids nested formatting inside code spans;
   for our notebook output, "$c_1$" is rewritten to the ParseTextTemplate
   subscript form "c$1" and fed through templateBox. *)
(* The character a LaTeX macro argument stands for. A macro is not an identifier,
   so it needs resolving before it reaches ParseTextTemplate, which reads "$" as
   its own subscript marker: "$\mu$" must arrive as "μ", "$\nu_1$" as "ν$1",
   exactly like an ASCII argument. The parser hands the glyph back wrapped as
   FormBox[..., TraditionalForm], so one form layer is stripped before the
   character is read out; an unknown macro comes back as an EMPTY box, hence the
   non-empty demand. Anything else keeps its raw text, so an unresolved macro
   stays visible. *)
latexMacroChar[m_String] := Replace[
    Replace[Quiet @ Check[texBoxes[m], m], FormBox[b_, _] :> b],
    {
        s_String /; s =!= "" :> s,
        StyleBox[s_String, ___] /; s =!= "" :> s,
        _ :> m
    }
]

(* Inline math in a usage signature that is not a plain identifier ($p^2$,
   $m_0^2$, $\gamma^\mu$) has no ParseTextTemplate spelling: the template
   language knows "x$i" for a subscript and nothing else, so such a fragment
   would reach the notebook as the literal characters "$", "^", "2". Convert it
   with the LaTeX path up front instead and park the boxes under an
   identifier-shaped token, which ParseTextTemplate tokenises predictably as
   StyleBox[token, "TI"]; templateBox splices the real boxes back in after the
   parse (see spliceMathBoxes). The token is derived from the math text and
   spelled in letters only (a digit would read as a template subscript index),
   so builds stay deterministic and equal fragments share one entry. *)
$mathParkPrefix = "mtex"
$mathBoxParks = <||>

mathParkToken[math_String] := $mathParkPrefix <> StringReplace[
    IntegerString[Mod[Hash[math, "MD5"], 26^8], 26, 8],
    Thread[CharacterRange["0", "9"] -> CharacterRange["q", "z"]]
]

(* park one $...$ fragment and return its token. Math the LaTeX path cannot
   parse keeps its original "$...$" text, so an unreadable fragment stays
   visible instead of leaking a token. *)
parkMath[math_String] := Block[{boxes = Quiet @ Check[texBoxes[math], $Failed]},
    If[ MatchQ[boxes, $Failed] || ! FreeQ[boxes, $Failed],
        "$" <> math <> "$",
        $mathBoxParks[mathParkToken[math]] = dampenBigOps[boxes, $bigOpInlineScale];
        mathParkToken[math]
    ]
]

(* put the parked math back: ParseTextTemplate italicises a bare token like any
   argument, hence the StyleBox case; the plain-string case covers a signature
   that is nothing but the math. *)
spliceMathBoxes[boxes_] := If[ $mathBoxParks === <||>, boxes,
    boxes /. {
        StyleBox[t_String, ___] /; KeyExistsQ[$mathBoxParks, t] :> $mathBoxParks[t],
        t_String /; KeyExistsQ[$mathBoxParks, t] :> $mathBoxParks[t]
    }
]

(* The shape a parked fragment may have: one base carrying scripts, and nothing
   else. A base is an ASCII identifier or a LaTeX macro; a script is a braced
   group, a macro, a digit run, or a single letter (LaTeX's own rule for an
   unbraced script, relaxed for digits so "$m_10$" reads as one index). Each
   token swallows the spaces after it, because LaTeX ends a macro name with a
   space and the walker's own math ("$\gamma ^{\mu }$") is written that way.
   Bounding the fragment this tightly is what keeps a match from running out of
   one argument and into the next "$" of a WL system symbol - a signature like
   "f[$Failed, a_b, $y$]" must not be read as one math span. *)
$mathArgBase = (("\\" ~~ LetterCharacter ..) |
    (LetterCharacter ~~ (WordCharacter ...))) ~~ WhitespaceCharacter ...
$mathArgScript = (("{" ~~ Shortest[Except["{" | "}"] ...] ~~ "}") |
    ("\\" ~~ LetterCharacter ..) | (DigitCharacter ..) | LetterCharacter) ~~
    WhitespaceCharacter ...

(* A quoted string in a signature is literal data, not an argument: the
   "$\hbar$" in ImportString["$\hbar$", "TeX"] is the example's own text and has
   to survive verbatim. So the math rewrite runs only on the stretches BETWEEN
   string literals; an escaped \" keeps its literal going. *)
$sigStringLiteral = "\"" ~~ Shortest[(("\\" ~~ _) | Except["\""]) ...] ~~ "\""

(* a path / URL / dotted filename is not a signature and never carries math: keep
   it byte-identical so templateBox's verbatim guard still sees the string it
   expects (and can never be handed a parked token it would emit as text). *)
mathArgsToTemplate[s_String] /; verbatimInlineQ[StringTrim[s]] := s

mathArgsToTemplate[s_String] := StringJoin @ Replace[
    StringSplit[s, lit : $sigStringLiteral :> sigStringLit[lit]],
    {sigStringLit[lit_] :> lit, t_String :> mathArgsRewrite[t]},
    1
]

mathArgsRewrite[s_String] := StringReplace[s, {
    (* a braced list, "$\{a, b\}$" (or "${a, b}$" once the markdown escapes are
       undone): the literal braces and commas, each element read as an argument of
       its own, as "{$a$, $b$}" would be *)
    "$" ~~ ("\\{" | "{") ~~ inner : Shortest[Except["$"] ..] ~~ ("\\}" | "}") ~~ "$" :> mathListArgs[inner],
    "$" ~~ mac:("\\" ~~ LetterCharacter ..) ~~ "_" ~~ "{" ~~ sub:Shortest[Except["}"]..] ~~ "}" ~~ "$" :> latexMacroChar[mac] <> "$" <> sub,
    "$" ~~ mac:("\\" ~~ LetterCharacter ..) ~~ "_" ~~ sub:(DigitCharacter | LetterCharacter) ~~ "$" :> latexMacroChar[mac] <> "$" <> ToString[sub],
    "$" ~~ mac:("\\" ~~ LetterCharacter ..) ~~ "$" :> latexMacroChar[mac],
    "$" ~~ base:(LetterCharacter ~~ (WordCharacter ...)) ~~ "_" ~~ "{" ~~ sub:Shortest[Except["}"]..] ~~ "}" ~~ "$" :> base <> "$" <> sub,
    "$" ~~ base:(LetterCharacter ~~ (WordCharacter ...)) ~~ "_" ~~ sub:(DigitCharacter | LetterCharacter) ~~ "$" :> base <> "$" <> ToString[sub],
    "$" ~~ ident:(LetterCharacter ~~ (WordCharacter ...)) ~~ "$" :> ident,
    (* A superscript has no ParseTextTemplate spelling at all (the template
       language knows "x$i" for a subscript and nothing else), and neither does a
       script with more than one token in it, so these shapes go to the LaTeX path
       and travel as a parked token. The rules above still take every shape the
       template language can spell, so ordinary "$x$" / "$x_1$" arguments keep
       rendering exactly as they did. *)
    "$" ~~ m:($mathArgBase ~~ "_" ~~ $mathArgScript ~~ "^" ~~ $mathArgScript) ~~ "$" :> parkMath[m],
    "$" ~~ m:($mathArgBase ~~ "^" ~~ $mathArgScript ~~ "_" ~~ $mathArgScript) ~~ "$" :> parkMath[m],
    "$" ~~ m:($mathArgBase ~~ "^" ~~ $mathArgScript) ~~ "$" :> parkMath[m],
    (* any other math with an operator or a macro in it ("$n \geq 1$", "$a + b$") is
       typeset the same way. Its text holds no "$", bracket, comma or quote, so the
       span cannot run from a "$" symbol of one argument into the next argument. *)
    "$" ~~ m:(Except["$" | "[" | "]" | "," | "\"" | "\n"] ..) ~~ "$" /;
        StringContainsQ[m, "\\" | "+" | "-" | "=" | "<" | ">" | "^" | "/" | "*" | "|" | "!" | "("] :> parkMath[m]
}]

(* the elements of a braced math list, split at its top-level commas, each read as
   a "$...$" argument; an element no rule reads keeps its text, never its "$" *)
mathListArgs[inner_String] := "{" <> StringRiffle[
    Map[
        With[{t = StringTrim[#]}, With[{r = mathArgsRewrite["$" <> t <> "$"]}, If[r === "$" <> t <> "$", t, r]]] &,
        topLevelCommaSplit[inner]],
    ", "] <> "}"
topLevelCommaSplit[s_String] := Module[{depth = 0, cur = "", out = {}},
    Scan[
        Function[c, Which[
            c === "," && depth === 0, AppendTo[out, cur]; cur = "",
            True,
                If[MemberQ[{"{", "("}, c], depth++];
                If[MemberQ[{"}", ")"}, c], depth--];
                cur = cur <> c]],
        Characters[s]];
    Append[out, cur]]

(* Sanitize the markdown styling out of a usage signature, leaving the plain WL
   signature string that templateBox / ParseTextTemplate can render. Strips
   inferred-link wrappers in both forms - the canonical bare "[Name](url)" and
   the legacy backtick-wrapped "[`Name`](url)" - and "*italic*" markers. The
   "$x_i$" math and "<sub>i</sub>" / "~i~" subscript forms pass through to
   mathArgsToTemplate / mdToTemplateSubs which already know how to template
   them. The backticked rule runs first so a "[`X`](url)" does not part-match
   the bare rule and leak its surrounding backticks. *)
unwrapMarkdownSig[s_String] := StringReplace[s, {
    (* WL-identifier shape only: leading letter / "$", then word chars /
       "$" / context backticks.  Restricting the label keeps the unwrap
       from over-matching across WL bracket syntax (e.g.
       <code>[Function]()[x, [Exp]() @ x]</code> - the outer [x, ...]
       must not be eaten as if it were a markdown link with label "x, [Exp"). *)
    "[`" ~~ n : ((LetterCharacter | "$") ~~ (WordCharacter | "$" | "`") ...) ~~ "`](" ~~ Shortest[Except[")"] ...] ~~ ")" :> n,
    "[" ~~ n : ((LetterCharacter | "$") ~~ (WordCharacter | "$" | "`") ...) ~~ "](" ~~ Shortest[Except[")"] ...] ~~ ")" :> n,
    (* strip the *...* italic markers around an argument - ParseTextTemplate
       italicises the args itself, so a leftover "*" only renders as literal
       text. Allow spaces inside so a multi-token arg (*{x1, ..., xn}*) is
       stripped too, not just a single word. *)
    "*" ~~ w : Shortest[Except["*"] ..] ~~ "*" :> w
}]

usageStatement[text_String] := Block[{trimmed = StringTrim[text], m},
    (* the canonical wrapper: <code>...</code>. GitHub / Pandoc process markdown
       *inside* an inline HTML tag, so the inferred-link head, italic args, math
       subscripts, etc. all render naturally while the whole span is code-styled.
       Strip the code wrapper and the inner markdown to recover the plain WL
       signature; the templateBox / ParseTextTemplate pipeline does the rest. *)
    m = StringCases[trimmed,
        StartOfString ~~ "<code>" ~~ sig : Shortest[__] ~~ "</code>" ~~ rest___ :>
            {mathArgsToTemplate[unwrapMarkdownSig[sig]], StringTrim[rest]}, 1];
    If[m =!= {}, Return[m]];
    (* hybrid form (pandoc-friendly): a backticked head followed *immediately* by a
       "[...]" bracket group whose args use inline math. *)
    m = StringCases[trimmed,
        StartOfString ~~ "`" ~~ name : Shortest[Except["`"] ..] ~~ "`" ~~ args : ("[" ~~ Shortest[Except["\n"] ..] ~~ "]") ~~ rest___ :>
            {name <> mathArgsToTemplate[args], StringTrim[rest]}, 1];
    If[m =!= {}, Return[m]];
    (* legacy form: the whole signature inside one code span ("`f[x~1~, x~2~]`"). *)
    m = StringCases[trimmed,
        StartOfString ~~ "`" ~~ c : Shortest[__] ~~ "`" ~~ rest___ :> {c, StringTrim[rest]}, 1];
    If[m =!= {}, Return[m]];
    (* inferred-link head form: "[Head]()[args] prose" / "[Head](url)[args] prose"
       - the head is a markdown link (auto-linked symbol) immediately followed by
       the bracketed arguments. The line starts with "[", so the prose form below
       (which needs a letter head) never catches it. *)
    m = StringCases[trimmed,
        StartOfString ~~ sig : ("[" ~~ ((LetterCharacter | "$") ~~ (WordCharacter | "$" | "`") ...) ~~
            "](" ~~ Shortest[Except[")"] ...] ~~ ")" ~~ "[" ~~ Shortest[Except["\n"] ..] ~~ "]") ~~ rest___ :>
            {mathArgsToTemplate[unwrapMarkdownSig[sig]], StringTrim[rest]}, 1];
    If[m =!= {}, Return[m]];
    (* italic-head form: "*m*[args] prose" - an object-instance line whose head is
       an italic variable rather than a symbol (e.g. *m*["prop"]). *)
    m = StringCases[trimmed,
        StartOfString ~~ sig : ("*" ~~ Shortest[Except["*"] ..] ~~ "*" ~~
            "[" ~~ Shortest[Except["\n"] ..] ~~ "]") ~~ rest___ :>
            {mathArgsToTemplate[unwrapMarkdownSig[sig]], StringTrim[rest]}, 1];
    If[m =!= {}, Return[m]];
    (* prose form: an identifier head, then [ ... ] balanced once, then prose. *)
    StringCases[trimmed,
        StartOfString ~~ name : (LetterCharacter ~~ (WordCharacter | "`") ...) ~~ args : ("[" ~~ Shortest[Except["\n"] ..] ~~ "]") ~~ rest___ :>
            {name <> mathArgsToTemplate[args], StringTrim[rest]},
        1]
]

(* one usage line as inline TextData items: ModInfo placeholder + the
   InlineFormula signature + the prose description. The signature goes through
   codeInlineCell (the <code>...</code> handler) so the head gets its
   paclet-ref ButtonBox link while ParseTextTemplate's auto-linking of
   incidental System symbols inside the args is stripped.

   The separator between the signature and its description is
   \[LineSeparator] (U+2028, a soft line break) - NOT a plain space. This is
   what the palette's "Double Usage Line" template inserts
   (TextData[{Cell[..,"ModInfo"], Cell[..,"InlineFormula"],
   "\[LineSeparator]XXXX", "\n"}]) and is exactly why the style is "double":
   the description wraps onto its own line below the code. Plain "\n" is
   reserved for separating distinct usage statements (see usageMultiCell). *)
usageLineItems[{code_String, desc_String}] := Block[{trimmedDesc = StringTrim[desc]},
    Join[
        {Cell["   ", "ModInfo"], codeInlineCell[code]},
        If[trimmedDesc === "", {}, Prepend[inlineTextData[trimmedDesc], "\[LineSeparator]"]]
    ]
]
(* a free prose paragraph in "## Usage" (no leading signature): keep it as its own
   line of the Usage cell rather than dropping it *)
usageLineItems[{None, text_String}] := inlineTextData[StringTrim[text]]

(* every "## Usage" prose paragraph as a {signature, description} pair; one that
   parses to no signature is kept as a free {None, text} line instead of vanishing *)
usageLines[sections_] := Flatten[
    Map[
        Function[t, Replace[usageStatement[t], {} :> {{None, t}}]],
        Cases[sectionContent[sections, "usage"], b_ /; b["Type"] === "Prose" :> b["Text"]]
    ],
    1
]

(* the palette's "Double Usage Line" template inserts ONE `Cell[..., "Usage"]`
   whose TextData lists every usage line in the section, separated by
   newlines. So N "## Usage" paragraphs in markdown collapse into one Usage
   cell with N lines inside - matching what DoubleUsageLinesInsert writes.
   Used by the Symbol template's symbolNotebook. The FunctionResource
   template uses usagePair instead - the WFR resource scraper expects the
   UsageInputs / UsageDescription pair structure and rejects a single-cell
   Usage shape. *)
(* The separator is the bare string, not {"\n"}: Riffle's list form is cyclic and
   would also append a separator after a lone usage line, and DocumentationBuild
   reads such a trailing "\n" as a final empty row. *)
usageMultiCell[pairs_List] := Cell[
    TextData @ Flatten @ Riffle[usageLineItems /@ pairs, "\n"],
    "Usage"
]

(* one usage line as the pair of cells the WFR FunctionResource scraper
   expects: a UsageInputs cell holding the signature boxes, followed by a
   UsageDescription cell holding the prose. The two stack as one visual
   usage line in the resource page; multiple pairs catenate into one
   CellGroupData. *)
usagePair[{code_String, desc_String}] := {
    Cell[BoxData[stripLinks @ templateBox[code]], "UsageInputs", FontFamily -> "Source Sans Pro"],
    Cell[TextData @ inlineTextData[desc], "UsageDescription"]
}
(* a free usage paragraph: description-only, no UsageInputs partner *)
usagePair[{None, text_String}] := {Cell[TextData @ inlineTextData[StringTrim[text]], "UsageDescription"]}

(* the usage pairs in section order; a comment between two usage lines stays between
   them, where a reviewer placed it to remark on the line above *)
usageSlot[opts_, sections_] := Block[{cells = Catenate @ Map[
        Function[b, Which[
            b["Type"] === "Prose",
                Catenate[usagePair /@ Replace[usageStatement[b["Text"]], {} :> {{None, b["Text"]}}]],
            commentQuoteQ[b], commentCells[b],
            True, {}]],
        sectionContent[sections, "usage"]]},
    If[ FreeQ[cells, Cell[_, "UsageInputs" | "UsageDescription", ___]], Return[slotDefault[opts]] ];
    {Cell[CellGroupData[cells, Open]]}
]

(* the Details & Options notes: one "Notes" cell per item, so each renders as its
   own bullet (the reference-page convention) - a paragraph is one note, a markdown
   list is one note per item, a table becomes a grid. *)
(* a blockquote -> a Text cell set off by a left rule and indent, the way GitHub
   renders "> ...". Self-styled (CellFrame / CellMargins), so it does not depend on
   a Quote cell style being present in the template's stylesheet. *)
quoteCell[text_String] := Cell[TextData @ inlineTextData[text], "Text",
    FontSlant -> "Italic", FontColor -> LightDarkSwitched[GrayLevel[0.45], GrayLevel[0.65]],
    CellFrame -> {{3, 0}, {0, 0}}, CellFrameColor -> GrayLevel[0.55], CellFrameMargins -> 10,
    CellMargins -> {{40, 10}, {7, 7}},
    Background -> LightDarkSwitched[GrayLevel[0.96], GrayLevel[0.2]]]

(* === definition notebook comments ===
   A blockquote whose first line opens with "[!REVIEW]" or "[!COMMENT]" is a comment cell
   of a resource definition notebook: a ReviewerComment, which the Function Repository
   reviewers sign, or an AuthorComment, the author's reply. The rest of that line names the
   commenter and the time ("WFR Team, 2026-10-09 19:30 UTC") and the following quote lines
   are the comment. NotebookToMarkdown keeps a reviewer comment's cell in a "#| comment:"
   directive (the Cell as base64 WXF), and that cell is placed as it was, so the reviewers'
   signature, label and wording survive a round trip and the quote is its readable copy.
   An author comment is built from the quote (or placed from a directive when it has one);
   a reviewer comment is never made up from text. *)
$commentStyles = <|"REVIEW" -> "ReviewerComment", "COMMENT" -> "AuthorComment"|>;
commentHeader[b_Association] := If[ b["Type"] =!= "Quote", None,
    FirstCase[
        StringCases[StringTrim[First[Lookup[b, "Lines", {""}], ""]],
            StartOfString ~~ "[!" ~~ k : (LetterCharacter ..) ~~ "]" ~~ rest___ :> {ToUpperCase[k], StringTrim[rest]}],
        {k_, rest_} /; KeyExistsQ[$commentStyles, k] :> {$commentStyles[k], rest},
        None]]
commentQuoteQ[b_Association] := commentHeader[b] =!= None

(* the cell a "#| comment:" directive carries, held so nothing in it evaluates *)
commentCellOf[blob_String] := With[{bytes = BaseDecode[blob]},
    If[ByteArrayQ[bytes], BinaryDeserialize[bytes, Hold], $Failed]]

commentCells[b_Association] := Module[{style, header, blob, held, body},
    {style, header} = commentHeader[b];
    blob = Lookup[Lookup[b, "Options", <||>], "comment", None];
    held = If[StringQ[blob], commentCellOf[blob], None];
    body = StringRiffle[Rest[b["Lines"]], " "];
    Which[
        MatchQ[held, Hold[Cell[_, "ReviewerComment" | "AuthorComment" | "Comment", ___]]],
            {ReleaseHold[held]},
        style === "AuthorComment",
            {authorCommentCell[header, body]},
        True,
            Message[MarkdownToNotebook::revcomment, header];
            {quoteCell[body]}
    ]
]
quoteBlockCells[b_Association] := If[commentQuoteQ[b], commentCells[b], {quoteCell[b["Text"]]}]

(* an author comment written in markdown, with the label and time the toolbar's Reply
   button gives one *)
authorCommentCell[header_String, body_String] := Module[{who, when},
    {who, when} = commentWhoWhen[header];
    Cell[TextData @ inlineTextData[body], "AuthorComment",
        CellFrameLabels -> {{None, Cell[BoxData @ TemplateBox[
            {ToBoxes @ Style[who, ShowStringCharacters -> False], when}, "CommentCellLabelTemplate"],
            Background -> None]}, {None, None}},
        CellTags -> {"AuthorComment", "CommentCell"}]
]

(* "Name, YYYY-MM-DD HH:MM UTC" -> {name, absolute time in UTC}, the pair the
   CommentCellLabelTemplate shows *)
commentWhoWhen[s_String] := Replace[
    StringCases[s,
        StartOfString ~~ who : Shortest[___] ~~ "," ~~ WhitespaceCharacter ... ~~
            d : (Repeated[DigitCharacter, {4}] ~~ "-" ~~ Repeated[DigitCharacter, {2}] ~~ "-" ~~ Repeated[DigitCharacter, {2}]) ~~
            t : (((" " | "T") ~~ Repeated[DigitCharacter, {2}] ~~ ":" ~~ Repeated[DigitCharacter, {2}]) | "") ~~
            WhitespaceCharacter ... ~~ ("UTC" | "") ~~ EndOfString :> {who, d, t}],
    {
        {{who_, d_, t_}, ___} :> {StringTrim[who], AbsoluteTime[
            DateObject[{d <> " " <> If[t === "", "00:00", StringDrop[t, 1]],
                {"Year", "-", "Month", "-", "Day", " ", "Hour", ":", "Minute"}}, TimeZone -> 0],
            TimeZone -> 0]},
        _ :> (Message[MarkdownToNotebook::comdate, s]; {StringTrim[s], AbsoluteTime[TimeZone -> 0]})
    }]

(* the nested-bullet style ladder for each base style: an indented sub-bullet
   steps to the next entry (Item -> Subitem -> Subsubitem, the doc-stylesheet
   names). A base with no known ladder just keeps its style at every depth. *)
$itemStyleHierarchy = <|"Item" -> {"Item", "Subitem", "Subsubitem"}|>;
nestedItemStyle[base_String, d_Integer] := With[
    {levels = Lookup[$itemStyleHierarchy, base, {base}]},
    levels[[Min[d + 1, Length[levels]]]]
]

(* The indent a nested bullet gets when its style family has no deeper style -
   the "Notes" bullets of a reference page's Details section. The doc stylesheet
   has no Sub-Notes style (no shipped ref page nests with Subitem), so a
   sub-bullet keeps the Notes style and nests by a left margin, the CellMargins
   idiom the shipped pages use to indent content under a note: 18 points more
   per level, and 2 more above.

   A reference page writes those margins out in full, from the margins its base
   style has in Reference.nb, the stylesheet a Symbol page has once built and a
   subtype page has from the start: the cloud's notebook renderer draws a
   margin of 18 + Inherited as 18, which put a sub-bullet left of its parent.
   The reference page builders bind $nestedBaseMargins; elsewhere the margins
   stay relative to the page's own stylesheet. *)
$referenceNotesMargins = {{40, 24}, {9, 7}}
$nestedBaseMargins = <||>
nestedItemMargins[base_String, d_Integer] := CellMargins -> Replace[Lookup[$nestedBaseMargins, base, None], {
    {{l_, r_}, {t_, b_}} :> {{l + 18 d, r}, {t + 2, b}},
    _ :> {{18 d + Inherited, Inherited}, {2 + Inherited, Inherited}}}]

nestedItemCell[text_String, base_String, d_Integer] := With[{style = nestedItemStyle[base, d]},
    If[ d > 0 && style === base,
        Cell[TextData @ inlineTextData[text], style, nestedItemMargins[base, d]],
        Cell[TextData @ inlineTextData[text], style]
    ]
]

(* list items as cells of the given bullet style, numbered ("ItemNumbered") when
   the block is an ordered list. An unordered block carries a parallel "Depths"
   list (from listBlock); each item's depth selects its nested style. *)
listItemCells[block_, base_String] := If[TrueQ[block["Ordered"]],
    Map[Cell[TextData @ inlineTextData[#], "ItemNumbered"] &, block["Items"]],
    With[{depths = Lookup[block, "Depths", ConstantArray[0, Length[block["Items"]]]]},
        MapThread[nestedItemCell[#1, base, #2] &, {block["Items"], depths}]
    ]
]

(* headingStyle: the cell an interior "###" grouping heading becomes. A resource
   definition notebook nests a Subsubsection under the "Details & Options"
   Subsection header (the definition-template stylesheet defines it and the WFR
   scraper passes it through); a Symbol source page uses "NotesSubsection", the
   ref-page notes-grouping style the authoring stylesheet defines and
   DocumentationBuild renders (an h5 heading in web output). *)
detailsCells[sections_, headingStyle_String : "Subsubsection"] := Catenate @ Map[
    block |-> applyBlockMeta[Switch[block["Type"],
        "Prose", {Cell[TextData @ inlineTextData[block["Text"]], "Notes"]},
        "List", listItemCells[block, "Notes"],
        "Table", {tableCell[block]},
        "Quote", quoteBlockCells[block],
        "MathBlock", {mathBlockCell[block["Text"]]},
        "Heading", {Cell[headingText[block["Text"]], headingStyle]},
        _, {}
    ], block],
    (* The Notes slot is filled from the "Details" section. Accept both headings
       authors use for it: "## Details & Options" (the doc-tools title) and
       "## Details" alone. sectionKey normalizes " & " to " and ", so
       "Details & Options" is stored under "details and options"; look both up
       by key and concatenate so a page titled just "## Details" is not
       silently dropped (issue #8). A standalone "## Options" is deliberately
       NOT included - in a Symbol page it is an example section (it is in
       $resourceExampleOrder), so pulling it here would duplicate it. *)
    Join @@ Map[sectionContent[sections, sectionKey[#]] &, {"Details & Options", "Details"}]
]

notesSlot[opts_, sections_] := With[{cells = detailsCells[sections]},
    If[cells === {}, slotDefault[opts], cells]
]

(* the "## Background & Context" section as FunctionEssay cells - the same block
   roster detailsCells accepts, restyled for the essay. Both heading forms are
   looked up ("Background & Context" is stored under "background and context" by
   sectionKey; "Background" alone also counts). *)
functionEssayCells[sections_] := Catenate @ Map[
    block |-> applyBlockMeta[Switch[block["Type"],
        "Prose", {Cell[TextData @ inlineTextData[block["Text"]], "FunctionEssay"]},
        "List", listItemCells[block, "FunctionEssay"],
        "Table", {tableCell[block]},
        "Quote", quoteBlockCells[block],
        "MathBlock", {mathBlockCell[block["Text"]]},
        _, {}
    ], block],
    Join @@ Map[sectionContent[sections, sectionKey[#]] &, {"Background & Context", "Background"}]
]

(* the essay as a TOP-LEVEL "Function Essay" section group, the one shape
   DocumentationBuild's MakeNotebook extracts (a FunctionEssaySection-headed
   group holding a run of FunctionEssay cells). Essay cells nested inside the
   ObjectName/Usage/Notes group parse cleanly but never reach the built page. *)
functionEssayGroup[sections_] := With[{cells = functionEssayCells[sections]},
    If[ cells === {},
        {},
        {Cell[CellGroupData[
            Prepend[cells,
                Cell["Function Essay", "FunctionEssaySection", CellTags -> "FunctionEssaySection"]],
            Open]]}
    ]
]

(* the landing-page hero image: a "## Hero Image" section's first executable cell
   is evaluated; the rendered output is the visible image and the generating code
   is kept beneath it in a Closed cell group (a closed group shows only its first
   cell, so the image shows and the code stays available but hidden). Replaces
   the template's "Image Placeholder".
   Standard Input/Output group with the open state {2}, which shows only cell 2
   (the Output image) and collapses the code Input - the idiom working paclet
   definition notebooks use for a hero, so the scrape sees the image and the code
   stays available but hidden. *)
heroSlot[opts_, sections_] := Block[{cells = sectionCells[sections, "hero image"], out, code},
    If[ cells === {}, Return[slotDefault[opts]] ];
    out = First[cells]["OutputBoxes"];
    code = First[cells]["Code"];
    (* Self-healing fallback (issue #24): if the example-evaluation pass did
       not surface an output for the hero cell (whatever the capture gap in
       the hosting environment), evaluate the code directly here so a
       scripted/headless build never silently degrades the landing page to
       the template placeholder. Only when evaluation was requested -
       evalExamples is the entry Block's dynamic binding, False on
       "Evaluate" -> False builds, where the placeholder IS the right
       result. *)
    If[ (MissingQ[out] || out === Null) && TrueQ[evalExamples] && StringQ[code] && StringTrim[code] =!= "",
        out = Replace[
            Quiet @ Check[ToExpression[code], $Failed],
            {$Failed | _Missing | Null -> Missing[], r_ :> outputBoxes[r, First[cells]["Options"]]}
        ]
    ];
    If[ MissingQ[out] || out === Null, Return[slotDefault[opts]] ];
    (* The image sits in an Input / Output pair so the generating code stays
       visible in the notebook beside it. Known limit: a Paclet resource scrape
       returns no "HeroImage" key, so the image reaches the notebook but not the
       deployed landing page, which renders an empty hero frame. *)
    {Cell[CellGroupData[{
        Cell[BoxData[inputBoxes[code]], "Input"],
        Cell[BoxData[out], "Output"]
    }, {2}]]}
]

(* The FunctionResource template's VerificationTests slot accepts both Input /
   Output cell pairs and symbolic VerificationTest expressions. We always emit
   the explicit VerificationTest form: each wl code block in a "## Tests"
   section is expected to be a `VerificationTest[code, expected, TestID -> "..."]`
   expression (the docked Run Tests button evaluates these directly), so the
   slot just wraps each code block as a single Input cell tagged
   DefaultContent. Authors write the assertion explicitly - what is tested
   and what is expected - rather than relying on an Input/Output pair the
   scraper would otherwise infer the assertion from. *)
testsSlot[opts_, sections_] := Block[
    {cells = Cases[sectionContent[sections, "tests"], b_ /; codeBlockQ[b]]},
    If[ cells === {}, Return[slotDefault[opts]] ];
    Map[
        Cell[BoxData[inputBoxes[#["Code"]]], "Input", CellTags -> {"DefaultContent"}] &,
        cells
    ]
]

(* the standard example sections a Function / Paclet resource carries, in
   canonical order. examplesSlot / exampleNotebookSlot emit all of them so a
   resource page has the full set in order, each section heading-only (a Closed
   Subsection) when the markdown does not fill it - matching the Symbol page's
   kept-empty More-Examples scaffold. *)
$resourceExampleOrder = {"basic examples", "scope", "scope and additional elements",
    "generalizations and extensions", "options", "applications",
    "visualizations", "analysis",
    "properties and relations", "possible issues", "neat examples"}

(* one example section as a Subsection group: heading + content, or a Closed
   heading-only group when the section is absent from the markdown. *)
exampleSubsectionGroup[sections_, key_] := With[{
        content = exampleContent[sectionContent[sections, key], "Text"],
        title = Cell[Lookup[$exampleTitle, key, Capitalize[key]], "Subsection"]},
    If[ content === {},
        Cell[CellGroupData[{title}, Closed]],
        Cell[CellGroupData[Prepend[content, title], Open]]
    ]
]

examplesSlot[opts_, sections_] := Block[{body},
    (* a document may put everything under a single "## Examples" section (the
       natural shape for an Example Repository resource, whose template has one
       Examples slot rather than the Function template's named example sections);
       fill the slot with that section's content directly, no subsection wrapper. *)
    body = exampleContent[sectionContent[sections, "examples"], "Text"];
    If[body =!= {}, Return[body]];
    exampleSubsectionGroup[sections, #] & /@ $resourceExampleOrder
]

(* the cell that heads each example past the first within a section. The
   canonical DocumentationTools form (FunctionExample.nb) is an ExampleDelimiter
   cell whose BoxData is an InterpretationBox wrapping a "\t" delimiter cell with
   the held interpretation `$Line = 0; Null` - evaluating the delimiter resets
   the In[]/Out[] line counter so the next example starts at In[1]. (A bare
   `Cell["\t", "ExampleDelimiter"]` string cell mis-groups in the doc build, and
   an empty `Cell[BoxData[""], ...]` drops the line-reset.) It is the HEAD of the
   following example's CellGroupData (see exampleContent).
   InterpretationBox is HoldAllComplete, so the `$Line = 0` side effect is held,
   not run, while the converter assembles the cell. *)
exampleDelimiterCell := Cell[BoxData[InterpretationBox[Cell["\t", "ExampleDelimiter"], $Line = 0; Null]], "ExampleDelimiter"]

(* shared example-content builder: prose -> a text cell of the given style,
   tables -> a GridBox, executable cells -> evaluated Input/Output. Examples are
   separated explicitly by a thematic-break line (--- or ___), which becomes an
   ExampleDelimiter and restarts the In[]/Out[] counter - never inserted
   automatically. A "### Heading" becomes a subsubsection (an ExampleSubsection on
   doc pages) and likewise restarts the counter. *)
(* level-aware: a `####` heading inside an example section should become an
   ExampleSubsubsection, not flatten to the `###` ExampleSubsection style
   (issue #10). *)
exampleSubStyle["ExampleText", 4] = "ExampleSubsubsection"
exampleSubStyle["ExampleText", _] = "ExampleSubsection"
exampleSubStyle[_, _] = "Subsubsection"

(* Build the section as nested example groups, the shape DocumentationBuild
   expects (matching a hand-authored ref page): the first example's cells sit
   directly under the section; every later example - introduced by a `---`
   thematic break or a `### heading` - becomes its own CellGroupData HEADED by
   the ExampleDelimiter (or the ExampleSubsection heading) cell, holding that
   example's caption + Input/Output group. Emitting these flat instead made
   DocumentationBuild re-group by section and scatter the trailing examples onto
   the next section (basic examples drifting to Related Guides). `flush` closes
   the current chunk: the first (head None) goes in directly, the rest are
   wrapped under their boundary cell. *)
exampleContent[sectionBlocks_, textStyle_String] := Block[{counter = 0, chunks = {}, cur = {}, head = None, flush},
    flush[] := (
        AppendTo[chunks, If[head === None, cur, {Cell[CellGroupData[Prepend[cur, head], Open]]}]];
        cur = {}
    );
    Do[
        Which[
            block["Type"] === "Heading",
                flush[]; head = Cell[TextData @ inlineTextData[block["Text"]], exampleSubStyle[textStyle, block["Level"]]]; counter = 0,
            block["Type"] === "Separator",
                flush[]; head = exampleDelimiterCell; counter = 0,
            (* every content cell honors the block's #| directives (style / tags /
               annotation) via applyBlockMeta, exactly as defaultNotebook and
               proseBlockCells do - so "#| annotation:" before an example sentence
               or cell becomes a real annotation in the structured templates too. *)
            block["Type"] === "Prose",
                cur = Join[cur, applyBlockMeta[{Cell[TextData @ inlineTextData[block["Text"]], textStyle]}, block]],
            block["Type"] === "Table",
                cur = Join[cur, applyBlockMeta[{tableCell[block]}, block]],
            block["Type"] === "List",
                cur = Join[cur, applyBlockMeta[listItemCells[block, "Item"], block]],
            block["Type"] === "Quote",
                cur = Join[cur, applyBlockMeta[quoteBlockCells[block], block]],
            block["Type"] === "MathBlock",
                cur = Join[cur, applyBlockMeta[{mathBlockCell[block["Text"]]}, block]],
            block["Type"] === "Image",
                cur = Join[cur, applyBlockMeta[{imageCell[block]}, block]],
            executableQ[block],
                counter += 1; cur = Join[cur, applyBlockMeta[exampleIOFor[block, counter], block]],
            block["Type"] === "Code",
                cur = Join[cur, applyBlockMeta[withCellFlag[block, {nonExecutableCell[block]}], block]]
        ],
        {block, sectionBlocks}
    ];
    flush[];
    Catenate[chunks]
]

(* whether a Paclet page writes any example section *)
pacletExamplesQ[sections_] := AnyTrue[$resourceExampleOrder, exampleContent[sectionContent[sections, #], "Text"] =!= {} &]

(* Paclet "ExampleNotebook" slot: unlike the Function template's "Examples" slot,
   the example sub-sections are literal Subsection/Text/Input/Output cells (not a
   slot). Keep the template's ExampleInitialization group (the PacletDirectoryLoad
   + Needs cells, filled from PacletDirectory/Context), then build one Subsection
   group per example section with the markdown's prose and evaluated I/O. *)
exampleNotebookSlot[opts_, sections_] := Block[{def = slotDefault[opts], initGroup, keys, groups},
    initGroup = FirstCase[def,
        g : Cell[CellGroupData[{Cell[_, "Subsection", "Excluded", ___], _TemplateSlot, ___}, _], ___] :> g,
        Nothing, Infinity];
    (* emit only the example sections the author actually wrote (in canonical order) - a Paclet
       home page should not ship the eight empty Basic Examples..Neat Examples placeholder
       subsections the generic Function template scaffolds. The ExampleInitialization group
       (PacletDirectoryLoad + Needs) is kept as the first surviving section's lead-in, or on its
       own when no example section has content. *)
    keys = Select[$resourceExampleOrder, exampleContent[sectionContent[sections, #], "Text"] =!= {} &];
    groups = exampleSubsectionGroup[sections, #] & /@ keys;
    (* the initialization group and the example groups are siblings inside the Examples
       section, as the stock template has them: a group headed by another group is no group to
       the front end, which spills its cells out of Examples, where the scrape never finds them *)
    Join[Flatten[{initGroup}], groups]
]

(* === slot dispatch === *)

fillSlot[name_, opts_, data_] := Block[{meta = data["meta"]},
    Switch[name,
        "Name", fillTextCells[opts, Lookup[meta, "Name", ""]],
        "Description", fillTextCells[opts, Lookup[meta, "Description", ""]],
        "Contributed By", fillTextCells[opts, Lookup[meta, "ContributedBy", ""]],
        (* the Data template names the slot without the space *)
        "ContributedBy", fillTextCells[opts, Lookup[meta, "ContributedBy", ""]],
        "ContributorInformation", fillTextCells[opts, Lookup[meta, "ContributedBy", ""]],
        "ContentElements", contentSlot[opts, data["sections"]],
        "Keywords", fillListCells[opts, asList @ Lookup[meta, "Keywords", {}]],
        "Links", fillLinkCells[opts, asList @ Lookup[meta, "Links", {}]],
        "SourceControlURL", fillTextCells[opts, Lookup[meta, "SourceControlURL", ""]],
        "Source/Reference Citation", fillListCells[opts, asList @ Lookup[meta, "Sources", {}]],
        "Related Symbols", fillListCells[opts, asList @ Lookup[meta, "RelatedSymbols", Lookup[meta, "SeeAlso", {}]]],
        "RelatedSymbols", fillListCells[opts, asList @ Lookup[meta, "RelatedSymbols", Lookup[meta, "SeeAlso", {}]]],
        "Related Resource Objects", fillListCells[opts, asList @ Lookup[meta, "RelatedResources", {}]],
        "Categories",
            If[ KeyExistsQ[meta, "Categories"],
                fillCheckbox["Categories", asList @ meta["Categories"], Lookup[data, "resourceType", "Function"]],
                slotDefault[opts]
            ],
        "CompatibilityOperatingSystem",
            If[ KeyExistsQ[meta, "OperatingSystems"],
                fillCheckbox["CompatibilityOperatingSystem",
                    Lookup[$osCanonical, ToLowerCase /@ asList[meta["OperatingSystems"]], Nothing]],
                slotDefault[opts]
            ],
        "CompatibilityEvaluationEnvironment",
            If[ KeyExistsQ[meta, "Environments"],
                fillCheckbox["CompatibilityEvaluationEnvironment", asList @ meta["Environments"]],
                slotDefault[opts]
            ],
        "CompatibilityCloudSupport",
            If[ KeyExistsQ[meta, "CloudSupport"],
                fillCheckbox["CompatibilityCloudSupport", If[TrueQ @ meta["CloudSupport"], {True}, {}]],
                slotDefault[opts]
            ],
        "Function", functionSlot[opts, data["defCode"], data["sections"]],
        "HeroImage", heroSlot[opts, data["sections"]],
        "Usage", usageSlot[opts, data["sections"]],
        "Notes", notesSlot[opts, data["sections"]],
        "Details", notesSlot[opts, data["sections"]],
        (* the main description prose: a resource keys it under "## Usage", a Paclet page
           under "## Basic Description" - fall back so the Paclet LongDescription fills too.
           Each paragraph is a cell of its own, so usage lines stay lines of their own *)
        "LongDescription", fillParagraphCells[opts,
            Replace[sectionParagraphs[data["sections"], "usage"], {} :> sectionParagraphs[data["sections"], "basic description"]]],
        "PrimaryContext", fillTextCells[opts, Lookup[meta, "Context", ""]],
        "Examples", examplesSlot[opts, data["sections"]],
        "ExampleNotebook", exampleNotebookSlot[opts, data["sections"]],
        "VerificationTests", testsSlot[opts, data["sections"]],
        (* fillTextDataCells routes the text through inlineTextData so a
           markdown link, italic, backtick code span, or inline math in the
           Author Notes section actually renders. The previous bare-string
           splice left "[label](url)" as literal text in the cell. *)
        "Author Notes", fillTextDataCells[opts, sectionText[data["sections"], "author notes"]],
        (* the Data template names the slot without the space *)
        "AuthorNotes", fillTextDataCells[opts, sectionText[data["sections"], "author notes"]],
        "CompatibilityFeatures",
            If[ KeyExistsQ[meta, "Features"],
                fillCheckbox["CompatibilityFeatures", asList @ meta["Features"]],
                slotDefault[opts]
            ],
        "CompatibilityWolframLanguageVersionRequired",
            fillTextCells[opts, Lookup[meta, "WolframVersion", "14.0+"]],
        (* Data Repository: statistical-metadata fields. Each is a Text cell; accept
           either the SMD-prefixed key or the cleaner alias (Author / Title / ...). *)
        "SMDAuthor", fillTextCells[opts, Lookup[meta, "Author", Lookup[meta, "SMDAuthor", Lookup[meta, "ContributedBy", ""]]]],
        "SMDTitle", fillTextCells[opts, Lookup[meta, "Title", Lookup[meta, "SMDTitle", Lookup[meta, "Name", ""]]]],
        "SMDDate", fillTextCells[opts, Lookup[meta, "Date", Lookup[meta, "SMDDate", ""]]],
        "SMDPublisher", fillTextCells[opts, Lookup[meta, "Publisher", Lookup[meta, "SMDPublisher", ""]]],
        "SMDGeographicCoverage", fillTextCells[opts, Lookup[meta, "GeographicCoverage", Lookup[meta, "SMDGeographicCoverage", ""]]],
        "SMDTemporalCoverage", fillTextCells[opts, Lookup[meta, "TemporalCoverage", Lookup[meta, "SMDTemporalCoverage", ""]]],
        "SMDLanguage", fillTextCells[opts, Lookup[meta, "Language", Lookup[meta, "SMDLanguage", ""]]],
        "SMDRights", fillTextCells[opts, Lookup[meta, "Rights", Lookup[meta, "SMDRights", ""]]],
        "Citation",
            fillTextCells[opts, Lookup[meta, "Citation", sectionText[data["sections"], "citation"]]],
        "ContentTypes",
            If[ KeyExistsQ[meta, "ContentTypes"],
                fillCheckbox["ContentTypes", asList @ meta["ContentTypes"], Lookup[data, "resourceType", "Data"]],
                slotDefault[opts]
            ],
        "SubmissionNotes",
            With[{sn = Lookup[meta, "SubmissionNotes", ""]},
                If[sn === "", slotDefault[opts], fillTextCells[opts, sn]]
            ],
        (* === Prompt Repository slots ===
           PromptTemplate is the prompt body (a "## Prompt" section of plain prose).
           The optional WL slots (PersonaIcon, CellProcessingFunction, ...) pull
           the first code block of the matching section into the template's input
           cell. SampleChat / Examples / Notes / Usage reuse the existing helpers. *)
        "PromptTemplate", proseSectionSlot[opts, data["sections"], "prompt", "Text"],
        "PersonaIcon", codeSlot[opts, data["sections"], "persona icon"],
        "CellProcessingFunction", codeSlot[opts, data["sections"], "cell processing function"],
        "CellPostEvaluationFunction", codeSlot[opts, data["sections"], "cell post evaluation function"],
        "PromptInterpreter", codeSlot[opts, data["sections"], "output interpreter"],
        "Tools", codeSlot[opts, data["sections"], "llm tools"],
        "LLMConfigurationExtra", codeSlot[opts, data["sections"], "llm configuration"],
        "SampleChat", multiCodeSlot[opts, data["sections"], "chat examples"],
        "Topics", fillListCells[opts, asList @ Lookup[meta, "Topics", {}]],
        (* === LLMTool slots ===
           A Tool resource exposes a callable LLMTool with a name +
           one-sentence ToolDescription (used by the model to decide whether to
           call it), a parameter spec, and the actual function body. Three of
           the slots take one code block each from the matching named section. *)
        "ToolDescription", fillTextDataCells[opts, sectionText[data["sections"], "tool description"]],
        "ToolParameters", codeSlot[opts, data["sections"], "tool parameters"],
        "ToolFunction", codeSlot[opts, data["sections"], "tool function"],
        "ToolAppearanceRules", codeSlot[opts, data["sections"], "tool appearance"],
        (* === Demonstration slots ===
           A Demonstration's content is split across named sections rather than the
           Function template's TemplateSlots: Caption / Initialization / Manipulate /
           Snapshots / Details / References each map to one slot. AuthorNames takes
           a frontmatter list (one cell per author item, falling back to ContributedBy
           for the common single-author case). RelatedDemonstrations is the
           "see also" of other Demos. *)
        "CaptionCells", proseSectionSlot[opts, data["sections"], "caption", "Text"],
        "InitializationCode", codeSlot[opts, data["sections"], "initialization"],
        "ManipulateGroup", manipulateSlot[opts, data["sections"]],
        "SnapshotGroup", multiCodeSlot[opts, data["sections"], "snapshots"],
        "AuthorNames",
            With[{vs = asList @ Lookup[meta, "AuthorNames", Lookup[meta, "ContributedBy", ""]]},
                fillListCells[opts, DeleteCases[vs, ""]]
            ],
        "DetailCells", proseSectionSlot[opts, data["sections"], "details", "Text"],
        "ReferenceCells", proseSectionSlot[opts, data["sections"], "references", "Text"],
        "RelatedDemonstrations", fillListCells[opts, asList @ Lookup[meta, "RelatedDemonstrations", {}]],
        "ExternalLinks", fillLinkCells[opts, asList @ Lookup[meta, "Links", {}]],
        "CompatibilityARSupport",
            If[ KeyExistsQ[meta, "ARSupport"],
                fillCheckbox["CompatibilityARSupport", If[TrueQ @ meta["ARSupport"], {True}, {}]],
                slotDefault[opts]
            ],
        _, slotDefault[opts]
    ]
]

(* === documentation-page builders (Symbol / Guide) ===
   These templates are styled placeholders (no TemplateSlot): we start from the
   authoring template (which carries the page stylesheet + docked Build toolbar)
   and replace placeholder cells, then seed the build metadata. DocsBuild later
   adds the AnchorBar / FooterCell. *)

(* the directory of a DocumentationTools authoring template: in the first DocumentationTools paclet
   that has it, as PacletFind orders them, the one a kernel loads, so that an update of the paclet
   and a kernel that keeps the paclet outside its installation directory find it too; else the
   installation directory's *)
docResourceDir[file_String] := SelectFirst[
    Map[FileNameJoin[{#["Location"], "FrontEnd", "TextResources"}] &, PacletFind["DocumentationTools"]],
    FileExistsQ[FileNameJoin[{#, file}]] &,
    FileNameJoin[{$InstallationDirectory, "AddOns", "Applications", "DocumentationTools", "FrontEnd", "TextResources"}]
]

docTemplate[file_String] := Get[FileNameJoin[{docResourceDir[file], file}]]

(* Doc-page placeholder cells (ObjectName / GuideTitle / GuideAbstract / Title)
   hold prose that can carry the same inline markup other prose does -
   backticks, bold / italic / strike, math, links. headingText runs the value
   through inlineTextData and wraps the result as TextData (or keeps the bare
   string when nothing matched), so a "## Abstract" paragraph with
   "[Accessibility](paclet:guide/Accessibility)" or "`ColorConvert`" renders
   the link / code span instead of dumping the literal markdown into the cell. *)
fillDocString[nb_, style_String, value_String] := If[ value === "",
    nb,
    nb /. Cell["XXXX", style, o___] :> Cell[headingText[value], style, o]
]

(* the same, one cell per paragraph: a multi-paragraph "## Abstract" becomes
   consecutive GuideAbstract cells - the shipped guides' own form - rather than
   one run-together block. Soft-wrapped lines inside a paragraph were already
   joined by the parser, so only blank-line breaks split. *)
fillDocParagraphs[nb_, style_String, paras_List] := Block[{vals = DeleteCases[paras, ""], first = True},
    If[ vals === {},
        nb,
        nb /. Cell["XXXX", style, o___] :> If[ first,
            first = False; Sequence @@ Map[Cell[headingText[#], style, placeholderOptions[o]] &, vals],
            Sequence @@ {}
        ]
    ]
]

(* replace the placeholder cells of a style with one cell per item (first match
   expands to all items; any further placeholders of that style are dropped).
   Each copy drops the placeholder's CellID / ExpressionUUID: stampCellID keeps
   an existing CellID, so copying it would give every item the same one. *)
placeholderOptions[o___] := Sequence @@ DeleteCases[{o}, (CellID | ExpressionUUID) -> _]
fillDocList[nb_, style_String, items_List] := Block[{vals = DeleteCases[items, ""], first = True},
    If[ vals === {},
        nb,
        nb /. Cell["XXXX", style, o___] :> If[ first,
            first = False; Sequence @@ Map[Cell[#, style, placeholderOptions[o]] &, vals],
            Sequence @@ {}
        ]
    ]
]

(* the paclet-name URI segment the DocumentationTools link templates use:
   paclet:Publisher/Name/ref/Sym - slash preserved (issue #23). The local
   doc-center resolver keys on the paclet Name verbatim (when no LinkBase
   is set), so a flattened "PublisherName" form matches nothing and inferred
   links are dead in-notebook (CloudPublish's web rewrite drops the segment
   either way, which is why the older flattening looked fine on the deployed
   page). Falls back to the Context with backtick segments rewritten as
   slashes when no Paclet frontmatter is set. *)
packagePath[paclet_String, context_String] := Which[
    paclet =!= "", paclet,
    context =!= "", StringReplace[StringTrim[context, "`"], "`" -> "/"],
    True, ""
]
packagePath[paclet_String] := packagePath[paclet, $docContext]

(* the DocumentationTools-shaped typed link boxes (issue #20).  PackageLink for a
   paclet symbol (3-arg, "<Flat> Package Symbol" tag), RefLink for a System
   symbol, RefLinkPlain for a guide / tutorial / other paclet-scheme target.
   The doc center's link resolver and CloudPublish's paclet: -> web rewrite key
   off these templates, so plain ButtonBox links get silently dropped. *)
packageLinkBox[name_, url_String, pkg_String] := TemplateBox[
    {Cell[TextData[name]], url, pkg <> " Package Symbol"},
    "PackageLink", BaseStyle -> "InlineFormula"
]
refLinkBox[name_, url_String] := TemplateBox[
    {Cell[TextData[name]], url}, "RefLink", BaseStyle -> "InlineFormula"
]
refLinkPlainBox[label_, url_String, baseSty_:Automatic] := TemplateBox[
    {Cell[TextData[label]], url},
    "RefLinkPlain",
    BaseStyle -> Replace[baseSty, Automatic -> {"InlineFormula"}]
]

(* dispatch a "paclet:..." link target to the corresponding typed TemplateBox
   (issue #20).  Mirrors DocumentationBuild's ConvertButtonBox:
   paclet:<Pkg>/ref/<Sym> -> PackageLink (Pkg is the paclet Name with the
   slash preserved, e.g. Publisher/Name - see #23, packagePath);
   paclet:ref/<Sym> -> RefLink; anything else under paclet: -> RefLinkPlain.
   The URL is passed through verbatim - never reassembled with StringJoin -
   so a Publisher/Name paclet keeps its slash in the linkbase segment. *)
pacletLinkBox[label_, url_String] := Block[{rest, parts, pkg},
    rest = StringDelete[url, StartOfString ~~ "paclet:"];
    parts = StringSplit[rest, "/"];
    Which[
        Length[parts] >= 3 && parts[[-2]] === "ref",
            pkg = StringRiffle[parts[[;; -3]], "/"];
            packageLinkBox[label, url, pkg],
        Length[parts] === 2 && parts[[1]] === "ref",
            refLinkBox[label, url],
        Length[parts] >= 3 && MemberQ[{"guide", "tutorial"}, parts[[-2]]],
            refLinkPlainBox[label, url],
        True, refLinkPlainBox[label, url]
    ]
]

(* a resolved documentation link, e.g. paclet:WolframAccessibleColors/ref/WCAGLevel.
   Wraps the typed-link TemplateBox in an InlineFormula cell (issue #20). *)
docLinkCell[name_String, uri_String] :=
    Cell[BoxData[pacletLinkBox[name, "paclet:" <> uri]], "InlineFormula"]

(* the link target for a See Also / More About entry.  A System symbol (e.g.
   StandardRed, LightDarkSwitched) points at its system ref page; a guide is
   paclet-qualified for the documented paclet (the typed-link templates need
   the qualified path; a bare paclet:guide/Name is the System form).  The URI
   carries the paclet name verbatim, slash preserved (issue #23). *)
linkURI[name_String, paclet_String, kind_String] := Block[{pkg = packagePath[paclet, $docContext], dependency = None},
    Which[
        kind === "ref" && ! symbolInDocQ[name] && (dependency = dependencyOf[name, "ref"]) =!= None,
            First[dependency] <> "/ref/" <> name,
        kind === "ref" && symbolInContextQ[name, "System`"] && ! symbolInDocQ[name],
            "ref/" <> name,
        kind === "guide" && systemGuideQ[name],
            "guide/" <> name,
        kind =!= "ref" && ! ownPageQ[name, kind] && (dependency = dependencyOf[name, kind]) =!= None,
            First[dependency] <> "/" <> kind <> "/" <> name,
        pkg =!= "",
            pkg <> "/" <> kind <> "/" <> name,
        True,
            kind <> "/" <> name
    ]
]

(* === related-guide links ===
   A Related Guides entry names a guide by its page name (EquationSolving), by its
   title (Equation Solving), or as an explicit link ([Equation Solving](paclet:guide/
   EquationSolving)), and its link shows the guide's title, as the palette's link
   does. A name the installed documentation resolves under paclet:guide/ is a system
   guide, titled as that guide titles itself - unless the documented paclet has a
   guide page of the same name beside this document's source. A paclet guide takes
   the Title of that source page, and any other guide its name split into words. *)
$docSourceDir = None
splitCamelCase[s_String] := StringReplace[s, {
    RegularExpression["(?<=[a-z0-9])(?=[A-Z])"] -> " ",
    RegularExpression["(?<=[A-Z])(?=[A-Z][a-z])"] -> " "}]
(* The matching page's frontmatter beside the source, or in the nearest
   documentation tree's Guides or Tutorials directory, including its subdirectories. *)
relatedPageMeta[name_String, kind_String, template_] := If[ ! StringQ[$docSourceDir], Missing[],
    SelectFirst[
        Map[First @ extractFrontmatter[Import[#, "Text", CharacterEncoding -> "UTF-8"]] &,
            DeleteDuplicates[Join[FileNames[name <> ".md", ParentDirectory[$docSourceDir], 2],
                docTreeFiles[name, docPageDirectory[$docSourceDir, kind]]]]],
        AssociationQ[#] && MatchQ[Lookup[#, "Template", ""], template] &, Missing[]]]

docTreeFiles[name_String, dir_String] := FileNames[name <> ".md", dir, Infinity]
docTreeFiles[_, None] := {}

(* The page-kind directory of the nearest documentation tree around dir. *)
docPageDirectory[dir_String, kind_String] := SelectFirst[
    FileNameJoin[{#, kind /. $pageKinds}] & /@ NestList[ParentDirectory, dir, 6],
    DirectoryQ, None]
pacletGuideMeta[name_String] := relatedPageMeta[name, "guide", "Guide"]
systemGuideNotebook[name_String] := systemGuideNotebook[name] =
    With[{p = Quiet @ Documentation`ResolveLink["paclet:guide/" <> name]}, If[StringQ[p] && FileExistsQ[p], p, Missing[]]]
systemGuideQ[name_String] := StringMatchQ[name, (LetterCharacter | DigitCharacter) ..] &&
    ! MissingQ[systemGuideNotebook[name]] && MissingQ[pacletGuideMeta[name]]
systemGuideTitle[name_String] := systemGuideTitle[name] = Replace[
    Quiet @ FirstCase[Get[systemGuideNotebook[name]],
        Cell[t_, "GuideTitle", ___] :> If[StringQ[t], t, StringJoin @ Cases[{t}, _String, Infinity]], Missing[], Infinity],
    Except[_String?(StringTrim[#] =!= "" &)] -> splitCamelCase[name]]
guideTitle[name_String] := Which[
    systemGuideQ[name], systemGuideTitle[name],
    StringQ[Lookup[Replace[pacletGuideMeta[name], _Missing -> <||>], "Title", None]], pacletGuideMeta[name]["Title"],
    True, splitCamelCase[name]]
(* an entry -> {title, uri}. An explicit link's target is a paclet: URI or the
   guide's page name ([Title](Name), the form NotebookToMarkdown writes when a
   title is not its page name in words); an empty target names the guide by the
   title's words. *)
guideEntry[entry_String, paclet_String] := Module[{e = StringTrim[entry], m},
    m = StringCases[e, StartOfString ~~ "[" ~~ l : Except["]"] .. ~~ "](" ~~ t : Except[")"] ... ~~ ")" ~~ EndOfString :> {l, t}];
    Which[
        m =!= {} && StringStartsQ[m[[1, 2]], "paclet:"],
            {m[[1, 1]], StringDrop[m[[1, 2]], 7]},
        m =!= {} && StringTrim[m[[1, 2]]] =!= "",
            {m[[1, 1]], linkURI[StringTrim[m[[1, 2]]], paclet, "guide"]},
        m =!= {},
            {m[[1, 1]], linkURI[StringDelete[m[[1, 1]], Whitespace], paclet, "guide"]},
        StringContainsQ[e, Whitespace],
            {e, linkURI[StringDelete[e, Whitespace], paclet, "guide"]},
        True,
            {guideTitle[e], linkURI[e, paclet, "guide"]}
    ]
]

(* A RelatedTutorials entry takes its label from its source page's Title when
   available. An explicit [Label](Name) supplies its own label. *)
tutorialTitle[name_String] := Replace[relatedPageMeta[name, "tutorial", "TechNote" | "Overview"], {
    meta_Association :> Replace[Lookup[meta, "Title", None], Except[_String?(StringTrim[#] =!= "" &)] -> name],
    _ -> name
}]

tutorialEntry[entry_String, paclet_String] := Module[{bare = StringTrim[entry], label, name},
    {label, name} = Replace[
        StringCases[bare, StartOfString ~~ "[" ~~ l : Except["]"] .. ~~ "](" ~~
            n : Except[")"] .. ~~ ")" ~~ EndOfString :> {l, StringTrim[n]}, 1],
        {{} :> {tutorialTitle[bare], bare}, {link_} :> link}
    ];
    {label, If[StringStartsQ[name, "paclet:"], StringDrop[name, 7], linkURI[name, paclet, "tutorial"]]}
]

(* A ButtonBox(Link) directly in TextData gives DocumentationBuild its link
   list for Related Guides and Tech Notes, including Symbol-page Tutorials
   cells. The build makes it a RefLinkPlain in the entry's own style. *)
relatedLinkContent[name_String, paclet_String, kind_String] := With[{
    link = If[kind === "guide", guideEntry[name, paclet], tutorialEntry[name, paclet]]},
    TextData[ButtonBox[First[link], BaseStyle -> "Link", ButtonData -> "paclet:" <> Last[link]]]]

(* fill a style's XXXX placeholders with one cell per given content expression *)
fillDocCells[nb_, style_String, contents_List] := Block[{vals = contents, first = True},
    If[ vals === {},
        nb,
        nb /. Cell["XXXX", style, o___] :> If[ first,
            first = False; Sequence @@ Map[Cell[#, style, placeholderOptions[o]] &, vals],
            Sequence @@ {}
        ]
    ]
]

(* DocumentationBuild's symbol-page Related Guides harvester requires a plain
   Link ButtonBox in each MoreAbout cell (its Make step does
   First @ Cases[cell, _ButtonBox, Infinity, 1] and dies on First[{}] when the
   cell holds a typed TemplateBox instead); the build retypes the link itself
   in the built page, so the authoring notebook carries the palette's
   ButtonBox form there.  The other link-row styles (SeeAlso,
   TutorialMoreAbout, RelatedTutorials) pass typed boxes through fine. *)
guideButtonCell[name_String, paclet_String, kind_String] := With[{
    g = If[kind === "guide", guideEntry[name, paclet], {name, linkURI[name, paclet, kind]}]},
    Cell[BoxData[ButtonBox[First[g], BaseStyle -> "Link", ButtonData -> "paclet:" <> Last[g]]], "InlineFormula"]]

(* a See Also / Related Symbols entry written as ResourceFunction["Name"] is a
   Wolfram Function Repository function, not a paclet symbol: it has no paclet
   ref page, so a paclet:.../ref/ResourceFunction[...] target is dead. Detect it
   and link the resource name to its repository page instead. Returns the
   resource name, or None when the entry is an ordinary symbol. *)
resourceFnName[entry_String] := Replace[
    StringCases[StringTrim[entry],
        StartOfString ~~ "ResourceFunction[" ~~ ("\"" | "'") ~~
            n : Shortest[Except["\"" | "'"] ..] ~~ ("\"" | "'") ~~ "]" ~~ EndOfString :> n, 1],
    {{n_} :> n, _ -> None}
]

resourceFnURL[name_String] :=
    "https://resources.wolframcloud.com/FunctionRepository/resources/" <> name <> "/"

(* the resource name as a code-styled hyperlink to its Function Repository page,
   shaped like the other See Also entries (InlineFormula BoxData cell).

   ButtonData is the bare URL *string*, NOT the usual {URL[url], None} pair:
   DocumentationBuild harvests every See Also ButtonData (GetSeeAlsoSectionList)
   and feeds it to ToPacletURI for the anchor-bar nav, and ToPacletURI errors on
   a non-string ({URL[...], None}) - it just prepends "paclet:" to a string. The
   "Hyperlink" style's ButtonFunction is NotebookLocate[#2], which opens a URL
   string in the browser, so a string target still clicks through to the web. *)
resourceFnLinkCell[name_String] := With[{url = resourceFnURL[name]},
    Cell[BoxData[
        ButtonBox[name, BaseStyle -> "Hyperlink", ButtonData -> url, ButtonNote -> url]
    ], "InlineFormula"]
]

linkRowCell[names_List, style_String, paclet_String, kind_String] := Cell[
    TextData @ Riffle[
        Map[
            With[{rf = resourceFnName[#]}, Which[
                rf =!= None,           resourceFnLinkCell[rf],
                style === "MoreAbout", guideButtonCell[#, paclet, kind],
                kind === "guide",      docLinkCell @@ guideEntry[#, paclet],
                kind === "tutorial",   docLinkCell @@ tutorialEntry[#, paclet],
                True,                  docLinkCell[#, linkURI[#, paclet, kind]]
            ]] &,
            names
        ],
        " \[FilledVerySmallSquare] "
    ],
    style
]

(* === usage line rendering (matches reference-page formatting) === *)

(* prose of a section without stripping inline-code backticks: its paragraphs, and all of them
   as one text *)
sectionParagraphs[sections_, key_] := Cases[sectionContent[sections, key],
    b_ /; b["Type"] === "Prose" && StringTrim[b["Text"]] =!= "" :> b["Text"]]
rawSectionText[sections_, key_] := StringRiffle[sectionParagraphs[sections, key], " "]

(* The DocumentationTools "Template Input" button parses the selected text into
   InlineFormula boxes (arguments italic, c$1 subscripts, ...) and lets
   DocumentationBuild linkify the known symbols at build time. The button itself
   (DocumentationTools`FunctionTemplate) is coupled to the front-end selection;
   the transformation under it is DocumentationTools`Private`ParseTextTemplate,
   which takes a plain string and the documented object's name. We call that
   directly for every `code` span, so the boxes match the button exactly. *)

(* the documented symbol's name, its paclet, and its context, set per build. The
   name is passed to ParseTextTemplate (to resolve sym::tag); the paclet+context
   pair turns symbol-name tokens into reference links. *)
$docName = ""
$docPaclet = ""
$docContext = ""
$docTemplate = ""

(* the contexts a page loads before its example code runs: the primary "Context"
   followed by any extra "ContextPath" entries (a frontmatter list), deduped and
   stripped of empties / System`. Single source of truth for both the build-time
   evaluation $ContextPath (preloadContextPath Needs each) and the runtime
   ExampleInitialization cell (the reader's load). "Context" stays the single
   PRIMARY context ($docContext, PrimaryContext, Categorization); "ContextPath"
   carries the rest, so a page whose examples span several packages loads them
   all. *)
docContextList[meta_] := DeleteDuplicates @ DeleteCases[
    Flatten @ {Lookup[meta, "Context", Nothing], Lookup[meta, "ContextPath", {}]},
    "" | "System`"]

(* the ExampleInitialization cell body: one Needs[] per documented context, on one line,
   since DocumentationBuild reads the cell as one expression and drops a cell of two lines.
   Global`, which a page lists so its examples' Global` symbols print unqualified, is on every
   reader's $ContextPath already and is no package to load. *)
exampleInitCode[meta_] := needsCode[loadedContexts[meta]]

needsCode[contexts_List] := StringRiffle[("Needs[\"" <> # <> "\"]") & /@ contexts, "; "]

(* the contexts a reader's examples load *)
loadedContexts[meta_] := DeleteCases[docContextList[meta], "Global`"]

(* the contexts an input's boxes load with Needs["context"] *)
neededContexts[boxes_] := Cases[boxes,
    RowBox[{"Needs", "[", s_String /; StringMatchQ[s, "\"" ~~ ___ ~~ "\""], "]"}] :> StringTake[s, {2, -2}],
    {0, Infinity}]

(* A tutorial loads its contexts as DocumentationBuild loads a reference page's, which it does
   for no tutorial: a visible Needs input before the first example, and a CellProlog on every
   input that loads them, so an example a reader evaluates first finds them loaded. The Needs
   input names only the contexts the first example does not load itself, and is left out when
   that example loads them all, so a tutorial that starts with its own Needs shows it once. An
   example group that shows only some of its cells, as "#| collapse: input" and a mermaid diagram
   do, names them by position, so the Needs input goes before that group, not into it. *)
tutorialLoads[body_List, meta_] := With[{contexts = loadedContexts[meta], first = FirstPosition[body, Cell[_, "Input", ___]]},
    If[ contexts === {} || MissingQ[first],
        body,
        With[{
            withProlog = body /. Cell[b_, "Input", o___] :> Cell[b, "Input", o, CellProlog :> Scan[Needs, contexts]],
            missing = DeleteCases[contexts, Alternatives @@ neededContexts[Extract[body, first]]]
        },
            If[ missing === {},
                withProlog,
                Insert[
                    withProlog,
                    Cell[BoxData[inputBoxes[needsCode[missing]]], "Input", CellProlog :> Scan[Needs, contexts]],
                    If[Length[first] > 3 && MatchQ[Extract[body, Drop[first, -2]], CellGroupData[_, _List]], Drop[first, -3], first]
                ]
            ]
        ]
    ]
]

(* the font LaTeX math (LaTeXMathParse output) is restyled to. Holds the resolved
   "MathFont" option value (see applyMathFont):
     None / "" / Automatic - keep the FE-native math font (the default): deterministic
                  across machines and correctly sized inline;
     "Family"   - rewrite every math expression to that Computer-Modern-like family
                  (Latin Modern Math, CMU Serif, ...) for the LaTeX / MaTeX look.
   Set per build from the "MathFont" option. *)
$mathFontFamily = None

(* Subscripts in a usage signature use the portable HTML form "x<sub>i</sub>" (works
   in every markdown renderer and on GitHub), with "x~i~" accepted as the Pandoc
   shorthand. Both forms are rewritten to ParseTextTemplate's "x$i" template form
   so its existing subscript handling does the rest. *)
mdToTemplateSubs[s_String] := StringReplace[s, {
    "<sub>" ~~ i:Shortest[Except["<"]..] ~~ "</sub>" :> "$" <> i,
    "~" ~~ i:Shortest[Except["~"]..] ~~ "~" :> "$" <> i
}]

templateBox[code_String] := Block[{boxes, prepped = mdToTemplateSubs[StringTrim[code]]},
    (* a path / URL / dotted filename is not a signature - keep it verbatim
       instead of letting ParseTextTemplate tokenise its / . ~ as operators
       (same guard as inputBoxes; see verbatimInlineQ). *)
    If[verbatimInlineQ[prepped], Return[prepped]];
    (* DocumentationTools calls the front end as it loads, so it loads with one. Loaded with a
       front end, it takes the paclet last chosen in the Documentation Tools palette, which the
       front end's preferences keep, and ParseTextTemplate then links that paclet's symbols as
       Link buttons, loading the paclet to list them; loaded first without one, it links none of
       them. The template is parsed as the package does with no paclet chosen, so a page is the
       same whatever the palette chose and whichever code loaded the package first. *)
    UsingFrontEnd[Needs["DocumentationTools`"]];
    boxes = Quiet @ UsingFrontEnd @ Block[
        {DocumentationTools`$ApplicationName, DocumentationTools`$LinkBase, DocumentationTools`$ApplicationSymbolsWithUsage,
            DocumentationTools`$IncludedApplicationSymbols, DocumentationTools`$ExcludedApplicationSymbols},
        DocumentationTools`Private`ParseTextTemplate[prepped, $docName]
    ];
    (* fall back to a plain parse if the front-end template parse is unavailable *)
    spliceMathBoxes @ If[ FreeQ[boxes, $Failed] && (StringQ[boxes] || MatchQ[Head[boxes], RowBox | StyleBox | SubscriptBox | SuperscriptBox | FractionBox | SqrtBox]),
        boxes,
        inputBoxes[prepped]
    ]
]

(* A "<code>...</code>" span: strip the markdown link / italic wrappers in the
   inner signature, run it through the same templateBox pipeline a Usage
   signature uses (italic args via ParseTextTemplate), and wrap the result in
   a single InlineFormula cell so the code styling covers the whole span -
   brackets included - and not just the linked head. The leading head is
   wrapped in a paclet-link ButtonBox via inferURL when the name resolves
   (in $docContext or System`); ParseTextTemplate by itself does not link a
   page's own symbol, but a "<code>[Self]()</code>" reference should still
   render as a tappable link to the symbol's own ref page. *)
(* unescape markdown's backslash-punctuation in a prose-bearing context (link
   labels, <code>...</code> bodies). Wolfram named-character escapes
   ("\[Theta]", "\[CircleTimes]", ...) share the leading "\[" with markdown's
   "\[" escape for a literal "[", so the Wolfram-name rule runs FIRST: at a
   "\[CircleTimes]" position it matches and rebuilds the escape verbatim,
   blocking the punctuation rule from eating the "\" and turning the kernel
   char into a stray "[CircleTimes]". *)
unescapeMarkdownPunctuation[s_String] := StringReplace[s, {
    "\\[" ~~ name : (LetterCharacter ..) ~~ "]" :> "\\[" <> name <> "]",
    "\\" ~~ c : PunctuationCharacter :> c
}]

codeInlineCell[inner_String] := Block[{sig, head, url, boxes, unescaped},
    (* "<code>...</code>" content lets markdown formatting through (links,
       italics, math), so backslash-punctuation escapes inside it are markdown
       source escapes and unescape before any further processing - same rule
       inlineTextData applies to prose. Without this, an authored "\*" inside
       <code> would land in the .nb as literal "\*" instead of "*", which a
       markdown viewer renders as just "*" but the notebook would show the
       backslash. Backticked spans skip this because backticks freeze content
       by design - "\*" in `` `code` `` is meant to be literal. *)
    unescaped = decodeEntities @ unescapeMarkdownPunctuation[inner];
    sig = mathArgsToTemplate @ unwrapMarkdownSig @ unescaped;
    head = First[StringCases[sig,
        StartOfString ~~ h : ((LetterCharacter | "$") ~~ (WordCharacter | "$" | "`") ...) :> h, 1], ""];
    url = If[head =!= "", inferURL[head], None];
    boxes = templateBox[sig];
    If[ url =!= None,
        (* wrap the head token in the symbol's link (issue #20) so the doc center /
           CloudPublish resolve it the same way DocumentationBuild does. *)
        boxes = Replace[boxes, {
            s_String /; s === head :> symbolLinkBox[s, url],
            RowBox[{s_String /; s === head, rest___}] :>
                RowBox[{symbolLinkBox[s, url], rest}]
        }]
    ];
    Cell[BoxData @ boxes, "InlineFormula", FontSize -> $inlineFontSize]
]

(* A paclet's public symbols may live in subcontexts of its primary context
   (an umbrella context whose loader only pushes the subpackages onto
   $ContextPath), so a documented name also counts when a public
   subcontext of ctx (see internalContextQ) defines it - e.g.
   Wolfram`DiagrammaticComputation`Diagram`Diagram for
   ctx = Wolfram`DiagrammaticComputation` and name = Diagram. *)
symbolInContextQ[name_String, ctx_String] := ctx =!= "" &&
    StringMatchQ[name, (LetterCharacter | "$") ~~ (WordCharacter | "$") ...] &&
    Quiet[
        Names[ctx <> name] =!= {} ||
        AnyTrue[Names[ctx <> "*`" <> name], ! internalContextQ[Context[#], ctx] &]
    ]

(* the paclet's primary context derived from its name, e.g.
   "Wolfram/DiagrammaticComputation" -> "Wolfram`DiagrammaticComputation`". *)
docPacletContext[] := If[$docPaclet === "", "", StringReplace[$docPaclet, "/" -> "`"] <> "`"]

(* whether a bare name is a documented symbol of THIS paclet: it counts when it
   resolves in the document's own Context or in the paclet's primary context (or a
   public subcontext of either, via symbolInContextQ). A subpackage page whose
   Context is e.g. Wolfram`DiagrammaticComputation`Rewriting` therefore also links
   the paclet's main-context symbols - the doc-build mirror of the subpackage
   PackageImport-ing its parent paclet at load. A paclet this kernel has not loaded, as when
   another kernel evaluates its examples, defines no names here: the reference pages among
   its sources say which symbols are its own. *)
symbolInDocQ[name_String] := symbolInContextQ[name, $docContext] ||
    With[{primary = docPacletContext[]}, primary =!= $docContext && symbolInContextQ[name, primary]] ||
    ownReferencePageQ[name]

(* whether the documented paclet's sources have a reference page of the name: a page of the
   nearest docs tree around this document, or beside it, whose frontmatter names the paclet. The
   file's name is compared too, as a file system may ignore case. *)
ownReferencePageQ[name_String] := StringQ[$docSourceDir] && $docPaclet =!= "" && AnyTrue[
    Select[docTreeFiles[name, referenceSourceDirectory[$docSourceDir]], FileBaseName[#] === name &],
    Lookup[First @ extractFrontmatter[Import[#, "Text", CharacterEncoding -> "UTF-8"]], "Paclet", ""] === $docPaclet &]

referenceSourceDirectory[dir_String] := SelectFirst[
    Flatten @ Map[
        Function[d, FileNameJoin[{d, #}] & /@ {"ReferencePages", "Symbols", "docs/en/ReferencePages", "docs/ReferencePages", "docs/Symbols"}],
        NestList[ParentDirectory, dir, 6]],
    DirectoryQ, None]

(* === links into the paclets a paclet depends on ===
   A name the documented paclet has no page for links to the paclet that has one, among the paclets
   the page depends on: the ones its paclet's PacletInfo names under "Dependencies", for the paclet a
   kernel finds, then the paclets of its "ContextPath" contexts that a kernel finds. Each is a
   {paclet name, primary context} pair. A symbol belongs to a paclet whose documentation has its
   reference page, or, where the paclet's pages are not to be found, whose context defines it; a guide or a tech note to a paclet whose
   documentation has its page, built (Documentation/English) or as a markdown source in a docs
   tree beside the paclet. *)
$docDependencies = {}

docDependencies[meta_] := With[{own = Lookup[meta, "Paclet", ""]},
    DeleteCases[
        DeleteDuplicatesBy[
            Join[dependencyPair /@ declaredDependencies[own], contextPathPair /@ asList[Lookup[meta, "ContextPath", {}]]],
            Replace[{{n_, _} :> n, _ -> None}]],
        None | {own, _}]]

declaredDependencies[""] := {}
declaredDependencies[paclet_String] := Replace[First[PacletFind[paclet], None], {
    p_PacletObject :> Cases[Replace[p["Dependencies"], Except[_List] -> {}], (n_String -> _) | n_String | KeyValuePattern["Name" -> n_String] :> n],
    _ -> {}}]

dependencyPair[name_String] := {name, Replace[First[PacletFind[name], None], {
    p_PacletObject :> Replace[p["PrimaryContext"], Except[_String?(StringEndsQ["`"])] :> nameContext[name]],
    _ :> nameContext[name]}]}

nameContext[name_String] := StringReplace[name, "/" -> "`"] <> "`"

contextPathPair[context_String] /; ! MemberQ[{"Global`", "System`", ""}, context] :=
    With[{name = StringReplace[StringTrim[context, "`"], "`" -> "/"]}, If[PacletFind[name] =!= {}, {name, context}, None]]
contextPathPair[_] := None

(* the dependency {paclet, context} that has a page of the kind for the name, or None *)
dependencyOf[name_String, kind_String] := SelectFirst[$docDependencies, dependencyHasQ[#, name, kind] &, None]

(* a symbol of a dependency whose reference pages are known has a link only if one of them is its:
   a name the dependency defines without documenting it has no page to lead to *)
dependencyHasQ[{paclet_, context_}, name_, "ref"] := With[{refs = Lookup[dependencyPages[paclet], "ref", {}]},
    If[refs === {}, symbolInContextQ[name, context], MemberQ[refs, name]]]
dependencyHasQ[{paclet_, _}, name_, kind_] := dependencyPageQ[paclet, kind, name]

dependencyPageQ[paclet_String, kind_String, name_String] := MemberQ[Lookup[dependencyPages[paclet], kind, {}], name]

(* a dependency's page names by kind, read once from its directory *)
dependencyPages[paclet_String] := dependencyPages[paclet] = Replace[First[PacletFind[paclet], None], {
    p_PacletObject :> With[{dir = p["Location"]}, Merge[{builtPages[dir], sourcePages[dir]}, Union @@ # &]],
    _ -> <||>}]

$pageKinds = {"ref" -> "ReferencePages", "guide" -> "Guides", "tutorial" -> "Tutorials"};

builtPages[dir_String] := With[{english = FileNameJoin[{dir, "Documentation", "English"}]},
    Association @ Map[
        First[#] -> FileBaseName /@ FileNames["*.nb", FileNameJoin[{english, Last[#]}], Infinity] &,
        $pageKinds]]

(* the markdown sources of a docs tree beside the paclet, docs/en/ReferencePages, docs/en/Guides
   and docs/en/Tutorials, in the paclet's directory or the one above it *)
sourcePages[dir_String] := With[{
    docs = SelectFirst[FileNameJoin[{#, "docs", "en"}] & /@ {dir, ParentDirectory[dir]}, DirectoryQ, None]},
    If[ docs === None, <||>,
        Association @ Map[
            First[#] -> FileBaseName /@ FileNames["*.md", FileNameJoin[{docs, Last[#]}], Infinity] &,
            $pageKinds]]]

(* whether the documented paclet has a page of the kind for the name: a guide or tech note source
   in the docs tree of this document's source; a source read from elsewhere is taken to have it *)
ownPageQ[name_String, kind_String] := ! StringQ[$docSourceDir] || With[{dir = docPageDirectory[$docSourceDir, kind]},
    dir === None || FileNames[name <> ".md", dir, Infinity] =!= {}]

(* drop every ButtonBox link wrapper, keeping its content. ParseTextTemplate
   eagerly links any System symbol it recognizes (Notebook, ResourceFunction,
   ...), which renders as ugly inline links - especially a whole expression like
   ResourceFunction["..."]. We strip those so a usage signature reads as code. *)
stripLinks[boxes_] := boxes //. ButtonBox[content_, ___] :> content

(* prose inline `code` is just an InlineFormula cell - no auto-linking, even
   when the body is a known symbol name. Linking is opt-in via the explicit
   "[`Name`]()" / "[Name]()" form (handled by linkInferred) so that a name
   that collides with a WL symbol but means something else in context (a TeX
   environment named "Cases", an English word "Range", a variable "x") is
   not turned into a ref-page link the author did not ask for.

   A path / URL / filename must be a *string-content* InlineCode cell, NOT
   BoxData: the front end re-parses a bare string inside BoxData when it
   renders the notebook, tokenising the path's / . ~ back into WL operators
   (`config . json`) - even though the stored box was a plain string. A
   string-content Cell renders the characters verbatim and never reparses.
   (Real WL code is unaffected: inputBoxes returns proper boxes for it, not a
   bare string, so the FE has nothing to reparse.) *)
codeToInline[code_String] /; verbatimInlineQ[StringTrim[code]] :=
    Cell[StringTrim[code], "InlineCode"]
codeToInline[code_String] /; functionResourceTemplateQ[] && templateInputQ[code] :=
    Cell[BoxData[templateInputBoxes[code]], "InlineFormula", FontFamily -> "Source Sans Pro"]
codeToInline[code_String] := Cell[BoxData[inputBoxes[code]], "InlineFormula", FontSize -> $inlineFontSize]

(* In a Function Repository definition notebook a code span is what the toolbar's Template
   Input button makes of the same text (DefinitionNotebookClient`StringTemplateInput, the
   function behind the button), the formatting the repository's reviewers ask for: no
   whitespace tokens (";//Memoize"), each lowercase identifier a TI template argument, a
   documented symbol a link and the resource's own name plain, in an InlineFormula cell set
   in the toolbar's Source Sans Pro. *)
functionResourceTemplateQ[] := MemberQ[{"FunctionResource", "FunctionResourceReview"}, $docTemplate]
(* Template Input is for Wolfram Language code: a blank span, and a span of markdown or
   YAML syntax ("#| eval: false", "key: value", "---", "[!REVIEW]"), keeps the literal
   boxes any template gives it. String literals are set aside before the check. *)
templateInputQ[code_String] := With[{bare = StringDelete[code, "\"" ~~ Shortest[___] ~~ "\""]},
    StringTrim[code] =!= "" &&
    StringFreeQ[bare, "#|" | "##" | "---" | "[!" | "<!" | "`" | (WordCharacter ~~ ": ")] &&
        ! StringStartsQ[StringTrim[bare], "# " | "> "]]
(* boxes that still hold one of the client's own symbols are an unevaluated internal
   (StringTemplateInput[""] returns its private postProcessTemplate[]), never content *)
templateInputBoxes[code_String] := Module[{boxes},
    Needs["DefinitionNotebookClient`"];
    boxes = UsingFrontEnd @ DefinitionNotebookClient`StringTemplateInput[StringTrim[code], $docName];
    If[FreeQ[boxes, $Failed | s_Symbol /; StringStartsQ[Context[s], "DefinitionNotebookClient`"]], boxes, inputBoxes[code]]
]

(* a variable in prose, "*f*" - one identifier, which Template Input would italicise - is
   the same TI InlineFormula cell in a Function Repository notebook, not italic text *)
templateArgumentQ[s_String] := StringMatchQ[s, RegularExpression["[a-z\\x{3b1}-\\x{3c9}][A-Za-z0-9]*"]]

(* double-backtick ``code`` -> the palette's "Code (Inline)": a literal,
   non-linkified monospace span (InlineCode), unlike Template Input. *)
(* a double-backtick verbatim span. CommonMark keeps the spaces just inside the
   backticks (`` `x` `` -> " `x` "), but those padding spaces trip the notebook
   analysis "extra whitespace" check, so trim them. *)
literalCodeInline[code_String] := Cell[BoxData[StyleBox[StringTrim[code], "InlineCode"]], "InlineCode"]

(* inline emphasis -> styled text runs. Bold is FontWeight, strikethrough a
   FontVariation; italic keeps the "TI" (text-italic) style usage descriptions
   already mark arguments with. The styled content is a plain string (not re-parsed),
   so a single emphasis level is supported, which covers ordinary prose. *)
(* Wrap a single inlineTextData element (a string, StyleBox, InlineFormula
   Cell, ButtonBox, ...) with one more layer of styling, merging into any
   existing StyleBox / Cell options so a nested "**$x$**" produces an
   InlineFormula whose own option list carries the bold attribute rather
   than a hopeless StyleBox-of-Cell. Hyperlinks pass through unchanged -
   inheriting a parent bold would clobber the link's own styling. *)
wrapStyle[s_String, opts_List] := StyleBox[s, Sequence @@ opts]
wrapStyle[StyleBox[c_, existing___], opts_List] := StyleBox[c, existing, Sequence @@ opts]
wrapStyle[Cell[content_, style_String, cellOpts___], opts_List] :=
    Cell[content, style, cellOpts, Sequence @@ opts]
wrapStyle[ButtonBox[args___], _] := ButtonBox[args]
wrapStyle[other_, _] := other

(* Bold / italic / strike runs that may carry other inline markup ("**$x$**",
   "***`code`***", "~~bold $y$~~", ...) recursively re-enter inlineTextData
   on the inner text so any math / code / link spans are processed first;
   the formatting is then distributed across each resulting element via
   wrapStyle. Returning a Sequence keeps the surrounding StringSplit's
   result list flat. *)
(* the recursive emphasis call goes through inlineTextDataCore so the outer
   inlineTextData's link-box stash (Block-dynamic $inlineLinkBoxes) is
   visible - otherwise nested **[a](u)** would lose the pre-extracted link
   when the bold rule recurses. *)
emWith[s_String, opts_List] := Sequence @@ Map[wrapStyle[#, opts] &, inlineTextDataCore[s]]

emBoldBox[s_String] := emWith[s, {FontWeight -> "Bold"}]
emItalicBox[s_String] /; functionResourceTemplateQ[] && templateArgumentQ[s] :=
    Cell[BoxData[StyleBox[s, "TI"]], "InlineFormula", FontFamily -> "Source Sans Pro"]
emItalicBox[s_String] := emWith[s, {"TI"}]
emBoldItalicBox[s_String] := emWith[s, {"TI", FontWeight -> "Bold"}]
emStrikeBox[s_String] := emWith[s, {FontVariations -> {"StrikeThrough" -> True}}]

(* A heading's text can carry the same inline markup prose does - backticks,
   bold, italic, math, links. Run it through inlineTextData and wrap the
   result as TextData so a "## A `foo` heading" or "## Bold **$x$**" renders
   the code span / bold math correctly. If the result is a single plain
   string, keep it bare - the simple "## Plain heading" stays Cell["Plain
   heading", "Section"] and Symbol-page tooling expecting a string content
   keeps working. *)
headingText[text_String] := Block[{td = inlineTextData[text]},
    If[Length[td] == 1 && StringQ[td[[1]]], td[[1]], TextData[td]]
]

(* Pandoc / GFM markdown subscript "x~n~" and superscript "x^n^". The script is
   rendered as a one-character formula cell (SubscriptBox / SuperscriptBox with an
   empty base), which sits inline at the right baseline in TextData. *)
proseSubBox[s_String] := Cell[BoxData[SubscriptBox["", s]], "InlineFormula"]
proseSupBox[s_String] := Cell[BoxData[SuperscriptBox["", s]], "InlineFormula"]

(* underscore emphasis (_em_, __strong__), applied to a plain prose run *after* the
   main split has pulled out code / links / math. CommonMark only treats underscores
   as emphasis at word boundaries, so a snake_case identifier in prose is left alone;
   enforce that with lookarounds, then split on private-use sentinels (the regex
   replacement string cannot itself build boxes). *)
underscoreEm[s_String] := If[! StringContainsQ[s, "_"], {s},
    StringSplit[
        StringReplace[s, {
            RegularExpression["(?<![A-Za-z0-9_])__(\\S|\\S.*?\\S)__(?![A-Za-z0-9_])"] -> "\:f8f1$1\:f8f2",
            RegularExpression["(?<![A-Za-z0-9_])_(\\S|\\S.*?\\S)_(?![A-Za-z0-9_])"] -> "\:f8f3$1\:f8f4"
        }],
        {
            "\:f8f1" ~~ c : Shortest[__] ~~ "\:f8f2" :> emBoldBox[c],
            "\:f8f3" ~~ c : Shortest[__] ~~ "\:f8f4" :> emItalicBox[c]
        }
    ]
]

(* an inline image ![alt](src): embed the imported graphic, or, when it cannot be
   loaded (e.g. a path relative to a base this context does not have), fall back to a
   plain link so the text is never left with a stray "!" the way an unhandled image
   span would be. *)
inlineImage[alt_String, src_String] := Block[{img = If[dataURIQ[src], importDataURI[src], Quiet @ Import[src]]},
    If[ MatchQ[img, _Image | _Graphics | _Legended | _Graphics3D],
        Cell[BoxData @ ToBoxes[img], "InlineFormula"],
        textDataLinkBox @ linkButton[If[StringTrim[alt] === "", src, alt], src]
    ]
]

(* $math$ -> inline math; $$math$$ -> centered display math. The content is TeX
   (LaTeX math notation). The Wolfram`Parser`LaTeX` paclet (when installed)
   is preferred - its LaTeXMathParse handles \mathbb / \frac / big operators
   / Greek / named symbols properly. Fall back to ImportString[..., "TeX"]
   (the built-in importer that drops styling) when the paclet isn't
   available, and to a Wolfram-expression parse if that also fails. *)

(* Restyle LaTeXMathParse output to $mathFontFamily by delegating to the parser
   paclet's LaTeXMathStyle - it remaps italic letters to their math-italic
   codepoints for an OpenType math font, pulls \mathbb into MSBM10, and wraps in
   the family.  Resolved at runtime by full name (so load order doesn't capture
   the wrong symbol) and guarded on it existing, so MTN still works - unstyled -
   when the parser isn't available (e.g. the ImportString fallback path). *)
applyMathFont[boxes_] := Which[
    (* None / "" / Automatic all keep the FE-native math font - the "TI" math-italic
       style LaTeXMathParse already emits, which is correctly sized relative to body
       text and identical on every machine (issue #45). A named family is the
       explicit Computer-Modern / LaTeX opt-in. *)
    boxes === $Failed || MatchQ[$mathFontFamily, None | "" | Automatic], boxes,
    Names["Wolfram`Parser`LaTeXMathStyle"] === {}, boxes,
    True, Symbol["Wolfram`Parser`LaTeXMathStyle"][boxes, $mathFontFamily]
]

(* Promote a balanced bracketing-bar pair to the front end's Abs / Norm TemplateBox
   (clean non-extensible bars), instead of the raw \[LeftBracketingBar]..
   \[RightBracketingBar] glyphs the parser emits for a bare |x| - which the FE
   auto-sizes into stretched, seamed bars (issue #46, follow-up to #33/#28). Only the
   explicit \lvert / \lVert macros were promoted before (they carry SpanMaxSize -> 1);
   a bare | arrives as a bare glyph, or SpanMinSize -> r when sized to a tall
   argument, so accept all three wrapper forms. Safe because only a genuine modulus
   yields a balanced open(U+F603)+close(U+F604) pair - a conditional P(a|b) is an
   ASCII "|", a bra/ket bar is absorbed into a Ket / Bra / BraKet template (bare
   forms by the parser, \left..\right forms by the ket / bra rules below, tried
   first) - so keying on the pair catches exactly the moduli. *)
$openBar   = "\[LeftBracketingBar]"        | StyleBox["\[LeftBracketingBar]", ___]
$closeBar  = "\[RightBracketingBar]"       | StyleBox["\[RightBracketingBar]", ___]
$openDBar  = "\[LeftDoubleBracketingBar]"  | StyleBox["\[LeftDoubleBracketingBar]", ___]
$closeDBar = "\[RightDoubleBracketingBar]" | StyleBox["\[RightDoubleBracketingBar]", ___]
(* A ket / bra spelled with explicit sizing delimiters (\left|..\right\rangle,
   \left\langle..\right|) parses as a MISMATCHED pair: an extensible bracketing bar
   against an angle bracket, folded into no template. The bracketing bar is built
   from pieces past one line height (mid-height seam), so the pair is promoted to
   the same Ket / Bra TemplateBox the bare |..\rangle form gets. The pairing is
   unambiguous: a modulus is a matched bar pair and a conditional bar is ASCII "|",
   so a bracketing bar closed by an angle bracket (or the mirror) occurs only in a
   ket / bra. *)
$braOpen  = "\[LeftAngleBracket]"  | StyleBox["\[LeftAngleBracket]", ___]
$ketClose = "\[RightAngleBracket]" | StyleBox["\[RightAngleBracket]", ___]
$barSpacer = " " | "\[ThinSpace]" | "\[VeryThinSpace]" | "\[MediumSpace]" | "\[NegativeThinSpace]" | "\[NegativeVeryThinSpace]" | FromCharacterCode[16^^200A]
barContent[parts_List] := With[{c = DeleteCases[parts, $barSpacer]},
    Which[c === {}, "", Length[c] === 1, First[c], True, RowBox[c]]]

(* A norm whose bars never became the PUA bracketing pair - a bare \[DoubleVerticalBar]
   (U+2225, which is ALSO how \parallel is spelled) or a SpanMaxSize -> 1 pinned bar - slips
   past the pair rules below, so around a TALL argument (a ket taller than a text line) the
   relational glyph cannot stretch and renders as two one-line ticks (issue #64). Several TeX
   spellings converge on this shape (\|...\| has no matchfix production; a bare-bar ket poisons
   the \lVert..\rVert matchfix). Promote such a pair to Norm as well - barsToGrid then
   draws it as a full-height column rule and NotebookToMarkdown round-trips it to \lVert. Bare
   U+2225 is ambiguous (\parallel vs norm), so two guards carry the distinction: the bars are
   the SAME glyph (matched by one pattern), and the pair is not flanked by an operand on BOTH
   outer sides - a chain of relations a || x || c has an operand on each side, whereas a norm
   starts or ends its row, follows an operator or a bracket, or has a factor on one side only.
   A scalar's norm is promoted as a tall one is: a bare pair is drawn as two relations. *)
$bareDBar = "\[DoubleVerticalBar]" | StyleBox["\[DoubleVerticalBar]", ___]
operandBoxQ[b_] := MatchQ[b, _TemplateBox | _RowBox | _SqrtBox | _FractionBox | _RadicalBox |
        SuperscriptBox[__] | SubscriptBox[__] | SubsuperscriptBox[__] | UnderoverscriptBox[__] |
        OverscriptBox[__] | UnderscriptBox[__]] ||
    (StringQ[b] && StringMatchQ[b, (LetterCharacter | DigitCharacter) ..]) ||
    MatchQ[b, StyleBox[s_String /; StringMatchQ[s, (LetterCharacter | DigitCharacter) ..], ___]]
normPairUnflankedQ[pre_List, post_List] := With[
    {p = DeleteCases[pre, $barSpacer], q = DeleteCases[post, $barSpacer]},
    (p === {} || ! operandBoxQ[Last[p]]) || (q === {} || ! operandBoxQ[First[q]])
]
templatizeBars[boxes_] := boxes //. {
    RowBox[{pre___, $bareDBar, mid : Except[$bareDBar] .., $bareDBar, post___}] /;
        normPairUnflankedQ[{pre}, {post}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Norm"], post}],
    (* \|...\|^2 hangs the script on the closing bar glyph itself (\| is a bare
       atom, so no matchfix span exists to carry the script); the script is lifted
       onto the promoted Norm. Same tall / unflanked guards as the bare pair. *)
    RowBox[{pre___, $bareDBar, mid : Except[$bareDBar] ..,
            (h : SuperscriptBox | SubscriptBox)[$bareDBar, s_], post___}] /;
        normPairUnflankedQ[{pre}, {post}] :>
        RowBox[{pre, h[TemplateBox[{barContent[{mid}]}, "Norm"], s], post}],
    RowBox[{pre___, $openDBar, mid : Except[$openDBar | $closeDBar] .., $closeDBar, post___}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Norm"], post}],
    (* Tried before the Abs rule: in an outer product |a><b| a ket and a spurious
       modulus spanning the angle brackets both match at the opening bar, and the
       first rule in the list wins. *)
    RowBox[{pre___, $openBar, mid : Except[$openBar | $closeBar | $braOpen | $ketClose] ..,
            $ketClose, post___}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Ket"], post}],
    (* Two bras in one row with no other bar between them (\langle1|\otimes\langle0|): the
       parser pairs their two closing bars as a modulus, so the first bra ends in an OPENING
       bracketing bar. An opening bar whose next bar or angle is another \langle closes the
       first bra; the second keeps its closing bar for the rule below. A modulus has no
       \langle before its closing bar, so none is read as a bra (issue #119). *)
    RowBox[{pre___, $braOpen, mid : Except[$openBar | $closeBar | $braOpen | $ketClose] ..,
            $openBar, gap : Except[$openBar | $closeBar | $braOpen | $ketClose] ...,
            next : $braOpen, post___}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Bra"], gap, next, post}],
    RowBox[{pre___, $braOpen, mid : Except[$openBar | $closeBar | $braOpen | $ketClose] ..,
            $closeBar, post___}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Bra"], post}],
    RowBox[{pre___, $openBar, mid : Except[$openBar | $closeBar] .., $closeBar, post___}] :>
        RowBox[{pre, TemplateBox[{barContent[{mid}]}, "Abs"], post}]
}


(* A modulus / norm is drawn as a GridBox column rule, not the Abs / Norm
   TemplateBox. That template draws EXTENSIBLE bars: stretched past ~one line height
   the FE assembles the glyph from pieces, so it renders with a mid-height seam plus
   the delimiter's terminal feet, which |\psi(x)|^2, |\frac{a}{b}| and a braket all
   reach. A divider is a plain solid rule spanning exactly the cell (content) height
   rather than a glyph, so it cannot be built up and it tracks the argument at every
   height, with no scale to tune. Runs OUTSIDE templatizeBars' //. - a GridBox is not
   a bracketing bar, so it is never re-promoted. *)
$absGridDividers = {"Columns" -> {True, True}, "Rows" -> {}}
absGrid[arg_] := GridBox[{{arg}}, GridBoxDividers -> $absGridDividers,
    GridBoxSpacings -> {"Columns" -> {{0.15}}}]
normGrid[arg_] := GridBox[{{absGrid[arg]}}, GridBoxDividers -> $absGridDividers,
    GridBoxSpacings -> {"Columns" -> {{0.22}}}]
barsToGrid[boxes_] := boxes //. {
    TemplateBox[{arg_}, "Abs"] :> absGrid[arg],
    TemplateBox[{arg_}, "Norm"] :> normGrid[arg]
}

texBoxes[math_String] :=
    Block[{r = wolframParserTeX[math]},
        barsToGrid @ applyMathFont @ templatizeBars @ If[ r =!= $Failed, r, texBoxesViaImport[math] ]
    ]

(* Detection and call both resolve the parser at *runtime* by its full name.
   Two traps this avoids: (1) LaTeXMathParse has only DownValues, so the obvious
   ValueQ[LaTeXMathParse] gate is always False and would reject a perfectly loaded
   parser; (2) an unqualified `LaTeXMathParse` token is captured to whatever
   context is active when this file is read - if the paclet loads later, that
   token names a different (empty) symbol. Symbol["Wolfram`Parser`LaTeXMathParse"]
   always names the real one once the context exists. Success is judged by the
   result being box-like; a parse failure returns ParseError[...]/$Failed, which
   falls through to the ImportString path. *)
wolframParserTeX[math_String] :=
    (* The gate is the parser's DEFINITIONS, not its name. The symbol exists on any kernel
       that has merely mentioned it - a caller probing readiness with a literal
       Wolfram`Parser`LaTeXMathParse creates it, empty - and on such a kernel the call
       below returns unevaluated, which is neither $Failed nor a ParseError: it was accepted
       as boxes and shipped, and the front end showed every formula as an unknown box named
       Wolfram`Parser`LaTeXMathParse (PureMath CI, 2026-09-12, 2954 pages). *)
    If[ ! parserLoadedQ[],
        $Failed,
        Module[{r, f = Symbol["Wolfram`Parser`LaTeXMathParse"]},
            r = Quiet @ Check[f[math], $Failed];
            (* Accept whatever boxes the parser returns; reject its known failure shapes,
               and an unevaluated call (head still the parser itself) as one more of them.
               Head is matched by short name so a ParseError from the paclet's own context
               still trips it regardless of how this file captured the bare symbol. *)
            If[ MatchQ[r, $Failed | _Failure] || Head[r] === f || SymbolName[Head[r]] === "ParseError" || ! FreeQ[r, $Failed],
                $Failed,
                r
            ]
        ]
    ]

(* last-resort TeX import (the WolframParser path having failed or being
   absent). ImportString[..., "TeX"] understands no spacing / sizing
   typography, so strip the tokens that would otherwise leak as literal
   text before importing (issue #25): \! negative thin space, the empty
   \left. / \right. delimiters, and the sized-delimiter prefixes
   \big / \Big / \bigg / \Bigg (+ l/r/m variants) - with a word-boundary
   guard so \bigcup / \bigcap / \Bigl-less commands survive. *)
texImportStrip[math_String] := StringReplace[math, {
    "\\!" -> "",
    "\\left." -> "", "\\right." -> "",
    (* the built-in TeX importer maps \hbar to an empty box (it vanishes); \hslash
       imports to the same U+210F glyph (\[HBar]) the primary parser emits and that
       NotebookToMarkdown maps back to \hbar, so swap it in on this fallback (issue #61) *)
    RegularExpression["\\\\hbar(?![a-zA-Z])"] -> "\\hslash",
    RegularExpression["\\\\(?:B|b)igg?[lrm]?(?![a-zA-Z])"] -> ""
}]
(* whether this Wolfram has the TeX importer the fallback uses: a build without its
   LaTeXFileTools package leaves ImportString[..., "TeX"] unevaluated *)
texImportAvailableQ[] := texImportAvailableQ[] = StringQ[FindFile["LaTeXFileTools`"]]
texBoxesViaImport[math_String] /; ! texImportAvailableQ[] := $Failed
texBoxesViaImport[math_String] :=
    Block[{nb = Quiet @ ImportString["$" <> texImportStrip[math] <> "$", "TeX"]},
        If[ MatchQ[nb, _Notebook],
            FirstCase[nb, Cell[BoxData[b_], ___] :> b, $Failed, Infinity],
            $Failed
        ]
    ]

(* InlineFormula in Default.nb resolves to 1.05*Inherited, which lands inline
   math AND inline code about 1.1x the surrounding Text height (issues #29, #30).
   Pin a relative factor that cancels the inline magnification while tracking
   whatever the host Text style resolves to (so it is not tied to an absolute
   point size); it scales the cell uniformly, keeping sub/superscripts and
   templates in proportion. Display math (mathBlockCell -> DisplayFormula) keeps
   its own prominent size. *)
$inlineFontSize = 0.9 Inherited

(* A bare big operator (indefinite \int, or a limit-less \sum / \prod) comes back
   from LaTeXMathParse as StyleBox[op, FontSize -> 1.7 Inherited] - the lone glyph
   blown up to read as a tall sign, which towers over a short integrand and stretches
   the inline line (issue #47). Dampen it: a restrained inline size, a larger display
   size. Key on the GLYPH, not the factor - sized delimiters (\Big(, \Bigg[) also
   arrive as StyleBox[char, FontSize -> r Inherited] with r up to 3.0 and must keep
   their size; the large-operator characters are disjoint from every delimiter. The
   "> 1.5" guard limits the rewrite to the enlargement, never a deliberately shrunk
   operator. Matched char-by-char so a multi-glyph \iint / \iiint run qualifies. *)
$bigOpGlyphs = {"\[Integral]", "\[ContourIntegral]", "\[DoubleContourIntegral]",
    "\[ClockwiseContourIntegral]", "\[CounterClockwiseContourIntegral]",
    "\[Sum]", "\[Product]", "\[Coproduct]"}
bigOpGlyphQ[s_String] := StringLength[s] > 0 && AllTrue[Characters[s], MemberQ[$bigOpGlyphs, #] &]
$bigOpInlineScale = 1.15
$bigOpDisplayScale = 1.4
dampenBigOps[boxes_, scale_] := boxes /.
    StyleBox[s_String, a___, FontSize -> (r_?NumericQ) Inherited, b___] /; bigOpGlyphQ[s] && r > 1.5 :>
        StyleBox[s, a, FontSize -> scale Inherited, b]

(* The cell a "$math$" span builds: an InlineFormula sized by $inlineFontSize - or,
   in a chapter, the BookToolsStyles stylesheet's own InlineMath style, which sizes
   inline math for the book and takes no size override (chapterNotebook sets it).
   Code spans and symbol links stay InlineFormula either way. *)
$inlineMathStyle = "InlineFormula"
inlineMathCell[boxes_] := If[ $inlineMathStyle === "InlineFormula",
    Cell[BoxData[boxes], "InlineFormula", FontSize -> $inlineFontSize],
    Cell[BoxData[boxes], $inlineMathStyle]
]
mathInline[math_String] := Block[{boxes = texBoxes[math]},
    inlineMathCell @ If[ boxes === $Failed,
        FormBox[inputBoxes[math], TraditionalForm],
        dampenBigOps[boxes, $bigOpInlineScale]
    ]
]

(* $$ ... $$ on its own line (or fenced across lines) -> a centered "DisplayFormula"
   cell. Stylesheets vary in whether DisplayFormula centers within the cell or
   left-indents it, so wrap the formula in a PaneBox that takes the full cell width
   and centers its content; that way the equation sits horizontally centered the way
   a markdown viewer renders display math, in any stylesheet. Every display site -
   this cell and the book's solved-example and proof formulas - builds through
   displayMathCell, so the parse, its TraditionalForm fallback and the display
   big-operator size are the same everywhere. *)
displayMathBoxes[math_String] :=
    dampenBigOps[Replace[texBoxes[math], $Failed -> FormBox[inputBoxes[math], TraditionalForm]], $bigOpDisplayScale]
displayMathCell[math_String, style_String] :=
    Cell[BoxData[PaneBox[displayMathBoxes[math], ImageSize -> Full, Alignment -> Center]], style]
mathBlockCell[math_String] := displayMathCell[math, "DisplayFormula"]

(* the web-deployed resource templates (Function / Paclet / Example / Data
   Repository, Prompt, Demonstration). Their notebooks keep the official resource
   stylesheet - which has NONE of the doc-center typed-link templates (PackageLink /
   RefLink, issue #20) - and their deployed page is plain web HTML where paclet:
   URIs don't resolve. So a symbol reference in one must be a plain Hyperlink to the
   public web URL, not the typed TemplateBox a built doc page (Symbol/Guide/TechNote)
   uses. Doc pages go through DocumentationBuild + the doc center, where both hold. *)
$resourceTemplates = {"FunctionResource", "FunctionResourceReview", "Paclet", "Example", "Data", "Prompt", "Demonstration"}
resourceTemplateQ[] := MemberQ[$resourceTemplates, $docTemplate]

(* markdown links: [text](paclet:Pub/Name/ref/Sym) -> a reference Link (palette
   "Custom URI"); [text](http...) -> a Hyperlink (palette "Link to URL"). The
   ButtonBox sits directly in the surrounding TextData (a text hyperlink), not
   wrapped in Cell[BoxData[...], "InlineFormula"] - the latter renders the link
   text in code/formula style instead of as an inline prose link.

   A `code`-wrapped label is the explicit "link this symbol" annotation: it renders
   the label in code/formula style as the link, i.e. a reference link the way
   See Also entries look. So [`WCAGContrastRatio`](paclet:.../ref/WCAGContrastRatio)
   is a code-styled symbol link, while [the docs](https://...) is a prose link. *)
linkButton[text_, url_String] := Which[
    (* a resource notebook's stylesheet has none of the doc-center typed-link
       TemplateBoxes (issue #20), so emit a plain reference-Link ButtonBox instead -
       keeping the paclet: target, which the cloud / CloudPublish resolves on the
       deployed page (and which the markdown twin rewrites to a web URL for GitHub) *)
    StringStartsQ[url, "paclet:"] && resourceTemplateQ[],
        ButtonBox[text, BaseStyle -> "Link", ButtonData -> url],
    StringStartsQ[url, "paclet:"],
        pacletLinkBox[text, url], (* issue #20 *)
    True,
        ButtonBox[text, BaseStyle -> "Hyperlink", ButtonData -> {URL[url], None}]
]

(* a linkButton result safe to splice into prose TextData: a bare TemplateBox
   (paclet link) is rejected by Export[..., "NB"] (issue #22, same failure
   class as the RelatedGuides / MoreAbout slot fixes), so wrap it in a
   BoxData InlineFormula cell when it lands in TextData. ButtonBox results
   (hyperlinks) are already TextData-safe and pass through unchanged. *)
textDataLinkBox[b_TemplateBox] := Cell[BoxData[b], "InlineFormula"]
textDataLinkBox[other_] := other

(* link text supports inline emphasis per CommonMark - "[*Title*](u)" should
   render as a link whose visible label is italic, not as a link displaying
   literal asterisks. Strip a single outer "*"/"**"/"***" wrapper and apply
   the corresponding style under the ButtonBox; mixed / nested cases fall
   through to the literal string form. (StringMatchQ would interpret a
   leading/trailing "*" pattern as a wildcard, so we use StringStartsQ /
   StringEndsQ - those treat strings as literals - and reject inner stars
   so "*foo* bar *baz*" does not get incorrectly stripped.) *)
strippedQ[text_String, marker_String] := With[{n = StringLength[marker]},
    StringLength[text] >= 2 n + 1
        && StringStartsQ[text, marker] && StringEndsQ[text, marker]
        && !StringContainsQ[StringTake[text, {n + 1, -n - 1}], "*"]
]
linkButtonStyled[text_String, url_String] := Which[
    strippedQ[text, "***"],
        linkButton[StyleBox[StringTake[text, {4, -4}], "TI", FontWeight -> "Bold"], url],
    strippedQ[text, "**"],
        linkButton[StyleBox[StringTake[text, {3, -3}], FontWeight -> "Bold"], url],
    strippedQ[text, "*"],
        linkButton[StyleBox[StringTake[text, {2, -2}], "TI"], url],
    True, linkButton[text, url]
]

backtickedQ[text_String] := StringMatchQ[text, "`" ~~ ___ ~~ "`"]

(* a bare label is treated as a symbol name when it looks like one - a leading
   letter or "$" followed by letters / digits / context marks. Only used for the
   empty-target inferred form [Name](), so non-symbol prose hyperlinks like
   "[click here]()" still go through unchanged. *)
symbolLikeQ[text_String] := StringMatchQ[text, (LetterCharacter | "$") ~~ (WordCharacter | "$" | "`") ...]

linkInline[text_String, url_String] := Which[
    (* an empty target - [Symbol]() (canonical) or the legacy [`Symbol`]() form -
       infers the reference. The backtick wrapping is purely decorative here, so
       both render identically; bare prose labels with an empty target are left
       as literal text. *)
    url === "" && backtickedQ[text], linkInferred[StringTake[text, {2, -2}]],
    url === "" && symbolLikeQ[text], linkInferred[text],
    url === "", unescapeMarkdownPunctuation[text],
    (* a `code`-wrapped label is a code-styled reference link; backslash escapes
       inside the backticks are literal, so the stripped content is used as-is. *)
    backtickedQ[text], Cell[BoxData @ linkButton[StringTake[text, {2, -2}], url], "InlineFormula"],
    (* a plain label is an ordinary prose hyperlink; markdown's \<punct> escapes
       in the label (e.g. "[Wolfram\`Parser\`](paclet:...)") unescape before the
       ButtonBox so the displayed text doesn't keep the literal backslashes.
       linkButtonStyled additionally honours a single layer of *...* / **...**
       emphasis around the label. *)
    True, textDataLinkBox @ linkButtonStyled[unescapeMarkdownPunctuation[text], url]
]

(* the ref-page URI a bare symbol name resolves to: a name in the documented
   paclet's context links to its paclet ref page, a System symbol to its system
   ref page; anything else does not resolve. *)
inferURL[name_String] := Block[{pkg = packagePath[$docPaclet, $docContext], dependency}, Which[
    symbolInDocQ[name] && pkg =!= "", "paclet:" <> pkg <> "/ref/" <> name, (* issue #23 *)
    symbolInDocQ[name], "paclet:ref/" <> name,
    (dependency = dependencyOf[name, "ref"]) =!= None, "paclet:" <> First[dependency] <> "/ref/" <> name,
    symbolInContextQ[name, "System`"], "paclet:ref/" <> name,
    True, None
]]

(* the public web URL a bare symbol name resolves to. Mirrors inferURL but for the
   GitHub-renderable twin: paclet symbols point at their PacletRepository page, System
   symbols at the Wolfram Language reference site. *)
inferWebURL[name_String] := Block[{dependency}, Which[
    symbolInDocQ[name] && $docPaclet =!= "",
        "https://resources.wolframcloud.com/PacletRepository/resources/" <> $docPaclet <> "/ref/" <> name,
    ! symbolInDocQ[name] && (dependency = dependencyOf[name, "ref"]) =!= None,
        "https://resources.wolframcloud.com/PacletRepository/resources/" <> First[dependency] <> "/ref/" <> name,
    symbolInContextQ[name, "System`"],
        "https://reference.wolfram.com/language/ref/" <> name <> ".html",
    True, None
]]

(* translate a "paclet:..." URI (the notebook's internal link target) to the public
   web URL of the same ref/guide/tutorial. Used when serialising the markdown twin
   so the rendered page has working links on GitHub. *)
pacletToWebURL[uri_String] := Block[{rest = StringTrim[uri], paclet, kind, name, parts},
    rest = StringDelete[rest, StartOfString ~~ "paclet:"];
    parts = StringSplit[rest, "/"];
    Which[
        Length[parts] === 2 && MemberQ[{"ref", "guide", "tutorial"}, parts[[1]]],
            "https://reference.wolfram.com/language/" <> parts[[1]] <> "/" <> parts[[2]] <> If[parts[[1]] === "ref", ".html", ""],
        Length[parts] >= 3 && MemberQ[{"ref", "guide", "tutorial"}, parts[[-2]]],
            paclet = StringRiffle[parts[[;; -3]], "/"];
            kind = parts[[-2]]; name = parts[[-1]];
            "https://resources.wolframcloud.com/PacletRepository/resources/" <> paclet <> "/" <> kind <> "/" <> name,
        True, "paclet:" <> rest
    ]
]

(* rewrite inferred and paclet-scheme links in a prose run to their public web URLs
   for the GitHub-renderable twin. The notebook keeps the paclet: targets unchanged
   (linkInferred / linkInline). Three forms get expanded:
     [`Symbol`]            (bare inferred)         -> [`Symbol`](https://...)
     [`Symbol`]()          (explicit empty)        -> [`Symbol`](https://...)
     [label](paclet:...)   (explicit paclet URI)   -> [label](https://...)
   Unresolvable symbols (not in $docContext or System`) and non-paclet URLs are left
   alone, so a stray "[`SomeRandomThing`]" passes through unchanged. *)
resolveWebRefs[text_String] := Block[{s = text, resolveLink},
    (* step 1: normalise the legacy [`X`] without parens to [`X`]() so the inferred
       URL resolves uniformly with the canonical [`X`]() / [X]() forms. *)
    s = StringReplace[s, RegularExpression["\\[`([^`\\n]+)`\\](?!\\()"] -> "[`$1`]()"];
    (* step 2: rewrite every inferred link [label](url) where label is either bare
       (the canonical form) or backtick-wrapped (the legacy form). For an empty url
       look up the web URL from the bare symbol name; for "paclet:..." translate to
       the public web URL. *)
    resolveLink[sym_, url_] := Which[
        StringStartsQ[url, "paclet:"], pacletToWebURL[url],
        url === "", With[{w = inferWebURL[sym]}, If[w === None, "", w]],
        True, url
    ];
    s = StringReplace[s, {
        "[`" ~~ sym : Shortest[Except["`" | "\n"] ..] ~~ "`](" ~~ url : Shortest[Except[")"] ...] ~~ ")" :>
            "[`" <> sym <> "`](" <> resolveLink[sym, url] <> ")",
        "[" ~~ sym : Shortest[Except["]" | "`" | "\n"] ..] ~~ "](" ~~ url : Shortest[Except[")"] ...] ~~ ")" :>
            "[" <> sym <> "](" <> resolveLink[sym, url] <> ")"
    }];
    s
]

(* an "empty" backtick link [`Name`] (brackets, no URL) is the convenient symbol
   annotation: infer the ref URL from the name and render a code-styled reference
   link, the way auto-linking used to. Linking only ever happens on backticked
   content - a bare [Name] is left as literal text. If the name does not resolve,
   fall back to plain inline code. *)
linkInferred[name_String] := Block[{url = inferURL[name]},
    If[url === None, codeToInline[name], Cell[BoxData @ symbolLinkBox[name, url], "InlineFormula"]]
]

(* a symbol's link, alone or as the head of a code span. In a resource notebook it is the plain
   reference-Link ButtonBox the Function/Paclet Repository templates use
   (FunctionResource`Information`insertButtonData) - BaseStyle "Link" + the paclet:ref target
   kept: a resource's page is made without the doc-center's PackageLink/RefLink templates
   (issue #20), and a link made with one is left out of it. *)
symbolLinkBox[name_String, url_String] := If[resourceTemplateQ[],
    ButtonBox[name, BaseStyle -> "Link", ButtonData -> url],
    pacletLinkBox[name, url]
]

(* CommonMark parses links before emphasis - in "*Continue [*Title*](url)*"
   the link binds tighter than the surrounding "*...*" italic, so the inner
   "*"s belong to the link text, not to the outer emphasis. A single-pass
   StringSplit with both italic and link in its alternative list does the
   wrong thing: italic at the leading "*" wins by leftmost position and
   eats forward past the link's "[", breaking the link into pieces.

   Fix: pre-extract every link / image to a sentinel placeholder before the
   emphasis split runs. The stash sits in Block-dynamic $inlineLinkBoxes so
   the recursive emWith re-entry from nested emphasis still resolves the
   parent's placeholders. The core split's sentinel rule splices each link
   box back at its original position. *)
$inlineLinkBoxes = {}

(* Decode HTML/XML character references in prose: numeric refs - decimal
   "&#9673;" and hex "&#x25C9;" - become the literal Unicode glyph; a small set
   of named entities is mapped too (an unrecognised "&word;" is left untouched).
   Applied to plain-text runs (after span/emphasis splitting, so a decoded "<" or
   "_" from "&lt;" / "&#95;" can no longer spawn markup) and to <code> content. *)
$namedEntities = <|
    "amp" -> "&", "lt" -> "<", "gt" -> ">", "quot" -> "\"", "apos" -> "'",
    "nbsp" -> "\[NonBreakingSpace]", "ndash" -> "\[Dash]", "mdash" -> "\[LongDash]",
    "hellip" -> "\[Ellipsis]", "times" -> "\[Times]", "deg" -> "\[Degree]",
    "rarr" -> "\[RightArrow]", "larr" -> "\[LeftArrow]", "harr" -> "\[LeftRightArrow]"
|>;
decodeEntities[s_String] := StringReplace[s, {
    "&#x" ~~ h : (HexadecimalCharacter ..) ~~ ";" :> FromCharacterCode[FromDigits[h, 16]],
    "&#" ~~ d : (DigitCharacter ..) ~~ ";" :> FromCharacterCode[FromDigits[d, 10]],
    "&" ~~ name : (LetterCharacter ..) ~~ ";" :> Lookup[$namedEntities, name, "&" <> name <> ";"]
}]

inlineTextData[text_String] := Block[{$inlineLinkBoxes = {}}, inlineTextDataCore[text]]

stashInlineBox[box_] := (
    AppendTo[$inlineLinkBoxes, box];
    "\:f8f5" <> IntegerString[Length[$inlineLinkBoxes]] <> "\:f8f6"
)

inlineTextDataCore[text_String] := Module[{prep},
    prep = StringReplace[text, {
        (* literal-content spans first: their inner text is verbatim and
           must survive the backslash mask / link extraction below
           untouched (e.g. "<code>\[CircleTimes]</code>" - the named-char
           escape lives inside the code span and the mask rule below would
           otherwise eat the leading backslash). StringReplace picks the
           leftmost match position, so a "<code>...</code>" starting at an
           earlier offset wins over a backslash mask that would otherwise
           fire deeper inside the span. *)
        "<code>" ~~ inner : Shortest[__] ~~ "</code>" :> stashInlineBox[codeInlineCell[inner]],
        "``" ~~ c : Shortest[__] ~~ "``" :> stashInlineBox[literalCodeInline[c]],
        "`" ~~ c : Shortest[__] ~~ "`" :> stashInlineBox[codeToInline[c]],
        "$$" ~~ m : Shortest[Except["$"] ..] ~~ "$$" :> stashInlineBox[mathInline[m]],
        "$" ~~ m : Shortest[Except["$"] ..] ~~ "$" :> stashInlineBox[mathInline[m]],
        (* mask "\[" / "\!" so neither triggers the link / image patterns;
           any other "\X" escape passes through here and is handled by the
           normal punctuation-escape rule in the main split. *)
        "\\" ~~ c : ("[" | "!") :> "\:f8fb" <> c,
        (* image (leading "!") matched before link, same as the original
           single-pass order. *)
        "![" ~~ a : Shortest[Except["]"] ...] ~~ "](" ~~ u : Shortest[Except[")"] ..] ~~ ")" :> stashInlineBox[inlineImage[a, u]],
        (* allow an empty URL "[`Symbol`]()" - the pandoc / GitHub-renderable
           inferred form (an empty link is at least a recognisable link element in
           markdown viewers); linkInline routes it to linkInferred. The bare
           "[`Symbol`]" without parens is *not* auto-linked: that follows strict
           markdown semantics ("[X]" alone is literal bracketed text) and avoids
           surprising linkifying of expressions like "[`Import`]["doc.md"]" where
           the author wanted only inline code. *)
        RegularExpression[$linkLabelRegex <> "\\(([^)]*)\\)"] :> stashInlineBox[linkInline["$1", "$3"]]
    }];
    Replace[
        (* underscore emphasis runs last, on the plain-text runs the main split leaves
           behind, so its word-boundary check never sees code / link / math content. *)
        Replace[
            StringSplit[prep, {
                (* restore pre-extracted link / image / code / math boxes at
                   their original positions. Highest priority so emphasis
                   cannot reach across the placeholder. *)
                "\:f8f5" ~~ idx : DigitCharacter .. ~~ "\:f8f6" :> $inlineLinkBoxes[[FromDigits[idx]]],
                (* restore "\[" / "\!" mask as the literal char *)
                "\:f8fb" ~~ c : ("[" | "!") :> c,
                (* other backslash escapes (handled here, not in pre-extraction,
                   so they do not corrupt code / math content) *)
                "\\" ~~ c : PunctuationCharacter :> c,
                "~~" ~~ s : Shortest[__] ~~ "~~" :> emStrikeBox[s],
                (* portable subscript "H<sub>2</sub>O" and superscript "2<sup>10</sup>" -
                   HTML tags renderers agree on. The single-tilde / single-caret Pandoc
                   shorthands ("H~2~O", "2^10^") are accepted too; listed after "~~" so
                   strikethrough wins at a doubled-tilde position. *)
                "<sub>" ~~ s : Shortest[Except["<"] ..] ~~ "</sub>" :> proseSubBox[s],
                "<sup>" ~~ s : Shortest[Except["<"] ..] ~~ "</sup>" :> proseSupBox[s],
                "~" ~~ s : Shortest[Except["~"|" "] ..] ~~ "~" :> proseSubBox[s],
                "^" ~~ s : Shortest[Except["^"|" "] ..] ~~ "^" :> proseSupBox[s],
                "***" ~~ s : Shortest[__] ~~ "***" :> emBoldItalicBox[s],
                "**" ~~ s : Shortest[__] ~~ "**" :> emBoldBox[s],
                (* *word* -> italic: the StyleBox["TI"] form usage descriptions mark
                   arguments with (not a formula cell) *)
                Verbatim["*"] ~~ i : (Except["*"] ..) ~~ Verbatim["*"] :> emItalicBox[i]
            }],
            s_String :> Sequence @@ underscoreEm[s],
            {1}
        ],
        (* a literal "..." in prose should be the single ellipsis character (the
           notebook analysis flags three dots); only the plain-text runs are touched. *)
        s_String :> decodeEntities @ StringReplace[s, "..." -> "\[Ellipsis]"],
        {1}
    ]
]

(* a Symbol page's "## Usage" prose, rendered as one Usage cell with its inline
   formatting. Backticked spans inside a usage line are signatures and argument
   references, so route them through templateBox (which italicises args and turns
   "~i~" into a subscript) instead of the literal codeToInline used elsewhere. *)
usageCell[rawUsage_String] := Block[{
    codeToInline = Function[c, Cell[BoxData[stripLinks @ templateBox[c]], "InlineFormula"]]
},
    Cell[
        TextData @ Prepend[inlineTextData[StringTrim[rawUsage]], Cell["   ", "ModInfo"]],
        "Usage"
    ]
]

(* a GitHub-flavored pipe table -> the same GridBox the palette inserts via
   "Insert Custom Table" / "2 Column" / "3 Column": outer style
   NColumnTableMod, with each row prefixed by a fixed Cell["      ", "ModInfo"]
   placeholder (the narrow modification-indicator column, always whitespace -
   NOT a slot for col-1 content) and the N content cells styled TableText.
   The cell style supplies dividers / alignment / spacing, so no inline
   GridBox options are needed. ONLY emitted when the document is a paclet
   documentation page (Symbol / Guide / TechNote / Overview), where the
   stylesheet defines 2ColumnTableMod / 3ColumnTableMod / ModInfo / TableText.
   The resource definition-notebook stylesheets (FunctionResource / Paclet /
   Example / Data / Prompt / Demonstration / LLMTool) do NOT define those
   styles, and neither does Default.nb - rendering an *TableMod cell there
   leaks unstyled / wrong-looking tables. Those templates fall through to
   the generic GridBox path, which carries its whole look inline. *)
$tableModTemplates = {"Symbol", "Guide", "TechNote", "Overview", "Chapter", "BookChapter", "ComputationalEssay", "Essay",
    "Format", "ServiceConnection", "Device", "Interpreter", "Entity", "Character", "Message", "Program", "Workflow", "WorkflowGuide"}

tableModStyleFor[2] /; MemberQ[$tableModTemplates, $docTemplate] := "2ColumnTableMod"
tableModStyleFor[3] /; MemberQ[$tableModTemplates, $docTemplate] := "3ColumnTableMod"
tableModStyleFor[_] := None

modInfoPlaceholder = Cell["      ", "ModInfo"];

tableModRow[cells_List, ncol_Integer, opts___] := Prepend[
    Cell[TextData @ inlineTextData[#], "TableText", opts] & /@ PadRight[cells, ncol, ""],
    modInfoPlaceholder
]

(* Fallback for templates / widths the palette has no *TableMod style for.
   "TableNotes" is the table style the Function Repository / Paclet / Example
   definition-notebook docked cells insert, and exists in those stylesheets.
   The documentation stylesheets (Symbol / Guide / TechNote) and Default.nb
   do not define it, so a "TableNotes" cell renders unstyled / cramped there
   - switch to "Text" for those, which exists everywhere. *)
tableCellBox[text_String, opts___] := Cell[TextData @ inlineTextData[text], "TableText", opts]

tableGridRow[cells_List, ncol_Integer, opts___] :=
    tableCellBox[#, opts] & /@ PadRight[cells, ncol, ""]

$tableCellStyleFor := If[resourceTemplateQ[], "TableNotes", "Text"]

(* Scaled column widths for a table whose look no stylesheet supplies:
   fractions of the text width, so cell contents wrap and the whole table
   stays inside the page. A 2-column table splits evenly; a wider one gets
   a narrow first (spec) column and splits the rest evenly. *)
tableItemSize[ncol_Integer] := GridBoxItemSize -> {"Columns" -> Map[Scaled,
    Which[
        ncol <= 1, {0.9},
        ncol == 2, {0.45, 0.45},
        True, Prepend[ConstantArray[0.7 / (ncol - 1), ncol - 1], 0.2]
    ]]}

(* a pipe table renders as a *TableMod cell when the doc template's
   stylesheet defines them (paclet documentation pages, ncol = 2 or 3);
   otherwise (resource definition notebooks, the Default template, or wider
   tables) it falls through to a generic GridBox with inline options and
   the $tableCellStyleFor-picked outer cell style. A resource stylesheet
   styles its own TableNotes tables, so that path adds only row rules; the
   "Text" path has no stylesheet support at all, so it draws the full cell
   frame and sets Scaled column widths so cells wrap. *)
(* Markdown requires a header row, so a table with no real header - a documentation
   option / property table has none by convention, and NotebookToMarkdown writes
   "|   |   |" for such a grid - is authored with an empty one. An all-empty header
   row is dropped rather than drawn as a row of blank bold cells above the data. *)
tableHeaderRows[header_List, row_] := If[AllTrue[header, StringTrim[#] === "" &], {}, {row}]

tableCell[block_] := Block[{ncol = Length[block["Header"]], modStyle = tableModStyleFor[Length[block["Header"]]], rows},
    (* The resource toolbar's three-column table leaves the layout to TableNotes. *)
    Which[
        resourceTemplateQ[] && ncol === 3 && AllTrue[block["Header"], StringTrim[#] === "" &],
        Cell[BoxData[GridBox[tableGridRow[#, ncol] & /@ block["Rows"]]], "TableNotes"],
        modStyle =!= None,
        rows = Join[
            tableHeaderRows[block["Header"], tableModRow[block["Header"], ncol, FontWeight -> Bold]],
            tableModRow[#, ncol] & /@ block["Rows"]
        ];
        Cell[BoxData[GridBox[rows]], modStyle],
        True,
        rows = Join[
            tableHeaderRows[block["Header"], tableGridRow[block["Header"], ncol, FontWeight -> Bold]],
            tableGridRow[#, ncol] & /@ block["Rows"]
        ];
        Cell[BoxData[GridBox[rows,
            GridBoxAlignment -> {"Columns" -> {{Left}}, "Rows" -> {{Baseline}}},
            Sequence @@ If[resourceTemplateQ[],
                {GridBoxDividers -> {"Columns" -> {{None}}, "Rows" -> {{True}}}},
                {GridBoxDividers -> {"Columns" -> {{True}}, "Rows" -> {{True}}},
                 tableItemSize[ncol]}
            ],
            GridBoxSpacings -> {"Columns" -> {{1.5}}, "Rows" -> {{0.7}}}
        ]], $tableCellStyleFor]
    ]
]

(* an inlined markdown image (![alt](path "title")) -> an image cell. The title is
   a *raw cell style* override (a "Text" style cell will not render its graphic on
   the deployed cloud page, so the default is "Output", the style the evaluated
   example images use); a documentation image wants "ExampleImage". The special
   title "papertear" keeps the "Output" style and adds the front end's Paper Tear
   background. *)
imageCell[block_] := With[{title = StringTrim @ Lookup[block, "Effect", ""]},
    Which[
        ToLowerCase[title] === "papertear",
            Cell[BoxData[ToBoxes @ block["Image"]], "Output", BackgroundAppearance -> "PaperTear"],
        title =!= "",
            Cell[BoxData[ToBoxes @ block["Image"]], title],
        True,
            Cell[BoxData[ToBoxes @ block["Image"]], "Output"]
    ]
]

(* fill the visible Categorization section cells (Entity Type / Paclet Name /
   Context / URI) from the frontmatter, keyed by their CellLabel. *)
fillCategorization[nb_, type_String, meta_] := Block[{
    vals = <|
        "Entity Type" -> type,
        "Paclet Name" -> Lookup[meta, "Paclet", ""],
        "Context" -> Lookup[meta, "Context", ""],
        "URI" -> Lookup[meta, "URI", ""]
    |>,
    filled, hasURI
},
    filled = nb /. Cell[c_, "Categorization", o___] :> With[{lbl = CellLabel /. Flatten[{o}]},
        If[ KeyExistsQ[vals, lbl] && vals[lbl] =!= "",
            Cell[vals[lbl], "Categorization", o],
            Cell[c, "Categorization", o]
        ]
    ];
    (* the base templates have no URI row; append one to the section *)
    hasURI = ! FreeQ[filled, Cell[_, "Categorization", a___] /; (CellLabel /. Flatten[{a}]) === "URI"];
    If[ vals["URI"] =!= "" && ! hasURI,
        filled = filled /. Cell[CellGroupData[{sec : Cell[_, "CategorizationSection", ___], body___}, st_], go___] :>
            Cell[CellGroupData[{sec, body, Cell[vals["URI"], "Categorization", CellLabel -> "URI"]}, st], go]
    ];
    filled
]

(* doc templates evaluate each example unit independently - default
   CellContext to CellGroup so example state does not leak between units /
   sections; honor a frontmatter "CellContext" override (issue #19).
   Bare-symbol names "CellGroup" / "Notebook" / "InheritFromParent" map
   to the corresponding symbol; anything else passes through as a literal
   context string (e.g. `"Global`"`). *)
(* A reference page's examples are independent, so each cell group gets its own
   private context. A Tech Note / Tutorial is narrative instead: a symbol bound in one
   section is used in a later one, and MTN bakes those threaded results into the output
   cells, so stamping CellContext -> CellGroup would leave a reader re-evaluating a
   later section in a context that never saw the binding - the page's own displayed
   output and the reader's result would disagree. Those two types are absent here and
   keep the ambient context. *)
$docCellContextDefault = <|"Symbol" -> CellGroup, "Guide" -> CellGroup,
    (* the reference subtypes + workflow pages (setDocMetadata is keyed by the
       Categorization entity-type string, not the Template name) *)
    "Format" -> CellGroup, "Service Connection" -> CellGroup, "Device Connection" -> CellGroup,
    "Interpreter" -> CellGroup, "Entity" -> CellGroup, "Character Name" -> CellGroup,
    "Message" -> CellGroup, "Program" -> CellGroup, "Workflow" -> CellGroup, "Workflow Guide" -> CellGroup|>
parseCellContextValue[v_Symbol] := v
parseCellContextValue[s_String] := Switch[StringTrim[s],
    "CellGroup", CellGroup,
    "Notebook", Notebook,
    "InheritFromParent", InheritFromParent,
    _, StringTrim[s]
]
parseCellContextValue[other_] := other

(* the History cell's versions, from the NewIn, ModifiedIn and ObsoleteIn frontmatter keys, into
   the HistoryData cells every page template carries, tagged New, Modified and Obsolete; a key not
   given keeps the template's placeholder *)
$historyKeys = <|"New" -> "NewIn", "Modified" -> "ModifiedIn", "Obsolete" -> "ObsoleteIn"|>

fillHistory[cells_, meta_] := cells /. Cell[v_, "HistoryData", o___] :> Cell[
    Replace[Lookup[meta, Lookup[$historyKeys, historyTag[{o}], ""], None], {s_String /; StringTrim[s] =!= "" :> StringTrim[s], _ -> v}],
    "HistoryData", o]

historyTag[opts_List] := Replace[Lookup[Cases[opts, _Rule | _RuleDelayed], CellTags, None], {{t_String, ___} :> t, t_String :> t, _ -> ""}]

setDocMetadata[Notebook[cells_, o : OptionsPattern[]], meta_, type_String] := Block[{opts = Flatten[{o}], md, tr, cc},
    md = {
        "title" -> Lookup[meta, "Name", Lookup[meta, "Title", ""]],
        "context" -> Lookup[meta, "Context", ""],
        "keywords" -> asList @ Lookup[meta, "Keywords", {}],
        "summary" -> Lookup[meta, "Description", ""],
        "paclet" -> Lookup[meta, "Paclet", ""],
        "uri" -> Lookup[meta, "URI", ""],
        "type" -> type,
        "index" -> True,
        "language" -> "en"
    };
    tr = Lookup[opts, TaggingRules, {}];
    tr = If[ ListQ[tr], Append[DeleteCases[tr, "Metadata" -> _], "Metadata" -> md], {"Metadata" -> md} ];
    cc = If[ KeyExistsQ[meta, "CellContext"],
        parseCellContextValue[meta["CellContext"]],
        Lookup[$docCellContextDefault, type, Automatic]
    ];
    Notebook[fillHistory[cells, meta], TaggingRules -> tr,
        Sequence @@ If[cc === Automatic, {}, {CellContext -> cc}],
        Sequence @@ DeleteCases[opts, _[TaggingRules | CellContext, _]]
    ]
]

(* markdown example-taxonomy sections -> the symbol page's ExampleSection titles.
   The keys must cover every ExampleSection the Symbol template ships; a title
   missing here silently drops that section's authored content
   ("Requirements" is NOT an ExampleSection on the Symbol template - it only
   surfaces on FunctionResource / Paclet via examplesSlot / exampleNotebookSlot,
   which generate fresh Subsection cells per $exampleOrder entry.) *)
$extendedTitles = <|
    "scope" -> "Scope",
    "generalizations and extensions" -> "Generalizations & Extensions",
    "options" -> "Options",
    "applications" -> "Applications",
    "properties and relations" -> "Properties & Relations",
    "possible issues" -> "Possible Issues",
    "interactive examples" -> "Interactive Examples",
    "neat examples" -> "Neat Examples"
|>

extendedExampleCells[sectionBlocks_] := exampleContent[sectionBlocks, "ExampleText"]

(* populate the "More Examples" scaffold: each ExampleSection title is an
   InterpretationBox counter cell (it resets In[]/Out[] numbering). For sections
   we have content for, wrap the counter cell + content in an Open CellGroupData;
   sections absent from the markdown are kept heading-only (the counter cell in a
   Closed group) so every standard example section is present and in canonical
   template order, empty if absent - rather than dropped. The XXXX placeholders
   the template ships inside each section were already removed upstream (see the
   XXXX strip in symbolNotebook), so a kept-empty section is just its heading. *)
fillExtendedExamples[nb_, sections_] := Block[{content},
    content = Association @ Map[
        $extendedTitles[#] -> extendedExampleCells[sectionContent[sections, #]] &,
        Keys[$extendedTitles]
    ];
    content = Select[content, # =!= {} &];
    nb /. {
        Cell[CellGroupData[{cnt : Cell[BoxData[InterpretationBox[Cell[title_String, "ExampleSection", ___], _]], "ExampleSection", ___], ___}, _], ___] :>
            With[{c = Lookup[content, title, {}]},
                If[c === {}, Cell[CellGroupData[{cnt}, Closed]], Cell[CellGroupData[Prepend[c, cnt], Open]]]],
        cnt : Cell[BoxData[InterpretationBox[Cell[title_String, "ExampleSection", ___], _]], "ExampleSection", ___] :>
            With[{c = Lookup[content, title, {}]},
                If[c === {}, Cell[CellGroupData[{cnt}, Closed]], Cell[CellGroupData[Prepend[c, cnt], Open]]]]
    }
]

(* Wrap PrimaryExamplesSection + the basic examples into one CellGroupData, the
   shape a hand-authored / DocumentationBuild-ready ref page uses (every other
   top-level section is already a group; only PrimaryExamplesSection comes flat
   from the editing template). The More-Examples scaffold stays a sibling group,
   as in a real source page. Without this the build cannot tell where Basic
   Examples ends and scatters the trailing examples onto the next section. *)
sectionGroupQ[c_] := MatchQ[c, Cell[CellGroupData[{Cell[_, s_String /; StringEndsQ[s, "Section"], ___], ___}, _], ___]]
groupPrimaryExamples[Notebook[cells_List, o___]] := Notebook[groupPrimaryExamples[cells], o]
groupPrimaryExamples[cells_List] := Module[{i, j, nxt},
    i = FirstPosition[cells, Cell[_, "PrimaryExamplesSection", ___], Missing[], {1}];
    If[ MissingQ[i], Return[cells] ];
    i = First[i];
    If[ sectionGroupQ[cells[[i]]], Return[cells] ];   (* already grouped *)
    (* wrap up to just before the next top-level section group (the
       ExtendedExamplesSection / Metadata group), leaving it a sibling *)
    nxt = FirstPosition[Drop[cells, i], _?sectionGroupQ, Missing[], {1}];
    j = If[MissingQ[nxt], Length[cells], i + First[nxt] - 1];
    If[ j < i, Return[cells] ];
    Join[cells[[;; i - 1]], {Cell[CellGroupData[cells[[i ;; j]], Open]]}, cells[[j + 1 ;;]]]
]
groupPrimaryExamples[other_] := other

symbolNotebook[data_] := Block[{meta = data["meta"], sections = data["sections"], nb, name, usagePairs, notes, basicCells, raw},
    nb = docTemplate["FunctionBaseTemplateExt.nb"];
    name = Lookup[meta, "Name", ""];
    (* one Usage cell for the whole ## Usage section - the palette's Double
       Usage Line recipe (Cell[..., "Usage"] containing ModInfo + InlineFormula
       + text per usage line, all lines separated by "\n" inside the single
       cell). The Symbol template ships with a single Usage placeholder cell;
       replace it. Fall back to a whole-text usageCell when the prose does
       not parse into signature+description pairs (e.g. no recognisable head
       before the args). *)
    usagePairs = usageLines[sections];
    notes = Block[{$nestedBaseMargins = <|"Notes" -> $referenceNotesMargins|>}, detailsCells[sections, "NotesSubsection"]];
    nb = fillDocString[nb, "ObjectName", name];
    (* the front matter's Keywords fill the template's Keywords cells, which the documentation
       build reads a page's keywords from, for its metadata and the search index *)
    nb = fillDocList[nb, "Keywords", asList @ Lookup[meta, "Keywords", {}]];
    Which[
        usagePairs =!= {},
            nb = nb /. Cell[_, "Usage", ___] :> usageMultiCell[usagePairs],
        (raw = rawSectionText[sections, "usage"]) =!= "",
            nb = nb /. Cell[_, "Usage", ___] :> usageCell[raw]
    ];
    If[ notes =!= {},
        nb = nb /. Cell[_, "Notes", ___] :> Sequence @@ notes
    ];
    (* fill the ExampleInitialization cell with a Needs[] for every documented
       context (Context + ContextPath) so a reader can run the examples. The
       template's ExamplesInitializationSection is kept as-is - it is the standard
       Examples-Initialization section every built ref page has (e.g. LeanLink), and
       DocumentationBuild folds it into the Examples section at build time. *)
    If[ docContextList[meta] =!= {},
        nb = nb /. Cell[_, "ExampleInitialization", o___] :> Cell[BoxData[inputBoxes[exampleInitCode[meta]]], "ExampleInitialization", o]
    ];
    (* walk Basic Examples block-by-block so per-cell `:`-terminated
       captions become ExampleText cells, `---` thematic breaks become
       ExampleDelimiter cells (resetting the In[]/Out[] counter), and
       `### Heading` becomes an ExampleSubsection - the same authoring
       contract docs/examples.md states for every example section. The
       extended sections (Scope/Options/...) already go through
       exampleContent; the Symbol template's Basic Examples slot used to
       flatten via rawSectionText + docExampleCells, which dropped all
       of that structure (see issue #3). *)
    basicCells = exampleContent[sectionContent[sections, "basic examples"], "ExampleText"];
    (* the base template leaves PrimaryExamplesSection empty for the author;
       insert the basic examples right after its header *)
    If[ basicCells =!= {},
        nb = nb /. Cell[ph_, "PrimaryExamplesSection", o___] :> Sequence[Cell[ph, "PrimaryExamplesSection", o], Sequence @@ basicCells]
    ];
    With[{paclet = Lookup[meta, "Paclet", ""], sa = asList @ Lookup[meta, "SeeAlso", {}],
          ma = asList @ Lookup[meta, "RelatedGuides", {}], rt = asList @ Lookup[meta, "RelatedTutorials", {}]},
        If[ sa =!= {} && paclet =!= "", nb = nb /. Cell[_, "SeeAlso", ___] :> linkRowCell[sa, "SeeAlso", paclet, "ref"] ];
        If[ ma =!= {} && paclet =!= "", nb = nb /. Cell[_, "MoreAbout", ___] :> linkRowCell[ma, "MoreAbout", paclet, "guide"] ];
        (* Tech Notes: one Tutorials link cell per RelatedTutorials entry, filling
           the XXXX placeholder the template ships inside the TechNotesSection group *)
        If[ rt =!= {} && paclet =!= "", nb = fillDocCells[nb, "Tutorials", relatedLinkContent[#, paclet, "tutorial"] & /@ rt] ]
    ];
    (* drop unfilled placeholders, including dangling FunctionPlaceholder links *)
    nb = nb /. {
        Cell["XXXX", _, ___] :> Nothing,
        Cell[BoxData["XXXX"], _, ___] :> Nothing,
        Cell[c_, _, ___] /; ! FreeQ[c, FrameBox["XXXX"]] :> Nothing
    };
    (* extended example sections (Scope/Options/...): each "More Examples" entry
       is an InterpretationBox counter cell that resets the In[]/Out[] numbering;
       wrap the ones we have content for in a CellGroupData with that content, and
       drop the empty ones (built pages omit empty sections - leaving the XXXX
       ExampleSubsection placeholders or bare counters makes the build fail). *)
    nb = fillExtendedExamples[nb, sections];
    nb = groupPrimaryExamples[nb];
    With[{essay = functionEssayGroup[sections]},
        If[ essay =!= {},
            nb = nb /. Notebook[content_List, o___] :> Notebook[Join[content, essay], o]
        ]
    ];
    setDocMetadata[fillCategorization[nb, "Symbol", meta], meta, "Symbol"]
]

(* a listing symbol is a built-in when it resolves to a System` symbol AND the
   paclet does not (re)define it. The paclet guard uses a FULLY-QUALIFIED lookup and
   only applies when $docContext is a real context - "$docContext<>name" with an
   empty (or non-context) $docContext would resolve through $ContextPath and match
   the System symbol itself, falsely marking every built-in as paclet-defined. *)
builtinSymbolQ[name_String] := Names["System`" <> name] =!= {} &&
    (! StringEndsQ[$docContext, "`"] || Names[$docContext <> name] === {})

(* the palette's "Inline Listing": a function-name chip linking to its ref page,
   the same typed link the Documentation Tools button produces (issue #20). A
   built-in links to the SYSTEM reference page "paclet:ref/Sym" (with an italic
   label so the listing reads paclet-vs-built-in at a glance); a paclet symbol
   links to the paclet's own ref page, and a symbol of a paclet it depends on to that
   paclet's. The kind is inferred from context - there is no marker to read. *)
guideFnChip[name_String, paclet_String] := With[
    {pkg = packagePath[paclet, $docContext], dependency = If[symbolInDocQ[name], None, dependencyOf[name, "ref"]]},
    Cell[
        BoxData @ Which[
            dependency =!= None,
                pacletLinkBox[name, "paclet:" <> First[dependency] <> "/ref/" <> name],
            builtinSymbolQ[name],
                pacletLinkBox[StyleBox[name, FontSlant -> "Italic"], "paclet:ref/" <> name],
            True,
                pacletLinkBox[name, "paclet:" <> If[pkg === "", paclet, pkg] <> "/ref/" <> name]
        ],
        "InlineGuideFunction", TaggingRules -> {"PageType" -> "Function"}
    ]
]

(* a "## Functions" list item "`Sym` description" -> the docked "1-Line Function"
   template: a GuideText cell of TextData[{<chip>, " \[LongDash] ", <description>}],
   the chip linked to the symbol's ref page and the description rendered inline.
   The \[LongDash] separator is canonical and always inserted, so an authored
   dash after the symbol ("- `Sym` \[Dash] description") is stripped first -
   both authored forms render identically instead of doubling the dash. A
   plain hyphen is only treated as the separator when followed by whitespace,
   so a description starting with a hyphenated token survives. *)
stripLeadingDash[s0_String] := Block[{s = StringTrim[s0]},
    Which[
        StringStartsQ[s, "\[LongDash]" | "\[Dash]" | "\[HorizontalLine]"], StringTrim @ StringDrop[s, 1],
        StringStartsQ[s, "--" ~~ WhitespaceCharacter], StringTrim @ StringDrop[s, 2],
        StringStartsQ[s, "-" ~~ WhitespaceCharacter], StringTrim @ StringDrop[s, 1],
        True, s
    ]
]

(* the leading code span of a "## Functions" item -> {{name, note}, rest}. Accepts
   the bare "`Sym`" and the markdown-emphasis "*`Sym`*" form (the "*" wrappers are
   just stripped). A trailing parenthetical right after the span - any "(...)", the
   authored "(WL)" cue among them - is captured VERBATIM as `note` (never
   interpreted; the symbol's kind is inferred from context), and pulling it off the
   front is what lets a comma run continue through "`A` (WL), `B` (WL), ...". *)
guideSymbolSpan[s_String] := Module[{m, name, rest, paren},
    m = StringCases[s, {
        StartOfString ~~ "*`" ~~ n : Shortest[__] ~~ "`*" ~~ t___ :> {n, t},
        StartOfString ~~ "`" ~~ n : Shortest[__] ~~ "`" ~~ t___ :> {n, t}
    }, 1];
    If[m === {}, Return[{}]];
    {name, rest} = First[m];
    paren = StringCases[rest,
        StartOfString ~~ p : (WhitespaceCharacter ... ~~ "(" ~~ Shortest[Except[")"] ...] ~~ ")") ~~ t___ :> {p, t}, 1];
    If[paren === {}, {{{name, ""}, rest}}, {{{name, paren[[1, 1]]}, paren[[1, 2]]}}]
]
guideLeadingSymbols[item_String] := Block[{rest = StringTrim[item], syms, m, afterComma},
    m = guideSymbolSpan[rest];
    If[m === {}, Return[{{}, item}]];
    syms = {m[[1, 1]]}; rest = m[[1, 2]];
    While[True,
        (* ", `C`" extends the run; so does the Oxford-style ", and `C`" / " and `C`" *)
        afterComma = StringCases[rest,
            StartOfString ~~ WhitespaceCharacter ... ~~
                (("," ~~ WhitespaceCharacter ... ~~ RepeatedNull["and" ~~ WhitespaceCharacter .., 1]) |
                 ("and" ~~ WhitespaceCharacter ..)) ~~ t___ :> t, 1];
        If[afterComma === {}, Break[]];
        m = guideSymbolSpan[First[afterComma]];
        If[m === {}, Break[]];
        AppendTo[syms, m[[1, 1]]]; rest = m[[1, 2]]
    ];
    {syms, rest}
]

(* the palette's "Inline Listing": a "## Functions" item made only of code spans
   joined by \[FilledVerySmallSquare] ("`A` \[FilledVerySmallSquare] `B` ...") is a compact row of related
   functions with no descriptions - an InlineGuideFunctionListing cell of the same
   chips the 1-Line Function form uses, separated by the template's InlineSeparator
   cell. It needs two or more names; a single span is the 1-Line Function form. The
   template's trailing InlineListingAddButton is authoring chrome and is not emitted. *)
$inlineListingSeparator = Cell[TextData[StyleBox[" \[FilledVerySmallSquare] ", "InlineSeparator"]]]
inlineListingNames[item_String] := Module[{parts = StringTrim /@ StringSplit[StringTrim[item], "\[FilledVerySmallSquare]"]},
    If[ Length[parts] >= 2 &&
            AllTrue[parts, StringMatchQ[#, ("*`" ~~ Except["`"] .. ~~ "`*") | ("`" ~~ Except["`"] .. ~~ "`")] &],
        StringTrim[StringTrim[#, "*"], "`"] & /@ parts,
        None]]
inlineListingCell[names_List, paclet_String] := Cell[
    TextData @ Riffle[guideFnChip[#, paclet] & /@ names, $inlineListingSeparator],
    "InlineGuideFunctionListing"]

guideFunctionItem[item_String, paclet_String] := Block[{syms, rest, desc, chips},
    With[{names = inlineListingNames[item]}, If[names =!= None, Return @ inlineListingCell[names, paclet]]];
    {syms, rest} = guideLeadingSymbols[item];
    If[ syms === {},
        Return @ Cell[TextData @ inlineTextData[item], "GuideText"]
    ];
    desc = stripLeadingDash[rest];
    (* each entry is {name, note}: the context-linked chip followed by its verbatim
       parenthetical note (e.g. " (WL)"), units joined by ", " *)
    chips = Flatten[
        Riffle[
            (With[{nm = First[#], note = Last[#]},
                If[note === "", {guideFnChip[nm, paclet]}, {guideFnChip[nm, paclet], note}]] &) /@ syms,
            ", "],
        1];
    Cell[
        TextData @ Which[
            desc === "", chips,
            (* A remainder made only of punctuation is the trailing ", ..." of
               an abbreviated listing, not a description: append it straight to
               the chips. Separating it with the long dash rendered the row as
               "... NestList (WL) - , ...". *)
            listingTailQ[desc], Join[chips, inlineTextData[desc]],
            True, Join[chips, {" \[LongDash] "}, inlineTextData[desc]]
        ],
        "GuideText"
    ]
]

(* the leftover of a listing that ends in an ellipsis ("`A`, `B`, ...") - only
   separators and ellipsis, no words *)
listingTailQ[s_String] := StringMatchQ[StringTrim[s],
    ("," | "." | ";" | " " | "\[Ellipsis]") ..]

(* === guide-to-guide links that build the documentation hierarchy ===
   DocumentationBuild's ComputeLinkTrails assembles the navigation /
   collapsible-sidebar parent-child graph by scanning each guide notebook
   (PageLinks) for ButtonBox links whose ButtonData is a "paclet:.../guide/Name"
   URI - and ONLY inside GuideFunctionsSection / GuideFunctionsSubsection /
   GuideTOCLink / TOCChapter cells (it deletes GuideText, and in the default
   include -> None build also GuideMoreAbout / RelatedGuides). A TemplateBox
   "RefLinkPlain" - what an inline [Name](paclet:.../guide/Name) reference
   renders as - is NOT a ButtonBox and never registers. So a hub guide that
   points to sub-guides must emit the scanned ButtonBox-in-kept-cell form, which
   these helpers build. The link sits in TextData: Export splits a label in
   BoxData at its spaces (RowBox[{"Euclidean", " ", "Geometry"}]), and the build
   carries those boxes into the page, where a hyphen reads as Minus. *)
guideNavButtonBox[label_String, uri_String] := ButtonBox[label, BaseStyle -> "Link", ButtonData -> uri]

(* parse a leading markdown link to a guide URI; returns {{label, uri, rest}} or {} *)
guideLinkLeading[text_String] := StringCases[StringTrim[text],
    StartOfString ~~ "[" ~~ label : Shortest[Except["]"] ..] ~~ "](" ~~
        uri : Shortest[Except[")"] ..] ~~ ")" ~~ rest___ /;
        StringMatchQ[uri, "paclet:" ~~ ___ ~~ "guide/" ~~ ___] :> {label, uri, StringTrim[rest]}, 1]

(* a "## Functions" "### heading": a whole-heading guide link
   "### [Sub](paclet:.../guide/Sub)" becomes a ButtonBox(Link)
   GuideFunctionsSubsection that DocumentationBuild reads as a parent->child
   edge and makes an OrangeLink; a plain heading (or one with trailing prose)
   stays plain text. *)
guideSubsectionHead[text_String] := With[{m = guideLinkLeading[text]},
    If[m === {} || m[[1, 3]] =!= "",
        Cell[TextData @ inlineTextData[text], "GuideFunctionsSubsection"],
        Cell[TextData[guideNavButtonBox[subGuideLabel[m[[1, 1]]], m[[1, 2]]]], "GuideFunctionsSubsection"]
    ]
]

(* a sub-guide heading's label ends in a right guillemet, as a heading that links to another guide
   does in the Wolfram Language's own guides: the Documentation Tools palette writes the mark into
   the authoring notebook, and the documentation build carries the label as it is into the page's
   OrangeLink. A label that ends in the mark already keeps it once. *)
subGuideLabel[label_String] := If[StringEndsQ[StringTrim[label], "\[RightGuillemet]"], label, label <> " \[RightGuillemet]"]

(* a heading with nothing under it but delimiters, such as a sub-guide's link
   alone, carries the IncludedEmptySection tag, which DocumentationBuild's
   RemoveEmptyCellGroups spares: Export writes a group of one cell as that cell,
   and the build drops an untagged GuideFunctionsSubsection that heads no group,
   its link with it *)
emptySectionTag[head_Cell, {Cell[_, "GuideDelimiter", ___] ...}] := Append[head, CellTags -> "IncludedEmptySection"]
emptySectionTag[head_Cell, _] := head

(* one "## Guides" index entry: a guide-link list item
   "- [Sub](paclet:.../guide/Sub) blurb" -> a GuideTOCLink cell carrying the
   ButtonBox(Link) alone in its TextData, then the blurb as a GuideText cell.
   GuideTOCLink is a scanned cell style, so the edge registers; DocumentationBuild
   takes it for a link and nothing else, makes it a RefLinkPlain ending in its
   chevron, and reparses any text beside the link as Wolfram Language input, one
   line per piece ("master keys, child keys" becomes a Sequence, "byte-list" a
   Minus). An item that is no guide link is a GuideText line. *)
guideIndexCell[item_String] := With[{m = guideLinkLeading[item]},
    If[m === {},
        {Cell[TextData @ inlineTextData[item], "GuideText"]},
        With[{label = m[[1, 1]], uri = m[[1, 2]], desc = stripLeadingDash[m[[1, 3]]]},
            Join[
                {Cell[TextData[guideNavButtonBox[label, uri]], "GuideTOCLink"]},
                If[desc === "", {}, {Cell[TextData @ inlineTextData[desc], "GuideText"]}]
            ]
        ]
    ]
]

guideIndexCells[sections_, paclet_String] := If[paclet === "", {},
    Catenate @ Map[
        b |-> If[b["Type"] === "List", Catenate[guideIndexCell /@ b["Items"]], {}],
        sectionContent[sections, "guides"]
    ]
]

(* walk the "## Functions" section in order so a Level-3 "###" heading becomes a
   GuideFunctionsSubsection divider above the function-link cells in its group
   instead of being dropped (issue #21).

   Each "###" subsection must HEAD its own CellGroupData group (heading cell +
   the function cells beneath it), matching the canonical guide shape. A flat
   GuideFunctionsSubsection cell sitting among sibling GuideText cells renders
   in the desktop FE but is SILENTLY DROPPED by DocumentationBuild - the built
   guide loses the subsection dividers entirely. Wrapping each subsection in its
   own group is what makes the build keep them; a heading with nothing under it
   is kept by its tag (emptySectionTag).

   A bare Functions section with no "###" groups still produces one flat run of
   GuideText cells directly under the Functions section, same as before. *)
guideFunctionCells[sections_, paclet_String] := Block[{out = {}, cur = {}, head = None, blocks, flush},
    blocks = sectionContent[sections, "functions"];
    If[ paclet === "", Return[{}] ];
    flush[] := If[head === None,
        out = Join[out, cur],
        AppendTo[out, Cell[CellGroupData[Prepend[cur, emptySectionTag[guideSubsectionHead[head], cur]], Open]]]
    ];
    Do[
        Which[
            b["Type"] === "Heading" && b["Level"] === 3,
                flush[]; head = b["Text"]; cur = {},
            b["Type"] === "List",
                cur = Join[cur, Map[guideFunctionItem[#, paclet] &, b["Items"]]],
            (* a "---" between listing blocks is the palette's Delimiter - the
               thin rule that separates groups of related functions on a guide *)
            b["Type"] === "Separator",
                AppendTo[cur, Cell["\t", "GuideDelimiter"]]
        ],
        {b, blocks}
    ];
    flush[];
    out
]

guideNotebook[data_] := Block[{meta = data["meta"], sections = data["sections"], nb, title, abstract, paclet, fnCells, guideCells, sectionCells},
    nb = docTemplate["GuideBaseTemplateExt.nb"];
    (* the visible header is the human-readable Title (e.g. "Category Theory");
       fall back to Name ("CategoryTheory") only when no Title is given. *)
    title = Lookup[meta, "Title", Lookup[meta, "Name", ""]];
    paclet = Lookup[meta, "Paclet", ""];
    abstract = Cases[sectionContent[sections, "abstract"], b_ /; b["Type"] === "Prose" :> b["Text"]];
    If[ abstract === {}, abstract = {Lookup[meta, "Description", ""]} ];
    nb = fillDocString[nb, "GuideTitle", title];
    nb = fillDocParagraphs[nb, "GuideAbstract", abstract];
    (* the Functions section: replace the GuideText / InlineGuideFunctionListing
       placeholders with one GuideText chip-led cell per "## Functions" item.
       A "## Guides" section (a curated index of sub-guides) follows as its own
       "Guides" subsection of GuideTOCLink entries - those links build the
       documentation hierarchy / sidebar tree (see guideIndexCells). *)
    fnCells = guideFunctionCells[sections, paclet];
    guideCells = guideIndexCells[sections, paclet];
    sectionCells = Join[
        fnCells,
        If[ guideCells === {}, {},
            {Cell[CellGroupData[Prepend[guideCells, Cell["Guides", "GuideFunctionsSubsection"]], Open]]}
        ]
    ];
    If[ sectionCells =!= {},
        nb = nb /. Cell[CellGroupData[{sec : Cell[_, "GuideFunctionsSection", ___], ___}, st_], go___] :>
            Cell[CellGroupData[Prepend[sectionCells, sec], st], go]
    ];
    (* Related Guides are guide links *)
    With[{paclet = Lookup[meta, "Paclet", ""]},
        nb = fillDocCells[nb, "GuideMoreAbout", relatedLinkContent[#, paclet, "guide"] & /@ asList @ Lookup[meta, "RelatedGuides", {}]]
    ];
    (* Tech Notes: the Guide template's GuideTutorial placeholders take one tutorial
       link per RelatedTutorials entry (mirrors GuideMoreAbout above). Without this the
       section header shipped empty and the XXXX placeholders were dropped below. *)
    With[{paclet = Lookup[meta, "Paclet", ""]},
        nb = fillDocCells[nb, "GuideTutorial", relatedLinkContent[#, paclet, "tutorial"] & /@ asList @ Lookup[meta, "RelatedTutorials", {}]]
    ];
    (* Related Links are labeled hyperlinks; the template has only the section
       header (no placeholder), so insert one GuideRelatedLinks cell per link. *)
    With[{links = asList @ Lookup[meta, "Links", {}]},
        If[ links =!= {},
            nb = nb /. Cell[c_, "GuideRelatedLinksSection", o___] :>
                Sequence[Cell[c, "GuideRelatedLinksSection", o], Sequence @@ Map[Cell[linkItemContent[#], "GuideRelatedLinks"] &, links]]
        ]
    ];
    nb = fillDocList[nb, "Keywords", asList @ Lookup[meta, "Keywords", {}]];
    nb = nb /. {
        Cell["XXXX", _, ___] :> Nothing,
        Cell[BoxData["XXXX"], _, ___] :> Nothing,        Cell[c_, _, ___] /; ! FreeQ[c, FrameBox["XXXX"]] :> Nothing
    };
    setDocMetadata[fillCategorization[nb, "Guide", meta], meta, "Guide"]
]

(* === TechNote (tutorial) builder ===
   A tech note is free-flowing prose + code, not fixed sections. Fill the Title,
   replace the template's body placeholders with the converted markdown (headings
   -> Section/Subsection, prose -> Text, wl -> Input/Output, tables, lists), and
   keep + fill the Related Guides / Related Tech Notes / Categorization / Keywords. *)
$tutorialHeadingStyle = <|2 -> "Section", 3 -> "Subsection", 4 -> "Subsubsection"|>

tutorialBody[blocks_] := Block[{counter = 0},
    Catenate @ Map[
        block |-> Switch[block["Type"],
            "Heading", If[block["Level"] <= 1, {}, {Cell[headingText[block["Text"]], Lookup[$tutorialHeadingStyle, block["Level"], "Subsubsection"]]}],
            "Prose", {Cell[TextData @ inlineTextData[block["Text"]], "Text"]},
            "List", listItemCells[block, "Item"],
            "Table", {tableCell[block]},
            "Quote", quoteBlockCells[block],
            "MathBlock", {mathBlockCell[block["Text"]]},
            "Image", {imageCell[block]},
            "Code", If[executableQ[block], (counter += 1; exampleIOFor[block, counter]), withCellFlag[block, {nonExecutableCell[block]}]],
            _, {}
        ],
        blocks
    ]
]

tutorialNotebook[data_] := Block[{meta = data["meta"], nb, title, body, paclet, ma, rt},
    nb = docTemplate["TechNoteBaseTemplateExt.nb"];
    title = Lookup[meta, "Title", Lookup[meta, "Name", ""]];
    nb = fillDocString[nb, "Title", title];
    body = tutorialLoads[tutorialBody[data["blocks"]], meta];
    (* rebuild the Title group: title cell + our body + the two link-section groups *)
    nb = nb /. Cell[CellGroupData[{tc : Cell[_, "Title", ___], ___,
            tma : Cell[CellGroupData[{Cell[_, "TutorialMoreAboutSection", ___], ___}, _], ___],
            rtg : Cell[CellGroupData[{Cell[_, "RelatedTutorialsSection", ___], ___}, _], ___]}, st_], go___] :>
        Cell[CellGroupData[Join[{tc}, body, {tma, rtg}], st], go];
    paclet = Lookup[meta, "Paclet", ""];
    ma = asList @ Lookup[meta, "RelatedGuides", {}];
    rt = asList @ Lookup[meta, "RelatedTutorials", {}];
    If[ ma =!= {} && paclet =!= "", nb = nb /. Cell[_, "TutorialMoreAbout", ___] :> linkRowCell[ma, "TutorialMoreAbout", paclet, "guide"] ];
    If[ rt =!= {} && paclet =!= "", nb = nb /. Cell[_, "RelatedTutorials", ___] :> linkRowCell[rt, "RelatedTutorials", paclet, "tutorial"] ];
    nb = fillDocList[nb, "Keywords", asList @ Lookup[meta, "Keywords", {}]];
    nb = nb /. {
        Cell["XXXX", _, ___] :> Nothing,
        Cell[BoxData["XXXX"], _, ___] :> Nothing,
        Cell[c_, _, ___] /; ! FreeQ[c, FrameBox["XXXX"]] :> Nothing
    };
    (* emit the modern "Tutorial" entity type, not the legacy "Tech Note" - DocumentationBuild
       renders it with the same TechNote page styling. CellContext stays CellGroup via the
       matching $docCellContextDefault entry, so cross-section state threading is unchanged. *)
    setDocMetadata[fillCategorization[nb, "Tutorial", meta], meta, "Tutorial"]
]

(* === Overview (paclet table-of-contents) builder ===
   An Overview page is the high-level table of contents the paclet's
   Documentation index links to; in the FE the Documentation Tools palette
   builds one with GenerateOverview by walking each tech-note's headings and
   wrapping them in TOC* cells (Title -> TOCChapter, Section -> TOCSection, ...).
   For markdown we map heading depth directly:

       # Title          -> TOCDocumentTitle (once, at the top)
       ## Chapter       -> TOCChapter
       ### Section      -> TOCSection
       #### Subsection  -> TOCSubsection
       ##### …          -> TOCSubsubsection

   Each heading text may carry a markdown link (`[label](paclet:…)` or the
   inferred `[Name]()` form) - when present, the TOC cell renders the heading
   as a clickable ButtonBox to that target, the same shape GenerateOverview
   emits. List items inherit a "one level deeper than the previous heading"
   so a chapter+bulleted-list entries pattern groups cleanly:

       ## Symbols       -> TOCChapter "Symbols"
       - [A]()          -> TOCSection link to A
       - [B]()          -> TOCSection link to B

   Categorization (Entity Type = "Overview") and the Paclet/Context/URI rows
   come from the frontmatter (Paclet/Context/URI keys), same convention the
   Symbol / Guide / TechNote builders use. *)
$tocStyleMap = <|
    1 -> "TOCDocumentTitle",
    2 -> "TOCChapter",
    3 -> "TOCSection",
    4 -> "TOCSubsection",
    5 -> "TOCSubsubsection",
    6 -> "TOCSubsubsubsection"
|>
tocStyleFor[level_Integer] := Lookup[$tocStyleMap, level, "TOCSubsubsubsection"]

(* parse a heading / list-item text into either an inline-formatted heading
   or a ButtonBox linked target - so "[Name](paclet:Pub/Pkg/tutorial/Name)"
   and the inferred "[Name]()" form both render as clickable TOC entries,
   and plain headings (or `code`-styled ones) carry their inline markup
   (backticks, bold, italic, math) the same way every other heading does. *)
tocCellContent[text_String, paclet_String] := Block[{trimmed = StringTrim[text], m},
    m = StringCases[trimmed, StartOfString ~~ "[" ~~ label : Shortest[Except["]"] ..] ~~ "](" ~~ url : Shortest[Except[")"] ...] ~~ ")" ~~ EndOfString :> {label, url}, 1];
    If[ m === {},
        headingText[trimmed],
        With[{label = m[[1, 1]], url = m[[1, 2]]},
            ButtonBox[label, BaseStyle -> "Link",
                ButtonData -> If[ url === "",
                    (* inferred link: assume a tutorial in the documented paclet,
                       since this is the conventional shape for an overview entry. *)
                    "paclet:" <> If[paclet === "", label, paclet <> "/tutorial/" <> label],
                    If[StringStartsQ[url, "paclet:" | "http"], url, "paclet:" <> url]
                ]
            ]
        ]
    ]
]

tocCell[content_, style_String] := Cell[
    Switch[Head[content],
        String, content,
        TextData, content,
        _, TextData[content]
    ],
    style
]

(* Walk the block stream once and build a nested CellGroupData tree of TOC*
   cells. A heading at depth N opens / continues a group at that depth, a list
   item under a heading at depth N becomes a leaf TOC cell at depth N+1.
   Everything else (prose, code, tables) is dropped - an overview is a TOC,
   not a body. A level-1 heading is silently dropped: the page title comes
   from the frontmatter "Name:" key and is filled into the template's
   single TOCDocumentTitle cell separately, so emitting another body cell
   of the same style would duplicate the title. *)
(* Fold threads the parent-heading depth through the block walk: each step
   sees the running depth and the cells emitted so far, and returns the
   updated pair. The result is a single allocation - no AppendTo growing a
   list one element at a time. *)
overviewBodyCells[blocks_, paclet_String] := Last @ Fold[
    Function[{state, block},
        Block[{depth = First[state], cells = Last[state], lvl},
            Switch[block["Type"],
                "Heading",
                    lvl = block["Level"];
                    If[ lvl >= 2,
                        {lvl, Append[cells, tocCell[tocCellContent[block["Text"], paclet], tocStyleFor[lvl]]]},
                        {depth, cells}
                    ],
                "List",
                    {depth, Join[cells, Map[
                        tocCell[tocCellContent[#, paclet], tocStyleFor[depth + 1]] &,
                        block["Items"]
                    ]]},
                _, state
            ]
        ]
    ],
    {1, {}},
    blocks
]

(* Group a flat sequence of TOC cells into the nested CellGroupData tree the
   front end uses for collapsible TOC sections. Each cell of style s opens a
   group, every following cell of a deeper style is a child of it, the first
   cell of equal-or-shallower depth closes the group. *)
$tocDepthOf = <|
    "TOCDocumentTitle" -> 0, "TOCChapter" -> 1, "TOCSection" -> 2,
    "TOCSubsection" -> 3, "TOCSubsubsection" -> 4, "TOCSubsubsubsection" -> 5
|>
groupTocCells[cells_List] := Block[{stack = {{}}, depths = {-1}, finalize},
    finalize[] := Block[{kids = First[stack], parentKids, headWithKids},
        stack = Rest[stack]; depths = Rest[depths];
        If[kids =!= {} && Length[stack] > 0,
            (* kids[[1]] is the head cell of this group; rest are its children *)
            headWithKids = If[Length[kids] >= 2,
                Cell[CellGroupData[kids, Open]],
                First[kids]
            ];
            parentKids = First[stack];
            stack = Prepend[Rest[stack], Append[parentKids, headWithKids]]
        ]
    ];
    Scan[
        cell |-> Block[{d = Lookup[$tocDepthOf, cell[[2]], 99]},
            While[Length[depths] > 1 && First[depths] >= d, finalize[]];
            stack = Prepend[stack, {cell}];
            depths = Prepend[depths, d];
        ],
        cells
    ];
    While[Length[stack] > 1, finalize[]];
    First[stack]
]

overviewNotebook[data_] := Block[{
    meta = data["meta"], blocks = data["blocks"],
    nb, title, paclet, tocCells, tocBlocks
},
    nb = docTemplate["OverviewBaseTemplateExt.nb"];
    title = Lookup[meta, "Name", Lookup[meta, "Title", ""]];
    paclet = Lookup[meta, "Paclet", ""];
    nb = nb /. Cell["XXXX", "TOCDocumentTitle", o___] :>
        Cell[If[title === "", "XXXX", title], "TOCDocumentTitle", o];
    tocCells = overviewBodyCells[blocks, paclet];
    tocBlocks = groupTocCells[tocCells];
    (* Force the title group's state to Open. The empty
       OverviewBaseTemplateExt.nb wraps its whole TOC in
       CellGroupData[..., Closed] (the author opens the title once and starts
       authoring), but a generated overview's body IS the content the reader
       is meant to see - leaving it Closed hides the entire TOC behind a
       click on the title. *)
    nb = nb /. Cell[CellGroupData[{titleCell : Cell[_, "TOCDocumentTitle", ___], _Cell | _ ..}, _], go___] :>
        Cell[CellGroupData[Prepend[tocBlocks, titleCell], Open], go];
    nb = fillDocList[nb, "Keywords", asList @ Lookup[meta, "Keywords", {}]];
    nb = nb /. {
        Cell["XXXX", _, ___] :> Nothing,
        Cell[BoxData["XXXX"], _, ___] :> Nothing
    };
    setDocMetadata[fillCategorization[nb, "Overview", meta], meta, "Overview"]
]

(* === default style-map builder ===
   No template/slots: markdown maps directly to standard documentation styles,
   so the author never writes cell styles. *)

$headingStyleMap = <|1 -> "Title", 2 -> "Section", 3 -> "Subsection", 4 -> "Subsubsection"|>

defaultNotebook[data_] := Block[{counter = 0, cells},
    cells = Catenate @ Map[
        block |-> applyBlockMeta[Switch[block["Type"],
            "Heading", {Cell[headingText[block["Text"]], Lookup[$headingStyleMap, block["Level"], "Subsubsection"]]},
            "Prose", {Cell[TextData @ inlineTextData[block["Text"]], "Text"]},
            "List", listItemCells[block, "Item"],
            "Table", {tableCell[block]},
            "Quote", quoteBlockCells[block],
            "MathBlock", {mathBlockCell[block["Text"]]},
            "Image", {imageCell[block]},
            "Code",
                If[ executableQ[block],
                    (counter += 1; exampleIOFor[block, counter]),
                    withCellFlag[block, {nonExecutableCell[block]}]
                ],
            _, {}
        ], block],
        data["blocks"]
    ];
    Notebook[cells, StyleDefinitions -> "Default.nb"]
]

(* === Notebook Template ===
   The "NotebookTemplate" document produces a Wolfram template notebook - the one
   CreateNotebook["Template"] opens and GenerateDocument fills: the NotebookTemplate
   tagging rules, the authoring toolbar as its docked cell, and a body laid out like
   the Default template. Its code cells are never evaluated at conversion time; a
   template is evaluated when GenerateDocument fills it (the entry point forces
   "Evaluate" off for this template). A slot is written as ordinary Wolfram
   Language - TemplateSlot["name"], or TemplateSlot["name", default]; an integer
   name is a positional slot - and TemplateExpression[expr] is an expression
   evaluated at generation time. Both are rewritten from the parsed boxes to the
   TemplateBox forms the framework substitutes (NotebookTemplateSlot /
   NotebookTemplateExpression), because a plain TemplateSlot[...] left in a cell
   is inert under GenerateDocument. A `#| behavior: ExcludeCell` cell option - or
   the same directive before a prose block or heading - attaches the framework's
   cell-behavior label (see templateBehaviorLabels), and the cell, or on a heading
   its whole group, is dropped from the generated document. *)
$notebookTemplateOptions = {
    TaggingRules -> {"NotebookTemplateVersion" -> 2., "NotebookTemplate" -> True, "GeneratedNotebookOptions" -> {}},
    DockedCells -> FEPrivate`FrontEndResource["NotebookTemplatingExpressions", "AuthoringDockedCell"],
    CellContext -> Notebook,
    ShowCellTags -> True,
    StyleDefinitions -> "Default.nb"
}

(* the name box is a string box ("\"Rule\"") or an integer box ("1"); the
   framework's own slot UI writes "" for a slot without a default *)
templateSlotBox[name_, default_, fmt_] := TemplateBox[
    {name, default, If[StringQ[name] && StringMatchQ[name, DigitCharacter ..], "Positional", "Named"], fmt},
    "NotebookTemplateSlot"]

(* the parsed argument list keeps the author's spacing as " " tokens
   (RowBox[{"\"y\"", ",", " ", "1"}]), which are dropped before the arity is read *)
templateSlotArgs[RowBox[l_List]] := RowBox[DeleteCases[l, _String?(StringMatchQ[#, Whitespace] &)]]
templateSlotArgs[other_] := other
(* A slot written without a default takes the one the frontmatter's `Slots:` mapping
   declares for its name, parsed to boxes; an inline default always wins. With every
   slot defaulted, the authoring toolbar's Generate fills the template as converted. *)
$templateSlotDefaults = <||>
templateSlotDefault[name_String] := With[{code = Lookup[$templateSlotDefaults, StringTrim[name, "\""], ""]},
    If[StringQ[code] && StringTrim[code] =!= "", inputBoxes[code], ""]]
templateSlotDefault[_] := ""
templateSlotCall[RowBox[{name_, ",", default_}], fmt_] := templateSlotBox[name, default, fmt]
templateSlotCall[name_, fmt_] := templateSlotBox[name, templateSlotDefault[name], fmt]

templateBoxes[boxes_, fmt_] := boxes //. {
    RowBox[{"TemplateSlot", "[", args_, "]"}] :> templateSlotCall[templateSlotArgs[args], fmt],
    RowBox[{"TemplateExpression", "[", expr_, "]"}] :> TemplateBox[{expr, "General", fmt}, "NotebookTemplateExpression"]
}

templateCodeCell[b_] := applyTypeset[b, applyCellMeta[
    Which[
        boxesLiteralQ[b],
            Cell[BoxData[templateBoxes[cellBoxesOf[b], BoxData]], "Input"],
        MemberQ[{"wl", "wolfram", "mathematica"}, b["Lang"]],
            Cell[BoxData[templateBoxes[inputBoxes[b["Code"]], BoxData]], "Input"],
        True,
            Cell[b["Code"], "Program"]
    ],
    Lookup[b, "Options", <||>]
]]

(* an inline `TemplateSlot["x"]` in prose becomes the bare slot cell the
   authoring toolbar inserts, not an InlineFormula wrapped around it *)
templateTextData[items_List] := Replace[templateBoxes[items, TextData],
    Cell[BoxData[t_TemplateBox], "InlineFormula", ___] :> Cell[BoxData[t]], {1}]
templateTextData[other_] := other

templateNotebook[data_] := Block[{cells,
    $templateSlotDefaults = Replace[Lookup[data["meta"], "Slots", <||>], Except[_Association] -> <||>]},
    cells = Catenate @ Map[
        block |-> applyBlockMeta[Switch[block["Type"],
            "Heading", {Cell[headingText[block["Text"]], Lookup[$headingStyleMap, block["Level"], "Subsubsection"]]},
            "Prose", {Cell[TextData @ templateTextData @ inlineTextData[block["Text"]], "Text"]},
            "List", listItemCells[block, "Item"],
            "Table", {tableCell[block]},
            "Quote", quoteBlockCells[block],
            "MathBlock", {mathBlockCell[block["Text"]]},
            "Image", {imageCell[block]},
            "Code", withCellFlag[block, {templateCodeCell[block]}],
            _, {}
        ], block],
        data["blocks"]
    ];
    Notebook[cells, Sequence @@ $notebookTemplateOptions]
]

(* === Computational Essay ===
   Stephen Wolfram's notebook genre: title, byline (author + date), an
   abstract paragraph, then narrative-driven body where every code cell sits
   between a short prose intro and its own one-line caption (the "CodeText"
   style cell). The published venue is the Notebook Archive / Wolfram
   Cloud, not a Function Repository submission, so the produced notebook
   is just a plain .nb with the Default stylesheet plus the essay's metadata
   header. Frontmatter beyond Name / Description carries Author, Date, and
   Abstract; the body falls through the same Heading / Prose / List / Code
   handlers the Default template uses, with code-block captions promoted to
   "CodeText" cells when they end in a colon. *)
essayHeaderCells[meta_] := Block[{title, author, date, abstract, cells = {}},
    title = Lookup[meta, "Name", Lookup[meta, "Title", ""]];
    author = Lookup[meta, "Author", Lookup[meta, "ContributedBy", ""]];
    date = Lookup[meta, "Date", ""];
    abstract = Lookup[meta, "Abstract", Lookup[meta, "Description", ""]];
    If[title =!= "", AppendTo[cells, Cell[title, "Title"]]];
    (* the official template's "Author" style takes one author cell; if a Date
       is given, append it after a bullet in the same cell. *)
    If[author =!= "" || date =!= "",
        AppendTo[cells, Cell[
            Which[
                author =!= "" && date =!= "", author <> " \[Bullet] " <> date,
                author =!= "", author,
                True, date
            ],
            "Author"
        ]]
    ];
    If[abstract =!= "",
        AppendTo[cells, Cell[TextData @ inlineTextData[abstract], "Abstract"]]
    ];
    cells
]

(* An essay is a finished notebook on Default.nb, which has every style it uses (Title,
   Author, Abstract, CodeText, ItemNumbered, ...), in the converter's appearance. It carries
   none of the official Computational Essay template's resource TaggingRules or its docked
   authoring toolbar, so it can be deployed, published or submitted as it is. *)
essayNotebook[data_] := Block[{counter = 0, body},
    body = Catenate @ Map[
        block |-> Which[
            block["Type"] =!= "Code", essayProseCells[block],
            executableQ[block], counter += 1; exampleIOFor[block, counter],
            True, withCellFlag[block, {nonExecutableCell[block]}]
        ],
        data["blocks"]
    ];
    Notebook[Join[essayHeaderCells[data["meta"]], body], StyleDefinitions -> "Default.nb", LightDark -> $lightDark]
]

(* the cells of an essay's block that is not code; every prose paragraph is a "Text" cell,
   whatever its length or its last character *)
essayProseCells[block_] := Switch[block["Type"],
    "Heading", {Cell[headingText[block["Text"]], Lookup[$headingStyleMap, block["Level"], "Subsubsection"]]},
    "Prose", {Cell[TextData @ inlineTextData[block["Text"]], "Text"]},
    "List", listItemCells[block, "Item"],
    "Table", {tableCell[block]},
    "Quote", quoteBlockCells[block],
    "MathBlock", {mathBlockCell[block["Text"]]},
    "Image", {imageCell[block]},
    _, {}
]

(* === Blog essay ===
   An essay whose code makes its pictures: the page shows each picture alone, and a click
   on it copies the code. A code cell with an output is a figure, a group whose Input is
   hidden by the group's state, as "#| collapse: input" hides it; "#| collapse: none"
   shows the code. The notebook is what an HTML renderer reads, so what the cells do not
   show is in their TaggingRules, under "BlogEssay":
     - a figure's first cell has its "Role", "Figure", or "Hero" for the wide picture that
       opens the page ("#| figure: hero"), its "Name" ("#| figure: name") and "Alt" text
       ("#| alt: ...");
     - "#| role: helper" is a cell of definitions the figures use, and "#| role: prelude"
       the code a copied figure starts with, such as Needs. Both are evaluated, are closed
       initialization cells here, and are not on the page;
     - an image has the "Role" "Image" and its "Alt" text, and code that is only shown
       ("#| eval: false") the "Role" "Code";
     - the notebook has the page's Title, Date, Author, Description, Notice and Stripe,
       the line that tells readers what a click does. *)
$blogStripe = "Click any diagram to get Wolfram Language code to reproduce it."

$blogRed = LightDarkSwitched[RGBColor["#c42c1f"], RGBColor["#ff8a7a"]];
$blogInk = LightDarkSwitched[RGBColor["#222222"], RGBColor["#dddddd"]];
$blogLink = LightDarkSwitched[RGBColor["#19749a"], RGBColor["#6cc0e5"]];
blogHeadStyle[style_String, size_, slant_ : Italic] := Cell[StyleData[style],
    FontFamily -> "Georgia", FontSize -> size, FontWeight -> "Plain", FontSlant -> slant, FontColor -> $blogRed,
    CellFrame -> None, CellMargins -> {{66, Inherited}, {Inherited, Inherited}}]
blogTextStyle[style_String] := Cell[StyleData[style],
    FontFamily -> "Georgia", FontSize -> 16, FontColor -> $blogInk, LineSpacing -> {1.3, 3}]
$blogStyleSheet := Notebook[Join[
    {Cell[StyleData[StyleDefinitions -> "Default.nb"]],
        blogHeadStyle["Title", 36, "Plain"], blogHeadStyle["Section", 24], blogHeadStyle["Subsection", 20],
        blogHeadStyle["Subsubsection", 17]},
    blogTextStyle /@ {"Text", "Item", "Subitem", "Subsubitem", "ItemNumbered", "SubitemNumbered", "ItemParagraph"},
    {Cell[StyleData["Date", StyleDefinitions -> StyleData["Text"]], FontFamily -> "Source Sans Pro", FontSize -> 14, FontColor -> GrayLevel[0.5]],
        Cell[StyleData["Author", StyleDefinitions -> StyleData["Date"]], CellFrame -> None],
        Cell[StyleData["Notice", StyleDefinitions -> StyleData["Text"]], FontSize -> 14, CellFrame -> 1,
            CellFrameColor -> GrayLevel[0.5], CellFrameMargins -> 10],
        Cell[StyleData["Hyperlink"], FontColor -> $blogLink]}
], Visible -> False, StyleDefinitions -> "PrivateStylesheetFormatting.nb"]

blogText[meta_, key_String] := With[{v = Lookup[meta, key, ""]}, If[StringQ[v], StringTrim[v], ToString[v]]]
blogPageRules[meta_] := Append[
    DeleteCases[AssociationMap[blogText[meta, #] &, {"Title", "Date", "Author", "Description", "Notice"}], ""],
    "Stripe" -> Replace[blogText[meta, "Stripe"], "" -> $blogStripe]]
blogMeta[meta_] := Join[meta, <|"Title" -> Lookup[meta, "Title", Lookup[meta, "Name", ""]]|>]

blogHeaderCells[rules_] := Map[
    key |-> Cell[TextData @ inlineTextData[rules[key]], key],
    Select[{"Notice", "Title", "Date", "Author"}, KeyExistsQ[rules, #] &]]

(* a cell with its "BlogEssay" values, on the first cell of a group: the front end keeps no
   options on the group itself *)
withBlogRules[rules_][Cell[CellGroupData[{first_, rest___}, state___], opts___]] :=
    Cell[CellGroupData[{withBlogRules[rules][first], rest}, state], opts]
withBlogRules[rules_][Cell[content_, opts___]] := Cell[content, opts, TaggingRules -> <|"BlogEssay" -> rules|>]

withoutCellLabel[Cell[CellGroupData[cells_List, state___], opts___]] := Cell[CellGroupData[withoutCellLabel /@ cells, state], opts]
withoutCellLabel[Cell[content_, opts___]] := Cell[content, Sequence @@ DeleteCases[{opts}, CellLabel -> _]]
withoutCellLabel[other_] := other

blogOption[block_, key_String] := With[{v = Lookup[Lookup[block, "Options", <||>], key, ""]}, StringTrim[If[StringQ[v], v, ToString[v]]]]
blogRole[block_] := With[{role = blogOption[block, "role"]},
    Switch[ToLowerCase[role],
        "helper", "Helper",
        "prelude", "Prelude",
        "", None,
        _, Message[MarkdownToNotebook::blogrole, role]; None
    ]]
blogFigureRules[block_] := With[{name = blogOption[block, "figure"], alt = blogOption[block, "alt"]},
    <|"Role" -> If[ToLowerCase[name] === "hero", "Hero", "Figure"],
        If[MemberQ[{"", "hero"}, ToLowerCase[name]], Nothing, "Name" -> name], If[alt === "", Nothing, "Alt" -> alt]|>]

blogOutputQ[cells_List] := ! FreeQ[cells /. Cell[CellGroupData[group_List, ___], ___] :> group, Cell[_, "Output", ___]]

(* the first cell a figure's values go on: the group, or the Output where the input is left out *)
tagBlogFigure[cells_List, rules_] := With[{i = FirstPosition[cells, Cell[_CellGroupData, ___] | Cell[_, "Input" | "Output", ___], None, {1}, Heads -> False]},
    If[i === None, cells, MapAt[withBlogRules[rules], cells, i]]]

(* code that "#| eval: false" keeps from running says so, since an Input cell alone does not *)
blogPlainCode[block_, cell : Cell[_, "Input", ___]] /; codeBlockQ[block] := withBlogRules[<|"Role" -> "Code"|>][cell]
blogPlainCode[_, cell_] := cell

blogCodeCells[block_] := Module[{role = blogRole[block], cells},
    If[ role =!= None,
        Return[{Cell[BoxData[inputBoxes[block["Code"]]], "Input", InitializationCell -> True, CellOpen -> False,
            TaggingRules -> <|"BlogEssay" -> <|"Role" -> role|>|>]}, Module]];
    If[! executableQ[block], Return[withCellFlag[block, {blogPlainCode[block, nonExecutableCell[block]]}], Module]];
    cells = withoutCellLabel /@ exampleIOFor[Append[block, "Options" -> Join[<|"collapse" -> "input"|>, block["Options"]]], 1];
    applyBlockMeta[If[blogOutputQ[cells] || blogOption[block, "figure"] =!= "", tagBlogFigure[cells, blogFigureRules[block]], cells], block]
]

blogImageCell[block_] := With[{alt = StringTrim[Lookup[block, "Alt", ""]]},
    withBlogRules[<|"Role" -> "Image", If[alt === "", Nothing, "Alt" -> alt]|>][imageCell[block]]]

blogEssayNotebook[data_] := With[{rules = blogPageRules[blogMeta[data["meta"]]]},
    Notebook[
        Join[blogHeaderCells[rules], Catenate @ Map[
            block |-> Switch[block["Type"],
                "Code", blogCodeCells[block],
                "Image", {blogImageCell[block]},
                _, applyBlockMeta[essayProseCells[block], block]
            ],
            data["blocks"]]],
        StyleDefinitions -> $blogStyleSheet, LightDark -> $lightDark, TaggingRules -> <|"BlogEssay" -> rules|>
    ]]

(* === Presentation ===
   A slide show of the front end's Presenter Tools, as its own CreatePresentation makes one:
   each slide is a group that a "SlideShowNavigationBar" cell opens, and the theme is one of
   its stylesheets. A level-1 heading starts a slide and is its "Section"; a "---" starts one
   without a heading. The first slide is the cover: its heading is the "Title", or the front
   matter's Name where it has none, over the front matter's Subtitle, Author and Date.

   The code of all slides is evaluated in one context, in order. "#| collapse: input" shows a
   figure without its code, and "#| role: setup" is a closed initialization cell of
   definitions. A quote that opens with "[!NOTE]" is a note to the speaker: its blocks are
   "SideNote" cells, which the presenter's notes window shows and a presented slide does not.

   The stylesheet magnifies a slide with its window, whose width is always 684 points, so a
   16:9 slide is 385 points high. *)
$presenterThemes = {"Default", "Aqua", "Carbon", "Facet", "Garnet", "Sky"}
$slideRoles = {"setup"}

(* the entry of known that a value names in any case, or None after a message *)
slideChoice[value_String, kind_String, known_List] := With[{found = SelectFirst[known, ToLowerCase[#] === ToLowerCase[value] &, None]},
    If[found === None && value =!= "", Message[MarkdownToNotebook::slides, value, kind, StringRiffle[known, ", "]]];
    found]
slideText[options_, key_String] := With[{v = Lookup[options, key, ""]}, StringTrim[If[StringQ[v], v, ToString[v]]]]

slideStartQ[block_] := block["Type"] === "Separator" || block["Type"] === "Heading" && block["Level"] === 1

(* the blocks of each slide; a "---" is no block of its own, so one before a heading, or at
   the end, makes no empty slide *)
slideBlocks[blocks_List] := DeleteCases[
    DeleteCases[KeyValuePattern["Type" -> "Separator"]] /@ Split[blocks, ! slideStartQ[#2] &],
    {}]

slideHeaderCells[meta_, heading_List] := With[{
    subtitle = slideText[meta, "Subtitle"],
    author = StringRiffle[DeleteCases[{slideText[meta, "Author"], slideText[meta, "Date"]}, ""], " \[Bullet] "]},
    Join[
        If[heading =!= {}, heading, With[{name = slideText[meta, If[slideText[meta, "Title"] === "", "Name", "Title"]]}, If[name === "", {}, {Cell[headingText[name], "Title"]}]]],
        If[subtitle === "", {}, {Cell[TextData @ inlineTextData[subtitle], "Subtitle"]}],
        If[author === "", {}, {Cell[TextData @ inlineTextData[author], "Subsubtitle"]}]
    ]]

speakerNoteQ[block_] := block["Type"] === "Quote" &&
    StringStartsQ[StringTrim[First[Lookup[block, "Lines", {""}], ""]], "[!NOTE]", IgnoreCase -> True]
speakerNoteCells[block_] := With[{
    text = StringTrim[StringReplace[StringRiffle[block["Lines"], "\n"], StartOfString ~~ Whitespace ... ~~ "[!NOTE]" -> "", IgnoreCase -> True]]},
    Replace[Catenate[slideBlockCells /@ parseBlocks[text]], {
        Cell[TextData[t_], "Item" | "Subitem" | "Subsubitem" | "ItemNumbered", ___] :> Cell[TextData[Flatten[{"\[Bullet] ", t}]], "SideNote"],
        Cell[content_, "Input" | "Program", ___] :> Cell[content, "SideCode"],
        Cell[content_, _String, ___] :> Cell[content, "SideNote"]
    }, {1}]]

(* a slide's outputs outlive the evaluation: a Manipulate calls the document's functions, so
   its symbols go from the document's own context to the notebook's *)
slideContext[cells_] := cells /. s_Symbol /; StringStartsQ[Context[s], "MTNB$"] :>
    With[{new = Symbol[StringReplace[Context[s], StartOfString ~~ Except["`"] .. ~~ "`" -> "$CellContext`"] <> SymbolName[Unevaluated[s]]]}, new /; True]

slideCodeCells[block_] := With[{role = slideChoice[slideText[Lookup[block, "Options", <||>], "role"], "cell role", $slideRoles]},
    Which[
        role === "setup", {Cell[BoxData[inputBoxes[block["Code"]]], "Input", InitializationCell -> True, CellOpen -> False]},
        executableQ[block], slideContext[withoutCellLabel /@ exampleIOFor[block, 1]],
        (* an Input cell alone does not say that "#| eval: false" keeps its code from running *)
        True, withCellFlag[block, {Replace[nonExecutableCell[block],
            Cell[code_, "Input", opts___] /; codeBlockQ[block] :> Cell[code, "Input", opts, TaggingRules -> <|"Presentation" -> <|"Evaluate" -> False|>|>]]}]
    ]]

slideBlockCells[block_] := Which[
    block["Type"] === "Code", slideCodeCells[block],
    speakerNoteQ[block], speakerNoteCells[block],
    block["Type"] === "Heading", {Cell[headingText[block["Text"]], Lookup[<|1 -> "Section", 2 -> "Subsection"|>, block["Level"], "Subsubsection"]]},
    (* the presenter stylesheets have no "TableText", so a table's text would be in the code font *)
    block["Type"] === "Table", essayProseCells[block] /. Cell[text_, "TableText", opts___] :> Cell[text, "Text", opts],
    True, essayProseCells[block]
]

slideCells[blocks_List] := Catenate[applyBlockMeta[slideBlockCells[#], #] & /@ blocks]
coverCells[meta_, blocks_List] := With[{heading = TakeWhile[blocks, slideStartQ]},
    Join[slideHeaderCells[meta, slideCells[heading] /. "Section" -> "Title"], slideCells[Drop[blocks, Length[heading]]]]]

slideGroup[cells_List, first___] := Cell[CellGroupData[Prepend[cells, Cell["", "SlideShowNavigationBar", first, CellTags -> "SlideShowHeader"]], Open]]

presentationNotebook[data_] := With[{
    slides = Replace[slideBlocks[data["blocks"]], {} -> {{}}],
    theme = Replace[slideChoice[slideText[data["meta"], "Theme"], "theme", $presenterThemes], None -> "Default"]},
    Notebook[
        Prepend[slideGroup[slideCells[#]] & /@ Rest[slides], slideGroup[coverCells[data["meta"], First[slides]], "FirstSlide"]],
        WindowSize -> {1280, 720},
        StyleDefinitions -> With[{file = theme <> ".nb"}, FrontEnd`FileName[{"PresenterTools"}, file, CharacterEncoding -> "UTF-8"]],
        ScreenStyleEnvironment -> "Slideshow Working",
        TaggingRules -> <|"PresenterSettings" -> <|"ShowNavigationBar" -> False, "SlideBreakStyles" -> {}, "ShowSlideBreaks" -> True,
            "Theme" -> <|"ThemeName" -> theme, "FontSetName" -> theme, "ColorSetName" -> theme|>|>|>
    ]]

(* === reference-subtype page builders ===
   The documentation system has reference page types beyond Symbol / Guide /
   TechNote: Format, ServiceConnection, Device, Interpreter, Entity, Character,
   Message, and Program pages (plus the Workflow / WorkflowGuide pages below).
   DocumentationTools ships no authoring template for any of them, so the
   authoring notebook is synthesized natively: the Categorization / Keywords
   metadata block, the type's title decoration, the body sections mapped from
   `## headings` to the type's section cell styles, the frontmatter link
   sections, and the examples group. The cell shapes mirror the corresponding
   DocuTools *BaseTemplate.nb authoring templates and the built pages shipped in
   the system documentation; every style referenced resolves in the shipped
   Reference.nb stylesheet, which the produced notebook uses as its
   StyleDefinitions. DocumentationBuild renames the generic content styles to
   the page-type forms at build time (Notes -> FormatNotes / ProgramNotes /
   ..., ObjectNameAlt -> ProgramName, ...), so the authored page carries the
   GENERIC styles plus the type-specific SECTION and title styles - the same
   split the DocuTools templates use. *)

$referenceStyleDefinitions = FrontEnd`FileName[{"Wolfram"}, "Reference.nb", CharacterEncoding -> "UTF-8"]

(* the Documentation/English subdirectory each doc template's built page ships
   in, for build scripts laying out a paclet (the URI kind is the matching
   PacletManager mapping: ReferencePages/Formats <-> ref/format, ... ). *)
$docTemplateDirectories = <|
    "Symbol" -> {"ReferencePages", "Symbols"},
    "Guide" -> {"Guides"},
    "TechNote" -> {"Tutorials"},
    "Overview" -> {"Tutorials"},
    "Format" -> {"ReferencePages", "Formats"},
    "ServiceConnection" -> {"ReferencePages", "Services"},
    "Device" -> {"ReferencePages", "Devices"},
    "Interpreter" -> {"ReferencePages", "Interpreters"},
    "Entity" -> {"ReferencePages", "Entities"},
    "Character" -> {"ReferencePages", "Characters"},
    "Message" -> {"ReferencePages", "Messages"},
    "Program" -> {"ReferencePages", "Programs"},
    "Workflow" -> {"Workflows"},
    "WorkflowGuide" -> {"WorkflowGuides"}
|>

(* the closed Categorization + Keywords groups every authoring template carries;
   the same CellLabel-keyed rows fillCategorization fills on the shipped
   templates, here synthesized directly from the frontmatter. *)
docMetaCells[entityType_String, meta_] := {
    Cell[CellGroupData[Join[
        {Cell["Categorization", "CategorizationSection"],
         Cell[entityType, "Categorization", CellLabel -> "Entity Type"]},
        If[Lookup[meta, "Paclet", ""] =!= "", {Cell[meta["Paclet"], "Categorization", CellLabel -> "Paclet Name"]}, {}],
        If[Lookup[meta, "Context", ""] =!= "", {Cell[meta["Context"], "Categorization", CellLabel -> "Context"]}, {}],
        If[Lookup[meta, "URI", ""] =!= "", {Cell[meta["URI"], "Categorization", CellLabel -> "URI"]}, {}]
    ], Closed]],
    With[{kw = asList @ Lookup[meta, "Keywords", {}]},
        If[kw === {}, Nothing,
            Cell[CellGroupData[Join[
                {Cell["Keywords", "KeywordsSection"]},
                Map[Cell[#, "Keywords"] &, kw]
            ], Closed]]
        ]
    ]
}

(* a quoted title: the name wrapped in literal straight quotes (each its own
   InterpreterTitleQuotes inline cell) followed by a parenthesized subtitle -
   the shape ServiceConnection / Device / Interpreter pages use. *)
quotedTitleCell[name_String, subtitle_String, subtitleStyle_String] := Cell[TextData[{
    Cell["\"", "InterpreterTitleQuotes"], name, Cell["\"", "InterpreterTitleQuotes"],
    " ", Cell["(" <> subtitle <> ")", subtitleStyle]
}], "ObjectNameAlt"]

(* per-type title cells. Device keeps the DocuTools template's separate
   DeviceSubtitle cell; Format appends the gray FilenameExtension when the
   frontmatter carries `Extension: .xyz`; Character emits the glyph grid
   (TraditionalForm / StandardForm at 72pt) over a raw-string CharacterName -
   DocumentationBuild extracts the title with a _String pattern, so the name
   cell must NOT be TextData-wrapped. *)
refTitleCells["Format", meta_, name_] := With[{ext = Lookup[meta, "Extension", ""]},
    {If[ext === "",
        Cell[name, "ObjectNameAlt"],
        Cell[TextData[{name <> " ", StyleBox["(" <> ext <> ")", "FilenameExtension"]}], "ObjectNameAlt"]]}
]
refTitleCells["ServiceConnection", meta_, name_] := {quotedTitleCell[name, "Service Connection", "ServiceSubtitle"]}
(* the device subtitle rides INSIDE the title cell (the shape the built pages
   use), so the ObjectNameAlt cell stays the single head of the title group *)
refTitleCells["Device", meta_, name_] := {Cell[
    TextData[Join[
        {Cell["\"", "InterpreterTitleQuotes"], name, Cell["\"", "InterpreterTitleQuotes"], " "},
        With[{sub = Lookup[meta, "Subtitle", ""]},
            If[sub === "", {}, {Cell["(" <> sub <> ")", "DeviceSubtitle"]}]]
    ]], "ObjectNameAlt"]}
refTitleCells["Interpreter", meta_, name_] := {quotedTitleCell[name, "Interpreter Type", "InterpreterSubtitle"]}
refTitleCells["Entity", meta_, name_] := {Cell[name, "ObjectNameAlt"]}
refTitleCells["Character", meta_, name_] := With[{ch = Lookup[meta, "Character", name]},
    {Cell[BoxData[GridBox[{{StyleBox[ch, "TradFormChar"], StyleBox[ch, "StandFormChar"]}},
         GridBoxAlignment -> {"Columns" -> {{Center}}}]], "CharacterImage"],
     Cell[ch, "CharacterName"]}
]
refTitleCells["Message", meta_, name_] := {Cell[name, "ObjectName"]}
refTitleCells["Program", meta_, name_] := {Cell[name, "ObjectNameAlt"]}
refTitleCells[_, meta_, name_] := {Cell[name, "ObjectNameAlt"]}

(* markdown `## heading` -> the type's section cell style; keys are
   sectionKey-normalized. A heading not in the map takes the type's default
   (custom sections are normal on these pages - a Program page's extra
   ALL-CAPS sections, a service's request groups). *)
$refSubtypeConfig = <|
    "Format" -> <|
        "EntityType" -> "Format",
        "AbstractStyle" -> "Usage",
        "DefaultSectionStyle" -> "ImportExportSection",
        "SectionStyles" -> <|
            "background and context" -> "FormatBackground",
            "import and export" -> "ImportExportSection",
            "notebook interface" -> "NotebookInterfaceSection",
            "import elements" -> "ElementsSection",
            "export elements" -> "ExportElementsSection",
            "options" -> "OptionsSection",
            "import options" -> "ImportOptionsSection",
            "export options" -> "ExportOptionsSection"|>
    |>,
    "ServiceConnection" -> <|
        "EntityType" -> "Service Connection",
        "AbstractStyle" -> "ServiceAbstract",
        "DefaultSectionStyle" -> "ServiceSubsection",
        "SectionStyles" -> <||>,
        "SubsectionStyle" -> "GuideFunctionsSubsection"
    |>,
    "Device" -> <|
        "EntityType" -> "Device Connection",
        "AbstractStyle" -> "DeviceAbstract",
        "DefaultSectionStyle" -> "DeviceSubsection",
        "SectionStyles" -> <||>
    |>,
    "Interpreter" -> <|
        "EntityType" -> "Interpreter",
        "AbstractStyle" -> "Usage",
        "DefaultSectionStyle" -> "InterpreterSection",
        "SectionStyles" -> <||>,
        "ExtraLinkSections" -> {{"RelatedInterpreters", "RelatedInterpreterSection", "Related Interpreters", "RelatedInterpreters", "ref/interpreter"}}
    |>,
    "Entity" -> <|
        "EntityType" -> "Entity",
        "AbstractStyle" -> "EntityAbstract",
        "BuildAbstractStyle" -> "TextUsage",
        "DefaultSectionStyle" -> "EntitySection",
        "SectionStyles" -> <||>,
        "ExtraLinkSections" -> {
            {"RelatedEntities", "RelatedEntitySection", "Related Entity Types", "RelatedEntities", "ref/entity"},
            {"RelatedInterpreters", "RelatedInterpreterSection", "Related Interpreters", "RelatedInterpreters", "ref/interpreter"}}
    |>,
    "Character" -> <|
        "EntityType" -> "Character Name",
        "AbstractStyle" -> "Notes",
        "DefaultSectionStyle" -> "Section",
        "SectionStyles" -> <||>
    |>,
    "Message" -> <|
        "EntityType" -> "Message",
        "AbstractStyle" -> "Notes",
        "DefaultSectionStyle" -> "Section",
        "SectionStyles" -> <||>
    |>,
    "Program" -> <|
        "EntityType" -> "Program",
        "AbstractStyle" -> "Usage",
        "DefaultSectionStyle" -> "ProgramSection",
        "SectionStyles" -> <||>,
        "SubsectionStyle" -> "ProgramSubsection"
    |>
|>

(* the frontmatter link sections every subtype page understands; each entry is
   {frontmatter key, section cell style, section title, item cell style, link
   kind}. kind None marks external links ([label](url) markdown, rendered by
   inlineTextData as hyperlink ButtonBoxes). *)
$refCommonLinkSections = {
    {"SeeAlso", "SeeAlsoSection", "See Also", "SeeAlso", "ref"},
    {"RelatedTutorials", "TutorialsSection", "Tech Notes", "Tutorials", "tutorial"},
    {"RelatedWorkflows", "RelatedWorkflowsSection", "Related Workflows", "RelatedWorkflows", "workflow"},
    {"RelatedGuides", "MoreAboutSection", "Related Guides", "MoreAbout", "guide"},
    {"Links", "RelatedLinksSection", "Related Links", "RelatedLinks", None}
}

refLinkSectionCells[meta_, linkSections_] := Block[{paclet = Lookup[meta, "Paclet", ""]},
    Catenate @ Map[
        Function[{spec},
            With[{names = asList @ Lookup[meta, spec[[1]], {}]},
                If[ names === {}, {},
                    {Cell[CellGroupData[Join[
                        {Cell[spec[[3]], spec[[2]]]},
                        If[ spec[[5]] === None,
                            Map[Cell[TextData @ inlineTextData[#], spec[[4]]] &, names],
                            {linkRowCell[names, spec[[4]], paclet, spec[[5]]]}
                        ]
                    ], Open]]}
                ]
            ]
        ],
        linkSections
    ]
]

(* body-section content: prose / lists / tables as Notes-context cells (the
   authored form the DocuTools templates use; DocumentationBuild renames them
   to the type's *Notes styles), a `---` rule as the WeakDivider that separates
   an import group from an export group, and code as evaluated Input / Output
   pairs. $refCounter is dynamically scoped from the page builder's Block so
   In / Out numbering runs through all body sections. A Program page's
   `- <code>form</code> -- text` bullets split into the ProgramCodeText +
   ProgramNameNotes pair of the man-page layout; its foreign-language fences
   become ProgramInput cells. *)
programPairCells[item_String] := With[{
    m = StringCases[item, StartOfString ~~ "`" ~~ c__ ~~ "`" ~~ Whitespace ~~ "--" ~~ Whitespace ~~ d__ ~~ EndOfString :> {c, d}]
},
    If[ m === {},
        {Cell[TextData @ inlineTextData[item], "Notes"]},
        {Cell[m[[1, 1]], "ProgramCodeText"],
         Cell[TextData @ inlineTextData[m[[1, 2]]], "ProgramNameNotes"]}
    ]
]

refSectionContent[type_String, blocks_, subsectionStyle_String] := Catenate @ Map[
    Function[{block},
        Switch[block["Type"],
            "Heading",
                {Cell[headingText[block["Text"]], subsectionStyle]},
            "Prose",
                applyBlockMeta[{Cell[TextData @ inlineTextData[block["Text"]], "Notes"]}, block],
            "List",
                applyBlockMeta[
                    If[ type === "Program",
                        Catenate @ Map[programPairCells, block["Items"]],
                        listItemCells[block, "Notes"]
                    ], block],
            "Table",
                applyBlockMeta[{tableCell[block]}, block],
            "Quote",
                applyBlockMeta[quoteBlockCells[block], block],
            "MathBlock",
                applyBlockMeta[{mathBlockCell[block["Text"]]}, block],
            "Image",
                applyBlockMeta[{imageCell[block]}, block],
            "Separator",
                {Cell["", "WeakDivider"]},
            "Code",
                If[ executableQ[block],
                    $refCounter++; applyBlockMeta[exampleIOFor[block, $refCounter], block],
                    applyBlockMeta[withCellFlag[block,
                        {If[ type === "Program" && ! MemberQ[{"wl", "wolfram", "mathematica"}, block["Lang"]],
                            Cell[block["Code"], "ProgramInput"],
                            nonExecutableCell[block]]}], block]
                ],
            _, {}
        ]
    ],
    blocks
]

(* split the block stream into ordered {heading | None, blocks} section chunks:
   Split starts a new run at every level-2 heading, the H1 (the page title -
   the frontmatter Name renders it) is dropped, and content before the first H2
   is the intro chunk. *)
refSectionChunks[blocks_] := Map[
    If[ #[[1]]["Type"] === "Heading" && #[[1]]["Level"] === 2,
        {#[[1]], Rest[#]},
        {None, #}
    ] &,
    Split[
        DeleteCases[blocks, b_ /; b["Type"] === "Heading" && b["Level"] === 1],
        ! (#2["Type"] === "Heading" && #2["Level"] === 2) &
    ]
]

(* The abstract-flavored section titles: their content lands in the type's
   abstract style directly under the title instead of opening a body section.
   "Background & Context" belongs here for a Format page: on a built page that
   heading is the USAGE block (DocumentationBuild wraps the usage cells in its
   own FormatBackground section), so authoring it as a section too produced a
   duplicate the build relocated to the bottom of the page. *)
$refAbstractKeys = {"abstract", "usage", "basic description", "description", "background and context"}

(* the section titles that open the examples group; "basic examples" is the
   form a NotebookToMarkdown twin emits for the PrimaryExamplesSection cell,
   so accepting it keeps the round-trip a fixpoint. *)
$refExamplesKeys = {"examples", "basic examples", "more examples"}

(* Nest a flat cell run into the CellGroupData tree DocumentationBuild needs.
   levelOf gives each cell its outline level (1 = section, 2 = subsection, ...;
   Infinity = ordinary content); a cell of level n opens a group that swallows
   every following cell of deeper level. The build reads section extent from that
   nesting: a flat cell run is swept into whichever section group follows it,
   the same grouping requirement groupPrimaryExamples meets for the examples. *)
nestCells[{}, _] := {}
nestCells[cells_List, levelOf_] := Block[{first = First[cells], lvl, children},
    lvl = levelOf[first];
    If[ lvl === Infinity,
        Prepend[nestCells[Rest[cells], levelOf], first],
        children = TakeWhile[Rest[cells], levelOf[#] > lvl &];
        Prepend[
            nestCells[Drop[cells, 1 + Length[children]], levelOf],
            Cell[CellGroupData[Prepend[nestCells[children, levelOf], first], Open]]
        ]
    ]
]

(* the outline level of a cell, given the styles that open a level *)
styleLevelFunction[levels_List] := Function[cell,
    Replace[cell, {
        Cell[_, s_String, ___] :> Replace[FirstPosition[levels, l_List /; MemberQ[l, s], None, {1}],
            {{i_Integer} :> i, _ -> Infinity}],
        _ -> Infinity
    }]
]

(* one chunk -> its cells, tagged by role so the assembly can order
   abstract / body / examples without growing lists imperatively *)
(* A subtype page's "## Examples" has the Symbol page's shape: the examples before the
   first section heading form the primary group, and every other section is its own
   ExampleSection group under a "More Examples" (ExtendedExamplesSection) group.
   DocumentationBuild wraps the whole primary group as "Basic Examples", so a section
   inside that group would nest under Basic Examples and count as one example. A
   "### Basic Examples" heading names the primary group itself and is dropped: the
   build supplies that title, and keeping ours would render it twice. The
   section level is the shallowest heading in the section, so deeper headings stay
   inside their section as its own subsections. *)
exampleSectionCell[title_String] :=
    Cell[BoxData[InterpretationBox[Cell[title, "ExampleSection"], $Line = 0; Null]], "ExampleSection"]
(* a plain header: the Symbol template's own header draws its opener button with
   the MoreInfoOpenerButtonTemplate TemplateBox, which only the Symbol page's
   FunctionPageStylesExt.nb defines, so on these Reference.nb pages it would
   render as an unknown-template box beside the title *)
$extendedExamplesHeader = Cell["More Examples", "ExtendedExamplesSection", CellTags -> "ExtendedExamples"]

refExampleGroups[blocks_List] := Module[{heads, lvl, cuts, runs, primary, extended},
    heads = Select[blocks, #["Type"] === "Heading" &];
    lvl = If[heads === {}, None, Min[#["Level"] & /@ heads]];
    (* split before each section-level heading; a leading run has no heading *)
    cuts = Flatten @ Position[blocks, b_ /; b["Type"] === "Heading" && b["Level"] === lvl, {1}, Heads -> False];
    runs = If[cuts === {}, {blocks},
        DeleteCases[MapThread[blocks[[#1 ;; #2]] &, {Prepend[cuts, 1], Append[cuts - 1, Length[blocks]]}], {}]];
    primary = Catenate @ Select[runs,
        First[#]["Type"] =!= "Heading" || First[#]["Level"] =!= lvl || sectionKey[First[#]["Text"]] === "basic examples" &];
    primary = DeleteCases[primary, b_ /; b["Type"] === "Heading" && b["Level"] === lvl];
    extended = Select[runs,
        First[#]["Type"] === "Heading" && First[#]["Level"] === lvl && sectionKey[First[#]["Text"]] =!= "basic examples" &];
    Join[
        {Cell[CellGroupData[Join[
            {Cell["Examples", "PrimaryExamplesSection", CellTags -> "PrimaryExamplesSection"]},
            exampleContent[primary, "ExampleText"]], Open]]},
        If[ extended === {}, {},
            {Cell[CellGroupData[Join[
                {$extendedExamplesHeader},
                Map[Cell[CellGroupData[
                    Prepend[exampleContent[Rest[#], "ExampleText"], exampleSectionCell[First[#]["Text"]]],
                    Open]] &, extended]], Open]]}]
    ]
]

refChunkCells[type_String, cfg_, subStyle_String, {heading_, blocks_}] := Block[{
    key = If[heading === None, "", sectionKey[heading["Text"]]]
},
    Which[
        heading === None || MemberQ[$refAbstractKeys, key],
            "abstract" -> Catenate @ Map[
                Function[{b}, Switch[b["Type"],
                    "Prose", applyBlockMeta[{Cell[TextData @ inlineTextData[b["Text"]], cfg["AbstractStyle"]]}, b],
                    (* abstract bullets stay in the abstract style (a Format
                       page's Background & Context bullets are usage lines) *)
                    "List", listItemCells[b, cfg["AbstractStyle"]],
                    _, refSectionContent[type, {b}, subStyle]
                ]],
                blocks],
        MemberQ[$refExamplesKeys, key],
            "examples" -> refExampleGroups[blocks],
        True,
            "body" -> Join[
                {Cell[headingText[heading["Text"]], Lookup[cfg["SectionStyles"], key, cfg["DefaultSectionStyle"]]]},
                refSectionContent[type, blocks, subStyle]
            ]
    ]
]

(* DocumentationBuild takes every cell of the title's group but the title and a Usage cell as the
   page's notes, a closed "Details" section, except the one cell its build style marks: an Entity
   page's TextUsage cell, which it makes the page's EntityAbstract under the title. The abstract's
   first cell carries that style after its own, which the authoring stylesheet draws. *)
buildAbstractCells[cells_List, cfg_] := With[{
    extra = Lookup[cfg, "BuildAbstractStyle", None],
    pos = FirstPosition[cells, Cell[_, cfg["AbstractStyle"], ___], None, {1}]
},
    If[ extra === None || pos === None, cells, MapAt[Insert[#, extra, 3] &, cells, pos]]
]

refSubtypeNotebook[type_String, data_] := Block[{
    meta = data["meta"], cfg = $refSubtypeConfig[type], name, subStyle,
    tagged, sectionStyles, $refCounter = 0
},
    name = Lookup[meta, "Name", Lookup[meta, "Title", ""]];
    subStyle = Lookup[cfg, "SubsectionStyle", "Subsection"];
    tagged = Block[{$nestedBaseMargins = <|"Notes" -> $referenceNotesMargins|>},
        Map[refChunkCells[type, cfg, subStyle, #] &, refSectionChunks[data["blocks"]]]];
    sectionStyles = Append[Values[cfg["SectionStyles"]], cfg["DefaultSectionStyle"]];
    setDocMetadata[
        Notebook[Join[
            docMetaCells[cfg["EntityType"], meta],
            (* the title cell heads a group holding the abstract - the shape the
               authoring templates use (GROUP ObjectNameAlt > ServiceAbstract;
               a Character page's CharacterImage heads and CharacterName sits
               inside it) *)
            {Cell[CellGroupData[Join[
                refTitleCells[type, meta, name],
                buildAbstractCells[Catenate @ Cases[tagged, ("abstract" -> cells_) :> cells], cfg]
            ], Open]]},
            (* each body section is its own group, subsections nested inside *)
            nestCells[
                Catenate @ Cases[tagged, ("body" -> cells_) :> cells],
                styleLevelFunction[{sectionStyles, {subStyle}}]],
            Catenate @ Cases[tagged, ("examples" -> cells_) :> cells],
            refLinkSectionCells[meta, Join[$refCommonLinkSections, Lookup[cfg, "ExtraLinkSections", {}]]]
        ], StyleDefinitions -> $referenceStyleDefinitions, LightDark -> "Light"],
        meta, cfg["EntityType"]
    ]
]

(* === Workflow / WorkflowGuide page builders ===
   A Workflow page is a numbered step-by-step procedure: the WorkflowStep style
   renders its own circled counter (reset by every WorkflowHeader), so steps
   are authored as plain `### heading` cells with NO literal numbers. Markdown
   mapping: `## X` -> WorkflowHeader (a step-group header, which restarts the
   counter), `### X` -> WorkflowStep, prose -> WorkflowText, `> note` ->
   WorkflowParenthetical, `---` -> WorkflowDelimiter, code -> evaluated
   Input / Output. The footer link sections use the authoring styles (SeeAlso
   here means related WORKFLOWS; RelatedFunctions carries the symbol links).

   No markdown maps to WorkflowPlatform: the Desktop / Cloud / Mobile platform
   tabs are a multi-platform authoring device whose cell is a platform ICON
   (a GraphicsBox) plus StyleBox[name, "WorkflowPlatform"], which the build's
   workflow finisher rewrites into a Dynamic CellOpen keyed to the notebook's
   "SelectedPlatform" tagging rule. A plain text cell in that style is not
   recognized and the finisher drops the whole platform group - so a
   single-platform page simply does not open one. *)

(* every prose block before the first level-2 heading, joined - a workflow
   page's lead paragraphs are its description. All of them belong in the
   WorkflowDescription cell: DocumentationBuild's workflow assembly stops at
   the first cell it does not expect between the description and the opening
   platform / step group, silently dropping the rest of the page. *)
leadingProse[blocks_] := StringRiffle[
    Cases[
        TakeWhile[blocks, ! (#["Type"] === "Heading" && #["Level"] === 2) &],
        b_ /; b["Type"] === "Prose" :> b["Text"]],
    " "]

workflowNotebook[data_] := Block[{meta = data["meta"], name, lead, desc, bodyBlocks, body, counter = 0},
    name = Lookup[meta, "Title", Lookup[meta, "Name", ""]];
    (* the visible blurb is the lead prose when the page has any (the
       frontmatter Description still carries the metadata summary); a page with
       no lead paragraph falls back to that Description. Either way no prose is
       left stranded ahead of the first step group. *)
    lead = leadingProse[data["blocks"]];
    desc = If[lead === "", Lookup[meta, "Description", ""], lead];
    (* drop the prose from the LEADING run only (everything before the first
       level-2 heading); prose further down belongs to its step *)
    bodyBlocks = With[{
        split = TakeDrop[data["blocks"],
            LengthWhile[data["blocks"], ! (#["Type"] === "Heading" && #["Level"] === 2) &]]
    },
        Join[DeleteCases[First[split], b_ /; b["Type"] === "Prose"], Last[split]]
    ];
    body = Catenate @ Map[
        Function[{b},
            Switch[b["Type"],
                "Heading",
                    Which[
                        b["Level"] <= 1, {},
                        b["Level"] === 2, {Cell[headingText[b["Text"]], "WorkflowHeader"]},
                        True, {Cell[headingText[b["Text"]], "WorkflowStep"]}
                    ],
                "Prose", applyBlockMeta[{Cell[TextData @ inlineTextData[b["Text"]], "WorkflowText"]}, b],
                "List", applyBlockMeta[listItemCells[b, "WorkflowText"], b],
                "Quote", applyBlockMeta[{Cell[TextData @ inlineTextData[b["Text"]], "WorkflowParenthetical"]}, b],
                "Separator", {Cell["", "WorkflowDelimiter"]},
                "Table", applyBlockMeta[{tableCell[b]}, b],
                "MathBlock", applyBlockMeta[{mathBlockCell[b["Text"]]}, b],
                "Image", applyBlockMeta[{imageCell[b]}, b],
                "Code",
                    If[ executableQ[b],
                        counter++; applyBlockMeta[exampleIOFor[b, counter], b],
                        applyBlockMeta[withCellFlag[b, {nonExecutableCell[b]}], b]
                    ],
                _, {}
            ]
        ],
        bodyBlocks
    ];
    (* a workflow page nests EVERYTHING under its title group: the description,
       the platform / step-header / step groups (step counters reset per group),
       and the footer link sections *)
    setDocMetadata[
        Notebook[Join[
            docMetaCells["Workflow", meta],
            {Cell[CellGroupData[Join[
                {Cell[name, "WorkflowTitle"]},
                If[desc === "", {}, {Cell[TextData @ inlineTextData[desc], "WorkflowDescription"]}],
                nestCells[body, styleLevelFunction[{{"WorkflowHeader"}, {"WorkflowStep"}}]],
                refLinkSectionCells[meta, {
                    {"SeeAlso", "SeeAlsoSection", "See Also", "SeeAlso", "workflow"},
                    {"RelatedFunctions", "RelatedFunctionsSection", "Related Functions", "RelatedFunctions", "ref"},
                    {"RelatedGuides", "RelatedGuidesSection", "Related Guides", "RelatedGuides", "guide"},
                    {"RelatedTutorials", "TechNotesSection", "Tech Notes", "TechNotes", "tutorial"},
                    {"Links", "RelatedLinksSection", "Related Links", "RelatedLinks", None}
                }]
            ], Open]]}
        ], StyleDefinitions -> $referenceStyleDefinitions, LightDark -> "Light"],
        meta, "Workflow"
    ]
]

(* A WorkflowGuide is a curated index of workflow pages: `## X` ->
   WorkflowGuideSection, each `- [label](target)` bullet -> a WorkflowGuideEntry
   link, `---` -> WorkflowGuideDelimiter, prose -> WorkflowGuideText. An empty
   target infers the workflow kind (paclet:<paclet>/workflow/<label>, spaces
   dropped from the page name); an explicit target is used verbatim, gaining
   the paclet: scheme when it is a bare URI. A plain-text bullet stays a plain
   entry. *)
workflowGuideEntryCell[item_String, paclet_String] := Block[{
    m = StringCases[StringTrim[item],
        StartOfString ~~ "[" ~~ label : Shortest[Except["]"] ..] ~~ "](" ~~ url : Shortest[Except[")"] ...] ~~ ")" ~~ EndOfString :> {label, url}, 1]
},
    If[ m === {},
        Cell[TextData @ inlineTextData[item], "WorkflowGuideEntry"],
        With[{label = m[[1, 1]], url = m[[1, 2]]},
            Cell[TextData[{ButtonBox[label, BaseStyle -> "Link",
                ButtonData -> Which[
                    url === "",
                        "paclet:" <> If[paclet === "", "", paclet <> "/"] <> "workflow/" <> StringReplace[label, " " -> ""],
                    StringStartsQ[url, "paclet:" | "http"],
                        url,
                    True,
                        "paclet:" <> url
                ]]}], "WorkflowGuideEntry"]
        ]
    ]
]

workflowGuideNotebook[data_] := Block[{meta = data["meta"], name, paclet, body},
    name = Lookup[meta, "Title", Lookup[meta, "Name", ""]];
    paclet = Lookup[meta, "Paclet", ""];
    body = Catenate @ Map[
        Function[{b},
            Switch[b["Type"],
                "Heading", If[b["Level"] <= 1, {}, {Cell[headingText[b["Text"]], "WorkflowGuideSection"]}],
                "Prose", applyBlockMeta[{Cell[TextData @ inlineTextData[b["Text"]], "WorkflowGuideText"]}, b],
                "List", applyBlockMeta[Map[workflowGuideEntryCell[#, paclet] &, b["Items"]], b],
                "Separator", {Cell["", "WorkflowGuideDelimiter"]},
                _, {}
            ]
        ],
        data["blocks"]
    ];
    (* like a workflow page, everything nests under the title group *)
    setDocMetadata[
        Notebook[Join[
            docMetaCells["Workflow Guide", meta],
            {Cell[CellGroupData[Join[
                {Cell[name, "WorkflowGuideTitle"]},
                nestCells[body, styleLevelFunction[{{"WorkflowGuideSection"}}]],
                refLinkSectionCells[meta, {
                    {"RelatedWorkflowGuides", "WorkflowGuideRelatedWorkflowGuidesSection", "Related Workflow Guides", "WorkflowGuideRelatedWorkflowGuide", "workflowguide"},
                    {"RelatedGuides", "WorkflowGuideRelatedGuidesSection", "Related Guides", "WorkflowGuideRelatedGuide", "guide"},
                    {"Links", "WorkflowGuideRelatedLinksSection", "Related Links", "WorkflowGuideRelatedLink", None}
                }]
            ], Open]]}
        ], StyleDefinitions -> $referenceStyleDefinitions, LightDark -> "Light"],
        meta, "Workflow Guide"
    ]
]

(* === template registry === *)

(* the Paclet template also wraps its directory / main-guide / context metadata
   in TemplateExpression / TemplateIf (not plain TemplateSlot). Those resolve to
   raw values (strings, Missing, or boxes), not cells, so they are evaluated in a
   first pass; CheckDefinitionNotebook flags any left unresolved. *)
rawSlotValue[name_String, opts_List, meta_] := Block[{def = FirstCase[opts, (DefaultValue -> v_) :> v, Missing[]]},
    Switch[name,
        "PacletDirectoryType", If[MissingQ[def], "Notebook", def],
        "Context", Lookup[meta, "Context", If[MissingQ[def], "MyPublisherID`MyPaclet`", def]],
        "MainGuidePageString", Lookup[meta, "MainGuide", def],
        (* The Paclet template's license control is a radio group with five
           known IDs ("MIT", "Apache-2.0", "CC0-1.0", "None", "Other") plus a
           free-text input that activates when "Other" is the selected radio.
           Frontmatter License: <something> can be any of:
           - a known-radio ID (MIT / Apache-2.0 / CC0-1.0 / None / Other)
             -> SelectedLicenseID picks that radio, SpecifiedLicenseID stays
             at the template's default;
           - any other string (e.g. "GPL-3.0-or-later", "BSD-3-Clause", a
             custom phrasing) -> SelectedLicenseID points at the "Other"
             radio and SpecifiedLicenseID carries the verbatim string, so
             the free-text input fills correctly in the FE.
           Without the second branch a non-radio License silently vanishes:
           SelectedLicenseID gets a string no radio matches (none lights up)
           and SpecifiedLicenseID is left at its default Null. *)
        "SelectedLicenseID", If[
            KeyExistsQ[meta, "License"],
            If[ MatchQ[meta["License"], "MIT" | "Apache-2.0" | "CC0-1.0" | "None" | "Other"],
                meta["License"],
                "Other"
            ],
            def
        ],
        "SpecifiedLicenseID", Block[{lic = Lookup[meta, "License", Missing[]]},
            If[ StringQ[lic] && ! MatchQ[lic, "MIT" | "Apache-2.0" | "CC0-1.0" | "None" | "Other"],
                lic,
                def
            ]
        ],
        _, Lookup[meta, name, def]
    ]
]

(* Resolve in stages: slots must be substituted before the enclosing TemplateIf
   collapses, otherwise its condition (e.g. StringQ[TemplateSlot[...]]) is tested
   on the inert slot and always fails; TemplateExpression is unwrapped last so its
   body (DeleteMissing/ToBoxes/...) then evaluates normally. *)
resolveTemplateExpressions[template_, meta_] := template /. te : (_TemplateExpression | _TemplateIf) :> Block[{t = te},
    t = t //. TemplateSlot[n_String, o___] :> rawSlotValue[n, {o}, meta];
    t = t //. {TemplateIf[cond_, a_] :> If[TrueQ[cond], a, Missing[]], TemplateIf[cond_, a_, b_] :> If[TrueQ[cond], a, b]};
    t //. TemplateExpression[e_, ___] :> e
]

(* resource definition notebooks (Function Repository, Paclet Repository): fill
   the official template's slots and keep everything else (stylesheet + docked
   Deploy/Submit toolbar) intact, so the .nb is publishable as-is. *)
(* Paclet template's nine canonical disclosure checkboxes.  Each appears in
   the produced notebook as a standalone CheckboxBox[False, {False, name}]
   whose `name` is one of these tags; ticking it switches the current value
   from False to the tag string ({False, tag} is the {off, on} pair).  The
   resource system's CheckboxesCell autofails on Property -> "Disclosures",
   so unlike Categories / CompatibilityFeatures these are filled by
   walking the template and flipping the matching boxes individually.
   Authors set them via a frontmatter list: Disclosures: [LocalFiles,
   ExternalServices].  Unknown names are silently ignored. *)
$pacletDisclosureNames = {
    "LocalFiles", "ExternalServices", "LocalSystemInteractions",
    "OSConfiguration", "PacletDependencies", "WLSystemConfiguration",
    "WLSystemSymbols", "WolframAccount", "Other"
}

applyPacletDisclosures[nb_, meta_Association] := With[{
    want = Intersection[
        asList @ Lookup[meta, "Disclosures", {}],
        $pacletDisclosureNames
    ]
},
    If[ want === {},
        nb,
        nb /. Verbatim[CheckboxBox][False, {False, tag_String}] /; MemberQ[want, tag] :>
            CheckboxBox[tag, {False, tag}]
    ]
]
applyPacletDisclosures[other_, _] := other

(* The Function Repository sets every InlineFormula / UsageInputs cell that names no font
   in Source Sans Pro (DefinitionNotebookClient's FixInlineFormulaFonts, which the
   reviewers' tools run on a submission); a Function resource's slot content gets it here. *)
slotFonts[cells_] /; functionResourceTemplateQ[] := cells /.
    Cell[a__, sty : "InlineFormula" | "UsageInputs", b___] /; FreeQ[{b}, FontFamily -> _, {1}] :>
        Cell[a, sty, FontFamily -> "Source Sans Pro", b]
slotFonts[cells_] := cells

resourceNotebook[resourceType_String, data0_] := Block[{template, data = Append[data0, "resourceType" -> resourceType]},
    Needs["DefinitionNotebookClient`"];
    template = DefinitionNotebookClient`DefinitionTemplate[resourceType];
    template = resolveTemplateExpressions[template, data["meta"]];
    (* scalar slots that live in held TaggingRules (a license radio value, a guide
       path) must be replaced by their raw value directly - the cell-fill pass
       below wraps results in Sequence@@, which would leave a stray Sequence[...]
       in the held option and break the control. *)
    template = template /. TemplateSlot[n : ("SelectedLicenseID" | "SpecifiedLicenseID" | "MainGuidePageString"), o___] :>
        rawSlotValue[n, {o}, data["meta"]];
    (* ReplaceRepeated: some slots (e.g. the Compatibility group) nest sub-slots
       inside their DefaultValue, which a single pass would not reach. *)
    template = template //. TemplateSlot[n_, o___] :> Sequence @@ slotFonts[fillSlot[n, {o}, data]];
    (* "Disclosures: [list]" frontmatter toggles the named Paclet disclosure
       checkboxes (see applyPacletDisclosures); a no-op for templates whose
       Disclosures section has no such checkboxes, or for documents that
       omit the frontmatter key. *)
    template = applyPacletDisclosures[template, data["meta"]];
    (* a Paclet page that writes no example section has no Examples section: the template's,
       holding only the loading cells, would show on the resource page as an empty section *)
    If[ resourceType === "Paclet" && ! pacletExamplesQ[data["sections"]],
        template = DeleteCases[template, Cell[CellGroupData[{header_, ___}, _], ___] /; ! FreeQ[header, "TemplateGroupName" -> "ExampleNotebook"], Infinity]
    ];
    (* the template seeds a blank standalone usage-input placeholder beside the
       Usage slot (for a second usage line); we fill all usage from the markdown,
       so drop any UsageInputs cell with no real content (matched by emptiness,
       not a literal BoxData[] - the template's BoxData is a context-shadowed
       symbol the bare pattern misses) rather than leave a blank usage line. *)
    template = template /. c : Cell[_, "UsageInputs", ___] /;
        StringTrim[StringJoin[Cases[First[c], _String, Infinity]]] === "" :> Nothing;
    (* collapse the Definition section by default - the inlined source can be long.
       The section header is a "Section" cell tagged "Definition". *)
    template = template /. Cell[CellGroupData[{hdr : Cell[_, "Section", ___, CellTags -> {___, "Definition", ___}, ___], body___}, Open], go___] :>
        Cell[CellGroupData[{hdr, body}, Closed], go];
    (* pin the deployed notebook to light mode so the cloud page never renders
       dark (LightDark -> "Light" forces light regardless of the viewer theme). A
       Paclet page's loading cells, the initialization cells of its Examples section,
       run by themselves at a reader's first evaluation, with no prompt, so the
       examples run with the paclet loaded. *)
    Replace[template, Notebook[cells_, o___] :>
        Notebook[cells, LightDark -> "Light",
            Sequence @@ If[resourceType === "Paclet", {InitializationCellEvaluation -> True, InitializationCellWarning -> False}, {}],
            Sequence @@ FilterRules[{o}, Except[LightDark | InitializationCellEvaluation | InitializationCellWarning]]]]
]

(* === Template: Chapter (Wolfram Book Tools) ===
   A chapter notebook in the WolframBookTools sense: one Section heading
   (with CounterAssignments -> {{"Section", n-1}, ...}), then body blocks
   in the BookToolsStyles vocabulary. The H1 of the markdown is the chapter
   title; the frontmatter "ChapterNumber:" sets the counter. H2 headings
   are Subsection by default, but a fixed set of reserved titles
   (Summary / Vocabulary / Exercises / Q&A / Tech Notes / More to Explore
   / References / Takeaways / Resources / Key Concepts) drop the block
   that follows them into the matching book-style back-matter section
   instead. Multi-cell scaffolds that have no direct markdown analogue
   (SolvedExample, Theorem/Proof, Exercise/Solution) are authored as
   Pandoc-style ":::" fenced divs - see docs/book-palette.md for the full
   markdown <-> cell-style mapping. *)

$bookStyleSheet := FrontEnd`FileName[{"Wolfram"}, "BookToolsStyles.nb",
    CharacterEncoding -> "UTF-8"]

(* heading levels inside a chapter notebook: H2..H5 -> Subsection..Sub^4section.
   H1 is reserved for the chapter title (rendered as the Section cell). *)
$chapterHeadingStyle = <|
    2 -> "Subsection",
    3 -> "Subsubsection",
    4 -> "Subsubsubsection",
    5 -> "Subsubsubsubsection"
|>

(* H2 titles that select a named back-matter section style (case-insensitive,
   trimmed). The value is the SectionStyle plus the body-cell context the
   section renders in. *)
$reservedH2 = <|
    "summary"               -> "Summary",
    "vocabulary"            -> "Vocabulary",
    "vocab"                 -> "Vocabulary",
    "key concepts"          -> "KeyConcepts",
    "key terms"             -> "KeyConcepts",
    "exercises"             -> "Exercises",
    "exercise"              -> "Exercises",
    "q&a"                   -> "QA",
    "q & a"                 -> "QA",
    "q and a"               -> "QA",
    "questions"             -> "QA",
    "questions and answers" -> "QA",
    "tech notes"            -> "TechNotes",
    "technical notes"       -> "TechNotes",
    "more to explore"       -> "MoreExplore",
    "more"                  -> "MoreExplore",
    "further reading"       -> "MoreExplore",
    "references"            -> "References",
    "bibliography"          -> "References",
    "resources"             -> "Resources",
    "takeaways"             -> "Takeaways",
    "key points"            -> "Takeaways"
|>

reservedSectionKindOf[heading_String] := Lookup[$reservedH2,
    ToLowerCase[StringTrim[heading]], None]

(* the chapter's Section heading: the canonical "<counter> | <title>" shape the
   palette's New Chapter dialog writes (CounterBox + SectionBar separator +
   title), with CounterAssignments resetting Section / Subsection /
   Subsubsection / Exercise counters at the start of the chapter. *)
chapterSectionCell[title_String, num_Integer] := Cell[
    TextData[Join[
        {CounterBox["Section"], StyleBox[" | ", "SectionBar"]},
        inlineTextData[title]
    ]],
    "Section",
    CounterAssignments -> {
        {"Section", num - 1}, {"Subsection", 0},
        {"Subsubsection", 0}, {"Exercise", 0}
    }
]
(* no chapter number (unnumbered front / back matter such as a Preface): a plain
   title-only Section cell, with no counter, no SectionBar separator, and no
   CounterAssignments. *)
chapterSectionCell[title_String, _] := Cell[headingText[title], "Section"]

(* a normal Input/Output pair re-styled to a given pair of styles (e.g.
   ExerciseInput/ExerciseOutput, SolvedExampleInput/SolvedExampleOutput,
   TechNoteInput/TechNoteOutput). Mirrors exampleIO but with custom styles
   and without numbered In[]/Out[] labels - the book style sheets don't
   carry those for the alt code styles. *)
styledIOCells[block_, inStyle_String, outStyle_String] := Block[{
    outBoxes = Lookup[block, "OutputBoxes", Missing[]],
    code = block["Code"], inCell, outCell,
    msgs = Lookup[block, "Messages", {}],
    prints = Lookup[block, "Prints", {}]
},
    inCell = applyTypeset[block, Cell[BoxData[inputBoxes[code]], inStyle]];
    Which[
        MissingQ[outBoxes] || outBoxes === Null,
            Flatten[{inCell, asPrintCell /@ prints, messageCell /@ msgs}],
        True,
            outCell = Cell[BoxData[outBoxes], outStyle];
            {Cell[CellGroupData[
                Flatten[{inCell, asPrintCell /@ prints, messageCell /@ msgs, outCell}],
                Open
            ]]}
    ]
]

(* "free-form" body cells - the cells produced inside an ordinary subsection
   (i.e. one whose H2 isn't a reserved back-matter title), or inside the
   chapter's introduction (the prose between the chapter heading and the
   first H2). Mirrors defaultNotebook's per-block dispatch with book styles
   substituted (Item/Subitem nested by list depth, CodeText for a colon-
   ending prose line preceding an Input). The "counter" reference is shared
   with the rest of the chapter (each evaluated Input gets the next In[n] /
   Out[n] number, increasing through the whole notebook). *)
$bookListLevel = 1
$bookListStyle[1] = "Item"
$bookListStyle[2] = "Subitem"
$bookListStyle[_] = "Subsubitem"

(* every prose paragraph is a "Text" cell, whatever follows it *)
bookProseCell[block_, nextBlockType_String] := Cell[TextData @ inlineTextData[block["Text"]], "Text"]

(* free-form (subsection-level) cell from a block. `next` is the type of the
   following block (used to decide CodeText vs Text for caption-like prose). *)
bookFreeCells[block_, next_String, counterSym_] := applyBlockMeta[Switch[block["Type"],
    "Heading",
        {Cell[headingText[block["Text"]],
            Lookup[$chapterHeadingStyle, block["Level"], "Subsubsubsection"]]},
    "Prose",
        {bookProseCell[block, next]},
    "List",
        listItemCells[block, "Item"],
    "Table",
        {tableCell[block]},
    "Quote",
        quoteBlockCells[block],
    "MathBlock",
        {mathBlockCell[block["Text"]]},
    "Image",
        {imageCell[block]},
    "Code",
        If[ executableQ[block],
            $chapterCounter += 1;
            exampleIOFor[block, $chapterCounter],
            withCellFlag[block, {nonExecutableCell[block]}]
        ],
    "Div",
        bookDivCells[block, counterSym],
    "Separator",
        {exampleDelimiterCell},
    _, {}
], block]

(* the fenced-div dispatch: each ::: kind opens one of the Book Tools
   multi-cell scaffolds. Kinds we handle: solved-example, theorem,
   theorem-numbered, proof, exercise, solution. Anything else falls back to
   rendering the inner blocks as plain free-form cells. *)
bookDivCells[block_, counterSym_] := Block[{
    kind = ToLowerCase[StringTrim[StringReplace[block["Kind"], "_" -> "-"]]],
    inner = block["Blocks"]
},
    Switch[kind,
        "solved-example",       solvedExampleCells[inner, counterSym, False],
        "solved-example-numbered", solvedExampleCells[inner, counterSym, True],
        "theorem",              theoremCells[inner, counterSym, False],
        "theorem-numbered",     theoremCells[inner, counterSym, True],
        "proof",                proofCells[inner, counterSym, False],
        "proof-numbered",       proofCells[inner, counterSym, True],
        "exercise",             exerciseDivCells[inner, counterSym],
        "solution",             solutionDivCells[inner, counterSym],
        _,
            Flatten[Map[
                bookFreeCells[#, "", counterSym] &,
                inner
            ]]
    ]
]

(* SolvedExample scaffold. The first non-code inner block is the lead-in
   that becomes the SolvedExampleNote, the inner ``wl`` blocks become
   SolvedExampleInput / SolvedExampleOutput, and any inner display math
   becomes SolvedExampleDisplayFormula(Numbered). A SolvedExampleEndCap
   terminates the group. If `numbered`, the heading carries CounterBox
   counters; otherwise it's just titled "Solved Example" plus the lead-in. *)
solvedExampleCells[inner_List, counterSym_, numbered_] := Block[{
    headBlock, restBlocks, headTextData, headCell
},
    {headBlock, restBlocks} = If[
        inner =!= {} && First[inner]["Type"] === "Prose",
        {First[inner], Rest[inner]},
        {<|"Type" -> "Prose", "Text" -> "Solved Example"|>, inner}
    ];
    headTextData = If[numbered,
        Join[inlineTextData[headBlock["Text"] <> " "],
            {CounterBox["Section"], ".", CounterBox["SolvedExample"]}],
        inlineTextData[headBlock["Text"]]
    ];
    headCell = Cell[TextData[headTextData], "SolvedExample"];
    Join[
        {headCell},
        Flatten @ Map[bookSolvedInnerCells[#, counterSym] &, restBlocks],
        {Cell["", "SolvedExampleEndCap"]}
    ]
]

bookSolvedInnerCells[block_, counterSym_] := applyBlockMeta[Switch[block["Type"],
    "Prose",
        {Cell[TextData @ inlineTextData[block["Text"]], "SolvedExampleNote"]},
    "Code",
        If[ executableQ[block],
            styledIOCells[block, "SolvedExampleInput", "SolvedExampleOutput"],
            {Cell[block["Code"], "SolvedExampleInput"]}
        ],
    "MathBlock",
        {displayMathCell[block["Text"],
            If[TrueQ[Lookup[block, "Numbered", False]], "SolvedExampleDisplayFormulaNumbered", "SolvedExampleDisplayFormula"]]},
    "List",
        listItemCells[block, "Item"],
    _, bookFreeCells[block, "", counterSym]
], block]

(* Theorem scaffold: a Theorem heading (with CounterBox counters when
   numbered), then a TheoremStatement (the first prose paragraph if any),
   then any further inner blocks rendered as free-form cells. The
   ProofTheoremEndCap terminates the group only when nested under a Proof. *)
theoremCells[inner_List, counterSym_, numbered_] := Block[{
    headBlock, restBlocks, headTextData, headCell, statementCell, rest
},
    {headBlock, restBlocks} = If[
        inner =!= {} && First[inner]["Type"] === "Prose",
        {First[inner], Rest[inner]},
        {<|"Type" -> "Prose", "Text" -> "Theorem"|>, inner}
    ];
    headTextData = If[numbered,
        Join[inlineTextData[headBlock["Text"] <> " "],
            {CounterBox["Section"], ".", CounterBox["Subsection"]}],
        inlineTextData[headBlock["Text"]]
    ];
    headCell = Cell[TextData[headTextData], "Theorem"];
    (* split the statement cell out of restBlocks without using a multi-
       assignment - {Nothing, x} would auto-collapse to {x} and break Set. *)
    If[restBlocks =!= {} && First[restBlocks]["Type"] === "Prose",
        statementCell = Cell[TextData @ inlineTextData[First[restBlocks]["Text"]],
            "TheoremStatement"];
        rest = Rest[restBlocks]
    ,
        statementCell = Nothing;
        rest = restBlocks
    ];
    Join[{headCell, statementCell},
        Flatten @ Map[bookFreeCells[#, "", counterSym] &, rest]]
]

proofCells[inner_List, counterSym_, numbered_] := Block[{contentCells},
    contentCells = Flatten @ Map[bookProofInnerCells[#, counterSym] &, inner];
    Join[{Cell["Proof", "Proof"]}, contentCells,
        {Cell["", "ProofTheoremEndCap"]}]
]

bookProofInnerCells[block_, counterSym_] := applyBlockMeta[Switch[block["Type"],
    "Prose",
        {Cell[TextData @ inlineTextData[block["Text"]], "ProofContent"]},
    "MathBlock",
        {displayMathCell[block["Text"], "ProofTheoremDisplayFormula"]},
    _, bookFreeCells[block, "", counterSym]
], block]

(* one Exercise. The first prose line becomes the Exercise prompt cell;
   subsequent prose/code/list/math blocks render in the Exercise context
   (paragraphs -> ExerciseNote, ``wl`` -> ExerciseInput/ExerciseOutput).
   A nested ::: solution div opens the ExerciseSolution group. *)
exerciseDivCells[inner_List, counterSym_] := Block[{
    promptBlock, rest, promptCell
},
    {promptBlock, rest} = If[
        inner =!= {} && First[inner]["Type"] === "Prose",
        {First[inner], Rest[inner]},
        {<|"Type" -> "Prose", "Text" -> "Exercise"|>, inner}
    ];
    promptCell = Cell[TextData @ inlineTextData[promptBlock["Text"]],
        "Exercise"];
    Prepend[
        Flatten @ Map[bookExerciseInnerCells[#, counterSym] &, rest],
        promptCell
    ]
]

bookExerciseInnerCells[block_, counterSym_] := applyBlockMeta[Switch[block["Type"],
    "Prose",
        {Cell[TextData @ inlineTextData[block["Text"]], "ExerciseNote"]},
    "Code",
        If[ executableQ[block],
            styledIOCells[block, "ExerciseInput", "ExerciseOutput"],
            {Cell[block["Code"], "ExerciseInput"]}
        ],
    "List",
        listItemCells[block, "Item"],
    "MathBlock",
        {mathBlockCell[block["Text"]]},
    "Div",
        If[ToLowerCase[StringTrim[block["Kind"]]] === "solution",
            solutionDivCells[block["Blocks"], counterSym],
            bookDivCells[block, counterSym]
        ],
    _, bookFreeCells[block, "", counterSym]
], block]

solutionDivCells[inner_List, counterSym_] := Join[
    {Cell["Solution", "ExerciseSolution"]},
    Flatten @ Map[bookSolutionInnerCells[#, counterSym] &, inner]
]

bookSolutionInnerCells[block_, counterSym_] := applyBlockMeta[Switch[block["Type"],
    "Prose",
        {Cell[TextData @ inlineTextData[block["Text"]], "SolutionAnswer"]},
    "Code",
        If[ executableQ[block],
            styledIOCells[block, "ExerciseInput", "ExerciseOutput"],
            {Cell[block["Code"], "ExerciseInput"]}
        ],
    "List",
        Map[Cell[TextData @ inlineTextData[#], "SolutionItem"] &,
            block["Items"]],
    _, bookFreeCells[block, "", counterSym]
], block]

(* === reserved back-matter sections === *)

(* group consecutive blocks under H2 boundaries. Returns a list of
   {<heading or None>, {blocks}} pairs. The first group has heading None
   if there is intro content before the first H2; subsequent groups carry
   their H2 heading block as the first element. *)
groupByH2[blocks_List] := Block[{groups = {}, current = None, currentBlocks = {}, finalize},
    finalize[h_, bs_] := AppendTo[groups, {h, bs}];
    Do[
        If[b["Type"] === "Heading" && b["Level"] === 2,
            finalize[current, currentBlocks];
            current = b; currentBlocks = {},
            AppendTo[currentBlocks, b]
        ],
        {b, blocks}
    ];
    finalize[current, currentBlocks];
    DeleteCases[groups, {None, {}}]
]

(* Summary section: heading -> SummarySection; paragraphs -> SummaryNote;
   bullets -> SummaryList. *)
summarySectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {Cell[TextData @ inlineTextData[b["Text"]], "SummaryNote"]},
            "List",  listItemCells[b, "SummaryList"],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "SummarySection"]
]

(* Vocabulary: a 2-column pipe table becomes a VocabularyTable GridBox;
   anything else renders free-form (so subsection headings nested inside
   vocab still work). *)
vocabularyTableCellFromTable[block_] := Cell[
    BoxData[GridBox[
        Map[
            row |-> {RowBox[{
                row[[1]], " ",
                Cell[row[[2]], "VocabularyText"]
            }]},
            block["Rows"]
        ]
    ]],
    "VocabularyTable"
]

vocabularySectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Table",
                {vocabularyTableCellFromTable[b]},
            "Prose",
                {Cell[TextData @ inlineTextData[b["Text"]], "Text"]},
            "Heading",
                {Cell[headingText[b["Text"]],
                    Switch[b["Level"],
                        3, "VocabularySubsection",
                        4, "VocabularySubsubsection",
                        _, "VocabularySubsection"]]},
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "VocabularySection"]
]

(* KeyConcepts: a "Key Concepts" / "Key Terms" H2 - renders the heading as
   a regular Subsection and the bulleted list as plain Items (the EIWL-style
   "things you'll learn" bullet list at the top of a chapter). *)
keyConceptsSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[bookFreeCells[#, "", counterSym] &, blocks],
    Cell[headingText[heading["Text"]], "Subsection"]
]

(* Exercises: heading -> ExerciseSection; H3 -> ExerciseSubsection; each
   "::: exercise" div is one Exercise group; bare ordered-list items
   collapse to single-line Exercise cells. *)
exercisesSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Heading",
                {Cell[headingText[b["Text"]],
                    If[b["Level"] === 3, "ExerciseSubsection",
                        Lookup[$chapterHeadingStyle, b["Level"],
                            "Subsubsection"]]]},
            "Prose",
                {Cell[TextData @ inlineTextData[b["Text"]],
                    "ExerciseSectionNote"]},
            "List",
                Map[Cell[TextData @ inlineTextData[#], "Exercise"] &,
                    b["Items"]],
            "Div",
                bookDivCells[b, counterSym],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "ExerciseSection"]
]

(* Q&A: heading -> QASection; paragraph that starts with Q. / Q: / Q -
   trims that lead-in and becomes a Question; same for A. -> Answer.
   Anything else falls through to a plain Text cell. *)
qaProseCell[text_String] := Block[{trimmed = StringTrim[text]},
    Which[
        StringMatchQ[trimmed, ("Q." | "Q:" | "Q -" | "**Q.**" | "**Q:**") ~~ Whitespace ~~ ___],
            Cell[TextData @ inlineTextData @ StringTrim @
                StringReplace[trimmed,
                    StartOfString ~~ ("**Q.**" | "**Q:**" | "Q." | "Q:" | "Q -") ~~ Whitespace -> ""],
                "Question"],
        StringMatchQ[trimmed, ("A." | "A:" | "A -" | "**A.**" | "**A:**") ~~ Whitespace ~~ ___],
            Cell[TextData @ inlineTextData @ StringTrim @
                StringReplace[trimmed,
                    StartOfString ~~ ("**A.**" | "**A:**" | "A." | "A:" | "A -") ~~ Whitespace -> ""],
                "Answer"],
        True,
            Cell[TextData @ inlineTextData[text], "Text"]
    ]
]

qaSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {qaProseCell[b["Text"]]},
            "List",  listItemCells[b, "Item"],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "QASection"]
]

(* Tech Notes: heading -> TechNoteSection; paragraphs -> TechNote; code ->
   TechNoteInput/Output; list items -> TechNoteItem. *)
techNotesSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {Cell[TextData @ inlineTextData[b["Text"]], "TechNote"]},
            "Code",
                If[ executableQ[b],
                    styledIOCells[b, "TechNoteInput", "TechNoteOutput"],
                    {Cell[b["Code"], "TechNoteInput"]}
                ],
            "List",
                Map[Cell[TextData @ inlineTextData[#], "TechNoteItem"] &,
                    b["Items"]],
            "MathBlock", {mathBlockCell[b["Text"]]},
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "TechNoteSection"]
]

(* More to Explore: heading -> MoreExploreSection; bullets -> MoreExplore;
   bare-URL prose -> MoreExploreShortURL. *)
moreExploreCell[text_String] := Cell[TextData @ inlineTextData[text],
    If[StringMatchQ[StringTrim[text], ("http" ~~ ___) | ("wolfr.am/" ~~ ___)],
        "MoreExploreShortURL", "MoreExplore"]
]

moreExploreSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {moreExploreCell[b["Text"]]},
            "List",
                Map[Cell[TextData @ inlineTextData[#], "MoreExplore"] &,
                    b["Items"]],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "MoreExploreSection"]
]

(* References: heading -> ReferenceSection; bullets / paragraphs ->
   Reference cells. *)
referencesSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {Cell[TextData @ inlineTextData[b["Text"]], "Reference"]},
            "List",
                Map[Cell[TextData @ inlineTextData[#], "Reference"] &,
                    b["Items"]],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "ReferenceSection"]
]

resourcesSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {Cell[TextData @ inlineTextData[b["Text"]], "ResourcesText"]},
            "List",
                Map[Cell[TextData @ inlineTextData[#], "ResourcesText"] &,
                    b["Items"]],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "ResourcesSubsection"]
]

takeawaysSectionCells[heading_, blocks_, counterSym_] := Prepend[
    Catenate @ Map[
        b |-> applyBlockMeta[Switch[b["Type"],
            "Prose", {Cell[TextData @ inlineTextData[b["Text"]], "TakeawaysText"]},
            "List",
                Map[Cell[TextData @ inlineTextData[#], "TakeawaysText"] &,
                    b["Items"]],
            _, bookFreeCells[b, "", counterSym]
        ], b],
        blocks
    ],
    Cell[headingText[heading["Text"]], "TakeawaysSection"]
]

(* dispatch: given an H2 heading block (or None) plus its body blocks,
   build the cells for that group. None means "intro content before the
   first H2" - emit it as free-form cells. *)
chapterGroupCells[None, blocks_, counterSym_] :=
    Block[{next, out = {}},
        Do[
            next = If[i < Length[blocks], blocks[[i + 1]]["Type"], ""];
            out = Join[out, bookFreeCells[blocks[[i]], next, counterSym]],
            {i, Length[blocks]}
        ];
        out
    ]
chapterGroupCells[heading_Association, blocks_, counterSym_] := Block[{
    kind = reservedSectionKindOf[heading["Text"]], next, out
},
    Switch[kind,
        "Summary",      summarySectionCells[heading, blocks, counterSym],
        "Vocabulary",   vocabularySectionCells[heading, blocks, counterSym],
        "KeyConcepts",  keyConceptsSectionCells[heading, blocks, counterSym],
        "Exercises",    exercisesSectionCells[heading, blocks, counterSym],
        "QA",           qaSectionCells[heading, blocks, counterSym],
        "TechNotes",    techNotesSectionCells[heading, blocks, counterSym],
        "MoreExplore",  moreExploreSectionCells[heading, blocks, counterSym],
        "References",   referencesSectionCells[heading, blocks, counterSym],
        "Resources",    resourcesSectionCells[heading, blocks, counterSym],
        "Takeaways",    takeawaysSectionCells[heading, blocks, counterSym],
        _,
            out = {Cell[headingText[heading["Text"]], "Subsection"]};
            Do[
                next = If[i < Length[blocks], blocks[[i + 1]]["Type"], ""];
                out = Join[out, bookFreeCells[blocks[[i]], next, counterSym]],
                {i, Length[blocks]}
            ];
            out
    ]
]

(* `counterSym` is a Block-local symbol so the nested helpers can SetDelayed
   on it (the value mutates as wl example cells get In[n]/Out[n] labels).
   We carry it as an explicit argument through the section dispatchers so
   each is closure-free. *)
chapterNotebook[data_] := Block[{
    meta = data["meta"], blocks = data["blocks"],
    title, chapterNum, groups, bodyCells, $chapterCounter = 0, frontmatterOpts,
    firstH1, contentBlocks, $inlineMathStyle = "InlineMath"
},
    (* Drop the H1 heading from the body: the chapter title is the Section
       heading we emit ourselves, not a Subsection/.. inside the chapter.
       Fall back to the H1 text for the title when Name: is absent. *)
    firstH1 = SelectFirst[blocks,
        # =!= Null && #["Type"] === "Heading" && #["Level"] === 1 &, Null];
    contentBlocks = DeleteCases[blocks,
        b_ /; AssociationQ[b] && b["Type"] === "Heading" && b["Level"] === 1];
    title = Lookup[meta, "Name", Lookup[meta, "Title",
        If[firstH1 =!= Null, firstH1["Text"], ""]]];
    chapterNum = With[{n = Lookup[meta, "ChapterNumber", Missing[]]},
        Which[
            IntegerQ[n], n,
            StringQ[n] && StringMatchQ[StringTrim[n], DigitCharacter ..],
                ToExpression[StringTrim[n]],
            True, Missing[]
        ]
    ];
    (* a Title-style banner above the chapter heading - used only when a
       Subtitle frontmatter key is set, to mimic the palette's optional
       Subchapter cell. The chapter title itself always renders as the
       Section heading. *)
    groups = groupByH2[contentBlocks];
    bodyCells = Catenate @ Map[
        chapterGroupCells[#[[1]], #[[2]], $chapterCounter] &,
        groups
    ];
    frontmatterOpts = DeleteCases[{
        With[{pw = Lookup[meta, "PageWidth", Inherited]},
            If[NumericQ[pw], PageWidth -> pw, Nothing]],
        With[{spb = Lookup[meta, "ShowPageBreaks", Inherited]},
            If[BooleanQ[spb], ShowPageBreaks -> spb, Nothing]]
    }, Nothing];
    Notebook[
        Join[
            {chapterSectionCell[title, chapterNum]},
            If[Lookup[meta, "Subtitle", ""] =!= "",
                {Cell[Lookup[meta, "Subtitle", ""], "Subchapter"]}, {}],
            bodyCells
        ],
        StyleDefinitions -> $bookStyleSheet,
        Sequence @@ frontmatterOpts
    ]
]

(* === Template: FunctionResourceReview ===
   A Function definition notebook the repository's reviewers sent back. It is the
   FunctionResource notebook (reviewer comments are "[!REVIEW]" quotes, see
   commentCells) whose TaggingRules carry the submission under review,
   "SubmissionReviewData" -> {"Review" -> True, "SubmissionID" -> ..., ...}: the toolbar's
   Submit Update reads it to update that submission rather than open a new one. The
   frontmatter's "SubmissionReview:" mapping holds the entries after "Review", in order. *)
submissionReviewData[meta_] := Prepend[Normal @ Lookup[meta, "SubmissionReview", <||>], "Review" -> True]
submissionReviewNotebook[Notebook[cells_, opts___], meta_] := Notebook[cells,
    Sequence @@ Replace[{opts},
        (TaggingRules -> tr_) :> (TaggingRules -> If[MemberQ[Normal[tr], "SubmissionReviewData" -> _],
            Replace[Normal[tr], ("SubmissionReviewData" -> _) :> ("SubmissionReviewData" -> submissionReviewData[meta]), {1}],
            Append[Normal[tr], "SubmissionReviewData" -> submissionReviewData[meta]]]),
        {1}]]

buildNotebook["FunctionResource", data_] := resourceNotebook["Function", data]
buildNotebook["FunctionResourceReview", data_] := submissionReviewNotebook[resourceNotebook["Function", data], data["meta"]]
buildNotebook["Paclet", data_] := resourceNotebook["Paclet", data]
buildNotebook["Example", data_] := resourceNotebook["Example", data]
buildNotebook["Data", data_] := resourceNotebook["Data", data]
buildNotebook["Prompt", data_] := resourceNotebook["Prompt", data]
buildNotebook["Demonstration", data_] := resourceNotebook["Demonstration", data]
buildNotebook["Symbol", data_] := symbolNotebook[data]
buildNotebook["Guide", data_] := guideNotebook[data]
buildNotebook["TechNote", data_] := tutorialNotebook[data]
buildNotebook["Overview", data_] := overviewNotebook[data]
buildNotebook["ComputationalEssay", data_] := essayNotebook[data]
buildNotebook["Essay", data_] := essayNotebook[data]
buildNotebook["BlogEssay", data_] := blogEssayNotebook[data]
buildNotebook["Presentation", data_] := presentationNotebook[data]
buildNotebook["Chapter", data_] := chapterNotebook[data]
buildNotebook["NotebookTemplate", data_] := templateNotebook[data]
buildNotebook["BookChapter", data_] := chapterNotebook[data]
buildNotebook["LLMTool", data_] := resourceNotebook["LLMTool", data]
buildNotebook["Format", data_] := refSubtypeNotebook["Format", data]
buildNotebook["ServiceConnection", data_] := refSubtypeNotebook["ServiceConnection", data]
buildNotebook["Device", data_] := refSubtypeNotebook["Device", data]
buildNotebook["Interpreter", data_] := refSubtypeNotebook["Interpreter", data]
buildNotebook["Entity", data_] := refSubtypeNotebook["Entity", data]
buildNotebook["Character", data_] := refSubtypeNotebook["Character", data]
buildNotebook["Message", data_] := refSubtypeNotebook["Message", data]
buildNotebook["Program", data_] := refSubtypeNotebook["Program", data]
buildNotebook["Workflow", data_] := workflowNotebook[data]
buildNotebook["WorkflowGuide", data_] := workflowGuideNotebook[data]
buildNotebook[_, data_] := defaultNotebook[data]

(* Every cell needs a CellID for the resource scraper to locate the definition and
   example cells. The interactive front end normally stamps the missing CellIDs
   (and a fresh ExpressionUUID per cell) when the notebook is first opened - both
   drawn from system randomness, so two builds of the same source, or the same
   build opened twice, produce different notebooks. To keep MarkdownToNotebook
   DETERMINISTIC (reproducible builds, diffable output, stable scraper / annotation
   IDs) we assign the CellIDs ourselves (from each cell's structural position) and
   normalize the ExpressionUUIDs that Export injects (below), and drop CreateCellID
   so the front end does not re-randomize what we set. *)

(* Stamp a CellID on each STRUCTURAL cell (a notebook / cell-group member) that
   lacks one - never on the inline cells nested inside a cell's content, which
   carry no CellID. The key is the cell's structural path: unique within the
   notebook and stable across rebuilds. Cells that already carry a CellID (e.g.
   the Hash-keyed link items, fillLinkCells) keep it. Export[..., "NB"] writes a
   CellID only when it fits in a signed 32-bit integer, so the 64-bit hash is
   folded into 1..2^31-1. *)
stampCellID[Cell[CellGroupData[inner_List, gopts___], copts___], idx_] :=
    Cell[CellGroupData[MapThread[stampCellID[#1, Join[idx, #2]] &, {inner, structuralPositions[inner]}], gopts], copts]
stampCellID[Cell[content_, style_String, opts___], idx_] :=
    If[FreeQ[{opts}, CellID],
        Cell[content, style, opts, CellID -> Mod[stableHash[Prepend[idx, "MTNCellID"]], 2^31 - 1] + 1],
        Cell[content, style, opts]]
stampCellID[other_, _] := other

(* A comment cell annotates the content and takes no structural position, so the cells
   around a reviewer's comment keep the CellIDs they have without it (the ones the
   reviewers saw); a comment without a CellID of its own is numbered after the cell it
   follows. *)
commentStyleCellQ[Cell[_, "ReviewerComment" | "AuthorComment" | "Comment", ___]] := True
commentStyleCellQ[_] := False
structuralPositions[cells_List] := Module[{k = 0, j = 0},
    Map[If[commentStyleCellQ[#], {k, "Comment", ++j}, j = 0; {++k}] &, cells]]

withDeterministicIDs[Notebook[cells_List, o : OptionsPattern[]]] :=
    Notebook[MapThread[stampCellID[#1, #2] &, {cells, structuralPositions[cells]}],
        Sequence @@ FilterRules[{o}, Except[CreateCellID]]]
withDeterministicIDs[other_] := other

(* ExpressionUUIDs are the other half of the non-determinism, but unlike CellIDs
   they are NOT in the built expression - Export[..., "NB"] stamps a fresh RANDOM
   one on every cell as it serializes. So we normalize them in the exported text:
   rewrite each ExpressionUUID string with a value keyed by its occurrence order
   (deterministic, since Export's cell order is fixed for a given expression).
   This preserves Export's canonical .nb header / options / stylesheet exactly -
   only the id strings change. *)
deterministicUUID[n_Integer] := StringInsert[
    IntegerString[stableHash[{"MTNuuidHi", n}], 16, 16] <> IntegerString[stableHash[{"MTNuuidLo", n}], 16, 16],
    "-", {9, 13, 17, 21}]

(* The ids in keep stay as they are: a comment cell placed from its "#| comment:" directive
   keeps the ExpressionUUIDs it was read with (its own and its inline cells'), like the
   rest of that cell. *)
deterministicUUIDText[txt_String, keep_List : {}] := Block[{i = 0},
    StringReplace[txt,
        pre : ("ExpressionUUID" ~~ WhitespaceCharacter ... ~~ "->" ~~ WhitespaceCharacter ... ~~ "\"") ~~
            u : (Except["\""] ..) ~~ "\"" :> (pre <> If[MemberQ[keep, u], u, deterministicUUID[i++]] <> "\"")]]

exportDeterministicNB[spec_, nb_] := Module[{text},
    If[! StringQ[Export[spec, nb, "NB"]], Return[$Failed, Module]];
    text = Import[spec, "Text", CharacterEncoding -> "UTF-8"];
    If[! StringQ[text], Return[$Failed, Module]];
    Replace[
        Export[spec, deterministicUUIDText[text,
            Cases[Cases[nb, Cell[_, "ReviewerComment" | "AuthorComment" | "Comment", ___], Infinity],
                (ExpressionUUID -> u_String) :> u, Infinity]], "Text", CharacterEncoding -> "UTF-8"],
        _String :> spec]
]

(* === markdown-out: a rendered markdown twin ===
   MarkdownToNotebook[source, "out.md"] re-serializes the document to markdown but
   follows each evaluated wl cell with an image of its output, saved under images/
   beside the target. The twin is the rendered, viewer-ready version: prose,
   headings, lists, tables, frontmatter, and every evaluated output - and nothing
   else. Notebook-side cell options ("#| file: ...", "#| screenshot: true",
   "#| tear: 200", "#| eval: false", "#| flag: ...") are stripped, since they
   carry processing directives the rendered view has no use for (the file include
   is already expanded, the screenshot is already there, etc.). Inferred [Symbol]()
   links are resolved to public web URLs (paclet:Wolfram/AccessibleColors/ref/X ->
   https://resources.wolframcloud.com/PacletRepository/... ; bare System symbols ->
   their reference.wolfram.com page) so every link clicks through on GitHub. *)
(* quote a YAML value when it would otherwise break parsing: brackets / braces /
   commas open a flow collection, ": " or " #" end a scalar, and a leading
   indicator char reads as a node tag. A markdown link "[label](url)" in a [list]
   hits the bracket case, so the source's quotes (which the YAML parser strips on
   the way in) must be restored on the way out, or GitHub rejects the frontmatter. *)
yamlNeedsQuote[s_String] := StringContainsQ[s, "[" | "]" | "{" | "}" | "," | ": " | " #" | "\""] ||
    StringStartsQ[s, "[" | "{" | "&" | "*" | "!" | "|" | ">" | "@" | "`" | "%" | "'" | "\"" | "#"] ||
    s =!= StringTrim[s]
yamlValue[s_String] := If[yamlNeedsQuote[s], "\"" <> StringReplace[s, {"\\" -> "\\\\", "\"" -> "\\\""}] <> "\"", s]
yamlValue[x_] := ToString[x]

fmLine[k_, v_String] := k <> ": " <> yamlValue[v]
fmLine[k_, v_List] := k <> ": [" <> StringRiffle[yamlValue /@ v, ", "] <> "]"
(* a nested mapping is written back in the block style parseYamlish reads: the key
   alone, then one indented "sub: value" line per entry, values verbatim *)
fmLine[k_, v_Association] := k <> ":\n" <> StringRiffle[KeyValueMap["  " <> #1 <> ": " <> ToString[#2] &, v], "\n"]
fmLine[k_, v_] := k <> ": " <> ToString[v]

serializeFrontmatter[meta_] := If[meta === <||> || meta === Null, "",
    "---\n" <> StringRiffle[KeyValueMap[fmLine, meta], "\n"] <> "\n---\n"]

serializeTableMd[block_] := StringRiffle[Join[
    {"| " <> StringRiffle[block["Header"], " | "] <> " |",
     "|" <> StringRiffle[ConstantArray["---", Length[block["Header"]]], "|"] <> "|"},
    ("| " <> StringRiffle[#, " | "] <> " |") & /@ block["Rows"]
], "\n"]

(* write the rasterized image only if it differs pixel-wise from what's on disk:
   PNG re-encoding is non-deterministic at the byte level (compression / timestamps),
   so two visually identical re-renders would otherwise show as "modified" and churn
   git history. Compare raw byte ImageData (dimensions first, as a cheap reject). *)
writeImageIfChanged[path_String, img_] := Block[{existing},
    existing = If[FileExistsQ[path], Quiet @ Import[path], None];
    If[ ImageQ[existing] && ImageQ[img] &&
        ImageDimensions[existing] === ImageDimensions[img] &&
        ImageData[existing, "Byte"] === ImageData[img, "Byte"],
        path,
        Quiet @ Export[path, img, "PNG"]; path
    ]
]

(* Sections whose .nb rendering is input-only (no Output cell shown next
   to the input): the resource definition cell, the verification tests,
   the content elements of a Data resource. The .nb still evaluates
   these cells (the rest of the document needs the resulting bindings),
   but the published page never shows their outputs - so the twin .md
   shouldn't either. *)
$inputOnlyTwinSections = {"definition", "tests", "content"}

(* a quote is one paragraph in the twin; a definition notebook comment keeps its lines (the
   first is its "[!REVIEW] Name, time" header) and the "#| comment:" directive that carries
   a reviewer's cell, so a twin rebuilds the comment as the source does *)
quoteMd[b_Association] := If[commentQuoteQ[b],
    StringJoin[
        With[{blob = Lookup[Lookup[b, "Options", <||>], "comment", None]},
            If[StringQ[blob], "<!-- #| comment: " <> blob <> " -->\n", ""]],
        StringRiffle[("> " <> resolveWebRefs[#]) & /@ b["Lines"], "\n"]],
    "> " <> resolveWebRefs[b["Text"]]]

markdownWithImages[blocks_, meta_, target_String] := Block[{dir, base, imgDir, n = 0, currentSection = "", mdOf, codeMd},
    dir = DirectoryName[target]; base = FileBaseName[target];
    imgDir = FileNameJoin[{dir, "images"}];
    Quiet @ CreateDirectory[imgDir, CreateIntermediateDirectories -> True];
    codeMd[b_] := Block[{fence, imgFile, img, msgs, msgBlock, prints, prtBlock, outsList, outsBlock, suppressOuts},
        suppressOuts = MemberQ[$inputOnlyTwinSections, currentSection];
        (* twin keeps no "#| key: value" cell options - those are notebook-side
           evaluation directives (file, screenshot, tear, eval, flag) that have
           no rendered meaning. The file include is already expanded into
           b["Code"] by resolveIncludes, so the twin shows the actual code. *)
        fence = "```" <> b["Lang"] <> "\n" <> b["Code"] <> "\n```";
        (* captured kernel messages render as plain markdown blockquote admonitions
           (one per message) so a stray Power::infy or Part::partw shows up in the
           viewer right next to the cell that fired it - the twin had been silent
           about them, hiding real errors behind a tidy-looking output image.
           Captured Print / Echo output renders the same way, between the fence
           and any messages, so a `Print["loaded N entries"]` shows up as a
           visible stdout breadcrumb in the twin. *)
        prints = If[KeyExistsQ[b, "Prints"], b["Prints"], {}];
        (* a textual Print renders as a blockquote (same shape as a
           message); a rich Print (Print[graphic] / Print[dataset] / ...)
           rasterises to its own PNG and embeds inline, the same way an
           Output cell does. *)
        prtBlock = If[prints === {} || MissingQ[prints], "",
            StringJoin @ Map[
                With[{tf = printTextForm[#]},
                    If[ StringQ[tf],
                        "\n\n" <> messageMd[tf],
                        n += 1; imgFile = base <> "-" <> ToString[n] <> ".png";
                        img = UsingFrontEnd @ Rasterize[
                            Notebook[{# /. Cell[c_, "Print", o___] :> Cell[c, "Output", o]}, LightDark -> $lightDark, StyleDefinitions -> "Default.nb"],
                            ImageResolution -> 96];
                        writeImageIfChanged[FileNameJoin[{imgDir, imgFile}], img];
                        "\n\n![print](images/" <> imgFile <> ")"
                    ]
                ] &,
                prints]];
        msgs = If[KeyExistsQ[b, "Messages"], b["Messages"], {}];
        msgBlock = If[msgs === {} || MissingQ[msgs], "",
            "\n\n" <> StringRiffle[DeleteCases[messageMd /@ msgs, ""], "\n\n"]];
        (* per-statement outputs: a cell with `1+1\n2+2` produces two output
           images, one per non-suppressed value. Empty outsList -> no images
           (a cell whose only statements were `;`-suppressed). Suppressed
           entirely for sections whose .nb is input-only (see
           $inputOnlyTwinSections). *)
        outsList = If[suppressOuts, {}, Replace[Lookup[b, "Outputs", Automatic], Automatic :> {b["OutputBoxes"]}]];
        outsList = DeleteCases[outsList, _?MissingQ | Null];
        outsBlock = StringJoin @ Map[
            (n += 1; imgFile = base <> "-" <> ToString[n] <> ".png";
                img = UsingFrontEnd @ Rasterize[
                    Notebook[{Cell[BoxData[#], "Output", Sequence @@ extraOutputOpts[b]]}, LightDark -> $lightDark, StyleDefinitions -> "Default.nb"],
                    ImageResolution -> 96];
                writeImageIfChanged[FileNameJoin[{imgDir, imgFile}], img];
                "\n\n![output](images/" <> imgFile <> ")") &,
            outsList];
        fence <> prtBlock <> msgBlock <> outsBlock
    ];
    mdOf[b_] := (
        (* track the current top-level section so codeMd can suppress
           output images in sections that are input-only in the .nb. *)
        If[b["Type"] === "Heading" && b["Level"] <= 2,
            currentSection = ToLowerCase[b["Text"]]
        ];
        Switch[b["Type"],
        "Heading", StringRepeat["#", b["Level"]] <> " " <> resolveWebRefs[b["Text"]],
        "Prose", resolveWebRefs[b["Text"]],
        "List", If[ TrueQ[b["Ordered"]],
            StringRiffle[MapIndexed[ToString[First[#2]] <> ". " <> resolveWebRefs[#1] &, b["Items"]], "\n"],
            StringRiffle["- " <> resolveWebRefs[#] & /@ b["Items"], "\n"]
        ],
        "Table", serializeTableMd[b],
        "Separator", "---",
        "Quote", quoteMd[b],
        "MathBlock", "$$ " <> b["Text"] <> " $$",
        "Image", "![" <> Lookup[b, "Alt", ""] <> "](" <> Lookup[b, "Path", ""] <> ")",
        "Code", codeMd[b],
        "Div", "::: " <> b["Kind"] <> "\n\n" <>
            StringRiffle[DeleteCases[mdOf /@ b["Blocks"], ""], "\n\n"] <>
            "\n\n:::",
        _, ""
    ]);
    Export[target, serializeFrontmatter[meta] <> "\n" <> StringRiffle[DeleteCases[mdOf /@ blocks, ""], "\n\n"] <> "\n", "Text", CharacterEncoding -> "UTF-8"];
    target
]

(* === example-output cache ===
   Evaluated example outputs are cached with the built-in persistence framework -
   a PersistentSymbol per cell, keyed by the cumulative code hash, at the "Local"
   location so it survives sessions. Pass "UseCache" -> False to ignore the cached
   contents and regenerate (e.g. after the documented library changed but the
   example code did not); otherwise manage it the standard way -
   PersistentObjects["MarkdownToNotebook/**"] to list, DeleteObject to clear, and
   $PersistencePath / PersistenceLocation to relocate. *)
$cacheLocation = "Local"

(* Sanitise a doc name for use in a PersistentObject path.  The frontmatter
   "Name" is the canonical identifier ("Wolfram/MyPaclet", "ReverseAddSequence",
   ...); we keep "/", "-", ".", "_" and word characters so the namespace path
   is hierarchical (a publisher-prefixed name like "Wolfram/MyPaclet" maps to a
   nested namespace) and replace anything else with "_".  Empty or all-special
   names fall back to "unnamed". *)
sanitiseDocNameForCache[s_String] := With[{
    cleaned = StringTrim[StringReplace[s, Except[WordCharacter | "-" | "." | "/"] -> "_"], "/"]
},
    If[cleaned === "", "unnamed", cleaned]
]
sanitiseDocNameForCache[_] := "unnamed"

(* Cache entry name: human-searchable per doc + per cell, content-addressed by
   the cumulative hash.  Layout

       MarkdownToNotebook/ExampleOutput/<DocName>/<NNN>-<hashB36>

   PersistentObjects["MarkdownToNotebook/ExampleOutput/Wolfram/MyPaclet/*",
   "Local"] returns every entry for that doc; cell-001/cell-002 sort
   lexicographically so the entries enumerate in evaluation order.  The
   hashB36 suffix preserves the content-addressing - changing a cell's code
   yields a new hash and a fresh entry; the previous stale entry orphans
   under the same NNN prefix and is easy to spot when grepping. *)
(* the part of an example's cache name an evaluator adds: none for this kernel's, else its
   "Identity", so that each kernel's outputs are kept apart, or the evaluator itself, which keeps
   none from one conversion to the next *)
(* the kernel an example's result was evaluated by, in its cache name: its version and the date it
   was built, so a result one kernel gave is never read back as another's, a newer Wolfram's, another
   implementation's or another build of it converting the same page on the same store *)
evaluatorTag[Automatic] := "@" <> IntegerString[stableHash[{$Version, ToString[$CreationDate, InputForm]}], 36]
evaluatorTag[evaluator_Association] := "@" <> IntegerString[stableHash[Lookup[evaluator, "Identity", evaluator]], 36]

exampleCacheName[docName_String, cellIdx_Integer, h_Integer] :=
    "MarkdownToNotebook/ExampleOutput/" <>
        sanitiseDocNameForCache[docName] <>
        "/" <> IntegerString[cellIdx, 10, 3] <>
        "-" <> IntegerString[h, 36]

(* Store the entry as WXF bytes. PersistentSymbol serializes via Put, which renders an
   embedded raw format-wrapper expression (TraditionalForm[...] / OutputForm[...], as
   Interpretation / Manipulate / DynamicModule outputs carry) as 2D text - fraction
   bars, "cos(...)" - that Get can no longer parse (Syntax::sntx), so the entry reads
   back Missing and, since allHit needs every entry, the whole doc re-evaluates on
   every warm build and re-poisons the entry (issue #60); a ByteArray passes through
   Put and Get opaque. WXF also records each symbol's context, which a textual form
   (Compress) leaves to the reader's $Context: a front-end option symbol in cached
   boxes - AllowKernelInitialization in a Graph's - that the kernel has not created yet
   comes back in System`, not as a Global` copy that the next formatted Graph would
   shadow (AllowKernelInitialization::shdw, captured into that example's output). An
   entry in any other form - a pre-WXF Compress string, a legacy uncompressed
   Association, unreadable bytes - reads as a miss and is recomputed. *)
exampleCacheGet[name_String] := Replace[PersistentSymbol[name, $cacheLocation], {
    b_ByteArray :> Replace[Quiet @ BinaryDeserialize[b], Except[_Association] -> Missing["NotFound"]],
    m_Missing :> m,
    _ -> Missing["NotFound"]}]
exampleCacheSet[name_String, v_] := (PersistentSymbol[name, $cacheLocation] = BinarySerialize[v, PerformanceGoal -> "Size"];)

(* === entry point === *)

(* the result is chosen by the optional second argument:
     MarkdownToNotebook[source]                -> the Notebook expression
     MarkdownToNotebook[source, "Notebook"]    -> the Notebook expression
     MarkdownToNotebook[source, "Association"] -> the parsed structure
     MarkdownToNotebook[source, "out.md"]      -> a rendered markdown twin: the
        document re-serialized with each wl output added as an image under images/
     MarkdownToNotebook[source, file]          -> write the notebook to file, return it
   ("Notebook"/"Association" are reserved; a ".md" target writes markdown; any other
   string is a notebook file path.) The layout comes from the Template frontmatter. *)
(* "PreserveSource" -> True stamps the produced notebook with the original
   markdown source under TaggingRules -> {..., "MarkdownToNotebook" -> <|
   "Source" -> ..., "Template" -> ...|>}. The default is False so that a
   notebook is a strictly-rendered artifact - any post-conversion edit to
   the cells shows up faithfully when the inverse (NotebookToMarkdown) walks
   it back to markdown, which is the right semantics for diffing the edited
   .nb against the .md it was built from. With True, the .nb becomes
   self-contained (rendered view + the markdown source it came from in one
   file), useful for tooling that wants the source side-loaded without
   re-parsing the cells. NotebookToMarkdown does NOT read this stash - by
   design, the walker runs on every input. *)
withMarkdownSource[Notebook[cells_, o : OptionsPattern[]], src_String, tmpl_String] := Block[
    {oldRules = Lookup[{o}, TaggingRules, {}], newEntry},
    newEntry = "MarkdownToNotebook" -> <|"Source" -> src, "Template" -> tmpl|>;
    Notebook[cells,
        TaggingRules -> If[ListQ[oldRules],
            Append[DeleteCases[oldRules, "MarkdownToNotebook" -> _], newEntry],
            {newEntry}
        ],
        Sequence @@ FilterRules[{o}, Except[TaggingRules]]
    ]
]
withMarkdownSource[other_, _, _] := other

Options[MarkdownToNotebook] = {"Evaluate" -> True, "PreserveSource" -> False, "EvaluateSeparator" -> Automatic, "Evaluator" -> Automatic, "MathFont" -> None, "LightDark" -> Automatic, "UseCache" -> True, "PartialEvaluation" -> Automatic}

(* spec is an *optional* second argument (default Automatic). Do not split this
   into a separate 1-argument form that forwards to the 3-argument one: an empty
   OptionsPattern[] also matches Automatic, so MarkdownToNotebook[file, Automatic]
   matches both forms and, once the resource scraper reorders the down-values,
   forwards to itself without end (RecursionLimit). One definition with an optional
   spec avoids the ambiguity. *)
MarkdownToNotebook[file_String, spec : (_String | Automatic) : Automatic, opts : OptionsPattern[]] := Block[{
    (* Start the nesting counter self-contained: read $convertDepth only when it is
       already an integer, else treat it as 0. The load-time `$convertDepth = 0`
       (above) sets it in a Get-ed session, but a deployed ResourceFunction runs in a
       fresh kernel where that init may not have executed - and `$convertDepth + 1`
       on an *unbound* symbol binds the local to the symbolic `$convertDepth + 1`,
       which re-expands without end (RecursionLimit on every call). *)
    $convertDepth = If[IntegerQ[$convertDepth], $convertDepth, 0] + 1,
    evalExamples = TrueQ[OptionValue["Evaluate"]],
    useCache = TrueQ[OptionValue["UseCache"]],
    preserveSource = TrueQ[OptionValue["PreserveSource"]],
    evalSeparator = OptionValue["EvaluateSeparator"],
    evaluator = Replace[OptionValue["Evaluator"], {
        e_Association /; KeyExistsQ[e, "Evaluate"] :> e,
        Automatic -> Automatic,
        other_ :> (Message[MarkdownToNotebook::evaluator, other]; Automatic)
    }],
    (* "LightDark" -> "Dark" | "Light" pins the appearance the evaluated
       outputs (and the markdown twin's rasterizations) are rendered in;
       Automatic keeps the ambient $lightDark (the load-time default is
       "Light"). Block-local so nested conversions restore it. *)
    $lightDark = Replace[OptionValue["LightDark"],
        Automatic :> If[StringQ[$lightDark], $lightDark, "Light"]],
    (* Document identity, Block-local for the same reason $lightDark is: a nested
       conversion (an example cell that converts another document) otherwise leaves
       the inner document's Name / Paclet / Context / Template / math font in place,
       and the outer notebook is then built under the inner document's identity. *)
    $docName, $docPaclet, $docContext, $docDependencies, $docTemplate, $mathFontFamily, $docTypesetRules, $docTypesetOutputSpec, $exampleSalt, $docSourceDir,
    src, text, parsed, meta, blocks, sections, tmplName, defCode, ctx, ctxPath,
    orderedCode, hashes, cacheDocName, cacheNames, cached, allHit, outputs, data, filled
},
    ensureParser[];
    src = resolveSource[file];
    (* a local source's directory, where related guides and tutorials are looked up *)
    $docSourceDir = If[TrueQ[src["Local"]], src["Base"], None];
    text = src["Text"];
    parsed = litParse[text];
    meta = parsed["Metadata"];
    $docName = Lookup[meta, "Name", ""];
    $docPaclet = Lookup[meta, "Paclet", ""];
    $docContext = Lookup[meta, "Context", ""];
    $docDependencies = docDependencies[meta];
    blocks = resolveIncludes[parsed["Blocks"], src["Base"]];
    (* a mermaid block needs the parser's MermaidDiagram: an older parser has none, and the cell
       would show its call unevaluated *)
    If[ ! FreeQ[blocks, KeyValuePattern["Mermaid" -> True]] && Names[$mermaidSymbol] === {},
        Message[MarkdownToNotebook::mermaid]];
    tmplName = Lookup[meta, "Template", "Default"];
    (* a tutorial, an Overview page or a computational essay is one narrative, whose later sections
       use what its earlier ones define: by default it runs in one context *)
    evalSeparator = Replace[evalSeparator, Automatic :> If[MemberQ[$narrativeTemplates, tmplName], None, Automatic]];
    $docTemplate = tmplName;
    $docTypesetRules = docTypesetRules[meta];
    $docTypesetOutputSpec = Lookup[meta, "TypesetOutput", None];
    $exampleSalt = outputSalt[meta];
    (* a template notebook's code is evaluated by GenerateDocument, never here *)
    If[tmplName === "NotebookTemplate", evalExamples = False];
    (* None (default) / "" / Automatic keep the front end's native math font -
       deterministic across machines and correctly sized inline; a family name
       (e.g. "Latin Modern Math") forces the Computer-Modern look. See applyMathFont. *)
    $mathFontFamily = OptionValue["MathFont"];

    (* evaluate every executable cell in document order, threading state in a
       private context (so the document's own code can't clobber the live
       session), cached by a cumulative hash of all cells up to each one.
       "---" thematic breaks and headings (at any level) are picked up
       alongside the executable cells so the evaluator can reset the context
       + cumulative-hash chain at each boundary (see resetBoundaryQ /
       cumulativeHashes / accumEval). *)
    (* recurse into Div blocks so executable cells nested inside ::: fenced
       divs (exercises, solutions, solved-examples, ...) get evaluated and
       cached alongside the top-level cells. *)
    orderedCode = Cases[blocks,
        b_ /; (executableQ[b] || MatchQ[b["Type"], "Separator" | "Heading"]), Infinity];
    hashes = cumulativeHashes[evalSeparator, orderedCode, $exampleSalt];
    (* build a per-cell PersistentObject name keyed by (DocName, cellIndex, hash).
       The doc name comes from the frontmatter Name when present (e.g.
       "Wolfram/MyPaclet") and falls back to the source's file basename;
       cellIndex is 1-based in evaluation order; the hash preserves
       content-addressing.  See exampleCacheName for the layout. *)
    cacheDocName = If[$docName === "", src["Name"], $docName];
    cacheNames = MapIndexed[exampleCacheName[cacheDocName <> evaluatorTag[evaluator], First[#2], #1] &, hashes];
    ctx = "MTNB$" <> IntegerString[stableHash[text], 36] <> "`";
    (* let example cells resolve the documented paclet's symbols unqualified.
       NOT Context[MarkdownToNotebook]: that exposes every internal helper
       and Block local as a public symbol the example code can collide with
       (see issue #5 - a free `s` in an example would resolve to accumEval's
       Block-local `s` and bind to the per-cell state association). For
       self-referential examples (a doc whose example calls
       MarkdownToNotebook itself) we install a one-symbol forwarding alias
       in the per-doc context below. *)
    (* A page whose examples span more than its primary Context can name the
       extra contexts in a "ContextPath" frontmatter list; they join the
       evaluation $ContextPath so symbols from them resolve - and render -
       unqualified. Backward-compatible: absent -> {}. The paclet's primary context
       is included too, so a subpackage page (Context a subcontext of it) evaluates
       against the main-context symbols its subpackage imports. *)
    ctxPath = DeleteDuplicates @ Flatten @ {
        Lookup[meta, "Context", Nothing], Lookup[meta, "ContextPath", {}],
        docPacletContext[] /. "" -> Nothing, "System`"};
    installSelfAlias[ctx];
    (* "UseCache" -> False ignores the persistent cache's CONTENTS: every example
       re-evaluates and the fresh outputs are written back (below), refreshing the
       cache to match the current environment. The cache key is the cell's code
       hash with NO library version, so when the documented library changes but the
       example code does not, a warm cache would otherwise serve stale outputs;
       this is the knob to regenerate them (the standard alternative is to
       DeleteObject the PersistentObjects by hand). *)
    cached = If[useCache, AssociationThread[hashes -> Map[exampleCacheGet, cacheNames]], <||>];
    allHit = useCache && hashes =!= {} && AllTrue[cached, ! MissingQ[#] &];
    (* "Evaluate" -> False leaves the example cells unevaluated (input only). An
       example may itself convert another document (so its screenshot shows that
       document's own evaluated cells), which is one level of nesting; beyond that a
       hard depth cap stops a self-referential document - one whose example converts
       its own source - from recursing without end (the self-referential example
       passes "Evaluate" -> False to stop at the first level). *)
    outputs = Which[
        ! evalExamples || $convertDepth > 2, <||>,
        allHit, cached,
        (* some results are missing: the sections that need no evaluation keep theirs *)
        True, With[{sections = exampleSections[evalSeparator, orderedCode], missing = MissingQ /@ Lookup[cached, hashes, Missing[]]},
            With[{kept = If[useCache, cachedSections[OptionValue["PartialEvaluation"], sections, missing, #["Code"] & /@ Select[orderedCode, executableQ]], {}]},
                (* the kept sections' cells by their place, each with its result *)
                Block[{$cachedCells = With[{places = Pick[Range[Length[hashes]], MemberQ[kept, #] & /@ sections]}, AssociationThread[places -> Lookup[cached, hashes[[places]]]]]},
                    evaluateAll[orderedCode, ctx, ctxPath, evalSeparator, evaluator]
                ]
            ]
        ]
    ];
    (* Only persist CLEAN outputs - skip entries whose evaluation emitted kernel
       messages (Get::noopen, Needs::nocont, Failure[...], runtime errors, ...).
       Otherwise the very first build, before PacletDirectoryLoad or some other
       env setup is in place, poisons the cache with the failure messages and
       every subsequent build serves them back even after the env is fixed. *)
    If[ evalExamples && $convertDepth <= 2 && Not[allHit],
        MapThread[
            Function[{h, name},
                With[{entry = Lookup[outputs, h, Missing[]]},
                    If[ AssociationQ[entry] && Lookup[entry, "msgs", {}] === {} && ! KeyExistsQ[entry, "stale"],
                        exampleCacheSet[name, entry]
                    ]
                ]
            ],
            {hashes, cacheNames}
        ]
    ];

    (* the names a section uses from an earlier one, by heading; a reported cell is never cached,
       so every conversion reports it until it is fixed *)
    KeyValueMap[
        Message[MarkdownToNotebook::section, cacheDocName, #1, DeleteDuplicates[Flatten[#2]]] &,
        GroupBy[Cases[Values[outputs], KeyValuePattern["stale" -> stale_Association] :> stale], (#Heading &) -> (#Symbols &)]
    ];
    blocks = annotateOutputs[blocks, hashes, outputs];
    sections = sectionsFrom[blocks];
    defCode = StringRiffle[#["Code"] & /@ sectionCells[sections, "definition"], "\n\n"];
    data = <|"meta" -> meta, "blocks" -> blocks, "sections" -> sections, "defCode" -> defCode|>;
    Block[{$sectionsTaken = {}},
        filled = applyDocFlag[buildNotebook[tmplName, data], Lookup[meta, "Flag", ""]];
        With[{dropped = droppedHeadings[blocks, sections, $sectionsTaken]},
            If[dropped =!= {}, Message[MarkdownToNotebook::dropped, cacheDocName, tmplName, dropped, $sectionsTaken]]]
    ];
    If[preserveSource, filled = withMarkdownSource[filled, text, tmplName]];
    (* assign deterministic CellIDs / ExpressionUUIDs last, so it also covers any
       cell added by withMarkdownSource *)
    filled = withDeterministicIDs[filled];

    Which[
        spec === Automatic || spec === "Notebook", filled,
        spec === "Association",
            <|"Notebook" -> filled, "Metadata" -> meta, "Sections" -> Keys[sections], "Template" -> tmplName|>,
        StringQ[spec] && StringEndsQ[ToLowerCase[spec], ".md"], markdownWithImages[blocks, meta, spec],
        True, exportDeterministicNB[spec, filled]
    ]
]
