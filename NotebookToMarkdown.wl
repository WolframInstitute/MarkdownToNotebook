(* NotebookToMarkdown - the inverse of MarkdownToNotebook. Given a notebook
   (expression / NotebookObject / .nb file path), recover a literate-markdown
   twin: frontmatter (when the cells indicate a resource template), the verbatim
   typed Input code, Usage signatures, Notes / property tables, and the standard
   cell-style sequence walked back to markdown blocks.

   Walker-only by design: any TaggingRules stash a forward run might have left
   behind is ignored, so this code is exercised on every input and round-trip
   quality is the walker's responsibility, not a memoized shortcut.

   A faithful round trip uses the front end's InputText export to recover code
   cells verbatim (preserving subscripts, `@`, `//`, `[[…]]`, `%`). The public
   entry points wrap the work in UsingFrontEnd; if the call fails (no FE
   reachable, e.g. a minimal Notebook[] expression handed in directly), the
   walker falls back to a pure-kernel boxToCode tree walk so it still produces
   output, just less faithfully for exotic 2D code shapes.

   Deliberately plain top-level definitions (no BeginPackage), the same shape
   as the forward converter, so a resource notebook can inline this file with a
   "#| file: NotebookToMarkdown.wl" cell and have it work on Get. *)

(* === decoration filters ===
   The resource templates (Demonstration, Symbol, ...) insert decorative cells
   inline with the heading TextData - the help-bubble opener that pops the
   "MoreInfo" guidance for each slot. The opener is a Cell wrapping a
   PaneSelectorBox of the "MoreInfoOpenerButtonTemplate"; the body it pops is
   a sibling Cell of style "MoreInfoText". Neither belongs in the recovered
   markdown - the source never mentioned them, the front end injected them.
   Return "" from inlineMd for any such cell so it falls out of the
   StringJoin. The broader match catches *any* PaneSelectorBox-in-a-Cell-in-
   TextData because such a thing is, by construction, a UI affordance the
   template injected (the source markdown has no way to express it). *)
decorationCellQ[Cell[BoxData[_PaneSelectorBox], ___]] := True
decorationCellQ[Cell[_, "MoreInfoText" | "MoreInfoTextOuter", ___]] := True
decorationCellQ[_] := False

(* === box -> LaTeX / character normalization: lives in Wolfram`Parser` ===
   The math serializer (ExportLaTeX) and the glyph <-> TeX/Unicode primitives
   (normStr, $mathTeX) live in the Wolfram`Parser` paclet, so the box -> LaTeX
   logic has one home instead of a private copy here. Its exports are reached
   through the n2m* wrappers below, which resolve each symbol BY NAME at call time.
   A bare Wolfram`Parser`x token in a definition would instead be an anchor the
   resource scraper follows, and deploying from a kernel that has run a conversion
   then embeds the paclet's whole private state - the warm compiled parser cache
   alone is ~430 MB - in the published function, whose DefinitionData the fetching
   kernel can no longer load.

   The paclet is loaded on USE: markdownOfNb, which every public entry reaches,
   calls ensureExportLaTeX[] first. A published function carries definitions, not
   this file's top-level evaluations, so a load-time call alone never runs in the
   kernel that fetches it. The check reads whether the paclet is loaded in this
   kernel rather than a flag, because a published function also carries its
   variables' values from the kernel that built it. *)
$n2mParserDir = FileNameJoin[{Replace[DirectoryName[$InputFileName], "" :> Directory[]], "examples", "Paclet", "WolframParser"}]
(* The submodule is this file's only when the file itself is read: a published function's
   symbols are in a FunctionRepository` context, and the path it carries names the
   deploying machine's checkout. *)
n2mVendoredParserDir[] := If[
    StringStartsQ[Context[n2mVendoredParserDir], "FunctionRepository`"] || ! DirectoryQ[$n2mParserDir],
    None,
    $n2mParserDir
]
n2mParserLoadedQ[] := Names["Wolfram`Parser`normStr"] =!= {} &&
    DownValues[Evaluate @ Symbol["Wolfram`Parser`normStr"]] =!= {}
(* The session whose attempt to load the paclet failed, so a kernel that cannot reach
   the paclet server tries once rather than on every call. *)
$n2mParserFailedSession = None
ensureExportLaTeX[] := Which[
    n2mParserLoadedQ[], True,
    $n2mParserFailedSession === $SessionID, False,
    True,
        With[{vendored = n2mVendoredParserDir[]},
            If[StringQ[vendored], PacletDirectoryLoad[vendored]]
        ];
        If[PacletFind["Wolfram/Parser"] === {}, PacletInstall["Wolfram/Parser"]];
        If[PacletFind["Wolfram/Parser"] =!= {}, Needs["Wolfram`Parser`"]];
        If[ n2mParserLoadedQ[],
            True,
            $n2mParserFailedSession = $SessionID;
            False
        ]
]
ensureExportLaTeX[]

(* No backticks in the template: Message reads a backtick pair as a StringForm slot. *)
NotebookToMarkdown::noparser =
    "The Wolfram/Parser paclet, which NotebookToMarkdown needs to write text and math, could not be loaded. Run PacletInstall[\"Wolfram/Parser\"] and try again.";

(* The paclet's exports, resolved by full name at call time. Every use below goes
   through these three. *)
n2mNormStr[args___] := Symbol["Wolfram`Parser`normStr"][args]
$n2mMathTeX := Symbol["Wolfram`Parser`$mathTeX"]
n2mExportLaTeX[args___] := Symbol["Wolfram`Parser`ExportLaTeX"][args]
(* ExportLaTeX's glyph -> TeX table stops at \[Ellipsis] -> \ldots, so the three
   other ellipsis glyphs serialize as their raw Unicode character. Map each back to
   its command, with the trailing space ExportLaTeX itself uses to terminate a
   command name; \[CenterEllipsis] is the reverse of MarkdownToNotebook's \cdots
   pre-substitution. The rules stop firing if the paclet grows the entries. *)
$ellipsisTeX = {
    "\[CenterEllipsis]" -> "\\cdots ",
    "\[VerticalEllipsis]" -> "\\vdots ",
    "\[DescendingEllipsis]" -> "\\ddots "
}
(* MarkdownToNotebook draws a modulus / norm as a one-cell GridBox with column
   dividers, a rule that spans the content height. Fold that grid back to the Abs /
   Norm TemplateBox BEFORE delegating: ExportLaTeX reads a bare one-cell GridBox as
   \begin{matrix}, and it is monolithic (it consumes the whole box tree rather than
   calling back per sub-box), so a rule keyed on the GridBox there would only catch a
   modulus standing alone, not the common |\psi(x)|^2 nested inside a SuperscriptBox.
   ExportLaTeX turns the templates back into \lvert / \lVert; a genuine matrix grid
   carries no dividers and falls through unchanged. *)
absGridQ[GridBox[{{_}}, opts___]] :=
    MatchQ[GridBoxDividers /. {opts}, {"Columns" -> {True, True}, ___}]
absGridQ[_] := False
absGridToTemplate[boxes_] := boxes //. {
    outer : GridBox[{{inner : GridBox[{{a_}}, ___]}}, ___] /;
        absGridQ[outer] && absGridQ[inner] :> TemplateBox[{a}, "Norm"],
    g : GridBox[{{a_}}, ___] /; absGridQ[g] :> TemplateBox[{a}, "Abs"]
}
(* box tree -> LaTeX math body (inverse of LaTeXMathParse); callers keep the name.
   The modulus fold runs on the boxes, the ellipsis remap on the serialized string. *)
walkerMath[x_] := StringReplace[
    n2mExportLaTeX[absGridToTemplate[x]], $ellipsisTeX]

(* === code-mode serializer ===
   Box-form WL code -> source string. A code cell's BoxData carries the user's
   surface form as a tree of RowBoxes whose leaves are tokens (operators,
   identifiers, literal whitespace); concatenating the leaves rebuilds the
   source verbatim, including the author's spacing and line breaks. That is
   simpler and more faithful than MakeExpression, which loses original spacing
   and (surprisingly) trips on multi-statement RowBoxes whose children include
   literal "\n" strings. The handful of 2D box types get one-dimensional
   surface equivalents - subscripts and superscripts have no surface form so we
   use the canonical functional one. *)
(* deactivate the four active PUA linear-syntax markers back to inert ASCII BEFORE
   normStr drops the whole PUA structural band - so a string-embedded box (a
   reactivated AssociationThread key, issue #44) round-trips md -> nb -> twin.md to
   the exact linear-syntax source instead of leaving broken SubscriptBox[...] text. *)
$linearSyntaxDeactivate = {
    FromCharacterCode[63425] -> "\\!", FromCharacterCode[63433] -> "\\(",
    FromCharacterCode[63432] -> "\\*", FromCharacterCode[63424] -> "\\)"};
(* The front end's structural private-use band (U+E000-U+F7FF) holds the language's
   own operator glyphs alongside the FE's layout markers, and normStr scrubs the whole
   band. Recovered code must RE-PARSE to the same expression, so every named character
   in the band is written back as its \[Name] escape before normStr sees it; only
   characters whose deletion cannot change a parse are dropped: the 13 inert ones, for
   which "a <glyph> b" parses as "a b" - pure spacing, page breaks, alignment - and the
   box chrome below. The rest carry structure, from \[Rule] and \[Equal] to the
   association brackets and the dagger family. \[LongEqual]
   matters twice over: normStr maps it to "=", which re-parses as Set, not Equal.
   Unnamed band characters have no escape and stay dropped. *)
$codeGlyphDrop = Characters[StringJoin[
    (* inert: no expression structure to lose *)
    "\[InvisibleSpace]\[NegativeVeryThinSpace]\[NegativeThinSpace]\[NegativeMediumSpace]",
    "\[NegativeThickSpace]\[AutoSpace]\[Continuation]\[RoundSpaceIndicator]",
    "\[PageBreakAbove]\[PageBreakBelow]\[DiscretionaryPageBreakAbove]",
    "\[DiscretionaryPageBreakBelow]\[AlignmentMarker]",
    (* box chrome: carries structure in a box, never authored in code *)
    "\[SpanFromLeft]\[SpanFromAbove]\[SpanFromBoth]\[AutoPlaceholder]\[AutoOperand]",
    "\[AutoLeftMatch]\[AutoRightMatch]\[InvisiblePrefixScriptBase]",
    "\[InvisiblePostfixScriptBase]\[EntityStart]\[EntityEnd]\[IndentingNewLine]",
    "\[Placeholder]\[SelectionPlaceholder]"]]
codeGlyphText[c_String] := With[{nm = Quiet @ CharacterName[c]},
    If[! MemberQ[$codeGlyphDrop, c] && StringQ[nm] && nm =!= "", "\\[" <> nm <> "]", ""]]
escapeCodeGlyphs[s_String] := StringReplace[s,
    c : RegularExpression["[\\x{E000}-\\x{F7FF}]"] :> codeGlyphText[c]]
(* === template notebooks ===
   A "NotebookTemplate" document's slots are the framework's TemplateBox forms
   (see MarkdownToNotebook's templateBoxes); walked back, each becomes the
   TemplateSlot["name"] / TemplateSlot["name", default] / TemplateExpression[expr]
   it was written as. The swap happens on the boxes BEFORE the front-end text
   call: the FE would otherwise render the slot's display form (its styled name),
   not code. A slot with no default is stored with "" in the default position. *)
$templateSlotBoxes = "NotebookTemplateSlot" | "NotebookTemplateExpression";
(* A slot name whose every occurrence carries the same default was declared once, in
   the source's `Slots:` frontmatter mapping (MarkdownToNotebook stamps that default on
   each occurrence). Those defaults are hoisted back into the mapping and the
   occurrences written bare; a default that varies between occurrences stays inline.
   Set per notebook in markdownOfNb before the walk, since codeText reads it. *)
$n2mSlotDefaults = <||>
slotDefaultsOf[nb_] := Module[{byName},
    byName = GroupBy[
        Cases[nb, TemplateBox[{n_String, d_, _, _}, "NotebookTemplateSlot", ___] :> {n, d}, Infinity],
        First -> Last];
    Association @ KeyValueMap[
        Function[{n, ds}, If[Length[DeleteDuplicates[ds]] === 1 && First[ds] =!= "", n -> First[ds], Nothing]],
        byName]]
templateSlotCode[b_] := b //. {
    TemplateBox[{name_, default_, _, _}, "NotebookTemplateSlot", ___] /;
        default === "" || Lookup[$n2mSlotDefaults, name, Missing[]] === default :>
        RowBox[{"TemplateSlot", "[", name, "]"}],
    TemplateBox[{name_, default_, _, _}, "NotebookTemplateSlot", ___] :>
        RowBox[{"TemplateSlot", "[", RowBox[{name, ",", " ", default}], "]"}],
    TemplateBox[{expr_, _, _}, "NotebookTemplateExpression", ___] :>
        RowBox[{"TemplateExpression", "[", expr, "]"}]
}
boxToCode[s_String] :=
    n2mNormStr @ escapeCodeGlyphs @ StringReplace[s, $linearSyntaxDeactivate]
