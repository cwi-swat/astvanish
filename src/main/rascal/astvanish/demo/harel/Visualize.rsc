module astvanish::demo::harel::Visualize

/*
 * Visualization of Harel state charts with vis::Graphs (cytoscape.js).
 *
 * Composite states are drawn as cytoscape compound nodes, laid out with the
 * fcose layout, which supports nesting. The orthogonal components of an
 * AND-state are drawn as dashed, unlabeled boxes inside it, and every start
 * state gets an incoming arrow from a small black dot, as in Harel's drawings.
 *
 * vis::Graphs supports neither compound nodes nor fcose out of the box, so this
 * module extends its data types (the JSON writer only emits keyword fields that
 * are set, so the extensions are invisible unless used), and loads the fcose
 * scripts via the page header.
 *
 * Usage:
 *   visualize(|project://astvanish/src/main/rascal/astvanish/demo/harel/car.sc|)
 *   visualizeRun(|project://astvanish/src/main/rascal/astvanish/demo/harel/microwave.sc|, ["plug", "digit", "start"], broadcast=true)
 *   animate(|project://astvanish/src/main/rascal/astvanish/demo/harel/microwave.sc|,
 *     ["plug", "digit", "start", "open", "close", "start", "timeout"], broadcast=true)
 */

import astvanish::demo::harel::StateCharts;
import astvanish::demo::harel::Interpret;
import vis::Graphs;
import Content;
import lang::html::AST;
import List;
import Set;
import ParseTree;
import IO;
import lang::json::IO;

/*
 * Extensions of vis::Graphs
 */

// compound nodes
data CytoElement(str parent = "");

// the fcose layout (https://github.com/iVis-at-Bilkent/cytoscape.js-fcose)
data CytoLayoutName = fcose();

data CytoLayout
  = fcoseLayout(
      CytoLayoutName name = fcose(),
      str quality = "proof",
      bool randomize = true,
      bool fit = true,
      int padding = 30,
      bool nodeDimensionsIncludeLabels = true,
      bool packComponents = true,
      int idealEdgeLength = 80,
      int nodeRepulsion = 6500,
      num nestingFactor = 0.1,
      num gravity = 0.25,
      int numIter = 2500,
      bool tile = true
    );

CytoLayout defaultFcoseLayout()
  = fcoseLayout(name = fcose(), animate = false, quality = "proof", randomize = true, fit = true,
      padding = 30, nodeDimensionsIncludeLabels = true, packComponents = true, idealEdgeLength = 80,
      nodeRepulsion = 6500, nestingFactor = 0.1, gravity = 0.25, numIter = 2500, tile = true);

// plain cytoscape.js style rules, for properties CytoStyle does not cover (borders, heights, ...)
data CytoStyleOf = cssRule(str selector, map[str, str] style);

list[HTMLElement] fcoseScripts() = [
  script([], src = "https://cdn.jsdelivr.net/npm/layout-base@2.0.1/layout-base.js"),
  script([], src = "https://cdn.jsdelivr.net/npm/cose-base@2.2.0/cose-base.js"),
  script([], src = "https://cdn.jsdelivr.net/npm/cytoscape-fcose@2.2.0/cytoscape-fcose.js")
];

/*
 * Styling
 */

list[CytoStyleOf] stateChartStyles() = [
  cssRule("node", (
    "label": "data(label)",
    "shape": "round-rectangle",
    "width": "label",
    "height": "label",
    "padding": "8px",
    "background-color": "#fdfaf2",
    "border-width": "1.5",
    "border-color": "#444",
    "color": "#222",
    "font-size": "13px",
    "font-weight": "bold",
    "text-valign": "center",
    "text-halign": "center"
  )),
  cssRule(":parent", (
    "text-valign": "top",
    "text-halign": "center",
    "text-margin-y": "-4",
    "padding": "14px",
    "background-color": "#eef3f8",
    "background-opacity": "0.6"
  )),
  cssRule("node.region", (
    "label": "",
    "border-style": "dashed",
    "border-color": "#888",
    "background-opacity": "0",
    "padding": "10px"
  )),
  cssRule("node.initial", (
    "label": "",
    "shape": "ellipse",
    "width": "10",
    "height": "10",
    "padding": "0",
    "border-width": "0",
    "background-color": "#222",
    "background-opacity": "1"
  )),
  cssRule("node.active", (
    "border-color": "#e65100",
    "border-width": "3"
  )),
  cssRule("node.current", (
    "background-color": "#ffd54f",
    "border-color": "#e65100",
    "border-width": "3"
  )),
  cssRule("edge", (
    "label": "data(label)",
    "curve-style": "bezier",
    "width": "1.5",
    "line-color": "#555",
    "target-arrow-color": "#555",
    "target-arrow-shape": "triangle",
    "arrow-scale": "1.2",
    "color": "#1a237e",
    "font-size": "11px",
    "text-rotation": "autorotate",
    "text-background-color": "#ffffff",
    "text-background-opacity": "0.85",
    "text-background-padding": "2px"
  )),
  cssRule("edge.initial", (
    "label": "",
    "line-color": "#222",
    "target-arrow-color": "#222"
  )),
  cssRule("edge.fired", (
    "line-color": "#e65100",
    "target-arrow-color": "#e65100",
    "width": "4",
    "color": "#e65100",
    "z-index": "999"
  )),
  cssRule("edge.hover, node.hover", (
    "line-color": "#d32f2f",
    "target-arrow-color": "#d32f2f",
    "border-color": "#d32f2f"
  ))
];

