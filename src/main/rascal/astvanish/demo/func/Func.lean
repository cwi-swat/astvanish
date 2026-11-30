/-!
# Func: a Lean 4 formalization of `func.js.av`

This file formalizes the definitional interpreter for the Func language written in
match-enhanced JavaScript (`func.js.av`, grammar in `astvanish/demo/Func.rsc`).

It contains:

* `Expr`, `Def`, `Prog`: abstract syntax (one constructor per `case` in `eve`;
  the binary arithmetic/comparison cases are grouped under `Expr.bin`).
* `Value`: the JS values Func programs can produce: numbers, booleans,
  `undefined`, and function objects.
* JS coercions used by `eve`: `truthy` (ToBoolean), `toNum` (ToNumber), `strictEq` (`===`).
* `eval`: a fuel-indexed executable interpreter mirroring `eve` case by case.
* `run`: mirrors `run` (build the global environment, call `main`).
* `Eval` / `EvalArgs`: a big-step relational semantics of the same language.
* `eval_sound` / `run_sound`: the interpreter is sound w.r.t. the relational semantics.

## How the JS is modelled

* `env` is a JS object mapping names to values; missing keys read as `undefined`.
  It is modelled as a total function `Env := Name → Value` defaulting to `.undef`.
* There is a single namespace: functions are values in `env`, so a variable can
  name a function (`g` in `def app(g, x) = g(x)`), and a parameter or `let` can
  shadow a function. Func is therefore higher-order, and this model keeps that.
* A function body runs in a *copy of the global env* extended with its parameters
  (`Object.assign({}, env)`), not in the caller's env. Function values do not
  need to capture an environment, so `Value.fn` only stores the `Def`.
* Parameters are bound in order by `args.shift()`: missing arguments become
  `undefined`, extra arguments are ignored, and a repeated parameter name keeps the
  last binding.
* Later `def`s with the same name overwrite earlier ones.
* `&&` / `||` short-circuit and return one of their *operands* (so `3 && 4` is
  `4`); `if` and `!` use JS truthiness; arithmetic and comparisons apply ToNumber
  (so `true + 1` is `2`); `==` / `!=` are `===` / `!==`.
* Arguments are evaluated left to right *before* the callee is looked up, as in
  `eve`.

## Deliberate deviations (the "modelled fragment")

1. JS numbers are doubles; here they are `Int`. The two agree as long as every
   intermediate magnitude stays below 2^53. That bound also makes
   `Math.trunc(a / b)` exact, which is `Int.tdiv`; JS `%` is `Int.tmod`.
2. Anything that would produce `NaN` or `±Infinity` raises `Err.nan` instead of
   continuing. This covers division or modulo by zero and arithmetic or comparison
   on `undefined` or on functions. JS would keep computing with `NaN`; for example
   `u < 1` with `u` unbound is `false` in JS but an error here.
3. In JS, `env` inherits from `Object.prototype`, so names like `toString` or
   `constructor` resolve to built-in functions even when unbound. Here they are
   `undefined` unless the program binds them.
4. Function identity (`===` on functions) compares `def` names. This matches JS
   because each `def` creates exactly one function object, and only the last `def`
   for a given name survives in `env`.
5. JS stack overflow corresponds to running out of `fuel` (`Err.outOfFuel`). Fuel
   bounds the recursion depth of `eval`, not the number of steps.
-/

namespace Func

abbrev Name := String

/-! ## Syntax -/

/-- Binary operators that evaluate both operands strictly (everything except `&&`, `||`). -/
inductive BinOp where
  | mul | div | mod
  | add | sub
  | lt | le | gt | ge
  | eq | neq
  deriving Repr, DecidableEq, Inhabited

inductive Expr where
  | var   (x : Name)                       -- _@Id
  | num   (n : Nat)                        -- _@Num
  | tru                                    -- true
  | fls                                    -- false
  | paren (e : Expr)                       -- ( _ )
  | neg   (e : Expr)                       -- - _
  | not   (e : Expr)                       -- ! _
  | bin   (op : BinOp) (l r : Expr)        -- _ * _, _ / _, ..., _ != _
  | and   (l r : Expr)                     -- _ && _
  | or    (l r : Expr)                     -- _ || _
  | ite   (c t e : Expr)                   -- if _ then _ else _ fi
  | letE  (x : Name) (e body : Expr)       -- let _ = _ in _ end
  | call  (f : Name) (args : List Expr)    -- _ ( _ )
  deriving Repr, Inhabited

