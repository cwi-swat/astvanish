module astvanish::Check

import astvanish::MatchJS;
import Message;
import List;
import Relation;
import Set;
import ParseTree;
import String;

@synopsis{Abstract static environment: each static variable is a sub-tree of the static parameter `root`}
@description{
`strict` means a *proper* sub-tree. Variables bound by `match`/`with` holes and `for` elements
are strict, since they are children of their subject. Static parameters map to themselves,
non-strictly.
}
alias AEnv = map[str var, tuple[str root, bool strict] path];

@synopsis{How the first static argument of a call relates to the caller's first static parameter}
data EdgeKind
    = strict() // a proper sub-tree of it
    | weak()   // the same tree (or the callee has no static parameters)
    | other()  // unrelated
    ;

alias Edges = rel[str caller, str callee, EdgeKind kind, loc site];

@synopsis{Check binding times and termination of partial evaluation}
@description{
If `check` reports no errors, partial evaluation (`PEval.rsc`) terminates for every entry
function whose static (`$`) parameters are all bound to code. See `PEval.lean`
(`checkFixed_sound`) for the formalization and proof.

1. Binding times: static variables may only be used as `match`/`with` subjects, `for`
   collections, `.toString()`/`.src` receivers, or as arguments for static parameters.
   Every expression is visited, including call arguments.
2. Termination: every call between known functions gives a call-graph edge. Each edge must
   decrease the measure `(L(f), size of f's first static argument, R(f))` lexicographically:
   - `L(f)` is the number of functions reachable from `f`, so calls into a different
     strongly connected component always decrease it.
   - Inside a component, a call must pass a sub-tree of the caller's first static argument
     as the callee's first static argument. Every cycle must pass a *proper* sub-tree at
     least once; `R(f)` ranks the non-strict calls inside a component.
}
set[Message] check(start[Source] code) {
    map[str, Function] funcs = ();
    top-down-break visit (code) {
        case Function f: {
            if (f has name) {
                funcs["<f.name>"] = f;
            }
        }
    }

    set[Message] msgs = {};
    Edges edges = {};

    // the function whose body is currently being walked
    str self = "";

    void walkFor(Id k, Expression e, Statement body, AEnv env) {
        if ((Expression)`<Id y>` := e, "<y>" in env) {
            walk(body, env + ("<k>": <env["<y>"].root, true>));
        }
        else {
            // a dynamic collection: the loop variable is dynamic (and may shadow a static one)
            walk(e, env);
            walk(body, ( v : env[v] | str v <- env, v != "<k>" ));
        }
    }

    void walkCall(Id f, {Expression ","}* args, AEnv env) {
        if ("<f>" notin funcs) {
            for (Expression a <- args) {
                walk(a, env);
            }
            return;
        }

        Function g = funcs["<f>"];
        list[str] ps = [ "<p>" | Id p <- g.parameters ];
        list[Expression] as = [ a | Expression a <- args ];
        if (size(ps) != size(as)) {
            msgs += {error("wrong number of arguments, expected <size(ps)>, got <size(as)>", f.src)};
            return;
        }

        for (int i <- index(ps)) {
            if (isStatic(ps[i])) {
                if (!((Expression)`<Id x>` := as[i] && "<x>" in env)) {
                    msgs += {error("static parameter <ps[i]> must receive a static variable", as[i].src)};
                }
            }
            else if ((Expression)`<Id x>` := as[i], "<x>" in env) {
                msgs += {error("passing static variable to dynamic parameter <ps[i]>", x.src)};
            }
            else {
                walk(as[i], env);
            }
        }

        edges += {<self, "<f>", edgeKind(principal(funcs[self]), ps, as, env), f.src>};
    }

    void walk(Tree t, AEnv env) {
        switch (t) {
            case (Statement)`match (<Expression e>) {<MatchCase* cases>}`: {
                if ((Expression)`<Id x>` := e, "<x>" in env) {
                    for ((MatchCase)`case <Pattern p>: <Statement* ss>` <- cases) {
                        walk(ss, bindHoles(env, p, env["<x>"].root));
                    }
                }
                else {
                    msgs += {error("only static variables allowed in match", e.src)};
                }
            }

            case (Statement)`with (<Pattern p> : <Expression e>) <Statement s>`: {
                if ((Expression)`<Id x>` := e, "<x>" in env) {
                    walk(s, bindHoles(env, p, env["<x>"].root));
                }
                else {
                    msgs += {error("only static variables allowed in with", e.src)};
                }
            }

            case (Statement)`for (const <Id k> of <Expression e>) <Statement s>`:
                walkFor(k, e, s, env);

            case (Statement)`for (let <Id k> of <Expression e>) <Statement s>`:
                walkFor(k, e, s, env);

            // these two are special because they have meaning both statically and dynamically
            case (Expression)`<Expression obj>.toString()`: {
                if ((Expression)`<Id _>` !:= obj) {
                    walk(obj, env);
                }
            }

            case (Expression)`<Expression obj>.src`: {
                if ((Expression)`<Id _>` !:= obj) {
                    walk(obj, env);
                }
            }

            case (Expression)`<Id f>(<{Expression ","}* args>)`:
                walkCall(f, args, env);

            // after the previous cases, a static variable is an error
            case (Expression)`<Id x>`: {
                if ("<x>" in env) {
                    msgs += {error("static variable leaking into dynamic world", x.src)};
                }
            }

            default: {
                if (appl(_, list[Tree] kids) := t) {
                    for (Tree kid <- kids) {
                        walk(kid, env);
                    }
                }
            }
        }
    }

    for (str f <- funcs) {
        self = f;
        AEnv env0 = ( x : <x, false> | Id p <- funcs[f].parameters, str x := "<p>", isStatic(x) );
        walk(funcs[f].statements, env0);
    }

    msgs += checkEdges(edges);

    return msgs;
}

@synopsis{Check that every call decreases the lexicographic measure `(L, size, R)`}
set[Message] checkEdges(Edges edges) {
    rel[str, str] calls = edges<caller, callee>;
    rel[str, str] reach = calls*;

    // L(f): number of functions reachable from f; constant on a strongly connected component
    map[str, int] L = ( f : size(reach[f]) | str f <- carrier(calls) );

    // R(f): functions reachable via non-strict calls inside a component
    rel[str, str] weakCalls = { <f, g> | <str f, str g, weak(), _> <- edges, L[f] == L[g] };
    rel[str, str] weakReach = weakCalls+;
    int R(str f) = size(weakReach[f]);

    set[Message] msgs = {};
    for (<str f, str g, EdgeKind k, loc site> <- edges) {
        switch (k) {
            case strict(): ; // always fine: L(g) <= L(f) for every call f -> g
            case weak(): {
                if (!(L[g] < L[f] || (L[g] == L[f] && R(g) < R(f)))) {
                    msgs += {error("bad recursion: <f> -\> <g> is part of a cycle in which the first static argument never gets smaller", site)};
                }
            }
            case other(): {
                if (!(L[g] < L[f])) {
                    msgs += {error("bad recursion: <f> -\> <g> is recursive, but its first static argument is not a sub-tree of the first static parameter of <f>", site)};
                }
            }
        }
    }
    return msgs;
}

@synopsis{The first static parameter of a function, if any}
list[str] principal(Function f) = [ x | Id p <- f.parameters, str x := "<p>", isStatic(x) ][..1];

@synopsis{Classify how a call's first static argument relates to the caller's first static parameter}
EdgeKind edgeKind(list[str] selfPrincipal, list[str] ps, list[Expression] as, AEnv env) {
    list[str] statics = [ p | str p <- ps, isStatic(p) ];
    if (statics == []) {
        return weak();
    }
    int i = indexOf(ps, statics[0]);
    if ((Expression)`<Id x>` := as[i], "<x>" in env, <str root, bool isStrict> := env["<x>"]) {
        if (selfPrincipal == [root]) {
            return isStrict ? strict() : weak();
        }
    }
    return other();
}

@synopsis{Bind the pattern variables `$1`, `$2`, ... as proper sub-trees of `root`}
AEnv bindHoles(AEnv env, Pattern p, str root) {
    list[Token] vars = [ tok | Token tok <- p.tokens, isVar(tok) ];
    return env + ( "$<i + 1>" : <root, true> | int i <- [0..size(vars)] );
}

@synopsis{Determine if a token is variable placeholder}
bool isVar((Token)`_`) = true;
bool isVar((Token)`_@<PatternId _>`) = true;
default bool isVar(Token _) = false;

@synopsis{Determine if an identifier is static according to the $-naming convention}
bool isStatic(Id x) = isStatic("<x>");
bool isStatic(str x) = startsWith(x, "$");
