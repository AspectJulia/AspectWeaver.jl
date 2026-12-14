/-!
Trust-rule check. Scans `AspectWeaver.lean` and `AspectWeaver/**/*.lean`
(relative to the current directory) and exits with status 1 when a source
uses `sorry`, `admit`, `axiom`, `native_decide`, `unsafe` or `implemented_by`.
Comments, string literals (ordinary and raw) and character literals are ignored.
With file arguments it scans those files instead; `--fixtures DIR` runs the
fixtures of `DIR` against `DIR/manifest.txt`.
-/

def forbidden : List String :=
  ["sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by"]

def isIdChar (c : Char) : Bool :=
  c.isAlphanum || c == '_' || c == '\'' || c == '!' || c == '?' || c == '.'

/-- Characters that can continue an identifier, so that a following `'` is a trailing
apostrophe (`h'`, `x''`) and not the start of a character literal. Covers ASCII and the
Greek, letter-like and subscript ranges Lean allows in identifiers. -/
def isIdPart (c : Char) : Bool :=
  let n := c.toNat
  c.isAlphanum || c == '_' || c == '\'' || c == '!' || c == '?' ||
  (0x370 ≤ n && n < 0x400) || (0x1f00 ≤ n && n < 0x2000) ||
  (0x2100 ≤ n && n < 0x2150) || (0x2080 ≤ n && n < 0x209d) ||
  (0x1d62 ≤ n && n < 0x1d6b) || (0x1d49c ≤ n && n < 0x1d5a0)

def isHexDigit (c : Char) : Bool :=
  c.isDigit || ('a' ≤ c && c ≤ 'f') || ('A' ≤ c && c ≤ 'F')

/-- The text after an opening `'` when it starts a character literal: the number of
characters consumed (closing `'` included) and the rest. Accepts `'c'`, `'\c'`,
`'\xHH'` and `'\uHHHH'`. -/
def charLitRest (cs : List Char) : Option (Nat × List Char) :=
  match cs with
  | '\\' :: 'x' :: a :: b :: '\'' :: r =>
    if isHexDigit a && isHexDigit b then some (5, r) else none
  | '\\' :: 'u' :: a :: b :: c :: d :: '\'' :: r =>
    if isHexDigit a && isHexDigit b && isHexDigit c && isHexDigit d then some (7, r)
    else none
  | '\\' :: e :: '\'' :: r => if e == '\n' then none else some (3, r)
  | c :: '\'' :: r => if c == '\n' || c == '\\' || c == '\'' then none else some (2, r)
  | _ => none

/-- Count the leading `#`, returning the count and the rest. -/
def countHashes : List Char → Nat → Nat × List Char
  | '#' :: r, n => countHashes r (n + 1)
  | r, n => (n, r)

/-- Skip a raw string body after its opening `"`. It ends at a `"` followed by `n` `#`.
Line breaks are kept; the rest becomes spaces. -/
partial def skipRaw (cs : List Char) (n : Nat) (acc : Array Char) :
    List Char × Array Char :=
  match cs with
  | [] => ([], acc)
  | '"' :: r =>
    if r.take n == List.replicate n '#' then
      (r.drop n, (List.replicate (n + 1) ' ').foldl Array.push acc)
    else skipRaw r n (acc.push ' ')
  | c :: r => skipRaw r n (acc.push (if c == '\n' then '\n' else ' '))

