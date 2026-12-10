module astvanish::demo::harel::Interpret

/*
 * Interpreter for Harel state charts, following the operational semantics of
 *
 *   Jürgen Ebert, "Efficient Interpretation of State Charts" (doc/statecharts-interpretation.pdf)
 *
 * A chart is first turned into the SCGraph of Section 2 (blobs, the contains-tree,
 * start blobs, and transitions). Then a step for event e in state s is computed as in Section 4/5:
 *
 *   T  := mkConflictFree(enabledTransitions(s, e))
 *   s' := mkState(mkComplete(augment(T, s)))
 *   R  := reactsWith(T)
 *
 * Mapping from the textual syntax to blobs:
 *   - the chart itself is the root XOR-blob q0;
 *   - a state with a single region is an XOR-blob if it has sub-states, and elementary otherwise;
 *   - a state with several regions (separated by "|") is an AND-blob whose sons are
 *     unnamed XOR-blobs, here named "<state>|<i>";
 *   - the start blob of an XOR-blob is the sub-state marked with "->" (or the first one, if none is marked);
 *   - a transition written inside a state's body has that state as its source.
 */

extend astvanish::demo::harel::StateCharts;

import List;
import Set;
import IO;

alias Blob = str;

data Kind = elemBlob() | xorBlob() | andBlob();

alias Tr = tuple[Blob source, Trans trans];

data SCGraph = scGraph(
  Blob root,
  map[Blob, Kind] kind,
  rel[Blob, Blob] contains,
  map[Blob, Blob] parent,
  map[Blob, Blob] startOf,
  set[Tr] transitions
);

public Blob ROOT = "⊤";

/*
 * Accessors on the concrete syntax
 */

list[Region] regions((Body)`<{Region "|"}+ rs>`) = [ r | Region r <- rs ];

list[State] subStates((Region)`<Elem* es>`) = [ s | (Elem)`<State s>` <- es ];

list[Trans] transitionsOf((Region)`<Elem* es>`) = [ t | (Elem)`<Trans t>` <- es ];

bool isDefault((State)`-\> <Id _> { <Body _> }`) = true;
default bool isDefault(State _) = false;

Blob nameOf((State)`<Initial? _> <Id n> { <Body _> }`) = "<n>";

str event((Trans)`<Id e> <Action? _> -\> <Id _>`) = "<e>";

Blob sink((Trans)`<Id _> <Action? _> -\> <Id t>`) = "<t>";

set[str] reactsWith((Trans)`<Id _> <Action? a> -\> <Id _>`) = { "<r>" | /(Action)`/ <Id r>` := a };

/*
 * Building the SCGraph (Section 2)
 */

SCGraph load(start[Chart] pt) = load(pt.top);

SCGraph load((Chart)`<State* states>`) {
  map[Blob, Kind] kind = ();
  rel[Blob, Blob] contains = {};
  map[Blob, Blob] startOf = ();
  set[Tr] trs = {};

  // a list of sibling states forms the XOR-blob x
  void addXor(Blob x, list[State] ss) {
    kind[x] = ss == [] ? elemBlob() : xorBlob();
    for (State s <- ss) {
      Blob q = addState(s);
      contains += {<x, q>};
      if (isDefault(s), x notin startOf) {
        startOf[x] = q;
      }
    }
    if (ss != [], x notin startOf) {
      startOf[x] = nameOf(ss[0]);
    }
  }

  Blob addState((State)`<Initial? _> <Id n> { <Body b> }`) {
    Blob q = "<n>";
    list[Region] rs = regions(b);
    trs += { <q, t> | Region r <- rs, Trans t <- transitionsOf(r) };
    if ([Region r] := rs) {
      addXor(q, subStates(r));
    }
    else {
      kind[q] = andBlob();
      for (int i <- index(rs)) {
        Blob x = "<q>|<i>";
        contains += {<q, x>};
        addXor(x, subStates(rs[i]));
      }
    }
    return q;
  }

  addXor(ROOT, [ s | State s <- states ]);

  map[Blob, Blob] parent = ( q : p | <p, q> <- contains );
  return scGraph(ROOT, kind, contains, parent, startOf, trs);
}

/*
 * The contains-tree: ancestors, least common ancestors, and vertical/horizontal blobs
 */

