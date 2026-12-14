import AspectWeaver.Aspect

/-!
# Weave as a program transformation

`weave` validates the precedence, then rewrites the input program bottom-up. The
occurrences and their layers are computed on the input only, so code inserted by the
weave is never selected again. Occurrences without layers and without control-flow
entries keep their code.

For the occurrence `o` with layers `l_0 .. l_{k-1}` (outermost first):

* every Advice becomes a helper function `aux o.pos j role` whose body is the
  generator's code, so Advice code runs with fresh locals, as in the reference
  semantics;
* framed calls and executions use continuation helpers `K_j = aux o.pos j cont` with
  the arguments as parameters: `K_j` tests the guard of `l_j`, runs the layer code
  (`layerCode`) around `K_{j+1}` (or around the Around helper, whose `proceed` calls
  `K_{j+1}`), or skips to `K_{j+1}`; `K_k` is the target;
* a framed call binds its woven operands to temporaries in the caller's scope, sets
  an entered flag, wraps the control-flow counters (`cfWrap`) around `K_0`, and lets
  the exit Advice of unconditioned layers observe name and operand failures (`umWrap`);
* an unframed call nests the layer code around the native call in place;
* an execution replaces the body by `cfWrap (K_0 params)` and moves the woven body to
  the helper `aux o.pos 0 body`.
-/

namespace AspectWeaver

structure WEnv where
  cfg : Config
  ord : List Nat
  os : List Occ
  resolve : FName → LookupSite → NameResolution

def weaveEnv (cfg : Config) (p : Prog) (ord : List Nat) : WEnv :=
  ⟨cfg, ord, occs p, fun f site => p.resolve f site⟩

def WEnv.layers (W : WEnv) (o : Occ) : List Layer := layersAt W.cfg W.ord W.os o

def WEnv.entries (W : WEnv) (o : Occ) : List Nat := entryIds W.cfg W.os o

def kName (o : Occ) (j : Nat) : FName := .aux o.pos j .cont

def advCall (o : Occ) (j : Nat) (r : Role) (g : Gen) (lead args : List Expr) : Expr :=
  .call (.aux o.pos j r) (lead ++ if g.withArgs then args else [])

def advDef (o : Occ) (j : Nat) (r : Role) (g : Gen) (lead : List Name) : FunDef :=
  ⟨.aux o.pos j r, lead ++ (if g.withArgs then argNames o.argc else []), g.code o⟩

mutual
/-- Replace `proceed` by calls of the continuation `k`. -/
def substProceed (k : FName) (argc : Nat) : Expr → Expr
  | .lit v => .lit v
  | .var x => .var x
  | .assign x e => .assign x (substProceed k argc e)
  | .letIn x e b => .letIn x (substProceed k argc e) (substProceed k argc b)
  | .seq a b => .seq (substProceed k argc a) (substProceed k argc b)
  | .ite c t f => .ite (substProceed k argc c) (substProceed k argc t) (substProceed k argc f)
  | .intrinsic op es => .intrinsic op (substProceedL k argc es)
  | .call f es site => .call f (substProceedL k argc es) site
  | .ret e => .ret (substProceed k argc e)
  | .throw e => .throw (substProceed k argc e)
  | .tryCatch b x h => .tryCatch (substProceed k argc b) x (substProceed k argc h)
  | .tryFinally b f => .tryFinally (substProceed k argc b) (substProceed k argc f)
  | .emit e => .emit (substProceed k argc e)
  | .proceed none => .call k (argVars argc)
  | .proceed (some es) => .call k (substProceedL k argc es)
  | .cfEnter id => .cfEnter id
  | .cfExit id => .cfExit id
  | .cfDepth id => .cfDepth id

def substProceedL (k : FName) (argc : Nat) : List Expr → List Expr
  | [] => []
  | e :: es => substProceed k argc e :: substProceedL k argc es
end

/-- The helpers of the Advice of layer `j`. -/
def layerDefs (o : Occ) (j : Nat) (adv : Advice) : List FunDef :=
  (adv.before.map (advDef o j .before · [])).toList ++
  (adv.around.map fun g =>
    (⟨.aux o.pos j .around, argNames o.argc,
      substProceed (kName o (j + 1)) o.argc (g.code o)⟩ : FunDef)).toList ++
  (adv.afterReturning.map (advDef o j .afterReturning · [.result])).toList ++
  (adv.afterThrowing.map (advDef o j .afterThrowing · [.exn])).toList ++
  (adv.after.map (advDef o j .after · [])).toList