/-- Replace comments, string literals (ordinary and raw) and character literals by
spaces, keeping line breaks. Interpolated strings `s!"…{e}…"` are treated as ordinary
strings: the whole literal, including the embedded terms, is ignored. -/
partial def strip (cs : List Char) (depth : Nat) (inStr : Bool) (acc : Array Char) :
    Array Char :=
  match cs with
  | [] => acc
  | c :: rest =>
    if depth > 0 then
      match c, rest with
      | '-', '/' :: r => strip r (depth - 1) false (acc.push ' ' |>.push ' ')
      | '/', '-' :: r => strip r (depth + 1) false (acc.push ' ' |>.push ' ')
      | _, _ => strip rest depth false (acc.push (if c == '\n' then '\n' else ' '))
    else if inStr then
      match c, rest with
      -- an escape; a string gap (`\` and a line break) keeps its line break
      | '\\', e :: r => strip r 0 true (acc.push ' ' |>.push (if e == '\n' then '\n' else ' '))
      | '"', _ => strip rest 0 false (acc.push ' ')
      | _, _ => strip rest 0 true (acc.push (if c == '\n' then '\n' else ' '))
    else
      match c, rest with
      | '/', '-' :: r => strip r 1 false (acc.push ' ' |>.push ' ')
      | '-', '-' :: r =>
        let r' := r.dropWhile (· != '\n')
        strip r' 0 false (acc.push ' ' |>.push ' ')
      | '"', _ => strip rest 0 true (acc.push ' ')
      | 'r', _ =>
        -- raw string `r"…"` or `r#…#"…"#…#`, unless `r` ends an identifier
        let (n, r) := countHashes rest 0
        match r with
        | '"' :: body =>
          if (acc.back?.map isIdPart).getD false then strip rest 0 false (acc.push c)
          else
            -- `r`, the `#`s and the opening `"`
            let (r', acc') := skipRaw body n ((List.replicate (n + 2) ' ').foldl Array.push acc)
            strip r' 0 false acc'
        | _ => strip rest 0 false (acc.push c)
      | '\'', _ =>
        -- character literal, unless the `'` is a trailing apostrophe of an identifier
        if (acc.back?.map isIdPart).getD false then strip rest 0 false (acc.push c)
        else
          match charLitRest rest with
          | some (k, r) => strip r 0 false ((List.replicate (k + 1) ' ').foldl Array.push acc)
          | none => strip rest 0 false (acc.push c)
      | _, _ => strip rest 0 false (acc.push c)

def words (line : String) : List String :=
  ((line.split (fun c => !isIdChar c)).toList.map (·.toString)).filter (· ≠ "")

/-- Violations of a source text as (line number, offending word), in order. -/
def violations (text : String) : Array (Nat × String) := Id.run do
  let clean := String.ofList (strip text.toList 0 false #[]).toList
  let mut found : Array (Nat × String) := #[]
  let mut n := 0
  for line in clean.splitOn "\n" do
    n := n + 1
    for w in words line do
      -- also test the last component of dotted names
      let parts := w.splitOn "."
      if parts.any (fun p => forbidden.contains p) then
        found := found.push (n, w)
  return found

def checkFile (path : System.FilePath) : IO Nat := do
  let found := violations (← IO.FS.readFile path)
  for (n, w) in found do
    IO.eprintln s!"{path}:{n}: forbidden `{w}`"
  return found.size

def checkFiles (files : Array System.FilePath) : IO UInt32 := do
  let mut bad := 0
  for f in files do
    bad := bad + (← checkFile f)
  if bad == 0 then
    IO.println s!"trustcheck: ok ({files.size} files)"
    return 0
  else
    IO.eprintln s!"trustcheck: {bad} violation(s)"
    return 1

/-- Manifest entry: file name, expected violation count, expected line numbers. -/
def parseManifestLine (raw : String) : Except String (Option (String × Nat × List Nat)) :=
  let toks := ((raw.split Char.isWhitespace).toList.map (·.toString)).filter (· ≠ "")
  match toks with
  | [] => .ok none
  | t :: rest =>
    if t.startsWith "#" then .ok none
    else match rest with
      | c :: ls =>
        match c.toNat?, ls.mapM String.toNat? with
        | some k, some lns =>
          if lns.length == k then .ok (some (t, k, lns))
          else .error s!"manifest: `{t}` lists {lns.length} line(s) for count {k}"
        | _, _ => .error s!"manifest: bad number in `{raw}`"
      | [] => .error s!"manifest: no count for `{t}`"

/-- Run every fixture of `dir` against its expectation in `dir/manifest.txt`. -/
def runFixtures (dir : System.FilePath) : IO UInt32 := do
  let manifest ← IO.FS.readFile (dir / "manifest.txt")
  let mut entries : Array (String × Nat × List Nat) := #[]
  let mut bad := 0
  for raw in manifest.splitOn "\n" do
    match parseManifestLine raw with
    | .ok none => pure ()
    | .ok (some e) => entries := entries.push e
    | .error msg =>
      IO.eprintln msg
      bad := bad + 1
  for p in ← System.FilePath.readDir dir do
    if p.path.extension == some "lean" && !entries.any (·.1 == p.fileName) then
      IO.eprintln s!"fixture {p.fileName}: not listed in manifest.txt"
      bad := bad + 1
  for (name, k, lns) in entries do
    let path := dir / name
    if !(← System.FilePath.pathExists path) then
      IO.eprintln s!"fixture {name}: file missing"
      bad := bad + 1
    else
      let got := (violations (← IO.FS.readFile path)).toList.map (·.1)
      if got == lns then
        IO.println s!"fixture {name}: ok ({k} violation(s))"
      else
        IO.println s!"fixture {name}: DISAGREE expected {k} at {lns}, got {got.length} at {got}"
        bad := bad + 1
  if bad == 0 then
    IO.println s!"trustcheck fixtures: all {entries.size} agree"
    return 0
  else
    IO.eprintln s!"trustcheck fixtures: {bad} disagreement(s)"
    return 1

/-- No argument: scan the model. `--fixtures DIR`: run the fixtures of `DIR`.
Other arguments: scan the given files. -/
def main (args : List String) : IO UInt32 := do
  match args with
  | [] =>
    unless ← System.FilePath.pathExists "AspectWeaver.lean" do
      IO.eprintln "trustcheck: missing model root AspectWeaver.lean"
      return 1
    unless ← System.FilePath.isDir "AspectWeaver" do
      IO.eprintln "trustcheck: missing model directory AspectWeaver"
      return 1
    let mut files : Array System.FilePath := #["AspectWeaver.lean"]
    for p in ← System.FilePath.walkDir "AspectWeaver" do
      if p.extension == some "lean" then files := files.push p
    if files.size == 1 then
      IO.eprintln "trustcheck: no Lean sources under AspectWeaver"
      return 1
    checkFiles files
  | ["--fixtures", dir] => runFixtures dir
  | fs => checkFiles (fs.toArray.map System.FilePath.mk)