/*
 * From state chart to cytoscape elements
 */

// the source location of each named state, so that clicking a node jumps to its definition
map[Blob, loc] stateLocations(start[Chart] pt)
  = ( "<n>" : n.src | /(State)`<Initial? _> <Id n> { <Body _> }` := pt );

str transitionLabel(Trans t) = "<event(t)><for (r <- sort(reactsWith(t))) {>/<r><}>";

str kindTip(Kind k) {
  switch (k) {
    case elemBlob(): return "basic state";
    case xorBlob():  return "XOR-state";
    case andBlob():  return "AND-state";
  }
  return "";
}

set[Blob] regionBlobs(SCGraph g) = { x | <p, x> <- g.contains, g.kind[p] == andBlob() };

// the (named) composite states around the states of a configuration
set[Blob] activeAncestors(SCGraph g, set[Blob] current)
  = { a | Blob q <- current, Blob a <- ancestors(g, q), a != q, a != g.root } - regionBlobs(g);

// stable edge ids for transitions, in order of appearance in the source
map[Tr, str] transitionIds(SCGraph g) {
  list[Tr] ts = sort(g.transitions, bool (Tr a, Tr b) { return a.trans.src.offset < b.trans.src.offset; });
  return ( ts[i] : "t<i>" | int i <- index(ts) );
}

list[CytoData] elements(start[Chart] pt, set[Blob] current = {}) = elements(load(pt), stateLocations(pt), current = current);

list[CytoData] elements(SCGraph g, map[Blob, loc] locs, set[Blob] current = {}) {
  set[Blob] regionSet = regionBlobs(g);
  set[Blob] activeBlobs = activeAncestors(g, current);

  CytoElement withParent(CytoElement e, Blob q)
    = (q in g.parent && g.parent[q] != g.root) ? e[parent = g.parent[q]] : e;

  list[str] classesOf(Blob q)
    = [ "region" | q in regionSet ]
    + [ "current" | q in current ]
    + [ "active" | q in activeBlobs ];

  list[CytoData] result = [];

  // states and regions
  for (Blob q <- sort(g.kind<0>), q != g.root) {
    CytoElement n = \node(q,
      label = q in regionSet ? "" : q,
      tip = q in regionSet ? "orthogonal component" : kindTip(g.kind[q]),
      editor = q in locs ? "<locs[q]>" : "|none:///|");
    result += [cytodata(withParent(n, q), classes = intercalate(" ", classesOf(q)))];
  }

  // start states: a black dot inside the XOR-state, pointing to its start state
  for (Blob x <- sort(g.startOf<0>)) {
    str dot = "<x>•start";
    result += [
      cytodata(withParent(\node(dot, label = "", tip = "start of <x>"), g.startOf[x]), classes = "initial"),
      cytodata(\edge(dot, g.startOf[x], id = "<dot>-edge", label = ""), classes = "initial")
    ];
  }

  // transitions
  map[Tr, str] ids = transitionIds(g);
  for (Tr t <- g.transitions) {
    result += [cytodata(\edge(t.source, sink(t.trans), id = ids[t],
                 label = transitionLabel(t.trans), tip = "<t.source>: <t.trans>"))];
  }

  return result;
}

/*
 * Entry points
 */

CytoGraphConfig stateChartConfig(str title, list[HTMLElement] footer = [])
  = cytoGraphConfig(
      title = title,
      \layout = defaultFcoseLayout(),
      styles = stateChartStyles(),
      header = [tooltipCSS(), *fcoseScripts()],
      footer = [toEditorClick(), hoverListeners(), tooltipListeners(), *footer]
    );

Content visualize(start[Chart] pt, set[Blob] current = {}, str title = "State chart")
  = content(title, graphServer(cytoscape(elements(pt, current = current), cfg = stateChartConfig(title))));

Content visualize(loc file, set[Blob] current = {}) = visualize(parseChart(file), current = current, title = file.file);

