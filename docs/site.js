(function () {
  var root = document.documentElement;
  var tabs = document.querySelectorAll('.tab');

  function setLang(lang) {
    root.setAttribute('data-lang', lang);
    root.setAttribute('lang', lang);
    root.setAttribute('dir', lang === 'fa' ? 'rtl' : 'ltr');
    for (var i = 0; i < tabs.length; i++) {
      tabs[i].setAttribute('aria-selected', String(tabs[i].dataset.lang === lang));
    }
    try { localStorage.setItem('lang', lang); } catch (e) {}
  }

  for (var i = 0; i < tabs.length; i++) {
    tabs[i].addEventListener('click', function () { setLang(this.dataset.lang); });
  }

  var saved = 'en';
  try { saved = localStorage.getItem('lang') || 'en'; } catch (e) {}
  setLang(saved === 'fa' ? 'fa' : 'en');

  document.querySelectorAll('.copy').forEach(function (btn) {
    var spans = btn.querySelectorAll('span');
    function setLabels(en, fa) {
      spans.forEach(function (s) { s.textContent = (s.getAttribute('lang') === 'fa') ? fa : en; });
    }
    btn.addEventListener('click', function () {
      var pre = btn.closest('.cmd') && btn.closest('.cmd').querySelector('pre');
      if (!pre) return;
      var text = pre.innerText;
      var done = function () {
        setLabels('copied', 'کپی شد');
        btn.classList.add('done');
        setTimeout(function () { setLabels('copy', 'کپی'); btn.classList.remove('done'); }, 1200);
      };
      if (navigator.clipboard && window.isSecureContext) {
        navigator.clipboard.writeText(text).then(done);
      } else {
        var ta = document.createElement('textarea');
        ta.value = text;
        document.body.appendChild(ta);
        ta.select();
        document.execCommand('copy');
        document.body.removeChild(ta);
        done();
      }
    });
  });
})();
