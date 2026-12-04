// 网络唤醒页 —— 读 /etc/wol/targets.conf，按钮调 `wol <名字>`
//
// 读写都交给 /usr/local/bin/wol，页面本身不拼 etherwake 参数：
// 命令行和页面共用同一套逻辑，出问题时在终端里能原样复现。

(function () {
  "use strict";

  var CONF = "/etc/wol/targets.conf";
  var tbody = document.getElementById("rows");
  var summary = document.getElementById("summary");
  var msgBox = document.getElementById("msg");
  var errBox = document.getElementById("err");
  var nameIn = document.getElementById("new-name");
  var macIn = document.getElementById("new-mac");

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function say(text) {
    msgBox.hidden = false;
    errBox.hidden = true;
    msgBox.textContent = text;
  }
  function fail(text) {
    errBox.hidden = false;
    msgBox.hidden = true;
    errBox.textContent = text;
  }

  function parse(text) {
    return String(text || "").split("\n")
      .map(function (l) { return l.trim(); })
      .filter(function (l) { return l && l[0] !== "#"; })
      .map(function (l) {
        var f = l.split("|");
        return { name: (f[0] || "").trim(), mac: (f[1] || "").trim() };
      })
      .filter(function (t) { return t.name && t.mac; });
  }

  function render(list) {
    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="3" class="empty">还没有目标，上面加一个</td></tr>';
      summary.textContent = "0 个目标";
      return;
    }
    var html = "";
    list.forEach(function (t) {
      html += "<tr>" +
        "<td class=\"c-name\">" + esc(t.name) + "</td>" +
        '<td class="c-mac">' + esc(t.mac) + "</td>" +
        '<td class="c-act">' +
          '<button class="primary" data-wake="' + esc(t.name) + '" type="button">唤醒</button> ' +
          '<button data-del="' + esc(t.name) + '" type="button">删除</button>' +
        "</td></tr>";
    });
    tbody.innerHTML = html;
    summary.textContent = list.length + " 个目标";

    tbody.querySelectorAll("[data-wake]").forEach(function (b) {
      b.addEventListener("click", function () { wake(b.getAttribute("data-wake"), b); });
    });
    tbody.querySelectorAll("[data-del]").forEach(function (b) {
      b.addEventListener("click", function () { del(b.getAttribute("data-del"), b); });
    });
  }

  function load() {
    errBox.hidden = true;
    cockpit.file(CONF).read()
      .then(function (text) { render(parse(text)); })
      .catch(function (e) {
        // 文件不存在也算正常（还没加过目标）
        render([]);
      });
  }

  function run(args, okText) {
    return cockpit.spawn(args, { superuser: "try", err: "message" })
      .then(function (out) { say((okText || "") + (out ? "：" + String(out).trim() : "")); })
      .catch(function (e) { fail("失败：" + (e && e.message ? e.message : e)); });
  }

  function wake(name, btn) {
    btn.disabled = true;
    btn.textContent = "发送中…";
    run(["/usr/local/bin/wol", name], "已发送唤醒包给 " + name).always(function () {
      setTimeout(function () { btn.disabled = false; btn.textContent = "唤醒"; }, 1200);
    });
  }

  function del(name, btn) {
    if (!window.confirm("删除目标 " + name + "？")) return;
    btn.disabled = true;
    run(["/usr/local/bin/wol", "del", name], "已删除 " + name).always(function () {
      setTimeout(load, 400);
    });
  }

  document.getElementById("add-btn").addEventListener("click", function () {
    var n = nameIn.value.trim(), m = macIn.value.trim();
    if (!n || !m) { fail("名字和 MAC 都要填"); return; }
    run(["/usr/local/bin/wol", "add", n, m], "已添加 " + n).always(function () {
      nameIn.value = ""; macIn.value = "";
      setTimeout(load, 400);
    });
  });

  document.getElementById("refresh").addEventListener("click", load);

  load();
}());
