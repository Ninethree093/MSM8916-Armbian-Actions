// 应用页 —— 镜像里预装服务的统一开关台
//
// 数据全部来自 `/usr/local/bin/svc json`（同一份表驱动 svc list / svc where），
// 所以以后往 svc 的 TABLE 里加一行，这页自动就多一个应用，不用改前端。
//
// 三个动作都走 svc，而不是直接 systemctl —— 这样「启动=同时 enable」这种
// 语义只写在 svc 里一处，命令行和页面行为一致。

(function () {
  "use strict";

  var SVC = "/usr/local/bin/svc";
  var tbody = document.getElementById("rows");
  var summary = document.getElementById("summary");
  var errBox = document.getElementById("err");
  var memBox = document.getElementById("mem");
  var logBox = document.getElementById("logbox");
  var logTitle = document.getElementById("log-title");
  var logBody = document.getElementById("log-body");

  var current = [];        // 最近一次 svc json 的结果
  var logUnit = "";        // 日志弹层当前打开的服务名

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function showErr(msg) {
    errBox.hidden = false;
    errBox.textContent = msg;
  }

  function pathsCell(it) {
    var parts = [];
    (it.binary || []).forEach(function (p) { parts.push(["程序", p]); });
    (it.config || []).forEach(function (p) { parts.push(["配置", p]); });
    (it.data || []).forEach(function (p) { parts.push(["数据", p]); });

    if (!parts.length) return '<span class="muted">—</span>';

    return '<div class="paths">' + parts.map(function (p) {
      return '<div class="prow">' +
        '<span class="plabel">' + esc(p[0]) + "</span>" +
        '<code title="' + esc(p[1]) + '">' + esc(p[1]) + "</code>" +
        '<button class="mini copy" type="button" data-p="' + esc(p[1]) + '">复制</button>' +
        "</div>";
    }).join("") + "</div>";
  }

  function actionsCell(it) {
    var html = "";
    if (it.active) {
      html += '<button class="btn danger" data-verb="down" data-name="' + esc(it.name) + '">停止</button>';
    } else {
      html += '<button class="btn primary" data-verb="up" data-name="' + esc(it.name) + '">启动</button>';
    }
    html += '<button class="btn" data-verb="restart" data-name="' + esc(it.name) + '">重启</button>';
    if (it.url) {
      html += '<a class="btn" target="_blank" rel="noopener noreferrer" href="' + esc(it.url) + '">打开</a>';
    }
    html += '<button class="btn ghost" data-log="' + esc(it.name) + '">日志</button>';
    return html;
  }

  function render(list) {
    var run = list.filter(function (x) { return x.active; }).length;
    var boot = list.filter(function (x) { return x.enabled; }).length;

    // 运行中的排前面，其余按名字排
    list.sort(function (a, b) {
      if (a.active !== b.active) return a.active ? -1 : 1;
      return a.name < b.name ? -1 : 1;
    });

    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="empty">没有可管理的应用</td></tr>';
    } else {
      tbody.innerHTML = list.map(function (it) {
        return "<tr>" +
          '<td class="c-name"><strong>' + esc(it.name) + "</strong>" +
            '<div class="sub">' + esc(it.desc) + "</div>" +
            '<div class="unit">' + esc(it.unit) + "</div></td>" +
          '<td class="c-state">' + (it.active
            ? '<span class="badge on">运行中</span>'
            : '<span class="badge off">已停止</span>') + "</td>" +
          '<td class="c-boot">' + (it.enabled
            ? '<span class="badge boot">开机启动</span>'
            : '<span class="muted">—</span>') + "</td>" +
          '<td class="c-port">' + (it.port && it.port !== "-"
            ? '<span class="port">' + esc(it.port) + "</span>"
            : '<span class="muted">—</span>') + "</td>" +
          "<td>" + pathsCell(it) + "</td>" +
          '<td class="c-act">' + actionsCell(it) + "</td>" +
          "</tr>";
      }).join("");
    }

    summary.textContent = "运行 " + run + " / 共 " + list.length + " · 开机启动 " + boot;

    bind();
  }

  function bind() {
    Array.prototype.forEach.call(tbody.querySelectorAll("button[data-verb]"), function (b) {
      b.addEventListener("click", function () {
        var name = b.getAttribute("data-name");
        var verb = b.getAttribute("data-verb");
        var label = b.textContent;
        b.disabled = true;
        b.textContent = "处理中…";
        errBox.hidden = true;
        cockpit.spawn([SVC, verb, name], { superuser: "require", err: "message" })
          .always(function () {
            b.textContent = label;
            b.disabled = false;
            setTimeout(load, 700);
          });
      });
    });

    Array.prototype.forEach.call(tbody.querySelectorAll("button[data-log]"), function (b) {
      b.addEventListener("click", function () {
        openLog(b.getAttribute("data-log"));
      });
    });

    Array.prototype.forEach.call(tbody.querySelectorAll("button.copy"), function (b) {
      b.addEventListener("click", function () {
        var p = b.getAttribute("data-p");
        if (navigator.clipboard) {
          navigator.clipboard.writeText(p);
          var old = b.textContent;
          b.textContent = "已复制";
          setTimeout(function () { b.textContent = old; }, 1000);
        }
      });
    });
  }

  function openLog(name) {
    logUnit = name;
    logTitle.textContent = name + " 的最近日志";
    logBody.textContent = "读取中…";
    logBox.hidden = false;
    fetchLog();
  }

  function fetchLog() {
    if (!logUnit) return;
    var it = current.filter(function (x) { return x.name === logUnit; })[0];
    var unit = it ? it.unit : logUnit;
    cockpit.spawn(["journalctl", "-u", unit, "-n", "120", "--no-pager"],
                  { superuser: "try", err: "message" })
      .then(function (out) { logBody.textContent = out || "（没有日志）"; })
      .catch(function (e) { logBody.textContent = "读取日志失败：" + (e.message || e); });
  }

  function load() {
    errBox.hidden = true;
    cockpit.spawn([SVC, "json"], { superuser: "try", err: "message" })
      .then(function (data) {
        var list;
        try {
          list = JSON.parse(data);
        } catch (e) {
          throw new Error("svc json 输出不是合法 JSON：" + e.message);
        }
        current = list;
        render(list);
      })
      .catch(function (e) {
        tbody.innerHTML = '<tr><td colspan="6" class="empty">读取失败</td></tr>';
        showErr("读取应用列表失败：" + (e.message || e));
      });

    // 内存是这台机器最紧的资源，放在页面上让人有数
    cockpit.spawn(["free", "-m"], { superuser: "try", err: "ignore" })
      .then(function (out) {
        var line = String(out || "").split("\n")[1] || "";
        var f = line.trim().split(/\s+/);
        if (f.length >= 3) {
          memBox.hidden = false;
          memBox.textContent = "内存：" + f[2] + " MB / " + f[1] + " MB 已用" +
            "（全开十几个服务会超过 450 MB，按需开）";
        }
      })
      .catch(function () { /* 读不到就不显示 */ });
  }

  document.getElementById("refresh").addEventListener("click", load);
  document.getElementById("log-close").addEventListener("click", function () {
    logBox.hidden = true;
    logUnit = "";
  });
  document.getElementById("log-refresh").addEventListener("click", fetchLog);
  document.addEventListener("keydown", function (e) {
    if (e.key === "Escape" && !logBox.hidden) {
      logBox.hidden = true;
      logUnit = "";
    }
  });

  load();
})();