/-- `def name(params) = body;` -/
structure Def where
  name   : Name
  params : List Name
  body   : Expr
  deriving Repr, Inhabited

/-- `Def* defs Id main` -/
structure Prog where
  defs : List Def
  main : Name
  deriving Repr, Inhabited

/-! ## Values, environments, errors -/

inductive Value where
  | num   (n : Int)
  | bool  (b : Bool)
  | undef
  | fn    (d : Def)   -- a JS function object created by `run` for `def d`
  deriving Repr, Inhabited

abbrev Env := Name → Value

def Env.empty : Env := fun _ => .undef

/-- `ρ[x] = v` on a fresh copy (`Object.assign({}, ρ)` followed by an assignment). -/
def Env.set (ρ : Env) (x : Name) (v : Value) : Env :=
  fun y => if y = x then v else ρ y

inductive Err where
  /-- The JS result would be `NaN`/`Infinity` (outside the modelled fragment). -/
  | nan (why : String)
  /-- JS `TypeError: env[f] is not a function`. -/
  | notAFunction (f : Name)
  /-- Recursion depth exhausted (JS: stack overflow). -/
  | outOfFuel
  deriving Repr, Inhabited

/-! ## JS coercions -/

/-- ToBoolean. -/
def Value.truthy : Value → Bool
  | .num n  => n != 0
  | .bool b => b
  | .undef  => false
  | .fn _   => true

/-- ToNumber, restricted to results that are finite integers. -/
def Value.toNum : Value → Except Err Int
  | .num n  => .ok n
  | .bool b => .ok (if b then 1 else 0)
  | .undef  => .error (.nan "ToNumber(undefined)")
  | .fn d   => .error (.nan s!"ToNumber(function {d.name})")

/-- `===` -/
def Value.strictEq : Value → Value → Bool
  | .num a,  .num b  => a == b
  | .bool a, .bool b => a == b
  | .undef,  .undef  => true
  | .fn f,   .fn g   => f.name == g.name
  | _,       _       => false

def BinOp.apply : BinOp → Value → Value → Except Err Value
  | .mul, a, b => do return .num ((← a.toNum) * (← b.toNum))
  | .div, a, b => do                                   -- Math.trunc(a / b)
      let x ← a.toNum
      let y ← b.toNum
      if y = 0 then throw (.nan "division by zero") else return .num (x.tdiv y)
  | .mod, a, b => do                                   -- a % b (sign of dividend)
      let x ← a.toNum
      let y ← b.toNum
      if y = 0 then throw (.nan "modulo by zero") else return .num (x.tmod y)
  | .add, a, b => do return .num ((← a.toNum) + (← b.toNum))
  | .sub, a, b => do return .num ((← a.toNum) - (← b.toNum))
  | .lt,  a, b => do return .bool (decide ((← a.toNum) <  (← b.toNum)))
  | .le,  a, b => do return .bool (decide ((← a.toNum) <= (← b.toNum)))
  | .gt,  a, b => do return .bool (decide ((← a.toNum) >  (← b.toNum)))
  | .ge,  a, b => do return .bool (decide ((← a.toNum) >= (← b.toNum)))
  | .eq,  a, b => pure (.bool (a.strictEq b))
  | .neq, a, b => pure (.bool (!a.strictEq b))

/-! ## Function call and program setup -/

/-- `for (const f of params) myEnv[f] = args.shift();` starting from `myEnv = copy of ρ`. -/
def bindParams (ρ : Env) : List Name → List Value → Env
  | [],      _       => ρ
  | x :: xs, []      => bindParams (ρ.set x .undef) xs []
  | x :: xs, v :: vs => bindParams (ρ.set x v) xs vs

/-- The global `env` after the `for (const d of $1)` loop in `run`. -/
def Prog.globals (p : Prog) : Env :=
  p.defs.foldl (fun ρ d => ρ.set d.name (.fn d)) Env.empty

/-! ## Executable interpreter (mirrors `eve`) -/

