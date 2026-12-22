module Main (main) where

import Control.Monad (unless)
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as B
import Data.Either (isLeft)
import Data.IORef
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Panblack.Cache
import Panblack.Config
import Panblack.Diff (unifiedDiff)
import Panblack.Discover (compileExclude, discover, excluded, relativeTo)
import Panblack.Guard
import Panblack.Jupytext (pairedPaths, pairedWithMarkdown)
import Panblack.Notebook
import Panblack.Markdown (markdownProfile)
import Panblack.Normalize
import Panblack.Raw
import Panblack.Target.Html (htmlCheck)
import Panblack.Target.Registry (targetByName)
import System.Directory (canonicalizePath, createDirectoryIfMissing, createDirectoryLink, createFileLink, findExecutable, getTemporaryDirectory, removePathForcibly)
import System.Environment (setEnv)
import System.Exit (exitFailure)
import System.Info (os)
import System.FilePath (makeRelative, normalise, (</>))
import System.Process (callProcess)
import Text.Pandoc.Options (WrapOption (..), WriterOptions (..), def)
import Text.Pandoc.Readers.Markdown (readMarkdown)
import Text.Pandoc.Writers.Markdown (writeMarkdown)

main :: IO ()
main = do
  failures <- newIORef (0 :: Int)
  let check name ok = unless ok $ do
        putStrLn ("FAIL: " <> name)
        modifyIORef failures (+ 1)
      base = either (error . show) id (markdownProfile "markdown" "markdown" def def)
      md = base {profileChecks = [sourceCheck base, htmlCheck]}
      markdown = Profile (readMarkdown def) (writeMarkdown def) []
      withChecks p cs = p {profileChecks = cs}
      constCheck = Check "const" (const (pure ""))
      dropping = markdown {profileWrite = const (pure "")}
      drifting = markdown {profileWrite = fmap (<> " x") . writeMarkdown def}

  check "formatted input is unchanged" $
    textOf (format md "# Title\n\nSome *text*.\n") == Just "# Title\n\nSome *text*.\n"
  check "style is normalized, AST-equal" $
    format md "Title\n=====\n\n_a_\n" `eq` Right (Formatted "# Title\n\n*a*\n" AstEqual)
  check "title block becomes YAML, as with the pandoc CLI" $
    textOf (format md "% T\n\nx\n") == Just "---\ntitle: T\n---\n\nx\n"
  check "writer that drops content fails the html check" $
    failedChecks (format (withChecks dropping [htmlCheck]) "a\n") == ["html"]
  check "no checks accepts anything, as in 0.x" $
    format dropping "a\n" `eq` Right (Formatted "" (ChecksPassed []))
  check "AST change with passing checks is accepted" $
    format (withChecks markdown {profileWrite = const (pure "b\n")} [constCheck]) "a\n"
      `eq` Right (Formatted "b\n" (ChecksPassed ["const"]))
  check "drifting writer fails the source check" $
    failedChecks (format (withChecks drifting [sourceCheck drifting]) "a\n") == ["source"]

  -- Normalizations: each case is rejected without it and accepted with it
  -- (settings as in the recommended defaults).
  let preserve = def {writerWrapText = WrapPreserve}
      recommended ns =
        let p =
              normalizing ns . either (error . show) id $
                markdownProfile "markdown-simple_tables-multiline_tables" "markdown-simple_tables-multiline_tables" def preserve
         in p {profileChecks = [sourceCheck p, htmlCheck]}
      normalized n src out = do
        check (T.unpack (normalizationName n) <> ": rejected without") $
          not (null (failedChecks (format (recommended []) src)))
        check (T.unpack (normalizationName n) <> ": accepted with") $
          textOf (format (recommended [n]) src) == Just out
      wrappedCell = "+------+-------------+\n| Name | Description |\n+======+=============+\n| a    | wrapped     |\n|      | text        |\n+------+-------------+\n"
  normalized CodeBlockBlankLines "```\ncode\n\n```\n" "    code\n"
  normalized DivBareText "<div>text</div>\n" "::: {}\ntext\n:::\n"
  normalized EmptyComments "- a\n\n```\ncode\n```\n" "- a\n\n<!-- -->\n\n    code\n"
  check "table-widths: grid table becomes pipe table" $
    textOf (format (recommended [TableWidths]) "+---+---+\n| a | b |\n+===+===+\n| x | y |\n+---+---+\n")
      == Just "| a   | b   |\n|-----|-----|\n| x   | y   |\n"
  check "table-cell-breaks: wrapped cell rejected with widths reset alone" $
    failedChecks (format (recommended [TableWidths]) wrappedCell) == ["source", "html"]
  check "table-cell-breaks: accepted with both" $
    textOf (format (recommended [TableWidths, TableCellBreaks]) wrappedCell)
      == Just "| Name | Description  |\n|------|--------------|\n| a    | wrapped text |\n"
  check "normalization names round-trip" $
    all (\x -> normalizationByName (normalizationName x) == Just x) [minBound .. maxBound]

  -- Raw content (Panblack.Raw), with the recommended markdown settings and
  -- the examples of docs/guide/markdown.md, "Raw content".
  let recommendedFrom = "markdown-simple_tables-multiline_tables-smart-latex_macros"
      target = either (error . show) id . targetByName
      rawProfileFor flavour to syntax =
        let to' = rawWriterSpec syntax flavour to
            p0 = either (error . show) id (markdownProfile flavour to' def preserve)
            p = either (error . show) id (rawWriting syntax flavour to' (normalizing [minBound .. maxBound] p0))
         in p {profileChecks = sourceCheck p : map target ["html", "latex"]}
      rawProfile = rawProfileFor recommendedFrom recommendedFrom
      typed = "Press <kbd>Ctrl</kbd> to cite \\cite{knuth}.\n\nInline `#emph[x]`{=typst} here.\n"
      -- A right-aligned signature, which needs its own markup in html and latex.
      perFormat =
        "Left.\n\n```{=html}\n<div style=\"text-align: right\">\n```\n\n```{=latex}\n\\begin{flushright}\n```\n\n\
        \Signed.\n\n```{=latex}\n\\end{flushright}\n```\n\n```{=html}\n</div>\n```\n\n\
        \In `<span style=\"float: right\">`{=html}`\\hfill{}`{=latex}line`</span>`{=html}.\n"
      texOnly = "```{=latex}\n\\begin{flushright}\n```\n\nSigned.\n\n```{=latex}\n\\end{flushright}\n```\n"
  check "raw native: typed html and tex kept, typst kept" $
    textOf (format (rawProfile RawNative) typed) == Just typed
  check "raw: -raw_attribute in to changes nothing" $
    and [ textOf (format (rawProfileFor recommendedFrom (recommendedFrom <> "-raw_attribute") r) x) == textOf (format (rawProfile r) x)
        | r <- [RawNative, RawAttribute, RawAuto], x <- [typed, perFormat, typed <> "\n" <> perFormat] ]
  check "raw native: commonmark_x keeps typed html inline even with raw_attribute in to" $
    textOf (format (rawProfileFor "commonmark_x-smart" "commonmark_x-smart" RawNative) "Press <kbd>Ctrl</kbd>.\n")
      == Just "Press <kbd>Ctrl</kbd>.\n"
  check "raw native: unbalanced tex environments kept in the attribute form" $
    textOf (format (rawProfile RawNative) texOnly) == Just texOnly
  -- The html fragment is written natively and reads back as a div, which
  -- the latex shows (upstream issue 10).
  check "raw native: html selected per format is rejected" $
    failedChecks (format (rawProfile RawNative) perFormat) == ["source", "latex"]
  check "raw attribute: html selected per format is kept as typed" $
    textOf (format (rawProfile RawAttribute) perFormat) == Just perFormat
  check "raw attribute: typed html and tex are rewritten" $
    textOf (format (rawProfile RawAttribute) typed)
      == Just "Press `<kbd>`{=html}Ctrl`</kbd>`{=html} to cite `\\cite{knuth}`{=tex}.\n\nInline `#emph[x]`{=typst} here.\n"
  check "raw auto: both styles in one file are kept as typed" $
    textOf (format (rawProfile RawAuto) (typed <> "\n" <> perFormat)) == Just (typed <> "\n" <> perFormat)
  let manyFragments = T.intercalate "\n" ["```{=html}\n<div class=\"note\">\n```\n\nText.\n\n```{=html}\n</div>\n```\n" | _ <- [1 .. 50 :: Int]]
  check "raw auto: many fragments are kept" $
    textOf (format (rawProfile RawAuto) manyFragments) == Just manyFragments
  check "raw native: commonmark_x writes html selected per format natively, and accepts it" $
    either (const False) (const True) (format (rawProfileFor "commonmark_x-smart" "commonmark_x-smart" RawNative) perFormat)
  check "raw: gfm has no attribute form, so nothing changes" $
    let p0 = either (error . show) id (markdownProfile "gfm" "gfm" def def)
        p = either (error . show) id (rawWriting RawAttribute "gfm" "gfm" p0)
     in textOf (format p "a <kbd>b</kbd>\n") == Just "a <kbd>b</kbd>\n"
  check "raw syntax names round-trip" $
    all (\x -> rawSyntaxByName (rawSyntaxName x) == Just x) [minBound .. maxBound]

  -- Config
  let parsed = parseConfig ".panblack.yaml"
  check "config: defaults as 0.x, with every normalization" $
    fmap (map (\p -> (pcExts p, pcCheck p, pcNormalize p))) (parsed "- paths: [a]\n")
      == Right [(["md", "markdown"], ["source"], [minBound .. maxBound])]
  check "config: normalize: [] turns them off" $
    fmap (map pcNormalize) (parsed "- paths: [a]\n  normalize: []\n") == Right [[]]
  check "config: normalize and pandoc keys" $
    fmap (map (\p -> (pcNormalize p, KM.size (pcPandoc p)))) (parsed "- paths: [a]\n  normalize: [table-widths]\n  pandoc: {wrap: preserve, columns: 80}\n")
      == Right [([TableWidths], 2)]
  check "config: unknown profile key" $ isLeft (parsed "- paths: [a]\n  normalise: []\n")
  check "config: YAML errors give the file and line, as pandoc's" $
    either (".panblack.yaml:2:" `T.isPrefixOf`) (const False) (parsed "- paths: [a]\n  paths: [b]\n")
  check "config: rejected pandoc key" $ isLeft (parsed "- paths: [a]\n  pandoc: {filters: [x.lua]}\n")
  check "config: unknown normalization" $ isLeft (parsed "- paths: [a]\n  normalize: [tables]\n")
  check "config: raw defaults to native" $ fmap (map pcRaw) (parsed "- paths: [a]\n") == Right [RawNative]
  check "config: raw: auto" $ fmap (map pcRaw) (parsed "- paths: [a]\n  raw: auto\n") == Right [RawAuto]
  check "config: unknown raw syntax" $ isLeft (parsed "- paths: [a]\n  raw: fenced\n")
  check "config: not a list" $ isLeft (parsed "paths: [a]\n")
  check "config: ipynb and hooks" $
    fmap (map (\p -> (pcCellFormat p, pcHooks p))) (parsed "- paths: [a]\n  ipynb: {cell-format: gfm}\n  hooks: [[jupytext, --sync, '{path}']]\n")
      == Right [("gfm", [["jupytext", "--sync", "{path}"]])]
  check "config: ipynb defaults" $
    fmap (map (\p -> (pcCellFormat p, pcHooks p))) (parsed "- paths: [a]\n") == Right [("gfm-tex_math_gfm", [])]
  check "config: unknown ipynb key" $ isLeft (parsed "- paths: [a]\n  ipynb: {format: gfm}\n")
  check "config: drop-jupytext-encoding is gone" $ isLeft (parsed "- paths: [a]\n  ipynb: {drop-jupytext-encoding: true}\n")
  check "config: empty hook" $ isLeft (parsed "- paths: [a]\n  hooks: [[]]\n")
  check "starter config parses" $
    fmap (map pcNormalize) (parsed (encodeUtf8' starterConfig)) == Right [[minBound .. maxBound]]

  -- Excludes
  let ex = either error id . traverse compileExclude
  check "exclude: name at any depth" $ excluded (ex ["node_modules"]) True ["a", "node_modules"]
  check "exclude: trailing slash is directories only" $
    not (excluded (ex ["build/"]) False ["build"]) && excluded (ex ["build/"]) True ["a", "build"]
  check "exclude: slash anchors at the root" $
    excluded (ex ["docs/*.md"]) False ["docs", "x.md"] && not (excluded (ex ["docs/*.md"]) False ["a", "docs", "x.md"])
  check "exclude: a leading slash anchors at the root" $
    excluded (ex ["/build/"]) True ["build"] && not (excluded (ex ["/build/"]) True ["a", "build"])
  check "exclude: glob on names" $ excluded (ex ["*.draft.md"]) False ["a", "x.draft.md"]
  check "exclude: a wildcard matches a leading dot" $ excluded (ex ["*checkpoints/"]) True ["a", ".ipynb_checkpoints"]
  check "relativeTo" $
    relativeTo "/a/b" "/a/c/d" == normalise "../c/d" && relativeTo "/a" "/a/b" == "b" && relativeTo "/a" "/a" == "."

  -- Diff
  check "diff: equal is empty" $ unifiedDiff "a" "b" "x\n" "x\n" == ""
  check "diff: unified" $
    unifiedDiff "a" "b" "1\n2\n3\n" "1\nX\n3\n" == "--- a\n+++ b\n@@ -1,3 +1,3 @@\n 1\n-2\n+X\n 3\n"
  check "diff: a missing final newline" $
    unifiedDiff "a" "b" "x" "x\n" == "--- a\n+++ b\n@@ -1 +1 @@\n-x\n\\ No newline at end of file\n+x\n"

  -- Notebooks
  let nbProfile = let p = either (error . show) id (markdownProfile "gfm-tex_math_gfm" "gfm-tex_math_gfm" def def) in p {profileChecks = [sourceCheck p, htmlCheck]}
      formatNb whole bs = formatNotebook (NotebookOptions whole) nbProfile (either (error . T.unpack) id (readNotebook bs))
      fmtNb bs = either (Left . failWhere) (Right . resultBytes) (formatNb True bs)
      nb cells meta = "{\n \"cells\": [" <> B.intercalate "," cells <> "\n ],\n \"metadata\": " <> meta <> ",\n \"nbformat\": 4,\n \"nbformat_minor\": 5\n}\n"
      mdCell src = "\n  {\n   \"cell_type\": \"markdown\",\n   \"metadata\": {},\n   \"source\": " <> src <> "\n  }"
      code = "\n  {\n   \"cell_type\": \"code\",\n   \"execution_count\": 1.50,\n   \"metadata\": {},\n   \"outputs\": [],\n   \"source\": [\n    \"x  =  _a_\"\n   ]\n  }"
  check "notebook: a list keeps its layout, other bytes are kept" $
    fmtNb (nb [mdCell "[\n    \"Title\\n\",\n    \"=====\\n\",\n    \"\\n\",\n    \"_a_\"\n   ]", code] "{\"x\": 3}")
      == Right (nb [mdCell "[\n    \"# Title\\n\",\n    \"\\n\",\n    \"*a*\"\n   ]", code] "{\"x\": 3}")
  check "notebook: a string stays a string, with its final newline" $
    fmtNb (nb [mdCell "\"_a_\\n\\n* b\\n\""] "{}") == Right (nb [mdCell "\"*a*\\n\\n- b\\n\""] "{}")
  check "notebook: formatted cells are unchanged" $
    let x = nb [mdCell (TE.encodeUtf8 "[\"# T\\n\", \"\\n\", \"é \\\"q\\\"\"]"), code] "{}" in fmtNb x == Right x
  check "notebook: non-ASCII written as the file does" $
    fmtNb (nb [mdCell "\"_\\u00e9_\""] "{}") == Right (nb [mdCell "\"*\\u00e9*\""] "{}")
      && fmtNb (nb [mdCell (TE.encodeUtf8 "\"_é_\"")] "{}") == Right (nb [mdCell (TE.encodeUtf8 "\"*é*\"")] "{}")
  check "notebook: a reference defined in another cell fails the whole-notebook check" $
    fmtNb (nb [mdCell "\"[a]\"", mdCell "\"[a]: http://x\""] "{}") == Left "all markdown cells"
  check "notebook: cells are independent without the whole-notebook check" $
    fmap resultBytes (either (Left . failWhere) Right (formatNb False (nb [mdCell "\"[a]\"", mdCell "\"[a]: http://x\""] "{}")))
      -- The definition is unused in its own cell, so the writer drops it.
      == Right (nb [mdCell "\"\\\\[a\\\\]\"", mdCell "\"\""] "{}")
  -- The gfm writer doesn't escape the @)@ in the URL (upstream issue 6).
  let rejectedCell = mdCell "\"[link](/hithere\\\\))\""
  check "notebook: a rejected cell is kept, the others formatted" $
    case formatNb True (nb [mdCell "\"_a_\"", code, rejectedCell] "{}") of
      Right r -> resultBytes r == nb [mdCell "\"*a*\"", code, rejectedCell] "{}" && map failWhere (resultKept r) == ["cell 3"]
      Left _ -> False
  check "notebook: not JSON" $ isLeft (readNotebook "{\"cells\": [}")

  -- Pairs, as jupytext's paired_paths resolves them
  let paired f formats = pairedPaths f (KM.fromList [("jupytext", A.object [("formats", A.String formats)]), ("language_info", A.object [("file_extension", ".py")])])
  check "pairs: extension" $ paired "/a/b/nb.ipynb" "ipynb,md" == map normalise ["/a/b/nb.md"]
  check "pairs: format name and suffix" $
    paired "/a/b/nb.ipynb" "ipynb,py:percent" == map normalise ["/a/b/nb.py"] && paired "/a/b/nb.ipynb" "ipynb,.pct.py:percent" == map normalise ["/a/b/nb.pct.py"]
  check "pairs: directory prefix" $ paired "/a/notebooks/nb.ipynb" "notebooks//ipynb,scripts//py:percent" == map normalise ["/a/scripts/nb.py"]
  check "pairs: file name prefix" $ paired "/a/b/nb.ipynb" "ipynb,md/md" == map normalise ["/a/b/mdnb.md"]
  check "pairs: common names and auto" $ paired "/a/b/nb.ipynb" "notebook,markdown,auto:light" == map normalise ["/a/b/nb.md", "/a/b/nb.py"]
  check "pairs: prefix roots are not resolved" $ null (paired "/a/notebooks/x/nb.ipynb" "notebooks///ipynb,scripts///py:percent")
  check "pairs: inconsistent path" $ null (paired "/a/b/nb.ipynb" "notebooks//ipynb,scripts//py")
  check "pairs: unpaired" $ null (pairedPaths "/a/nb.ipynb" KM.empty)
  let withFormats f = KM.fromList [("jupytext", A.object [("formats", A.String f)])]
  check "pairs: with markdown" $
    pairedWithMarkdown (withFormats "ipynb,md") && pairedWithMarkdown (withFormats "notebooks///ipynb,md///md:myst")
      && not (pairedWithMarkdown (withFormats "ipynb,py:percent")) && not (pairedWithMarkdown KM.empty)

  tmp <- getTemporaryDirectory
  setEnv "XDG_CACHE_HOME" (tmp </> "panblack-spec-cache")

  -- A link in a listing isn't followed: files are written in place, and a
  -- repository's link can point anywhere. One given as a path is.
  unless isWindows $ do
    let area = tmp </> "panblack-spec-links"
    removePathForcibly area
    mapM_ (createDirectoryIfMissing True . (area </>)) ["repo/sub", "elsewhere"]
    top <- canonicalizePath area
    let repo = top </> "repo"
        found paths = fmap (map (makeRelative top)) <$> discover repo paths ["md"] []
    mapM_ (\f -> B.writeFile (top </> f) "_a_\n") ["repo/a.md", "repo/sub/b.md", "elsewhere/c.md"]
    createFileLink (top </> "elsewhere/c.md") (repo </> "link.md")
    createFileLink (repo </> "a.md") (repo </> "sub/again.md")
    createDirectoryLink (top </> "elsewhere") (repo </> "linked")
    let listed = Right ["repo/a.md", "repo/sub/b.md"]
    found ["."] >>= check "discover: links are skipped when walking" . (== listed)
    found ["link.md"] >>= check "discover: a link given as a path is followed" . (== Right ["elsewhere/c.md"])
    git <- findExecutable "git"
    unless (null git) $ do
      callProcess "git" ["-C", repo, "init", "-q"]
      found ["."] >>= check "discover: links git lists are skipped, untracked" . (== listed)
      callProcess "git" ["-C", repo, "add", "."]
      found ["."] >>= check "discover: links git lists are skipped, tracked" . (== listed)
      -- a directory that became a link after its files were tracked
      removePathForcibly (repo </> "sub")
      createDirectoryLink (top </> "elsewhere") (repo </> "sub")
      B.writeFile (top </> "elsewhere/b.md") "_a_\n"
      found ["."] >>= check "discover: a tracked file now below a link is skipped" . (== Right ["repo/a.md"])
    removePathForcibly area

  let key = cacheKey "spec"
  c0 <- loadCache key
  saveCache c0 [("/a.md", Record (digest "a")), ("/b.md", Record (digest "b"))]
  c1 <- loadCache key
  check "cache: recorded digests hit" $ isCached c1 "/a.md" "a" && isCached c1 "/b.md" "b"
  check "cache: other content misses" $ not (isCached c1 "/a.md" "a2") && not (isCached c1 "/c.md" "c")
  saveCache c1 [("/a.md", Forget), ("/b.md", Keep)]
  c2 <- loadCache key
  check "cache: forget and keep" $ not (isCached c2 "/a.md" "a") && isCached c2 "/b.md" "b"
  check "cache: off" $ not (isCached noCache "/b.md" "b")
  saveCache c2 [("/b.md", Forget)]

  n <- readIORef failures
  if n == 0 then putStrLn "all passed" else exitFailure
 where
  isWindows = os == "mingw32"
  eq :: Either GuardFailure Formatted -> Either GuardFailure Formatted -> Bool
  eq (Right a) (Right b) = a == b
  eq _ _ = False
  textOf = either (const Nothing) (Just . formattedText)
  encodeUtf8' = TE.encodeUtf8
  failedChecks = \case
    Left (ChecksFailed _ _ ds) -> map diffCheck ds
    _ -> []