/-- Before, `inner`, AfterReturning, monitored by AfterThrowing (catch and rethrow)
and After (finally). -/
def layerCode (o : Occ) (j : Nat) (adv : Advice) (args : List Expr) (inner : Expr) : Expr :=
  let r := Name.gen o.pos 0 j
  let e := Name.gen o.pos 1 j
  let core := match adv.afterReturning with
    | some g => .letIn r inner (.seq (advCall o j .afterReturning g [.var r] args) (.var r))
    | none => inner
  let body := match adv.before with
    | some g => .seq (advCall o j .before g [] args) core
    | none => core
  let mon := match adv.afterThrowing with
    | some g =>
      .tryCatch body e (.seq (advCall o j .afterThrowing g [.var e] args) (.throw (.var e)))
    | none => body
  match adv.after with
  | some g => .tryFinally mon (advCall o j .after g [] args)
  | none => mon

/-- The runtime guard as short-circuit code. `ids` are the entries at `o`: a
`CFlowBelow` whose own entry is `o` needs a count of two. -/
def guardCode (ids : List Nat) : Guard → List Expr → Expr
  | .tt, _ => .lit (.bool true)
  | .ff, _ => .lit (.bool false)
  | .and g h, xs => .ite (guardCode ids g xs) (guardCode ids h xs) (.lit (.bool false))
  | .or g h, xs => .ite (guardCode ids g xs) (.lit (.bool true)) (guardCode ids h xs)
  | .atom (.cflow id _), _ => .intrinsic .le [.lit (.int 1), .cfDepth id]
  | .atom (.cflowBelow id _), _ =>
    .intrinsic .le [.lit (.int (if ids.contains id then 2 else 1)), .cfDepth id]
  | .atom (.args pats rest), xs => .intrinsic (.matchArgs pats rest) xs
  | .atom (.test pred), xs => .ite (.call (.user pred) xs) (.lit (.bool true)) (.lit (.bool false))

/-- Continuation helpers `K_j .. K_k`. -/
def kDefs (o : Occ) (ids : List Nat) (target : Expr) : Nat → List Layer → List FunDef
  | j, [] => [⟨kName o j, argNames o.argc, target⟩]
  | j, l :: ls =>
    let xs := argVars o.argc
    let inner := match l.adv.around with
      | some _ => .call (.aux o.pos j .around) xs
      | none => .call (kName o (j + 1)) xs
    let body := .ite (guardCode ids l.guard xs) (layerCode o j l.adv xs inner)
      (.call (kName o (j + 1)) xs)
    ⟨kName o j, argNames o.argc, body⟩ :: layerDefs o j l.adv ++ kDefs o ids target (j + 1) ls

/-- Enter the control-flow counters of `ids` around `c` and restore them on every exit. -/
def cfWrap (ids : List Nat) (c : Expr) : Expr :=
  if ids.isEmpty then c
  else seqAll (ids.map .cfEnter) (.tryFinally c (seqAll (ids.reverse.map .cfExit) (.lit .unit)))

/-- Exit Advice of unconditioned layers for operand failures, inner first; they act
only while `flag` (entered) is false. -/
def umWrap (o : Occ) (flag : Name) : List (Nat × Layer) → Expr → Expr
  | [], b => b
  | (j, l) :: rest, b =>
    let units := List.replicate o.argc (Expr.lit .unit)
    let e := Name.gen o.pos 4 j
    let b1 := match l.adv.afterThrowing with
      | some g => .tryCatch b e
          (.seq (.ite (.var flag) (.lit .unit) (advCall o j .afterThrowing g [.var e] units))
            (.throw (.var e)))
      | none => b
    let b2 := match l.adv.after with
      | some g => .tryFinally b1 (.ite (.var flag) (.lit .unit) (advCall o j .after g [] units))
      | none => b1
    umWrap o flag rest b2

def letsAll : List Name → List Expr → Expr → Expr
  | x :: xs, e :: es, b => .letIn x e (letsAll xs es b)
  | _, _, b => b

/-- Unframed call: the layer code nested around the native call. -/
def unframedCode (o : Occ) (f : NamedCall) (es : List Expr) : Nat → List Layer → Expr
  | _, [] => .call (.user f.name) es f.site
  | j, l :: ls => layerCode o j l.adv [] (unframedCode o f es (j + 1) ls)

def unframedDefs (o : Occ) : Nat → List Layer → List FunDef
  | _, [] => []
  | j, l :: ls => layerDefs o j l.adv ++ unframedDefs o (j + 1) ls

/-- Code and helpers for the call occurrence `o` of `f` with woven operands `es`. -/
def callCode (W : WEnv) (o : Occ) (f : NamedCall) (es : List Expr) : Expr × List FunDef :=
  let L := W.layers o
  let ids := W.entries o
  if L.isEmpty && ids.isEmpty then (.call (.user f.name) es f.site, [])
  else if framed L ids then
    let flag := Name.gen o.pos 3 0
    let operands := (W.resolve (.user f.name) f.site).frameArgs es
    let ts := (List.range operands.length).map (Name.gen o.pos 2)
    let core := cfWrap ids (.call (kName o 0) (ts.map .var))
    let entered := letsAll ts operands (.seq (.assign flag (.lit (.bool true))) core)
    let ums := ((indexed L 0).filter (fun jl => jl.2.guard.isTT)).reverse
    (.letIn flag (.lit (.bool false)) (umWrap o flag ums entered),
     kDefs o ids (.call (.user f) (argVars o.argc)) 0 L)
  else (unframedCode o f es 0 L, unframedDefs o 0 L)