/-- `eval genv fuel ρ e` is `eve(e, ρ)`. `genv` is the global env that every
function body starts from. -/
def eval (genv : Env) : Nat → Env → Expr → Except Err Value
  | 0, _, _ => throw .outOfFuel
  | fuel + 1, ρ, e =>
    match e with
    | .var x    => pure (ρ x)
    | .num n    => pure (.num n)
    | .tru      => pure (.bool true)
    | .fls      => pure (.bool false)
    | .paren e  => eval genv fuel ρ e
    | .neg e    => do return .num (-(← (← eval genv fuel ρ e).toNum))
    | .not e    => do return .bool (!(← eval genv fuel ρ e).truthy)
    | .bin op l r => do
        let a ← eval genv fuel ρ l
        let b ← eval genv fuel ρ r
        op.apply a b
    | .and l r => do
        let a ← eval genv fuel ρ l
        if a.truthy then eval genv fuel ρ r else pure a
    | .or l r => do
        let a ← eval genv fuel ρ l
        if a.truthy then pure a else eval genv fuel ρ r
    | .ite c t e => do
        if (← eval genv fuel ρ c).truthy then eval genv fuel ρ t else eval genv fuel ρ e
    | .letE x e body => do
        let v ← eval genv fuel ρ e
        eval genv fuel (ρ.set x v) body
    | .call f args => do
        let vs ← args.mapM (eval genv fuel ρ)
        match ρ f with
        | .fn d => eval genv fuel (bindParams genv d.params vs) d.body
        | _     => throw (.notAFunction f)

/-- `run(prog, args)` -/
def run (fuel : Nat) (p : Prog) (args : List Value) : Except Err Value :=
  let genv := p.globals
  match genv p.main with
  | .fn d => eval genv fuel (bindParams genv d.params args) d.body
  | _     => throw (.notAFunction p.main)

/-! ## Big-step relational semantics

`Eval genv ρ e v`: under global env `genv` and local env `ρ`, `e` evaluates to `v`.
Only successful evaluations are derivable; the error outcomes of `eval` have no
derivation. -/

mutual
inductive Eval (genv : Env) : Env → Expr → Value → Prop where
  | var {ρ : Env} {x : Name} :
      Eval genv ρ (.var x) (ρ x)
  | num {ρ : Env} {n : Nat} :
      Eval genv ρ (.num n) (.num n)
  | tru {ρ : Env} :
      Eval genv ρ .tru (.bool true)
  | fls {ρ : Env} :
      Eval genv ρ .fls (.bool false)
  | paren {ρ : Env} {e : Expr} {v : Value} :
      Eval genv ρ e v → Eval genv ρ (.paren e) v
  | neg {ρ : Env} {e : Expr} {v : Value} {n : Int} :
      Eval genv ρ e v → v.toNum = .ok n → Eval genv ρ (.neg e) (.num (-n))
  | not {ρ : Env} {e : Expr} {v : Value} :
      Eval genv ρ e v → Eval genv ρ (.not e) (.bool (!v.truthy))
  | bin {ρ : Env} {op : BinOp} {l r : Expr} {a b v : Value} :
      Eval genv ρ l a → Eval genv ρ r b → op.apply a b = .ok v →
      Eval genv ρ (.bin op l r) v
  | andT {ρ : Env} {l r : Expr} {a v : Value} :
      Eval genv ρ l a → a.truthy = true → Eval genv ρ r v → Eval genv ρ (.and l r) v
  | andF {ρ : Env} {l r : Expr} {a : Value} :
      Eval genv ρ l a → a.truthy = false → Eval genv ρ (.and l r) a
  | orT {ρ : Env} {l r : Expr} {a : Value} :
      Eval genv ρ l a → a.truthy = true → Eval genv ρ (.or l r) a
  | orF {ρ : Env} {l r : Expr} {a v : Value} :
      Eval genv ρ l a → a.truthy = false → Eval genv ρ r v → Eval genv ρ (.or l r) v
  | iteT {ρ : Env} {c t e : Expr} {a v : Value} :
      Eval genv ρ c a → a.truthy = true → Eval genv ρ t v → Eval genv ρ (.ite c t e) v
  | iteF {ρ : Env} {c t e : Expr} {a v : Value} :
      Eval genv ρ c a → a.truthy = false → Eval genv ρ e v → Eval genv ρ (.ite c t e) v
  | letE {ρ : Env} {x : Name} {e body : Expr} {a v : Value} :
      Eval genv ρ e a → Eval genv (ρ.set x a) body v → Eval genv ρ (.letE x e body) v
  | call {ρ : Env} {f : Name} {args : List Expr} {vs : List Value} {d : Def} {v : Value} :
      EvalArgs genv ρ args vs → ρ f = .fn d →
      Eval genv (bindParams genv d.params vs) d.body v →
      Eval genv ρ (.call f args) v