// q and all its ancestors, innermost first (reflexive-transitive closure of <-)
list[Blob] ancestors(SCGraph g, Blob q) {
  list[Blob] path = [q];
  while (q in g.parent) {
    q = g.parent[q];
    path += [q];
  }
  return path;
}

// p ->+ q
bool isProperAncestor(SCGraph g, Blob p, Blob q) = p != q && p in ancestors(g, q);

bool areVertical(SCGraph g, Blob q1, Blob q2)
  = isProperAncestor(g, q1, q2) || isProperAncestor(g, q2, q1);

bool areHorizontal(SCGraph g, Blob q1, Blob q2) {
  Blob l = lca(g, q1, q2);
  return l != q1 && l != q2;
}

// q1 * q2
Blob lca(SCGraph g, Blob q1, Blob q2) {
  set[Blob] up2 = toSet(ancestors(g, q2));
  return [ q | Blob q <- ancestors(g, q1), q in up2 ][0];
}

// blob(t) := source(t) * sink(t)
Blob blob(SCGraph g, Tr t) = lca(g, t.source, sink(t.trans));

/*
 * One step (Sections 4 and 5)
 */

// Walk up from each active blob to the innermost ancestor that has
// transitions triggered by e; this already solves source conflicts.
set[Tr] enabledTransitions(SCGraph g, set[Blob] s, str e) {
  set[Tr] result = {};
  for (Blob q <- s) {
    for (Blob p <- ancestors(g, q)) {
      set[Tr] ts = { t | Tr t <- g.transitions, t.source == p, event(t.trans) == e };
      if (ts != {}) {
        result += ts;
        break;
      }
    }
  }
  return result;
}

// Prefer the inner transition: first by sink conflict, then by blob conflict.
set[Tr] mkConflictFree(SCGraph g, set[Tr] ts)
  = { t1 | Tr t1 <- ts, !any(Tr t2 <- ts, t2 != t1, preferred(g, t2, t1)) };

bool preferred(SCGraph g, Tr t2, Tr t1) {
  Blob k1 = sink(t1.trans), k2 = sink(t2.trans);
  if (isProperAncestor(g, k1, k2)) return true;
  if (areVertical(g, k1, k2)) return false;
  return isProperAncestor(g, blob(g, t1), blob(g, t2));
}

// sinks of T, plus the blobs of s that are not inside the blob of any transition in T
set[Blob] augment(SCGraph g, set[Tr] ts, set[Blob] s)
  = { sink(t.trans) | Tr t <- ts }
  + { q | Blob q <- s, !any(Tr t <- ts, isProperAncestor(g, blob(g, t), q)) };

// add the missing sons of all AND-blobs above blobs in s
set[Blob] mkComplete(SCGraph g, set[Blob] s)
  = s + { q2 | Blob q <- s, Blob y <- ancestors(g, q), y != q, g.kind[y] == andBlob(),
               Blob q2 <- g.contains[y], !any(Blob x <- s, q2 in ancestors(g, x)) };

set[Blob] mkState(SCGraph g, set[Blob] s) = { *defaultBlobs(g, q) | Blob q <- s };

set[Blob] defaultBlobs(SCGraph g, Blob q) {
  switch (g.kind[q]) {
    case elemBlob(): return {q};
    case xorBlob():  return defaultBlobs(g, g.startOf[q]);
    case andBlob():  return { *defaultBlobs(g, q2) | Blob q2 <- g.contains[q] };
  }
  throw "unknown blob <q>";
}

set[Blob] initialState(SCGraph g) = mkState(g, {g.root});

alias MicroStep = tuple[str event, set[Tr] fired, set[str] responses, set[Blob] state];

// one step for event e in state s, also recording the transitions T that fired
MicroStep fire(SCGraph g, set[Blob] s, str e) {
  set[Tr] ts = mkConflictFree(g, enabledTransitions(g, s, e));
  set[Blob] s2 = mkState(g, mkComplete(g, augment(g, ts, s)));
  return <e, ts, { *reactsWith(t.trans) | Tr t <- ts }, s2>;
}

tuple[set[Blob] state, set[str] responses] step(SCGraph g, set[Blob] s, str e) {
  MicroStep m = fire(g, s, e);
  return <m.state, m.responses>;
}

