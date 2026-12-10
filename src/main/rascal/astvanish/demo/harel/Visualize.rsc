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
 */

import astvanish::demo::harel::StateCharts;
import astvanish::demo::harel::Interpret;
import vis::Graphs;
import Content;
import lang::html::AST;
import List;
import Set;
import ParseTree;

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

list[CytoData] elements(start[Chart] pt, set[Blob] current = {}) {
  SCGraph g = load(pt);
  map[Blob, loc] locs = stateLocations(pt);

  set[Blob] regionBlobs = { x | <p, x> <- g.contains, g.kind[p] == andBlob() };
  set[Blob] activeBlobs = { a | Blob q <- current, Blob a <- ancestors(g, q), a != q, a != g.root, a notin regionBlobs };

  CytoElement withParent(CytoElement e, Blob q)
    = (q in g.parent && g.parent[q] != g.root) ? e[parent = g.parent[q]] : e;

  list[str] classesOf(Blob q)
    = [ "region" | q in regionBlobs ]
    + [ "current" | q in current ]
    + [ "active" | q in activeBlobs ];

  list[CytoData] result = [];

  // states and regions
  for (Blob q <- sort(g.kind<0>), q != g.root) {
    CytoElement n = \node(q,
      label = q in regionBlobs ? "" : q,
      tip = q in regionBlobs ? "orthogonal component" : kindTip(g.kind[q]),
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
  int i = 0;
  for (Tr t <- sort(g.transitions, bool (Tr a, Tr b) { return "<a.trans.src>" < "<b.trans.src>"; })) {
    result += [cytodata(\edge(t.source, sink(t.trans), id = "t<i>",
                 label = transitionLabel(t.trans), tip = "<t.source>: <t.trans>"))];
    i += 1;
  }

  return result;
}

/*
 * Entry points
 */

Content visualize(start[Chart] pt, set[Blob] current = {}, str title = "State chart") {
  CytoGraphConfig cfg = cytoGraphConfig(
    title = title,
    \layout = defaultFcoseLayout(),
    styles = stateChartStyles(),
    header = [tooltipCSS(), *fcoseScripts()]
  );
  return content(title, graphServer(cytoscape(elements(pt, current = current), cfg = cfg)));
}

Content visualize(loc file, set[Blob] current = {}) = visualize(parseChart(file), current = current, title = file.file);

// show the chart with the configuration reached after the given events highlighted
Content visualizeRun(start[Chart] pt, list[str] events, bool broadcast = false, str title = "State chart") {
  set[Blob] s = run(pt, events, broadcast = broadcast)[-1].state;
  return visualize(pt, current = s, title = "<title> after <intercalate(", ", events)>");
}

Content visualizeRun(loc file, list[str] events, bool broadcast = false)
  = visualizeRun(parseChart(file), events, broadcast = broadcast, title = file.file);
