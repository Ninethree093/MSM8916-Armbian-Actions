// 文件搜索页 —— 全盘按文件名搜（补 cockpit-files 只能搜当前目录的短板）
//
// 搜索本身交给 /usr/local/bin/fsearch：
//   默认 plocate 索引（快），勾「实时扫描」时传 -f 走 find。
// 详情（大小 / 时间 / 类型）在点开时再 stat，避免搜索时对几百条路径逐个 fork。

(function () {
  "use strict";

  var FSEARCH = "/usr/local/bin/fsearch";
  var form = document.getElementById("form");
  var kwInput = document.getElementById("kw");
  var liveBox = document.getElementById("live");
  var listEl = document.getElementById("list");
  var metaEl = document.getElementById("meta");
  var errEl = document.getElementById("err");
  var sumEl = document.getElementById("summary");
  var goBtn = document.getElementById("go");

  var busy = false;

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function showErr(msg) {
    errEl.hidden = false;
    errEl.textContent = msg;
  }

  function dirOf(p) {
    var i = p.lastIndexOf("/");
    return i <= 0 ? "/" : p.slice(0, i);
  }

  function baseOf(p) {
    var i = p.lastIndexOf("/");
    return i < 0 ? p : p.slice(i + 1);
  }

  function rowHtml(p) {
    return '<li class="item">' +
      '<div class="main">' +
        '<div class="fname">' + esc(baseOf(p)) + "</div>" +
        '<div class="fdir" title="' + esc(dirOf(p)) + '">' + esc(dirOf(p)) + "</div>" +
      "</div>" +
      '<div class="fmeta" hidden></div>' +
      '<div class="ops">' +
        '<button class="mini" type="button" data-info="' + esc(p) + '">详情</button>' +
        '<button class="mini" type="button" data-copy="' + esc(p) + '">复制路径</button>' +
      "</div>" +
      "</li>";
  }

  function render(paths, ms) {
    if (!paths.length) {
      listEl.innerHTML = '<li class="empty">没有匹配的文件</li>';
      metaEl.hidden = true;
      return;
    }
    listEl.innerHTML = paths.map(rowHtml).join("");

    metaEl.hidden = false;
    metaEl.textContent = "找到 " + paths.length + " 条 · 用时 " + ms + " ms · " +
      (liveBox.checked ? "实时扫描（find）" : "索引（plocate）");

    Array.prototype.forEach.call(listEl.querySelectorAll("button[data-info]"), function (b) {
      b.addEventListener("click", function () {
        var p = b.getAttribute("data-info");
        var li = b.closest("li");
        var box = li.querySelector(".fmeta");
        if (!box.hidden) { box.hidden = true; return; }
        box.hidden = false;
        box.textContent = "读取中…";
        cockpit.spawn(["stat", "-c", "%s|%y|%F", p], { superuser: "try", err: "ignore" })
          .then(function (out) {
            var f = String(out).trim().split("|");
            var size = parseInt(f[0], 10);
            var human = size < 1024 ? size + " B"
              : size < 1048576 ? (size / 1024).toFixed(1) + " KB"
              : size < 1073741824 ? (size / 1048576).toFixed(1) + " MB"
              : (size / 1073741824).toFixed(2) + " GB";
            box.textContent = human + " · " + (f[1] || "") + " · " + (f[2] || "");
          })
          .catch(function (e) { box.textContent = "读不到：" + (e.message || e); });
      });
    });

    Array.prototype.forEach.call(listEl.querySelectorAll("button[data-copy]"), function (b) {
      b.addEventListener("click", function () {
        if (navigator.clipboard) {
          navigator.clipboard.writeText(b.getAttribute("data-copy"));
          var old = b.textContent;
          b.textContent = "已复制";
          setTimeout(function () { b.textContent = old; }, 1000);
        }
      });
    });
  }

  function search() {
    if (busy) return;
    var kw = kwInput.value.trim();
    if (!kw) {
      listEl.innerHTML = "";
      metaEl.hidden = true;
      return;
    }

    busy = true;
    goBtn.disabled = true;
    errEl.hidden = true;
    metaEl.hidden = true;
    listEl.innerHTML = '<li class="empty">搜索中…（实时扫描可能十几秒）</li>';

    var args = [FSEARCH];
    if (liveBox.checked) args.push("-f");
    args.push(kw);

    var t0 = Date.now();
    cockpit.spawn(args, { superuser: "try", err: "message" })
      .then(function (out) {
        var ms = Date.now() - t0;
        var paths = String(out || "").split("\n").filter(function (x) { return x.trim(); });
        render(paths, ms);
        sumEl.textContent = paths.length + " 条结果";
      })
      .catch(function (e) {
        listEl.innerHTML = "";
        showErr("搜索失败：" + (e.message || e));
      })
      .always(function () {
        busy = false;
        goBtn.disabled = false;
      });
  }

  form.addEventListener("submit", function (e) {
    e.preventDefault();
    search();
  });

  document.getElementById("clear").addEventListener("click", function () {
    kwInput.value = "";
    listEl.innerHTML = "";
    metaEl.hidden = true;
    sumEl.textContent = "";
    kwInput.focus();
  });

  kwInput.addEventListener("keydown", function (e) {
    if (e.key === "Enter") {
      e.preventDefault();
      search();
    }
  });
})();