// With broadcasting (end of Section 5), responses are fed back as events,
// in a sequence of micro-steps. This terminates only if the event/response
// graph is acyclic, hence the bound.
list[MicroStep] microSteps(SCGraph g, set[Blob] s, str e, int bound = 1000) {
  list[str] pending = [e];
  list[MicroStep] result = [];
  while ([str x, *str rest] := pending) {
    if (bound == 0) throw "broadcasting does not terminate";
    bound -= 1;
    MicroStep m = fire(g, s, x);
    result += [m];
    s = m.state;
    pending = rest + toList(m.responses);
  }
  return result;
}

tuple[set[Blob] state, set[str] responses] broadcastStep(SCGraph g, set[Blob] s, str e, int bound = 1000) {
  list[MicroStep] ms = microSteps(g, s, e, bound = bound);
  return <ms[-1].state, { *m.responses | MicroStep m <- ms }>;
}

/*
 * Static checks (names, and Constraint 1 of Section 3)
 */

list[str] check(SCGraph g) {
  list[str] msgs = [];
  for (Tr t <- g.transitions) {
    Blob k = sink(t.trans);
    if (k notin g.kind) {
      msgs += ["<t.trans.src>: undefined state <k>"];
    }
    else if (g.kind[blob(g, t)] == andBlob(), areHorizontal(g, t.source, k)) {
      msgs += ["<t.trans.src>: transition between orthogonal components (Constraint 1)"];
    }
  }
  return msgs;
}

/*
 * Running
 */

list[tuple[str event, set[str] responses, set[Blob] state]] run(start[Chart] pt, list[str] events, bool broadcast = false) {
  SCGraph g = load(pt);
  if (list[str] msgs := check(g), msgs != []) {
    throw "Ill-formed state chart: <msgs>";
  }
  set[Blob] s = initialState(g);
  trace = [<"", {}, s>];
  for (str e <- events) {
    <s, rs> = broadcast ? broadcastStep(g, s, e) : step(g, s, e);
    trace += [<e, rs, s>];
  }
  return trace;
}

void printRun(start[Chart] pt, list[str] events, bool broadcast = false) {
  for (<e, rs, s> <- run(pt, events, broadcast = broadcast)) {
    println("<e == "" ? "init" : e><rs == {} ? "" : "/<intercalate(",", sort(rs))>"> =\> {<intercalate(", ", sort(s))>}");
  }
}

str figure1 =
  "-\> A {
  '  b/x -\> J
  '  -\> B {
  '    c -\> A
  '    a/x -\> D
  '    b -\> C
  '  }
  '  C { }
  '}
  '
  'D {
  '  c -\> A
  '  b/y -\> J
  '
  '  -\> E { a -\> G }
  '  F { a -\> E }
  '  G { a -\> F }
  '
  '  |
  '
  '  -\> H { a -\> I }
  '  I { }
  '}
  '
  'J { a -\> C }";

// The run described in Section 2: a, a, a, b
void demo() = printRun(parseChart(figure1), ["a", "a", "a", "b"]);

// A microwave oven: door/oven, light and power level run in parallel;
// the light reacts to the oven's heatOn/heatOff responses (broadcasting).
void demoMicrowave()
  = printRun(parseChart(|project://astvanish/src/main/rascal/astvanish/demo/harel/microwave.sc|),
      ["plug", "digit", "digit", "power", "start", "open", "close", "start", "timeout", "open", "close", "unplug"],
      broadcast = true);

// A car's body/cockpit controller: seven orthogonal regions while the ignition is on;
// the screen reacts to the drivetrain's cameraOn/cameraOff responses (broadcasting).
void demoCar()
  = printRun(parseChart(|project://astvanish/src/main/rascal/astvanish/demo/harel/car.sc|),
      ["remoteStart", "ac", "ignitionOff", "lock", "unlock", "ignitionOn", "lightSwitch", "lightSwitch",
       "shiftReverse", "brake", "shiftDrive", "release", "wiperUp", "navButton", "destination",
       "setCruise", "highBeam", "left", "brake", "resume", "arrived", "shiftPark", "ignitionOff"],
      broadcast = true);
