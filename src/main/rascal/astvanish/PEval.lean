/-!
# Termination of the astvanish partial evaluator (PEval.rsc / Check.rsc), in Lean 4

This file models the core of the partial evaluator in `PEval.rsc` and the checker in
`Check.rsc`, and proves the following.

1. **The original checker is unsound for termination.** Two programs pass `checkOrig`
   (`checkOrig_progA`, `checkOrig_progB`), yet the partial evaluator diverges on them: it
   runs out of fuel for *every* fuel value (`progA_diverges`, `progB_diverges`). Both
   behave the same in the real implementation: on Rascal 0.43.0, `check` returns `{}` and
   `peval` ends in a `StackOverflowError`.

   * Program A: arguments of a call are never analysed.
     ```
     function g($x) { return foo(g($x)); }
     ```
     The case for `f(args)` matches in the `top-down-break` visits of both
     `check(Statement)` and `checkForBadRecursion`, so the visit never descends into
     `args`. The recursive call `g($x)` is therefore never seen. The same applies to the
     receiver of `.toString()` / `.src`, for example `g($x).toString()`.
   * Program B: memoising call sites plus comparing against the earliest frame only.
     ```
     function a($x) { match ($x) { case _ + _ : return b($x, $1); } }
     function b($p, $q) { return c($q, $p); }
     function c($p, $q) { return b($p, $q); }
     ```
     Coming from `a`, the first time round the cycle `b → c → b` looks decreasing (`$p`
     goes from `[$x]` to `[$x,$1]`). The call sites are then memoised, so the second time
     round, where the arguments are swapped back, is never analysed. Whether this is caught
     depends on the order in which `funcs` is iterated; here, and in Rascal, it is not.

2. **A repaired checker is sound.** `checkFixed_sound`: if `checkFixed P = []`, then
   for every entry function whose `$`-parameters are all bound to code,
   `∃ N, ∀ m ≥ N, peTop P m static f ≠ .error .outOfFuel`.
   Partial evaluation then ends either with a result or with an ordinary error such as
   "code escapes" or "not a static subject". It never runs forever.

## The repaired checker (`checkFixed`)

A single abstract walk (`walkS`/`walkE`) replaces both passes of `Check.rsc`.

* **Binding times**, as in `Check.rsc`, with two differences: the walk also descends into
  call arguments and into `.toString()` receivers that are not plain variables, and it
  also checks `for` bodies over dynamic collections.
* **Abstract static environment** `A : var ↦ (root, strict)`. Every static variable is a
  sub-tree of the static parameter `root` of the current function; `strict` means it is a
  proper sub-tree. Match and `with` holes, and elements of a `for` loop, are strict.
  This is `Check.rsc`'s `PEnv` of paths, collapsed to (head, path non-empty).
* **Call edges** `f → g`. The edge kind compares `g`'s *principal* (first `$`)
  argument with `f`'s principal: `strict` (a proper sub-tree of it), `weak` (equal to it,
  or `g` has no static parameters), or `other`.
* **Ranks.** `L f` = number of functions reachable from `f` (constant on a strongly
  connected component). `R f` = number of functions reachable through weak edges inside
  the component. These are computed by `rankL`/`rankR`; the proof does not depend on how,
  because the checker re-verifies every edge against them:
  `strict: L g ≤ L f`, `weak: L g < L f ∨ (L g = L f ∧ R g < R f)`, `other: L g < L f`.
  So each call strictly decreases the lexicographic measure
  `(L f, size of f's principal argument, R f)`.

Each recursion cycle must therefore shrink the *principal* argument at least once.
Recursion that decreases only a non-principal static parameter is rejected, a
restriction compared with the intent of `Check.rsc`. The demo interpreters recurse on
their first `$`-parameter; `checkFixed_funcJs` shows the core of `func.js.av` is accepted.

## How the model abstracts PEval.rsc

* **Trees** have no layout. Literal tokens are `Tree.lit` leaves; a pattern literal matches
  a literal leaf with the same text (Rascal compares yields). `for` unrolls over the
  non-literal children (Rascal steps over separators).
* **Expressions:** `var`, `lit`, `strOf` (`.toString()`/`.src`), `call`, function
  expressions `lam`, and `prim`, a generic JS operator node. `tryEval` (constant folding)
  covers only variables, literals and `strOf` of those. Arithmetic folding and `&&`/`||`/`?:`
  are not modelled: `prim` is never static, which only removes opportunities to unfold.
* **Statements:** expression statements, `return`, blocks, `if`/`else` (a missing else is
  an empty block), `for-of`, `with` and `match` on a variable.
* **Partial evaluator:** follows `peval(Expression)` / `peval(Statement)` case by case,
  including when a call is unfolded (some argument is static and the callee is known),
  the partitioning of arguments, the body being specialised in an environment holding only
  the static parameters, the errors (`throw`), and leaving `with`/`match` unchanged when
  no pattern matches. `Admin.declare`'s memo table and generated code do not influence
  control flow, so the residual call is just `g$(dynamic args)`. Fuel is decreased on
  every recursive step.
* **Duplicate parameter names:** the first occurrence wins in the static environment.
* **`checkOrig`:** transcribes `check` and `checkForBadRecursion`, including the
  global memo of call sites, the earliest-frame comparison, roots taken in program order
  (Rascal: map iteration order), and `NoSuchKey` crashes reported as messages. Fuel
  makes it total.
-/
set_option linter.unnecessarySimpa false

namespace PE

/-! ## Parse trees and patterns (Pattern.rsc) -/

inductive Tree where
  | lit  (s : String)
  | node (kind : String) (kids : List Tree)

def Tree.isLit : Tree → Bool
  | .lit _ => true
  | .node _ _ => false

def Tree.kind : Tree → String
  | .lit _ => ""
  | .node k _ => k

inductive Tok where
  | hole
  | holeK (k : String)
  | lit (s : String)

abbrev Pattern := List Tok

def holes : Pattern → Nat
  | [] => 0
  | .lit _ :: ts => holes ts
  | _ :: ts => holes ts + 1

def matchToks : List Tok → List Tree → Option (List Tree)
  | [], [] => some []
  | .hole :: ts, k :: ks =>
      if k.isLit then none else (matchToks ts ks).map (k :: ·)
  | .holeK kd :: ts, k :: ks =>
      if k.kind = kd then (matchToks ts ks).map (k :: ·) else none
  | .lit s :: ts, k :: ks =>
      match k with
      | .lit s' => if s' = s then matchToks ts ks else none
      | .node _ _ => none
  | _, _ => none

def matchTree (p : Pattern) : Tree → Option (List Tree)
  | .node _ kids => matchToks p kids
  | .lit _ => none

def Tree.elems : Tree → Option (List Tree)
  | .node _ kids => some (kids.filter (fun k => !k.isLit))
  | .lit _ => none

/-! ## Core MatchJS syntax -/

mutual
inductive Expr where
  | var   (x : String)
  | lit   (c : String)
  | strOf (e : Expr)
  | prim  (op : String) (args : List Expr)
  | call  (site : Nat) (f : String) (args : List Expr)
  | lam   (params : List String) (body : List Stmt)

inductive Stmt where
  | exprS  (e : Expr)
  | ret    (e : Expr)
  | block  (ss : List Stmt)
  | ite    (c : Expr) (s1 s2 : Stmt)
  | forOf  (x y : String) (s : Stmt)
  | withS  (p : Pattern) (x : String) (s : Stmt)
  | matchS (x : String) (cases : List Case)

inductive Case where
  | mk (p : Pattern) (body : List Stmt)
end

structure Func where
  name   : String
  params : List String
  body   : List Stmt

structure Prog where
  funs : List Func

def Prog.lookup (P : Prog) (f : String) : Option Func :=
  P.funs.reverse.find? (fun g => g.name == f)

def isStaticName (x : String) : Bool := x.startsWith "$"

def staticParams (g : Func) : List String := g.params.filter isStaticName

def principal (g : Func) : Option String := (staticParams g).head?

/-! ## Environments -/

def upd {α : Type} (f : String → Option α) (x : String) (v : Option α) : String → Option α :=
  fun z => if z = x then v else f z

def holeName (i : Nat) : String := "$" ++ toString (i + 1)

def bindFrom {α : Type} (i : Nat) (f : String → Option α) : List α → String → Option α
  | [] => f
  | v :: vs => bindFrom (i + 1) (upd f (holeName i) (some v)) vs

inductive SVal where
  | code  (t : Tree)
  | const (c : String)

abbrev Env := String → Option SVal

/-! ## Static evaluation (`tryEval`) -/

def SVal.render : SVal → String
  | .code _ => "<code>"
  | .const c => c

def tryEval (E : Env) : Expr → Option SVal
  | .var x => E x
  | .lit c => some (.const c)
  | .strOf (.var x) => (E x).map (fun v => .const v.render)
  | .strOf (.lit c) => some (.const c)
  | _ => none

def truthy (c : String) : Bool :=
  !(["false", "0", "''", "\"\"", "null", "undefined"].contains c)

/-! ## The partial evaluator (PEval.rsc), fuel-indexed -/

inductive Err where
  | outOfFuel
  | codeEscapes (x : String)
  | notStaticSubject (x : String)
  | notRegular
  | arity (f : String)
  | notFound (f : String)

def staticEnv (E : Env) (params : List String) (args : List Expr) : Env :=
  fun x => match (params.zip args).find? (fun pa => pa.1 == x) with
    | some (_, a) => tryEval E a
    | none => none