(* multi-statement Input cells store as BoxData[{b1, ";", "\n", b2, ...}] -
   a bare List of boxes. Without this rule the headless boxToCode fallback
   dumps the raw box tree via ToString[InputForm] (issue #16). *)
boxToCode[xs_List] := StringJoin[boxToCode /@ xs]
boxToCode[RowBox[xs_List]] := StringJoin[boxToCode /@ xs]
boxToCode[FractionBox[a_, b_, ___]] := boxToCode[a] <> "/" <> boxToCode[b]
boxToCode[SqrtBox[a_, ___]] := "Sqrt[" <> boxToCode[a] <> "]"
boxToCode[SubscriptBox[a_, b_, ___]] := "Subscript[" <> boxToCode[a] <> ", " <> boxToCode[b] <> "]"
boxToCode[SuperscriptBox[a_, b_, ___]] := boxToCode[a] <> "^" <> boxToCode[b]
boxToCode[SubsuperscriptBox[a_, b_, c_, ___]] := boxToCode[a] <> "_" <> boxToCode[b] <> "^" <> boxToCode[c]
boxToCode[OverscriptBox[a_, _, ___]] := boxToCode[a]
boxToCode[FormBox[b_, ___]] := walkerMath[b]
(* an Iconize icon: an InterpretationBox whose display tree is front-end
   decoration (a DynamicModuleBox around an "IconizedObject" TemplateBox) and
   whose real content is the held expression in the interpretation slot, so
   the code walk emits that expression's InputForm text. HoldForm has no
   SequenceHold, so a held Sequence of several iconized expressions splices
   structurally without evaluating; each piece prints through a
   HoldAllComplete function and they emit comma-separated. *)
iconizedBoxQ[InterpretationBox[disp_, _, ___]] :=
    ! FreeQ[HoldComplete[disp], TemplateBox[_, "IconizedObject", ___]]
iconizedBoxQ[_] := False
iconizedCode[ib : InterpretationBox[_, _, ___]] := iconizedMarker[ib] <> StringRiffle[
    List @@ Map[
        Function[e, ToString[Unevaluated[e], InputForm], HoldAllComplete],
        Extract[ib, 2, HoldForm]],
    ", "]
(* the comment MarkdownToNotebook reads back as the same icon, for an icon with a name of its own:
   (*Iconize["label"]*), or (*Iconize*) for a string named by its count of lines alone; no comment
   for an icon the front end named by its kind *)
iconizedMarker[InterpretationBox[disp_, e_, ___]] := With[{name = FirstCase[HoldComplete[disp],
        StyleBox[n_String /; StringMatchQ[n, "\"" ~~ ___ ~~ "\""], "IconizedCustomName", ___] :> StringTake[n, {2, -2}], None, Infinity]},
    Which[
        name === None, "",
        StringQ[Unevaluated[e]], With[{lines = ToString[iconizedLines[e]] <> If[iconizedLines[e] === 1, " line", " lines"]},
            Which[
                name === lines, "(*Iconize*)",
                StringEndsQ[name, ", " <> lines], "(*Iconize[" <> ToString[StringDrop[name, -(StringLength[lines] + 2)], InputForm] <> "]*)",
                True, "(*Iconize[" <> ToString[name, InputForm] <> "]*)"]],
        True, "(*Iconize[" <> ToString[name, InputForm] <> "]*)"]]
SetAttributes[iconizedMarker, HoldAllComplete]
iconizedLines[s_String] := StringCount[s, "\n"] + If[s === "" || StringEndsQ[s, "\n"], 0, 1]
(* a typeset input sub-expression (MarkdownToNotebook's Typeset rules and inline
   marker): the display is a FormBox in a box form, the interpretation the code as
   written. It walks back as that code behind the comment naming its form, which
   re-converts to the same box - the display is never code. *)
typesetBoxQ[InterpretationBox[FormBox[_, f_Symbol], _, ___]] := MemberQ[$BoxForms, f]
typesetBoxQ[_] := False
typesetCode[InterpretationBox[FormBox[_, f_Symbol], e_, ___]] :=
    "(*" <> SymbolName[f] <> "*)" <> ToString[Unevaluated[e], InputForm]
boxToCode[ib : InterpretationBox[_, ___]] /; iconizedBoxQ[ib] := iconizedCode[ib]
boxToCode[ib : InterpretationBox[_, ___]] /; typesetBoxQ[ib] := typesetCode[ib]
boxToCode[InterpretationBox[disp_, ___]] := boxToCode[disp]
boxToCode[TagBox[disp_, ___]] := boxToCode[disp]
boxToCode[StyleBox[disp_, ___]] := boxToCode[disp]
(* an auto-linked symbol in code / math is just its bare name *)
boxToCode[TemplateBox[{lbl_, ___}, "PackageLink" | "RefLink" | "RefLinkPlain", ___]] :=
    FirstCase[{lbl}, s_String :> s, "", Infinity]
boxToCode[tb : TemplateBox[_, $templateSlotBoxes, ___]] := boxToCode[templateSlotCode[tb]]
boxToCode[TemplateBox[{x_}, "Ket"]] := "|" <> boxToCode[x] <> "\[RightAngleBracket]"
boxToCode[TemplateBox[{x_}, "Bra"]] := "\[LeftAngleBracket]" <> boxToCode[x] <> "|"
boxToCode[TemplateBox[{x_, y_}, "Braket" | "BraKet"]] :=
    "\[LeftAngleBracket]" <> boxToCode[x] <> "|" <> boxToCode[y] <> "\[RightAngleBracket]"
boxToCode[other_] := ToString[other, InputForm]

(* === inline emphasis wrapper ===
   wrap a markdown run in italic / bold asterisk markers, but NOT when it is
   punctuation / bracket only (italicising "]" gives a stray "*]*"), and NOT
   when it is already wrapped at the same level. *)
emWrap[s_String, mark_String] := Which[
    s === "" || StringMatchQ[s, (PunctuationCharacter | WhitespaceCharacter | "[" | "]" | "{" | "}" | "(" | ")") ..], s,
    (* match the literal mark; a bare "*" in a StringMatchQ pattern is the
       abbreviated-wildcard, which matches "" on both ends and reports every
       string as already-wrapped, dropping the marks (issue #54) *)
    StringMatchQ[s, Verbatim[mark] ~~ Except["*"] .. ~~ Verbatim[mark]], s,
    True, mark <> s <> mark
]

(* === string cleaner for inline captions ===
   A placeholder string in an authoring nb is stored as front-end linear syntax:
   "<PUA lead-in>StyleBox["x", "TI"]<PUA close>". The linear-syntax markers are
   private-use characters; convert StyleBox["x","TI"] -> *x*, SubscriptBox ->
   $_{}$ etc., then drop the PUA markers and map formal/script/etc. glyphs.
   Do NOT put the raw linear-syntax form in this source: Get would parse it
   back into boxes. *)
dq[s_String] := StringTrim[StringTrim[StringTrim[s], "\""], "()" | "(" | ")"]
mathDq[x_String] := StringReplace[dq[x], Normal @ $n2mMathTeX]
(* normStr FIRST (not stripStructPUA): it maps the script/gothic/double-struck
   PUA letters to their Unicode glyphs and only then drops the remaining FE
   structural markers, so styled letters survive instead of being scrubbed with
   the markers (issue #31). *)
cleanStr[s_String] := n2mNormStr @ StringReplace[n2mNormStr[s], {
    "StyleBox[\"" ~~ Shortest[v__] ~~ "\", \"TI\"]" :> "*" <> v <> "*",
    "DisplayForm[StyleBox[" ~~ Shortest[v__] ~~ ", TI]]" :> "*" <> v <> "*",
    "StyleBox[" ~~ Shortest[v__] ~~ ", TI]" :> "*" <> v <> "*",
    "SubsuperscriptBox[" ~~ Shortest[a__] ~~ ", " ~~ Shortest[b__] ~~ ", " ~~ Shortest[c__] ~~ "]" :> "$" <> mathDq[a] <> "_{" <> mathDq[b] <> "}^{" <> mathDq[c] <> "}$",
    "SubscriptBox[" ~~ Shortest[a__] ~~ ", " ~~ Shortest[b__] ~~ "]" :> "$" <> mathDq[a] <> "_{" <> mathDq[b] <> "}$",
    "SuperscriptBox[" ~~ Shortest[a__] ~~ ", " ~~ Shortest[b__] ~~ "]" :> "$" <> mathDq[a] <> "^{" <> mathDq[b] <> "}$"
}]

(* === plain text extractor (titles, ObjectName, sectionTitle) === *)
cellPlain[s_String] := n2mNormStr[s]
cellPlain[TextData[xs_List]] := StringJoin[cellPlain /@ xs]
cellPlain[TextData[x_]] := cellPlain[x]
cellPlain[c_Cell] /; decorationCellQ[c] := ""
cellPlain[Cell[c_, ___]] := cellPlain[c]
cellPlain[BoxData[b_]] := boxToCode[b]
cellPlain[StyleBox[s_, ___]] := cellPlain[s]
cellPlain[ButtonBox[n_String, ___]] := n
cellPlain[_] := ""

(* === signature serialiser ===
   A Usage call box "Sym[...]" renders to <code>[Sym]()[*x*, *y*]</code>:
     - a Link ButtonBox -> [Name]()
     - the head bare identifier of a call -> [Name]() (linked)
     - an italic (TI) string arg -> *arg*
     - a subscript -> $base_{i}$ (canonical inline math, base INSIDE the math:
       MarkdownToNotebook's mathArgsToTemplate round-trips this to a clean
       subscript; the looser *base*$_i$ form round-trips broken)
     - operators / brackets / commas / arrows pass literally. *)
(* a documentation-link TemplateBox (PackageLink / RefLink / RefLinkPlain) that the
   front end auto-links into a signature head or an inline symbol mention. Recover
   the inferred-link markdown "[Name]()" (or "[Name](uri)" when the uri tail is not
   the name). Without this the raw box dumped into the output as ToString[..]. *)
$linkTemplates = "PackageLink" | "RefLink" | "RefLinkPlain";
linkBoxName[TemplateBox[{lbl_, ___}, $linkTemplates, ___]] := FirstCase[{lbl}, s_String :> s, "", Infinity]
linkBoxUri[TemplateBox[{_, uri_String, ___}, $linkTemplates, ___]] := uri
linkBoxUri[_] := ""
linkTemplateBoxQ[TemplateBox[{_, _String, ___}, $linkTemplates, ___]] := True
linkTemplateBoxQ[_] := False
inferredLinkMd[tb_] := With[{name = linkBoxName[tb], uri = linkBoxUri[tb]},
    Which[
        name === "", "",
        (* a single letter is a signature placeholder the front end over-linked into
           a bogus "paclet:ref/A" chip - render it as the italic placeholder it is,
           not a link (a real one-letter symbol reference is vanishingly rare) *)
        StringLength[name] === 1, "*" <> name <> "*",
        StringEndsQ[uri, "/" <> name], "[" <> name <> "]()",
        True, "[" <> name <> "](" <> uri <> ")"
    ]]

sig[s_String] := cleanStr[s]
sig[bb_ButtonBox] := "[" <> cellPlain[bb[[1]]] <> "]()"
sig[tb_TemplateBox] /; linkTemplateBoxQ[tb] := inferredLinkMd[tb]
(* a hand-authored signature wraps the head's link in the HyperlinkDefault
   template, and types an argument as a text cell of its own *)
sig[TemplateBox[{bb_ButtonBox, ___}, "HyperlinkDefault", ___]] := sig[bb]
sig[c : Cell[content : (_TextData | _String | _BoxData), ___]] /; ! decorationCellQ[c] := sig[content]
sig[(TextData | BoxData)[xs_List]] := StringJoin[sig /@ xs]
sig[(TextData | BoxData)[x_]] := sig[x]
sig[StyleBox[s_String, "TI", ___]] := emWrap[n2mNormStr[s], "*"]
sig[StyleBox[s_, ___]] := sig[s]
sig[SubscriptBox[a_, b_]] := "$" <> sigSub[a] <> "_{" <> sigSub[b] <> "}$"
sig[SuperscriptBox[a_, b_]] := "$" <> sigSub[a] <> "^{" <> sigSub[b] <> "}$"
sig[SubsuperscriptBox[a_, b_, c_]] := "$" <> sigSub[a] <> "_{" <> sigSub[b] <> "}^{" <> sigSub[c] <> "}$"
sig[FractionBox[a_, b_]] := sig[a] <> "/" <> sig[b]
sig[RowBox[xs_List]] := Which[
    MatchQ[xs, {_String, "[", ___}] && StringMatchQ[First[xs], LetterCharacter ~~ (WordCharacter | "$") ...],
        "[" <> First[xs] <> "]()" <> StringJoin[sig /@ Rest[xs]],
    (* an auto-linked head: "RicciTensor[m]" where RicciTensor is a link chip *)
    MatchQ[xs, {_?linkTemplateBoxQ, "[", ___}],
        inferredLinkMd[First[xs]] <> StringJoin[sig /@ Rest[xs]],
    True, StringJoin[sig /@ xs]]
sig[FormBox[b_, ___]] := sig[b]
sig[f_Symbol] := SymbolName[f]
sig[other_] := n2mNormStr @ boxToCode[other]
sigSub[StyleBox[s_, ___]] := sigSub[s]
sigSub[s_String] := StringReplace[n2mNormStr[s], Normal @ $n2mMathTeX]
sigSub[RowBox[xs_List]] := StringJoin[sigSub /@ xs]
sigSub[x_] := walkerMath[x]
sigBox[x_] := sig[x]

(* a call-form rendered as inline math, for a narrative (non-doc) notebook
   (issue #38): the head goes upright via \mathrm so a multi-letter name is not an
   italic product, and the arguments walk as ordinary math. The <code>[Sym]()[...]
   signature DSL is kept only on a doc page (an ObjectName cell), where MTN's
   forward parser round-trips it. *)
callFormHead[s_String] := If[
    StringLength[s] > 1 && StringMatchQ[s, (LetterCharacter | DigitCharacter) ..],
    "\\mathrm{" <> s <> "}", walkerMath[s]]
callFormHead[StyleBox[s_, ___]] := callFormHead[s]
callFormHead[s_Symbol] := callFormHead[SymbolName[s]]
callFormHead[h_] := walkerMath[h]
callFormMath[FormBox[b_, ___]] := callFormMath[b]
callFormMath[RowBox[{h_, rest___}]] := callFormHead[h] <> StringJoin[walkerMath /@ {rest}]
callFormMath[other_] := walkerMath[other]

(* does a box tree carry 2D math structure (so it should render as $...$, not `code`)? *)
mathyQ[b_] := ! FreeQ[b, _SubscriptBox | _SuperscriptBox | _SubsuperscriptBox |
    _FractionBox | _SqrtBox | _RadicalBox | _OverscriptBox | _UnderscriptBox | _UnderoverscriptBox |
    _GridBox | _FormBox |
    TemplateBox[_, "Ket" | "Bra" | "Braket" | "BraKet" | "SuperDagger" | "Dagger" | "Conjugate" | "Abs" | "Norm"]]

(* a flat formula may have no 2D structure but still carry math-only glyphs -
   Greek (U+0370..03FF), letterlike script (U+2100..214F), the Mathematical
   Alphanumeric Symbols block (U+1D400..1D7FF, where \mathbb / \mathfrak / script
   letters land after normStr's PUA mapping, issue #52), or the Wolfram
   math-letter / constant PUA band (U+F6B2..F7E4). Treat those as math too,
   so the InlineFormula dispatch routes them to "$...$" rather than the code
   fallback (issue #15). *)
mathCharQ[c_String] := With[{n = First @ ToCharacterCode[c]},
    880 <= n <= 1023 || 8448 <= n <= 8527 || 119808 <= n <= 120831 || 63154 <= n <= 63460 ||
    n === 8230 || (8704 <= n <= 8959)]   (* … (U+2026) and the Mathematical Operators block *)
(* flat operator-math with no 2D structure and no math glyphs - "\dim c = c",
   "a = b", "F = dA + A" - which mathyQ / mathCharQ both miss, sending genuine math
   to the code fallback. The tells: a Plain-slanted operator name (\dim / \sin / ...,
   which a code span never carries) or italic math letters joined by a relational /
   arithmetic operator. A call / Part / list is caught earlier as a code span, so
   this never fires on a signature. *)
$mathBinaryOps = {"=", "+", "-", "<", ">", "\[Times]", "\[Equal]", "\[LessEqual]",
    "\[GreaterEqual]", "\[NotEqual]", "\[PlusMinus]", "\[Wedge]", "\[Element]",
    "\[TensorProduct]", "\[CircleTimes]", "\[Congruent]", "\[TildeTilde]",
    "\[TildeEqual]", "\[TildeFullEqual]", "\[Proportional]", "\[RightArrow]"};
flatMathQ[b_] := ! FreeQ[b, FontSlant -> "Plain"] ||
    (! FreeQ[b, StyleBox[_, "TI", ___]] && ! FreeQ[b, Alternatives @@ $mathBinaryOps]) ||
    (* a product of two or more italic math letters with no bracket structure - "$Cc$",
       "$ab$" - is math, not a code span (a call / Part / list is caught earlier) *)
    (Count[b, StyleBox[_String, "TI", ___], Infinity] >= 2 && FreeQ[b, "[" | "\[LeftDoubleBracket]"])
mathLikeQ[b_] := mathyQ[b] || flatMathQ[b] || ! FreeQ[b, s_String /; AnyTrue[Characters[s], mathCharQ]]

(* a non-Link call box (Sym[...], "name"[...], *circ*[...]) is a SIGNATURE, not
   a formula, so it should render as <code> even without a Link BaseStyle.
   Guard out heavy-math boxes so a functional-form formula (e.g. Tr[Sqrt[...]])
   stays $...$. A code signature is sometimes authored inside a TraditionalForm
   FormBox; unwrap so it still routes to <code> rather than $...$ math (where
   literal {} / [] would become invisible TeX grouping). *)
sigCallBoxQ[RowBox[{h_, "[", ___}] ? (FreeQ[#, SqrtBox | FractionBox | RadicalBox | UnderoverscriptBox] &)] :=
    MatchQ[h, _Symbol | _String | StyleBox[_, "TI", ___]] || linkTemplateBoxQ[h]
sigCallBoxQ[FormBox[b_, ___]] := sigCallBoxQ[b]
sigCallBoxQ[_] := False

(* === inline TextData -> markdown text ===
   Patterns mirror the forward parser's inlineTextData output so a round trip
   preserves formatting choices. *)
inlineMd[s_String] := cleanStr[s]
inlineMd[c_Cell] /; decorationCellQ[c] := ""

(* StyleBox: TI-wrapped subscript/superscript becomes canonical inline math
   (the most-specific cases win pattern dispatch); a TI / TB wrap becomes
   italic / bold; a "Code" wrap is a code span. *)
inlineMd[StyleBox[SubscriptBox[a_, b_], "TI", ___]] := "$" <> walkerMath[a] <> "_{" <> walkerMath[b] <> "}$"
inlineMd[StyleBox[SuperscriptBox[a_, b_], "TI", ___]] := "$" <> walkerMath[a] <> "^{" <> walkerMath[b] <> "}$"
inlineMd[StyleBox[s_, "TI", ___]] := emWrap[inlineMd[s], "*"]
inlineMd[StyleBox[s_, "Code", ___]] := "`" <> boxToCode[s] <> "`"
inlineMd[StyleBox[s_, opts___]] := With[{styles = {opts}, inner = inlineMd[s]},
    Which[
        MemberQ[styles, FontSlant -> "Italic"], emWrap[inner, "*"],
        MemberQ[styles, "TB"] || MemberQ[styles, FontWeight -> "Bold"], emWrap[inner, "**"],
        True, inner
    ]
]

(* paclet-link button -> [Name]() (the inferred form the forward parser knows). *)
inlineMd[ButtonBox[name_String, BaseStyle -> "Link", ButtonData -> uri_String, ___]] :=
    "[" <> name <> "](" <> If[StringStartsQ[uri, "paclet:"], "", uri] <> ")"
(* hyperlink button -> [text](url). *)
inlineMd[ButtonBox[name_String, BaseStyle -> "Hyperlink", ButtonData -> {URL[u_String], ___}, ___]] :=
    "[" <> name <> "](" <> u <> ")"
(* a generic ButtonBox - the FE often wraps the label in a StyleBox/RowBox and
   may give BaseStyle a Dynamic mouse-over. Treat it as an inferred symbol link. *)
inlineMd[bb_ButtonBox] := "[" <> cellPlain[bb[[1]]] <> "]()"
(* a web link made with Insert > Hyperlink (HyperlinkTemplate: label, {URL[u], None},
   ...) or formatted from Hyperlink[...] (HyperlinkURL: label, u) -> [label](u); a
   HyperlinkDefault template wraps a link button, which renders as itself *)
inlineMd[TemplateBox[{lbl_, {URL[u_String], ___}, ___}, "HyperlinkTemplate" | "HyperlinkURL", ___]] :=
    "[" <> cellPlain[lbl] <> "](" <> u <> ")"
inlineMd[TemplateBox[{lbl_, u_String, ___}, "HyperlinkURL", ___]] := "[" <> cellPlain[lbl] <> "](" <> u <> ")"
inlineMd[TemplateBox[{bb_ButtonBox, ___}, "HyperlinkDefault", ___]] := inlineMd[bb]
inlineMd[Cell[BoxData[tb : TemplateBox[_, "HyperlinkTemplate" | "HyperlinkURL" | "HyperlinkDefault", ___]], ___]] :=
    inlineMd[tb]

(* An InlineMath cell (BookToolsStyles) is a "$math$" span by style alone: the
   book stylesheet sizes inline math itself, so the cell carries no FormBox or
   FontSize marker and no content gate applies. walkerMath unwraps a FormBox
   when one is present, so a single rule covers both box shapes. *)
inlineMd[Cell[BoxData[b_], "InlineMath", ___]] := "$" <> walkerMath[b] <> "$"

(* In a Function Repository definition notebook an InlineFormula is what the toolbar's
   Template Input makes of the code text (MarkdownToNotebook builds a code span the same
   way), so it walks back to that text in a code span: the TI and link wrappers Template
   Input adds are dropped (it adds them again), and the tokens are spaced around infix
   operators and after commas for reading, whitespace Template Input drops again. A lone
   variable is "*f*", a link button "[Name]()" and typeset math "$...$", as on any page.
   These rules precede the general InlineFormula rules below: the ones of equal pattern
   generality are tried in the order they are defined. *)
$functionResourceQ = False
$frSpacedInfix = {"=", ":=", "->", ":>", "//", "/.", "//.", "/;", "==", "===", "=!=", "!=",
    "&&", "||", "+", "-", "<>", "@@", "/@", "@@@", "^=", "^:=", "+=", "-=", "<", ">", "<=", ">=",
    "|", "\[Rule]", "\[RuleDelayed]", "\[Equal]", "\[LessEqual]", "\[GreaterEqual]", "\[NotEqual]"};
frArgumentQ[s_String] := StringMatchQ[s, RegularExpression["[a-z\\x{3b1}-\\x{3c9}][A-Za-z0-9]*"]]
frSpacedQ[toks_List, i_Integer] := 1 < i < Length[toks] && MemberQ[$frSpacedInfix, toks[[i]]]
frSep[toks_List, parts_List, i_Integer] := If[
    frSpacedQ[toks, i] || frSpacedQ[toks, i + 1] || MemberQ[{",", ";"}, toks[[i]]] ||
        (StringEndsQ[parts[[i]], WordCharacter] && StringStartsQ[parts[[i + 1]], WordCharacter]),
    " ", ""]
(* a row with whitespace tokens is literal input (a span that is not Wolfram Language
   code, or one built before Template Input), kept exactly as it was typed *)
frCode[RowBox[xs_List]] /; MemberQ[xs, s_String /; StringMatchQ[s, WhitespaceCharacter ..]] := StringJoin[frCode /@ xs]
frCode[RowBox[xs_List]] := With[{parts = frCode /@ xs},
    If[Length[parts] < 2, StringJoin[parts],
        StringJoin @ Riffle[parts, Table[frSep[xs, parts, i], {i, Length[parts] - 1}]]]]
frCode[(StyleBox | TagBox | ButtonBox)[b_, ___]] := frCode[b]
frCode[SubscriptBox[a_, i_, ___]] := frCode[a] <> "$" <> frCode[i]
(* a string literal Template Input wrote with a TI word inside it, "\"\!\(\*StyleBox[\"word\",\"TI\"]\)\"" *)
frCode[s_String] := boxToCode @ StringReplace[s,
    "\!\(\*StyleBox[\"" ~~ w : Shortest[__] ~~ "\",\"TI\"]\)" :> w]
frCode[b_] := boxToCode[b]
inlineMd[Cell[BoxData[StyleBox[s_String, "TI", ___]], "InlineFormula", ___]] /; $functionResourceQ :=
    If[frArgumentQ[s], "*" <> s <> "*", "`" <> frCode[s] <> "`"]
inlineMd[Cell[BoxData[TagBox[ButtonBox[StyleBox[name_String, "SymbolsRefLink", ___], ___], ___]], "InlineFormula", ___]] /; $functionResourceQ :=
    "`" <> name <> "`"
inlineMd[c : Cell[BoxData[s_String], "InlineFormula", ___]] /; $functionResourceQ && ! decorationCellQ[c] :=
    "`" <> frCode[s] <> "`"
inlineMd[c : Cell[BoxData[b_], "InlineFormula", ___]] /; $functionResourceQ && ! decorationCellQ[c] &&
    ! MatchQ[b, _FormBox | _ButtonBox | StyleBox[_, "TI", ___] | (_TemplateBox ? linkTemplateBoxQ)] :=
    "`" <> frCode[b] <> "`"

(* An InlineFormula cell wraps either a FormBox (typeset math from a "$...$"
   span), a Link/call box (a "`Symbol`" or call-form signature), a 2D math
   tree, or a plain WL box tree. Dispatch on the shape so a signature renders
   as <code>[Sym]()[...]</code>, real math as $math$, and a plain backticked
   code-span as `code`. *)
inlineMd[Cell[BoxData[FormBox[b_, ___]], "InlineFormula", ___]] := "$" <> walkerMath[b] <> "$"
inlineMd[Cell[BoxData[StyleBox[s_, "TI", ___]], "InlineFormula", ___]] :=
    (* a TI string inside an InlineFormula is a "*x*" signature placeholder ONLY on
       a doc page; in a narrative notebook it can only have come from a "$x$" span,
       so route it back to math (issue #53) *)
    If[mathLikeQ[s] || ! $docPageQ, "$" <> walkerMath[s] <> "$", "*" <> boxToCode[s] <> "*"]
inlineMd[Cell[BoxData[ButtonBox[a___]], "InlineFormula", ___]] := inlineMd[ButtonBox[a]]
inlineMd[Cell[BoxData[TagBox[bb_ButtonBox, ___]], "InlineFormula", ___]] := inlineMd[bb]
(* a typed documentation link (PackageLink / RefLink / RefLinkPlain TemplateBox) in
   prose walks back to the inferred-link form "[Name]()" when the URI's tail is the
   name itself (MarkdownToNotebook re-infers the target), and to an explicit
   "[Name](uri)" otherwise. Without this the chip fell through to a plain
   backtick code span, demoting every symbol link on the page. *)
inlineMd[Cell[BoxData[tb_TemplateBox], "InlineFormula", ___]] /; linkTemplateBoxQ[tb] := inferredLinkMd[tb]
(* an inferred link "[Manifold]()" builds to a BARE symbol name in an InlineFormula
   (the documentation build auto-links it later), indistinguishable from an authored
   code span. On a doc page the convention is that a bare CamelCase symbol mention
   IS a link, so walk it back to the inferred form rather than demoting to `code`. *)
inferredSymbolQ[s_String] := StringLength[s] >= 2 &&
    StringMatchQ[s, (_?UpperCaseQ) ~~ (WordCharacter | "$" | "`") ..]
inlineMd[c0 : Cell[BoxData[s_String], "InlineFormula", ___]] /;
    ! decorationCellQ[c0] && $docPageQ && inferredSymbolQ[s] := "[" <> s <> "]()"
(* a list / association literal ("{{A}}") on a doc page is inline WL code, written
   <code>...</code> like a call so the choice is consistent across code spans *)
docListBoxQ[RowBox[{"{" | "\[LeftAssociation]", ___}]] := True
docListBoxQ[_] := False
inlineMd[c0 : Cell[BoxData[b_], "InlineFormula", ___]] /; ! decorationCellQ[c0] := Which[
    ! FreeQ[b, BaseStyle -> "Link" | "Hyperlink"], "<code>" <> sigBox[b] <> "</code>",
    sigCallBoxQ[b] && ($docPageQ || MatchQ[b, _FormBox]), "<code>" <> sigBox[b] <> "</code>",
    $docPageQ && docListBoxQ[b], "<code>" <> sigBox[b] <> "</code>",
    sigCallBoxQ[b], "$" <> callFormMath[b] <> "$",
    (* narrative notebook (no signature DSL): TI content in an InlineFormula is a
       "$...$" span of italic letters, e.g. $cz$ -> RowBox of TI (issue #53) *)
    ! $docPageQ && ! FreeQ[b, StyleBox[_, "TI", ___]], "$" <> walkerMath[b] <> "$",
    mathLikeQ[b], "$" <> walkerMath[b] <> "$",
    True, With[{c = cleanStr[boxToCode[b]]},
        (* a styled-string placeholder ("name" with TI) cleans to contain *...*;
           emit as bare italic prose, not a backtick code span (asterisks don't
           render in code). *)
        If[StringContainsQ[c, "*"], c, "`" <> c <> "`"]]
]

(* a generic BoxData wrapper in a Cell: unwrap a nested Cell, route call-form
   to <code>, 2D math to $...$, otherwise emit as inline code. *)
inlineMd[c0 : Cell[BoxData[b_], ___]] /; ! decorationCellQ[c0] :=
    Which[
        MatchQ[b, _Cell], inlineMd[b],
        sigCallBoxQ[b] && ($docPageQ || MatchQ[b, _FormBox]), "<code>" <> sigBox[b] <> "</code>",
        sigCallBoxQ[b], "$" <> callFormMath[b] <> "$",
        mathLikeQ[b], "$" <> walkerMath[b] <> "$",
        True, "`" <> boxToCode[b] <> "`"
    ]
inlineMd[BoxData[b_]] := If[mathLikeQ[b], "$" <> walkerMath[b] <> "$", "`" <> boxToCode[b] <> "`"]

(* TraditionalForm / StandardForm math at the inline level. *)
inlineMd[FormBox[box_, TraditionalForm | StandardForm, ___]] :=
    "$" <> walkerMath[box] <> "$"
inlineMd[FractionBox[a_, b_]] := "$" <> walkerMath[a] <> "/" <> walkerMath[b] <> "$"
inlineMd[SubscriptBox[a_, b_]] := "$" <> walkerMath[a] <> "_" <> walkerMath[b] <> "$"
inlineMd[SuperscriptBox[a_, b_]] := "$" <> walkerMath[a] <> "^" <> walkerMath[b] <> "$"
inlineMd[SqrtBox[a_]] := "$\\sqrt{" <> walkerMath[a] <> "}$"
inlineMd[OverscriptBox[a_, "^"]] := "$\\hat{" <> walkerMath[a] <> "}$"

(* nested cells (a doc table cell can wrap its prose several Cells deep:
   Cell[TextData[Cell[BoxData[Cell[TextData[...],"TableText"]]]]]). Recurse into
   the content instead of letting boxToCode ToString-dump the inner Cell:
   a TEXT cell (TextData / String content) -> unwrap to its content, with or
   without a style (an argument typed as a cell of its own carries none). *)
(* a literal code span: a verbatim token (a path, a URL, a lone operator) is a string
   InlineCode cell, a double-backtick span an InlineCode StyleBox inside one. Defined
   ahead of the text-cell unwrap below, which would otherwise take the string cell. *)
inlineMd[Cell[s_String, "InlineCode", ___]] := "`" <> s <> "`"
inlineMd[Cell[BoxData[StyleBox[s_String, "InlineCode", ___]], "InlineCode", ___]] := "``" <> s <> "``"
inlineMd[c0 : Cell[content : (_TextData | _String), ___]] /; ! decorationCellQ[c0] := inlineMd[content]

inlineMd[RowBox[xs_List]] := StringJoin[inlineMd /@ xs]
inlineMd[TextData[xs_List]] := StringJoin[inlineMd /@ xs]
inlineMd[TextData[x_]] := inlineMd[x]
inlineMd[TagBox[x_, ___]] := inlineMd[x]
inlineMd[InterpretationBox[x_, ___]] := inlineMd[x]
inlineMd[other_] := ToString[other, InputForm]

(* === faithful Input code via FE InputText, with a kernel-only fallback ===
   The front end's "InputText" export packet gives the verbatim typed source of
   a Cell, preserving subscripts (a_1), `@`, `//`, `[[…]]`, `%`, the author's
   spacing, and 2D box content as their linear-syntax equivalents - faithful to
   what the user typed. CallFrontEnd needs a live FE link, so the public entry
   wraps the whole walk in UsingFrontEnd. When that fails (no FE reachable,
   e.g. a minimal Notebook[] handed in directly with no kernel-FE link), fall
   back to a pure-kernel boxToCode tree walk so the walker still produces
   output, just less faithful for exotic 2D code shapes. *)
feInputText[bd_] := Module[{r},
    r = MathLink`CallFrontEnd[FrontEnd`ExportPacket[Cell[bd, "Input"], "InputText"]];
    StringTrim @ If[MatchQ[r, {_String, ___}], First[r], ToString[r]]
]
(* Strip a wrapping TagBox / InterpretationBox before handing the cell to
   the FE - InputText preserves these wrappers as their linear-syntax TagBox[...]
   box form (the FE thinks they're meaningful 2D structure) and
   surfaces them in the recovered fence as raw box source instead of the
   code the cell visually renders as. Every other walker (boxToCode,
   inlineMd, walkerMath) already unwraps these heads (issue #6). *)
codeText[BoxData[b_]] /; ! FreeQ[b, TemplateBox[_, $templateSlotBoxes, ___]] :=
    codeText[BoxData[templateSlotCode[b]]]

codeText[BoxData[TagBox[b_, ___]]] := codeText[BoxData[b]]
codeText[BoxData[ib : InterpretationBox[b_, ___]]] /; ! iconizedBoxQ[ib] && ! typesetBoxQ[ib] := codeText[BoxData[b]]
(* an Iconize icon is content, not a wrapper: swap each one for its stored
   interpretation's text BEFORE the FE call, so the FE path and the kernel
   fallback both see plain code where the icon sat *)
codeText[BoxData[b_]] /; ! FreeQ[b, ib : InterpretationBox[_, ___] /; iconizedBoxQ[ib]] :=
    codeText[BoxData[b /. ib : InterpretationBox[_, ___] /; iconizedBoxQ[ib] :> iconizedCode[ib]]]
(* likewise a typeset sub-expression, swapped for its marker and code *)
codeText[BoxData[b_]] /; ! FreeQ[b, ib : InterpretationBox[_, ___] /; typesetBoxQ[ib]] :=
    codeText[BoxData[b /. ib : InterpretationBox[_, ___] /; typesetBoxQ[ib] :> typesetCode[ib]]]
codeText[bd : BoxData[b_]] := Module[{r},
    r = Quiet @ Check[feInputText[bd], $Failed];
    If[StringQ[r] && r =!= "", r, boxToCode[b]]
]
codeText[c : Cell[BoxData[b_], ___]] := codeText[BoxData[b]]
(* String-content Input cells: re-escape any private-use-area glyph back to
   its canonical WL form (`\[ImaginaryI]` U+F74E -> `I`, `\[ExponentialE]`
   -> `E`, named-letter glyphs -> their `\[Name]` escape) so the fenced
   code block renders in a browser instead of carrying a missing-glyph
   box. The kernel's ASCII CharacterEncoding does the right thing - and
   notably keeps `\[ImaginaryI]` as `I` (the imaginary unit), unlike the
   prose normStr that lowercases it to `i` (issue #7). *)
codeText[s_String] := puaSafeCode[s]
codeText[other_] := boxToCode[other]

(* Full Unicode PUA: U+E000 (57344) - U+F8FF (63743). The formal-letter
   block (\[FormalA]..\[FormalZ], U+F800-U+F833) sits in the upper half,
   so the bound has to cover it. *)
puaSafeCode[s_String] := StringJoin @ Map[
    With[{n = First @ ToCharacterCode[#]},
        If[57344 <= n <= 63743, ToString[#, CharacterEncoding -> "ASCII"], #]
    ] &,
    Characters[s]
]

(* === per-cell builders === *)

(* clean caption whitespace (newlines -> space, collapse) *)
tidy[s_String] := StringTrim @ StringReplace[s, {"\n" -> " ", "\r" -> " ", Whitespace -> " "}]

(* the Usage cell: split the TextData on ModInfo separators - the doc template's
   actual statement boundaries - into one paragraph per usage statement. Splitting
   on ModInfo (not on every signature-like element) keeps an inline symbol
   reference inside a description from being mistaken for a new statement. *)
usageMd[TextData[xs_List]] := Module[{lines = {}, cur = {}},
    Do[
        Which[
            (* a ModInfo placeholder starts a new signature statement; a bare "\n"
               separates lines, so a FREE prose line (one with no ModInfo) still
               becomes its own paragraph instead of gluing onto the previous one *)
            MatchQ[e, Cell[_, "ModInfo", ___]] || e === "\n",
                If[cur =!= {}, AppendTo[lines, cur]]; cur = {},
            True,
                AppendTo[cur, e]
        ],
        {e, xs}
    ];
    If[cur =!= {}, AppendTo[lines, cur]];
    StringRiffle[tidy[StringJoin[inlineMd /@ #]] & /@ DeleteCases[lines, {}], "\n\n"]
]
usageMd[other_] := tidy @ inlineMd[other]

(* ExampleSection wraps its title in an InterpretationBox counter cell;
   ExampleSubsection / Subsubsection store the title string directly. *)
sectionTitle[content_] := Module[{inner},
    inner = FirstCase[content, Cell[t_, _String, ___] :> t, $noInner, Infinity];
    cellPlain @ If[inner === $noInner, content, inner]
]

(* GridBox rows -> pipe table; drop ModInfo spacer columns. The left "spec"
   column of a doc table is the literal thing you type, so a bare-string spec
   ("Bell") and a subscript-free call-form spec ("Graph"[g]) both render as
   inline code so the spec column is uniform. A spec carrying a 2D subscript
   ("Multiplexer"[op_1,...]) can't live in a code span (backticking would
   linearise op_1 to the literal text Subscript[op, 1]), so it renders as a
   signature with canonical $op_{1}$ math instead. *)
spacerQ[Cell[s_String, "ModInfo", ___]] := StringMatchQ[s, Whitespace | ""]
spacerQ[_] := False
gridCellMd[s_String] := "`" <> StringTrim[s] <> "`"
gridCellMd[Cell[t_, "TableText", ___]] := tidy @ inlineMd[t]
gridCellMd[b_ /; sigCallBoxQ[b] && FreeQ[b, SubscriptBox | SuperscriptBox | SubsuperscriptBox]] :=
    "`" <> boxToCode[b] <> "`"
gridCellMd[b_ /; sigCallBoxQ[b]] := tidy @ sig[b]
gridCellMd[c_] := tidy @ inlineMd[c]
gridTable[rows_List] := Module[{drows, ncol},
    drows = Function[r, gridCellMd /@ DeleteCases[r, _?spacerQ]] /@ rows;
    drows = DeleteCases[drows, {}];
    If[drows === {}, Return[""]];
    ncol = Max[Length /@ drows];
    drows = PadRight[#, ncol, ""] & /@ drows;
    StringRiffle[
        Join[
            {"| " <> StringRiffle[ConstantArray[" ", ncol], " | "] <> " |"},
            {"|" <> StringRiffle[ConstantArray["---", ncol], "|"] <> "|"},
            ("| " <> StringRiffle[#, " | "] <> " |") & /@ drows
        ],
        "\n"
    ]
]

(* Styles a walker should skip entirely:
     - evaluation artifacts (Output / Message / MSG / Print): regenerate on re-run
     - template metadata cells (Categorization, Keywords, SeeAlso, MoreAbout,
       ...): the frontmatter recovery (below) reads these directly; emitting
       them as prose would duplicate the YAML
     - template decoration (MoreInfoText / DockedCell / *CellLabel / *Flag):
       inserted by the front end for the resource authoring UI, never in source *)
$dropStyles = {
    "Output", "Message", "MSG", "Print", "ExampleInitialization",
    "ModInfo", "MoreInfoText", "MoreInfoTextOuter",
    "DockedCell",
    "ExcludedCellLabel", "HiddenMaterialCellLabel",
    "FutureFlag", "ExcisedFlag", "ObsoleteFlag", "TemporaryFlag", "PreviewFlag", "InternalFlag",
    "Categorization", "CategorizationSection",
    "Keywords", "KeywordsSection", "MetadataSection",
    (* guide-page metadata recovered into the frontmatter (RelatedGuides / Links)
       and empty template section headers *)
    "GuideTutorialsSection", "GuideMoreAboutSection", "GuideMoreAbout",
    "GuideRelatedLinksSection", "GuideRelatedLinks",
    "Template", "TemplatesSection",
    "History", "HistoryData",
    "TechNotesSection", "Tutorials",
    "RelatedDemonstrations", "RelatedDemonstrationsSection",
    "RelatedLinks", "RelatedLinksSection",
    "SeeAlso", "SeeAlsoSection",
    "MoreAbout", "MoreAboutSection",
    "ExtendedExamplesSection", "ExamplesInitializationSection",
    (* internal DocuTools authoring sections outside the published symbol page *)
    "DesignDiscussionSection", "DesignDiscussion",
    "ApplicationNotesSection", "ApplicationNotes",
    "TestCasesSection", "TestCases",
    "FunctionEssaySection", "FunctionEssay",
    (* reference-subtype / workflow page link sections, recovered into the
       frontmatter by subtypeFrontmatter below *)
    "TutorialsSection",
    "RelatedWorkflows", "RelatedWorkflowsSection",
    "RelatedInterpreters", "RelatedInterpreterSection",
    "RelatedEntities", "RelatedEntitySection",
    "RelatedFunctions", "RelatedFunctionsSection",
    "RelatedGuides", "RelatedGuidesSection",
    "TechNotes",
    "WorkflowGuideRelatedWorkflowGuide", "WorkflowGuideRelatedWorkflowGuidesSection",
    "WorkflowGuideRelatedGuide", "WorkflowGuideRelatedGuidesSection",
    "WorkflowGuideRelatedLink", "WorkflowGuideRelatedLinksSection"
}

(* ====================================================================== *)
(* Round-trip metadata emission (mirrors MarkdownToNotebook's read side).   *)
(*                                                                          *)
(*   "Metadata":                                                            *)
(*     Automatic (default) - emit "#| style:"/"#| tags:" only for cells     *)
(*       that are NOT a doc template's own default/scaffolding cells, so a   *)
(*       built template notebook recovers cleanly while a hand-authored     *)
(*       custom style/tag still round-trips. Comment carrier.               *)
(*     "Comment" - ALWAYS emit (every non-standard style + every real tag); *)
(*       directives written as "<!-- #| k: v -->" (GitHub-invisible).       *)
(*     "Inline"  - ALWAYS emit; directives as bare "#| k: v" lines.         *)
(*     None      - never emit cell metadata.                                *)
(*   One directive per line (the reader splits a line on its first colon).  *)
(* ====================================================================== *)
Options[NotebookToMarkdown] = {
    "Metadata" -> Automatic,        (* Automatic | "Comment" | "Inline" | None *)
    "PreserveOutputs" -> False,     (* emit Output cells (else dropped, regenerated on re-run) *)
    "OutputInlineLimit" -> 2048,    (* WXF bytes: <= inline "#| boxes", > spill to a ".wxf" sidecar *)
    "OutputCommentLimit" -> 400     (* chars: an example result longer than this is marked
                                       "#| screenshot: true" instead of a "<!-- => v -->" comment;
                                       comfortably above a typical list result (the FE can render
                                       the same boxes slightly longer than a fresh expression) *)
};

$metadataCarrier  = Automatic;
$preserveOutputs  = False;
$outputInlineLimit = 2048;
$outputCommentLimit = 400;
$n2mAssetDir   = None;   (* directory for ".wxf" sidecars; None (in-memory) forces inline *)
$n2mAssetBase  = "cell";
$n2mOutCounter = 0;
$n2mFigCounter = 0;      (* authored-figure ".png" counter (issue #34) *)

(* styles whose markdown form round-trips to the same style - no "#| style:" *)
$knownBlockStyles = {
    "Title", "Section", "Subsection", "Subsubsection", "ObjectName",
    "Usage", "UsageDescription", "UsageLine", "Notes", "NotesSubsection",
    "GuideTitle", "GuideAbstract", "GuideFunctionsSection",
    "GuideFunctionsSubsection", "GuideText", "GuideDelimiter", "GuideTOCLink",
    "InlineGuideFunctionListing",
    "2ColumnTableMod", "3ColumnTableMod", "TableNotes",
    "Text", "Quote", "Caption", "ExampleText", "CodeText",
    "Item", "Item1", "Item2", "Bullet", "Subitem", "Subsubitem", "ItemNumbered", "ItemNumbered1",
    (* reference-subtype / workflow page structure: sections and structural
       prose whose plain-markdown form rebuilds the same style under the
       page's own Template *)
    "ImportExportSection", "NotebookInterfaceSection", "ElementsSection", "ExportElementsSection",
    "OptionsSection", "ImportOptionsSection", "ExportOptionsSection", "FormatBackground",
    "ServiceSubsection", "DeviceSubsection", "InterpreterSection", "EntitySection",
    "ProgramSection", "ProgramSubsection", "WorkflowGuideSection",
    "WorkflowPlatform", "WorkflowHeader", "WorkflowStep",
    "ServiceAbstract", "DeviceAbstract", "EntityAbstract", "WorkflowDescription", "WorkflowText",
    "WorkflowParenthetical", "WorkflowGuideText", "WorkflowGuideEntry", "WeakDivider",
    "ObjectNameAlt", "CharacterName", "DeviceSubtitle", "WorkflowTitle", "WorkflowGuideTitle",
    "Input", "Code", "ExampleInput", "Program",
    "PrimaryExamplesSection", "ExampleSection", "ExampleSubsection",
    "ExampleSubsubsection", "ExampleDelimiter", "InlineFormula",
    (* "$$...$$" display math (issue #40) *)
    "DisplayFormula",
    (* Chapter back-matter sections + their content, all round-tripping to
       "## Title" / list / prose under the section's reserved heading *)
    "SummarySection", "VocabularySection", "KeyConceptsSection", "ExerciseSection",
    "QASection", "TechNoteSection", "MoreExploreSection", "ReferenceSection",
    "ResourcesSection", "ResourcesSubsection", "TakeawaysSection", "VocabularySubsection",
    "SummaryList", "Reference", "TechNoteItem", "MoreExplore", "MoreExploreItem",
    "MoreExploreShortURL", "ResourceItem", "TakeawaysList", "KeyConceptsList",
    "SummaryNote", "VocabularyText", "ResourcesText", "TakeawaysText",
    "Exercise", "ExerciseNote", "ExerciseSectionNote", "TechNote", "QANote",
    (* book display sub-styles: their "$$...$$" form rebuilds a display formula *)
    "SolvedExampleDisplayFormula", "SolvedExampleDisplayFormulaNumbered",
    "ProofTheoremDisplayFormula"
};
(* DocumentationTools scaffolding a template fills in by default: a cell with such
   a style / tag is a template default cell, skipped under Automatic (not authored
   content) but force-emitted under "Comment"/"Inline". *)
$templateStyles = {"UsageInputs", "InlineCode", "RelatedSymbol", "TableText"};
(* M2N-managed markers never emitted as #| tags: "DefaultContent" is the scraper
   marker; "TextAnnotation" rides the dedicated "#| annotation:" directive;
   "IncludedEmptySection" keeps a guide heading with nothing under it. *)
$internalTags = {"DefaultContent", "TextAnnotation", "MTNScreenshot", "MTNUnfilled", "IncludedEmptySection"};
allCellTags[opts_List] := Flatten[Cases[opts, (CellTags -> t_) :> Flatten[{t}]]]

(* structural template markers - a cell carrying any of these is part of the doc
   template's own scaffolding (section groups, metadata cells, MoreInfo/
   Compatibility fields), so none of its style/tags are authored content. *)
templateMarkerQ[tag_String] :=
    StringStartsQ[tag, "Template"] || StringStartsQ[tag, "SectionMoreInfo"] ||
    StringStartsQ[tag, "Compatibility"] ||
    MemberQ[{"Name", "Title", "Description", "Documentation", "ScrapeDefault",
             "TabNext", "Source & Additional Information"}, tag]
templateDefaultCellQ[style_, opts_List] :=
    MemberQ[$templateStyles, style] || AnyTrue[allCellTags[opts], templateMarkerQ]

directiveOne[k_, v_] := If[$metadataCarrier === "Inline",
    "#| " <> k <> ": " <> v,
    "<!-- #| " <> k <> ": " <> v <> " -->"]
directiveBlock[dirs_List] := StringRiffle[directiveOne @@@ dirs, "\n"]

(* the note text of an "Annotate" annotation: the first string in the cell's
   bottom-right "TextAnnotation" CellFrameLabels (the rest of that frame label is
   the Edit/Delete chrome). Returns Missing[] for an un-annotated cell. *)
annotationNoteOf[opts_List] := FirstCase[opts,
    (CellFrameLabels -> {{_, _}, {_, Cell[TextData[{note_String, ___}], "TextAnnotation", ___]}}) :>
        StringTrim[note],
    Missing[]]
(* a template cell behavior ("ExcludeCell") sits in the top-left frame label,
   where GenerateDocument reads it *)
behaviorOf[opts_List] := FirstCase[opts,
    (CellFrameLabels -> {{Cell[BoxData[TemplateBox[{k_String}, "NotebookTemplateCellBehavior", ___]], ___], _}, _}) :> k,
    Missing[]]

(* prepend a cell's style/tags/annotation directives (when needed) to its
   rendered body. Automatic skips a template's own default cells whole;
   "Comment"/"Inline" force-include. A non-standard style emits "#| style:";
   CellTags (minus M2N-managed markers) emit "#| tags:"; an Annotate annotation
   emits "#| annotation:". An annotation is always authored content, so it is
   emitted even on a template-default cell (which contributes no style/tags). *)
withCellMeta[body_, style_, opts_List] := Module[
    {mode = $metadataCarrier, dirs = {}, tags, note = annotationNoteOf[opts], isDefault,
     beh = behaviorOf[opts], shot = MemberQ[allCellTags[opts], "MTNScreenshot"]},
    If[body === "" || mode === None, Return[body]];
    isDefault = (mode === Automatic && templateDefaultCellQ[style, opts]);
    (* an annotation, a cell behavior or a screenshot mark is authored intent,
       emitted even on an otherwise template-default cell *)
    If[isDefault && MissingQ[note] && MissingQ[beh] && ! shot, Return[body]];
    If[! MissingQ[beh], AppendTo[dirs, {"behavior", beh}]];
    If[shot, AppendTo[dirs, {"screenshot", "true"}]];
    If[! isDefault,
        If[! MemberQ[$knownBlockStyles, style] && ! MemberQ[$dropStyles, style],
            AppendTo[dirs, {"style", style}]];
        tags = DeleteCases[allCellTags[opts], Alternatives @@ $internalTags];
        If[tags =!= {}, AppendTo[dirs, {"tags", StringRiffle[tags, ", "]}]]
    ];
    If[! MissingQ[note],
        AppendTo[dirs, {"annotation", StringReplace[note, ("\r" | "\n") .. -> " "]}]];
    If[dirs === {}, body, directiveBlock[dirs] <> "\n" <> body]
]

(* a preserved Output cell: serialize its BoxData. Small (<= limit) inlines the
   boxes as "#| boxes: <InputForm>"; large spills to a ".wxf" sidecar referenced
   by "#| file:". Graphics/raster outputs are left to the image-twin path. *)
boxOneLine[boxes_] := ToString[boxes, InputForm, PageWidth -> Infinity]
preserveOutputBlock[BoxData[boxes_]] := preserveOutputBlock[boxes]
preserveOutputBlock[boxes_] := Module[{ba, ref},
    ba = Quiet @ ExportByteArray[boxes, "WXF"];
    If[ $n2mAssetDir =!= None && ByteArrayQ[ba] && Length[ba] > $outputInlineLimit,
        $n2mOutCounter += 1;
        ref = $n2mAssetBase <> "-out-" <> ToString[$n2mOutCounter] <> ".wxf";
        Quiet @ Export[FileNameJoin[{$n2mAssetDir, ref}], boxes, "WXF"];
        directiveBlock[{{"style", "Output"}, {"file", ref}}],
        directiveBlock[{{"style", "Output"}, {"boxes", boxOneLine[boxes]}}]
    ]
]

ClearAll[blockFor]
(* A preserved Output cell ("PreserveOutputs" -> True) round-trips its boxes via
   #| directives; defined first so it wins for Output cells. Graphics/raster
   outputs fall through to the drop below (the twin renders them as images). *)
blockFor["Output", c_] /; ($preserveOutputs && FreeQ[c, GraphicsBox | Graphics3DBox | RasterBox]) :=
    preserveOutputBlock[c]

(* On a doc/resource page a non-graphic Output cell is an example result; emit it
   as the "<!-- => value -->" annotation the source uses (MarkdownToNotebook drops
   that comment and re-evaluates, so it round-trips). Graphic outputs are the
   image-twin's job and carry no such comment. *)
blockFor["Output", c_] /; (! $preserveOutputs && $docPageQ && FreeQ[c, GraphicsBox | Graphics3DBox | RasterBox]) :=
    With[{t = tidy @ codeText[c]}, If[t === "", "", "<!-- => " <> t <> " -->"]]

(* A standalone graphic whose cell IS the graphic (BoxData holds only the GraphicsBox, not code) is
   an AUTHORED figure, a hand-pasted picture, when its style is not one that evaluation writes
   ($evaluationFigureStyles) or one the converter drops: it becomes ![](...) instead of being
   dropped (issue #34). The figure is a ".png" beside the ".md", or, in an in-memory conversion
   with nowhere to write one, a data: URI. A pasted image keeps its own pixels; any other graphic
   is rendered. The link's title is the cell's style, which MarkdownToNotebook gives the image cell
   back, so a picture pasted into a Text cell returns as one; an Input/Code figure has no title and
   returns as MarkdownToNotebook's image cell. These specific (style + graphic) rules out-sort the
   generic drops. *)
$evaluationFigureStyles = {"Output", "Print", "Echo", "PrintTemporary", "Message", "MSG"};
(* a pasted image's metadata (a screenshot's Exif) has no place in a PNG, so it is left out *)
figureBytes[g_] := ExportByteArray[
    If[ MatchQ[g, GraphicsBox[TagBox[_RasterBox, _BoxForm`ImageTag, ___], ___]],
        Replace[ToExpression[g, StandardForm], img_Image :> Image[img, MetaInformation -> None]],
        RawBoxes[g]
    ],
    "PNG"
]
figureMd[g_, style_String] := Module[{bytes = figureBytes[g], ref},
    ref = If[ $n2mAssetDir === None,
        "data:image/png;base64," <> BaseEncode[bytes],
        $n2mFigCounter += 1;
        With[{name = $n2mAssetBase <> "-fig-" <> ToString[$n2mFigCounter] <> ".png"},
            With[{stream = OpenWrite[FileNameJoin[{$n2mAssetDir, name}], BinaryFormat -> True]},
                BinaryWrite[stream, bytes];
                Close[stream]
            ];
            name
        ]
    ];
    "![](" <> ref <> If[style === "", "", " \"" <> style <> "\""] <> ")"
]
blockFor["Input" | "Code" | "ExampleInput" | "Program",
    BoxData[g : (GraphicsBox | Graphics3DBox | RasterBox)[___]]] := figureMd[g, ""]
blockFor["Input" | "Code" | "ExampleInput" | "Program",
    BoxData[TagBox[g : (GraphicsBox | Graphics3DBox | RasterBox)[___], ___]]] := figureMd[g, ""]
blockFor[style_String /; ! MemberQ[$evaluationFigureStyles, style] && ! MemberQ[$dropStyles, style],
    BoxData[g : (GraphicsBox | Graphics3DBox | RasterBox)[___]]] := figureMd[g, style]

(* Image cells (raster or vector graphics in BoxData) in the styles evaluation writes are output,
   not source: the markdown twin embeds them as ![]() but the source markdown that produced them is
   the WL Input cell that evaluated to them. Drop. The TagBox wrapping covers the FE's "Image
   Placeholder" cell, which the resource templates inject under "Hero Image" / similar slots and is
   not authored. *)
blockFor[_, BoxData[(GraphicsBox | Graphics3DBox | RasterBox)[___]]] := ""
blockFor[_, BoxData[TagBox[(GraphicsBox | Graphics3DBox | RasterBox)[___], ___]]] := ""

(* Top-level headings. A doc template puts the function name in an ObjectName
   cell; frontmatter recovery emits it as `Name:`, so the cell itself drops. *)
(* An explicit "Details & Options" heading (the resource template makes it a real
   Subsection, promoted to a Section for the flat body) also satisfies the Notes
   slot, so mark it done - otherwise the Notes handler below emits a second one.
   The template titles that use "&" walk back to the "and" form the markdown
   sources author (both spellings rebuild to the same slot). *)
$andFormTitles = <|"Properties & Relations" -> "Properties and Relations",
    "Generalizations & Extensions" -> "Generalizations and Extensions"|>;
andFormTitle[t_String] := Lookup[$andFormTitles, t, t]
headingMd[level_, c_] := With[{t = cellPlain[c]},
    If[t === "Details & Options", $detailsHeadingDone = True];
    StringRepeat["#", level] <> " " <> andFormTitle[t]]
blockFor["Title", c_] := headingMd[1, c]
blockFor["Section", c_] := headingMd[2, c]
blockFor["Subsection", c_] := headingMd[3, c]
blockFor["Subsubsection", c_] := headingMd[4, c]
blockFor["ObjectName", _] := ""

(* reference-subtype / workflow page structure: section headings back to `##`,
   steps and subsections to `###`, the structural prose to plain paragraphs.
   The title cells drop - the frontmatter (subtypeFrontmatter) carries Name /
   Title / Subtitle / Character. *)
blockFor[("ImportExportSection" | "NotebookInterfaceSection" | "ElementsSection" |
    "ExportElementsSection" | "OptionsSection" | "ImportOptionsSection" |
    "ExportOptionsSection" | "FormatBackground" | "ServiceSubsection" |
    "DeviceSubsection" | "InterpreterSection" | "EntitySection" |
    "ProgramSection" | "WorkflowGuideSection" | "WorkflowPlatform" |
    "WorkflowHeader"), c_] := headingMd[2, c]
blockFor["ProgramSubsection" | "WorkflowStep", c_] := headingMd[3, c]
blockFor["ServiceAbstract" | "DeviceAbstract" | "EntityAbstract" | "WorkflowDescription" |
    "WorkflowText" | "WorkflowGuideText", c_] := tidy @ inlineMd[c]
blockFor["WorkflowParenthetical", c_] := "> " <> tidy @ inlineMd[c]
blockFor["WeakDivider", _] := "---"
blockFor["WorkflowGuideEntry", c_] := "- " <> tidy @ inlineMd[c]
blockFor["ObjectNameAlt" | "CharacterName" | "DeviceSubtitle" |
    "WorkflowTitle" | "WorkflowGuideTitle", _] := ""

(* Usage / Notes / property tables - the doc template's headings are implicit,
   so we emit the corresponding `##` / `- ` markers ourselves. The "## Details
   & Options" header fires once before the first Notes block so the section
   round-trips through MarkdownToNotebook (which maps that heading back to the
   Notes slot). *)
blockFor["Usage", c_] := "## Usage\n\n" <> usageMd[c]
blockFor["UsageDescription", c_] := tidy @ inlineMd[c]
blockFor["Notes", c_] := With[{b = StringRepeat["  ", $cellIndentDepth] <> "- " <> tidy @ inlineMd[c]},
    If[TrueQ[$detailsHeadingDone], b,
        $detailsHeadingDone = True; "## Details & Options\n\n" <> b]]
(* a NotesSubsection cell groups the notes that follow it -> "###", behind the
   same section-header gate as the first Notes cell (the grouping heading can
   open the section). *)
blockFor["NotesSubsection", c_] := With[{h = "### " <> cellPlain[c]},
    If[TrueQ[$detailsHeadingDone], h,
        $detailsHeadingDone = True; "## Details & Options\n\n" <> h]]
(* the option / property grids: the *TableMod styles and the DefinitionBox family -
   DefinitionBox, and DefinitionBox1Col through DefinitionBox6Col by column count *)
tableGridStyleQ[st_String] := MemberQ[{"2ColumnTableMod", "3ColumnTableMod", "TableNotes"}, st] ||
    StringMatchQ[st, "DefinitionBox" ~~ ("" | (DigitCharacter .. ~~ "Col"))]
blockFor[st_String?tableGridStyleQ, BoxData[GridBox[rows_List, ___]]] := gridTable[rows]
blockFor["2ColumnTableMod" | "3ColumnTableMod", c_] := tidy @ inlineMd[c]
(* a generic-path table (Default template, or a table wider than the Mod
   styles cover): a "Text" cell that is exactly a row-ruled GridBox. The
   "Rows" -> {{True}} divider signature keeps math grids in prose as math -
   a matrix carries no dividers, a modulus / norm column-only ones. *)
blockFor["Text", BoxData[GridBox[rows_List, ___,
    GridBoxDividers -> {___, "Rows" -> {{True}}, ___}, ___]]] := gridTable[rows]

(* Prose styles. *)
blockFor["Text" | "Quote", c_] := tidy @ inlineMd[c]
blockFor["Caption", c_] := tidy @ inlineMd[c]
blockFor["ExampleText" | "CodeText", c_] := tidy @ inlineMd[c]

(* Lists. Nested bullets carry their depth as 2-space indent per level, the
   convention MarkdownToNotebook's listLineIndent reads back into Subitem/
   Subsubitem cells - so a nested list round-trips through both directions. *)
blockFor["Item" | "Item1" | "Item2" | "Bullet", c_] := "- " <> tidy @ inlineMd[c]
blockFor["Subitem", c_] := "  - " <> tidy @ inlineMd[c]
blockFor["Subsubitem", c_] := "    - " <> tidy @ inlineMd[c]
blockFor["ItemNumbered" | "ItemNumbered1", c_] := "1. " <> tidy @ inlineMd[c]

(* Code cells: verbatim Input source via FE InputText (with kernel fallback).
   The fence length is one greater than the longest run of backticks in the
   cell body so an example showing ` ``` ` fences inside its source doesn't
   break the surrounding fence. Program cells emit with NO language tag - the
   .nb has no record of the original fence language (a `text` / `ebnf` / etc.
   fence becomes Program-styled the same as a `#| eval: false` wl cell), so we
   stay neutral: a no-lang fence round-trips back through MTN as Program. *)
codeFence[text_String] := Module[{maxRun = 2},
    Scan[(If[StringLength[#] > maxRun, maxRun = StringLength[#]]) &,
        StringCases[text, "`" ..]];
    StringRepeat["`", Max[3, maxRun + 1]]
]
fencedCode[txt_String, lang_String] := With[{f = codeFence[txt]},
    f <> lang <> "\n" <> txt <> "\n" <> f]
blockFor["Input" | "Code" | "ExampleInput", c_] := fencedCode[codeText[c], "wl"]
blockFor["Program", c_] := fencedCode[codeText[c], ""]

(* Example-section scaffold (the resource template's nested example structure). *)
blockFor["PrimaryExamplesSection", _] := "## Basic Examples"
(* A Symbol page's extra example sections are top-level "## Scope" sections of its
   source, but a reference subtype's sit under its "## Examples" section as "###",
   where MarkdownToNotebook reads them back (refExampleGroups); a "##" there would
   re-convert as an ordinary body section. *)
blockFor["ExampleSection", c_] := If[TrueQ[$subtypePageQ], "### ", "## "] <> andFormTitle @ sectionTitle[c]
blockFor["ExampleSubsection", c_] := "### " <> andFormTitle @ sectionTitle[c]
blockFor["ExampleSubsubsection", c_] := "#### " <> sectionTitle[c]
blockFor["ExampleDelimiter", _] := "---"

(* InlineFormula at block level (rare; normally inlined). *)
blockFor["InlineFormula", c_] := "`" <> tidy @ inlineMd[c] <> "`"

(* Display math: a "$$...$$" block builds to a display-formula cell wrapping the
   math in a centering PaneBox - "DisplayFormula" on doc pages, the SolvedExample /
   ProofTheorem sub-styles inside a Chapter's book divs. All unwrap back to a
   "$$...$$" block. *)
blockFor[("DisplayFormula" | "SolvedExampleDisplayFormula" |
    "SolvedExampleDisplayFormulaNumbered" | "ProofTheoremDisplayFormula"),
    BoxData[PaneBox[b_, ___]]] := "$$" <> walkerMath[b] <> "$$"
blockFor[("DisplayFormula" | "SolvedExampleDisplayFormula" |
    "SolvedExampleDisplayFormulaNumbered" | "ProofTheoremDisplayFormula"),
    BoxData[b_]] := "$$" <> walkerMath[b] <> "$$"

(* Chapter (Wolfram Book Tools) reserved back-matter sections: the H2 heading cell
   and its list / note content round-trip back to "## Title" + items. The Resources
   H2 builds as "ResourcesSubsection" despite the name; an "Exercise" cell is one
   numbered exercise; "MoreExplore" carries a bullet, "MoreExploreShortURL" and the
   *Text bodies are prose - each rebuilds under its reserved "## Title" section. *)
blockFor[("SummarySection" | "VocabularySection" | "KeyConceptsSection" |
    "ExerciseSection" | "QASection" | "TechNoteSection" | "MoreExploreSection" |
    "ReferenceSection" | "ResourcesSection" | "ResourcesSubsection" |
    "TakeawaysSection"), c_] := "## " <> sectionTitle[c]
blockFor["VocabularySubsection", c_] := "### " <> sectionTitle[c]
blockFor[("SummaryList" | "Reference" | "TechNoteItem" | "MoreExplore" |
    "MoreExploreItem" | "ResourceItem" | "TakeawaysList" | "KeyConceptsList"),
    c_] := "- " <> tidy @ inlineMd[c]
blockFor["Exercise", c_] := "1. " <> tidy @ inlineMd[c]
blockFor[("SummaryNote" | "VocabularyText" | "ExerciseNote" | "ExerciseSectionNote" |
    "TechNote" | "QANote" | "MoreExploreShortURL" | "ResourcesText" |
    "TakeawaysText"), c_] := tidy @ inlineMd[c]

(* === Guide-page body (the inverse of MarkdownToNotebook's guideNotebook) ===
   The title / categorization / keywords / related guides live in the frontmatter;
   the body walks back to "## Abstract", "## Functions" with "- `Sym` desc" items
   "###" subsections, "---" delimiters, and the "## Guides" index. Every chip is a
   bare "`Sym`": built-in vs paclet is inferred from the symbol's context on the way
   back in, so there is nothing to mark. *)
guideChipMd[TemplateBox[{lbl_, _String, ___}, _, ___]] :=
    "`" <> FirstCase[{lbl}, s_String :> s, "", Infinity] <> "`"
(* "InlineGuideFunction" is the palette's chip style; a built / shipped guide
   carries the same {label, uri} TemplateBox under "InlineFunctionSans". *)
guideItemPart[Cell[BoxData[tb_TemplateBox], "InlineGuideFunction" | "InlineFunctionSans", ___]] := guideChipMd[tb]
(* a navigation ButtonBox (a "## Guides" index entry) -> a markdown link: the
   link alone in the entry's TextData, or in an InlineFormula cell *)
guideItemPart[ButtonBox[l_, ___, ButtonData -> u_String, ___]] /; StringMatchQ[u, "paclet:" ~~ ___ ~~ "guide/" ~~ ___] :=
    "[" <> linkLabelText[l] <> "](" <> u <> ")"
guideItemPart[Cell[BoxData[ButtonBox[l_, ___, ButtonData -> u_String, ___]], "InlineFormula", ___]] :=
    "[" <> linkLabelText[l] <> "](" <> u <> ")"
guideItemPart[s_String] /; StringTrim[s] === "\[LongDash]" := " "
(* A guide description embeds inline math as front-end linear syntax INSIDE the
   string: the base glyph is ordinary text, immediately followed by a script box
   whose own base slot is EMPTY. normStr drops the linear-syntax PUA markers and
   leaves the literal script head ("SubscriptBox[, 01]"); each such script then
   merges with the single preceding atom into one "$...$" span. cleanStr cannot
   do this: its base matcher needs a non-empty base, and on a string with two
   scripts it mis-slices across them, so the empty-base rules run first here.
   guideTeXAtom trims the trailing space $mathTeX puts after a command name. *)
guideTeXAtom[a_String] := StringTrim @ StringReplace[a, Normal @ $n2mMathTeX]
$guideEmptyBaseScripts = {
    a : Except[WhitespaceCharacter] ~~ "SubsuperscriptBox[, " ~~
            b : Except["," | "]"] .. ~~ ", " ~~ c : Except["]"] .. ~~ "]" :>
        "$" <> guideTeXAtom[a] <> "_{" <> guideTeXAtom[b] <> "}^{" <> guideTeXAtom[c] <> "}$",
    a : Except[WhitespaceCharacter] ~~ "SubscriptBox[, " ~~ b : Except["]"] .. ~~ "]" :>
        "$" <> guideTeXAtom[a] <> "_{" <> guideTeXAtom[b] <> "}$",
    a : Except[WhitespaceCharacter] ~~ "SuperscriptBox[, " ~~ b : Except["]"] .. ~~ "]" :>
        "$" <> guideTeXAtom[a] <> "^{" <> guideTeXAtom[b] <> "}$"
}
(* a math LETTER the serializer can express: Greek, letterlike, or the
   Mathematical Alphanumeric block, and only with a $mathTeX mapping. Operators
   and the ellipsis stay prose (wrapping those would turn a listing tail "..."
   or an arrow into a spurious math span), as does a letterlike glyph with no
   TeX command (the trademark sign shares the letterlike block). *)
guideMathLetterQ[ch_String] := KeyExistsQ[$n2mMathTeX, ch] &&
    With[{n = First @ ToCharacterCode[ch]},
        880 <= n <= 1023 || 8448 <= n <= 8527 || 119808 <= n <= 120831]
(* the empty-base merge, then a wrap of any math letter still standing alone;
   the spans already emitted are pure-ASCII TeX, out of the letter pass's reach *)
guideMathStr[s_String] := StringReplace[
    StringReplace[n2mNormStr[s], $guideEmptyBaseScripts],
    g : (_?guideMathLetterQ) .. :> "$" <> guideTeXAtom[g] <> "$"]
guideItemPart[s_String] := guideMathStr[s]
guideItemPart[other_] := inlineMd[other]
(* a "## Guides" entry is a GuideTOCLink, the link alone, and its blurb, a GuideText cell after it
   that does not open with a function: one list item again *)
mergeGuideBlurbs[cells_List] := SequenceReplace[cells,
    {Cell[link_, "GuideTOCLink", o___], Cell[blurb_, "GuideText", ___]} /; ! guideFunctionTextQ[blurb] :>
        Cell[TextData[Join[guideTextItems[link], {" \[LongDash] "}, guideTextItems[blurb]]], "GuideTOCLink", o]]
guideFunctionTextQ[c_] := MatchQ[c, TextData[{Cell[_, "InlineGuideFunction", ___], ___}] | TextData[Cell[_, "InlineGuideFunction", ___]]]
guideTextItems[TextData[xs_List]] := xs
guideTextItems[TextData[x_]] := {x}
guideTextItems[x_] := {x}

guideItemMd[TextData[xs_List]] := StringReplace[tidy @ StringJoin[guideItemPart /@ xs], " ," -> ","]
guideItemMd[TextData[x_]] := guideItemMd[TextData[{x}]]
guideItemMd[other_] := tidy @ inlineMd[other]

blockFor["GuideTitle", _] := ""                       (* the frontmatter Title *)
(* a multi-paragraph abstract is consecutive GuideAbstract cells: the section
   heading opens only the first, the rest are its paragraphs *)
blockFor["GuideAbstract", c_] := With[{b = tidy @ inlineMd[c]},
    If[TrueQ[$abstractHeadingDone], b,
        $abstractHeadingDone = True; "## Abstract\n\n" <> b]]
blockFor["GuideFunctionsSection", _] := "## Functions"
(* a link label as text: its strings, and the boxes a front end makes of a label
   in BoxData, split at its spaces (RowBox[{"Euclidean", " ", "Geometry"}]), read
   as the code they spell *)
linkLabelText[lbl_] := cellPlain[lbl /. r_RowBox :> boxToCode[r]]
(* a sub-guide heading's label with its trailing chevron trimmed, the one the forward converter and
   the OrangeLink template add *)
orangeLinkLabel[lbl_] := StringTrim @ StringReplace[linkLabelText[lbl],
    WhitespaceCharacter ... ~~ "\[RightGuillemet]" ~~ EndOfString -> ""]
blockFor["GuideFunctionsSubsection", c_] := Which[
    (* the "Guides" divider heads the sub-guide index *)
    cellPlain[c] === "Guides", "## Guides",
    (* a whole-heading guide link: "### [Sub](paclet:.../guide/Sub)" *)
    MatchQ[c, (TextData | BoxData)[ButtonBox[_, ___, ButtonData -> _String, ___]]],
        Replace[c, _[ButtonBox[l_, ___, ButtonData -> u_String, ___]] :>
            "### [" <> orangeLinkLabel[l] <> "](" <> u <> ")"],
    (* a hub guide heads each sub-guide block with an OrangeLink chip - a
       {label, uri} TemplateBox. It walks back to the same whole-heading link
       form, which the forward path rebuilds as the registering ButtonBox. *)
    MatchQ[c, BoxData[TemplateBox[{_, _String, ___}, "OrangeLink", ___]]],
        Replace[c, BoxData[TemplateBox[{lbl_, u_String, ___}, "OrangeLink", ___]] :>
            "### [" <> orangeLinkLabel[lbl] <> "](" <> u <> ")"],
    True, "### " <> cellPlain[c]
]
blockFor["GuideText", c_] := "- " <> guideItemMd[c]
blockFor["GuideDelimiter", _] := "---"
blockFor["GuideTOCLink", c_] := "- " <> guideItemMd[c]
(* the compact related-function row: link chips on one line, joined by
   InlineSeparator bullets. It walks back as ONE list item with a literal
   bullet between the chips, keeping the "- " item form instead of demoting
   to the prose fallback (which leaks the separator's spacing glyphs). *)
blockFor["InlineGuideFunctionListing", c_] := "- " <> guideItemMd[c /. {
    (* the template's separator is a style-less Cell around the InlineSeparator
       StyleBox, so the whole cell is swapped, not just the StyleBox inside it *)
    Cell[TextData[StyleBox[_, "InlineSeparator", ___]], ___] :> " \[FilledVerySmallSquare] ",
    StyleBox[_, "InlineSeparator", ___] :> " \[FilledVerySmallSquare] ",
    Cell[_, "InlineSeparator", ___] :> " \[FilledVerySmallSquare] ",
    "\[NonBreakingSpace]" -> " "}]

(* Drop known-decoration / evaluation / metadata styles. *)
blockFor[s_String, _] /; MemberQ[$dropStyles, s] := ""

(* Generic fallback: any unknown style is treated as prose. *)
blockFor[_String, c_] := tidy @ inlineMd[c]

(* === blog essay ===
   MarkdownToNotebook's BlogEssay keeps what its cells do not show in their TaggingRules under
   "BlogEssay", and the page's values in the notebook's. A cell's values go back to the "#|"
   lines they came from, and the state of a figure's group to "#| collapse:". *)
$defaultBlogStripe = "Click any diagram to get Wolfram Language code to reproduce it."
taggedRules[opts_List, name_String] := Association @ Normal @ Lookup[
    Association @ Normal @ FirstCase[opts, (TaggingRules -> v : _List | _Association) :> v, {}, {1}], name, {}]
blogRulesOf[opts_List] := taggedRules[opts, "BlogEssay"]
blogRulesOf[Cell[_, _String, opts___]] := blogRulesOf[{opts}]
blogRulesOf[_] := <||>
blogRoleQ[cell_, roles__String] := MemberQ[{roles}, Lookup[blogRulesOf[cell], "Role", None]]

$blogCollapse = <|Open -> "none", Closed -> "output"|>
blogDirectives[rules_, state_] := Switch[rules["Role"],
    "Helper" | "Prelude", {{"role", ToLowerCase[rules["Role"]]}},
    "Code", {{"eval", "false"}},
    _, DeleteCases[{
        {"figure", If[rules["Role"] === "Hero", "hero", Lookup[rules, "Name", ""]]},
        {"alt", Lookup[rules, "Alt", ""]},
        {"collapse", Lookup[$blogCollapse, Key[state], ""]}
    }, {_, ""}]]
blogCodeMd[cell_, state_ : None] := directedCodeMd[cell, blogDirectives[blogRulesOf[cell], state]]
(* a code cell as a block that opens with the given "#| key: value" lines *)
directedCodeMd[Cell[content_, style_String, opts___], directives_List] := withCellMeta[
    fencedCode[StringRiffle[Append[
        If[$metadataCarrier === None, {}, "#| " <> #1 <> ": " <> #2 & @@@ directives],
        codeText[content]], "\n"], "wl"],
    style, {opts}]

(* the page's values as frontmatter; the header cells that show them are left out of the body *)
blogFrontmatter[nb_] := With[{rules = blogRulesOf[List @@ Rest[nb]]},
    If[ rules === <||>, "",
        StringJoin["---\nTemplate: BlogEssay\n",
            fmField["Name", Lookup[rules, "Title", ""]],
            fmField[#, Lookup[rules, #, ""]] & /@ {"Author", "Date", "Description", "Notice"},
            If[Lookup[rules, "Stripe", ""] === $defaultBlogStripe, "", fmField["Stripe", Lookup[rules, "Stripe", ""]]],
            "---\n\n"]]]
blogBody[nb_] := With[{cells = First[nb]},
    If[ blogRulesOf[List @@ Rest[nb]] === <||>, cells,
        Replace[cells, {
            Cell[_, "Notice" | "Date" | "Author", ___] -> Nothing,
            Cell[_, "Title", ___] -> Nothing,
            Cell[CellGroupData[{Cell[_, "Title", ___], rest___}, ___], ___] :> Splice[
                DeleteCases[{rest}, Cell[_, "Date" | "Author", ___]]]}, {1}]]]

(* === presentation ===
   A notebook on one of the front end's Presenter Tools stylesheets, whether
   MarkdownToNotebook or its author made it, is a Template: Presentation document. A
   "SlideShowNavigationBar" cell opens each slide; the slide's first heading is its "#", or a
   "---" stands for a slide without one, and the headings below it start at "##". The cover's
   Subtitle and "Author \[Bullet] Date" line are front matter, and successive "SideNote" and
   "SideCode" cells are one "[!NOTE]" quote. *)
$slidesQ = False;
slideTheme[nb_] := FirstCase[Cases[List @@ Rest[nb], (StyleDefinitions -> s_) :> s],
    FrontEnd`FileName[{"PresenterTools"}, file_String, ___] :> StringDelete[file, ".nb" ~~ EndOfString], None, {0, Infinity}]

(* the cells of the slides in order; a group stays one only if code opens it *)
slideCellList[cells_List] := Replace[cells,
    Cell[CellGroupData[group : {Except[Cell[_, "Input" | "Code" | "SideCode", ___]], ___}, ___], ___] :> Splice[slideCellList[group]], {1}]
slidesOf[nb_] := With[{slides = Split[slideCellList[First[nb]], ! MatchQ[#2, Cell[_, "SlideShowNavigationBar", ___]] &]},
    DeleteCases[DeleteCases[Cell[_, "SlideShowNavigationBar", ___]] /@ slides, {}]]

(* a heading or a front matter value is one line in markdown, whatever line breaks its cell has *)
oneLine[text_] := text /. s_String :> StringReplace[s, Whitespace ... ~~ "\n" ~~ Whitespace ... -> " "]
slideFrontmatter[nb_] := With[{theme = slideTheme[nb]},
    If[ theme === None, "",
        With[{cover = First[slidesOf[nb], {}]}, Module[{field},
            field[style_] := oneLine @ cellPlain @ FirstCase[cover, Cell[t_, style, ___] :> t, ""];
            StringJoin["---\nTemplate: Presentation\n",
                fmField["Name", field["Title"]], fmField["Subtitle", field["Subtitle"]],
                MapThread[fmField, {{"Author", "Date"}, PadRight[StringSplit[field["Subsubtitle"], " \[Bullet] ", 2], 2, ""]}],
                If[theme === "Default", "", fmField["Theme", theme]],
                "---\n\n"]]]]]

$slideHeadings = "Title" | "Chapter" | "Section";
slideNoteMd[notes_List] := StringReplace[
    "[!NOTE]\n" <> StringRiffle[Replace[notes, {
        Cell[CellGroupData[{code_, ___}, ___], ___] :> fencedCode[codeText[First[code]], "wl"],
        Cell[code_, "SideCode", ___] :> fencedCode[codeText[code], "wl"],
        Cell[text_, ___] :> StringReplace[tidy @ inlineMd[text], StartOfString ~~ "\[Bullet] " -> "- "]}, {1}], "\n\n"],
    {StartOfString -> "> ", "\n\n" -> "\n>\n> ", "\n" -> "\n> "}]
slideNoteQ[cell_] := MatchQ[cell, Cell[_, "SideNote" | "SideCode" | "SideCodeOutput", ___] | Cell[CellGroupData[{Cell[_, "SideCode", ___], ___}, ___], ___]]

(* a slide's cells with the styles its markdown has: "Title" walks to "#", "Section" to "##" *)
slideBody[slide_List] := Module[{heading = MatchQ[slide, {Cell[_, $slideHeadings, ___], ___}], rest},
    rest = If[heading, Rest[slide], slide] /. {
        Cell[text_, $slideHeadings | "Subsection", opts___] :> Cell[text, "Section", opts],
        Cell[text_, "Subsubsection", opts___] :> Cell[text, "Subsection", opts]};
    Join[
        {If[heading, MapAt[oneLine, ReplacePart[First[slide], 2 -> "Title"], 1], Cell["---", "SlideMarkdown"]]},
        If[slideNoteQ[First[#]], {Cell[slideNoteMd[DeleteCases[#, Cell[_, "SideCodeOutput", ___]]], "SlideMarkdown"]}, #] & /@
            Split[rest, slideNoteQ[#1] === slideNoteQ[#2] &] // Catenate]]
presentationBody[nb_] := With[{slides = slidesOf[nb]},
    If[slides === {}, {},
        Join[slideBody[DeleteCases[First[slides], Cell[_, "Subtitle" | "Subsubtitle", ___]]], Catenate[slideBody /@ Rest[slides]]]]]

slideCodeDirectives[Cell[_, _, opts___], state_] := Which[
    MemberQ[{opts}, InitializationCell -> True] && MemberQ[{opts}, CellOpen -> False], {{"role", "setup"}},
    Lookup[taggedRules[{opts}, "Presentation"], "Evaluate", True] === False, {{"eval", "false"}},
    True, Replace[state, {{__Integer} :> {{"collapse", "input"}}, Closed :> {{"collapse", "output"}}, _ :> {}}]]

(* === tree walk === *)
walkCell[Cell[markdown_String, "SlideMarkdown"]] := markdown
walkCell[Cell[CellGroupData[{code : Cell[_, "Input", ___], rest___}, state_], ___]] /; $slidesQ :=
    Flatten[{directedCodeMd[code, slideCodeDirectives[code, state]], walkCells[{rest}]}]
walkCell[code : Cell[_, "Input", ___]] /; $slidesQ := directedCodeMd[code, slideCodeDirectives[code, None]]
walkCell[Cell[CellGroupData[{first_Cell, rest___}, state_], ___]] /; blogRoleQ[first, "Figure", "Hero"] :=
    Flatten[{If[MatchQ[first, Cell[_, "Input", ___]], blogCodeMd[first, state], ""], walkCells[{rest}]}]
walkCell[cell : Cell[_, "Input", ___]] /; blogRoleQ[cell, "Figure", "Hero", "Helper", "Prelude", "Code"] := blogCodeMd[cell]
walkCell[cell : Cell[BoxData[g_], style_String, ___]] /; blogRoleQ[cell, "Image"] :=
    StringReplace[figureMd[g, If[style === "Output", "", style]], StartOfString ~~ "![](" :> "![" <> Lookup[blogRulesOf[cell], "Alt", ""] <> "]("]
walkCell[Cell[CellGroupData[inner_List, ___]]] := walkCells[inner]
(* A definition notebook comment - a Function Repository reviewer's, which the reviewers
   sign, or the author's reply - walks to a "[!REVIEW]" / "[!COMMENT]" quote headed by its
   label and UTC time. A reviewer's quote follows a "#| comment:" directive that carries the
   whole cell as base64 WXF, which MarkdownToNotebook places back unchanged, signature
   included; an author's reply is rebuilt from its text (see commentMd). *)
walkCell[c : Cell[content_, style : "ReviewerComment" | "AuthorComment", opts___]] := commentMd[c]
(* A nested bullet whose style family has no deeper style carries its depth as a
   left CellMargins offset (see MarkdownToNotebook's nestedItemMargins); bind it
   so the list-item rules can re-emit the markdown indent and the nesting
   survives the round-trip. *)
walkCell[Cell[content_, style_String, opts___]] := Block[{$cellIndentDepth = marginIndentDepth[{opts}]},
    withCellMeta[blockFor[style, content], style, {opts}]]
walkCell[_] := ""

$commentMarkers = <|"ReviewerComment" -> "REVIEW", "AuthorComment" -> "COMMENT"|>;
(* the commenter and the absolute UTC time of the CommentCellLabelTemplate frame label *)
commentLabelOf[opts_List] := FirstCase[opts,
    (CellFrameLabels -> {{_, Cell[BoxData[TemplateBox[{who_, when_, ___}, "CommentCellLabelTemplate", ___]], ___]}, _}) :>
        {commentWho[who], when},
    {"", None}]
(* the commenter's name inside the label boxes: a reviewer's sits in a
   ReviewerCommentLabelTemplate, an author's is a bare string box *)
commentWho[StyleBox[b_, ___]] := commentWho[b]
commentWho[TemplateBox[{b_, ___}, _String, ___]] := commentWho[b]
commentWho[s_String] := StringTrim[StringTrim[s], "\""]
commentWho[_] := ""
commentTimeText[t_ ? NumericQ] :=
    DateString[DateObject[t, TimeZone -> 0], {"Year", "-", "Month", "-", "Day", " ", "Hour24", ":", "Minute"}] <> " UTC"
commentTimeText[_] := ""
(* A reviewer's comment is placed back from its directive, so its quote is a readable copy,
   each code span in the plain doc-page form that shows which arguments are TI. An author's
   reply is the author's own text: it carries no directive and is written the way the rest
   of the page is, so it is edited in the markdown and rebuilt from it. *)
commentMd[c : Cell[content_, style_String, opts___]] := Module[{who, when, body, reviewerQ = style =!= "AuthorComment"},
    {who, when} = commentLabelOf[{opts}];
    body = If[reviewerQ, Block[{$functionResourceQ = False}, tidy @ inlineMd[content]], tidy @ inlineMd[content]];
    StringJoin[
        If[! reviewerQ || $metadataCarrier === None, "",
            directiveOne["comment", BaseEncode[BinarySerialize[c, PerformanceGoal -> "Size"]]] <> "\n"],
        "> [!", $commentMarkers[style], "] ", StringRiffle[DeleteCases[{who, commentTimeText[when]}, ""], ", "], "\n",
        "> ", StringReplace[body, "\n" -> "\n> "]]
]

(* 18 points of left margin per nesting level, matching nestedItemMargins: relative to the
   stylesheet's margin, or, as a reference page writes it, past Reference.nb's Notes margin of 40 *)
marginIndentDepth[opts_List] := Replace[
    FirstCase[opts, (CellMargins -> {{l_, _}, _}) :> l, None],
    {Plus[n_?NumericQ, Inherited] :> Round[n/18],
     l_Integer /; l > 40 && Mod[l - 40, 18] === 0 :> Quotient[l - 40, 18],
     _ -> 0}
]
$cellIndentDepth = 0
walkCells[cells_List] := DeleteCases[Flatten[{walkCell /@ cells}], "" | Null]

(* === frontmatter recovery ===
   For doc-page notebooks (Symbol / Guide / TechNote authoring templates), the
   metadata that would have been YAML frontmatter lives in dedicated cells the
   walker drops as content (Categorization / Keywords / SeeAlso / MoreAbout).
   Recover it as a leading `---` block so the markdown twin is rebuildable.
   When the notebook has no Categorization cells (it isn't a doc template), the
   block is omitted and the walker emits a bare body, matching the historical
   behaviour for arbitrary notebooks. *)
catList[nb_] := Flatten @ Cases[nb, Cell[c_, "Categorization", ___] :> Cases[{c}, _String, Infinity], Infinity]
linkNames[nb_, style_] := Cases[
    FirstCase[nb, Cell[td_, style, ___] :> td, TextData[{}], Infinity],
    ButtonBox[n_String, ___] :> n, Infinity]
guideIds[nb_, style_] := Cases[
    FirstCase[nb, Cell[td_, style, ___] :> td, TextData[{}], Infinity],
    ButtonBox[_, ___, ButtonData -> d_String, ___] :> Last[StringSplit[d, "/"]], Infinity]
(* tech-note links, one "Tutorials" cell per note: the target page name from the
   ButtonData, written "[Label](Name)" when the displayed title differs from it
   (a note's title routinely carries spaces its page name drops) *)
techNoteIds[nb_, style_] := DeleteDuplicates @ Flatten @ Cases[nb,
    Cell[td_, style, ___] :> Cases[{td},
        ButtonBox[lbl_String, ___, ButtonData -> d_String, ___] :>
            With[{n = Last[StringSplit[d, "/"]]},
                If[lbl === n, n, "[" <> lbl <> "](" <> n <> ")"]], Infinity],
    Infinity]
keywordList[nb_] := Flatten @ Cases[nb, Cell[c_, "Keywords", ___] :> Cases[{c}, _String, Infinity], Infinity]

(* Symbol-page templates carry an ObjectName cell (the function name) and a
   Categorization cell (entity type / paclet / context / URI). When both are
   present we emit a Symbol-template frontmatter the forward path can rebuild
   the doc-tools authoring notebook from. The resource-system family
   (FunctionResource, Data, Example, Prompt, Demonstration) is handled by
   resourceFrontmatter below, which reads the slot-tagged definition cells.
   Anything else emits no frontmatter, so the recovered .md round-trips as a
   generic body and the forward path is told the template by a hand-added block. *)
hasObjectNameQ[nb_] := ! FreeQ[nb, Cell[_, "ObjectName", ___]]
(* a documentation / resource notebook - where the <code>[Sym]()[...] signature DSL
   round-trips through MTN - as opposed to a free-form narrative notebook. An
   ObjectName cell marks a Symbol/Guide page; a resource or other template-built doc
   carries doc metadata in its TaggingRules ("Metadata" / "TemplateGroupName"). A
   bare narrative notebook has neither, so its call-forms render as real inline math
   (issue #38). *)
docNotebookQ[nb_] := hasObjectNameQ[nb] || AnyTrue[
    Cases[nb, (TaggingRules -> v_) :> v, {1}],
    ! FreeQ[Keys[#], "Metadata" | "ResourceType" | "DefinitionNotebookFramework"] &]
(* set per-notebook in markdownOfNb; defaults True so a direct inlineMd call keeps
   the signature DSL. *)
$docPageQ = True

(* === FunctionResource-family frontmatter recovery ===
   A resource definition notebook (Function / Prompt / Data / Example /
   Demonstration) keeps its metadata in template cells tagged by slot name: the
   Title is tagged "Name", the summary "Description", and the Source & Additional
   Information section groups the "Contributed By" / "Keywords" / "Related Symbols"
   / "Links" subsections. Reconstruct the canonical YAML the forward path reads
   (Name, Description, ContributedBy, Keywords, SeeAlso, Links) from those cells.
   Categories and the Compatibility fields live in checkbox widgets, whose checked
   state is read from their "CheckboxData" (resourceCheckboxes); ShortName /
   RelatedResources are legacy keys the current schema folds into Name / (nothing). *)
$resourceTypeTemplate = <|"Function" -> "FunctionResource"|>;
templateForResourceType[rt_String] := Lookup[$resourceTypeTemplate, rt, rt]
resourceTypeOf[nb_] := FirstCase[Cases[nb, (TaggingRules -> v_) :> v, {1}],
    tr_ :> FirstCase[tr, (Rule | RuleDelayed)[ResourceType | "ResourceType", v_] :> ToString[v], Missing[]],
    Missing[], {1}]
cellHasTagQ[Cell[___, CellTags -> t_, ___], tag_] := MemberQ[Flatten[{t}], tag]
cellHasTagQ[_, _] := False
taggedCellText[nb_, tag_] := cellPlain @ FirstCase[nb, c : Cell[body_, ___] /; cellHasTagQ[c, tag] :> body, "", Infinity]
resourceLinkMd[c_] := Module[
    {b = FirstCase[c, ButtonBox[l_String, ___, ButtonData -> {URL[u_String], ___}, ___] :> {l, u}, Missing[], Infinity]},
    If[MissingQ[b], cellPlain[c], "[" <> First[b] <> "](" <> Last[b] <> ")"]]
(* Scoped to the families whose body-to-slot mapping is implemented. Recovering a
   family's frontmatter also makes MarkdownToNotebook rebuild through that family's
   template on the return trip, which only round-trips if the body cells map back to
   the template's slots - Function and Paclet emit the section names their slots are
   filled from, but Data / Example / Demonstration keep their own content-section
   names (e.g. "Data Definitions" -> ContentElements) that still need a per-family
   body transform. Until each is taught, they stay on the plain walker (no
   frontmatter), which round-trips as a generic document. *)
$resourceFamilies = {"Function", "Paclet"};
resourceDefNotebookQ[nb_] := MemberQ[$resourceFamilies, resourceTypeOf[nb]] &&
    ! FreeQ[nb, c_Cell /; cellHasTagQ[c, "Name"]]

(* === resource body normalization ===
   The resource definition notebook nests the authored content inside template
   scaffolding: a Title/Description carrying the frontmatter, "Documentation" and
   "Examples" wrapper sections whose subsections are the real content, and a
   "Source & Additional Information" section that is pure metadata (now in the
   frontmatter). Cell GROUPING is unreliable: a fresh MarkdownToNotebook expression
   nests each section in explicit CellGroupData, but the front end regroups an open
   notebook (NotebookGet returns one Title-rooted group), so the transform must not
   pattern-match on group shape. Instead: flatten every group away, then walk the
   flat cell list sectionally - a heading cell owns everything up to the next
   heading of the same or shallower level - dropping metadata sections by heading
   tag, bare wrapper labels, and unfilled template placeholders, then promoting the
   surviving subsections to `## Section`. Empty leftovers are removed afterwards by
   dropEmptySections. *)
(* Metadata / scaffolding sections recovered into the frontmatter (or pure template
   chrome) - dropped from the body across the resource families. The tag set is the
   union over Function / Data / Example / Demonstration / Paclet; a tag a given
   family lacks is simply never matched. "Author Notes" is NOT here: it is
   authorable from markdown, so it is kept when filled and disappears via the
   placeholder drop when untouched. *)
$resourceDropTags = {
    "Contributed By", "ContributorInformation", "Author Names", "AuthorNames",
    "Keywords", "Categories",
    "Related Symbols", "See Also", "SeeAlso", "Related Documentation Pages",
    "Related Resource Objects", "Related Demonstrations",
    "Source/Reference Citation", "Citation", "Detailed Source Information",
    "SourceControlURL", "Source Control Repository", "LicensingInformation",
    "Disclosures", "Links", "External Links", "Compatibility",
    "Content Types", "ContentTypes", "Submission Notes",
    (* Paclet chrome regenerated from the frontmatter on rebuild *)
    "PacletManifest", "Paclet Manifest", "PrimaryContext", "Primary Context",
    "MainGuidePage", "Main Guide Page",
    "ExampleInitialization", "Initialization for Examples"};
(* wrapper headings whose label is dropped and whose children ARE the body;
   "Source & Additional Information" keeps its code-bearing child (Tests). An
   "Author Notes" section is neither: kept whole when authored, and reduced to a
   bare heading by the placeholder drop (then removed by dropEmptySections) when
   untouched. *)
$resourceCommonFlattenTags = {"Source & Additional Information"};
$functionFlattenTags       = {"Documentation", "Examples"};
$pacletFlattenTags         = {"WebContent", "Web Content"};
promoteHeadings[expr_] := expr /. Cell[c_, s : ("Subsection" | "Subsubsection"), o___] :>
    Cell[c, Replace[s, {"Subsection" -> "Section", "Subsubsection" -> "Subsection"}], o]

(* The resource template splits a usage statement into a "UsageInputs" signature
   cell and a following "UsageDescription" cell; the Symbol form keeps them on one
   "<code>[f]()[..]</code> desc" line. Merge each adjacent pair into a single line
   (the signature routed through InlineFormula so it renders as <code>). *)
usageDescParts[TextData[xs_List]] := xs
usageDescParts[TextData[x_]] := {x}
usageDescParts[s_] := {s}
mergeUsageLines[cells_] := cells //.
    {a___, Cell[ui_, "UsageInputs", ___], Cell[ud_, "UsageDescription", ___], b___} :>
        {a, Cell[TextData[Flatten[{Cell[ui, "InlineFormula"], " ", usageDescParts[ud]}]], "UsageLine"], b}
(* the signature keeps the "<code>[f]()[*x*]</code>" form on every resource page *)
blockFor["UsageLine", TextData[{sig_, rest___}]] := tidy @ StringJoin[
    Block[{$functionResourceQ = False}, inlineMd[sig]], inlineMd /@ {rest}]

(* flatten every CellGroupData wrapper into the bare cell sequence; grouping carries
   no information the walker needs, and the FE's regrouping makes it unreliable. *)
flattenCellGroups[cells_List] := cells //. Cell[CellGroupData[inner_List, ___], ___] :> Splice[inner]
$headingLevels = <|"Title" -> 1, "Section" -> 2, "Subsection" -> 3, "Subsubsection" -> 4|>;
headingLevelOf[Cell[_, s_String, ___]] := Lookup[$headingLevels, s, Infinity]
headingLevelOf[_] := Infinity
(* the span a heading cell owns in a flat list: itself through everything up to the
   next heading of the same or shallower level. *)
sectionSpanEnd[cells_, i_] := Module[{lvl = headingLevelOf[cells[[i]]], j = i + 1},
    While[j <= Length[cells] && headingLevelOf[cells[[j]]] > lvl, j++]; j - 1]
normalizeResourceCells[cells0_List, flattenTags_] := Module[{cells = flattenCellGroups[cells0], out = {}, i = 1, cell},
    While[i <= Length[cells],
        cell = cells[[i]];
        Which[
            (* frontmatter carriers and unfilled template placeholders *)
            cellHasTagQ[cell, "Name"] || cellHasTagQ[cell, "Description"] || cellHasTagQ[cell, "MTNUnfilled"],
                i++,
            (* metadata section: drop the heading and everything it owns *)
            headingLevelOf[cell] < Infinity && AnyTrue[$resourceDropTags, cellHasTagQ[cell, #] &],
                i = sectionSpanEnd[cells, i] + 1,
            (* wrapper label: drop just the heading, keep its children *)
            AnyTrue[flattenTags, cellHasTagQ[cell, #] &],
                i++,
            True,
                AppendTo[out, cell]; i++
        ]
    ];
    out
]
(* Tests is the code-bearing survivor of the Source wrapper; promote it to a Section
   so "## Tests" maps back to the VerificationTests slot. Function promotes the whole
   body (its content is flat ## sections); the other families keep their own content
   sections at their native levels and only re-home Tests. *)
promoteTests[cells_] := cells /.
    Cell[c_, "Subsection", o___] /; cellHasTagQ[Cell[c, "Subsection", o], "VerificationTests"] :> Cell[c, "Section", o]
(* The Paclet template renders some slots under its own labels; rename the heading
   back to the markdown section name its slot is filled from ("Basic Description" /
   LongDescription <- "## Usage", "Details" <- "## Details & Options", "Headline
   Image" / HeroImage <- "## Hero Image"), so the recovered markdown rebuilds. *)
$pacletHeadingNames = {"LongDescription" -> "Usage", "Details" -> "Details & Options", "HeroImage" -> "Hero Image"};
renamePacletHeadings[cells_] := Map[
    Function[cell,
        If[headingLevelOf[cell] < Infinity,
            With[{new = SelectFirst[$pacletHeadingNames, cellHasTagQ[cell, First[#]] &, None]},
                If[new === None, cell, Cell[Last[new], cell[[2]]]]],
            cell]],
    cells]
prepResourceBody[cells_List, family_String] := Switch[family,
    "Function",
        mergeUsageLines[promoteHeadings /@
            normalizeResourceCells[cells, Join[$resourceCommonFlattenTags, $functionFlattenTags]]],
    "Paclet",
        promoteHeadings /@ renamePacletHeadings @
            normalizeResourceCells[cells, Join[$resourceCommonFlattenTags, $functionFlattenTags, $pacletFlattenTags]],
    _,
        promoteTests @ normalizeResourceCells[cells, $resourceCommonFlattenTags]
]

fmField[key_, val_] := If[StringTrim[val] === "", "", key <> ": " <> val <> "\n"]
(* an item holding a comma - a guide title in a "[Title](Name)" entry, a keyword
   phrase - is quoted so the YAML-ish parser keeps it whole *)
fmList[key_, items_] := If[items === {}, "", key <> ": [" <>
    StringRiffle[If[StringQ[#] && StringContainsQ[#, ","], "\"" <> # <> "\"", #] & /@ items, ", "] <> "]\n"]
(* items that may contain commas or markdown links are quoted so the YAML-ish
   parser keeps each element whole *)
fmQuotedList[key_, items_] := If[items === {}, "",
    key <> ": [" <> StringRiffle[("\"" <> # <> "\"" &) /@ items, ", "] <> "]\n"]

(* Paclet-only fields, each read from its widget / text cell: the license id is the
   string following the "RadioButtonValue" marker in the License radio widget; the
   main guide is the unique ".nb" path in the Main Guide Page chooser. *)
resourceLicense[nb_] := Module[
    {strs = Cases[resourceSectionKidsAny[nb, {"LicensingInformation"}], _String, Infinity], i},
    i = FirstPosition[strs, "RadioButtonValue", Missing[], {1}];
    If[MissingQ[i] || First[i] + 1 > Length[strs], "", strs[[First[i] + 1]]]]
resourceMainGuide[nb_] := FirstCase[
    resourceSectionKidsAny[nb, {"MainGuidePage", "Main Guide Page"}],
    s_String /; StringEndsQ[s, ".nb"], "", Infinity]

(* children of the first subsection matching ANY of the tag aliases a family may use
   (one subsection can carry several of them, so match once, not per-tag). Works on
   the flattened cell list so it is immune to the FE's regrouping: the children are
   the heading's sectional span. *)
resourceSectionKidsAny[nb_, tags_List] := Module[
    {cells = flattenCellGroups[First[nb]], i},
    i = FirstPosition[cells,
        h_ /; headingLevelOf[h] < Infinity && AnyTrue[tags, cellHasTagQ[h, #] &],
        Missing[], {1}, Heads -> False];
    If[MissingQ[i], Return[{}]];
    i = First[i];
    cells[[i + 1 ;; sectionSpanEnd[cells, i]]]
]
(* the authored (non-placeholder) Item contents; an unfilled slot keeps a
   "DefaultContent"-tagged placeholder Item, which is not a real value. *)
resourceContentItems[nb_, tags_List] := Cases[resourceSectionKidsAny[nb, tags],
    cell : Cell[content_, "Item", ___] /; ! cellHasTagQ[cell, "DefaultContent"] :> content]
resourceSubsectionText[nb_, tags_List] := StringRiffle[
    cellPlain /@ Cases[resourceSectionKidsAny[nb, tags], Cell[c_, "Text", ___] :> c], ", "]
(* The checked values of a resource's checkbox widgets (Categories and the Compatibility
   fields): a widget keeps its state in a "CheckboxData" TaggingRule, an Association in
   compressed WXF naming the "Property" and its "Checked" list, read here held. *)
resourceCheckboxes[nb_] := Association @ Cases[nb,
    ("CheckboxData" -> s_String) :> With[{bytes = BaseDecode[s]},
        Replace[If[ByteArrayQ[bytes], BinaryDeserialize[bytes, Hold], None], {
            Hold[a_Association] /; StringQ[a["Property"]] && ListQ[a["Checked"]] :> (a["Property"] -> a["Checked"]),
            _ :> Nothing}]],
    Infinity]
(* the Function template's own Compatibility values; a field left at its default stays
   out of the frontmatter *)
$functionCompatibilityDefaults = <|
    "CompatibilityOperatingSystem" -> {"Windows", "MacOSX", "Unix"},
    "CompatibilityEvaluationEnvironment" -> {"Session", "Script", "Subkernel", "WebEvaluation", "WebAPI", "Scheduled", "BatchJob"},
    "CompatibilityCloudSupport" -> {True},
    "CompatibilityFeatures" -> {}|>;
fmCheckedList[key_, items_List] := key <> ": [" <> StringRiffle[items, ", "] <> "]\n"
resourceCheckboxFrontmatter[nb_, rt_] := Module[{cb = resourceCheckboxes[nb], changed},
    changed[prop_] := KeyExistsQ[cb, prop] && Sort[cb[prop]] =!= Sort[$functionCompatibilityDefaults[prop]];
    StringJoin[
        fmList["Categories", Lookup[cb, "Categories", {}]],
        If[rt === "Function", StringJoin[
            If[changed["CompatibilityOperatingSystem"], fmCheckedList["OperatingSystems", cb["CompatibilityOperatingSystem"]], ""],
            If[changed["CompatibilityEvaluationEnvironment"], fmCheckedList["Environments", cb["CompatibilityEvaluationEnvironment"]], ""],
            If[changed["CompatibilityCloudSupport"], "CloudSupport: " <> If[MemberQ[cb["CompatibilityCloudSupport"], True], "true", "false"] <> "\n", ""],
            If[changed["CompatibilityFeatures"], fmCheckedList["Features", cb["CompatibilityFeatures"]], ""]],
            ""]
    ]
]

(* The submission a definition notebook sent back by the repository's reviewers belongs
   to: its "SubmissionReviewData" TaggingRules with "Review" -> True. The entries after
   "Review" become the "SubmissionReview:" mapping of the FunctionResourceReview template,
   which writes them back for the toolbar's Submit Update. None for any other notebook. *)
submissionReviewOf[nb_] := With[{
    srd = Lookup[Association @ Normal @ FirstCase[nb, (TaggingRules -> v_) :> v, {}, {1}], "SubmissionReviewData", {}]},
    If[MatchQ[srd, {___Rule}] && TrueQ[Lookup[srd, "Review", False]], DeleteCases[srd, "Review" -> _], None]]
fmSubmissionReview[None] := ""
fmSubmissionReview[srd_List] := "SubmissionReview:\n" <> StringJoin[
    ("  " <> ToString[First[#]] <> ": " <> If[StringQ[Last[#]], Last[#], ToString[Last[#], InputForm]] <> "\n") & /@ srd]

resourceFrontmatter[nb_] := Module[
    {rt = resourceTypeOf[nb], pacletQ, name, desc, contrib, kw, sa, rr, links, sources, review = submissionReviewOf[nb]},
    If[! resourceDefNotebookQ[nb], Return[""]];
    pacletQ = rt === "Paclet";
    name    = taggedCellText[nb, "Name"];
    desc    = taggedCellText[nb, "Description"];
    contrib = resourceSubsectionText[nb, {"Contributed By", "ContributorInformation", "Author Names", "AuthorNames"}];
    kw      = cellPlain /@ resourceContentItems[nb, {"Keywords"}];
    (* SeeAlso: Function stores it as RelatedSymbol cells, the other families as a
       "See Also" / "Related Symbols" / "Related Documentation Pages" list. *)
    sa      = DeleteDuplicates @ Join[
        Cases[nb, Cell[c_, "RelatedSymbol", ___] :> cellPlain[c], Infinity],
        cellPlain /@ resourceContentItems[nb, {"See Also", "Related Symbols", "Related Documentation Pages"}]];
    rr      = cellPlain /@ resourceContentItems[nb, {"Related Resource Objects", "Related Demonstrations"}];
    sources = cellPlain /@ resourceContentItems[nb, {"Source/Reference Citation"}];
    links   = resourceLinkMd /@ resourceContentItems[nb, {"Links", "External Links"}];
    StringJoin[
        "---\n",
        "Template: ", If[rt === "Function" && review =!= None, "FunctionResourceReview", templateForResourceType[rt]], "\n",
        "ResourceType: ", rt, "\n",
        fmField["Name", name],
        If[pacletQ, StringJoin[
            fmField["Context", resourceSubsectionText[nb, {"PrimaryContext", "Primary Context"}]],
            (* a repository paclet's resource name IS the paclet name *)
            fmField["Paclet", name]], ""],
        fmField["Description", desc],
        fmField["ContributedBy", contrib],
        fmList["Keywords", kw],
        If[pacletQ, StringJoin[
            fmField["MainGuide", resourceMainGuide[nb]],
            fmField["License", resourceLicense[nb]],
            fmField["WolframVersion", resourceSubsectionText[nb, {"CompatibilityWolframLanguageVersionRequired", "Wolfram Language Version"}]],
            fmField["SourceControlURL", resourceSubsectionText[nb, {"SourceControlURL", "Source Control Repository"}]]], ""],
        fmQuotedList["Sources", sources],
        fmList["SeeAlso", sa],
        fmList["RelatedResources", rr],
        (* each Links item is already a markdown link; quote it so the YAML element
           is a string the forward parser unquotes *)
        fmQuotedList["Links", links],
        resourceCheckboxFrontmatter[nb, rt],
        fmSubmissionReview[review],
        "---\n\n"
    ]
]

(* === Guide-page frontmatter recovery ===
   A guide built by MarkdownToNotebook carries its metadata in TaggingRules
   ("Metadata" -> {"title" -> Name, "context", "summary", "paclet", "uri",
   "keywords", "type" -> "Guide"}); the human Title is the GuideTitle cell, the
   RelatedGuides are the GuideMoreAbout links, and Links the GuideRelatedLinks. *)
docMetaOf[nb_] := FirstCase[
    Cases[nb, (TaggingRules -> v_) :> v, {1}],
    tr_List /; ! FreeQ[Keys[tr], "Metadata"] :> Association["Metadata" /. tr],
    <||>, {1}]
guideFrontmatter[nb_] := Module[{md = docMetaOf[nb], title, rg, rt, links, linkNamesOf},
    If[Lookup[md, "type", ""] =!= "Guide", Return[""]];
    title = cellPlain @ FirstCase[nb, Cell[t_, "GuideTitle", ___] :> t, "", Infinity];
    (* the Related Guides / Tech Notes link cells each hold one link; its label is
       the first string inside, and an unfilled "XXXX" placeholder is not an entry *)
    linkNamesOf[style_] := DeleteCases[
        Cases[nb, Cell[c_, style, ___] :> FirstCase[{c}, s_String :> s, "", Infinity], Infinity],
        "" | "XXXX"];
    (* a Related Guides cell's link walks back to its page name (guideLinkEntry);
       a cell with no link keeps its text *)
    rg = DeleteCases[
        Flatten @ Cases[nb, Cell[c_, "GuideMoreAbout", ___] :>
            Replace[guideLinkEntries[c], {} :> {FirstCase[{c}, s_String :> s, "", Infinity]}], Infinity],
        "" | "XXXX"];
    rt = linkNamesOf["GuideTutorial"];
    links = resourceLinkMd /@ Cases[nb, Cell[c_, "GuideRelatedLinks", ___] :> c, Infinity];
    StringJoin[
        "---\n",
        "Template: Guide\n",
        fmField["Name", Lookup[md, "title", ""]],
        fmField["Title", title],
        fmField["Context", Lookup[md, "context", ""]],
        fmField["Paclet", Lookup[md, "paclet", ""]],
        fmField["URI", Lookup[md, "uri", ""]],
        fmField["Description", Lookup[md, "summary", ""]],
        fmList["Keywords", Lookup[md, "keywords", {}]],
        fmList["RelatedGuides", rg],
        fmList["RelatedTutorials", rt],
        fmQuotedList["Links", links],
        "---\n\n"
    ]
]

(* === reference-subtype / workflow frontmatter recovery ===
   These pages carry their metadata in TaggingRules ("type" is the
   Categorization entity-type string); map it back to the Template name and
   recover the title decoration (Extension / Subtitle / Character) and the
   link sections from their style-specific cells. *)
$docTypeToTemplate = <|
    "Format" -> "Format", "Service Connection" -> "ServiceConnection",
    "Device Connection" -> "Device", "Interpreter" -> "Interpreter",
    "Entity" -> "Entity", "Character Name" -> "Character",
    "Message" -> "Message", "Program" -> "Program",
    "Workflow" -> "Workflow", "Workflow Guide" -> "WorkflowGuide"|>

(* names out of a linkRowCell row: RefLinkPlain TemplateBoxes on a built row,
   ButtonBoxes on a hand-authored one *)
rowLinkNames[nb_, style_] := DeleteDuplicates @ Join[
    Cases[FirstCase[nb, Cell[td_, style, ___] :> td, TextData[{}], Infinity],
        TemplateBox[{Cell[TextData[n_String]], _String, ___}, _, ___] :> n, Infinity],
    linkNames[nb, style]]

(* A related-guide link shows the guide's title (Equation Solving) but targets its
   page name (paclet:guide/EquationSolving). It walks back to that page name -
   MarkdownToNotebook rebuilds the title from it - or to "[Title](Name)" when the
   title is not the name's words, which reads back to the same link. *)
guideLinkEntry[label_String, uri_String] := With[{n = Last @ StringSplit[uri, "/"]},
    If[StringDelete[label, Whitespace] === n, n, "[" <> label <> "](" <> n <> ")"]]
$guideLinkPattern = TemplateBox[{Cell[TextData[l_String]], u_String, ___}, _, ___] |
    ButtonBox[l_String, ___, ButtonData -> u_String, ___]
guideLinkEntries[content_] := Cases[{content}, $guideLinkPattern :> guideLinkEntry[l, u], Infinity]
rowGuideEntries[nb_, style_] := DeleteDuplicates @
    guideLinkEntries[FirstCase[nb, Cell[td_, style, ___] :> td, TextData[{}], Infinity]]

(* external [label](url) hyperlink cells of the given style *)
rowExternalLinks[nb_, style_] := Cases[nb,
    Cell[td_, style, ___] :> Cases[{td},
        ButtonBox[lbl_String, ___, ButtonData -> {URL[u_String], _} | u_String /; StringStartsQ[u, "http"], ___] :>
            "[" <> lbl <> "](" <> u <> ")", Infinity],
    Infinity] // Flatten // DeleteDuplicates

(* the frontmatter link keys each template recovers, key -> item cell style *)
$subtypeLinkKeys["Workflow"] = {
    {"SeeAlso", "SeeAlso"}, {"RelatedFunctions", "RelatedFunctions"},
    {"RelatedGuides", "RelatedGuides"}, {"RelatedTutorials", "TechNotes"}}
$subtypeLinkKeys["WorkflowGuide"] = {
    {"RelatedWorkflowGuides", "WorkflowGuideRelatedWorkflowGuide"},
    {"RelatedGuides", "WorkflowGuideRelatedGuide"}}
$subtypeLinkKeys["Interpreter"] = {
    {"SeeAlso", "SeeAlso"}, {"RelatedTutorials", "Tutorials"}, {"RelatedWorkflows", "RelatedWorkflows"},
    {"RelatedGuides", "MoreAbout"}, {"RelatedInterpreters", "RelatedInterpreters"}}
$subtypeLinkKeys["Entity"] = {
    {"SeeAlso", "SeeAlso"}, {"RelatedTutorials", "Tutorials"}, {"RelatedWorkflows", "RelatedWorkflows"},
    {"RelatedGuides", "MoreAbout"}, {"RelatedEntities", "RelatedEntities"},
    {"RelatedInterpreters", "RelatedInterpreters"}}
$subtypeLinkKeys[_] = {
    {"SeeAlso", "SeeAlso"}, {"RelatedTutorials", "Tutorials"}, {"RelatedWorkflows", "RelatedWorkflows"},
    {"RelatedGuides", "MoreAbout"}}

subtypeFrontmatter[nb_] := Module[{md = docMetaOf[nb], tmpl, name, humanTitle, ext, sub, ch, linksStyle},
    tmpl = Lookup[$docTypeToTemplate, Lookup[md, "type", ""], ""];
    If[tmpl === "", Return[""]];
    name = Lookup[md, "title", ""];
    humanTitle = cellPlain @ FirstCase[nb,
        Cell[t_, "WorkflowTitle" | "WorkflowGuideTitle", ___] :> t, "", Infinity];
    ext = FirstCase[nb, StyleBox[s_String, "FilenameExtension", ___] :>
        StringTrim[s, "(" | ")"], "", Infinity];
    sub = StringTrim[cellPlain @ FirstCase[nb, Cell[t_, "DeviceSubtitle", ___] :> t, "", Infinity], "(" | ")"];
    ch = FirstCase[nb, Cell[c_String, "CharacterName", ___] :> c, "", Infinity];
    linksStyle = If[tmpl === "WorkflowGuide", "WorkflowGuideRelatedLink", "RelatedLinks"];
    StringJoin[
        "---\n",
        "Template: ", tmpl, "\n",
        fmField["Name", name],
        If[humanTitle =!= "" && humanTitle =!= name, fmField["Title", humanTitle], ""],
        If[ext =!= "", fmField["Extension", ext], ""],
        If[sub =!= "", fmField["Subtitle", sub], ""],
        If[ch =!= "" && tmpl === "Character", fmField["Character", ch], ""],
        fmField["Context", Lookup[md, "context", ""]],
        fmField["Paclet", Lookup[md, "paclet", ""]],
        fmField["URI", Lookup[md, "uri", ""]],
        fmField["Description", Lookup[md, "summary", ""]],
        fmList["Keywords", Lookup[md, "keywords", {}]],
        Map[With[{names = If[#[[1]] === "RelatedGuides", rowGuideEntries, rowLinkNames][nb, #[[2]]]},
            If[names === {}, "", fmList[#[[1]], names]]] &,
            $subtypeLinkKeys[tmpl]],
        With[{ln = rowExternalLinks[nb, linksStyle]},
            If[ln === {}, "", fmQuotedList["Links", ln]]],
        "---\n\n"
    ]
]

(* a template notebook carries "NotebookTemplate" -> True in its TaggingRules -
   the mark CreateNotebook["Template"] sets and TemplateNotebookQ reads *)
notebookTemplateQ[nb_] := AnyTrue[Cases[nb, (TaggingRules -> v_) :> v, {1}],
    MemberQ[Normal[#] /. r_RuleDelayed :> Rule @@ r, "NotebookTemplate" -> True] &]
templateFrontmatter[nb_] := If[! notebookTemplateQ[nb], "",
    StringJoin["---\nTemplate: NotebookTemplate\n",
        If[$n2mSlotDefaults === <||>, "",
            "Slots:\n" <> StringJoin @ KeyValueMap[
                "  " <> StringTrim[#1, "\""] <> ": " <> boxToCode[#2] <> "\n" &, $n2mSlotDefaults]],
        "---\n\n"]]

(* the page's history and documentation flag join whichever frontmatter the page has *)
frontmatter[nb_, name_] := withPageFields[pageFrontmatter[nb, name], historyFields[nb] <> flagField[nb]]

withPageFields[fm_String, ""] := fm
withPageFields[fm_String, fields_String] /; StringEndsQ[fm, "---\n\n"] := StringDrop[fm, -5] <> fields <> "---\n\n"
withPageFields[fm_String, _] := fm

(* the History cell's versions as the NewIn, ModifiedIn and ObsoleteIn keys, where they are
   versions and not the template's XX or blank placeholders; a built page keeps them in its
   metadata's "history" list *)
$historyKeys = <|"New" -> "NewIn", "Modified" -> "ModifiedIn", "Obsolete" -> "ObsoleteIn"|>
historyFields[nb_] := StringJoin @ KeyValueMap[fmField[#2, historyOf[nb, #1]] &, $historyKeys]
historyOf[nb_, tag_String] := Replace[StringTrim @ FirstCase[nb,
        Cell[v_, "HistoryData", o___] /; MemberQ[Flatten[{Lookup[Cases[{o}, _Rule | _RuleDelayed], CellTags, {}]}], tag] :> cellPlain[v],
        builtHistoryOf[nb, tag], Infinity],
    "XX" | "XXXX" -> ""]
builtHistoryOf[nb_, tag_String] := With[
    {history = Lookup[docMetaOf[nb], "history", {}], i = Lookup[<|"New" -> 1, "Modified" -> 2, "Obsolete" -> 3|>, tag]},
    If[ListQ[history] && Length[history] >= i && StringQ[history[[i]]], history[[i]], ""]]

(* the page's documentation flag as the Flag key: its flag banner cell, or the screen environment
   the palette's flag buttons set, which the documentation build reads the same way and for which
   it leaves the page out *)
$flagNames = <|"FutureFlag" -> "future", "ExcisedFlag" -> "excised", "ObsoleteFlag" -> "obsolete",
    "TemporaryFlag" -> "temporary", "PreviewFlag" -> "preview", "InternalFlag" -> "internal"|>
$flagEnvironments = <|"FutureObject" -> "future", "ExcisedObject" -> "excised", "ObsoleteObject" -> "obsolete",
    "TemporaryObject" -> "temporary", "InternalDocument" -> "internal"|>
flagField[nb_] := fmField["Flag", Replace[
    FirstCase[nb, Cell[_, style_String /; KeyExistsQ[$flagNames, style], ___] :> $flagNames[style], None, Infinity],
    None :> Lookup[$flagEnvironments, FirstCase[Cases[nb, (ScreenStyleEnvironment -> e_String) :> e, {1}], _String, ""], ""]]]

pageFrontmatter[nb_, name_] := Module[{cat, paclet, ctx, uri, kw, sa, rg, rt, res},
    res = templateFrontmatter[nb];
    If[res =!= "", Return[res]];
    res = blogFrontmatter[nb];
    If[res =!= "", Return[res]];
    res = slideFrontmatter[nb];
    If[res =!= "", Return[res]];
    res = guideFrontmatter[nb];
    If[res =!= "", Return[res]];
    res = resourceFrontmatter[nb];
    If[res =!= "", Return[res]];
    res = subtypeFrontmatter[nb];
    If[res =!= "", Return[res]];
    If[! hasObjectNameQ[nb], Return[""]];
    (* a MarkdownToNotebook-built page stashes the metadata in TaggingRules;
       the Categorization / Keywords cells are the fallback for hand-built pages *)
    With[{md = docMetaOf[nb]},
        cat = catList[nb];
        paclet = Lookup[md, "paclet", If[Length[cat] >= 2, cat[[2]], ""]];
        ctx = Lookup[md, "context", If[Length[cat] >= 3, cat[[3]], ""]];
        uri = Lookup[md, "uri", If[Length[cat] >= 4, cat[[4]], ""]];
        kw = Replace[Lookup[md, "keywords", {}], {} :> keywordList[nb]];
    ];
    (* SeeAlso chips are typed-link TemplateBoxes on a built page, ButtonBoxes on a
       hand-authored one *)
    sa = DeleteDuplicates @ Join[
        Cases[FirstCase[nb, Cell[td_, "SeeAlso", ___] :> td, TextData[{}], Infinity],
            TemplateBox[{Cell[TextData[n_String]], _String, ___}, _, ___] :> n, Infinity],
        linkNames[nb, "SeeAlso"]];
    rg = guideIds[nb, "MoreAbout"];
    rt = techNoteIds[nb, "Tutorials"];
    StringJoin[
        "---\n",
        "Template: Symbol\n",
        "Name: ", name, "\n",
        "Context: ", ctx, "\n",
        "Paclet: ", paclet, "\n",
        "URI: ", uri, "\n",
        "Keywords: [", StringRiffle[kw, ", "], "]\n",
        "SeeAlso: [", StringRiffle[sa, ", "], "]\n",
        If[rt === {}, "", "RelatedTutorials: [" <> StringRiffle[rt, ", "] <> "]\n"],
        "RelatedGuides: [", StringRiffle[rg, ", "], "]\n",
        "---\n\n"
    ]
]

(* === post-process: drop empty heading-only sections ===
   A heading-only block is "## Title" on a single line. A block that bakes
   content after its heading (e.g. "## Usage\n\n<sig>...") contains a newline
   and is NOT heading-only, so dropEmptySections never mistakes it for an empty
   section. A heading is empty only if the next block is a heading of the same
   or higher level (a sibling / parent section), or end of document; a deeper
   following subsection is content. A heading that is a link is an entry by
   itself, such as a guide's "### [Sub](paclet:.../guide/Sub)" with nothing
   under it, and is kept. *)
headingQ[s_String] := StringMatchQ[s, ("#" ..) ~~ " " ~~ Except["\n"] ...]
linkHeadingQ[s_String] := StringMatchQ[s, ("#" ..) ~~ " [" ~~ Except["\n"] ... ~~ "](" ~~ Except["\n" | ")"] ... ~~ ")"]
headingLevel[s_String] := StringLength @ First @ StringCases[s, StartOfString ~~ h : ("#" ..) :> h]
dropEmptySections[blocks_List] := Module[{i, out = {}},
    Do[
        If[ headingQ[blocks[[i]]] && ! linkHeadingQ[blocks[[i]]] &&
            (i == Length[blocks] ||
                (headingQ[blocks[[i + 1]]] && headingLevel[blocks[[i + 1]]] <= headingLevel[blocks[[i]]])),
            Null,
            AppendTo[out, blocks[[i]]]
        ],
        {i, Length[blocks]}
    ];
    out
]

(* consecutive single-item list blocks (each cell walks to its own "- item")
   join into ONE tight list, matching how the lists are authored; blocks are
   riffled with blank lines, which would otherwise render a loose list. A block
   that bakes its section heading onto the first item ("## Details & Options
   <blank> - first note", the Notes handler's shape) is split first so the run
   merges whole; an example's "<!-- => value -->" annotation re-attaches
   directly under its code fence, where the source style puts it. *)
(* accept a leading-space indent so nested "  - sub" / "    - subsub" bullets
   (Subitem/Subsubitem cells) join their list run instead of being split off as
   loose blocks - otherwise the blank line between them would break the nesting
   when MarkdownToNotebook re-reads the list. *)
listItemBlockQ[s_String] := StringMatchQ[StringTrim[s], ("- " | "1. ") ~~ __] && StringFreeQ[s, "\n\n"]
splitHeadingItem[s_String] := Replace[
    StringCases[s, StartOfString ~~ h : (("#" ..) ~~ " " ~~ Except["\n"] ..) ~~ "\n\n" ~~ r__ ~~ EndOfString :> {h, r}, 1],
    {{{h_, r_}} /; listItemBlockQ[r] :> Splice[{h, r}], _ :> s}]
mergeListRuns[blocks0_List] := Module[{blocks = Flatten[splitHeadingItem /@ blocks0]},
    blocks = Map[
        If[MatchQ[#, {__String}] && listItemBlockQ[First[#]], StringRiffle[#, "\n"], Splice[#]] &,
        Split[blocks, listItemBlockQ[#1] && listItemBlockQ[#2] &]
    ];
    (* hug the output annotation to its fence *)
    blocks //. {a___, code_String /; StringEndsQ[code, "```"], out_String /; StringStartsQ[out, "<!-- => "], b___} :>
        {a, code <> "\n" <> out, b}
]

(* === core: a Notebook -> faithful literate markdown ===
   Doc-page templates (recognised by the presence of Categorization cells)
   carry a fixed sequence of placeholder sections; their unused sections show
   up as bare `## Title` blocks with no following content, which we drop.
   For an arbitrary notebook a trailing heading IS authored content, so the
   drop pass only runs when a doc-page frontmatter is being emitted. *)
(* On a doc page, fold an example's oversized result into a "#| screenshot: true"
   mark on its input cell and drop the giant Output, so it round-trips as a rendered
   image rather than a wall-of-text "<!-- => v -->" comment. Threshold is the
   OutputCommentLimit option; graphic outputs are left for the code to regenerate.
   Operates on the flat cell list (groups already flattened): each Output belongs to
   the nearest preceding Input. *)
outputCommentTooLongQ[boxes_] := FreeQ[boxes, GraphicsBox | Graphics3DBox | RasterBox] &&
    StringLength[tidy @ codeText[boxes]] > $outputCommentLimit
withScreenshotTag[Cell[c_, s_, o___]] := If[FreeQ[{o}, CellTags -> _],
    Cell[c, s, o, CellTags -> {"MTNScreenshot"}],
    Replace[Cell[c, s, o], (CellTags -> t_) :> (CellTags -> DeleteDuplicates @ Append[Flatten[{t}], "MTNScreenshot"]), {1}]]
applyOutputScreenshots[cells_List] := Module[{drop = {}, marks = {}, lastIn = 0},
    Do[
        Which[
            MatchQ[cells[[i]], Cell[_, "Input" | "Code" | "ExampleInput", ___]],
                lastIn = i,
            MatchQ[cells[[i]], Cell[oc_BoxData, "Output", ___] /; outputCommentTooLongQ[oc]],
                AppendTo[drop, i]; If[lastIn > 0, AppendTo[marks, lastIn]]
        ],
        {i, Length[cells]}];
    marks = DeleteDuplicates[marks];
    Delete[
        MapIndexed[If[MemberQ[marks, First[#2]], withScreenshotTag[#1], #1] &, cells],
        List /@ drop]
]

(* When a "PackageLink" / "RefLink" / "RefLinkPlain" template has no display
   definition in the session, the front end serializes the whole TemplateBox into
   its literal box InputForm - RowBox[{ButtonBox["TemplateBox",..], "[", <the
   template's args as boxes>, "]"}] - which otherwise dumps into the markdown as a
   wall of box language. Recover the intended link box: its symbol name is the first
   bare-symbol quoted token inside, and the target is re-inferred, so the normal
   link rules take over. *)
demangleName[inner_] := FirstCase[
    StringTrim[#, "\""] & /@ Cases[inner, s_String /; StringMatchQ[s, "\"" ~~ Except["\""] ... ~~ "\""], Infinity],
    n_String /; StringMatchQ[n, LetterCharacter ~~ WordCharacter ...], "", 1]
demangleLinkBoxes[expr_] := expr //.
    RowBox[{ButtonBox["TemplateBox", ___], "[", inner_, "]"}] /;
        (! FreeQ[inner, s_String /; StringContainsQ[s, "PackageLink" | "RefLink"]] && demangleName[inner] =!= "") :>
        With[{name = demangleName[inner]},
            TemplateBox[{Cell[TextData[name]], "paclet:ref/" <> name}, "RefLinkPlain", BaseStyle -> "InlineFormula"]]

(* Every cell's text passes through the parser's normStr, so without the paclet the walk
   would return unevaluated helper calls instead of markdown. *)
markdownOfNb[nb0 : Notebook[_List, ___], opts : OptionsPattern[NotebookToMarkdown]] := If[ ensureExportLaTeX[],
    notebookMarkdown[nb0, opts],
    Message[NotebookToMarkdown::noparser];
    $Failed
]

notebookMarkdown[nb0 : Notebook[_List, ___], opts : OptionsPattern[NotebookToMarkdown]] := Block[
    {nb = demangleLinkBoxes[nb0], name, blocks, fm, cells, $detailsHeadingDone = False, $abstractHeadingDone = False,
     $subtypePageQ = False, $slidesQ = slideTheme[nb0] =!= None,
     $metadataCarrier    = OptionValue[NotebookToMarkdown, {opts}, "Metadata"],
     $preserveOutputs    = TrueQ @ OptionValue[NotebookToMarkdown, {opts}, "PreserveOutputs"],
     $outputInlineLimit  = OptionValue[NotebookToMarkdown, {opts}, "OutputInlineLimit"],
     $outputCommentLimit = OptionValue[NotebookToMarkdown, {opts}, "OutputCommentLimit"],
     $docPageQ           = docNotebookQ[nb0],
     $functionResourceQ  = resourceDefNotebookQ[nb0] && resourceTypeOf[nb0] === "Function",
     $n2mSlotDefaults    = slotDefaultsOf[nb0]},
    name = cellPlain @ FirstCase[nb, Cell[t_, "ObjectName", ___] :> t, "", Infinity];
    (* a reference-subtype / workflow page keeps its Notes cells inside its own
       type sections - suppress the Symbol-page "## Details & Options" header
       injection blockFor["Notes"] does on the first Notes cell *)
    $subtypePageQ = KeyExistsQ[$docTypeToTemplate, Lookup[docMetaOf[nb], "type", ""]];
    If[ $subtypePageQ, $detailsHeadingDone = True];
    cells = Which[
        resourceDefNotebookQ[nb], prepResourceBody[First[nb], resourceTypeOf[nb]],
        $slidesQ, presentationBody[nb],
        True, blogBody[nb]];
    (* the walker is grouping-agnostic, so doc pages run on the flat cell list; the
       screenshot pre-pass relies on it (Output follows its Input) *)
    If[$docPageQ, cells = mergeGuideBlurbs[applyOutputScreenshots[flattenCellGroups[cells]]]];
    blocks = walkCells[cells];
    fm = frontmatter[nb, name];
    (* a slide may be a heading alone: a cover, or the title of a part of the talk *)
    If[fm =!= "", blocks = mergeListRuns @ If[$slidesQ, blocks, dropEmptySections[blocks]]];
    fm <> StringRiffle[blocks, "\n\n"] <> "\n"
]

(* === public entry ===
   Wrapping each entry in UsingFrontEnd would be friendlier for headless
   callers (the FE link feInput needs gets spawned automatically), but it
   trips the Function Repository scrape - the scraper inspects the
   EntrySymbol's right-hand side and stumbles when the outermost head is
   `UsingFrontEnd` rather than the function's own code. Keep the public
   entries plain; the feInput call site itself catches a missing FE and
   falls back to boxToCode, so a no-FE session degrades gracefully without
   needing the wrap here. *)
NotebookToMarkdown[nb : Notebook[_List, ___], opts : OptionsPattern[]] := markdownOfNb[nb, opts]
NotebookToMarkdown[nbo_NotebookObject, opts : OptionsPattern[]] := markdownOfNb[NotebookGet[nbo], opts]
NotebookToMarkdown[file_String /; FileExistsQ[file] && StringEndsQ[ToLowerCase[file], ".nb"], opts : OptionsPattern[]] :=
    markdownOfNb[Get[file], opts]
NotebookToMarkdown[source_, "String", opts : OptionsPattern[]] := NotebookToMarkdown[source, opts]
(* The ".md" target entry also fixes the sidecar directory for ".wxf" outputs
   (siblings of the .md, named "<base>-out-N.wxf"); the nested conversion sees it
   via dynamic scope. In-memory conversions leave $n2mAssetDir = None, so output
   preservation there always inlines the boxes (no file is written). *)
NotebookToMarkdown[source_, target_String /; StringEndsQ[ToLowerCase[target], ".md"], opts : OptionsPattern[]] := Block[
    {$n2mAssetDir = Replace[DirectoryName[target], "" -> Directory[]],
     $n2mAssetBase = FileBaseName[target], $n2mOutCounter = 0, $n2mFigCounter = 0},
    With[{md = NotebookToMarkdown[source, opts]},
        If[ StringQ[md],
            Export[target, md, "Text", CharacterEncoding -> "UTF-8"];
            target,
            $Failed
        ]
    ]
]
