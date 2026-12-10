module astvanish::demo::harel::StateCharts

extend lang::std::Layout;
extend lang::std::Id;

import ParseTree;

start syntax Chart = chart: State* states;

// a "->" before a state marks it as the default (initial) sub-state
syntax State = state: Initial? initial Id name "{" Body body "}";

syntax Initial = initial: "-\>";

// orthogonal (AND) components are separated by "|"
syntax Body = body: {Region "|"}+ regions;

syntax Region = region: Elem* elems;

syntax Elem
  = transition: Trans trans
  | subState: State state
  ;

syntax Trans = trans: Id event Action? action "-\>" Id target;

syntax Action = action: "/" Id name;

/*

Example from Figure one in doc/statecharts-interpretation.pdf

-> A {
	b/x -> J
	-> B {
		c -> A
		a/x -> D
		b -> C
	}
	C { }	
}

D {
	c -> A
	b/y -> J

	-> E { a -> G }
	F { a -> E }
	G { a -> F }
	
	|

	-> H { a -> I }
	I { }
}

J { a -> C }

*/

start[Chart] parseChart(str src) = parse(#start[Chart], src);

start[Chart] parseChart(loc file) = parse(#start[Chart], file);