def inlineStmt (E : Env) : Stmt → Option Expr
  | .block [] => some (.lit "undefined")
  | .ret e => if (tryEval E e).isSome then some e else none
  | _ => none

def inlineBody (E : Env) : List Stmt → Option Expr
  | [] => some (.lit "undefined")
  | [s] => inlineStmt E s
  | _ => none

/-- `peval(Function ...)`: partition, specialise the body, inline or residualise. -/
def peFun (peE : Env → Expr → Except Err Expr) (peS : Env → Stmt → Except Err Stmt)
    (E : Env) (g : Func) (site : Nat) (args : List Expr) : Except Err Expr :=
  if g.params.length = args.length then do
    let dyn ← (args.filter (fun a => (tryEval E a).isNone)).mapM (peE E)
    let E' := staticEnv E g.params args
    let body ← g.body.mapM (peS E')
    match inlineBody E' body with
    | some e => pure e
    | none => pure (.call site (g.name ++ "$") dyn)
  else throw (.arity g.name)

def firstMatch (t : Tree) : List Case → Option (List Tree × List Stmt)
  | [] => none
  | .mk p ss :: cs => match matchTree p t with
    | some bs => some (bs, ss)
    | none => firstMatch t cs

mutual
def peE (P : Prog) : Nat → Env → Expr → Except Err Expr
  | 0, _, _ => throw .outOfFuel
  | n + 1, E, e =>
    match e with
    | .call site f args =>
      match P.lookup f with
      | some g =>
        if args.any (fun a => (tryEval E a).isSome) then
          peFun (peE P n) (peS P n) E g site args
        else (.call site f) <$> args.mapM (peE P n E)
      | none => (.call site f) <$> args.mapM (peE P n E)
    | .lam ps body => (.lam ps) <$> body.mapM (peS P n E)
    | .var x =>
      match E x with
      | some (.const c) => pure (.lit c)
      | some (.code _) => throw (.codeEscapes x)
      | none => pure (.var x)
    | .lit c => pure (.lit c)
    | .strOf a =>
      match tryEval E (.strOf a) with
      | some (.const c) => pure (.lit c)
      | _ => .strOf <$> peE P n E a
    | .prim op args => (.prim op) <$> args.mapM (peE P n E)

def peS (P : Prog) : Nat → Env → Stmt → Except Err Stmt
  | 0, _, _ => throw .outOfFuel
  | n + 1, E, s =>
    match s with
    | .exprS e => do
      let e' ← peE P n E e
      match e' with
      | .lit "undefined" => pure (.block [])
      | _ => pure (.exprS e')
    | .ret e => .ret <$> peE P n E e
    | .block ss => .block <$> ss.mapM (peS P n E)
    | .ite c s1 s2 =>
      match tryEval E c with
      | some (.const v) => if truthy v then peS P n E s1 else peS P n E s2
      | _ => do
        let c' ← peE P n E c
        let s1' ← peS P n E s1
        let s2' ← peS P n E s2
        pure (.ite c' s1' s2')
    | .forOf x y body =>
      match E y with
      | some (.code t) =>
        match t.elems with
        | some ks => .block <$> ks.mapM (fun k => peS P n (upd E x (some (.code k))) body)
        | none => throw .notRegular
      | _ => .forOf x y <$> peS P n E body
    | .withS p x body =>
      match E x with
      | some (.code t) =>
        match matchTree p t with
        | some bs => peS P n (bindFrom 0 E (bs.map .code)) body
        | none => pure (.withS p x body)
      | _ => throw (.notStaticSubject x)
    | .matchS x cs =>
      match E x with
      | some (.code t) =>
        match firstMatch t cs with
        | some (bs, ss) => peS P n (bindFrom 0 E (bs.map .code)) (.block ss)
        | none => pure (.matchS x cs)
      | _ => throw (.notStaticSubject x)
end

/-- `peval(code, static, f)`: specialise `f` for the static bindings in `static`. -/
def peTop (P : Prog) (n : Nat) (static : Env) (f : String) : Except Err Expr :=
  match P.lookup f with
  | some g =>
    peFun (peE P n) (peS P n) static g 0
      (g.params.map (fun x => if (static x).isSome then .var x else .var "undefined"))
  | none => throw (.notFound f)

/-! ## The original checker (Check.rsc) -/

def holeNames (k : Nat) : List String := (List.range k).map holeName

/-- Argument/parameter binding-time compatibility at a call of a known function. -/
def btArgs (S : List String) (params : List String) (args : List Expr) : List String :=
  (args.zip params).flatMap fun (a, q) =>
    match a with
    | .var x =>
      (if S.contains x && !isStaticName q then [s!"passing static variable to dynamic parameter {q}"] else []) ++
      (if !S.contains x && isStaticName q then [s!"passing dynamic variable to static parameter {q}"] else [])
    | _ => if isStaticName q then ["passing arbitrary expression to static parameter"] else []

mutual
/-- `check(Statement ...)`'s top-down-break visit, on expressions. Note that a call
is a matching case, so the visit does not descend into its arguments. -/
def btE (P : Prog) (S : List String) : Expr → List String
  | .var x => if S.contains x then [s!"static variable leaking into dynamic world: {x}"] else []
  | .lit _ => []
  | .strOf _ => []
  | .prim _ args => btEs P S args
  | .lam _ body => btSs P S body
  | .call _ f args =>
    match P.lookup f with
    | none => []
    | some g =>
      if g.params.length = args.length then btArgs S g.params args
      else ["wrong number of arguments"]

def btEs (P : Prog) (S : List String) : List Expr → List String
  | [] => []
  | e :: es => btE P S e ++ btEs P S es

def btS (P : Prog) (S : List String) : Stmt → List String
  | .exprS e => btE P S e
  | .ret e => btE P S e
  | .block ss => btSs P S ss
  | .ite c s1 s2 => btE P S c ++ btS P S s1 ++ btS P S s2
  | .forOf x y s => if S.contains y then btS P (x :: S) s else []
  | .withS p x s =>
    (if S.contains x then [] else ["non-static variable in with"]) ++ btS P (holeNames (holes p) ++ S) s
  | .matchS x cs =>
    (if S.contains x then [] else ["non-static variable in match"]) ++ btCases P S cs

def btSs (P : Prog) (S : List String) : List Stmt → List String
  | [] => []
  | s :: ss => btS P S s ++ btSs P S ss

def btCases (P : Prog) (S : List String) : List Case → List String
  | [] => []
  | .mk p ss :: cs => btSs P (holeNames (holes p) ++ S) ss ++ btCases P S cs
end

abbrev PEnv := List (String × List String)

def isDec : List String → List String → Bool
  | [], _ :: _ => true
  | [], [] => false
  | x :: xs, y :: ys => x == y && isDec xs ys
  | _, _ => false

def isDecreasing (env1 env2 : PEnv) : Bool :=
  env1.any fun (k, v) => isDec v ((env2.lookup k).getD [])

structure St where
  memo  : List Nat := []
  stack : List (String × PEnv) := []
  msgs  : List String := []

def bindPaths (env : PEnv) (x : String) (names : List String) : StateM St PEnv := do
  match env.lookup x with
  | some path => pure (names.map (fun n => (n, path ++ [n])) ++ env)
  | none =>
    modify fun st => { st with msgs := st.msgs ++ ["internal error: NoSuchKey " ++ x] }
    pure env

mutual
/-- `checkForBadRecursion`'s abstract interpreter (`eval`/`recurse`), with fuel. -/
def evE (P : Prog) : Nat → PEnv → Expr → StateM St Unit
  | 0, _, _ => modify fun st => { st with msgs := st.msgs ++ ["analysis out of fuel"] }
  | n + 1, env, e =>
    match e with
    | .call site f args => do
      let st ← get
      if st.memo.contains site then
        evEs P n env args                     -- `fail v0`: descend into the arguments
      else
        set { st with memo := site :: st.memo }
        match P.lookup f with
        | some g =>
          let newEnv : PEnv := (g.params.zip args).filterMap fun (p, a) =>
            match a with
            | .var x => if isStaticName p then (env.lookup x).map (p, ·) else none
            | _ => none
          recurse P n g newEnv
        | none => pure ()
    | .prim _ args => evEs P n env args
    | .lam _ body => evSs P n env body
    | .strOf a => evE P n env a
    | .var _ => pure ()
    | .lit _ => pure ()

def evEs (P : Prog) : Nat → PEnv → List Expr → StateM St Unit
  | 0, _, _ => pure ()
  | _ + 1, _, [] => pure ()
  | n + 1, env, e :: es => do evE P n env e; evEs P n env es

def evS (P : Prog) : Nat → PEnv → Stmt → StateM St Unit
  | 0, _, _ => modify fun st => { st with msgs := st.msgs ++ ["analysis out of fuel"] }
  | n + 1, env, s =>
    match s with
    | .exprS e => evE P n env e
    | .ret e => evE P n env e
    | .block ss => evSs P n env ss
    | .ite c s1 s2 => do evE P n env c; evS P n env s1; evS P n env s2
    | .forOf k x body => do
      let env' ← bindPaths env x [k]
      evS P n env' body
    | .withS p x body => do
      let env' ← bindPaths env x (holeNames (holes p))
      evS P n env' body
    | .matchS x cs => evCases P n env x cs

def evSs (P : Prog) : Nat → PEnv → List Stmt → StateM St Unit
  | 0, _, _ => pure ()
  | _ + 1, _, [] => pure ()
  | n + 1, env, s :: ss => do evS P n env s; evSs P n env ss

def evCases (P : Prog) : Nat → PEnv → String → List Case → StateM St Unit
  | 0, _, _, _ => pure ()
  | _ + 1, _, _, [] => pure ()
  | n + 1, env, x, .mk p ss :: cs => do
    let env' ← bindPaths env x (holeNames (holes p))
    evSs P n env' ss
    evCases P n env x cs

def recurse (P : Prog) : Nat → Func → PEnv → StateM St Unit
  | 0, _, _ => pure ()
  | n + 1, g, env => do
    modify fun st => { st with stack := st.stack ++ [(g.name, env)] }
    let st ← get
    -- the earliest earlier frame for the same function
    match (st.stack.dropLast.find? (fun fr => fr.1 == g.name)) with
    | some (_, prevEnv) =>
      if !isDecreasing prevEnv env then
        modify fun st => { st with msgs := st.msgs ++ [s!"bad recursion: {g.name}"] }
    | none => pure ()
    evSs P n env g.body
    modify fun st => { st with stack := st.stack.dropLast }
end

def checkForBadRecursion (P : Prog) (fuel : Nat := 1000) : List String :=
  let run : StateM St Unit := P.funs.forM fun g =>
    recurse P fuel g ((staticParams g).map (fun p => (p, [p])))
  (run.run {}).2.msgs

/-- `check(start[Source])` from Check.rsc. -/
def checkOrig (P : Prog) : List String :=
  let msgs := P.funs.flatMap fun g => btSs P (staticParams g) g.body
  if msgs.isEmpty then checkForBadRecursion P else msgs

/-! ## A repaired checker -/

inductive Kind where
  | strict | weak | other
  deriving DecidableEq

inductive Item where
  | err (m : String)
  | edge (caller callee : String) (k : Kind)

/-- Abstract static environment: a static variable is a (strict or non-strict)
sub-tree of the value of a static parameter (`root`) of the current function. -/
abbrev AEnv := String → Option (String × Bool)

def isStaticVar (A : AEnv) : Expr → Bool
  | .var x => (A x).isSome
  | _ => false

/-- How the principal (first static) argument of a call relates to the caller's principal. -/
def kindOf (self : Func) (A : AEnv) (g : Func) (args : List Expr) : Kind :=
  match principal g with
  | none => .weak
  | some q0 =>
    match (g.params.zip args).find? (fun qa => qa.1 == q0) with
    | some (_, .var x) =>
      match A x with
      | some (r, b) => if principal self = some r then (if b then .strict else .weak) else .other
      | none => .other
    | _ => .other

mutual
def walkE (P : Prog) (self : Func) (A : AEnv) : Expr → List Item
  | .var x => if (A x).isSome then [.err s!"static variable leaking into dynamic world: {x}"] else []
  | .lit _ => []
  | .strOf (.var _) => []
  | .strOf a => walkE P self A a
  | .prim _ args => walkEs P self A args
  | .lam _ body => walkSs P self A body
  | .call _ f args =>
    match P.lookup f with
    | none => walkEs P self A args
    | some g =>
      if g.params.length = args.length then
        (if (g.params.zip args).all (fun qa => !isStaticName qa.1 || isStaticVar A qa.2) then []
         else [.err s!"static parameter of {g.name} not given a static variable"])
        ++ walkArgs P self A g.params args
        ++ [.edge self.name g.name (kindOf self A g args)]
      else [.err "wrong number of arguments"]

def walkEs (P : Prog) (self : Func) (A : AEnv) : List Expr → List Item
  | [] => []
  | e :: es => walkE P self A e ++ walkEs P self A es

def walkArgs (P : Prog) (self : Func) (A : AEnv) : List String → List Expr → List Item
  | q :: qs, a :: as => (if isStaticName q then [] else walkE P self A a) ++ walkArgs P self A qs as
  | _, _ => []

def walkS (P : Prog) (self : Func) (A : AEnv) : Stmt → List Item
  | .exprS e => walkE P self A e
  | .ret e => walkE P self A e
  | .block ss => walkSs P self A ss
  | .ite c s1 s2 => walkE P self A c ++ walkS P self A s1 ++ walkS P self A s2
  | .forOf x y s =>
    match A y with
    | some (r, _) => walkS P self (upd A x (some (r, true))) s
    | none => walkS P self (upd A x none) s
  | .withS p x s =>
    match A x with
    | some (r, _) => walkS P self (bindFrom 0 A (List.replicate (holes p) (r, true))) s
    | none => [.err "non-static variable in with"]
  | .matchS x cs =>
    match A x with
    | some (r, _) => walkCases P self A r cs
    | none => [.err "non-static variable in match"]

def walkSs (P : Prog) (self : Func) (A : AEnv) : List Stmt → List Item
  | [] => []
  | s :: ss => walkS P self A s ++ walkSs P self A ss

def walkCases (P : Prog) (self : Func) (A : AEnv) (r : String) : List Case → List Item
  | [] => []
  | .mk p ss :: cs =>
    walkSs P self (bindFrom 0 A (List.replicate (holes p) (r, true))) ss ++ walkCases P self A r cs
end

def A₀ (g : Func) : AEnv :=
  fun x => if (staticParams g).contains x then some (x, false) else none

def allItems (P : Prog) : List Item :=
  P.funs.flatMap fun g => walkSs P g (A₀ g) g.body

def edgesOf (items : List Item) : List (String × String × Kind) :=
  items.filterMap fun | .edge a b k => some (a, b, k) | .err _ => none

def closure (succ : String → List String) (start : List String) : Nat → List String
  | 0 => start
  | n + 1 => closure succ (start ++ start.flatMap succ).eraseDups n

/-- `L f`: number of functions reachable from `f` (constant on a strongly connected component). -/
def rankL (P : Prog) (es : List (String × String × Kind)) (f : String) : Nat :=
  let succ a := es.filterMap fun (x, y, _) => if x == a then some y else none
  (closure succ [f] P.funs.length).eraseDups.length

/-- `R f`: number of functions reachable via one or more non-strict edges inside an SCC. -/
def rankR (P : Prog) (es : List (String × String × Kind)) (L : String → Nat) (f : String) : Nat :=
  let succ a := es.filterMap fun (x, y, k) =>
    if x == a && k == .weak && L x == L y then some y else none
  (closure succ (succ f) P.funs.length).eraseDups.length

def edgeOK (L R : String → Nat) (f g : String) : Kind → Bool
  | .strict => decide (L g ≤ L f)
  | .weak => decide (L g < L f ∨ (L g = L f ∧ R g < R f))
  | .other => decide (L g < L f)

def checkFixed (P : Prog) : List String :=
  let items := allItems P
  let es := edgesOf items
  let L := rankL P es
  let R := rankR P es L
  items.filterMap fun
    | .err m => some m
    | .edge f g k => if edgeOK L R f g k then none else some s!"bad recursion: {f} -> {g}"

end PE

namespace PE

/-! ## Monad and unfolding lemmas -/

@[simp] theorem ex_throw {ε α} (e : ε) : (throw e : Except ε α) = .error e := rfl
@[simp] theorem ex_pure {ε α} (a : α) : (pure a : Except ε α) = .ok a := rfl
@[simp] theorem ex_error_bind {ε α β} (e : ε) (f : α → Except ε β) : (Except.error e >>= f) = .error e := rfl
@[simp] theorem ex_ok_bind {ε α β} (a : α) (f : α → Except ε β) : (Except.ok a >>= f) = f a := rfl
@[simp] theorem ex_map_error {ε α β} (e : ε) (f : α → β) : (f <$> (Except.error e : Except ε α)) = .error e := rfl
@[simp] theorem ex_map_ok {ε α β} (a : α) (f : α → β) : (f <$> (Except.ok a : Except ε α)) = .ok (f a) := rfl

@[simp] theorem tryEval_var (E : Env) (x : String) : tryEval E (.var x) = E x := rfl

section
variable (P : Prog) (n : Nat) (E : Env)
@[simp] theorem peE_zero (e : Expr) : peE P 0 E e = .error .outOfFuel := by simp [peE]
@[simp] theorem peS_zero (s : Stmt) : peS P 0 E s = .error .outOfFuel := by simp [peS]

theorem peE_call (site f args) : peE P (n+1) E (.call site f args) =
    match P.lookup f with
    | some g =>
      if args.any (fun a => (tryEval E a).isSome) then peFun (peE P n) (peS P n) E g site args
      else (.call site f) <$> args.mapM (peE P n E)
    | none => (.call site f) <$> args.mapM (peE P n E) := rfl
theorem peE_lam (ps body) : peE P (n+1) E (.lam ps body) = (.lam ps) <$> body.mapM (peS P n E) := rfl
theorem peE_var (x) : peE P (n+1) E (.var x) =
    match E x with
    | some (.const c) => pure (.lit c)
    | some (.code _) => throw (.codeEscapes x)
    | none => pure (.var x) := rfl
theorem peE_lit (c) : peE P (n+1) E (.lit c) = pure (.lit c) := rfl
theorem peE_strOf (a) : peE P (n+1) E (.strOf a) =
    match tryEval E (.strOf a) with
    | some (.const c) => pure (.lit c)
    | _ => .strOf <$> peE P n E a := rfl
theorem peE_prim (op args) : peE P (n+1) E (.prim op args) = (.prim op) <$> args.mapM (peE P n E) := rfl

theorem peS_exprS (e) : peS P (n+1) E (.exprS e) = (do
      let e' ← peE P n E e
      match e' with
      | .lit "undefined" => pure (.block [])
      | _ => pure (.exprS e')) := rfl
theorem peS_ret (e) : peS P (n+1) E (.ret e) = .ret <$> peE P n E e := rfl
theorem peS_block (ss) : peS P (n+1) E (.block ss) = .block <$> ss.mapM (peS P n E) := rfl
theorem peS_ite (c s1 s2) : peS P (n+1) E (.ite c s1 s2) =
    match tryEval E c with
    | some (.const v) => if truthy v then peS P n E s1 else peS P n E s2
    | _ => (do
      let c' ← peE P n E c
      let s1' ← peS P n E s1
      let s2' ← peS P n E s2
      pure (.ite c' s1' s2')) := rfl
theorem peS_forOf (x y body) : peS P (n+1) E (.forOf x y body) =
    match E y with
    | some (.code t) =>
      match t.elems with
      | some ks => .block <$> ks.mapM (fun k => peS P n (upd E x (some (.code k))) body)
      | none => throw .notRegular
    | _ => .forOf x y <$> peS P n E body := rfl
theorem peS_withS (p x body) : peS P (n+1) E (.withS p x body) =
    match E x with
    | some (.code t) =>
      match matchTree p t with
      | some bs => peS P n (bindFrom 0 E (bs.map .code)) body
      | none => pure (.withS p x body)
    | _ => throw (.notStaticSubject x) := rfl
theorem peS_matchS (x cs) : peS P (n+1) E (.matchS x cs) =
    match E x with
    | some (.code t) =>
      match firstMatch t cs with
      | some (bs, ss) => peS P n (bindFrom 0 E (bs.map .code)) (.block ss)
      | none => pure (.matchS x cs)
    | _ => throw (.notStaticSubject x) := rfl
end

end PE

namespace PE

/-! ## Generic lemmas -/

def NotOOF {α : Type} : Except Err α → Prop
  | .error .outOfFuel => False
  | _ => True

@[simp] theorem notOOF_ok {α} (a : α) : NotOOF (.ok a : Except Err α) := trivial

theorem notOOF_bind {α β} {x : Except Err α} {f : α → Except Err β}
    (hx : NotOOF x) (hf : ∀ a, x = .ok a → NotOOF (f a)) : NotOOF (x >>= f) := by
  cases x with
  | error e => simp only [ex_error_bind]; cases e <;> first | exact (hx : False).elim | trivial
  | ok a => exact hf a rfl

theorem notOOF_map {α β} {x : Except Err α} (f : α → β) (hx : NotOOF x) : NotOOF (f <$> x) := by
  cases x with
  | error e => simp only [ex_map_error]; cases e <;> first | exact (hx : False).elim | trivial
  | ok a => trivial

def Halts {α : Type} (r : Nat → Except Err α) : Prop := ∃ N, ∀ m ≥ N, NotOOF (r m)

theorem halts_mapM {α β} (g : Nat → α → Except Err β) :
    ∀ (l : List α), (∀ a ∈ l, Halts (fun m => g m a)) → Halts (fun m => l.mapM (g m))
  | [], _ => ⟨0, fun m _ => by simp⟩
  | a :: l, h => by
    obtain ⟨N1, h1⟩ := h a (by simp)
    obtain ⟨N2, h2⟩ := halts_mapM g l (fun b hb => h b (by simp [hb]))
    refine ⟨max N1 N2, fun m hm => ?_⟩
    simp only [List.mapM_cons]
    exact notOOF_bind (h1 m (by omega)) fun b _ =>
      notOOF_bind (h2 m (by omega)) fun bs _ => trivial

theorem halts_succ {α} {r : Nat → Except Err α} (N : Nat) (h : ∀ m ≥ N, NotOOF (r (m + 1))) : Halts r :=
  ⟨N + 1, fun m hm => by obtain ⟨k, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩; exact h k (by omega)⟩

/-! ## Trees -/

theorem sizeOf_kid {k : Tree} {kd : String} {kids : List Tree} (h : k ∈ kids) :
    sizeOf k < sizeOf (Tree.node kd kids) := by
  have := List.sizeOf_lt_of_mem h
  simp only [Tree.node.sizeOf_spec]; omega

theorem matchToks_sub : ∀ (ts : List Tok) (ks bs : List Tree), matchToks ts ks = some bs →
    (∀ b ∈ bs, b ∈ ks) ∧ bs.length = holes ts
  | [], [], bs, h => by simp [matchToks] at h; subst h; simp [holes]
  | [], _ :: _, _, h => by simp [matchToks] at h
  | _ :: _, [], _, h => by cases ‹Tok› <;> simp [matchToks] at h
  | .hole :: ts, k :: ks, bs, h => by
    simp only [matchToks] at h
    split at h
    · simp at h
    · cases h' : matchToks ts ks with
      | none => simp [h'] at h
      | some bs' =>
        simp [h'] at h; subst h
        obtain ⟨h1, h2⟩ := matchToks_sub ts ks bs' h'
        refine ⟨?_, by simp [holes, h2]⟩
        intro b hb; simp at hb; rcases hb with rfl | hb
        · simp
        · simp [h1 b hb]
  | .holeK kd :: ts, k :: ks, bs, h => by
    simp only [matchToks] at h
    split at h
    · cases h' : matchToks ts ks with
      | none => simp [h'] at h
      | some bs' =>
        simp [h'] at h; subst h
        obtain ⟨h1, h2⟩ := matchToks_sub ts ks bs' h'
        refine ⟨?_, by simp [holes, h2]⟩
        intro b hb; simp at hb; rcases hb with rfl | hb
        · simp
        · simp [h1 b hb]
    · simp at h
  | .lit s :: ts, k :: ks, bs, h => by
    simp only [matchToks] at h
    cases k with
    | node _ _ => simp at h
    | lit s' =>
      simp only at h
      split at h
      · obtain ⟨h1, h2⟩ := matchToks_sub ts ks bs h
        exact ⟨fun b hb => by simp [h1 b hb], by simp [holes, h2]⟩
      · simp at h

theorem matchTree_sub {p : Pattern} {t : Tree} {bs : List Tree} (h : matchTree p t = some bs) :
    (∀ b ∈ bs, sizeOf b < sizeOf t) ∧ bs.length = holes p := by
  cases t with
  | lit _ => simp [matchTree] at h
  | node kd kids =>
    obtain ⟨h1, h2⟩ := matchToks_sub p kids bs h
    exact ⟨fun b hb => sizeOf_kid (h1 b hb), h2⟩

theorem elems_sub {t : Tree} {ks : List Tree} (h : t.elems = some ks) : ∀ k ∈ ks, sizeOf k < sizeOf t := by
  cases t with
  | lit _ => simp [Tree.elems] at h
  | node kd kids =>
    simp [Tree.elems] at h; subst h
    intro k hk; exact sizeOf_kid (List.mem_filter.1 hk).1

theorem firstMatch_sub {t : Tree} : ∀ {cs : List Case} {bs ss}, firstMatch t cs = some (bs, ss) →
    ∃ p, Case.mk p ss ∈ cs ∧ matchTree p t = some bs
  | [], _, _, h => by simp [firstMatch] at h
  | .mk p ss' :: cs, bs, ss, h => by
    simp only [firstMatch] at h
    cases hm : matchTree p t with
    | some bs' => simp [hm] at h; obtain ⟨rfl, rfl⟩ := h; exact ⟨p, by simp, hm⟩
    | none =>
      simp [hm] at h
      obtain ⟨p', h1, h2⟩ := firstMatch_sub h
      exact ⟨p', by simp [h1], h2⟩

/-! ## The invariant relating abstract and concrete static environments -/

/-- Every abstractly-static variable is bound to code that is a (strict, if flagged)
sub-tree-sized value of its root parameter in the frame's entry environment `E₀`. -/
def Inv (E₀ : Env) (A : AEnv) (E : Env) : Prop :=
  ∀ x r b, A x = some (r, b) → ∃ t t0, E x = some (.code t) ∧ E₀ r = some (.code t0) ∧
    sizeOf t ≤ sizeOf t0 ∧ (b = true → sizeOf t < sizeOf t0)

theorem inv_upd_none {E₀ A E} (h : Inv E₀ A E) (x : String) (v : Option SVal) :
    Inv E₀ (upd A x none) (upd E x v) := by
  intro z r b hz
  by_cases hzx : z = x
  · simp [upd, hzx] at hz
  · simp only [upd, hzx, ↓reduceIte] at hz ⊢; exact h z r b hz

theorem inv_upd_none' {E₀ A E} (h : Inv E₀ A E) (x : String) : Inv E₀ (upd A x none) E := by
  intro z r b hz
  by_cases hzx : z = x
  · simp [upd, hzx] at hz
  · simp only [upd, hzx, ↓reduceIte] at hz; exact h z r b hz

theorem inv_upd_some {E₀ A E} (h : Inv E₀ A E) (x r : String) (t0 k : Tree)
    (h0 : E₀ r = some (.code t0)) (hk : sizeOf k < sizeOf t0) :
    Inv E₀ (upd A x (some (r, true))) (upd E x (some (.code k))) := by
  intro z r' b hz
  by_cases hzx : z = x
  · simp [upd, hzx] at hz ⊢; obtain ⟨rfl, rfl⟩ := hz
    exact ⟨t0, h0, by omega, fun _ => hk⟩
  · simp only [upd, hzx, ↓reduceIte] at hz ⊢; exact h z r' b hz

theorem inv_bind {E₀ : Env} (r : String) (t0 : Tree) (h0 : E₀ r = some (.code t0)) :
    ∀ (bs : List Tree) (i : Nat) (A : AEnv) (E : Env), Inv E₀ A E → (∀ b ∈ bs, sizeOf b < sizeOf t0) →
      Inv E₀ (bindFrom i A (List.replicate bs.length (r, true))) (bindFrom i E (bs.map .code))
  | [], _, _, _, h, _ => by simpa [bindFrom] using h
  | b :: bs, i, A, E, h, hbs => by
    simp only [List.length_cons, List.replicate_succ, List.map_cons, bindFrom]
    exact inv_bind r t0 h0 bs (i + 1) _ _ (inv_upd_some h _ r t0 b h0 (hbs b (by simp)))
      (fun b' hb' => hbs b' (by simp [hb']))

/-! ## Measure -/

noncomputable def psize (g : Func) (E : Env) : Nat :=
  match principal g with
  | some p => match E p with
    | some (.code t) => sizeOf t
    | _ => 0
  | none => 0

def EntryInv (g : Func) (E : Env) : Prop :=
  ∀ q ∈ g.params, isStaticName q = true → ∃ t, E q = some (.code t)

def LexLt (a b : Nat × Nat × Nat) : Prop :=
  a.1 < b.1 ∨ (a.1 = b.1 ∧ (a.2.1 < b.2.1 ∨ (a.2.1 = b.2.1 ∧ a.2.2 < b.2.2)))

noncomputable def μ (L R : String → Nat) (g : Func) (E : Env) : Nat × Nat × Nat := (L g.name, psize g E, R g.name)

def Good (L R : String → Nat) : Item → Prop
  | .err _ => False
  | .edge f g k => edgeOK L R f g k = true

def HaltsBody (P : Prog) (g : Func) (E : Env) : Prop := Halts (fun m => g.body.mapM (peS P m E))

theorem lex_ind {Q : Nat × Nat × Nat → Prop}
    (h : ∀ a, (∀ b, LexLt b a → Q b) → Q a) : ∀ a, Q a := by
  intro ⟨a1, a2, a3⟩
  induction a1 using Nat.strongRecOn generalizing a2 a3 with
  | ind a1 ih1 =>
  induction a2 using Nat.strongRecOn generalizing a3 with
  | ind a2 ih2 =>
  induction a3 using Nat.strongRecOn with
  | ind a3 ih3 =>
  apply h
  intro ⟨b1, b2, b3⟩ hb
  simp only [LexLt] at hb
  rcases hb with hb | ⟨rfl, hb | ⟨rfl, hb⟩⟩
  · exact ih1 b1 hb b2 b3
  · exact ih2 b2 hb b3
  · exact ih3 b3 hb

end PE

namespace PE

theorem halts_var (P : Prog) (E : Env) (x : String) : Halts (fun m => peE P m E (.var x)) :=
  halts_succ 0 fun m _ => by rw [peE_var]; split <;> trivial

theorem find_zip_mem : ∀ (qs : List String) (as : List Expr) (q : String), q ∈ qs → qs.length = as.length →
    ∃ a, (qs.zip as).find? (fun pa => pa.1 == q) = some (q, a) ∧ (q, a) ∈ qs.zip as
  | [], _, _, h, _ => by simp at h
  | _ :: _, [], _, _, h => by simp at h
  | q0 :: qs, a0 :: as, q, hq, hlen => by
    by_cases h : q0 = q
    · subst h; exact ⟨a0, by simp, by simp⟩
    · have hq' : q ∈ qs := by
        simp only [List.mem_cons] at hq
        rcases hq with hq | hq
        · exact absurd hq.symm h
        · exact hq
      obtain ⟨a, h1, h2⟩ := find_zip_mem qs as q hq' (by simpa using hlen)
      exact ⟨a, by simp [h, h1], by simp [h2]⟩

theorem entry_of_walk {E₀ : Env} {A : AEnv} {E : Env} {g : Func} {args : List Expr}
    (hi : Inv E₀ A E) (hlen : g.params.length = args.length)
    (hall : (g.params.zip args).all (fun qa => !isStaticName qa.1 || isStaticVar A qa.2) = true) :
    EntryInv g (staticEnv E g.params args) := by
  intro q hq hs
  obtain ⟨a, hf, hmem⟩ := find_zip_mem g.params args q hq hlen
  have ha := List.all_eq_true.1 hall _ hmem
  simp only [hs, Bool.not_true, Bool.false_or] at ha
  cases a with
  | var x =>
    simp only [isStaticVar] at ha
    obtain ⟨⟨r, b⟩, hA⟩ := Option.isSome_iff_exists.1 ha
    obtain ⟨t, _, hEx, _⟩ := hi x r b hA
    exact ⟨t, by simp [staticEnv, hf, hEx]⟩
  | _ => simp [isStaticVar] at ha

theorem kind_size {E₀ : Env} {A : AEnv} {E : Env} {self g : Func} {args : List Expr} (hi : Inv E₀ A E) :
    (kindOf self A g args = .strict → psize g (staticEnv E g.params args) < psize self E₀) ∧
    (kindOf self A g args = .weak → psize g (staticEnv E g.params args) ≤ psize self E₀) := by
  unfold kindOf
  cases hp : principal g with
  | none => simp [psize, hp]
  | some q0 =>
    simp only
    cases hf : (g.params.zip args).find? (fun qa => qa.1 == q0) with
    | none => simp
    | some qa =>
      obtain ⟨q, a⟩ := qa
      cases a with
      | var x =>
        simp only
        cases hA : A x with
        | none => simp
        | some rb =>
          obtain ⟨r, b⟩ := rb
          obtain ⟨t, t0, hEx, hE0, hle, hlt⟩ := hi x r b hA
          have hE' : staticEnv E g.params args q0 = some (.code t) := by simp [staticEnv, hf, hEx]
          by_cases hps : principal self = some r
          · have h1 : psize g (staticEnv E g.params args) = sizeOf t := by simp [psize, hp, hE']
            have h2 : psize self E₀ = sizeOf t0 := by simp [psize, hps, hE0]
            cases b <;> simp [hps, h1, h2, hle, hlt]
          · simp [hps]
      | _ => simp

theorem lex_of_edge {L R : String → Nat} {self g : Func} {k : Kind} {E₀ E' : Env}
    (hedge : edgeOK L R self.name g.name k = true)
    (hs : k = .strict → psize g E' < psize self E₀) (hw : k = .weak → psize g E' ≤ psize self E₀) :
    LexLt (μ L R g E') (μ L R self E₀) := by
  simp only [LexLt, μ]
  cases k with
  | strict => have := hs rfl; simp [edgeOK] at hedge; omega
  | weak => have := hw rfl; simp [edgeOK] at hedge; omega
  | other => simp [edgeOK] at hedge; omega

theorem lookup_mem {P : Prog} {f : String} {g : Func} (h : P.lookup f = some g) : g ∈ P.funs :=
  List.mem_reverse.1 (List.mem_of_find?_eq_some h)

theorem good_err {L R : String → Nat} {m : String} : ¬ Good L R (.err m) := fun h => h

/-! ## The syntax-directed part of the termination proof -/

/-- Induction hypothesis for the current frame (`self` entered with environment `E₀`):
every call with a lexicographically smaller measure terminates. -/
def FrameIH (P : Prog) (L R : String → Nat) (self : Func) (E₀ : Env) : Prop :=
  ∀ g E', g ∈ P.funs → EntryInv g E' → LexLt (μ L R g E') (μ L R self E₀) → HaltsBody P g E'

variable {P : Prog} {L R : String → Nat} {self : Func} {E₀ : Env}

mutual
theorem halts_expr (IH : FrameIH P L R self E₀) : ∀ (e : Expr) (A : AEnv),
    (∀ it ∈ walkE P self A e, Good L R it) → ∀ E, Inv E₀ A E → Halts (fun m => peE P m E e)
  | .var x, _, _, E, _ => halts_var P E x
  | .lit c, _, _, E, _ => halts_succ 0 fun m _ => by rw [peE_lit]; trivial
  | .strOf a, A, hg, E, hi => by
    have hav : Halts (fun m => peE P m E a) := by
      cases a with
      | var x => exact halts_var P E x
      | _ => exact halts_expr IH _ A (fun it h => hg it (by simpa [walkE] using h)) E hi
    obtain ⟨N, hN⟩ := hav
    refine halts_succ N fun m hm => ?_
    rw [peE_strOf]; split
    · trivial
    · exact notOOF_map _ (hN m hm)
  | .prim op args, A, hg, E, hi => by
    obtain ⟨N, hN⟩ := halts_mapM (fun m => peE P m E) args
      (halts_exprs IH args A (fun it h => hg it (by simpa [walkE] using h)) E hi)
    exact halts_succ N fun m hm => by rw [peE_prim]; exact notOOF_map _ (hN m hm)
  | .lam ps body, A, hg, E, hi => by
    obtain ⟨N, hN⟩ := halts_mapM (fun m => peS P m E) body
      (halts_stmts IH body A (fun it h => hg it (by simpa [walkE] using h)) E hi)
    exact halts_succ N fun m hm => by rw [peE_lam]; exact notOOF_map _ (hN m hm)
  | .call site f args, A, hg, E, hi => by
    cases hl : P.lookup f with
    | none =>
      obtain ⟨N, hN⟩ := halts_mapM (fun m => peE P m E) args
        (halts_exprs IH args A (fun it h => hg it (by simp [walkE, hl, h])) E hi)
      exact halts_succ N fun m hm => by rw [peE_call, hl]; exact notOOF_map _ (hN m hm)
    | some g =>
      by_cases hlen : g.params.length = args.length
      case neg => exact absurd (hg (.err "wrong number of arguments") (by simp [walkE, hl, hlen])) good_err
      have hall : (g.params.zip args).all (fun qa => !isStaticName qa.1 || isStaticVar A qa.2) = true := by
        cases h : (g.params.zip args).all (fun qa => !isStaticName qa.1 || isStaticVar A qa.2)
        · exact absurd (hg (.err s!"static parameter of {g.name} not given a static variable")
            (by simp only [walkE, hl, hlen, h]; simp)) good_err
        · rfl
      have hwa : ∀ it ∈ walkArgs P self A g.params args, Good L R it :=
        fun it h => hg it (by simp [walkE, hl, hlen, h])
      have hedge : edgeOK L R self.name g.name (kindOf self A g args) = true :=
        hg (.edge _ _ _) (by simp [walkE, hl, hlen])
      have hargs := halts_args IH g.params args A hwa E hi hlen hall
      have hks := kind_size (self := self) (g := g) (args := args) hi
      obtain ⟨Nb, hNb⟩ := IH g _ (lookup_mem hl) (entry_of_walk hi hlen hall)
        (lex_of_edge hedge hks.1 hks.2)
      obtain ⟨Na, hNa⟩ := halts_mapM (fun m => peE P m E) args hargs
      obtain ⟨Nd, hNd⟩ := halts_mapM (fun m => peE P m E) (args.filter (fun a => (tryEval E a).isNone))
        (fun a ha => hargs a (List.mem_filter.1 ha).1)
      refine halts_succ (max Na (max Nb Nd)) fun m hm => ?_
      rw [peE_call, hl]
      simp only
      split
      · unfold peFun
        simp only [hlen, ↓reduceIte]
        exact notOOF_bind (hNd m (by omega)) fun _ _ =>
          notOOF_bind (hNb m (by omega)) fun _ _ => by split <;> trivial
      · exact notOOF_map _ (hNa m (by omega))

theorem halts_exprs (IH : FrameIH P L R self E₀) : ∀ (es : List Expr) (A : AEnv),
    (∀ it ∈ walkEs P self A es, Good L R it) → ∀ E, Inv E₀ A E → ∀ e ∈ es, Halts (fun m => peE P m E e)
  | [], _, _, _, _ => by simp
  | e :: es, A, hg, E, hi => by
    have h1 := halts_expr IH e A (fun it h => hg it (by simp [walkEs, h])) E hi
    have h2 := halts_exprs IH es A (fun it h => hg it (by simp [walkEs, h])) E hi
    intro e' he'
    simp only [List.mem_cons] at he'
    rcases he' with h | h
    · rw [h]; exact h1
    · exact h2 e' h

theorem halts_args (IH : FrameIH P L R self E₀) : ∀ (qs : List String) (as : List Expr) (A : AEnv),
    (∀ it ∈ walkArgs P self A qs as, Good L R it) → ∀ E, Inv E₀ A E → qs.length = as.length →
    (qs.zip as).all (fun qa => !isStaticName qa.1 || isStaticVar A qa.2) = true →
    ∀ a ∈ as, Halts (fun m => peE P m E a)
  | [], [], _, _, _, _, _, _ => by simp
  | [], _ :: _, _, _, _, _, hlen, _ => by simp at hlen
  | _ :: _, [], _, _, _, _, _, _ => by simp
  | q :: qs, a :: as, A, hg, E, hi, hlen, hall => by
    simp only [List.zip_cons_cons, List.all_cons, Bool.and_eq_true] at hall
    have h1 : Halts (fun m => peE P m E a) := by
      by_cases hs : isStaticName q = true
      · have hv : isStaticVar A a = true := by simpa [hs] using hall.1
        cases a with
        | var x => exact halts_var P E x
        | _ => simp [isStaticVar] at hv
      · exact halts_expr IH a A (fun it h => hg it (by simp [walkArgs, hs, h])) E hi
    have h2 := halts_args IH qs as A (fun it h => hg it (by simp [walkArgs, h])) E hi
      (by simpa using hlen) hall.2
    intro a' ha'
    simp only [List.mem_cons] at ha'
    rcases ha' with h | h
    · rw [h]; exact h1
    · exact h2 a' h

theorem halts_stmt (IH : FrameIH P L R self E₀) : ∀ (s : Stmt) (A : AEnv),
    (∀ it ∈ walkS P self A s, Good L R it) → ∀ E, Inv E₀ A E → Halts (fun m => peS P m E s)
  | .exprS e, A, hg, E, hi => by
    obtain ⟨N, hN⟩ := halts_expr IH e A (fun it h => hg it (by simpa [walkS] using h)) E hi
    exact halts_succ N fun m hm => by
      rw [peS_exprS]; exact notOOF_bind (hN m hm) fun _ _ => by split <;> trivial
  | .ret e, A, hg, E, hi => by
    obtain ⟨N, hN⟩ := halts_expr IH e A (fun it h => hg it (by simpa [walkS] using h)) E hi
    exact halts_succ N fun m hm => by rw [peS_ret]; exact notOOF_map _ (hN m hm)
  | .block ss, A, hg, E, hi => by
    obtain ⟨N, hN⟩ := halts_mapM (fun m => peS P m E) ss
      (halts_stmts IH ss A (fun it h => hg it (by simpa [walkS] using h)) E hi)
    exact halts_succ N fun m hm => by rw [peS_block]; exact notOOF_map _ (hN m hm)
  | .ite c s1 s2, A, hg, E, hi => by
    obtain ⟨N1, h1⟩ := halts_expr IH c A (fun it h => hg it (by simp [walkS, h])) E hi
    obtain ⟨N2, h2⟩ := halts_stmt IH s1 A (fun it h => hg it (by simp [walkS, h])) E hi
    obtain ⟨N3, h3⟩ := halts_stmt IH s2 A (fun it h => hg it (by simp [walkS, h])) E hi
    refine halts_succ (max N1 (max N2 N3)) fun m hm => ?_
    rw [peS_ite]; split
    · split
      · exact h2 m (by omega)
      · exact h3 m (by omega)
    · exact notOOF_bind (h1 m (by omega)) fun _ _ => notOOF_bind (h2 m (by omega)) fun _ _ =>
        notOOF_bind (h3 m (by omega)) fun _ _ => trivial
  | .forOf x y body, A, hg, E, hi => by
    cases hA : A y with
    | some rb =>
      obtain ⟨r, b⟩ := rb
      obtain ⟨t, t0, hEy, hE0, hle, _⟩ := hi y r b hA
      have hw : ∀ it ∈ walkS P self (upd A x (some (r, true))) body, Good L R it :=
        fun it h => hg it (by simp [walkS, hA, h])
      cases hel : t.elems with
      | none => exact halts_succ 0 fun m _ => by simp only [peS_forOf, hEy, hel]; trivial
      | some ks =>
        have hk : ∀ k ∈ ks, Halts (fun m => peS P m (upd E x (some (.code k))) body) := fun k hk =>
          halts_stmt IH body _ hw _ (inv_upd_some hi x r t0 k hE0 (by have := elems_sub hel k hk; omega))
        obtain ⟨N, hN⟩ := halts_mapM (fun m k => peS P m (upd E x (some (.code k))) body) ks hk
        exact halts_succ N fun m hm => by
          simp only [peS_forOf, hEy, hel]; exact notOOF_map _ (hN m hm)
    | none =>
      have hw : ∀ it ∈ walkS P self (upd A x none) body, Good L R it :=
        fun it h => hg it (by simp [walkS, hA, h])
      obtain ⟨N0, h0⟩ := halts_stmt IH body _ hw E (inv_upd_none' hi x)
      cases hEy : E y with
      | none => exact halts_succ N0 fun m hm => by simp only [peS_forOf, hEy]; exact notOOF_map _ (h0 m hm)
      | some v =>
        cases v with
        | const c => exact halts_succ N0 fun m hm => by simp only [peS_forOf, hEy]; exact notOOF_map _ (h0 m hm)
        | code t =>
          cases hel : t.elems with
          | none => exact halts_succ 0 fun m _ => by simp only [peS_forOf, hEy, hel]; trivial
          | some ks =>
            have hk : ∀ k ∈ ks, Halts (fun m => peS P m (upd E x (some (.code k))) body) := fun k _ =>
              halts_stmt IH body _ hw _ (inv_upd_none hi x _)
            obtain ⟨N, hN⟩ := halts_mapM (fun m k => peS P m (upd E x (some (.code k))) body) ks hk
            exact halts_succ N fun m hm => by
              simp only [peS_forOf, hEy, hel]; exact notOOF_map _ (hN m hm)
  | .withS p x body, A, hg, E, hi => by
    cases hA : A x with
    | none => exact absurd (hg (.err "non-static variable in with") (by simp [walkS, hA])) good_err
    | some rb =>
      obtain ⟨r, b⟩ := rb
      obtain ⟨t, t0, hEx, hE0, hle, _⟩ := hi x r b hA
      have hw : ∀ it ∈ walkS P self (bindFrom 0 A (List.replicate (holes p) (r, true))) body, Good L R it :=
        fun it h => hg it (by simp [walkS, hA, h])
      cases hm : matchTree p t with
      | none => exact halts_succ 0 fun m _ => by simp only [peS_withS, hEx, hm]; trivial
      | some bs =>
        obtain ⟨hbs, hlen⟩ := matchTree_sub hm
        have hinv := inv_bind r t0 hE0 bs 0 A E hi (fun b hb => by have := hbs b hb; omega)
        rw [hlen] at hinv
        obtain ⟨N, hN⟩ := halts_stmt IH body _ hw _ hinv
        exact halts_succ N fun m hm' => by simp only [peS_withS, hEx, hm]; exact hN m hm'
  | .matchS x cs, A, hg, E, hi => by
    cases hA : A x with
    | none => exact absurd (hg (.err "non-static variable in match") (by simp [walkS, hA])) good_err
    | some rb =>
      obtain ⟨r, b⟩ := rb
      obtain ⟨t, t0, hEx, hE0, hle, _⟩ := hi x r b hA
      have hw : ∀ it ∈ walkCases P self A r cs, Good L R it :=
        fun it h => hg it (by simp [walkS, hA, h])
      cases hf : firstMatch t cs with
      | none => exact halts_succ 0 fun m _ => by simp only [peS_matchS, hEx, hf]; trivial
      | some bss =>
        obtain ⟨bs, ss⟩ := bss
        obtain ⟨p, hmem, hm⟩ := firstMatch_sub hf
        obtain ⟨hbs, hlen⟩ := matchTree_sub hm
        have hinv := inv_bind r t0 hE0 bs 0 A E hi (fun b hb => by have := hbs b hb; omega)
        rw [hlen] at hinv
        obtain ⟨N, hN⟩ := halts_mapM (fun m => peS P m (bindFrom 0 E (bs.map .code))) ss
          (halts_cases IH cs A r hw p ss hmem _ hinv)
        refine halts_succ (N + 1) fun m hm => ?_
        simp only [peS_matchS, hEx, hf]
        obtain ⟨k, rfl⟩ : ∃ k, m = k + 1 := ⟨m - 1, by omega⟩
        rw [peS_block]; exact notOOF_map _ (hN k (by omega))

theorem halts_stmts (IH : FrameIH P L R self E₀) : ∀ (ss : List Stmt) (A : AEnv),
    (∀ it ∈ walkSs P self A ss, Good L R it) → ∀ E, Inv E₀ A E → ∀ s ∈ ss, Halts (fun m => peS P m E s)
  | [], _, _, _, _ => by simp
  | s :: ss, A, hg, E, hi => by
    have h1 := halts_stmt IH s A (fun it h => hg it (by simp [walkSs, h])) E hi
    have h2 := halts_stmts IH ss A (fun it h => hg it (by simp [walkSs, h])) E hi
    intro s' hs'
    simp only [List.mem_cons] at hs'
    rcases hs' with h | h
    · rw [h]; exact h1
    · exact h2 s' h

theorem halts_cases (IH : FrameIH P L R self E₀) : ∀ (cs : List Case) (A : AEnv) (r : String),
    (∀ it ∈ walkCases P self A r cs, Good L R it) → ∀ p ss, Case.mk p ss ∈ cs →
    ∀ E, Inv E₀ (bindFrom 0 A (List.replicate (holes p) (r, true))) E →
    ∀ s ∈ ss, Halts (fun m => peS P m E s)
  | [], _, _, _, _, _, hmem, _, _ => by simp at hmem
  | .mk p' ss' :: cs, A, r, hg, p, ss, hmem, E, hi => by
    simp only [List.mem_cons, Case.mk.injEq] at hmem
    rcases hmem with ⟨hp, hss⟩ | hmem
    · rw [hp] at hi
      intro s hs
      rw [hss] at hs
      exact halts_stmts IH ss' _ (fun it h => hg it (by simp [walkCases, h])) E hi s hs
    · exact halts_cases IH cs A r (fun it h => hg it (by simp [walkCases, h])) p ss hmem E hi
end

end PE

namespace PE

theorem inv_entry {g : Func} {E : Env} (h : EntryInv g E) : Inv E (A₀ g) E := by
  intro x r b hx
  simp only [A₀] at hx
  split at hx
  · rename_i hc
    simp only [Option.some.injEq, Prod.mk.injEq] at hx
    obtain ⟨rfl, rfl⟩ := hx
    have hmem := List.contains_iff_mem.1 hc
    simp only [staticParams, List.mem_filter] at hmem
    obtain ⟨t, ht⟩ := h x hmem.1 hmem.2
    exact ⟨t, t, ht, ht, Nat.le_refl _, by simp⟩
  · simp at hx

/-- Every function body terminates, by well-founded induction on the measure `μ`. -/
theorem body_halts (P : Prog) (L R : String → Nat) (hgood : ∀ it ∈ allItems P, Good L R it) :
    ∀ g E, g ∈ P.funs → EntryInv g E → HaltsBody P g E := by
  suffices h : ∀ a, ∀ g E, μ L R g E = a → g ∈ P.funs → EntryInv g E → HaltsBody P g E from
    fun g E => h _ g E rfl
  refine lex_ind (Q := fun a => ∀ g E, μ L R g E = a → g ∈ P.funs → EntryInv g E → HaltsBody P g E) ?_
  intro a ih g E hμ hmem hent
  have IH : FrameIH P L R g E := fun g' E' hm' he' hlt => ih _ (hμ ▸ hlt) g' E' rfl hm' he'
  have hw : ∀ it ∈ walkSs P g (A₀ g) g.body, Good L R it := fun it h =>
    hgood it (List.mem_flatMap.2 ⟨g, hmem, h⟩)
  exact halts_mapM (fun m => peS P m E) g.body (halts_stmts IH g.body (A₀ g) hw E (inv_entry hent))

theorem good_of_check {P : Prog} (h : checkFixed P = []) :
    ∀ it ∈ allItems P, Good (rankL P (edgesOf (allItems P)))
      (rankR P (edgesOf (allItems P)) (rankL P (edgesOf (allItems P)))) it := by
  intro it hit
  have := List.filterMap_eq_nil_iff.1 h it hit
  cases it with
  | err m => simp at this
  | edge f g k =>
    simp only [Good]
    revert this
    split <;> simp_all

theorem find_zip_map (f : String → Expr) : ∀ (l : List String) (q : String), q ∈ l →
    (l.zip (l.map f)).find? (fun pa => pa.1 == q) = some (q, f q)
  | [], _, h => by simp at h
  | a :: l, q, h => by
    by_cases hq : a = q
    · subst hq; simp
    · have : q ∈ l := by
        simp only [List.mem_cons] at h
        rcases h with h | h
        · exact absurd h.symm hq
        · exact h
      simp [hq, find_zip_map f l q this]

/-- **Main theorem.** If the repaired checker reports no errors, the partial evaluator
terminates on every entry function `f` whose static (`$`) parameters are all bound to code. -/
theorem checkFixed_sound (P : Prog) (h : checkFixed P = []) (f : String) (g : Func)
    (hg : P.lookup f = some g) (static : Env)
    (hst : ∀ q ∈ g.params, isStaticName q = true → ∃ t, static q = some (.code t)) :
    ∃ N, ∀ m ≥ N, peTop P m static f ≠ .error .outOfFuel := by
  let args := g.params.map (fun x => if (static x).isSome then Expr.var x else .var "undefined")
  have hent : EntryInv g (staticEnv static g.params args) := by
    intro q hq hs
    obtain ⟨t, ht⟩ := hst q hq hs
    exact ⟨t, by simp [staticEnv, args, find_zip_map _ g.params q hq, ht]⟩
  obtain ⟨Nb, hNb⟩ := body_halts P _ _ (good_of_check h) g _ (lookup_mem hg) hent
  have hargs : ∀ a ∈ args.filter (fun a => (tryEval static a).isNone), Halts (fun m => peE P m static a) := by
    intro a ha
    have ha := (List.mem_filter.1 ha).1
    simp only [args, List.mem_map] at ha
    obtain ⟨x, _, rfl⟩ := ha
    split <;> exact halts_var P static _
  obtain ⟨Nd, hNd⟩ := halts_mapM (fun m => peE P m static) _ hargs
  refine ⟨max Nb Nd, fun m hm hm' => ?_⟩
  have : NotOOF (peTop P m static f) := by
    unfold peTop
    simp only [hg]
    unfold peFun
    simp only [List.length_map, ↓reduceIte]
    exact notOOF_bind (hNd m (by omega)) fun _ _ =>
      notOOF_bind (hNb m (by omega)) fun _ _ => by split <;> trivial
  rw [hm'] at this
  exact this

end PE

namespace PE
open Expr Stmt

/-- `function g($x) { return foo(g($x)); }` -/
def progA : Prog := ⟨[⟨"g", ["$x"], [.ret (.call 1 "foo" [.call 2 "g" [.var "$x"]])]⟩]⟩

/-- the swap program -/
def progB : Prog := ⟨[
  ⟨"a", ["$x"], [.matchS "$x" [.mk [.hole, .lit "+", .hole] [.ret (.call 1 "b" [.var "$x", .var "$1"])]]]⟩,
  ⟨"b", ["$p", "$q"], [.ret (.call 2 "c" [.var "$q", .var "$p"])]⟩,
  ⟨"c", ["$p", "$q"], [.ret (.call 3 "b" [.var "$p", .var "$q"])]⟩ ]⟩

private def eveCall (site : Nat) (e : String) : Expr := .call site "eve" [.var e, .var "env"]

/-- core of func.js.av -/
def funcJs : Prog := ⟨[
  ⟨"run", ["$prog", "args"], [
    .exprS (.prim "var env = {}" []),
    .withS [.hole, .hole] "$prog" (.block [
      .forOf "d" "$1"
        (.withS [.lit "def", .hole, .lit "(", .hole, .lit ")", .lit "=", .hole, .lit ";"] "d"
          (.exprS (.prim "env[_] = _" [.strOf (.var "$1"), .lam ["args"] [
              .exprS (.prim "var myEnv = Object.assign({}, env)" [.var "env"]),
              .forOf "f" "$2" (.exprS (.prim "myEnv[_] = args.shift()" [.strOf (.var "f"), .var "args"])),
              .ret (.call 1 "eve" [.var "$3", .var "myEnv"])]]))),
      .ret (.prim "env[_](args.slice())" [.strOf (.var "$2"), .var "env", .var "args"])])]⟩,
  ⟨"eve", ["$exp", "env"], [.matchS "$exp" [
    .mk [.holeK "Id"] [.ret (.prim "env[_]" [.var "env", .strOf (.var "$1")])],
    .mk [.holeK "Num"] [.ret (.call 10 "parseInt" [.strOf (.var "$1")])],
    .mk [.lit "true"] [.ret (.lit "true")],
    .mk [.lit "(", .hole, .lit ")"] [.ret (eveCall 11 "$1")],
    .mk [.lit "-", .hole] [.ret (.prim "-_" [eveCall 12 "$1"])],
    .mk [.hole, .lit "+", .hole] [.ret (.prim "_+_" [eveCall 13 "$1", eveCall 14 "$2"])],
    .mk [.lit "if", .hole, .lit "then", .hole, .lit "else", .hole, .lit "fi"]
      [.ret (.prim "_?_:_" [eveCall 15 "$1", eveCall 16 "$2", eveCall 17 "$3"])],
    .mk [.lit "let", .hole, .lit "=", .hole, .lit "in", .hole, .lit "end"] [
      .exprS (.prim "var letEnv = Object.assign({}, env)" [.var "env"]),
      .exprS (.prim "letEnv[_] = _" [.strOf (.var "$1"), eveCall 18 "$2"]),
      .ret (.call 19 "eve" [.var "$3", .var "letEnv"])],
    .mk [.hole, .lit "(", .hole, .lit ")"] [
      .exprS (.prim "var args = []" []),
      .forOf "a" "$2" (.exprS (.prim "args.push(_)" [eveCall 20 "a"])),
      .ret (.prim "env[_](args)" [.var "env", .strOf (.var "$1"), .var "args"])]]]⟩ ]⟩

theorem checkOrig_progA : checkOrig progA = [] := by decide
theorem checkOrig_progB : checkOrig progB = [] := by decide +kernel

def gA : Func := ⟨"g", ["$x"], [.ret (.call 1 "foo" [.call 2 "g" [.var "$x"]])]⟩

theorem progA_diverges_fun : ∀ n (E : Env) s, (E "$x").isSome →
    peFun (peE progA n) (peS progA n) E gA s [.var "$x"] = .error .outOfFuel := by
  intro n
  induction n using Nat.strongRecOn with
  | ind n ih =>
    intro E s halts_expr
    have hE' : (E "$x").isNone = false := by cases h : E "$x" <;> simp_all
    match n with
    | 0 => simp [peFun, gA, hE']
    | 1 => simp [peFun, gA, hE', peS_ret]
    | 2 => simp [peFun, gA, hE', peS_ret, peE_call, Prog.lookup, progA]
    | k + 3 =>
      have := ih k (by omega) (staticEnv E gA.params [.var "$x"]) 2 (by simp [staticEnv, gA, halts_expr])
      have halts_stmt : (staticEnv E ["$x"] [.var "$x"] "$x").isSome = true := by simp [staticEnv, halts_expr]
      simp [peFun, gA, hE', peS_ret, peE_call, Prog.lookup, progA] at this ⊢
      simp [halts_stmt, this]

def onePlusTwo : Tree := .node "Expr" [.node "Num" [.lit "1"], .lit "+", .node "Num" [.lit "2"]]
def stA : Env := upd (fun _ => none) "$x" (some (.code onePlusTwo))

theorem progA_diverges : ∀ n, peTop progA n stA "g" = .error .outOfFuel := by
  intro n
  have h := progA_diverges_fun n stA 0 (by simp [stA, upd])
  simpa [peTop, Prog.lookup, progA, stA, upd, gA] using h

def fb : Func := ⟨"b", ["$p", "$q"], [.ret (.call 2 "c" [.var "$q", .var "$p"])]⟩
def fc : Func := ⟨"c", ["$p", "$q"], [.ret (.call 3 "b" [.var "$p", .var "$q"])]⟩

theorem lookB : progB.lookup "b" = some fb := rfl
theorem lookC : progB.lookup "c" = some fc := rfl

theorem progB_bc_diverge : ∀ n,
    (∀ (E : Env) s x y, (E x).isSome → (E y).isSome →
      peFun (peE progB n) (peS progB n) E fb s [.var x, .var y] = .error .outOfFuel) ∧
    (∀ (E : Env) s x y, (E x).isSome → (E y).isSome →
      peFun (peE progB n) (peS progB n) E fc s [.var x, .var y] = .error .outOfFuel) := by
  intro n
  induction n using Nat.strongRecOn with
  | ind n ih =>
    have hn : ∀ {E : Env} {x}, (E x).isSome = true → (E x).isNone = false := by
      intro E x h; cases h' : E x <;> simp_all
    constructor <;> intro E s x y hx hy
    all_goals match n with
      | 0 => simp [peFun, fb, fc, hn hx, hn hy]
      | 1 => simp [peFun, fb, fc, hn hx, hn hy, peS_ret]
      | k + 2 =>
        have hS1 : (staticEnv E ["$p", "$q"] [.var x, .var y] "$p").isSome = true := by
          simp [staticEnv, hx]
        have hS2 : (staticEnv E ["$p", "$q"] [.var x, .var y] "$q").isSome = true := by
          simp [staticEnv, hy]
        have ihb := (ih k (by omega)).1 (staticEnv E ["$p", "$q"] [.var x, .var y]) 3 "$p" "$q" hS1 hS2
        have ihc := (ih k (by omega)).2 (staticEnv E ["$p", "$q"] [.var x, .var y]) 2 "$q" "$p" hS2 hS1
        unfold peFun
        simp only [fb, fc]
        simp [hn hx, hn hy, peS_ret, peE_call, lookB, lookC, hS1, hS2, ihb, ihc]

def fa : Func := ⟨"a", ["$x"], [.matchS "$x" [.mk [.hole, .lit "+", .hole] [.ret (.call 1 "b" [.var "$x", .var "$1"])]]]⟩
theorem lookA : progB.lookup "a" = some fa := rfl
theorem holeName0 : holeName 0 = "$1" := rfl
theorem holeName1 : holeName 1 = "$2" := rfl

theorem progB_diverges : ∀ n, peTop progB n stA "a" = .error .outOfFuel := by
  intro n
  have hst : stA "$x" = some (.code onePlusTwo) := rfl
  have hx : (staticEnv stA ["$x"] [.var "$x"] "$x") = some (.code onePlusTwo) := by
    simp [staticEnv, hst]
  have hm : firstMatch onePlusTwo [.mk [.hole, .lit "+", .hole] [.ret (.call 1 "b" [.var "$x", .var "$1"])]] =
      some ([.node "Num" [.lit "1"], .node "Num" [.lit "2"]], [.ret (.call 1 "b" [.var "$x", .var "$1"])]) := rfl
  have h1 : (bindFrom 0 (staticEnv stA ["$x"] [.var "$x"])
      ([Tree.node "Num" [.lit "1"], .node "Num" [.lit "2"]].map .code) "$x").isSome = true := by
    simp [bindFrom, upd, holeName0, holeName1, hx]
  have h2 : (bindFrom 0 (staticEnv stA ["$x"] [.var "$x"])
      ([Tree.node "Num" [.lit "1"], .node "Num" [.lit "2"]].map .code) "$1").isSome = true := by
    simp [bindFrom, upd, holeName0, holeName1]
  have hn : ∀ {E : Env} {x}, (E x).isSome = true → (E x).isNone = false := by
    intro E x h; cases h' : E x <;> simp_all
  match n with
  | 0 => simp [peTop, lookA, hst, fa, peFun]
  | 1 => simp [peTop, lookA, hst, fa, peFun, peS_matchS, hx, hm]
  | 2 => simp [peTop, lookA, hst, fa, peFun, peS_matchS, hx, hm, peS_block]
  | 3 => simp [peTop, lookA, hst, fa, peFun, peS_matchS, hx, hm, peS_block, peS_ret]
  | k + 4 =>
    have := (progB_bc_diverge k).1 _ 1 "$x" "$1" h1 h2
    simp only [List.map_cons, List.map_nil] at h1 h2 this
    unfold peTop
    simp only [lookA, fa]
    unfold peFun
    simp [hst, peS_matchS, hx, hm, peS_block, peS_ret, peE_call, lookB, h1, h2, this]
end PE

namespace PE
theorem checkFixed_progA : checkFixed progA = ["bad recursion: g -> g"] := by decide +kernel
theorem checkFixed_progB : checkFixed progB = ["bad recursion: b -> c"] := by decide +kernel
theorem checkOrig_funcJs : checkOrig funcJs = [] := by decide +kernel
theorem checkFixed_funcJs : checkFixed funcJs = [] := by decide +kernel
end PE