mutual
def wE (W : WEnv) (π : Pos) : Expr → Expr × List FunDef
  | .lit v => (.lit v, [])
  | .var x => (.var x, [])
  | .assign x e =>
    let r := wE W (π ++ [0]) e
    (.assign x r.1, r.2)
  | .letIn x e b =>
    let r := wE W (π ++ [0]) e
    let s := wE W (π ++ [1]) b
    (.letIn x r.1 s.1, r.2 ++ s.2)
  | .seq a b =>
    let r := wE W (π ++ [0]) a
    let s := wE W (π ++ [1]) b
    (.seq r.1 s.1, r.2 ++ s.2)
  | .ite c t f =>
    let r := wE W (π ++ [0]) c
    let s := wE W (π ++ [1]) t
    let u := wE W (π ++ [2]) f
    (.ite r.1 s.1 u.1, r.2 ++ s.2 ++ u.2)
  | .intrinsic op es =>
    let r := wL W π 0 es
    (.intrinsic op r.1, r.2)
  | .call f es site =>
    let r := wL W π 0 es
    match f with
    | .user s =>
      let c := callCode W ⟨.call, π, s, es.length⟩ ⟨s, site⟩ r.1
      (c.1, r.2 ++ c.2)
    | .aux .. => (.call f r.1 site, r.2)
  | .ret e =>
    let r := wE W (π ++ [0]) e
    (.ret r.1, r.2)
  | .throw e =>
    let r := wE W (π ++ [0]) e
    (.throw r.1, r.2)
  | .tryCatch b x h =>
    let r := wE W (π ++ [0]) b
    let s := wE W (π ++ [1]) h
    (.tryCatch r.1 x s.1, r.2 ++ s.2)
  | .tryFinally b f =>
    let r := wE W (π ++ [0]) b
    let s := wE W (π ++ [1]) f
    (.tryFinally r.1 s.1, r.2 ++ s.2)
  | .emit e =>
    let r := wE W (π ++ [0]) e
    (.emit r.1, r.2)
  | .proceed none => (.proceed none, [])
  | .proceed (some es) =>
    let r := wL W π 0 es
    (.proceed (some r.1), r.2)
  | .cfEnter id => (.cfEnter id, [])
  | .cfExit id => (.cfExit id, [])
  | .cfDepth id => (.cfDepth id, [])

def wL (W : WEnv) (π : Pos) : Nat → List Expr → List Expr × List FunDef
  | _, [] => ([], [])
  | i, e :: es =>
    let r := wE W (π ++ [i]) e
    let s := wL W π (i + 1) es
    (r.1 :: s.1, r.2 ++ s.2)
end

/-- Weave the function at index `i`: its body, and its execution occurrence. -/
def wFun (W : WEnv) (i : Nat) (d : FunDef) : FunDef × List FunDef :=
  match d.name with
  | .user s =>
    let r := wE W [0, i, 0] d.body
    let o : Occ := ⟨.exec, [0, i], s, d.params.length⟩
    let L := W.layers o
    let ids := W.entries o
    if L.isEmpty && ids.isEmpty then (⟨d.name, d.params, r.1⟩, r.2)
    else
      (⟨d.name, d.params, cfWrap ids (.call (kName o 0) (d.params.map .var))⟩,
       r.2 ++ kDefs o ids (.call (.aux o.pos 0 .body) (argVars o.argc)) 0 L ++
         [⟨.aux o.pos 0 .body, d.params, r.1⟩])
  | .aux .. => (d, [])

def wFuns (W : WEnv) : Nat → List FunDef → List FunDef × List FunDef
  | _, [] => ([], [])
  | i, d :: ds =>
    let r := wFun W i d
    let s := wFuns W (i + 1) ds
    (r.1 :: s.1, r.2 ++ s.2)

/-- The woven program: the program functions first, then the helpers. -/
def weave (cfg : Config) (p : Prog) : Except PrecError Prog :=
  match cfg.order with
  | .error e => .error e
  | .ok ord =>
    let W := weaveEnv cfg p ord
    let fs := wFuns W 0 p.funs
    let m := wE W [1] p.main
    .ok { p with funs := fs.1 ++ fs.2 ++ m.2, main := m.1 }

/-- Run the woven program from the given globals; `none` when out of fuel or when
the precedence is invalid. -/
def wovenRunFrom (cfg : Config) (p : Prog) (g : Name → Option Val) (n : Nat) : Option Obs :=
  match weave cfg p with
  | .ok q => baseRunFrom q g n
  | .error _ => none

def wovenRun (cfg : Config) (p : Prog) (n : Nat) : Option Obs :=
  wovenRunFrom cfg p (fun _ => none) n

end AspectWeaver
