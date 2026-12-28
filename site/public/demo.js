const find = selector => document.querySelector(selector);
const modes = document.querySelectorAll('[data-mode]');
const pressed = (set, active) => set.forEach(item => item.setAttribute('aria-pressed', item === active));
modes.forEach(button => button.onclick = () => {
  pressed(modes, button);
  find('.stage').dataset.mode = button.dataset.mode;
});
const mic = find('#mic');
const kinds = document.querySelectorAll('[data-kind]');
let image = false;
kinds.forEach(button => button.onclick = () => {
  pressed(kinds, button);
  image = button.dataset.kind === 'image';
  mic.hidden = image;
  find('#record').textContent = image ? 'Capture' : '●  Record';
});
mic.onclick = () => {
  const on = mic.getAttribute('aria-pressed') === 'false';
  mic.setAttribute('aria-pressed', on);
  find('#mic span').textContent = on ? 'Mic on' : 'Mic off';
};
let timer;
function show(id, focus) {
  document.querySelectorAll('.panel > div').forEach(el => el.hidden = el.id !== id);
  find(focus).focus({preventScroll: true});
}
find('#record').onclick = () => {
  if (image) return show('done', '#again');
  show('running', '#stop');
  const start = Date.now();
  find('time').textContent = '0:00';
  timer = setInterval(() => {
    const s = Math.floor((Date.now() - start) / 1000);
    find('time').textContent = Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0');
  }, 250);
};
find('#stop').onclick = () => {
  clearInterval(timer);
  show('done', '#again');
};
find('#again').onclick = () => show('ready', '#record');
const codecs = document.querySelectorAll('.switch button');
codecs.forEach((button, index) => button.onclick = () => {
  pressed(codecs, button);
  const values = index ? ['110 ms','100 MB','8%','17.3 MB'] : ['20 ms','100 MB','6%','6.2 MB'];
  document.querySelectorAll('.metrics strong').forEach((item, i) => item.textContent = values[i]);
});
