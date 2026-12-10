// Step-by-step animation of a state chart run (see animate in Visualize.rsc).
// Expects window.cy (a promise of the cytoscape instance) and window.scFrames:
// [{event, external, responses, fired, current, active}], where frame 0 is the
// initial configuration.
window.cy = window.cy.then(cy => {
  const frames = window.scFrames;
  const last = frames.length - 1;
  const STEP_DELAY = 600;   // ms between flashing the fired transitions and moving the configuration
  const PLAY_DELAY = 1800;  // ms between steps when playing

  let index = 0;
  let timer = null;     // playing
  let pending = [];     // timeouts of an ongoing step animation

  const panel = document.createElement('div');
  panel.id = 'sc-panel';
  panel.innerHTML = `
    <div class="sc-buttons">
      <button data-cmd="first" title="First (Home)">⏮</button>
      <button data-cmd="prev" title="Back (←)">◀</button>
      <button data-cmd="play" title="Play/pause (space)">⏯</button>
      <button data-cmd="next" title="Step (→)">▶</button>
      <button data-cmd="last" title="Last (End)">⏭</button>
    </div>
    <div class="sc-status"></div>
    <ol class="sc-steps" start="0"></ol>`;
  document.body.appendChild(panel);

  const status = panel.querySelector('.sc-status');
  const list = panel.querySelector('.sc-steps');

  function label(f) {
    if (f.event === '') return 'initial configuration';
    const responses = f.responses.length ? ' / ' + f.responses.join(', ') : '';
    const none = f.fired.length ? '' : ' (no transition)';
    return (f.external ? '' : '↳ ') + f.event + responses + none;
  }

  frames.forEach((f, k) => {
    const li = document.createElement('li');
    li.textContent = label(f);
    li.title = f.external ? 'external event' : 'broadcast response';
    if (!f.external) li.classList.add('sc-broadcast');
    li.addEventListener('click', () => { stop(); jump(k); });
    list.appendChild(li);
  });

  function edges(ids) {
    return ids.reduce((c, id) => c.union(cy.getElementById(id)), cy.collection());
  }

  // cancel a step animation that is still in progress
  function settle() {
    pending.forEach(clearTimeout);
    pending = [];
    cy.edges().removeClass('fired');
  }

  function show(k) {
    index = k;
    const f = frames[k];
    cy.batch(() => {
      cy.nodes().removeClass('current active');
      f.current.forEach(id => cy.getElementById(id).addClass('current'));
      f.active.forEach(id => cy.getElementById(id).addClass('active'));
    });
    Array.from(list.children).forEach((li, j) => li.classList.toggle('sc-now', j === k));
    list.children[k].scrollIntoView({ block: 'nearest' });
    status.textContent = `Step ${k} of ${last}: ${f.current.join(', ')}`;
  }

  function jump(k) {
    settle();
    show(Math.max(0, Math.min(last, k)));
  }

  // flash the transitions that fire, then move to the next configuration
  function next() {
    if (index >= last) { stop(); return; }
    settle();
    const k = index + 1;
    const fired = edges(frames[k].fired);
    fired.addClass('fired');
    pending.push(setTimeout(() => {
      show(k);
      pending.push(setTimeout(() => fired.removeClass('fired'), STEP_DELAY));
    }, STEP_DELAY));
    index = k;
  }

  function play() {
    if (timer) { stop(); return; }
    if (index >= last) jump(0);
    panel.querySelector('[data-cmd="play"]').textContent = '⏸';
    next();
    timer = setInterval(() => index >= last ? stop() : next(), PLAY_DELAY);
  }

  function stop() {
    if (timer) clearInterval(timer);
    timer = null;
    panel.querySelector('[data-cmd="play"]').textContent = '⏯';
  }

  const commands = {
    first: () => { stop(); jump(0); },
    prev:  () => { stop(); jump(index - 1); },
    play:  play,
    next:  () => { stop(); next(); },
    last:  () => { stop(); jump(last); }
  };

  panel.querySelectorAll('button').forEach(b => b.addEventListener('click', () => commands[b.dataset.cmd]()));

  document.addEventListener('keydown', e => {
    const cmd = { ArrowLeft: 'prev', ArrowRight: 'next', ' ': 'play', Home: 'first', End: 'last' }[e.key];
    if (cmd) { e.preventDefault(); commands[cmd](); }
  });

  show(0);
  return cy;
});