inductive EvalArgs (genv : Env) : Env → List Expr → List Value → Prop where
  | nil {ρ : Env} : EvalArgs genv ρ [] []
  | cons {ρ : Env} {a : Expr} {as : List Expr} {v : Value} {vs : List Value} :
      Eval genv ρ a v → EvalArgs genv ρ as vs → EvalArgs genv ρ (a :: as) (v :: vs)
end

/-- `run(p, args)` returns `v`. -/
def Runs (p : Prog) (args : List Value) (v : Value) : Prop :=
  ∃ d, p.globals p.main = .fn d ∧ Eval p.globals (bindParams p.globals d.params args) d.body v


/-! ## Soundness of the interpreter -/

private theorem except_bind_eq_ok {ε α β : Type} {x : Except ε α} {f : α → Except ε β} {b : β} :
    (x >>= f) = .ok b ↔ ∃ a, x = .ok a ∧ f a = .ok b := by
  cases x <;> simp [bind, Except.bind]

theorem evalArgs_sound {genv ρ : Env} {fuel : Nat}
    (ih : ∀ e v, eval genv fuel ρ e = .ok v → Eval genv ρ e v) :
    ∀ (args : List Expr) (vs : List Value),
      args.mapM (eval genv fuel ρ) = .ok vs → EvalArgs genv ρ args vs
  | [], vs, h => by
      simp [List.mapM_nil, pure, Except.pure] at h; subst h; exact .nil
  | a :: as, vs, h => by
      simp only [List.mapM_cons, except_bind_eq_ok] at h
      obtain ⟨v, hv, vs', hvs, h⟩ := h
      simp [pure, Except.pure] at h; subst h
      exact .cons (ih a v hv) (evalArgs_sound ih as vs' hvs)

theorem eval_sound (genv : Env) :
    ∀ (fuel : Nat) (ρ : Env) (e : Expr) (v : Value),
      eval genv fuel ρ e = .ok v → Eval genv ρ e v := by
  intro fuel
  induction fuel with
  | zero => intro ρ e v h; simp [eval, throw, throwThe, MonadExceptOf.throw] at h
  | succ fuel ih =>
    intro ρ e v h
    cases e with
    | var x => simp [eval, pure, Except.pure] at h; subst h; exact .var
    | num n => simp [eval, pure, Except.pure] at h; subst h; exact .num
    | tru => simp [eval, pure, Except.pure] at h; subst h; exact .tru
    | fls => simp [eval, pure, Except.pure] at h; subst h; exact .fls
    | paren e => simp only [eval] at h; exact .paren (ih _ _ _ h)
    | neg e =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, n, hn, h⟩ := h
      simp [pure, Except.pure] at h; subst h
      exact .neg (ih _ _ _ ha) hn
    | not e =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, h⟩ := h
      simp [pure, Except.pure] at h; subst h
      exact .not (ih _ _ _ ha)
    | bin op l r =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, b, hb, h⟩ := h
      exact .bin (ih _ _ _ ha) (ih _ _ _ hb) h
    | and l r =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, h⟩ := h
      cases hT : a.truthy
      · simp [hT, pure, Except.pure] at h; subst h; exact .andF (ih _ _ _ ha) hT
      · simp [hT] at h; exact .andT (ih _ _ _ ha) hT (ih _ _ _ h)
    | or l r =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, h⟩ := h
      cases hT : a.truthy
      · simp [hT] at h; exact .orF (ih _ _ _ ha) hT (ih _ _ _ h)
      · simp [hT, pure, Except.pure] at h; subst h; exact .orT (ih _ _ _ ha) hT
    | ite c t e =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, h⟩ := h
      cases hT : a.truthy
      · simp [hT] at h; exact .iteF (ih _ _ _ ha) hT (ih _ _ _ h)
      · simp [hT] at h; exact .iteT (ih _ _ _ ha) hT (ih _ _ _ h)
    | letE x e body =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨a, ha, h⟩ := h
      exact .letE (ih _ _ _ ha) (ih _ _ _ h)
    | call f args =>
      simp only [eval, except_bind_eq_ok] at h
      obtain ⟨vs, hvs, h⟩ := h
      split at h
      · rename_i d hf
        exact .call (evalArgs_sound (ih ρ) args vs hvs) hf (ih _ _ _ h)
      · simp [throw, throwThe, MonadExceptOf.throw] at h

/-- Soundness of `run`: whatever the interpreter returns is a result of the relational semantics. -/
theorem run_sound {fuel : Nat} {p : Prog} {args : List Value} {v : Value}
    (h : run fuel p args = .ok v) : Runs p args v := by
  unfold run at h
  simp only at h
  split at h
  · rename_i d hd
    exact ⟨d, hd, eval_sound _ _ _ _ _ h⟩
  · simp [throw, throwThe, MonadExceptOf.throw] at h

/-! ## Examples

ASTs for the programs in `factorial.func` and `exprs.func`. The expected results
come from running the compiled JS (`factorial-run.js`, `exprs-run.js`) under Node. -/

section Examples

instance {n : Nat} : OfNat Expr n := ⟨.num n⟩
instance : Add Expr := ⟨.bin .add⟩
instance : Sub Expr := ⟨.bin .sub⟩
instance : Mul Expr := ⟨.bin .mul⟩
instance : Div Expr := ⟨.bin .div⟩
instance : Mod Expr := ⟨.bin .mod⟩
instance : Neg Expr := ⟨.neg⟩

private def V (x : Name) : Expr := .var x
private def lt  (l r : Expr) : Expr := .bin .lt l r
private def le  (l r : Expr) : Expr := .bin .le l r
private def gt  (l r : Expr) : Expr := .bin .gt l r
private def ge  (l r : Expr) : Expr := .bin .ge l r
private def eq  (l r : Expr) : Expr := .bin .eq l r
private def neq (l r : Expr) : Expr := .bin .neq l r

/-- Run with plenty of fuel and project out an integer result. -/
private def runInt (p : Prog) (args : List Int) : Option Int :=
  match run 10000 p (args.map .num) with
  | .ok (.num n) => some n
  | _ => none

/-- `factorial.func` -/
def factorialProg : Prog where
  defs := [
    { name := "factorial", params := ["n"],
      body := .ite (gt (V "n") 1) (V "n" * .call "factorial" [V "n" - 1]) 1 },
    { name := "power", params := ["x", "n"],
      body := .ite (gt (V "n") 0) (V "x" * .call "power" [V "x", V "n" - 1]) 1 } ]
  main := "power"

/-- `exprs.func` -/
def exprsProg : Prog where
  defs := [
    { name := "fact", params := ["n"],
      body := .ite (le (V "n") 1) 1 (V "n" * .call "fact" [V "n" - 1]) },
    { name := "gcd", params := ["a", "b"],
      body := .ite (eq (V "b") 0) (V "a") (.call "gcd" [V "b", V "a" % V "b"]) },
    { name := "test", params := ["x", "y"],
      body :=
        .letE "s" (V "x" + V "y") <|
        .letE "d" (.paren (V "x" - V "y") / 2) <|
          .ite (.or (.not (.paren (ge (V "s") 10)))
                    (.and (neq (V "x") (V "y")) (lt (-(V "x")) (-3 + 0))))
               (V "s" * V "d" - V "x" % 3)
               (.call "gcd" [V "x", V "y"] + .call "fact" [5]) },
    { name := "bools", params := ["a"],
      body := .ite (.and (eq (gt (V "a") 0) .tru) (neq .fls (.paren (lt (V "a") 0)))) 1 0 },
    { name := "main", params := ["x", "y"],
      body := .call "test" [V "x", V "y"] * 1000 + .call "bools" [V "x"] * 100
              + .call "gcd" [V "x" * 7, V "y" * 7]
              - .paren (V "x" / V "y") - .paren (-(V "x") % V "y") } ]
  main := "main"

#guard runInt factorialProg [2, 10] == some 1024
#guard runInt exprsProg [3, 4]   == some 10
#guard runInt exprsProg [12, 5]  == some 51007
#guard runInt exprsProg [10, 10] == some 130069
#guard runInt exprsProg [-7, 3]  == some 20994
#guard runInt exprsProg [5, 2]   == some 5006

/-- Higher-order use through the shared namespace: `def app(g, x) = g(x); def inc(y) = y + 1; app`. -/
def hoProg : Prog where
  defs := [ { name := "app", params := ["g", "x"], body := .call "g" [V "x"] },
            { name := "inc", params := ["y"], body := V "y" + 1 } ]
  main := "app"

#guard (match run 100 hoProg [.fn hoProg.defs[1]!, .num 41] with
        | .ok (.num 42) => true | _ => false)

-- /-- `&&` returns an operand, not a boolean: `3 && 4` is `4`. -/
-- #guard (match eval Env.empty 10 Env.empty (.and 3 4) with
--         | .ok (.num 4) => true | _ => false)

end Examples

end Func