// show the chart with the configuration reached after the given events highlighted
Content visualizeRun(start[Chart] pt, list[str] events, bool broadcast = false, str title = "State chart") {
  set[Blob] s = run(pt, events, broadcast = broadcast)[-1].state;
  return visualize(pt, current = s, title = "<title> after <intercalate(", ", events)>");
}

Content visualizeRun(loc file, list[str] events, bool broadcast = false)
  = visualizeRun(parseChart(file), events, broadcast = broadcast, title = file.file);

/*
 * Animation of a run
 */

// One frame per (micro-)step of the interpreter, sent to the page as JSON.
// `external` is false for steps triggered by a broadcast response.
data Frame = frame(str event, bool external, list[str] responses, list[str] fired, list[str] current, list[str] active);

list[Frame] frames(SCGraph g, list[str] events, bool broadcast = false) {
  map[Tr, str] ids = transitionIds(g);

  Frame toFrame(MicroStep m, bool external)
    = frame(m.event, external, sort(m.responses), sort([ ids[t] | Tr t <- m.fired ]),
        sort(m.state), sort(activeAncestors(g, m.state)));

  set[Blob] s = initialState(g);
  list[Frame] result = [frame("", true, [], [], sort(s), sort(activeAncestors(g, s)))];
  for (str e <- events) {
    list[MicroStep] ms = broadcast ? microSteps(g, s, e) : [fire(g, s, e)];
    // broadcast responses that no transition listens to are not worth a frame
    result += [toFrame(ms[0], true)] + [ toFrame(m, false) | MicroStep m <- ms[1..], m.fired != {} ];
    s = ms[-1].state;
  }
  return result;
}

HTMLElement animationCSS()
  = style([\data(
      "#sc-panel {
      '  position: absolute; top: 12px; left: 12px; z-index: 10; width: 280px;
      '  background: rgba(255,255,255,0.95); border: 1px solid #bbb; border-radius: 6px;
      '  box-shadow: 0 2px 8px rgba(0,0,0,0.15); font: 13px sans-serif; padding: 8px;
      '}
      '#sc-panel .sc-buttons { display: flex; gap: 4px; margin-bottom: 6px; }
      '#sc-panel button { flex: 1; font-size: 15px; padding: 2px 0; cursor: pointer; }
      '#sc-panel .sc-status { color: #444; margin-bottom: 6px; min-height: 2.6em; }
      '#sc-panel ol { margin: 0; padding-left: 2.2em; max-height: 45vh; overflow-y: auto; }
      '#sc-panel li { cursor: pointer; padding: 1px 4px; border-radius: 3px; }
      '#sc-panel li.sc-broadcast { color: #666; font-style: italic; }
      '#sc-panel li.sc-now { background: #ffd54f; }
      '"
    )]);

// Animate a run of the interpreter over `events`: the page gets a panel to step
// forward/backward, play/pause (also with the arrow keys, space, Home and End),
// or jump to a step; stepping forward first flashes the fired transitions, then
// moves the highlighted configuration.
Content animate(start[Chart] pt, list[str] events, bool broadcast = false, str title = "State chart",
                loc js = |project://astvanish/src/main/rascal/astvanish/demo/harel/animate.js|) {
  SCGraph g = load(pt);
  if (list[str] msgs := check(g), msgs != []) {
    throw "Ill-formed state chart: <msgs>";
  }
  str frameData = asJSON(frames(g, events, broadcast = broadcast));
  CytoGraphConfig cfg = stateChartConfig("<title> (animated)", footer = [
    animationCSS(),
    script([\data("window.scFrames = <frameData>;")]),
    script([\data(readFile(js))])
  ]);
  return content(title, graphServer(cytoscape(elements(g, stateLocations(pt)), cfg = cfg)));
}

Content animate(loc file, list[str] events, bool broadcast = false)
  = animate(parseChart(file), events, broadcast = broadcast, title = file.file);

// A morning commute in the rain: back out of the driveway, turn on the lights,
// wipers and climate control, navigate, cruise on the highway (braking for traffic),
// arrive, park, and lock up.
public list[str] carCommute = [
  "unlock", "ignitionOn",
  "shiftReverse", "brake", "shiftDrive", "release",
  "lightSwitch", "lightSwitch", "wiperUp", "fanUp", "ac",
  "navButton", "destination",
  "left", "left",
  "setCruise", "accelerate", "wiperUp",
  "brake", "release", "resume",
  "highBeam", "highBeam",
  "right", "right",
  "cancel", "arrived",
  "brake", "shiftPark", "release",
  "lightSwitch", "ignitionOff", "lock"
];

Content demoCarAnimation()
  = animate(|project://astvanish/src/main/rascal/astvanish/demo/harel/car.sc|, carCommute, broadcast = true);
